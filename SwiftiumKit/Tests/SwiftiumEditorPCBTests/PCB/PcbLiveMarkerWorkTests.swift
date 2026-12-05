import SwiftiumDerived
@testable import SwiftiumEditor
import SwiftiumModel
import SwiftiumTestSupport
import Testing

/// DF-1108: a live-check change of 6,297 markers (TI) encodes one guide object per ring, not 12 dashes (`pcb-live-markers` in
/// `tools/perf-baseline.json`); a few markers stay dashed. Synthetic, no corpus.
@Suite struct PcbLiveMarkerWorkTests {
    @Test func liveMarkersWork() {
        let document = DocumentID()
        let markers = (0..<6_297).map { ViolationMarker(location: ScenePoint(x: Double($0) * 1_000, y: Double($0 % 50) * 1_000)) }
        let clock = ContinuousClock(), start = clock.now
        let objects = ViolationMarker.objects(markers, document: document, unit: 10, scale: 2)
        let elapsed = clock.now - start
        #expect(objects.allSatisfy { if case .arc = $0.geometry { $0.pixelSized } else { false } })
        #expect(ViolationMarker.objects(Array(markers.prefix(ViolationMarker.solidAbove)), document: document, unit: 10).count == ViolationMarker.solidAbove * ViolationMarker.dashes)
        PerfBaseline.check("pcb-live-markers", .interactive, elapsed, ["markers.objects": objects.count])
    }

    /// drc-view U2: 6,300 live markers (TI-sized) on a 160 x 110 mm board clustered into bubbles for a 1,400 x 900 point view
    /// at fit, 3x and 9x (`pcb-violation-bubbles`): binning passes and bubble objects per view change; at most 22 bubbles.
    @Test func violationBubblesWork() {
        let document = DocumentID(), mm = 10_000 / 0.0254, w = 160 * mm, h = 110 * mm
        let markers = (0..<6_300).map { (i: Int) -> ViolationMarker in
            let x: Double = Double((i * 7_919) % 6_300) / 6_300 * w, y: Double = Double((i * 104_729) % 4_300) / 4_300 * h
            let kind = i < 5_000 ? "Clearance" : i < 6_250 ? "Width" : "ShortCircuit"
            return ViolationMarker(location: ScenePoint(x: x, y: y), kind: kind)
        }
        var passes = 0, objects = 0, most = 0
        let clock = ContinuousClock(), start = clock.now
        for zoom in [1.0, 3, 9] {
            let unit = max(w / 1_400, h / 900) / zoom
            let rect = SceneBounds(minX: w / 2 - 700 * unit, minY: h / 2 - 450 * unit, maxX: w / 2 + 700 * unit, maxY: h / 2 + 450 * unit)
            let view = ViolationBubbles.cluster(markers, in: rect, unit: unit)
            objects += ViolationBubbles.objects(view, in: rect, total: markers.count, document: document, unit: unit).count
            passes += view.passes; most = max(most, view.bubbles.count)
            #expect(view.bubbles.count <= ViolationBubbles.maxBubbles && view.bubbles.reduce(0) { $0 + $1.count } == view.inView)
        }
        let elapsed = clock.now - start
        PerfBaseline.check("pcb-violation-bubbles", .interactive, elapsed, ["bubbles.passes": passes, "bubbles.objects": objects, "bubbles.max": most])
    }
}
