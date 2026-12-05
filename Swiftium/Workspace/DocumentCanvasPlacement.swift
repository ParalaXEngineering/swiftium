import CoreGraphics

extension DocumentCanvas {
    /// The popup's centre: its top-left corner under the pointer, kept inside the canvas; centred without a pointer.
    static func center(of size: CGSize, at anchor: CGPoint?, in canvas: CGSize) -> CGPoint {
        guard let anchor else { return .init(x: canvas.width / 2, y: canvas.height / 2) }
        return .init(x: max(size.width / 2, min(anchor.x + size.width / 2, canvas.width - size.width / 2)),
                     y: max(size.height / 2, min(anchor.y + size.height / 2, canvas.height - size.height / 2)))
    }
    /// A submenu's centre: right of its menu (left when it does not fit), its top at the submenu's row, kept inside the canvas.
    static func cascade(_ size: CGSize, beside menu: CGRect, row: CGFloat, in canvas: CGSize) -> CGPoint {
        .init(x: menu.maxX + size.width <= canvas.width ? menu.maxX + size.width / 2 : max(size.width / 2, menu.minX - size.width / 2),
              y: max(size.height / 2, min(menu.minY + row + size.height / 2, canvas.height - size.height / 2)))
    }
}
