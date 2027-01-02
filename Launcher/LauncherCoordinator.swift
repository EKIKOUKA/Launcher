// LauncherCoordinator.swift

import AppKit
import Carbon
import SwiftUI

@MainActor
final class LauncherCoordinator: NSObject {
    private lazy var viewController = PagerWindowController()
    private lazy var window = LauncherWindow(contentViewController: viewController)
    private let multitouchMonitor = GlobalMultitouchGestureMonitor()
    private let desktopSwipeBlocker = ThreeFingerDesktopSwipeBlocker()
    private var applicationDidBecomeActiveObserver: NSObjectProtocol?
    private var hasShownAccessibilityPermissionAlert = false
    private var globalMagnifyMonitor: Any?
    private var focusObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var presentationOrigin = "startup"
    private var presentationStarted: TimeInterval = 0
    private var lastWake: TimeInterval?
    private var lastSpaceChange: TimeInterval?
    private var frontmostAtPresentation = "unknown"
    private var savedPresentationOptions: NSApplication.PresentationOptions?
    private var presentationScreen: NSScreen?
    private var visibilityCheck: Task<Void, Never>?
    private var retriedPresentation = false
    private var presentationPending = false
    private var f4HotKey: EventHotKeyRef?
    private var f4Handler: EventHandlerRef?
    private var relayHotKey: EventHotKeyRef?
    private var heldKeys = Set<UInt32>()
    private let spotlightKeyMapping = SpotlightKeyMapping()
    private var systemDesktopShownByGesture = false
    private var isHandlingGlobalMagnification = false
    private var isHandlingRawMultitouch = false

