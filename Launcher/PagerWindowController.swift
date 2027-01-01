import AppKit
import QuartzCore
import SwiftUI

@MainActor
final class PagerWindowController: NSViewController {
    let pager = PagerView(frame: .zero)
    private weak var searchBarView: NSView?
    private let searchState = LauncherSearchState()
    private lazy var emptySearchLabel = SearchStatusLabel(labelWithString: String(localized: "結果なし"))
    private let presentation = LauncherPresentation()
    var onRequestDismiss: (() -> Void)?
    var onApplicationLaunched: (() -> Void)?
    var onDismissed: (() -> Void)?
    private var settingsWindow: NSWindow?
    var onPresented: (() -> Void)?
    var isPresentedOrPresenting: Bool { presentation.isPresentedOrPresenting }

    var isOpening: Bool { presentation.isOpening }
    var isClosing: Bool { presentation.isClosing }
    var hasVisibleContent: Bool {
        !view.isHidden && !view.bounds.isEmpty && (view.layer?.opacity ?? 0) > 0
    }

    func restorePresentation() {
        presentation.restoreVisible()
    }

    override func loadView() {
        let blur = NSVisualEffectView()
        blur.material = .fullScreenUI
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.appearance = NSAppearance(named: .darkAqua)
        blur.wantsLayer = true
        pager.frame = blur.bounds
        pager.autoresizingMask = [.width, .height]
        blur.addSubview(pager)
        emptySearchLabel.font = .systemFont(ofSize: 34, weight: .light)
        emptySearchLabel.textColor = NSColor.white.withAlphaComponent(0.60)
        emptySearchLabel.isHidden = true
        emptySearchLabel.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(emptySearchLabel)
        NSLayoutConstraint.activate([
            emptySearchLabel.centerXAnchor.constraint(equalTo: blur.centerXAnchor),
            emptySearchLabel.centerYAnchor.constraint(equalTo: blur.centerYAnchor)
        ])
        let searchBar = SearchHostingView(rootView: LauncherSearchBar(state: searchState))
        searchBar.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(searchBar)
        searchBarView = searchBar
        let preferredWidth = searchBar.widthAnchor.constraint(equalToConstant: 320)
        preferredWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            preferredWidth,
            searchBar.widthAnchor.constraint(lessThanOrEqualTo: blur.widthAnchor, constant: -32),
            searchBar.centerXAnchor.constraint(equalTo: blur.centerXAnchor),
            searchBar.topAnchor.constraint(equalTo: blur.topAnchor, constant: 50),
            searchBar.heightAnchor.constraint(equalToConstant: 48)
        ])
        view = blur
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        searchState.onQueryChanged = { [weak self] query in self?.pager.setSearchQuery(query) }
        searchState.onSubmit = { [weak self] in self?.pager.openFirstSearchResult() }
        searchState.onCancel = { [weak self] in self?.onRequestDismiss?() }
        searchState.onSettings = { [weak self] in self?.showSettings() }
        pager.onEmptySearchChanged = { [weak self] isEmpty in
            self?.emptySearchLabel.isHidden = !isEmpty
        }
        pager.onDismiss = { [weak self] in self?.onRequestDismiss?() }
        pager.onOpen = { [weak self] url in self?.openApplication(at: url) }
        presentation.onRender = { [weak self] progress in
            guard let self else { return }
            withoutActions {
                self.view.layer?.opacity = Float(progress)
                self.pager.setPresentationProgress(progress)
            }
        }
        presentation.onSettled = { [weak self] state in
            guard let self else { return }
            if state == .visible {
                self.onPresented?()
            } else {
                self.pager.finishImmediately()
                self.searchState.clear()
                self.onDismissed?()
            }
            self.pager.setPresentationInMotion(false)
        }
        presentation.attach(to: view)
    }

    func endSearchEditingOnBackgroundClick(at point: CGPoint) -> Bool {
        guard let window = view.window, let searchBarView,
              !searchBarView.bounds.contains(searchBarView.convert(point, from: nil)),
              pager.isEmptyBackground(at: point) else { return false }

        let editor = window.firstResponder as? NSTextView
        guard searchState.isFocused || editor?.isFieldEditor == true else { return false }
        searchState.isFocused = false
        window.makeFirstResponder(pager)
        return true
    }

    func showSettings() {
        if let settingsWindow {
            if settingsWindow.parent == nil { view.window?.addChildWindow(settingsWindow, ordered: .above) }
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = LauncherSettingsWindow(pager: pager)
        window.center()
        settingsWindow = window
        view.window?.addChildWindow(window, ordered: .above)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openApplication(at url: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] app, error in
            if let error { NSLog("Launcher: %@", error.localizedDescription) }
            guard app != nil else { return }

            Task {
                @MainActor [weak self] in self?.onApplicationLaunched?()
            }
        }
    }

    func present(animated: Bool) {
        pager.setPresentationInMotion(true)
        pager.refreshApps()
        presentation.present(animated: animated)
    }
    func dismiss(animated: Bool) {
        pager.setPresentationInMotion(true)
        presentation.dismiss(animated: animated)
    }
    func closeSettings() {
        if let settingsWindow {
            settingsWindow.parent?.removeChildWindow(settingsWindow)
            settingsWindow.close()
        }
    }

    func invalidate() {
        closeSettings()
        settingsWindow = nil
        pager.finishImmediately()
        presentation.invalidate()
    }
    func beginInteractiveOpening(with event: NSEvent) { presentation.beginInteractiveOpening(with: event) }
    func handleMagnify(_ event: NSEvent) { presentation.handleMagnify(event) }
    func beginExternalGesture(opening: Bool, at timestamp: TimeInterval) {
        pager.setPresentationInMotion(true)
        presentation.beginExternalGesture(opening: opening, at: timestamp)
    }
    func updateExternalGesture(progress: CGFloat, at timestamp: TimeInterval) {
        presentation.updateExternalGesture(progress: progress, at: timestamp)
    }
    func endExternalGesture(cancelled: Bool) { presentation.endExternalGesture(cancelled: cancelled) }
}


