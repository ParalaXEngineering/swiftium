import Foundation
import SwiftiumDerived
@testable import SwiftiumEditor
import SwiftiumModel
import Testing

/// drc-view U2: the Spotlight bubbles (`ViolationBubbles.cluster`, at most 22 in view) and the focused violation's beacon.
@Suite struct ViolationBubblesTests {
    static let document = DocumentID()
    static func key(_ slot: UInt32) -> PcbRuleCheck.Violation.Key { .init(rule: 0, layer: PcbLayer(0x0100_0001), PrimitiveRef(.tracks, slot)) }
    /// 2,000 markers spread over a 100 x 60 million tick board, mostly Clearance, a Width run and a few shorts.
    static let markers: [ViolationMarker] = (0..<2_000).map { (i: Int) -> ViolationMarker in
        let kind = i < 1_500 ? "Clearance" : i < 1_990 ? "Width" : "ShortCircuit"
        let x: Double = Double((i * 7_919) % 1_000) * 100_000, y: Double = Double((i * 104_729) % 600) * 100_000
        return ViolationMarker(location: ScenePoint(x: x, y: y), key: key(UInt32(i)), kind: kind)
    }
    static let board = SceneBounds(minX: 0, minY: 0, maxX: 100_000_000, maxY: 60_000_000)
    /// The rect a 1,400 x 900 point view shows at `zoom` times the fit, centred on the board, and its ticks per point.
    static func view(_ zoom: Double) -> (SceneBounds, Double) {
        let unit = max(board.maxX / 1_400, board.maxY / 900) / zoom, cx = board.maxX / 2, cy = board.maxY / 2
        return (SceneBounds(minX: cx - 700 * unit, minY: cy - 450 * unit, maxX: cx + 700 * unit, maxY: cy + 450 * unit), unit)
    }

    @Test func atMost22BubblesCountsSumAndDeterminism() {
        for zoom in [1.0, 3, 9, 27, 100] {
            let (rect, unit) = Self.view(zoom), v = ViolationBubbles.cluster(Self.markers, in: rect, unit: unit)
            let inside = Self.markers.filter { rect.minX...rect.maxX ~= $0.location.x && rect.minY...rect.maxY ~= $0.location.y }.count
            #expect(v.bubbles.count <= ViolationBubbles.maxBubbles && v.inView == inside && v.bubbles.reduce(0) { $0 + $1.count } == inside, "zoom \(zoom)")
            #expect(v.cell >= ViolationBubbles.startCell * unit && v.passes >= 1)
            #expect(ViolationBubbles.cluster(Self.markers, in: rect, unit: unit) == v, "deterministic")
        }
        // Zoomed in far enough, the bubbles are singles keeping their marker's key and kind.
        let (rect, unit) = Self.view(100), close = ViolationBubbles.cluster(Self.markers, in: rect, unit: unit)
        for b in close.bubbles where b.count == 1 {
            let m = Self.markers.first { $0.key == b.key }
            #expect(m?.location == b.center && m?.kind == b.kind)
        }
        #expect(ViolationBubbles.cluster([], in: rect, unit: unit).bubbles.isEmpty && ViolationBubbles.cluster(Self.markers, in: .empty, unit: unit).inView == 0)
    }

    @Test func familyMajorityShortFlagMeanAndHit() throws {
        let p = ScenePoint(x: 1_000, y: 1_000)
        let three = [ViolationMarker(location: p, key: Self.key(0), kind: "Width"), ViolationMarker(location: .init(x: 1_200, y: 1_000), key: Self.key(1), kind: "Width"),
                     ViolationMarker(location: .init(x: 1_100, y: 1_300), key: Self.key(2), kind: "ShortCircuit")]
        let v = ViolationBubbles.cluster(three, in: SceneBounds(minX: 0, minY: 0, maxX: 100_000, maxY: 100_000), unit: 100)
        let b = try #require(v.bubbles.first)
        #expect(v.bubbles.count == 1 && b.count == 3 && b.family == .routing && b.short && b.key == Self.key(0))
        #expect(abs(b.center.x - 1_100) < 1e-9 && abs(b.center.y - 1_100) < 1e-9)
        #expect(abs(b.radius - min(30, 11 + 3.2 * log2(3))) < 1e-9 && ViolationBubbles.Bubble(count: 1, center: p, family: .copper, short: false, kind: "").radius == 9)
        // A tie goes to the first family (copper before routing); a click hits within the radius plus 2 points.
        let tie = ViolationBubbles.cluster([three[0], ViolationMarker(location: p, kind: "Clearance")], in: SceneBounds(minX: 0, minY: 0, maxX: 100_000, maxY: 100_000), unit: 100)
        #expect(tie.bubbles.first?.family == .copper && tie.bubbles.first?.short == false)
        #expect(ViolationBubbles.hit(v.bubbles, at: .init(x: 1_100 + (b.radius + 1) * 100, y: 1_100), unit: 100) == b)
        #expect(ViolationBubbles.hit(v.bubbles, at: .init(x: 1_100 + (b.radius + 3) * 100, y: 1_100), unit: 100) == nil)
    }

