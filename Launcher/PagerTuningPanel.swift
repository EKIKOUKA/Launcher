import AppKit
import SwiftUI

@MainActor
final class PagerTuningPanel {
    private let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 380, height: 330),
        styleMask: [.titled, .closable, .utilityWindow],
        backing: .buffered,
        defer: false
    )

    init(pager: PagerView) {
        panel.title = String(localized: "操作感の調整")
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        panel.contentView = NSHostingView(rootView: PagerTuningView(pager: pager))
    }

    func hide() { panel.orderOut(nil) }

    func toggle(on screen: NSScreen?) {
        if panel.isVisible {
            hide()
            return
        }

        if let frame = screen?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - panel.frame.width - 16, y: frame.maxY - 16))
        }
        panel.orderFrontRegardless()
    }
}

private struct PagerTuningView: View {
    let pager: PagerView
    @State private var response = PagerView.defaultResponse
    @State private var flickVelocity = 640.0
    @State private var velocityWindow = 0.10
    @State private var rubberK = 0.30

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            control(Text("ばねの周期（秒）"), value: $response, in: 0.15...1.0)
            control(Text("フリックでページを切り替える速度（pt/s）"), value: $flickVelocity, in: 80...1040)
            control(Text("速度の計測区間（秒）"), value: $velocityWindow, in: 0.03...0.30)
            control(Text("端の抵抗"), value: $rubberK, in: 0.05...1.5)
            Button("初期値に戻す") {
                response = PagerView.defaultResponse
                flickVelocity = 640
                velocityWindow = 0.10
                rubberK = 0.30
            }
        }
        .padding(16)
        .frame(width: 380)
        .onChange(of: response, initial: true) { _, value in pager.response = value }
        .onChange(of: flickVelocity, initial: true) { _, value in pager.flickVelocity = value }
        .onChange(of: velocityWindow, initial: true) { _, value in pager.velocityWindow = value }
        .onChange(of: rubberK, initial: true) { _, value in pager.rubberK = value }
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