private final class SearchStatusLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class SearchHostingView: NSHostingView<LauncherSearchBar> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(convert(point, from: superview)) else { return nil }
        return super.hitTest(point) ?? self
    }
}


@MainActor
private final class LauncherPresentation: NSObject {
    enum StableState {
        case hidden
        case visible

        var progress: CGFloat {
            switch self {
                case .hidden: return 0
                case .visible: return 1
            }
        }
    }

    // MARK: - Callbacks
    var onRender: ((CGFloat) -> Void)?
    var onSettled: ((StableState) -> Void)?

    // MARK: - Presentation Properties
    private weak var displayHost: NSView?
    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval?
    private var requestedMaximumFPS: Float = 0

    private(set) var presentationProgress: CGFloat = 0
    private var presentationVelocity: CGFloat = 0
    private var presentationTarget: CGFloat?
    private var settleWatchdog: Task<Void, Never>?
    private var stableState: StableState = .hidden

    private var magnifyOrigin: StableState?
    private var lastMagnifyTimestamp: TimeInterval?
    private var externalGestureOpening: Bool?
    private var lowestClosingProgress: CGFloat = 1
    private var pinchSamples: [(time: TimeInterval, progress: CGFloat)] = []
    var isOpening: Bool { presentationTarget == 1 }
    var isClosing: Bool { presentationTarget == 0 }

    var isPresentedOrPresenting: Bool {
        stableState == .visible || presentationProgress > 0 || presentationTarget == 1
    }

    // MARK: - Attach & Lifecycle
    func attach(to view: NSView) {
        displayHost = view
        render()
        if presentationTarget != nil || magnifyOrigin != nil {
            startDisplayLink()
        }
    }

    func invalidate() {
        cancelSettleWatchdog()
        stopDisplayLink()
    }

    // MARK: - Presentation Controls
    func present(animated: Bool) {
        magnifyOrigin = nil
        externalGestureOpening = nil
        if animated {
            settle(to: 1)
        } else {
            cancelSettleWatchdog()
            presentationTarget = nil
            presentationProgress = 1
            stableState = .visible
            render()
        }
    }

    func restoreVisible() {
        magnifyOrigin = nil
        externalGestureOpening = nil
        completeTransition(to: 1)
    }

    func dismiss(animated: Bool) {
        magnifyOrigin = nil
        externalGestureOpening = nil
        if animated {
            settle(to: 0)
        } else {
            completeTransition(to: 0)
        }
    }

    // MARK: - Magnify Gestures
    func beginInteractiveOpening(with event: NSEvent) {
        cancelSettleWatchdog()
        stableState = .hidden
        presentationProgress = 0
        presentationVelocity = 0
        presentationTarget = nil
        magnifyOrigin = .hidden
        lastMagnifyTimestamp = event.timestamp
        startDisplayLink()
        applyMagnification(event)
    }

    func beginExternalGesture(opening: Bool, at timestamp: TimeInterval) {
        cancelSettleWatchdog()
        lowestClosingProgress = 1
        externalGestureOpening = opening
        magnifyOrigin = opening ? .hidden : .visible
        stableState = opening ? .hidden : .visible
        presentationProgress = opening ? 0 : 1
        presentationVelocity = 0
        presentationTarget = nil
        pinchSamples = [(timestamp, presentationProgress)]
        startDisplayLink()
        render()
    }

    func updateExternalGesture(progress: CGFloat, at timestamp: TimeInterval) {
        guard externalGestureOpening != nil else { return }
        let newProgress = min(1, max(0, progress))
        if externalGestureOpening == false { lowestClosingProgress = min(lowestClosingProgress, newProgress) }
        pinchSamples.removeAll { timestamp - $0.time > 0.08 }
        pinchSamples.append((timestamp, newProgress))
        presentationVelocity = 0
        if let first = pinchSamples.first, timestamp - first.time >= 0.01 {
            presentationVelocity = (newProgress - first.progress) / CGFloat(timestamp - first.time)
        }
        presentationProgress = newProgress
        render()
    }

    func endExternalGesture(cancelled: Bool) {
        guard externalGestureOpening != nil else { return }
        finishMagnification(cancelled: cancelled)
        externalGestureOpening = nil
    }

