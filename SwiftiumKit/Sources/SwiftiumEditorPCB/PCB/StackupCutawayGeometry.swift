import Foundation
import SwiftiumModel
import SwiftiumSession
import CoreGraphics

/// The cut-away's layout in view points, computed once per size, mode and selection (top to bottom, any layer count): each row a
/// slab, in 3D stepped back so every row's top face shows, in a section stacked flat. 3D and Section give copper and thin rows a
/// minimum height and share the rest among dielectrics by thickness; 1:1 is to scale. Later overlays (impedance, drill spans)
/// draw on these slabs.
public struct StackupCutawayGeometry {
    public enum Mode: String, CaseIterable, Identifiable, Sendable {
        case iso = "3D", section = "Section", scale = "1:1"
        public var id: Self { self }
    }
    public struct Slab {
        public let id: PcbLayerStack.Layer.ID
        public let kind: PcbLayerStack.Kind
        public let height: CGFloat
        /// Visible faces: in 3D top, front and side; a section's one rectangle.
        public let faces: [[CGPoint]]
        /// A signal row's copper traces: stripes on the top face and cuts through the front.
        public let traces: [[CGPoint]]
        /// Where its label's leader starts: the top face's right corner in 3D, the right edge's middle in a section.
        public let anchor: CGPoint
        public var frame: CGRect {
            let points = faces.joined()
            let xs = points.map(\.x), ys = points.map(\.y)
            guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return .zero }
            return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }
    }
    public struct Label: Equatable {
        public let id: PcbLayerStack.Layer.ID
        public let anchor: CGPoint
        /// The pill's leading edge, vertically centred.
        public let pill: CGPoint
    }

    /// A profile row drawn on its layer (the Impedances page): its trace or pair, W and S pills, h1/h2 dimensions to the
    /// reference copper, whose labels say "ref.". Not to scale except in 1:1.
    public struct Overlay: Equatable {
        public var layer: PcbLayerStack.Layer.ID
        /// Saved width and gap, mm; a gap only for a pair.
        public var width: Double, gap: Double?
        public var referenceAbove: PcbLayerStack.Layer.ID?, referenceBelow: PcbLayerStack.Layer.ID?
        /// Pill texts.
        public var w: String, s: String?, h1: String?, h2: String?
    }
    /// A via type drawn through its span (the Drills page): the drilled barrel from its start row's top to its end row's
    /// bottom and pads on both end rows, with hole and pad pills. Not to scale except in 1:1.
    public struct ViaOverlay: Equatable {
        public var start: PcbLayerStack.Layer.ID, end: PcbLayerStack.Layer.ID
        /// mm.
        public var hole: Double, pad: Double
        public var holeText: String, padText: String
        public init(start: PcbLayerStack.Layer.ID, end: PcbLayerStack.Layer.ID, hole: Double, pad: Double, holeText: String, padText: String) {
            self.start = start; self.end = end; self.hole = hole; self.pad = pad; self.holeText = holeText; self.padText = padText
        }
    }
    public struct Pill: Equatable {
        public let text: String
        public let centre: CGPoint
    }

    public static let labelColumn: CGFloat = 132, leader: CGFloat = 20, labelSpacing: CGFloat = 20, pillHeight: CGFloat = 18
    public static let copperMinimum: CGFloat = 4, thinMinimum: CGFloat = 2.5, dielectricMinimum: CGFloat = 8
    /// Room left of the 3D stack for the h1/h2 pills when an overlay is drawn.
    public static let overlayLeading: CGFloat = 56

    public let mode: Mode
    /// Top to bottom, one per stack row.
    public let slabs: [Slab]
    /// The labelled rows, top to bottom: copper rows and the selected one, thinned to `labelSpacing`.
    public let labels: [Label]
    /// 1:1: copper rows drawn thinner than one point.
    public let thinCopper: Int
    /// The overlay's traces (3D: each a top stripe and a front cut), W/S/h pills, dimension lines and reference rows.
    public let overlayTraces: [[CGPoint]]
    public let pills: [Pill]
    public let dimensions: [[CGPoint]]
    public let references: Set<PcbLayerStack.Layer.ID>
    /// The via overlay's barrel and its two pads (one when the span is one row).
    public let barrel: [CGPoint]?
    public let viaPads: [[CGPoint]]

    public init(layers: [PcbLayerStack.Layer], mode: Mode, size: CGSize, selected: PcbLayerStack.Layer.ID?, overlay: Overlay? = nil, via: ViaOverlay? = nil) {
        self.mode = mode
        let pad: CGFloat = 16, c = cos(CGFloat.pi / 6), s: CGFloat = 0.5
        let leading = (overlay != nil || via != nil) && mode == .iso ? Self.overlayLeading : 0
        let span = via.flatMap { v in layers.firstIndex { $0.id == v.start }.flatMap { i in layers.firstIndex { $0.id == v.end }.map { (min(i, $0), max(i, $0)) } } }
        var barrel: [CGPoint]?, viaPads: [[CGPoint]] = []
        /// The hole and pad pills beside the pad edge `x` (left in 3D, right in a section), the hole one at least a pill apart;
        /// a pair pushed past the bottom moves up together, inside the view.
        func viaPills(_ v: ViaOverlay, x: CGFloat, padY: CGFloat, holeY: CGFloat, pills: inout [Pill]) {
            var (pad, hole) = (padY, abs(holeY - padY) < 18 ? padY + 18 : holeY)
            let over = max(pad, hole) - (size.height - 9)
            if over > 0 { pad -= over; hole -= over }
            pills.append(Pill(text: v.padText, centre: CGPoint(x: x, y: pad)))
            pills.append(Pill(text: v.holeText, centre: CGPoint(x: x, y: hole)))
        }
        let w = max(size.width - 2 * pad - Self.labelColumn - leading, 40), h = max(size.height - 2 * pad, 40)
        let row = overlay.flatMap { o in layers.firstIndex { $0.id == o.layer } }
        var slabs: [Slab] = [], traces: [[CGPoint]] = [], pills: [Pill] = [], dimensions: [[CGPoint]] = []
        /// The trace or pair's width across, mm.
        func across(_ o: Overlay) -> Double { o.gap.map { 2 * o.width + $0 } ?? o.width }
        /// The overlay's widths: at the thicknesses' scale in 1:1 (`perMm`), else the pair spans `span` points.
        func scaled(_ o: Overlay, span: CGFloat, perMm: CGFloat?) -> (w: CGFloat, s: CGFloat) {
            let k = perMm ?? span / max(across(o), 1e-9)
            return (o.width * k, (o.gap ?? 0) * k)
        }
        if mode == .iso {
            // The board's proportions: depth 0.53 and stack height 0.87 of the bottom row's length, the top row 0.4 of it.
            let a = min(w / (1.53 * c), h / (0.87 + 1.53 * s)), b = 0.53 * a, shortest = 0.4 * a
            let heights = Self.heights(layers, mode: mode, total: 0.87 * a), z = heights.reduce(0, +)
            let ox = (size.width - (a + b) * c - Self.labelColumn + leading) / 2 + b * c, oy = (size.height - z - (a + b) * s) / 2
            func p(_ x: CGFloat, _ y: CGFloat, _ height: CGFloat) -> CGPoint { CGPoint(x: ox + (x - y) * c, y: oy + (x + y) * s + z - height) }
            var top = z, lengths: [CGFloat] = [], tops: [CGFloat] = [], bottoms: [CGFloat] = []
            for (i, layer) in layers.enumerated() {
                let length = layers.count > 1 ? shortest + (a - shortest) * CGFloat(i) / CGFloat(layers.count - 1) : a
                let zt = top, zb = top - heights[i]
                top = zb
                lengths.append(length); tops.append(zt); bottoms.append(zb)
                var stripes: [[CGPoint]] = []
                if layer.kind == .signal, i != row {
                    // Two stripes in the strip the rows above leave visible (all of the top row), whatever its width.
                    let from = i > 0 ? lengths[i - 1] : 0, strip = length - from, width = strip * 0.18
                    for x in [from + strip * 0.2, from + strip * 0.62] {
                        stripes.append([p(x, 0, zt), p(x + width, 0, zt), p(x + width, b, zt), p(x, b, zt)])
                        stripes.append([p(x, b, zt), p(x + width, b, zt), p(x + width, b, zb), p(x, b, zb)])
                    }
                }
                slabs.append(Slab(id: layer.id, kind: layer.kind, height: heights[i],
                                  faces: [[p(0, 0, zt), p(length, 0, zt), p(length, b, zt), p(0, b, zt)],
                                          [p(0, b, zt), p(length, b, zt), p(length, b, zb), p(0, b, zb)],
                                          [p(length, 0, zt), p(length, b, zt), p(length, b, zb), p(length, 0, zb)]],
                                  traces: stripes, anchor: p(length, 0, zt)))
            }
            if let o = overlay, let i = row {
                // On the row's visible top strip (all of the top row), and cut through its front face.
                let from = i > 0 ? lengths[i - 1] : 0, strip = lengths[i] - from, (wv, sv) = scaled(o, span: strip * 0.6, perMm: nil)
                let x0 = from + strip * 0.2, starts = o.gap == nil ? [x0] : [x0, x0 + wv + sv]
                for x in starts {
                    traces.append([p(x, 0, tops[i]), p(x + wv, 0, tops[i]), p(x + wv, b, tops[i]), p(x, b, tops[i])])
                    traces.append([p(x, b, tops[i]), p(x + wv, b, tops[i]), p(x + wv, b, bottoms[i]), p(x, b, bottoms[i])])
                }
                let below = p(x0 + wv / 2, b, bottoms[i])
                pills.append(Pill(text: o.w, centre: CGPoint(x: below.x, y: below.y + 14)))
                if let gap = o.s { let g = p(x0 + wv + sv / 2, b, bottoms[i]); pills.append(Pill(text: gap, centre: CGPoint(x: g.x, y: g.y + 32))) }
                // h1 / h2 on the stack's front-left edge, from the row to the reference copper.
                func dimension(_ z0: CGFloat, _ z1: CGFloat, _ text: String?) {
                    guard let text else { return }
                    let start = p(0, b, z0), end = p(0, b, z1)
                    dimensions.append([start, end])
                    pills.append(Pill(text: text, centre: CGPoint(x: start.x - 28, y: (start.y + end.y) / 2)))
                }
                if let j = o.referenceAbove.flatMap({ id in layers.firstIndex { $0.id == id } }) { dimension(tops[i], bottoms[j], o.h1) }
                if let j = o.referenceBelow.flatMap({ id in layers.firstIndex { $0.id == id } }) { dimension(bottoms[i], tops[j], o.h2) }
            }
            if let v = via, let span {
                let (i, j) = span
                // On the stack's front face near its left edge, inside every row's length: the pad 5 % of the board, the hole
                // in proportion.
                let pv = max(6, a * 0.05), hv = max(2, pv * CGFloat(v.pad > 0 ? min(v.hole / v.pad, 1) : 0.5)), x = shortest * 0.15
                barrel = [p(x - hv / 2, b, tops[i]), p(x + hv / 2, b, tops[i]), p(x + hv / 2, b, bottoms[j]), p(x - hv / 2, b, bottoms[j])]
                for k in Set([i, j]).sorted() {
                    let mid = (tops[k] + bottoms[k]) / 2, half = max(heights[k], 3) / 2
                    viaPads.append([p(x - pv / 2, b, mid + half), p(x + pv / 2, b, mid + half), p(x + pv / 2, b, mid - half), p(x - pv / 2, b, mid - half)])
                }
                let left = p(x - pv / 2, b, tops[i]).x - 34
                viaPills(v, x: left, padY: p(x, b, (tops[i] + bottoms[i]) / 2).y, holeY: p(x, b, (tops[i] + bottoms[j]) / 2).y, pills: &pills)
            }
        } else {
            // 1:1: one scale for thicknesses, width and gap; the section shrinks until the profile's pair fits across it too.
            let totalMm = Double(layers.reduce(0) { $0 + ($1.thicknessTicks ?? 0) }) * 2.54e-6
            // A pair may span 90 % of the section; a via's pad half, centred, so its pills fit beside it on the right.
            let fit = overlay.map { w * 0.9 / max(across($0), 1e-9) } ?? via.map { w * 0.5 / max($0.pad, 1e-9) }
            let perMm: CGFloat? = mode == .scale && totalMm > 0 ? min(h / totalMm, fit ?? .infinity) : nil
            let heights = Self.heights(layers, mode: mode, total: perMm.map { $0 * totalMm } ?? h), right = pad + w
            var y = (size.height - heights.reduce(0, +)) / 2
            let width = max(3, w * 0.035), pitch = w / 9
            var rects: [CGRect] = []
            for (i, layer) in layers.enumerated() {
                let r = CGRect(x: pad, y: y, width: w, height: heights[i])
                y += heights[i]
                rects.append(r)
                let stripes = layer.kind != .signal || i == row ? [] : stride(from: pad + pitch / 2, through: right - width, by: pitch).map {
                    [CGPoint(x: $0, y: r.minY), CGPoint(x: $0 + width, y: r.minY), CGPoint(x: $0 + width, y: r.maxY), CGPoint(x: $0, y: r.maxY)]
                }
                slabs.append(Slab(id: layer.id, kind: layer.kind, height: heights[i],
                                  faces: [[CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]],
                                  traces: stripes, anchor: CGPoint(x: right, y: r.midY)))
            }
            if let o = overlay, let i = row {
                let r = rects[i], (wv, sv) = scaled(o, span: w * 0.3, perMm: perMm)
                let x0 = r.midX - (o.gap == nil ? wv : 2 * wv + sv) / 2, starts = o.gap == nil ? [x0] : [x0, x0 + wv + sv]
                for x in starts { traces.append([CGPoint(x: x, y: r.minY), CGPoint(x: x + wv, y: r.minY), CGPoint(x: x + wv, y: r.maxY), CGPoint(x: x, y: r.maxY)]) }
                pills.append(Pill(text: o.w, centre: CGPoint(x: x0 + wv / 2, y: r.minY - 12)))
                if let gap = o.s { pills.append(Pill(text: gap, centre: CGPoint(x: x0 + wv + sv / 2, y: r.maxY + 12))) }
                func dimension(_ y0: CGFloat, _ y1: CGFloat, _ text: String?) {
                    guard let text else { return }
                    let x = pad + 36
                    dimensions.append([CGPoint(x: x, y: y0), CGPoint(x: x, y: y1)])
                    pills.append(Pill(text: text, centre: CGPoint(x: x, y: (y0 + y1) / 2)))
                }
                if let j = o.referenceAbove.flatMap({ id in layers.firstIndex { $0.id == id } }) { dimension(r.minY, rects[j].maxY, o.h1) }
                if let j = o.referenceBelow.flatMap({ id in layers.firstIndex { $0.id == id } }) { dimension(r.maxY, rects[j].minY, o.h2) }
            }
            if let v = via, let span {
                let (i, j) = span
                // Centred; to scale in 1:1 (the pad at most half the section), else the pad 6 % of the section.
                let k = perMm ?? w * 0.06 / CGFloat(max(v.pad, 1e-9)), pv = CGFloat(v.pad) * k, hv = CGFloat(v.hole) * k, x = pad + w / 2
                barrel = [CGPoint(x: x - hv / 2, y: rects[i].minY), CGPoint(x: x + hv / 2, y: rects[i].minY),
                          CGPoint(x: x + hv / 2, y: rects[j].maxY), CGPoint(x: x - hv / 2, y: rects[j].maxY)]
                for row in Set([i, j]).sorted() {
                    let r = rects[row], half = mode == .scale ? r.height / 2 : max(r.height, 3) / 2
                    viaPads.append([CGPoint(x: x - pv / 2, y: r.midY - half), CGPoint(x: x + pv / 2, y: r.midY - half),
                                    CGPoint(x: x + pv / 2, y: r.midY + half), CGPoint(x: x - pv / 2, y: r.midY + half)])
                }
                viaPills(v, x: x + pv / 2 + 38, padY: rects[i].midY, holeY: (rects[i].minY + rects[j].maxY) / 2, pills: &pills)
            }
        }
        self.slabs = slabs
        references = Set([overlay?.referenceAbove, overlay?.referenceBelow].compactMap { $0 })
        labels = Self.labels(slabs, selected: selected, keep: Array(references), height: size.height)
        thinCopper = mode == .scale ? slabs.count { $0.kind.isCopper && $0.height < 1 } : 0
        overlayTraces = traces; self.pills = pills; self.dimensions = dimensions
        self.barrel = barrel; self.viaPads = viaPads
    }

    /// Each row's height so they add up to `total` (less when only copper and thin rows, which keep their minimum).
    public static func heights(_ layers: [PcbLayerStack.Layer], mode: Mode, total: CGFloat) -> [CGFloat] {
        let thickness = layers.map { CGFloat(max($0.thicknessTicks ?? 0, 0)) }
        if mode == .scale {
            let sum = thickness.reduce(0, +)
            return thickness.map { sum > 0 ? $0 / sum * total : total / CGFloat(layers.count) }
        }
        var heights = layers.map { $0.kind.isCopper ? copperMinimum : [.solderMask, .overlay, .paste].contains($0.kind) ? thinMinimum : dielectricMinimum }
        let floor = heights.reduce(0, +)
        // Too many rows for their minimums: every row shrinks alike, copper never under a point (the stack may then overflow a little).
        guard floor < total else { return layers.indices.map { max(layers[$0].kind.isCopper ? 1 : 0.5, heights[$0] * total / floor) } }
        let growing = layers.indices.filter { !layers[$0].kind.isCopper && ![.solderMask, .overlay, .paste].contains(layers[$0].kind) }
        let share = growing.reduce(0) { $0 + thickness[$1] }
        for i in growing { heights[i] += (total - floor) * (share > 0 ? thickness[i] / share : 1 / CGFloat(growing.count)) }
        return heights
    }

    /// The selected row and `keep` (an overlay's references) always, then the outer copper and the rest top to bottom where
    /// their anchors are `labelSpacing` from every kept one. Pills that would still collide (kept rows close together) move down,
    /// their leaders following, until each is `labelSpacing` below the one above; a group pushed past the bottom of a view
    /// `height` tall moves up as a whole, keeping that spacing.
    public static func labels(_ slabs: [Slab], selected: PcbLayerStack.Layer.ID?, keep: [PcbLayerStack.Layer.ID] = [], height: CGFloat = .infinity) -> [Label] {
        let copper = slabs.filter(\.kind.isCopper)
        var kept = slabs.filter { $0.id == selected || keep.contains($0.id) }
        for slab in [copper.first, copper.last].compactMap({ $0 }) + copper
        where !kept.contains(where: { $0.id == slab.id || abs($0.anchor.y - slab.anchor.y) < labelSpacing }) { kept.append(slab) }
        let sorted = kept.sorted { $0.anchor.y < $1.anchor.y }
        var ys = sorted.map(\.anchor.y)
        for i in ys.indices.dropFirst() { ys[i] = max(ys[i], ys[i - 1] + labelSpacing) }
        if let last = ys.last, last > height - pillHeight / 2 {
            ys[ys.count - 1] = height - pillHeight / 2
            for i in ys.indices.dropLast().reversed() { ys[i] = min(ys[i], ys[i + 1] - labelSpacing) }
        }
        return zip(sorted, ys).map { slab, y in Label(id: slab.id, anchor: slab.anchor, pill: CGPoint(x: slab.anchor.x + leader, y: y)) }
    }

    /// The row under a point: a label's pill, else the front-most slab face; in a section a row within 3 points (thin 1:1 copper).
    public func layer(at point: CGPoint) -> PcbLayerStack.Layer.ID? {
        if let label = labels.first(where: { CGRect(x: $0.pill.x, y: $0.pill.y - Self.pillHeight / 2, width: Self.labelColumn - Self.leader, height: Self.pillHeight).contains(point) }) {
            return label.id
        }
        if mode == .iso { return slabs.first { $0.faces.contains { Self.polygon($0).contains(point) } }?.id }
        let near = slabs.map { slab in (slab.id, slab.frame, max(slab.frame.minY - point.y, point.y - slab.frame.maxY, 0)) }
            .filter { $0.1.minX <= point.x && point.x <= $0.1.maxX && $0.2 <= 3 }
        return near.min { $0.2 < $1.2 }?.0
    }

    /// A closed polygon (a face, trace, barrel or pad) as the path the view draws and the hit test reads; `contains` uses the
    /// non-zero winding rule, as SwiftUI's `Path.contains` does.
    public static func polygon(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        return path
    }
}