    static func texts(_ objects: [PCBSceneObject]) -> [String] { objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } } }

    @Test func bubbleObjectsSingleBadgeGroupCountAndCornerBadge() {
        let rect = SceneBounds(minX: 0, minY: 0, maxX: 1_000_000, maxY: 1_000_000)
        let single = ViolationBubbles.cluster([ViolationMarker(location: .init(x: 500_000, y: 500_000), key: Self.key(0), kind: "Clearance")], in: rect, unit: 10)
        let one = ViolationBubbles.objects(single, in: rect, total: 1, document: Self.document, unit: 10)
        #expect(Self.texts(one) == ["CL", "1 rule violation · 1 in view · 1 mark"])
        let group = ViolationBubbles.cluster((0..<1_234).map { ViolationMarker(location: .init(x: 500_000 + Double($0) * 0.1, y: 500_000), kind: "ShortCircuit") }, in: rect, unit: 10)
        let many = Self.texts(ViolationBubbles.objects(group, in: rect, total: 2_000, document: Self.document, unit: 10))
        #expect(many.contains("1,234") && many.contains("SC") && many.last == "2,000 rule violations · 1,234 in view · 1 mark")
        #expect(ViolationBubbles.objects(.init(), in: rect, total: 0, document: Self.document, unit: 10).isEmpty)
    }

    @Test func beaconRingFloorDimensionCrossPillAndLabels() {
        let u = 10.0, white = ViolationBubbles.white
        func whiteLines(_ o: [PCBSceneObject], _ width: Double) -> Int {
            o.filter { if case let .track(_, _, w) = $0.geometry { $0.color == white && abs(w - width * u) < 1e-9 } else { false } }.count
        }
        func arcRadii(_ o: [PCBSceneObject], color: SceneColor) -> [Double] { o.compactMap { if case let .arc(_, r, _, _, _) = $0.geometry, $0.color == color { r } else { nil } } }
        let copper = ViolationMarker.Family.copper.color
        // No points: a 40 point ring (its half circles 20 points), no dimension; a short gets the cross.
        let plain = ViolationBeacon(location: .init(x: 0, y: 0), kind: "ShortCircuit", value: "touching", detail: "ShortCircuit", labels: ["Track · GND · Top Layer"])
        let p = ViolationBubbles.beacon(plain, ripple: -1, document: Self.document, unit: u)
        #expect(arcRadii(p, color: copper).filter { abs($0 - 20 * u) < 1e-9 }.count == 2 && whiteLines(p, 1.6) == 0 && whiteLines(p, 2.2) == 2)
        #expect(Self.texts(p) == ["SC", "touching", "ShortCircuit", "Track · GND · Top Layer"])
        // A gap: the dimension (line and two ticks), the ring round it grown 16 points each side, two labels on leaders.
        let gap = ViolationBeacon(location: .init(x: 500, y: 0), closest: .init(.init(x: 0, y: 0), .init(x: 1_000, y: 0)), kind: "Clearance",
                                  value: "0.100 mm · min 0.200", detail: "short by 0.100 · Clearance", labels: ["Track · A · Top Layer", "Pad · U1-1 · B · Top Layer"])
        let g = ViolationBubbles.beacon(gap, ripple: -1, document: Self.document, unit: u)
        #expect(whiteLines(g, 1.6) == 3 && whiteLines(g, 2.2) == 0 && whiteLines(g, 1) == 2)
        #expect(Self.texts(g) == ["CL", "0.100 mm · min 0.200", "short by 0.100 · Clearance", "Track · A · Top Layer", "Pad · U1-1 · B · Top Layer"])
        // The ripple adds one faded copy of the ring while it plays.
        #expect(ViolationBubbles.beacon(gap, ripple: 0.5, document: Self.document, unit: u).count == g.count + 4)
        #expect(ViolationBubbles.beacon(gap, ripple: 1, document: Self.document, unit: u).count == g.count)
    }
}
