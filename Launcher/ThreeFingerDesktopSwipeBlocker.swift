import AppKit
import ApplicationServices
import Foundation

nonisolated private final class DesktopSwipeEventTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var windowIsVisible = false
    private var activeTouchCount = 0
    private var blockUntil: TimeInterval = 0
    private var tap: CFMachPort?
    private var topEdge: CGRect?
    private var onTopEdgeClick: (@MainActor @Sendable () -> Void)?
    private var swallowedLeftDown = false

    func setTopEdge(_ bounds: CGRect?, onClick: (@MainActor @Sendable () -> Void)?) {
        lock.lock()
        defer {
            lock.unlock()
        }

        topEdge = bounds
        onTopEdgeClick = onClick
    }

    func handleTopEdgeClick(type: CGEventType, at point: CGPoint) -> Bool {
        guard type == .leftMouseDown || type == .leftMouseUp else { return false }
        lock.lock()
        defer {
            lock.unlock()
        }

        if type == .leftMouseUp {
            defer { swallowedLeftDown = false }
            return swallowedLeftDown
        }

        guard windowIsVisible else { return false }
        swallowedLeftDown = topEdge?.contains(point) == true
        if swallowedLeftDown, let onTopEdgeClick {
            DispatchQueue.main.async(execute: onTopEdgeClick)
        }

        return swallowedLeftDown
    }

    var shouldBlockSystemGesture: Bool {
        lock.lock()
        defer { lock.unlock() }
        return windowIsVisible && (
            (3...5).contains(activeTouchCount) || ProcessInfo.processInfo.systemUptime < blockUntil
        )
    }

    func update(windowIsVisible: Bool? = nil, activeTouchCount: Int? = nil) {
        lock.lock()
        defer {
            lock.unlock()
        }

        if let windowIsVisible { self.windowIsVisible = windowIsVisible }
        if let activeTouchCount {
            self.activeTouchCount = activeTouchCount
            if self.windowIsVisible && (3...5).contains(activeTouchCount) {
                // Also suppress the short tail of the gesture after fingers lift.
                blockUntil = ProcessInfo.processInfo.systemUptime + 0.35
            }
        }
        if windowIsVisible == false { blockUntil = 0 }
    }

    func attach(tap: CFMachPort?) {
        lock.lock()
        defer {
            lock.unlock()
        }

        self.tap = tap
    }

    func reenableTap() {
        lock.lock()
        let tap = self.tap
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }
}

nonisolated private let desktopSwipeSharedState = DesktopSwipeEventTapState()

nonisolated func updateDesktopSwipeRawTouchCount(_ count: Int) {
    desktopSwipeSharedState.update(activeTouchCount: count)
}

nonisolated private func desktopSwipeEventTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent,
    _ userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }

    let state = Unmanaged<DesktopSwipeEventTapState>.fromOpaque(userInfo).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        state.reenableTap()
        return Unmanaged.passUnretained(event)
    }

    if state.handleTopEdgeClick(type: type, at: event.location) { return nil }
    let isKeyboardEvent = type == .keyDown || type == .keyUp || type == .flagsChanged
    if state.shouldBlockSystemGesture && !isKeyboardEvent { return nil }

    return Unmanaged.passUnretained(event)
}

@MainActor
final class ThreeFingerDesktopSwipeBlocker {
    private let state = desktopSwipeSharedState
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var didRequestAccessibilityPermission = false

    var hasAccessibilityPermission: Bool { AXIsProcessTrusted() }

    func requestAccessibilityPermission() {
        didRequestAccessibilityPermission = true
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    @discardableResult
    func start(promptForPermission: Bool) -> Bool {
        guard eventTap == nil else { return true }
        let shouldPrompt = promptForPermission && !didRequestAccessibilityPermission
        if shouldPrompt { didRequestAccessibilityPermission = true }
        let options = ["AXTrustedCheckOptionPrompt": shouldPrompt] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else { return false }

        let userInfo = Unmanaged.passUnretained(state).toOpaque()
        let tap = CGEvent.tapCreate(
            tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask.max, callback: desktopSwipeEventTapCallback, userInfo: userInfo
        ) ?? CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask.max, callback: desktopSwipeEventTapCallback, userInfo: userInfo
        )

        guard let tap else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTap = tap
        runLoopSource = source
        state.attach(tap: tap)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        return true
    }

    func setWindowVisible(
        _ visible: Bool,
        on screen: NSScreen? = nil,
        onTopEdgeClick: (@MainActor @Sendable () -> Void)? = nil
    ) {
        if visible, let screen,
           let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            let bounds = CGDisplayBounds(displayID.uint32Value)
            state.setTopEdge(
                CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 1.0),
                onClick: onTopEdgeClick
            )
        } else {
            state.setTopEdge(nil, onClick: nil)
        }

        state.update(windowIsVisible: visible)
        if visible, eventTap == nil {
            start(promptForPermission: false)
        }
    }

    func stop() {
        state.setTopEdge(nil, onClick: nil)
        state.update(windowIsVisible: false, activeTouchCount: 0)
        state.attach(tap: nil)

        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }
}
