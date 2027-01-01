import AppKit
import QuartzCore

@MainActor
final class PagerView: NSView {
    static let defaultResponse = 0.50
    var response = defaultResponse
    var flickVelocity = 640.0
    var velocityWindow = 0.10
    var rubberK = 0.30
    var onDismiss: (() -> Void)?
    var onEmptySearchChanged: ((Bool) -> Void)?
    var onOpen: ((URL) -> Void)?

    private struct AppEntry: Equatable, Sendable {
        let url: URL
        let name: String
        let iconURL: URL
        let searchNames: [String]
    }

    private struct Item {
        let url: URL
        let icon: CALayer
        let placeholder: CALayer
        let title: CATextLayer
        let iconURL: URL
    }
    private enum Input { case trackpad, mouse }
    private enum TrackpadIntent {
        case pending(delta: CGPoint, since: TimeInterval)
        case horizontal
        case vertical
    }
    private let presentationLayer = CALayer()
    private let pageDotsLayer = CALayer()
    private let strip = CALayer()
    private var items: [Item] = []
    private var hits: [(icon: CGRect, title: CGRect)] = []
    private var mouseDownItem: Int?
    private let pressedShade = CALayer()
    private var dots: [CALayer] = []
    private var link: CADisplayLink?
    #if DEBUG
    private let metricsEnabled = ProcessInfo.processInfo.environment["LAUNCHER_PAGING_METRICS"] == "1"
    private var metrics: (phase: String, maximum: Float, lastTime: CFTimeInterval?,
                          lastOffset: CGFloat?, intervals: [Double], changed: Int)?
    #endif
    private var layoutSize: CGSize?
    private var layoutScale: CGFloat?
    private var entries: [AppEntry] = []
    private var allEntries: [AppEntry] = []
    private var query = ""
    private var pendingEntries: [AppEntry]?
    private var scanTask: Task<Void, Never>?
    private var iconCache: [URL: CGImage] = [:]
    private var requestedIcons: Set<URL> = []
    private var presentationInMotion = false
    private var settling = false
    private var queuedWheelTurns: [Int] = []
    private var springStart: (time: CFTimeInterval, distance: CGFloat, velocity: CGFloat, omega: CGFloat)?
    private var trackpadIntent: TrackpadIntent?
    private var generation = 0
    private var input: Input?
    private var target = 0
    private var raw: CGFloat = 0
    private var visible: CGFloat = 0
    private var start: CGFloat = 0
    private var samples: [(time: TimeInterval, x: CGFloat)] = []
    private var mouseStart: CGPoint?
    private var mouseClickAllowed = false
    private var mouseLast: CGPoint = .zero
    private var lastWheel: TimeInterval = -.infinity
    private let columns = 7
    private let rows = 5
    private var width: CGFloat { max(1, bounds.width) }
    private var pageCount: Int { max(1, (items.count + columns * rows - 1) / (columns * rows)) }
    private var maxOffset: CGFloat { CGFloat(pageCount - 1) * width }
    private var frameRate: CAFrameRateRange {
        let maximum = Float(
            max(
                1, window?.screen?.maximumFramesPerSecond
                ?? NSScreen.main?.maximumFramesPerSecond ?? 60
            )
        )

        return .init(minimum: maximum, maximum: maximum, preferred: maximum)
    }

    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer()
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        presentationLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        root.addSublayer(presentationLayer)
        root.addSublayer(pageDotsLayer)
        presentationLayer.addSublayer(strip)

    }

    nonisolated private static func scanApps() -> [AppEntry] {
        let manager = FileManager.default
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities"]
        let urls = folders.flatMap { path -> [URL] in
            (try? manager.contentsOfDirectory(at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: nil)) ?? []
        }

        let names = urls.compactMap { entry -> AppEntry? in
            let values = try? entry.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey, .isDirectoryKey])
            let isAlias = values?.isAliasFile == true && values?.isSymbolicLink != true
            // 替身やリンクの参照先には、ユーザーが開くまでアクセスしない。
            if isAlias || values?.isSymbolicLink == true {
                guard isAlias || entry.pathExtension.lowercased() == "app" else { return nil }
                let name = entry.deletingPathExtension().lastPathComponent
                return AppEntry(url: entry, name: name, iconURL: entry, searchNames: [name])
            }
            guard entry.pathExtension.lowercased() == "app", values?.isDirectory == true else { return nil }
            let target = entry
            let name = manager.displayName(atPath: entry.path)
            let bundle = Bundle(url: target)
            var searchNames = [name, target.deletingPathExtension().lastPathComponent]
            let nameKeys = ["CFBundleDisplayName", "CFBundleName"]
            for key in nameKeys {
                if let value = bundle?.object(forInfoDictionaryKey: key) as? String { searchNames.append(value) }
                if let value = bundle?.infoDictionary?[key] as? String { searchNames.append(value) }
            }
            searchNames += bundle?.infoDictionary?["CFBundleAlternateNames"] as? [String] ?? []

            for language in ["en", "ja"] {
                if let url = bundle?.url(forResource: "InfoPlist", withExtension: "strings",
                                         subdirectory: nil, localization: language),
                   let names = NSDictionary(contentsOf: url) as? [String: String] {
                    searchNames += nameKeys.compactMap { names[$0] }
                }
            }
            // 一部のシステムアプリは別言語の名前をバンドルに公開していない。
            if bundle?.bundleIdentifier == "com.apple.Passwords" {
                searchNames += ["パスワード", "Passwords"]
            }
            return AppEntry(url: target, name: name, iconURL: target, searchNames: searchNames)
        }

        return names.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.iconURL.path < $1.iconURL.path
        }
    }

    func refreshApps() {
        scanTask?.cancel()
        pendingEntries = nil
        scanTask = Task.detached(priority: .utility) { [weak self] in
            let entries = Self.scanApps()
            guard !Task.isCancelled else { return }
            await self?.receiveApps(entries)
        }
    }

    private func receiveApps(_ scanned: [AppEntry]) {
        guard !Task.isCancelled else { return }
        allEntries = scanned
        let installed = Set(scanned.map(\.iconURL))
        iconCache = iconCache.filter { installed.contains($0.key) }
        updateResults()
    }

    func setSearchQuery(_ query: String) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        finishImmediately()
        target = 0
        place(at: 0)
        updateDots()
        updateResults()
    }

    func openFirstSearchResult() {
        guard !query.isEmpty, pendingEntries == nil, let first = entries.first else { return }
        onOpen?(first.url)
    }

    private static func normalizeSearchName(_ text: String) -> String {
        let folded = text.folding(options: [.widthInsensitive], locale: Locale(identifier: "ja"))
        return folded.applyingTransform(.hiraganaToKatakana, reverse: false) ?? folded
    }

    private func updateResults() {
        let normalizedQuery = Self.normalizeSearchName(query)
        let results = query.isEmpty ? allEntries : allEntries.filter { entry in
            entry.searchNames.contains { Self.normalizeSearchName($0).localizedStandardContains(normalizedQuery) }
        }
        onEmptySearchChanged?(!query.isEmpty && results.isEmpty)
        pendingEntries = results == entries ? nil : results
        applyPendingApps()
    }

    func setPresentationInMotion(_ inMotion: Bool) {
        presentationInMotion = inMotion
        if !inMotion { applyPendingApps() }
    }

    private func applyPendingApps() {
        guard !presentationInMotion, !settling, input == nil,
              mouseStart == nil, trackpadIntent == nil, let pendingEntries else { return }
        self.pendingEntries = nil
        for item in items {
            item.icon.removeFromSuperlayer()
            item.title.removeFromSuperlayer()
        }
        entries = pendingEntries
        items = entries.map { entry in
            let (url, name, iconURL) = (entry.url, entry.name, entry.iconURL)
            let icon = CALayer()
            let title = CATextLayer()
            for layer in [icon, title] {
                layer.shadowOpacity = 0
                layer.shouldRasterize = false
                layer.allowsEdgeAntialiasing = false
            }

            let placeholder = CALayer()
            placeholder.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            placeholder.cornerCurve = .continuous
            if let image = iconCache[iconURL] {
                icon.contents = image
            } else {
                icon.addSublayer(placeholder)
            }
            title.string = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
            title.font = NSFont.systemFont(ofSize: 13)
            title.fontSize = 13
            title.alignmentMode = .center
            title.truncationMode = .end
            title.foregroundColor = NSColor.white.cgColor
            strip.addSublayer(icon)
            strip.addSublayer(title)
            return Item(url: url, icon: icon, placeholder: placeholder, title: title, iconURL: iconURL)
        }

        for dot in dots { dot.removeFromSuperlayer() }
        dots.removeAll()
        target = min(target, pageCount - 1)
        for _ in 0..<pageCount {
            let dot = CALayer()
            dot.cornerRadius = 4
            pageDotsLayer.addSublayer(dot)
            dots.append(dot)
        }
        layoutSize = nil
        needsLayout = true
        layoutSubtreeIfNeeded()
        loadIconsIfNeeded()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
        if window == nil { finishImmediately() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        guard bounds.width > 0, bounds.height > 0,
              layoutSize != bounds.size || layoutScale != scale else { return }
        finishImmediately()
        layoutSize = bounds.size
        layoutScale = scale
        let height = bounds.height
        let margin = width * 0.08
        let cellWidth = (width - margin * 2) / CGFloat(columns)
        let cellHeight = height * 0.78 / CGFloat(rows)
        let size = min(128, min(cellWidth, cellHeight) * 0.62)
        // A 256px image covers the largest 128pt icon at Retina scale.
        // Keep it on the layer across display and Space changes.
        hits.removeAll(keepingCapacity: true)

        withoutActions {
            presentationLayer.bounds = CGRect(origin: .zero, size: bounds.size)
            presentationLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)

            for (index, item) in items.enumerated() {
                let page = index / (columns * rows)
                let slot = index % (columns * rows)
                let x = CGFloat(page) * width + margin + CGFloat(slot % columns) * cellWidth
                let y = height * 0.878 - CGFloat(slot / columns + 1) * cellHeight
                item.icon.frame = CGRect(
                    x: x + (cellWidth - size) / 2,
                    y: y + cellHeight - size - 8,
                    width: size, height: size
                )

                // Standard macOS icons leave transparent space around the tile.
                let inset = size * 0.09
                item.placeholder.frame = item.icon.bounds.insetBy(dx: inset, dy: inset)
                item.placeholder.cornerRadius = item.placeholder.bounds.width * 0.22
                item.icon.contentsScale = scale
                item.title.contentsScale = scale
                item.title.frame = CGRect(
                    x: x + 4,
                    y: item.icon.frame.minY - 24,
                    width: max(0, cellWidth - 8),
                    height: 18
                )

                let label = (item.title.string as? String ?? "") as NSString
                let labelWidth = min(item.title.frame.width, ceil(label.size(withAttributes: [
                    .font: NSFont.systemFont(ofSize: item.title.fontSize)
                ]).width))

                let labelBounds = CGRect(
                    x: item.title.frame.midX - labelWidth / 2,
                    y: item.title.frame.minY,
                    width: labelWidth,
                    height: item.title.frame.height
                )
                hits.append((item.icon.frame, labelBounds))
            }

            for (index, dot) in dots.enumerated() {
                let center = CGFloat(index) - CGFloat(pageCount - 1) / 2
                dot.frame = CGRect(x: width / 2 + center * 20 - 4, y: height * 0.06, width: 8, height: 8)
            }
            updateDots()
            place(at: CGFloat(target) * width)
        }
    }

    private func loadIconsIfNeeded() {
        let entries = allEntries.filter { iconCache[$0.iconURL] == nil && requestedIcons.insert($0.iconURL).inserted }
        guard !entries.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            for entry in entries {
                let image = Self.bitmap(for: entry.iconURL, pixels: 256)
                await self?.applyIcon(image, for: entry.iconURL)
            }
        }
    }

    private func applyIcon(_ image: CGImage?, for url: URL) {
        guard allEntries.contains(where: { $0.iconURL == url }) else {
            requestedIcons.remove(url)
            return
        }
        guard let image else { return }
        requestedIcons.remove(url)
        iconCache[url] = image
        withoutActions {
            for item in items where item.iconURL == url {
                item.icon.contents = image
                item.placeholder.removeFromSuperlayer()
            }
        }
    }

    func setPresentationProgress(_ progress: CGFloat) {
        if progress > 0 { loadIconsIfNeeded() }
        let scale = 1 + (1 - progress) * 0.15
        presentationLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        let remaining = 1 - min(1, max(0, progress))
        pageDotsLayer.setAffineTransform(CGAffineTransform(translationX: 0, y: -bounds.height * 0.03 * remaining))
    }

    nonisolated private static func bitmap(for url: URL, pixels: Int) -> CGImage? {
        var proposed = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        guard let image = NSWorkspace.shared.icon(forFile: url.path)
            .cgImage(forProposedRect: &proposed, context: nil, hints: nil),
              let context = CGContext(
                data: nil,
                width: pixels,
                height: pixels,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        return context.makeImage()
    }

    private func updateDots() {
        withoutActions {
            for (index, dot) in dots.enumerated() {
                dot.backgroundColor = NSColor.white.withAlphaComponent(index == target ? 1 : 0.35).cgColor
            }
        }
    }

    private func place(at offset: CGFloat) {
        visible = offset
        withoutActions {
            strip.position.x = -offset
        }
    }

    private func displayed(_ offset: CGFloat) -> CGFloat {
        let limit = min(max(offset, 0), maxOffset)
        let excess = offset - limit
        return limit + excess * rubberK / (1 + abs(excess) * rubberK / width)
    }

    private func begin(_ source: Input, at time: TimeInterval) {
        guard !settling, input == nil else { return }
        input = source
        start = visible
        // Convert the visible rubber-band offset back to raw gesture coordinates.
        let limit = min(max(visible, 0), maxOffset)
        let excess = visible - limit
        raw = limit + excess / (rubberK * max(0.001, 1 - abs(excess) / width))
        samples = [(time, raw)]
        startLink(phase: "drag")
    }

    private func startLink(phase: String) {
        #if DEBUG
        if metricsEnabled {
            metrics = (phase, frameRate.maximum, nil, nil, [], 0)
        }
        #endif
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = frameRate
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func move(by delta: CGFloat, at time: TimeInterval) {
        guard delta != 0 else { return }
        raw -= delta
        samples.append((time, raw))
        if samples.count > 64 { samples.removeFirst() }
    }

    @objc private func tick(_ link: CADisplayLink) {
        if input != nil { place(at: displayed(raw)) }
        #if DEBUG
        if let previous = metrics?.lastTime, link.timestamp > previous {
            metrics?.intervals.append(link.timestamp - previous)
        }

        metrics?.lastTime = link.timestamp
        if metrics != nil {
            let offset = presentationOffset() ?? visible
            if let previous = metrics?.lastOffset, abs(previous - offset) > 0.01 {
                metrics?.changed += 1
            }
            metrics?.lastOffset = offset
        }
        #endif
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
        #if DEBUG
        if let metrics {
            let intervals = metrics.intervals.sorted()
            let elapsed = intervals.reduce(0, +)
            if elapsed > 0 {
                let p95 = intervals[Int(Double(intervals.count - 1) * 0.95)] * 1000
                NSLog("Launcher paging: %@ screenMax=%.0fHz callbacks=%.1fHz positionChanges=%.1f/s p95=%.2fms samples=%d",
                      metrics.phase, metrics.maximum,
                      Double(intervals.count) / elapsed, Double(metrics.changed) / elapsed, p95, intervals.count)
            }
        }
        metrics = nil
        #endif
    }

    private func end(at time: TimeInterval, cancelled: Bool) {
        input = nil
        stopLink()
        let recent = samples.filter { time - $0.time <= velocityWindow }
        var velocity: CGFloat = 0
        if !cancelled, let first = recent.first, let last = recent.last, last.time > first.time {
            velocity = (last.x - first.x) / CGFloat(last.time - first.time)
        }

        let offset = displayed(raw)
        place(at: offset)
        let position = offset / width
        let next: Int
        if cancelled || abs(offset - start) < 2 { next = target }
        else if velocity > flickVelocity { next = max(target + 1, Int(floor(position)) + 1) }
        else if velocity < -flickVelocity { next = min(target - 1, Int(ceil(position)) - 1) }
        else { next = Int(position.rounded()) }
        let excess = max(-raw, raw - maxOffset, 0)
        if excess > 0 { velocity *= rubberK / pow(1 + excess * rubberK / width, 2) }
        settle(to: next, velocity: velocity)
    }

    private func settle(to page: Int, velocity: CGFloat = 0, responseScale: CGFloat = 1) {
        guard !settling, input == nil else { return }
        target = min(max(page, 0), pageCount - 1)
        updateDots()
        let from = visible
        let to = CGFloat(target) * width
        let distance = to - from
        guard abs(distance) > 0.5 else {
            place(at: to)
            return
        }

        settling = true
        generation += 1
        let currentGeneration = generation
        let omega = 2 * CGFloat.pi / (response * responseScale)
        let spring = CASpringAnimation(keyPath: "position.x")
        spring.mass = 1
        spring.stiffness = omega * omega
        spring.damping = 2 * omega
        spring.initialVelocity = min(max(velocity / distance, -20), omega)
        spring.beginTime = strip.convertTime(CACurrentMediaTime(), from: nil)
        springStart = (spring.beginTime, distance, spring.initialVelocity * distance, omega)
        spring.fromValue = -from
        spring.toValue = -to
        spring.duration = spring.settlingDuration
        spring.preferredFrameRateRange = frameRate
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGeneration else { return }
                self.stopLink()
                self.visible = to
                self.springStart = nil
                self.settling = false
                self.playNextWheelTurn()
                self.applyPendingApps()
            }
        }

        strip.position.x = -to
        strip.add(spring, forKey: "page")
        CATransaction.commit()
        #if DEBUG
        if metricsEnabled { startLink(phase: "settle") }
        #endif
    }

    private func requestTurn(_ direction: Int) {
        let next = target + direction
        guard input == nil, (0..<pageCount).contains(next) else { return }

        // 臨界減衰ばねの速度を引き継ぎ、表示中の位置から新しいページへ向かう。
        var velocity: CGFloat = 0
        if let spring = springStart {
            let t = CGFloat(max(0, strip.convertTime(CACurrentMediaTime(), from: nil) - spring.time))
            let decay = spring.omega * t
            velocity = (spring.velocity + (spring.omega * spring.distance - spring.velocity) * decay) * exp(-decay)
        }
        takeOverPageAnimation()
        settle(to: next, velocity: velocity, responseScale: 1.25)
        applyPendingApps()
    }

    private func requestWheelTurn(_ direction: Int) {
        guard input == nil else { return }
        queuedWheelTurns.append(direction)
        playNextWheelTurn()
    }

    private func playNextWheelTurn() {
        guard !settling, input == nil else { return }

        while let direction = queuedWheelTurns.first {
            queuedWheelTurns.removeFirst()
            let next = target + direction
            guard (0..<pageCount).contains(next) else { continue }
            settle(to: next)
            if settling { return }
        }
    }

    private func presentationOffset() -> CGFloat? {
        strip.presentation().map { -$0.position.x }
    }

    private func takeOverPageAnimation() {
        guard settling else { return }
        let offset = presentationOffset() ?? visible
        stopLink()

        // Ignore completion callbacks from the animation being removed.
        generation += 1
        springStart = nil
        settling = false
        queuedWheelTurns.removeAll()
        withoutActions {
            place(at: offset)
            strip.removeAnimation(forKey: "page")
        }
    }

    func finishImmediately() {
        generation += 1
        stopLink()
        input = nil
        mouseStart = nil
        mouseDownItem = nil
        setPressedIcon(nil)
        queuedWheelTurns.removeAll()
        trackpadIntent = nil
        springStart = nil
        settling = false
        strip.removeAnimation(forKey: "page")

        place(at: CGFloat(target) * width)
    }

    override func scrollWheel(with event: NSEvent) {
        defer { applyPendingApps() }
        guard event.momentumPhase.isEmpty else {
            if input == .trackpad { end(at: event.timestamp, cancelled: false) }
            trackpadIntent = nil
            return
        }

        if event.phase.isEmpty {
            let delta = event.scrollingDeltaX
            guard input == nil, delta != 0, abs(delta) >= abs(event.scrollingDeltaY),
                  event.timestamp - lastWheel > 0.25 else { return }
            lastWheel = event.timestamp
            requestWheelTurn(delta < 0 ? 1 : -1)
            return
        }

        guard input != .mouse else { return }
        let cancelled = event.phase.contains(.cancelled)
        let ended = event.phase.contains(.ended)
        if event.phase.contains(.began) || (trackpadIntent == nil && event.phase.contains(.changed)) {
            trackpadIntent = .pending(delta: .zero, since: event.timestamp)
        }

        if !cancelled {
            switch trackpadIntent {
                case .pending(var delta, let since):
                    delta.x += event.scrollingDeltaX
                    delta.y += event.scrollingDeltaY

                    if abs(delta.x) >= 6, abs(delta.x) >= abs(delta.y) * 1.3 {
                        takeOverPageAnimation()
                        begin(.trackpad, at: since)
                        trackpadIntent = .horizontal
                        move(by: delta.x, at: event.timestamp)
                    } else if abs(delta.y) >= 6, abs(delta.y) >= abs(delta.x) * 1.3 {
                        trackpadIntent = .vertical
                    } else {
                        trackpadIntent = .pending(delta: delta, since: since)
                    }
                case .horizontal:
                    if input == .trackpad { move(by: event.scrollingDeltaX, at: event.timestamp) }
                case .vertical, nil:
                    break
            }
        }

        if cancelled || ended {
            trackpadIntent = nil
            if input == .trackpad { end(at: event.timestamp, cancelled: cancelled) }
        }
    }

    private func itemIndex(at windowPoint: CGPoint) -> Int? {
        let point = presentationLayer.convert(convert(windowPoint, from: nil), from: layer)
        let contentPoint = CGPoint(x: point.x + visible, y: point.y)

        return hits.firstIndex { $0.icon.contains(contentPoint) || $0.title.contains(contentPoint) }
    }

    private func setPressedIcon(_ index: Int?) {
        withoutActions {
            pressedShade.removeFromSuperlayer()
            guard let index else { return }
            let icon = items[index].icon
            pressedShade.frame = icon.bounds
            pressedShade.backgroundColor = NSColor.black.withAlphaComponent(0.42).cgColor

            if let contents = icon.contents {
                let mask = CALayer()
                mask.frame = pressedShade.bounds
                mask.contents = contents
                pressedShade.mask = mask
                pressedShade.cornerRadius = 0
            } else {
                pressedShade.mask = nil
                let placeholder = items[index].placeholder
                pressedShade.frame = placeholder.frame
                pressedShade.cornerCurve = placeholder.cornerCurve
                pressedShade.cornerRadius = placeholder.cornerRadius
            }
            icon.addSublayer(pressedShade)
        }
    }

    func isEmptyBackground(at windowPoint: CGPoint) -> Bool {
        guard bounds.contains(convert(windowPoint, from: nil)), itemIndex(at: windowPoint) == nil else { return false }
        let dotPoint = pageDotsLayer.convert(convert(windowPoint, from: nil), from: layer)
        return !dots.contains { $0.frame.insetBy(dx: -5, dy: -6).contains(dotPoint) }
    }

    override func mouseDown(with event: NSEvent) {
        mouseStart = nil
        guard input == nil else { return }
        mouseClickAllowed = !settling
        mouseDownItem = mouseClickAllowed ? itemIndex(at: event.locationInWindow) : nil
        setPressedIcon(mouseDownItem)
        mouseStart = event.locationInWindow
        mouseLast = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let mouseStart else { return }
        let point = event.locationInWindow

        if input == nil, abs(point.x - mouseStart.x) > 5 {
            setPressedIcon(nil)
            takeOverPageAnimation()
            begin(.mouse, at: event.timestamp)
            if input == .mouse { move(by: point.x - mouseStart.x, at: event.timestamp) }
        } else if input == .mouse {
            move(by: point.x - mouseLast.x, at: event.timestamp)
        }
        if input == nil {
            setPressedIcon(itemIndex(at: point) == mouseDownItem ? mouseDownItem : nil)
        }
        mouseLast = point
    }

    override func mouseUp(with event: NSEvent) {
        defer { applyPendingApps() }
        guard mouseStart != nil else { return }
        let pressed = mouseDownItem
        mouseDownItem = nil
        setPressedIcon(nil)
        mouseStart = nil
        if input == .mouse {
            end(at: event.timestamp, cancelled: false)
            return
        }

        guard mouseClickAllowed, !settling, input == nil else { return }

        let point = convert(event.locationInWindow, from: nil)
        let dotPoint = pageDotsLayer.convert(point, from: layer)
        if let index = dots.firstIndex(where: { $0.frame.insetBy(dx: -5, dy: -6).contains(dotPoint) }) {
            settle(to: index)
        } else if let pressed, pressed == itemIndex(at: event.locationInWindow) {
            onOpen?(items[pressed].url)
        } else if pressed == nil, itemIndex(at: event.locationInWindow) == nil {
            onDismiss?()
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
            case 53: onDismiss?()
            case 123: requestTurn(-1)
            case 124: requestTurn(1)
            default: super.keyDown(with: event)
        }
    }
}

func withoutActions(_ body: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    body()
    CATransaction.commit()
}
