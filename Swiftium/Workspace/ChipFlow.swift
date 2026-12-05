import SwiftUI

/// Chips left to right, wrapping to the next line. With `fillsLast` the last view (a text field) takes the rest of its line,
/// or a whole new line when less than `minimumLast` is left, and is sized for that width (a vertical field then wraps).
struct ChipFlow: Layout {
    var spacing: CGFloat = 6
    var fillsLast = false
    var minimumLast: CGFloat = 120
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = place(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (frame, view) in zip(place(subviews, width: bounds.width), subviews) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
        }
    }
    private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        return subviews.indices.map { i in
            let view = subviews[i]
            var size = view.sizeThatFits(.unspecified)
            if fillsLast, i == subviews.count - 1, width.isFinite {
                if x > 0, width - x < minimumLast { x = 0; y += row + spacing; row = 0 }
                size = CGSize(width: width - x, height: view.sizeThatFits(.init(width: width - x, height: nil)).height)
            } else if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            defer { x += size.width + spacing; row = max(row, size.height) }
            return CGRect(origin: CGPoint(x: x, y: y), size: size)
        }
    }
}
