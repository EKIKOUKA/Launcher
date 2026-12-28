import AppKit
import QuartzCore

@MainActor
final class PagerWindowController: NSViewController {
    let pager = PagerView(frame: .zero)
    private let presentation = LauncherPresentation()
    var onRequestDismiss: (() -> Void)?
    var onApplicationLaunched: ((NSRunningApplication) -> Void)?
    var onDismissed: (() -> Void)?
    var onPresented: (() -> Void)?
    var isPresentedOrPresenting: Bool { presentation.isPresentedOrPresenting }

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
        view = blur
    }

    override func viewDidLoad() {
        super.viewDidLoad()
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
                self.onDismissed?()
            }
            self.pager.setPresentationInMotion(false)
        }
        presentation.attach(to: view)
    }

    private func openApplication(at url: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] app, error in
            if let error { NSLog("Launcher: %@", error.localizedDescription) }
            guard let app else { return }

            Task {
                @MainActor [weak self] in self?.onApplicationLaunched?(app)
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
    func invalidate() {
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
    private var stableState: StableState = .hidden

    private var magnifyOrigin: StableState?
    private var lastMagnifyTimestamp: TimeInterval?
    private var externalGestureOpening: Bool?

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
        stopDisplayLink()
    }

    // MARK: - Presentation Controls
    func present(animated: Bool) {
        magnifyOrigin = nil
        if animated {
            presentationTarget = 1
            startDisplayLink()
        } else {
            presentationTarget = nil
            presentationProgress = 1
            stableState = .visible
            render()
        }
    }

    func dismiss(animated: Bool) {
        magnifyOrigin = nil
        externalGestureOpening = nil
        if animated {
            presentationTarget = 0
            startDisplayLink()
        } else {
            presentationTarget = nil
            presentationProgress = 0
            presentationVelocity = 0
            stableState = .hidden
            stopDisplayLink()
            render()
            onSettled?(.hidden)
        }
    }

    // MARK: - Magnify Gestures
    func beginInteractiveOpening(with event: NSEvent) {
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
        externalGestureOpening = opening
        magnifyOrigin = opening ? .hidden : .visible
        stableState = opening ? .hidden : .visible
        presentationProgress = opening ? 0 : 1
        presentationVelocity = 0
        presentationTarget = nil
        lastMagnifyTimestamp = timestamp
        startDisplayLink()
        render()
    }

    func updateExternalGesture(progress: CGFloat, at timestamp: TimeInterval) {
        guard externalGestureOpening != nil else { return }
        let newProgress = min(1, max(0, progress))
        if let last = lastMagnifyTimestamp {
            let dt = max(1.0 / 240.0, timestamp - last)
            presentationVelocity = (newProgress - presentationProgress) / CGFloat(dt)
        }
        presentationProgress = newProgress
        lastMagnifyTimestamp = timestamp
        render()
    }

    func endExternalGesture(cancelled: Bool) {
        guard externalGestureOpening != nil else { return }
        externalGestureOpening = nil
        finishMagnification(cancelled: cancelled)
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
        } else {
            if abs(presentationVelocity) > 0.45 {
                target = presentationVelocity > 0 ? 1 : 0
            } else {
                target = presentationProgress > 0.5 ? 1 : 0
            }
        }

        presentationTarget = target
        presentationVelocity = min(max(presentationVelocity, -8.0), 8.0)

        startDisplayLink()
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
                presentationProgress = target
                presentationVelocity = 0
                presentationTarget = nil
                stableState = target == 1 ? .visible : .hidden
                onSettled?(stableState)
            } else {
                needContinue = true
            }
        }

        render()
        if !needContinue && presentationTarget == nil && externalGestureOpening == nil {
            stopDisplayLink()
        }
    }

    private func render() {
        onRender?(presentationProgress)
    }
}
