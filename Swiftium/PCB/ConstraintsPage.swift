import SwiftUI

/// A page's inline filter row (Constraint Manager, BOM): `extra` (such as the Constraint Manager's focus chip), the filter
/// field and a clear button while it holds text.
struct InlineFilterBar<Extra: View>: View {
    let prompt: String
    @Binding var text: String
    let identifier: String
    @ViewBuilder var extra: () -> Extra

    var body: some View {
        HStack(spacing: 8) {
            extra()
            TextField(prompt, text: $text).textFieldStyle(.roundedBorder).frame(maxWidth: 280).accessibilityIdentifier(identifier)
            if !text.isEmpty { Button("Clear Filter", systemImage: "xmark.circle.fill") { text = "" }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(Inspector.label) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal).padding(.vertical, 8)
    }
}

extension InlineFilterBar where Extra == EmptyView {
    init(prompt: String, text: Binding<String>, identifier: String) { self.init(prompt: prompt, text: text, identifier: identifier) { EmptyView() } }
}

/// The boards' capsule segmented control: a translucent capsule, the selected segment white with a shadow, 12 pt text.
/// Accessibility sees a native segmented picker.
struct ConstraintsPillSegmented: View {
    let title: String
    let options: [String]
    @Binding var selection: String
    #if os(macOS)
    private let height: CGFloat = 26
    #else
    private let height: CGFloat = 32
    #endif

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let on = option == selection
                Button { selection = option } label: {
                    Text(option).font(.system(size: 12, weight: on ? .semibold : .regular)).foregroundStyle(Inspector.text)
                        .padding(.horizontal, 12).frame(height: height)
                        .background(on ? Inspector.segment : .clear, in: Capsule())
                        .shadow(color: .black.opacity(on ? 0.14 : 0), radius: 1.5, y: 1)
                        .contentShape(Capsule())
                }.buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Inspector.track, in: Capsule())
        .accessibilityRepresentation {
            Picker(title, selection: $selection) { ForEach(options, id: \.self) { Text($0).tag($0) } }.pickerStyle(.segmented)
        }
    }
}

/// An 11 pt semibold secondary section title (the boards' "Profils", "Par couche").
struct ConstraintsSectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label) }
}
