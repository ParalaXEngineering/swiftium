import CoreGraphics

/// Place Part's column rule: three columns from `threeColumnsFrom`; then the detail below the results; under 700 the
/// sidebar becomes the table menu. The modal size rule is `ModalLayout` in ParalaXSwiftUI, which this package does not import.
public enum PartPickerLayout: Sendable {
    case threeColumns, detailBelow, tableMenu

    /// Equals ParalaXSwiftUI's `ModalLayout.placePart.stackedBelow` (an app test pins it).
    public static let threeColumnsFrom: CGFloat = 1000

    public static func columns(for width: CGFloat) -> PartPickerLayout {
        width >= threeColumnsFrom ? .threeColumns : width >= 700 ? .detailBelow : .tableMenu
    }
}
