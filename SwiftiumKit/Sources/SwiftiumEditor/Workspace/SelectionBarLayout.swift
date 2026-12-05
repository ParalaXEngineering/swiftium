import CoreGraphics

/// The selection bar's view-free metrics: its height, the narrow-bar widths and paddings (the cluster and the row fitting are `ParalaXSwiftUI`'s).
public enum SelectionBarLayout {
    /// The boards' bar heights: the Mac's two 38 pt cluster rows, the iPad's two 52 pt rows (`Main`, `iPad`).
    #if os(macOS)
    public static let height: CGFloat = 132
    #else
    public static let height: CGFloat = 146
    #endif
    /// Below this width the information columns fold into one, and the identity, cluster cells and paddings narrow.
    public static func isNarrow(_ width: CGFloat) -> Bool { width < 720 }
    public static func infoWidth(_ width: CGFloat) -> CGFloat { isNarrow(width) ? 140 : 200 }
    /// Identity column: the name and value lines need little room on a narrow bar.
    public static func identityWidth(_ width: CGFloat) -> CGFloat { isNarrow(width) ? 110 : 190 }
    public static func clusterPadding(_ width: CGFloat) -> CGFloat { isNarrow(width) ? 12 : 16 }
}