    func start(showWindow: Bool = true) {
        installF4HotKey()

        // Build the AppKit view hierarchy before the first presentation. A
        // content view controller may otherwise stay lazy until after the
        // window is ordered front, leaving the opening display link unattached.
        viewController.loadViewIfNeeded()

        viewController.onRequestDismiss = { [weak self] in
            self?.dismiss(animated: true)
        }
        viewController.onDismissed = { [weak self] in
            self?.finishDismissal()
        }
        viewController.onPresented = { [weak self] in
            self?.finishPresentation()
        }
        observeFocusChanges()
        installRawMultitouchMonitor()
        _ = desktopSwipeBlocker.start(promptForPermission: false)
        applicationDidBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                _ = self?.desktopSwipeBlocker.start(promptForPermission: false)
            }
        }
        if showWindow { present(animated: true) }
    }

    func invalidate() {
        visibilityCheck?.cancel()
        for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
        focusObservers.removeAll()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        spotlightKeyMapping.stop()
        if let relayHotKey { UnregisterEventHotKey(relayHotKey) }
        if let f4HotKey { UnregisterEventHotKey(f4HotKey) }
        if let f4Handler { RemoveEventHandler(f4Handler) }
        f4HotKey = nil
        f4Handler = nil
        relayHotKey = nil
        heldKeys.removeAll()
        if let globalMagnifyMonitor {
            NSEvent.removeMonitor(globalMagnifyMonitor)
        }
        globalMagnifyMonitor = nil
        multitouchMonitor.stop()
        if let applicationDidBecomeActiveObserver {
            NotificationCenter.default.removeObserver(applicationDidBecomeActiveObserver)
        }
        applicationDidBecomeActiveObserver = nil
        desktopSwipeBlocker.stop()
        finishDismissal()
        viewController.invalidate()
    }

    private func installF4HotKey() {
        let events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let context = Unmanaged.passUnretained(self).toOpaque()
        let target = GetApplicationEventTarget()
        let handlerStatus = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil,
                MemoryLayout<EventHotKeyID>.size, nil, &identifier
            )
            guard status == noErr, identifier.signature == 0x4C504144, [4, 20].contains(identifier.id) else {
                return OSStatus(eventNotHandledErr)
            }

            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let coordinator = Unmanaged<LauncherCoordinator>.fromOpaque(context).takeUnretainedValue()

            MainActor.assumeIsolated {
                let key = identifier.id
                if pressed {
                    guard coordinator.heldKeys.insert(key).inserted else { return }
                    coordinator.togglePresentation(origin: key == 20 ? "F20-relay" : "F4")
                } else {
                    coordinator.heldKeys.remove(key)
                }
            }
            return noErr
        }, events.count, events, context, &f4Handler)

        guard handlerStatus == noErr else {
            NSLog("Launcher: Could not install F4 handler (%d)", handlerStatus)
            return
        }

        let status = RegisterEventHotKey(
            UInt32(kVK_F4), 0,
            EventHotKeyID(signature: 0x4C504144, id: 4),
            target, 0, &f4HotKey
        )
        let relayStatus = RegisterEventHotKey(
            UInt32(kVK_F20), 0,
            EventHotKeyID(signature: 0x4C504144, id: 20),
            target, 0, &relayHotKey
        )

        NSLog("[F4] register F4=%d F20=%d (0=success)", status, relayStatus)
        guard relayStatus == noErr else {
            NSLog("[F4] relay unavailable, skipping HID mapping")
            return
        }
        spotlightKeyMapping.start()
    }

    private var isOnScreen: Bool {
        guard let screen = presentationScreen else { return false }
        return window.isVisible && window.isOnActiveSpace && !NSApp.isHidden
            && window.occlusionState.contains(.visible) && window.screen?.frame == screen.frame
    }

    private func present(animated: Bool, on targetScreen: NSScreen? = nil, origin: String = "startup") {
        guard let screen = targetScreen ?? screenUnderPointer() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        presentationOrigin = origin
        presentationStarted = ProcessInfo.processInfo.systemUptime
        frontmostAtPresentation = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"
        presentationPending = false
        retriedPresentation = false
        systemDesktopShownByGesture = false
        presentationScreen = screen
        if savedPresentationOptions == nil {
            let options = NSApp.presentationOptions
            savedPresentationOptions = options
            NSApp.presentationOptions = options.subtracting(.autoHideDock).union(.hideDock)
        }
        orderWindow(on: screen)
        viewController.present(animated: animated)
        if animated { focusLauncherWindow() }
        // ピンチの開始時だけ、最初の描画前からシステム側のジェスチャを抑止する。
        updateInterception(enabled: true)
        scheduleVisibilityCheck()
    }

    private func orderWindow(on screen: NSScreen) {
        if NSApp.isHidden { NSApp.unhide(nil) }
        let launcherFrame = screen.frame
        if window.frame != launcherFrame {
            window.setFrame(launcherFrame, display: false)
        }
        window.orderFrontRegardless()
    }

    private func updateInterception(enabled: Bool) {
        desktopSwipeBlocker.setWindowVisible(
            enabled,
            on: presentationScreen,
            onTopEdgeClick: { [weak self] in self?.dismiss(animated: true) },
            onVerticalSwipe: { [weak self] in
                guard let self, self.presentationScreen != nil else { return }
                self.dismiss(animated: true)
            }
        )
    }

    private func scheduleVisibilityCheck() {
        visibilityCheck?.cancel()
        visibilityCheck = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                return
            }
            
            guard let self, let screen = self.presentationScreen else { return }
            guard !self.isHandlingRawMultitouch, !self.isHandlingGlobalMagnification,
                  !self.viewController.isClosing else { return }
            
            let visible = self.isOnScreen && self.viewController.hasVisibleContent
            if visible {
                if self.retriedPresentation { LauncherDiagnostics.record("presentation recovered after rebuilding window") }
                if self.presentationPending { self.finishPresentation() }
                return
            }

            LauncherDiagnostics.record(
                "presentation missing: ordered=\(self.window.isVisible) activeSpace=\(self.window.isOnActiveSpace) "
                    + "unoccluded=\(self.window.occlusionState.contains(.visible)) hidden=\(NSApp.isHidden) "
                    + "content=\(self.viewController.hasVisibleContent) retry=\(self.retriedPresentation) \(self.presentationLogContext(target: screen))"
            )
            
            guard !self.retriedPresentation, !NSApp.isHidden, self.window.attachedSheet == nil,
                  let target = NSScreen.screens.first(where: { $0.frame == screen.frame }) else {
                LauncherDiagnostics.record("presentation abandoned; releasing gesture interception")
                self.dismiss(animated: false)
                return
            }

            // 古い Space に残ったウインドウを破棄し、ページとアイコンは再利用する。
            self.retriedPresentation = true
            self.resetInteraction()
            self.presentationScreen = nil
            self.viewController.invalidate()
            self.window.orderOut(nil)
            self.window.contentViewController = nil
            self.window = LauncherWindow(contentViewController: self.viewController)
            self.presentationScreen = target
            self.orderWindow(on: target)
            self.viewController.restorePresentation()
            self.focusLauncherWindow()
            self.scheduleVisibilityCheck()
        }
    }

    private func presentationLogContext(target: NSScreen) -> String {
        let now = ProcessInfo.processInfo.systemUptime
        func elapsed(_ start: TimeInterval?) -> String {
            guard let start else { return "unknown" }
            return String(format: "%.0f", (now - start) * 1000)
        }
        func displayID(_ screen: NSScreen?) -> String {
            (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.stringValue ?? "unknown"
        }
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"

        return "origin=\(presentationOrigin) ageMs=\(elapsed(presentationStarted)) "
            + "targetDisplay=\(displayID(target)) windowDisplay=\(displayID(window.screen)) "
            + "frontmostAtStart=\(frontmostAtPresentation) frontmost=\(frontmost) active=\(NSApp.isActive) key=\(window.isKeyWindow) "
            + "sinceWakeMs=\(elapsed(lastWake)) sinceSpaceChangeMs=\(elapsed(lastSpaceChange))"
    }

    private func observeFocusChanges() {
        let center = NotificationCenter.default
        
        focusObservers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissForFocusChange() }
        })
        
        focusObservers.append(center.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let source = notification.object as? NSWindow else { return }
            
            DispatchQueue.main.async {
                guard let self, source === self.window, NSApp.keyWindow == nil, self.window.attachedSheet == nil else { return }
                self.dismissForFocusChange()
            }
        })
        
        focusObservers.append(center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let source = notification.object as? NSWindow else { return }
            
            MainActor.assumeIsolated {
                guard let self, source === self.window,
                      self.presentationScreen != nil else { return }
                if !self.isOnScreen { self.scheduleVisibilityCheck() }
                else if self.presentationPending { self.finishPresentation() }
            }
        })
        
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.lastSpaceChange = ProcessInfo.processInfo.systemUptime
                self?.dismissForFocusChange()
            }
        })

        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.lastWake = ProcessInfo.processInfo.systemUptime
                self?.startTrackpadMonitoring()
            }
        })

        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspaceObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let isSleeping = notification.name == NSWorkspace.willSleepNotification
                
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.heldKeys.removeAll()
                    self.systemDesktopShownByGesture = false
                    
                    if isSleeping {
                        self.multitouchMonitor.stop()
                    } else {
                        self.multitouchMonitor.resetRecognition()
                    }
                    self.dismiss(animated: false)
                }
            })
        }
    }

    private func dismissForFocusChange() {
        guard presentationScreen != nil else { return }
        dismiss(animated: isOnScreen)
    }

    private func resetInteraction() {
        isHandlingRawMultitouch = false
        isHandlingGlobalMagnification = false
    }

    private func finishPresentation() {
        guard presentationScreen != nil, !viewController.isClosing else { return }
        presentationPending = !isOnScreen
        guard !presentationPending else {
            scheduleVisibilityCheck()
            return
        }
        
        updateInterception(enabled: true)
        if !NSApp.isActive { focusLauncherWindow() }
        if !desktopSwipeBlocker.hasAccessibilityPermission {
            showAccessibilityPermissionAlert()
        }
    }

    private func showAccessibilityPermissionAlert() {
        guard !hasShownAccessibilityPermissionAlert else { return }
        hasShownAccessibilityPermissionAlert = true

        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        let prompt = AccessibilityPermissionView { [weak self, weak sheet] openSettings in
            guard let self, let sheet else { return }
            self.window.endSheet(sheet)
            
            if openSettings {
                self.desktopSwipeBlocker.requestAccessibilityPermission()
                
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        let host = NSHostingView(rootView: prompt)
        sheet.contentView = host
        sheet.setContentSize(host.fittingSize)
        window.beginSheet(sheet)
    }

    private func dismiss(animated: Bool) {
        visibilityCheck?.cancel()
        presentationScreen = nil
        resetInteraction()
        desktopSwipeBlocker.setWindowVisible(false)
        
        if window.isVisible || viewController.isPresentedOrPresenting {
            viewController.dismiss(animated: animated)
        }
    }

    func reopen(origin: String = "reopen") {
        resetInteraction()
        present(animated: true, origin: origin)
    }

    func togglePresentation(origin: String) {
        if isOnScreen, viewController.hasVisibleContent, viewController.isPresentedOrPresenting {
            dismiss(animated: true)
        } else {
            reopen(origin: origin)
        }
    }

    private func finishDismissal() {
        visibilityCheck?.cancel()
        presentationScreen = nil
        resetInteraction()
        if let sheet = window.attachedSheet {
            window.endSheet(sheet)
            hasShownAccessibilityPermissionAlert = false
        }
        desktopSwipeBlocker.setWindowVisible(false)
        viewController.closeSettings()
        window.orderOut(nil)
        if let options = savedPresentationOptions {
            savedPresentationOptions = nil
            NSApp.presentationOptions = options
        }
        if NSApp.isActive { NSApp.deactivate() }
    }

    private func installGlobalMagnifyMonitor() {
        globalMagnifyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .magnify) {
            [weak self] event in

            Task { @MainActor in
                self?.handleGlobalMagnify(event)
            }
        }
    }

    private func handleGlobalMagnify(_ event: NSEvent) {
        guard !isHandlingRawMultitouch else { return }
        if isHandlingGlobalMagnification {
            viewController.handleMagnify(event)
            endGlobalMagnificationIfNeeded(event)
            return
        }

        guard !window.isVisible, !systemDesktopShownByGesture else { return }

        // A negative magnification is fingers moving together, matching the
        // pinch-to-open gesture.
        guard event.magnification < 0 else { return }
        isHandlingGlobalMagnification = true
        present(animated: false, origin: "magnify")
        viewController.beginInteractiveOpening(with: event)
        endGlobalMagnificationIfNeeded(event)
    }

    private func endGlobalMagnificationIfNeeded(_ event: NSEvent) {
        if event.phase == .ended || event.phase == .cancelled {
            isHandlingGlobalMagnification = false
            if viewController.isOpening {
                focusLauncherWindow()
                scheduleVisibilityCheck()
            }
        }
    }

    private func installRawMultitouchMonitor() {
        multitouchMonitor.onBegin = { [weak self] direction, timestamp in
            guard let self else { return false }

            switch direction {
                case .opening:
                    if self.systemDesktopShownByGesture {
                        self.systemDesktopShownByGesture = false
                        return false
                    }
                    let target = self.screenUnderPointer()
                    if self.isOnScreen, self.viewController.hasVisibleContent {
                        guard let target,
                              let current = self.window.screen, target.frame != current.frame else {
                            return false
                        }
                    }
                    self.isHandlingRawMultitouch = true
                    self.present(animated: false, on: target, origin: "trackpad-pinch")
                    self.viewController.beginExternalGesture(opening: true, at: timestamp)
                    return true

                case .closing:
                    guard self.presentationScreen != nil, self.viewController.isPresentedOrPresenting else {
                        return false
                    }
                    self.visibilityCheck?.cancel()
                    self.presentationPending = false
                    self.isHandlingRawMultitouch = true
                    self.viewController.beginExternalGesture(opening: false, at: timestamp)
                    return true
            }
        }
        multitouchMonitor.onUnclaimedPinch = { [weak self] direction in
            guard let self, !self.window.isVisible else { return }
            self.systemDesktopShownByGesture = direction == .closing
        }
        multitouchMonitor.onUpdate = { [weak self] progress, timestamp in
            guard let self, self.isHandlingRawMultitouch else { return }
            self.viewController.updateExternalGesture(progress: progress, at: timestamp)
        }
        multitouchMonitor.onEnd = { [weak self] cancelled in
            guard let self, self.isHandlingRawMultitouch else { return }
            self.viewController.endExternalGesture(cancelled: cancelled)

            self.isHandlingRawMultitouch = false
            if self.viewController.isOpening {
                self.focusLauncherWindow()
                self.scheduleVisibilityCheck()
            } else {
                self.visibilityCheck?.cancel()
                self.presentationPending = false
            }
        }

        startTrackpadMonitoring()
    }

    private func startTrackpadMonitoring() {
        if multitouchMonitor.start() {
            if let globalMagnifyMonitor { NSEvent.removeMonitor(globalMagnifyMonitor) }
            globalMagnifyMonitor = nil
        } else if globalMagnifyMonitor == nil {
            LauncherDiagnostics.record("trackpad monitoring unavailable; using AppKit magnify fallback")
            installGlobalMagnifyMonitor()
        }
    }

    private func focusLauncherWindow() {
        guard presentationScreen != nil, !viewController.isClosing, window.attachedSheet == nil,
              NSApp.keyWindow == nil || NSApp.keyWindow === window else { return }
        if NSApp.isHidden { NSApp.unhide(nil) }
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(viewController.pager)
    }

    private func screenUnderPointer() -> NSScreen? {
        let pointer = NSEvent.mouseLocation

        return NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) }
    }
}

final class LauncherWindow: NSWindow {
    private var consumedSearchClick = false

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
            case .leftMouseDown:
                consumedSearchClick = (contentViewController as? PagerWindowController)?
                    .endSearchEditingOnBackgroundClick(at: event.locationInWindow) == true
                if consumedSearchClick { return }
            case .leftMouseDragged:
                if consumedSearchClick { return }
            case .leftMouseUp:
                if consumedSearchClick {
                    consumedSearchClick = false
                    return
                }
            default:
                break
        }
        super.sendEvent(event)
    }

    init(contentViewController: NSViewController) {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        self.contentViewController = contentViewController
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        level = .statusBar
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct AccessibilityPermissionView: View {
    let onResponse: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("アクセシビリティの許可が必要です")
                .font(.headline)
            Text("Launcher の表示中にデスクトップの切り替えジェスチャを抑止するには、アクセシビリティの許可が必要です。「設定を開く」をクリックし、システム設定の一覧で Launcher をオンにしてください。")
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("あとで") { onResponse(false) }
                    .keyboardShortcut(.cancelAction)
                Button("設定を開く") { onResponse(true) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
