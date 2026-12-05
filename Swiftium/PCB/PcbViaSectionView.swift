import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftUI

/// The Via Properties modal's cross-section (right half of the preview well): a dielectric body, one copper bar per copper layer
/// in that layer's display colour, the barrel as two walls over the drilled span and a pad on each spanned layer at the via's
/// diameter. Drawn from `PcbViaSection` only; thickness scales when the stack saves every one, else copper is spaced equally.
struct PcbViaSectionView: View {
    let section: PcbViaSection
    let palette: PCBPalette
    let unit: LengthUnit

    private static let copperHeight: CGFloat = 3, labelBand: CGFloat = 14
    private static let dielectric = Color(red: 0.29, green: 0.36, blue: 0.32), wall = Color(white: 0.82)

    var body: some View {
        Canvas { context, size in
            let top = Self.labelBand, area = max(size.height - 2 * Self.labelBand, 1)
            let spans = Self.spans(section, area: area)
            let cx = size.width / 2, inset: CGFloat = 8
            let maxDiameter = CGFloat(max(section.rows.compactMap(\.padDiameterTicks).max() ?? 0, section.diameterTicks, 1))
            let scale = (size.width - 2 * inset) * 0.5 / maxDiameter
            let radius = CGFloat(section.rows.compactMap(\.padDiameterTicks).max() ?? section.diameterTicks) * scale / 2, hole = max(CGFloat(section.holeTicks) * scale / 2, 0.5)
            // Body behind everything between the outer copper layers.
            if let first = spans.first, let last = spans.last {
                context.fill(Path(CGRect(x: inset, y: top + first.lowerBound, width: size.width - 2 * inset, height: last.upperBound - first.lowerBound)), with: .color(Self.dielectric))
            }
            for (i, row) in section.rows.enumerated() {
                let y = top + spans[i].lowerBound, h = spans[i].upperBound - spans[i].lowerBound
                if row.kind == .dielectric {
                    context.fill(Path(CGRect(x: inset, y: y, width: size.width - 2 * inset, height: h)), with: .color(Self.dielectric.opacity(0.6)))
                    continue
                }
                let c = row.layer.map { palette.color(for: $0) } ?? SIMD3<Float>(repeating: 0.75)
                let color = Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
                // The layer's copper beside the via, and the pad where the drill passes.
                context.fill(Path(CGRect(x: inset, y: y, width: size.width - 2 * inset, height: h)), with: .color(color.opacity(0.35)))
                if let d = row.padDiameterTicks {
                    let r = CGFloat(d) * scale / 2
                    context.fill(Path(CGRect(x: cx - r, y: y - 0.5, width: 2 * r, height: h + 1)), with: .color(color))
                }
            }
            // Barrel walls from the start layer's top to the end layer's bottom, over the hole.
            let from = top + spans[section.startRow].lowerBound, to = top + spans[section.endRow].upperBound
            // The drill is open: the hole interior shows the board, not the pads' copper.
            context.fill(Path(CGRect(x: cx - hole, y: from, width: 2 * hole, height: to - from)), with: .color(Color(red: 0.07, green: 0.08, blue: 0.09)))
            for x in [cx - hole, cx + hole - 1.5] { context.fill(Path(CGRect(x: x, y: from, width: 1.5, height: to - from)), with: .color(Self.wall)) }
            // Mask caps over a tented side's outer pad.
            if section.tentedTop, section.startRow == 0 { context.fill(Path(CGRect(x: cx - radius - 2, y: from - 3, width: 2 * radius + 4, height: 2)), with: .color(.green.opacity(0.8))) }
            if section.tentedBottom, section.endRow == section.rows.count - 1 { context.fill(Path(CGRect(x: cx - radius - 2, y: to + 1, width: 2 * radius + 4, height: 2)), with: .color(.green.opacity(0.8))) }
            func label(_ text: String, y: CGFloat) {
                context.draw(Text(text).font(.system(size: 9, weight: .semibold, design: .monospaced)).foregroundStyle(.secondary), at: CGPoint(x: cx, y: y), anchor: .center)
            }
            if let first = section.rows.first(where: { $0.kind == .copper }), let last = section.rows.last(where: { $0.kind == .copper }) {
                label(first.label, y: Self.labelBand / 2); label(last.label, y: size.height - Self.labelBand / 2)
            }
        }
        .accessibilityElement().accessibilityLabel(summary).accessibilityIdentifier("pcb-via-section")
    }

    /// "Via cross-section: Top Layer to Bottom Layer, 4 copper layers, diameter 0.6 mm, hole 0.3 mm"
    var summary: String {
        let start = section.rows[section.startRow].name, end = section.rows[section.endRow].name
        return "Via cross-section: \(start) to \(end), \(section.copperCount) copper layers, diameter \(PropertyFormat.length(section.diameterTicks, unit)), hole \(PropertyFormat.length(section.holeTicks, unit))"
            + (section.tentedTop ? ", tented top" : "") + (section.tentedBottom ? ", tented bottom" : "")
            + (section.perLayerDiameters ? ", per-layer diameters shown, read-only" : "")
    }

    /// Each row's vertical extent in `area` points. Every row saves a thickness: all scaled by it (copper kept at least
    /// `copperHeight` tall, the rest shrunk to fit). Otherwise copper bars are a fixed height and the dielectrics share the rest
    /// equally; without dielectric rows the copper layers are spaced equally.
    static func spans(_ section: PcbViaSection, area: CGFloat) -> [Range<CGFloat>] {
        let rows = section.rows, copper = section.copperCount
        // Copper never takes more than half of the area, so the minimum heights always fit.
        let copperHeight = min(Self.copperHeight, area / CGFloat(2 * max(copper, 1)))
        var heights: [CGFloat], gap: CGFloat = 0
        if section.thicknessKnown {
            let total = rows.reduce(0) { $0 + CGFloat($1.thicknessTicks ?? 0) }
            heights = rows.map { CGFloat($0.thicknessTicks ?? 0) / total * area }
            // Floor the copper, then take the difference from the dielectrics so the stack still fills `area`.
            let lacking = zip(rows, heights).reduce(CGFloat(0)) { $0 + ($1.0.kind == .copper ? max(copperHeight - $1.1, 0) : 0) }
            let dielectric = zip(rows, heights).reduce(CGFloat(0)) { $0 + ($1.0.kind == .copper ? 0 : $1.1) }
            let shrink = dielectric > 0 ? max(dielectric - lacking, 0) / dielectric : 1
            heights = zip(rows, heights).map { $0.0.kind == .copper ? max($0.1, copperHeight) : $0.1 * shrink }
        } else {
            let free = max(area - copperHeight * CGFloat(copper), 0), count = rows.count - copper
            heights = rows.map { $0.kind == .copper ? copperHeight : free / CGFloat(max(count, 1)) }
            gap = count == 0 ? free / CGFloat(max(copper - 1, 1)) : 0
        }
        // Whatever the floors added, the stack never exceeds the area.
        let sum = heights.reduce(0, +) + gap * CGFloat(max(copper - 1, 0))
        if sum > area, sum > 0 { heights = heights.map { $0 * area / sum }; gap *= area / sum }
        var y: CGFloat = 0
        return zip(rows, heights).map { row, h in
            defer { y += h + (row.kind == .copper ? gap : 0) }
            return y..<(y + max(h, 0))
        }
    }
}
