import AppKit
import ServiceManagement
import SwiftUI

@MainActor
enum LauncherPreferences {
    static let iconKey = "launcherIcon"
    static let isDevelopment = Bundle.main.bundleIdentifier == "com.makoto.launcher.dev"

    static func configureLoginItem() {
        guard !isDevelopment else { return }
        let service = SMAppService.mainApp
        let status = service.status
        guard status == .notRegistered || status == .notFound else { return }

        do {
            try service.register()
            LauncherDiagnostics.record("login item registration: \(status.rawValue) → \(service.status.rawValue)")
        } catch {
            let failure = error as NSError
            LauncherDiagnostics.record("login item registration failed (status \(status.rawValue), \(failure.domain) \(failure.code)): \(error.localizedDescription)")
        }
    }

    static func icon(_ choice: String) -> NSImage? {
        let name = choice == "launchpad" ? "LegacyLaunchPad" : "AppIcon"
        return Bundle.main.url(forResource: name, withExtension: "icns").flatMap(NSImage.init(contentsOf:))
    }

    static func applyIcon() {
        let choice = UserDefaults.standard.string(forKey: iconKey) ?? "launcher"
        NSApp.applicationIconImage = icon(choice)
    }

    static func restoreFinderIcon() {
        guard UserDefaults.standard.string(forKey: iconKey) == "launchpad" else { return }
        // アプリを上書きすると Finder のカスタムアイコンは失われる。
        if updateFinderIcon("launchpad") == false {
            LauncherDiagnostics.record("could not restore the selected Finder icon")
        }
    }

    static func updateFinderIcon(_ choice: String) -> Bool? {
        guard !isDevelopment,
              !Bundle.main.bundleURL.resolvingSymlinksInPath().path.hasPrefix("/Volumes/") else { return nil }
        let image = choice == "launchpad" ? icon(choice) : nil
        if choice == "launchpad", image == nil { return false }
        return NSWorkspace.shared.setIcon(image, forFile: Bundle.main.bundlePath, options: [])
    }
}

enum LauncherSettingsSection: String, CaseIterable {
    case general, tuning, about

    var title: String {
        switch self {
            case .general: String(localized: "一般")
            case .tuning: String(localized: "操作感の調整")
            case .about: String(localized: "アプリについて")
        }
    }

    var icon: String {
        switch self {
            case .general: "gearshape"
            case .tuning: "slider.horizontal.3"
            case .about: "info.circle"
        }
    }

    var identifier: NSToolbarItem.Identifier { .init(rawValue) }
}

final class LauncherSettingsWindow: NSWindow, NSToolbarDelegate {
    private let selection = LauncherSettingsSelection()

    init(pager: PagerView) {
        super.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        contentView = NSHostingView(rootView: LauncherSettingsView(pager: pager, selection: selection) { [weak self] height in
            self?.resizeToContent(height)
        })
        let toolbar = NSToolbar(identifier: "LauncherSettings")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbarStyle = .preference
        self.toolbar = toolbar
        select(.general)
        setContentSize(NSSize(width: 460, height: 220))
    }

