import Foundation
import SwiftiumDerived
import SwiftiumModel

/// drc-view U2, Spotlight: the live markers in view merged on a screen grid into at most `maxBubbles` counted bubbles (mockup
/// `clusterView`). Pure; the canvas clusters again when the zoom, the pan or the markers change, never per frame without one.
public enum ViolationBubbles {
    /// Fixed en grouping: the canvas font may lack a locale's U+202F.
    static let grouping = IntegerFormatStyle<Int>.number.locale(Locale(identifier: "en_US"))
    public static let maxBubbles = 22, startCell = 90.0, growth = 1.35

    public struct Bubble: Equatable, Sendable {
        public var count: Int
        /// The mean of its markers' locations.
        public var center: ScenePoint
        /// Its largest family (ties: `Family.allCases` order), its colour.
        public var family: ViolationMarker.Family
        /// It holds a Short-Circuit.
        public var short: Bool
        /// A single's marker key and kind (a group: its first marker's).
        public var key: PcbRuleCheck.Violation.Key?
        public var kind: String
        /// View points: 9 for a single, min(30, 11 + 3.2 log2 n) for a group.
        public var radius: Double { count == 1 ? 9 : min(30, 11 + 3.2 * log2(Double(count))) }
    }

    public struct View: Equatable, Sendable {
        public var bubbles: [Bubble] = []
        /// The markers inside the rect, and the binning passes the grid took (perf counts).
        public var inView = 0, passes = 0
        /// The final cell side in world ticks.
        public var cell = 0.0
        public init() {}
    }

    /// Bins the markers inside `rect` (world) on a grid anchored at the world origin, whose cell is `startCell` view points
    /// (`unit` ticks per point) grown by `growth` until at most `maxBubbles` bins are left. Bins in grid order: deterministic.
    /// O(markers in view) per pass. Default taken: the grid is anchored at the world origin, not the view's corner, so a pan
    /// keeps the bubbles on the board instead of re-binning them under the pointer.
    public static func cluster(_ markers: [ViolationMarker], in rect: SceneBounds, unit: Double) -> View {
        var view = View()
        guard unit > 0, !rect.isEmpty else { return view }
        // One pass over all markers: the ones in view and their family and short flag (the kind string is decoded once per run
        // of the same kind: live markers are sorted by rule).
        var xs: [Double] = [], ys: [Double] = [], families: [Int] = [], shorts: [Bool] = [], index: [Int] = []
        var lastKind: String?, family = 0, short = false
        let all = ViolationMarker.Family.allCases
        for (i, m) in markers.enumerated() {
            let p = m.location
            guard p.x >= rect.minX, p.x <= rect.maxX, p.y >= rect.minY, p.y <= rect.maxY else { continue }
            if m.kind != lastKind {
                lastKind = m.kind; family = all.firstIndex(of: .init(kind: m.kind)) ?? 0; short = m.kind.lowercased() == "shortcircuit"
            }
            xs.append(p.x); ys.append(p.y); families.append(family); shorts.append(short); index.append(i)
        }
        view.inView = xs.count
        guard !xs.isEmpty else { return view }
        var cell = startCell * unit
        while true {
            view.passes += 1
            let x0 = (rect.minX / cell).rounded(.down), y0 = (rect.minY / cell).rounded(.down)
            let cols = Int((rect.maxX / cell).rounded(.down) - x0) + 1, rows = Int((rect.maxY / cell).rounded(.down) - y0) + 1
            var count = [Int](repeating: 0, count: cols * rows), used = 0
            var cellOf = [Int](repeating: 0, count: xs.count)
            for j in xs.indices {
                let c = Int((xs[j] / cell).rounded(.down) - x0) + cols * Int((ys[j] / cell).rounded(.down) - y0)
                cellOf[j] = c
                if count[c] == 0 { used += 1 }
                count[c] += 1
            }
            if used <= maxBubbles || cols * rows == 1 {
                var slot = [Int](repeating: -1, count: cols * rows), sums: [(x: Double, y: Double, fam: [Int], short: Bool, first: Int)] = []
                for c in count.indices where count[c] > 0 { slot[c] = sums.count; sums.append((0, 0, [0, 0, 0, 0], false, -1)) }
                for j in xs.indices {
                    let s = slot[cellOf[j]]
                    sums[s].x += xs[j]; sums[s].y += ys[j]; sums[s].fam[families[j]] += 1; sums[s].short = sums[s].short || shorts[j]
                    if sums[s].first < 0 { sums[s].first = index[j] }
                }
                for (c, s) in zip(count.indices.filter { count[$0] > 0 }, sums) {
                    let n = Double(count[c]), top = s.fam.indices.max { (s.fam[$0], $1) < (s.fam[$1], $0) } ?? 0
                    view.bubbles.append(Bubble(count: count[c], center: ScenePoint(x: s.x / n, y: s.y / n), family: all[top], short: s.short,
                                               key: markers[s.first].key, kind: markers[s.first].kind))
                }
                view.cell = cell
                return view
            }
            // ponytail: one pass per ladder step; a view holds a few hundred 90 point cells at most, so about 5-9 passes.
            cell *= growth
        }
    }

