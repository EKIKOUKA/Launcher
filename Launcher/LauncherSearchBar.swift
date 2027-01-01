import AppKit
import SwiftUI

@MainActor
@Observable
final class LauncherSearchState {
    var query = "" {
        didSet {
            if query != oldValue {
                onQueryChanged?(query)
            }
        }
    }
    var isFocused = false
    var onQueryChanged: ((String) -> Void)?
    var onSettings: (() -> Void)?
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?

    func clear() {
        query = ""
    }
}

struct LauncherSearchBar: View {
    @Bindable var state: LauncherSearchState

    var body: some View {
        HStack {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                LiveSearchField(state: state)
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
            .frame(height: 40)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { state.isFocused = true })

            Button {
                state.onSettings?()
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17, weight: .regular))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("設定"))
            .help(Text("設定"))
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .frame(height: 40)
        .glassEffect(.regular, in: .capsule)
    }
}

private struct LiveSearchField: NSViewRepresentable {
    @Bindable var state: LauncherSearchState

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        let cell = SearchFieldCell(textCell: "")
        cell.isEditable = true
        cell.isSelectable = true
        cell.isBordered = false
        cell.drawsBackground = false
        cell.usesSingleLineMode = true
        cell.font = .systemFont(ofSize: NSFont.systemFontSize)
        cell.textColor = .labelColor
        field.cell = cell
        field.focusRingType = .none
        field.placeholderString = String(localized: "アプリを検索")
        field.setAccessibilityLabel(field.placeholderString)
        field.delegate = context.coordinator
        cell.editor.onMarkedTextChanged = { [weak state] text in state?.query = text }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        if let editor = field.currentEditor() as? NSTextView {
            if !editor.hasMarkedText(), editor.string != state.query { editor.string = state.query }
        } else {
            if field.stringValue != state.query { field.stringValue = state.query }
            if state.isFocused {
                DispatchQueue.main.async { [weak field, weak state] in
                    guard state?.isFocused == true, let field, field.currentEditor() == nil else { return }
                    field.window?.makeFirstResponder(field)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let state: LauncherSearchState

        init(state: LauncherSearchState) { self.state = state }

        func controlTextDidBeginEditing(_ notification: Notification) { state.isFocused = true }
        func controlTextDidEndEditing(_ notification: Notification) { state.isFocused = false }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            state.query = field.currentEditor()?.string ?? field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if command == #selector(NSResponder.insertNewline(_:)) {
                state.onSubmit?()
                return true
            }
            if command == #selector(NSResponder.cancelOperation(_:)) {
                if state.query.isEmpty { state.onCancel?() }
                else { state.clear() }
                return true
            }
            return false
        }
    }
}

private final class SearchFieldCell: NSTextFieldCell {
    let editor = SearchFieldEditor()

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        editor.isFieldEditor = true
        return editor
    }
}

private final class SearchFieldEditor: NSTextView {
    var onMarkedTextChanged: ((String) -> Void)?

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextChanged?(self.string)
    }
}
