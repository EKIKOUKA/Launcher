// LauncherCoordinator.swift

import AppKit
import Carbon
import SwiftUI

@MainActor
final class LauncherCoordinator: NSObject {
    private lazy var viewController = PagerWindowController()
    private lazy var window = LauncherWindow(contentViewController: viewController)
    private lazy var tuningPanel = PagerTuningPanel(pager: viewController.pager)
    private let multitouchMonitor = GlobalMultitouchGestureMonitor()
    private let desktopSwipeBlocker = ThreeFingerDesktopSwipeBlocker()
    private var applicationDidBecomeActiveObserver: NSObjectProtocol?
    private var hasShownAccessibilityPermissionAlert = false
    private var globalMagnifyMonitor: Any?
    private var focusObservers: [NSObjectProtocol] = []
    private var spaceObserver: NSObjectProtocol?
    private var f4HotKey: EventHotKeyRef?
    private var f4Handler: EventHandlerRef?
    private var relayHotKey: EventHotKeyRef?
    private var heldKeys = Set<UInt32>()
    private let spotlightKeyMapping = SpotlightKeyMapping()
    private var systemDesktopShownByGesture = false
    private var isHandlingGlobalMagnification = false
    private var isHandlingRawMultitouch = false
    private var rawMultitouchGeneration = 0
    private var rawMultitouchDirection: GlobalMultitouchGestureMonitor.Direction?
    private var previouslyActiveApplication: NSRunningApplication?
    private var launchedApplication: NSRunningApplication?

