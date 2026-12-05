import CoreGraphics
import Foundation
import Observation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import Testing

private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), overlay = PcbLayer(0x0103_0006)

/// The first document adopts the canvas mounted empty, then each change of document or back to no scene mounts a new one.
@MainActor @Test func aDocumentTabMountsOneCanvasPerDocument() {
    let controls = CanvasControls(), first = DocumentID(), second = DocumentID()
    #expect(controls.canvasMount(for: nil) == 0 && controls.canvasMount(for: first) == 0 && controls.canvasMount(for: first) == 0)
    #expect(controls.canvasMount(for: second) == 1 && controls.canvasMount(for: nil) == 2)
    #expect(controls.canvasMount(for: nil) == 2 && controls.canvasMount(for: first) == 2)
}

/// + and − (editor-ux B5) step through the rail's layers that are not hidden, wrapping around.
@MainActor @Test func layerCyclingSkipsHiddenLayers() {
    let controls = CanvasControls(), layers = [top, PcbLayer(0x0100_0002), bottom, overlay]
    controls.hiddenLayers = [layers[1]]
    controls.cycleLayer(layers, by: 1); #expect(controls.currentLayer == top)
    controls.cycleLayer(layers, by: 1); #expect(controls.currentLayer == bottom)
    controls.cycleLayer(layers, by: 1); controls.cycleLayer(layers, by: 1); #expect(controls.currentLayer == top)
    controls.cycleLayer(layers, by: -1); #expect(controls.currentLayer == overlay)
    // A hidden current layer steps to its shown neighbours; with every layer hidden nothing changes.
    controls.currentLayer = layers[1]
    controls.cycleLayer(layers, by: -1); #expect(controls.currentLayer == top)
    controls.hiddenLayers = Set(layers)
    controls.cycleLayer(layers, by: 1); #expect(controls.currentLayer == top)
    controls.cycleLayer([], by: 1); #expect(controls.currentLayer == top)
}

/// C6: the hide mask the canvas sets on the scene renderer with the edit overlay; a change bumps `editRevision` once, an equal
/// set not at all.
@MainActor @Test func hiddenIdentitiesBumpTheEditRevisionOnlyOnChange() {
    let controls = CanvasControls(), pad = SceneIdentity.pcb(PrimitiveRef(.pads, 3)), track = SceneIdentity.pcb(PrimitiveRef(.tracks, 1))
    let start = controls.editRevision
    controls.hidden = [pad, track]
    #expect(controls.editRevision == start + 1)
    controls.hidden = [track, pad]
    #expect(controls.editRevision == start + 1)
    controls.hidden = []
    #expect(controls.editRevision == start + 2 && controls.hidden.isEmpty)
    controls.hidden = []
    #expect(controls.editRevision == start + 2)
}

/// C6: the measured line is pixel-sized (one point: `scale` device pixels), its label stays unit-sized.
@MainActor @Test func measurementLineIsPixelSized() {
    let controls = CanvasControls(), document = DocumentID()
    controls.measurement.begin()
    controls.measurement.click(.init(x: 0, y: 0), anchors: [], ticksPerPoint: 10); controls.measurement.click(.init(x: 1_000, y: 0), anchors: [], ticksPerPoint: 10)
    let objects = controls.measurementObjects(document: document, unit: 10, scale: 2)
    guard objects.count == 2 else { Issue.record("\(objects.count) objects"); return }
    #expect(objects[0].pixelSized && !objects[1].pixelSized)
    if case let .track(a, b, width) = objects[0].geometry { #expect(a == .init(x: 0, y: 0) && b == .init(x: 1_000, y: 0) && width == 2) } else { Issue.record("no line") }
    if case let .text(label) = objects[1].geometry { #expect(label.height == 120) } else { Issue.record("no label") }
}

/// Two opposite diagonal tracks have the same bounds (an equal Zoom to Selection frame): switching between them still notifies
/// the canvas, and the overlay is the new track's.
@MainActor @Test func aSelectionWithTheSameBoundsStillRedraws() {
    final class Flag: @unchecked Sendable { var raised = false }
    let top = PcbLayer(0x0100_0001), controls = CanvasControls(), flag = Flag()
    func track(_ slot: UInt32, _ a: ScenePoint, _ b: ScenePoint) -> PCBSceneObject {
        PCBSceneObject(identity: PrimitiveRef(.tracks, slot), layer: top, geometry: .track(start: a, end: b, width: 10))
    }
    func select(_ object: PCBSceneObject) {
        controls.selection = SelectionOverlay(identity: object.identity, shapes: [object])
        controls.highlight = CGPath(rect: CGRect(x: 0, y: 0, width: 100, height: 100), transform: nil)
    }
    select(track(0, .init(x: 0, y: 0), .init(x: 100, y: 100)))
    withObservationTracking { _ = (controls.highlight, controls.selectionRevision) } onChange: { flag.raised = true }
    select(track(1, .init(x: 0, y: 100), .init(x: 100, y: 0)))
    #expect(flag.raised && controls.selection?.tinted.map(\.identity) == [.pcb(PrimitiveRef(.tracks, 1))])
}
