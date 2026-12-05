import CoreGraphics
import SwiftUI
import SwiftiumEditor

/// The chooser's popover content (iPad and Mac). A tap or Return picks the row; hovering a row (pointer) or the arrow keys highlight its
/// object on the board; Escape or a tap outside picks nothing. Thumbnails render lazily per visible row.
struct PickChooser: View {
    let choices: [PickChoice]
    let close: @MainActor () -> Void
    @State private var current: Int?
    @FocusState private var focused: Bool
    static let rowHeight: CGFloat = 64

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(choices.indices, id: \.self) { i in
                        Button { pick(i) } label: { PickRow(choice: choices[i], current: current == i) }
                            .buttonStyle(.plain)
                            .onHover { inside in if inside { current = i } else if current == i { current = nil } }
                            .accessibilityLabel(choices[i].accessibilityLabel)
                            .accessibilityIdentifier("pick-row-\(i)")
                            .id(i)
                    }
                }
                .padding(4)
            }
            .onChange(of: current) { _, i in
                if let i { choices[i].highlight?(true); proxy.scrollTo(i) } else { choices.first?.highlight?(false) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pick-chooser")
        .focusable().focusEffectDisabled().focused($focused)
        .onAppear { focused = true }
        .onDisappear { choices.first?.highlight?(false) }
        .onKeyPress(.downArrow) { current = min(choices.count - 1, (current ?? -1) + 1); return .handled }
        .onKeyPress(.upArrow) { current = max(0, (current ?? choices.count) - 1); return .handled }
        .onKeyPress(.return) { if let current { pick(current) }; return .handled }
        .onKeyPress(.escape) { close(); return .handled }
    }

    private func pick(_ i: Int) { choices.first?.highlight?(false); close(); choices[i].select() }
}

private struct PickRow: View {
    let choice: PickChoice
    let current: Bool
    @State private var image: CGImage?

    var body: some View {
        HStack(spacing: 10) {
            if choice.thumbnail != nil {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    if let image { Image(decorative: image, scale: 2).resizable().clipShape(RoundedRectangle(cornerRadius: 6)) }
                }
                .frame(width: 56, height: 56)
                .task { image = await choice.thumbnail?() }
            }
            VStack(alignment: .leading, spacing: 2) {
                if let icon = choice.icon { Label(choice.name, icon: icon).font(.callout.weight(.medium)) } else { Text(choice.name).font(.callout.weight(.medium)) }
                if let detail = choice.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .frame(height: PickChooser.rowHeight)
        .background(current ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
    }
}