    func handleMagnify(_ event: NSEvent) {
        switch event.phase {
            case .began, .mayBegin:
                magnifyOrigin = presentationProgress > 0.5 ? .visible : .hidden
                lastMagnifyTimestamp = event.timestamp
                applyMagnification(event)
            case .changed:
                if magnifyOrigin == nil {
                    magnifyOrigin = presentationProgress > 0.5 ? .visible : .hidden
                }
                applyMagnification(event)
            case .ended, .cancelled:
                finishMagnification(cancelled: event.phase == .cancelled)
            default:
                if event.magnification != 0 {
                    applyMagnification(event)
                }
        }
    }

    private func applyMagnification(_ event: NSEvent) {
        guard event.type == .magnify else { return }

        let delta = event.magnification
        let newProgress = min(1, max(0, presentationProgress + delta * 1.5))
        if let last = lastMagnifyTimestamp {
            let dt = max(1.0 / 240.0, event.timestamp - last)
            presentationVelocity = (newProgress - presentationProgress) / CGFloat(dt)
        }
        presentationProgress = newProgress
        lastMagnifyTimestamp = event.timestamp
    }

    private func finishMagnification(cancelled: Bool) {
        let target: CGFloat
        if cancelled {
            target = (magnifyOrigin == .visible) ? 1 : 0
        } else if externalGestureOpening == false {
            // 十分に広げた後の指離れによる小さな揺れは、反転とみなさない。
            let reversed = presentationProgress - lowestClosingProgress > 0.15
            let close = presentationProgress <= 0.5
                || (!reversed && (lowestClosingProgress <= 0.60 || presentationVelocity < -1))
            target = close ? 0 : 1
            if close { presentationVelocity = min(0, presentationVelocity) }
        } else if abs(presentationVelocity) > (externalGestureOpening == nil ? 0.45 : 1.0) {
            target = presentationVelocity > 0 ? 1 : 0
        } else {
            target = presentationProgress > 0.5 ? 1 : 0
        }

        presentationVelocity = min(max(presentationVelocity, -8.0), 8.0)

        magnifyOrigin = nil
        settle(to: target)
    }

    private func settle(to target: CGFloat) {
        if presentationTarget == target, settleWatchdog != nil { return }
        cancelSettleWatchdog()
        presentationTarget = target
        startDisplayLink()
        // An occluded or detached window can stop delivering display frames.
        settleWatchdog = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1250))
            } catch {
                return
            }

            guard let self, self.presentationTarget == target else { return }
            self.completeTransition(to: target)
        }
    }

    private func cancelSettleWatchdog() {
        settleWatchdog?.cancel()
        settleWatchdog = nil
    }

    private func completeTransition(to target: CGFloat) {
        cancelSettleWatchdog()
        presentationTarget = nil
        presentationProgress = target
        presentationVelocity = 0
        stableState = target == 1 ? .visible : .hidden
        stopDisplayLink()
        render()
        onSettled?(stableState)
    }

    // MARK: - DisplayLink Engine
    private func startDisplayLink() {
        guard displayLink == nil, let host = displayHost else { return }
        lastFrameTimestamp = nil
        let link = host.displayLink(target: self, selector: #selector(frameStep(_:)))
        configureFrameRate(link)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func configureFrameRate(_ link: CADisplayLink) {
        let screenMaximum = displayHost?.window?.screen?.maximumFramesPerSecond
            ?? NSScreen.main?.maximumFramesPerSecond
            ?? 60
        let maximumFPS = Float(max(1, screenMaximum))
        guard requestedMaximumFPS != maximumFPS || displayLink == nil else { return }
        requestedMaximumFPS = maximumFPS
        // Request the display's full cadence only while there is motion.
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: maximumFPS,
            maximum: maximumFPS,
            preferred: maximumFPS
        )
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastFrameTimestamp = nil
    }

    @objc private func frameStep(_ link: CADisplayLink) {
        // Evaluate for the frame's intended presentation time, independent of
        // when the main run loop happens to deliver this callback.
        let displayTime = link.targetTimestamp
        let deltaTime = min(0.033, max(0, displayTime - (lastFrameTimestamp ?? link.timestamp)))
        lastFrameTimestamp = displayTime
        configureFrameRate(link)

        var needContinue = false

        // 表示・非表示のアニメーション
        if let target = presentationTarget {
            let stiffness: CGFloat = 280.0
            let damping: CGFloat = 30.0
            let accel = (-stiffness * (presentationProgress - target) - damping * presentationVelocity)
            presentationVelocity += accel * CGFloat(deltaTime)
            presentationProgress += presentationVelocity * CGFloat(deltaTime)

            if abs(presentationProgress - target) < 0.001 && abs(presentationVelocity) < 0.01 {
                completeTransition(to: target)
                return
            } else {
                needContinue = true
            }
        }

        render()
        if !needContinue && presentationTarget == nil && magnifyOrigin == nil {
            stopDisplayLink()
        }
    }

    private func render() {
        onRender?(presentationProgress)
    }
}
