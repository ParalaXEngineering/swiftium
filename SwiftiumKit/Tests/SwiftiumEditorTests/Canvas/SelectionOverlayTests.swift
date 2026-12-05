import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import Testing

/// The selection is drawn as scene objects in the board's render pass: PCB shapes tinted , schematic owners
/// as dashed rectangles with eight handles, a wire banded with a handle per vertex, all sized in view points.
@Test func selectionOverlayIsBuiltFromTheSelectedObjects() {
    let top = PcbLayer(0x0100_0001), unit = 10.0
    let pad = PCBSceneObject(identity: PrimitiveRef(.pads, 0), layer: top, geometry: .pad(center: .init(x: 0, y: 0), size: .init(x: 600, y: 400), rotation: 0, shape: 1, cornerRadius: 0))
    let track = PCBSceneObject(identity: PrimitiveRef(.tracks, 0), layer: top, geometry: .track(start: .init(x: 0, y: 0), end: .init(x: 1000, y: 0), width: 100))
    var pcb = SelectionOverlay(identity: pad.identity, shapes: [pad, track])
    #expect(pcb.objects(unit: unit).map(\.color) == [SelectionOverlay.tint, SelectionOverlay.tint])
    #expect(pcb.objects(unit: unit).map(\.layer) == [.pcb(top), .pcb(top)])
    // A selected component gets no frame: the shapes' tint is all the PCB overlay draws.
    #expect(pcb.objects(unit: unit, scale: 2).count == 2)
    #expect(pcb.bounds == SceneBounds(minX: -300, minY: -200, maxX: 1050, maxY: 200))

    let id = SchematicNodeID(DocumentID(), 1)!
    let part = SelectionOverlay(identity: .schematic(id), boxes: [SceneBounds(minX: 0, minY: 0, maxX: 700, maxY: 70)], schematic: true)
    let drawn = part.objects(unit: unit), handles = drawn.filter { if case .pad = $0.geometry { true } else { false } }
    // 10 dashes along each long edge (step 70), 1 on each short edge, unit-sized (their steps follow the zoom); 8 pixel-sized
    // handles 7 pixels wide with a white centre 3 wide.
    let white = SceneColor(red: 1, green: 1, blue: 1)
    #expect(handles.count == 16 && drawn.count - handles.count == 22 && drawn.allSatisfy { $0.color == SelectionOverlay.green || $0.color == white })
    #expect(handles.allSatisfy(\.pixelSized) && drawn.filter { !$0.pixelSized }.count == 22)
    if case let .pad(_, size, _, _, _) = handles[0].geometry, case let .pad(_, centre, _, _, _) = handles[1].geometry { #expect(size.x == 7 && centre.x == 3 && handles[1].color == white) }
    if case let .pad(_, size, _, _, _) = part.objects(unit: unit, scale: 2).filter({ if case .pad = $0.geometry { true } else { false } })[0].geometry { #expect(size.x == 14) }
    if case let .track(_, _, width) = drawn[0].geometry { #expect(width == unit) }
    var wire = SelectionOverlay(identity: .schematic(id), shapes: [PCBSceneObject(identity: .schematic(id), layer: .schematic, geometry: .track(start: .init(x: 0, y: 0), end: .init(x: 500, y: 0), width: 10))], schematic: true)
    wire.handles = [.init(x: 0, y: 0), .init(x: 500, y: 0)]
    let band = wire.objects(unit: unit)
    #expect(band.count == 5 && !band[0].pixelSized) // a world width plus two points stays unit-sized
    if case let .track(_, _, width) = band[0].geometry { #expect(width == 30) }
}

/// The selection is drawn in the palette's (PCB) or the theme's (schematic) selection colour.
@Test func selectionOverlayUsesTheDisplayColour() {
    let top = PcbLayer(0x0100_0001), blue = SceneColor(red: 0, green: 0.4, blue: 1)
    let pad = PCBSceneObject(identity: PrimitiveRef(.pads, 0), layer: top, geometry: .pad(center: .init(x: 0, y: 0), size: .init(x: 600, y: 400), rotation: 0, shape: 1, cornerRadius: 0))
    let pcb = SelectionOverlay(identity: pad.identity, shapes: [pad], color: blue).objects(unit: 10)
    #expect(pcb.first?.color == SceneColor(red: 0, green: 0.4, blue: 1, alpha: 0.45))
    let id = SchematicNodeID(DocumentID(), 1)!
    let part = SelectionOverlay(identity: .schematic(id), boxes: [SceneBounds(minX: 0, minY: 0, maxX: 700, maxY: 70)], schematic: true, color: blue)
    #expect(part.objects(unit: 10).allSatisfy { $0.color == blue || $0.color == SceneColor(red: 1, green: 1, blue: 1) }) // handle centres white
}