    /// The bubble under `point` (world), topmost first; `unit` ticks per view point (a 2 point slack round each disc).
    public static func hit(_ bubbles: [Bubble], at point: ScenePoint, unit: Double) -> Bubble? {
        bubbles.last { hypot(point.x - $0.center.x, point.y - $0.center.y) <= ($0.radius + 2) * unit }
    }

    static let dark = SceneColor(red: 0.043, green: 0.051, blue: 0.063), white = SceneColor(red: 1, green: 1, blue: 1)
    static let tagColor = SceneColor(red: 0.16, green: 0.18, blue: 0.21)
    static func disc(_ c: ScenePoint, _ r: Double, _ color: SceneColor, _ id: SceneIdentity) -> PCBSceneObject {
        // An arc of radius r/2 and width r fills the disc.
        .init(identity: id, layer: .schematic, geometry: .arc(center: c, radius: r / 2, startAngle: 0, endAngle: 360, width: r), color: color)
    }
    static func ring(_ c: ScenePoint, _ r: Double, _ width: Double, _ color: SceneColor, _ id: SceneIdentity, from: Double = 0, to: Double = 360) -> PCBSceneObject {
        .init(identity: id, layer: .schematic, geometry: .arc(center: c, radius: r, startAngle: from, endAngle: to, width: width), color: color)
    }
    static func line(_ a: ScenePoint, _ b: ScenePoint, _ width: Double, _ color: SceneColor, _ id: SceneIdentity) -> PCBSceneObject {
        .init(identity: id, layer: .schematic, geometry: .track(start: a, end: b, width: width), color: color)
    }
    static func text(_ s: String, at c: ScenePoint, height: Double, _ color: SceneColor, _ id: SceneIdentity) -> PCBSceneObject {
        .init(identity: id, layer: .schematic, geometry: .text(SceneText(anchor: c, height: height, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1,
                                                                        font: "Arial", text: s, justification: 4)), color: color)
    }
    /// A kind badge (mockup `badgeSvg`): a disc of `r` points in the kind's family colour, a dark edge, its letters in dark.
    static func badge(_ kind: String, at c: ScenePoint, radius r: Double, unit: Double, _ id: SceneIdentity) -> [PCBSceneObject] {
        [disc(c, (r + 1) * unit, dark, id), disc(c, r * unit, ViolationMarker.Family(kind: kind).color, id),
         text(ViolationMarker.badge(kind: kind), at: c, height: r * 0.8 * unit, dark, id)]
    }