    private func resizeToContent(_ height: CGFloat) {
        guard height.isFinite, height > 0 else { return }
        let current = frame
        let content = contentRect(forFrameRect: current)
        let maximum = (screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        let frameHeight = min(maximum, ceil(height) + current.height - content.height)
        guard abs(frameHeight - current.height) >= 1 else { return }
        var next = current
        next.size.height = frameHeight
        next.origin.y = max(screen?.visibleFrame.minY ?? -.infinity, current.maxY - frameHeight)
        setFrame(next, display: true)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        LauncherSettingsSection.allCases.map(\.identifier)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
        guard let section = LauncherSettingsSection(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = section.title
        item.image = NSImage(systemSymbolName: section.icon, accessibilityDescription: section.title)
        item.target = self
        item.action = #selector(selectToolbarItem(_:))
        return item
    }

    @objc private func selectToolbarItem(_ sender: NSToolbarItem) {
        if let section = LauncherSettingsSection(rawValue: sender.itemIdentifier.rawValue) { select(section) }
    }

    private func select(_ section: LauncherSettingsSection) {
        selection.section = section
        toolbar?.selectedItemIdentifier = section.identifier
        title = section.title
    }
}

@Observable
final class LauncherSettingsSelection {
    var section: LauncherSettingsSection = .general
}

struct LauncherSettingsView: View {
    let pager: PagerView
    let selection: LauncherSettingsSelection
    let onContentHeightChanged: (CGFloat) -> Void
    @AppStorage(LauncherPreferences.iconKey) private var selectedIcon = "launcher"
    @State private var errorMessage: String?
    @State private var loginStatus = SMAppService.mainApp.status

    var body: some View {
        ScrollView {
            Group {
                switch selection.section {
                    case .general: generalSettings
                    case .tuning: PagerTuningView(pager: pager)
                    case .about: about
                }
            }
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                onContentHeightChanged(height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("アプリアイコン").font(.headline)

            HStack(spacing: 16) {
                iconButton("Launcher", choice: "launcher")
                iconButton("LaunchPad", choice: "launchpad")
            }

            if !LauncherPreferences.isDevelopment, loginStatus != .enabled {
                if loginStatus == .notFound || loginStatus == .notRegistered {
                    Button("ログイン項目に追加") {
                        LauncherPreferences.configureLoginItem()
                        loginStatus = SMAppService.mainApp.status
                    }
                }
                Button("ログイン項目の設定を開く") {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }

            if let errorMessage {
                Text(errorMessage).foregroundStyle(.secondary)
            }
            Divider()
            Button("Launcher を終了") {
                NSApp.terminate(nil)
            }
        }
        .padding(18)
    }

    private var about: some View {
        VStack(spacing: 10) {
            if let icon = LauncherPreferences.icon(selectedIcon) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 68, height: 68)
            }

            Text("Launcher").font(.title.bold())
            LabeledContent("バージョン", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
            LabeledContent("作者", value: "Makoto")
            Link("github.com/EKIKOUKA/Launcher", destination: URL(string: "https://github.com/EKIKOUKA/Launcher")!)
        }
        .frame(maxWidth: 300)
        .padding(18)
    }

    private func iconButton(_ title: String, choice: String) -> some View {
        Button {
            selectedIcon = choice
            LauncherPreferences.applyIcon()
            if let updated = LauncherPreferences.updateFinderIcon(choice) {
                errorMessage = updated ? nil : String(localized: "Finder のアイコンを更新できませんでした。")
            }
        } label: {
            Group {
                if let icon = LauncherPreferences.icon(choice) {
                    Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
                }
            }
            .frame(width: 44, height: 44)
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(selectedIcon == choice ? Color.accentColor : .clear, lineWidth: 2)
            }
            .contentShape(Rectangle())
        }
        .help(title)
        .accessibilityLabel(Text(title))
        .buttonStyle(.plain)
        .accessibilityAddTraits(selectedIcon == choice ? .isSelected : [])
    }
}

private struct PagerTuningView: View {
    @AppStorage(GlobalMultitouchGestureMonitor.openingDistanceKey)
    private var openingDistance = GlobalMultitouchGestureMonitor.defaultOpeningDistance
    @AppStorage(GlobalMultitouchGestureMonitor.closingDistanceKey)
    private var closingDistance = GlobalMultitouchGestureMonitor.defaultClosingDistance
    let pager: PagerView
    @State private var response: Double
    @State private var flickVelocity: Double
    @State private var velocityWindow: Double
    @State private var rubberK: Double

    init(pager: PagerView) {
        self.pager = pager
        _response = State(initialValue: pager.response)
        _flickVelocity = State(initialValue: pager.flickVelocity)
        _velocityWindow = State(initialValue: pager.velocityWindow)
        _rubberK = State(initialValue: pager.rubberK)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            control(Text("ばねの周期（秒）"), value: $response, in: 0.15...1.0)
            control(Text("フリックでページを切り替える速度（pt/s）"), value: $flickVelocity, in: 80...1040)
            control(Text("速度の計測区間（秒）"), value: $velocityWindow, in: 0.03...0.30)
            control(Text("端の抵抗"), value: $rubberK, in: 0.05...1.5)
            Divider()
            control(Text("Launcher を完全に表示するまでの移動量（%）"), value: $openingDistance, in: GlobalMultitouchGestureMonitor.distanceRange)
            control(Text("Launcher が完全に消えるまでの移動量（%）"), value: $closingDistance, in: GlobalMultitouchGestureMonitor.distanceRange)
            Text("値が大きいほど、Launcher を完全に表示するには4本指をより深くつまみ、完全に消すにはより大きく広げます。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("初期値に戻す") {
                openingDistance = GlobalMultitouchGestureMonitor.defaultOpeningDistance
                closingDistance = GlobalMultitouchGestureMonitor.defaultClosingDistance
                response = PagerView.defaultResponse
                flickVelocity = 640
                velocityWindow = 0.10
                rubberK = 0.30
            }
        }
        .padding(16)
        .frame(width: 380)
        .onChange(of: response) { _, value in pager.response = value }
        .onChange(of: flickVelocity) { _, value in pager.flickVelocity = value }
        .onChange(of: velocityWindow) { _, value in pager.velocityWindow = value }
        .onChange(of: rubberK) { _, value in pager.rubberK = value }
    }

    private func control(_ label: Text, value: Binding<Double>, in range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                label
                Spacer()
                Text(value.wrappedValue, format: .number.precision(.fractionLength(2)))
                    .monospacedDigit()
            }

            Slider(value: value, in: range) { label }
                .labelsHidden()
        }
    }
}
