import SwiftiumEditorPCB
import SwiftiumModel
import SwiftUI

/// An editable constraint value: committed on Return or when focus leaves; unchanged text commits nothing. A refused commit
/// shows the saved value again (its reason in the window's banner or the rule dialog).
struct ConstraintField: View {
    let label: String
    let value: String
    var editable = true
    var numeric = true
    var font: Font = .system(size: 12, design: .monospaced)
    let commit: (String) async -> Bool
    @State private var draft = ConstraintDraft()
    @FocusState private var focused: Bool

    var body: some View {
        if editable {
            // Untyped, the field shows the live value at once (a Mac Table cell may never run a `.task` on a single click).
            TextField(label, text: Binding { draft.text ?? value } set: { draft.text = $0 }, prompt: Text("—")).labelsHidden().textFieldStyle(.plain)
                // A Table's selected row sets the row foreground to the selection's white; on this field's own light background
                // that is white on white. Its text colour is the field's, whatever the row.
                .font(font).foregroundStyle(Inspector.text).autocorrectionDisabled()
                .modifier(Numeric(on: numeric))
                .focused($focused).onSubmit(send).onChange(of: focused) { if !focused { send() } }
                .padding(.horizontal, 4).frame(minHeight: Inspector.control - 4)
                .background(Inspector.field, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(focused ? Inspector.accent : Inspector.fieldBorder, lineWidth: focused ? 1.5 : 0.5))
                .accessibilityLabel(label)
        } else {
            Text(value).font(font).accessibilityLabel("\(label), \(value)")
        }
    }

    private func send() { draft.send(value, commit) }

    private struct Numeric: ViewModifier {
        let on: Bool
        func body(content: Content) -> some View { if on { content.numericKeyboard() } else { content } }
    }
}
