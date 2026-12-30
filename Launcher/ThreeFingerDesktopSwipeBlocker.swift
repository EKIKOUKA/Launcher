import AppKit
import ApplicationServices
import Foundation

nonisolated private final class DesktopSwipeEventTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var windowIsVisible = false
    private enum Gesture { case undecided, horizontal, vertical, pinch }

    private struct Contacts {
        var origins: [Int32: CGPoint]
        var gesture: Gesture = .undecided
    }

    private var contactState: Contacts?
    private var onVerticalSwipe: (@MainActor @Sendable () -> Void)?
    private var verticalSwipeReported = false
    private var activeDevice: UInt?
    private var lastContactTime: TimeInterval = 0
    private var tap: CFMachPort?
    private var topEdge: CGRect?
    private var onTopEdgeClick: (@MainActor @Sendable () -> Void)?
    private var swallowedLeftDown = false

    func setVerticalSwipeAction(_ action: (@MainActor @Sendable () -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        onVerticalSwipe = action
    }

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

    var isVisible: Bool {
        lock.lock()
        defer { lock.unlock() }
        return windowIsVisible
    }

    private var currentGesture: Gesture {
        guard windowIsVisible, activeDevice != nil,
              ProcessInfo.processInfo.systemUptime - lastContactTime < 0.15 else { return .undecided }
        return contactState?.gesture ?? .undecided
    }

    var shouldBlockMultifingerScroll: Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentGesture == .horizontal
    }

    var shouldBlockSystemGesture: Bool {
        lock.lock()
        defer { lock.unlock() }
        let gesture = currentGesture
        return gesture == .horizontal || gesture == .pinch
    }

    func setVisible(_ visible: Bool) {
        lock.lock()
        defer { lock.unlock() }
        windowIsVisible = visible
        if !visible { clearContacts() }
    }

    private func clearContacts() {
        contactState = nil
        activeDevice = nil
        verticalSwipeReported = false
    }

    func resetContacts() {
        lock.lock()
        defer { lock.unlock() }
        clearContacts()
    }

    func claimPinch(device: UInt) {
        lock.lock()
        defer { lock.unlock() }
        guard device == activeDevice, var contact = contactState, contact.gesture == .undecided else { return }
        contact.gesture = .pinch
        contactState = contact
    }

    func updateContacts(device: UInt, ids: [Int32], points: [CGPoint]) {
        lock.lock()
        defer { lock.unlock() }

        guard (3...5).contains(ids.count), ids.count == points.count else {
            if device == activeDevice { clearContacts() }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        if activeDevice != device || now - lastContactTime >= 0.15 {
            clearContacts()
            activeDevice = device
        }
        lastContactTime = now
        guard var contact = contactState, contact.origins.count == ids.count,
              ids.allSatisfy({ contact.origins[$0] != nil }) else {
            contactState = Contacts(origins: Dictionary(zip(ids, points), uniquingKeysWith: { _, last in last }))
            return
        }

        if contact.gesture == .undecided {
            // 指を寄せてからスワイプしても、指の間隔に依存せず平行移動を検出する。
            var minX = CGFloat.infinity, maxX = -CGFloat.infinity
            var minY = CGFloat.infinity, maxY = -CGFloat.infinity
            for (id, point) in zip(ids, points) {
                guard let origin = contact.origins[id] else { return }
                let dx = point.x - origin.x
                let dy = point.y - origin.y
                minX = min(minX, dx)
                maxX = max(maxX, dx)
                minY = min(minY, dy)
                maxY = max(maxY, dy)
            }

            let horizontal = max(0, minX, -maxX)
            let vertical = max(0, minY, -maxY)
            if horizontal >= 0.003, horizontal > vertical * 1.2 {
                contact.gesture = .horizontal
            } else if vertical >= 0.012, vertical > horizontal * 1.25 {
                contact.gesture = .vertical
            } else if maxX - minX >= 0.008 || maxY - minY >= 0.008 {
                // 指ごとの動きが異なる間は、次の移動の基準点を更新する。
                for (id, point) in zip(ids, points) {
                    contact.origins[id] = point
                }
            }
        }

        contactState = contact
        if windowIsVisible, contact.gesture == .vertical, !verticalSwipeReported, let onVerticalSwipe {
            verticalSwipeReported = true
            DispatchQueue.main.async(execute: onVerticalSwipe)
        }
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

        if let tap, isVisible {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }
}

nonisolated private let dockSwipeEvent: UInt32 = 30
nonisolated private let desktopSwipeSharedState = DesktopSwipeEventTapState()

nonisolated func updateDesktopSwipeContacts(device: UInt, ids: [Int32], points: [CGPoint]) {
    desktopSwipeSharedState.updateContacts(device: device, ids: ids, points: points)
}

nonisolated func claimDesktopSwipePinch(device: UInt) {
    desktopSwipeSharedState.claimPinch(device: device)
}

nonisolated func resetDesktopSwipeContacts() {
    desktopSwipeSharedState.resetContacts()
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
    if type == .scrollWheel, state.shouldBlockMultifingerScroll { return nil }
    // Dock のスワイプだけを対象にし、接触の終了を含む生のイベントは通す。
    if type.rawValue == dockSwipeEvent, state.shouldBlockSystemGesture { return nil }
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
        let eventTypes: [UInt32] = [CGEventType.leftMouseDown.rawValue, CGEventType.leftMouseUp.rawValue,
                                    CGEventType.scrollWheel.rawValue, dockSwipeEvent]
        let mask = eventTypes.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1) }
        let tap = CGEvent.tapCreate(
            tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: desktopSwipeEventTapCallback, userInfo: userInfo
        ) ?? CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: desktopSwipeEventTapCallback, userInfo: userInfo
        )

        guard let tap else {
            LauncherDiagnostics.record("desktop gesture event tap unavailable")
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTap = tap
        runLoopSource = source
        state.attach(tap: tap)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: state.isVisible)

        return true
    }

    func setWindowVisible(
        _ visible: Bool,
        on screen: NSScreen? = nil,
        onTopEdgeClick: (@MainActor @Sendable () -> Void)? = nil,
        onVerticalSwipe: (@MainActor @Sendable () -> Void)? = nil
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

        state.setVerticalSwipeAction(onVerticalSwipe)
        state.setVisible(visible)
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: visible)
        } else if visible {
            start(promptForPermission: false)
        }
    }

    func stop() {
        state.setTopEdge(nil, onClick: nil)
        state.setVerticalSwipeAction(nil)
        state.setVisible(false)
        state.resetContacts()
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