    func start() {
        installF4HotKey()

        // Build the AppKit view hierarchy before the first presentation. A
        // content view controller may otherwise stay lazy until after the
        // window is ordered front, leaving the opening display link unattached.
        viewController.loadViewIfNeeded()
        viewController.pager.onToggleTuning = { [weak self] in self?.showStyleTuningPanel() }

        viewController.onRequestDismiss = { [weak self] in
            self?.dismiss(animated: true)
        }
        viewController.onApplicationLaunched = { [weak self] application in
            self?.dismissForApplicationLaunch(application)
        }
        viewController.onDismissed = { [weak self] in
            self?.finishDismissal()
        }
        viewController.onPresented = { [weak self] in
            self?.focusPresentedWindow()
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
        present(animated: true)
    }

    func invalidate() {
            for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
        focusObservers.removeAll()
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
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
        viewController.invalidate()
        tuningPanel.hide()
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
                    coordinator.togglePresentation()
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

    func present(animated: Bool, on targetScreen: NSScreen? = nil) {
        viewController.loadViewIfNeeded()

        if targetScreen == nil, window.isVisible, viewController.isPresentedOrPresenting {
            activateLauncherWindow()
            return
        }

        rememberFrontmostApplication()

        let screen = targetScreen ?? screenUnderPointer() ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }

        let frame = screen.frame
        let bottom = screen.visibleFrame.minY
        let launcherFrame = NSRect(
            x: frame.minX, y: bottom, width: frame.width, height: frame.maxY - bottom
        )
        if window.frame != launcherFrame {
            window.setFrame(launcherFrame, display: false)
        }
        desktopSwipeBlocker.setWindowVisible(true, on: screen) { [weak self] in
            self?.dismiss(animated: true)
        }
        window.orderFrontRegardless()
        viewController.present(animated: animated)
    }

    private func observeFocusChanges() {
        let center = NotificationCenter.default
        focusObservers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissForFocusChange() }
        })
        focusObservers.append(center.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, NSApp.keyWindow == nil, self.window.attachedSheet == nil else { return }
                self.dismissForFocusChange()
            }
        })
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissForFocusChange() }
        }
    }

    private func dismissForFocusChange() {
        guard window.isVisible else { return }
        // Keep focus on the destination chosen by the user.
        previouslyActiveApplication = nil
        launchedApplication = nil
        rawMultitouchGeneration += 1
        rawMultitouchDirection = nil
        isHandlingRawMultitouch = false
        isHandlingGlobalMagnification = false
        dismiss(animated: true)
    }

    private func focusPresentedWindow() {
        guard window.isVisible else { return }
        activateLauncherWindow(orderFront: false)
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

    func dismiss(animated: Bool) {
        guard window.isVisible else { return }
        viewController.dismiss(animated: animated)
    }

    private func dismissForApplicationLaunch(_ application: NSRunningApplication) {
        guard window.isVisible else { return }
        // Do not reactivate the app that was frontmost before Launcher;
        // the tapped application must be the window that receives focus.
        launchedApplication = application
        previouslyActiveApplication = nil
        viewController.dismiss(animated: true)
    }

    func togglePresentation() {
        if window.isVisible, viewController.isPresentedOrPresenting {
            dismiss(animated: true)
        } else {
            present(animated: true)
        }
    }

    private func showStyleTuningPanel() {
        // Keep controls out of the composition being judged. With multiple
        // displays, place the developer panel on a display other than the
        // Launcher surface; a single-display Mac falls back gracefully.
        let launcherScreen = window.screen
        let tuningScreen = NSScreen.screens.first { $0 !== launcherScreen }
            ?? launcherScreen
            ?? NSScreen.main
        tuningPanel.toggle(on: tuningScreen)
    }

    private func finishDismissal() {
        desktopSwipeBlocker.setWindowVisible(false)
        tuningPanel.hide()
        window.orderOut(nil)
        if NSApp.isActive { NSApp.deactivate() }

        let applicationToRestore = launchedApplication ?? previouslyActiveApplication
        launchedApplication = nil
        previouslyActiveApplication = nil

        if let applicationToRestore {
            applicationToRestore.activate(options: [.activateAllWindows])
        }
    }

    private func rememberFrontmostApplication() {
        guard let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        previouslyActiveApplication = application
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
        present(animated: false)
        viewController.beginInteractiveOpening(with: event)
        endGlobalMagnificationIfNeeded(event)
    }

    private func endGlobalMagnificationIfNeeded(_ event: NSEvent) {
        if event.phase == .ended || event.phase == .cancelled {
            isHandlingGlobalMagnification = false
        }
    }

    private func installRawMultitouchMonitor() {
        multitouchMonitor.onBegin = { [weak self] direction, timestamp in
            guard let self else { return false }

            switch direction {
                case .opening:
                    guard !self.systemDesktopShownByGesture else { return false }
                    let target = self.screenUnderPointer()
                    if self.window.isVisible {
                        guard let target,
                              let current = self.window.screen, target.frame != current.frame else {
                            return false
                        }
                    }
                    self.rawMultitouchGeneration += 1
                    self.rawMultitouchDirection = .opening
                    self.isHandlingRawMultitouch = true
                    self.present(animated: false, on: target)
                    self.viewController.beginExternalGesture(opening: true, at: timestamp)
                    return true

                case .closing:
                    guard self.window.isVisible, self.viewController.isPresentedOrPresenting else {
                        return false
                    }
                    self.rawMultitouchGeneration += 1
                    self.rawMultitouchDirection = .closing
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
            self?.viewController.updateExternalGesture(progress: progress, at: timestamp)
        }
        multitouchMonitor.onEnd = { [weak self] cancelled in
            guard let self else { return }
            self.viewController.endExternalGesture(cancelled: cancelled)
            if self.rawMultitouchDirection == .opening {
                self.activateLauncherWindow()
            }
            let generation = self.rawMultitouchGeneration

            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))

                guard let self, self.rawMultitouchGeneration == generation else { return }
                if self.rawMultitouchDirection == .opening, self.window.isVisible {
                    self.activateLauncherWindow()
                }
                self.isHandlingRawMultitouch = false
                self.rawMultitouchDirection = nil
            }
        }

        if !multitouchMonitor.start() {
            installGlobalMagnifyMonitor()
        }
    }

    private func activateLauncherWindow(orderFront: Bool = true) {
        if NSApp.isHidden { NSApp.unhide(nil) }
        if orderFront { window.orderFrontRegardless() }
        if !NSApp.isActive { NSApp.activate() }
        window.makeKeyAndOrderFront(nil)
        window.makeMain()
        window.makeFirstResponder(viewController.pager)
    }

    private func screenUnderPointer() -> NSScreen? {
        let pointer = NSEvent.mouseLocation

        return NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) }
    }
}

final class LauncherWindow: NSWindow {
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