    /// The bubbles' guide objects (world-sized, placed in view points: a zoom or pan sets them again). A single: a dark disc
    /// ringed in its family colour (9 pt, 2 pt stroke) with its kind badge (7 pt) at its upper right; a group: a filled disc
    /// sized by its count, the count in dark. A bubble holding a short: an extra copper ring 4 pt outside it (static: no
    /// animation, so no frame runs while the bubbles show) and, on a group, an SC badge. Then the corner badge
    /// "<total> rule violations · <in view> in view · <bubbles> marks" at the rect's top left.
    public static func objects(_ view: View, in rect: SceneBounds, total: Int, document: DocumentID, unit: Double) -> [PCBSceneObject] {
        let id = SceneIdentity.schematic(.init(document, 0)!), u = unit
        var out: [PCBSceneObject] = []
        out.reserveCapacity(view.bubbles.count * 7 + 2)
        for b in view.bubbles {
            let c = b.center, r = b.radius, color = b.family.color
            if b.short { out.append(ring(c, (r + 4) * u, 2.5 * u, ViolationMarker.Family.copper.color, id)) }
            if b.count == 1 {
                out += [disc(c, r * u, SceneColor(red: 0.043, green: 0.051, blue: 0.063, alpha: 0.6), id), ring(c, r * u, 2 * u, color, id)]
                out += badge(b.kind, at: ScenePoint(x: c.x + 8 * u, y: c.y + 8 * u), radius: 7, unit: u, id)
            } else {
                out += [disc(c, (r + 0.75) * u, dark, id), disc(c, r * u, SceneColor(red: color.red, green: color.green, blue: color.blue, alpha: 0.93), id),
                        text(b.count.formatted(Self.grouping), at: c, height: (b.count > 999 ? 8 : 9) * u, dark, id)]
                if b.short { out += badge("ShortCircuit", at: ScenePoint(x: c.x + r * 0.75 * u, y: c.y + r * 0.75 * u), radius: 7, unit: u, id) }
            }
        }
        if total > 0, !rect.isEmpty {
            let label = "\(total.formatted(Self.grouping)) rule violation\(total == 1 ? "" : "s") · \(view.inView.formatted(Self.grouping)) in view · \(view.bubbles.count) mark\(view.bubbles.count == 1 ? "" : "s")"
            out += ViolationMarker.pillObjects(label, x: rect.minX + 12 * u, y: rect.maxY - 20 * u, unit: u, color: tagColor, identity: id)
        }
        return out
    }

    /// Beacon (the focused violation, mockup `renderFocus`): a pill-shaped ring round the gap (or `location`), the gap's
    /// bounds grown 16 pt each side and at least 40 pt, 2.2 pt in the family colour, the kind badge (10 pt) at its top right;
    /// the dimension between the closest points (white, 6 pt end ticks), else a Short-Circuit's cross; the red pill right of
    /// the ring (value, then detail); the object labels (one per object, at most two) on a leader from their closest point,
    /// or stacked under the ring without points. `ripple` in 0..<1: a copy of the ring grows 12 pt and fades (negative: none).
    public static func beacon(_ beacon: ViolationBeacon, ripple: Double, document: DocumentID, unit: Double) -> [PCBSceneObject] {
        let id = SceneIdentity.schematic(.init(document, 0)!), u = unit, color = ViolationMarker.Family(kind: beacon.kind).color
        let a = beacon.closest?.a ?? beacon.location, b = beacon.closest?.b ?? beacon.location
        var x0 = min(a.x, b.x) - 16 * u, y0 = min(a.y, b.y) - 16 * u, w = abs(b.x - a.x) + 32 * u, h = abs(b.y - a.y) + 32 * u
        if w < 40 * u { x0 -= (40 * u - w) / 2; w = 40 * u }
        if h < 40 * u { y0 -= (40 * u - h) / 2; h = 40 * u }
        var out: [PCBSceneObject] = []
        if ripple >= 0, ripple < 1 {
            let t = ripple, ease = 1 - (1 - t) * (1 - t), g = 12 * ease * u
            out += stadium(x0 - g, y0 - g, w + 2 * g, h + 2 * g, 2.2 * u, SceneColor(red: color.red, green: color.green, blue: color.blue, alpha: Float(0.6 * (1 - t))), id)
        }
        out += stadium(x0, y0, w, h, 2.2 * u, color, id)
        out += badge(beacon.kind, at: ScenePoint(x: x0 + w - 4 * u, y: y0 + h - 4 * u), radius: 10, unit: u, id)
        if beacon.closest != nil {
            let dx = b.x - a.x, dy = b.y - a.y, l = max(hypot(dx, dy), .ulpOfOne), nx = -dy / l * 6 * u, ny = dx / l * 6 * u
            out.append(line(a, b, 1.6 * u, white, id))
            for p in [a, b] { out.append(line(ScenePoint(x: p.x - nx, y: p.y - ny), ScenePoint(x: p.x + nx, y: p.y + ny), 1.6 * u, white, id)) }
        } else if beacon.kind.lowercased() == "shortcircuit" {
            let p = beacon.location, d = 6 * u
            out += [line(ScenePoint(x: p.x - d, y: p.y - d), ScenePoint(x: p.x + d, y: p.y + d), 2.2 * u, white, id),
                    line(ScenePoint(x: p.x + d, y: p.y - d), ScenePoint(x: p.x - d, y: p.y + d), 2.2 * u, white, id)]
        }
        // The two-line pill: width from the longer line (`pillObjects`' estimate), 34 pt high.
        let px = x0 + w + 14 * u, py = y0 + h / 2, pw = max(Double(max(beacon.value.count, beacon.detail.count)) * 6 + 12, 34) * u
        out += [line(ScenePoint(x: px + 17 * u, y: py), ScenePoint(x: px + pw - 17 * u, y: py), 34 * u, ViolationMarker.pill, id),
                text(beacon.value, at: ScenePoint(x: px + pw / 2, y: py + 7 * u), height: 10 * u, white, id),
                text(beacon.detail, at: ScenePoint(x: px + pw / 2, y: py - 7 * u), height: 8 * u, white, id)]
        for (i, label) in beacon.labels.prefix(2).enumerated() {
            let width = (Double(label.count) * 6 + 12) * u
            guard let closest = beacon.closest else {
                out += ViolationMarker.pillObjects(label, x: x0 + w / 2 - width / 2, y: y0 - (16 + 20 * Double(i)) * u, unit: u, color: tagColor, identity: id)
                continue
            }
            // Away from the other point (one object: from `a`, downwards when the points coincide).
            let p = i == 0 ? closest.a : closest.b, q = i == 0 ? closest.b : closest.a
            let dx = p.x - q.x, dy = p.y - q.y, l = hypot(dx, dy), ux = l > 0 ? dx / l : 0, uy = l > 0 ? dy / l : (i == 0 ? 1 : -1)
            let end = ScenePoint(x: p.x + ux * 40 * u, y: p.y + uy * 40 * u)
            out.append(line(p, end, 1 * u, white, id))
            out += ViolationMarker.pillObjects(label, x: ux >= 0 ? end.x : end.x - width, y: end.y, unit: u, color: tagColor, identity: id)
        }
        return out
    }

