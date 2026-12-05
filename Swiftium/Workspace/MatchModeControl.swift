import SwiftiumSession
import SwiftUI

/// Compact Any / Same / Different cycle; numeric ranges remain an explicit menu choice.
struct MatchModeControl: View {
    let name: String
    @Binding var mode: FindSimilar.Mode
    var allowsRange = false
    static func next(_ mode: FindSimilar.Mode) -> FindSimilar.Mode {
        switch mode { case .any: .same; case .same: .different; case .different, .range: .any }
    }
    private var symbol: String {
        switch mode { case .any: "circle.dotted"; case .same: "equal"; case .different: "notequal"; case .range: "arrow.left.and.right" }
    }
    var body: some View {
        Button { mode = Self.next(mode) } label: {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).frame(width: 28, height: 28)
                .background(mode == .any ? Inspector.track : Inspector.tint, in: RoundedRectangle(cornerRadius: 6))
                #if os(iOS)
                .padding(8)
                #else
                .padding(2)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(name): \(mode.rawValue.capitalized). Click to cycle Any, Same, Different.\(allowsRange ? " Range is available in the menu." : "")")
        .accessibilityLabel("Match " + name).accessibilityValue(mode.rawValue.capitalized)
        .contextMenu {
            ForEach(FindSimilar.Mode.allCases.filter { $0 != .range || allowsRange }, id: \.self) { choice in
                Button(choice.rawValue.capitalized) { mode = choice }
            }
        }
    }
}