    /// A pill-shaped rect (rx = half the short side) as two straight sides and two half circles.
    static func stadium(_ x0: Double, _ y0: Double, _ w: Double, _ h: Double, _ width: Double, _ color: SceneColor, _ id: SceneIdentity) -> [PCBSceneObject] {
        let r = min(w, h) / 2
        if w >= h {
            let cy = y0 + h / 2, l = ScenePoint(x: x0 + r, y: cy), rt = ScenePoint(x: x0 + w - r, y: cy)
            return [line(ScenePoint(x: l.x, y: cy + r), ScenePoint(x: rt.x, y: cy + r), width, color, id),
                    line(ScenePoint(x: l.x, y: cy - r), ScenePoint(x: rt.x, y: cy - r), width, color, id),
                    ring(l, r, width, color, id, from: 90, to: 270), ring(rt, r, width, color, id, from: 270, to: 450)]
        }
        let cx = x0 + w / 2, bt = ScenePoint(x: cx, y: y0 + r), tp = ScenePoint(x: cx, y: y0 + h - r)
        return [line(ScenePoint(x: cx - r, y: bt.y), ScenePoint(x: cx - r, y: tp.y), width, color, id),
                line(ScenePoint(x: cx + r, y: bt.y), ScenePoint(x: cx + r, y: tp.y), width, color, id),
                ring(bt, r, width, color, id, from: 180, to: 360), ring(tp, r, width, color, id, from: 0, to: 180)]
    }
}

/// The focused violation as the canvas draws it (`ViolationBubbles.beacon`), set by `PcbViewer` (texts already in its unit).
public struct ViolationBeacon: Equatable, Sendable {
    public var location: ScenePoint
    public var closest: PcbRuleCheck.Violation.Closest?
    public var kind: String
    /// The pill's lines: "0.120 mm · min 0.200" and "short by 0.080 · Clearance" (other kinds: the row's value and rule name).
    public var value: String, detail: String
    /// The objects' texts ("Track · U3-7 · GND · Top Layer"), in the violation's object order.
    public var labels: [String]
    public init(location: ScenePoint, closest: PcbRuleCheck.Violation.Closest? = nil, kind: String, value: String, detail: String, labels: [String] = []) {
        self.location = location; self.closest = closest; self.kind = kind; self.value = value; self.detail = detail; self.labels = labels
    }
}
