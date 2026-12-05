import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

/// The generated footprint with `pads` pads in all (copies of its first, in a row) and the editor's mask defaults.
private func footprint(pads: Int) async throws -> EditableLibraryItem {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(stackPads: true, via: true), kind: .pcb)
    var item = try #require(archive.original.order.first.flatMap { archive.original.items[$0] })
    var board = try #require(item.board).withMaskDefaults(solder: 40_000, paste: 0)
    let first = try #require(board.pads.ids.first(where: { _ in true }).flatMap { board.pads[$0] })
    for i in board.pads.count..<pads { var pad = first; pad.x += Int64(i) * 300_000; pad.designator = "P\(i)"; board.pads.append(pad) }
    item.board = board
    return item
}
/// The edit overlay as it was: the whole item's scene, filtered to `ids`.
private func wholeItem(_ ids: Set<LibraryObjectID>, in item: EditableLibraryItem) throws -> [PCBSceneObject] {
    let scene = try LibraryScene.build(item)
    return (scene.objects + scene.drillOnly).filter { LibraryScene.object($0.identity, in: item).map(ids.contains) == true }
}

/// An edited object's overlay builds only it (G5) and draws exactly what the whole item's scene drew of it: same identities,
/// geometry, holes and mask openings, in the same order.
@Test func editOverlayObjectsMatchTheWholeItemScene() async throws {
    let item = try await footprint(pads: 200), board = try #require(item.board)
    let pads = board.pads.ids.map(LibraryObjectID.pad), others = board.tracks.ids.map(LibraryObjectID.track)
        + board.arcs.ids.map(LibraryObjectID.arc) + board.vias.ids.map(LibraryObjectID.via) + board.fills.ids.map(LibraryObjectID.fill)
        + board.regions.ids.map(LibraryObjectID.region) + board.texts.ids.map(LibraryObjectID.text)
    #expect(pads.count == 200 && !others.isEmpty)
    let sets: [Set<LibraryObjectID>] = [[pads[0]], [pads[100]], [pads[199]], Set(pads.prefix(3)), Set(others), Set(pads + others)] + others.map { [$0] }
    for ids in sets {
        let expected = try wholeItem(ids, in: item)
        #expect(!expected.isEmpty)
        #expect(try LibraryScene.objects(ids, in: item) == expected)
    }
    // Each pad's copper plus its solder mask opening.
    #expect(try LibraryScene.objects([pads[100]], in: item).contains { $0.layer.rawValue == 0x0103000A })

    let clock = ContinuousClock()
    let old = try clock.measure { for _ in 0..<100 { _ = try wholeItem([pads[100]], in: item) } }
    let new = try clock.measure { for _ in 0..<100 { _ = try LibraryScene.objects([pads[100]], in: item) } }
    print("edit overlay, 100 updates on a 200-pad footprint: whole item \(old), edited pad only \(new)")
}

/// B1797: a pin parameter carries part -1 and display mode 0 (Altium writes part -1 on every one): it draws with its pin, on
/// the pin's part and display mode only.
@Test func pinParameterShowsOnItsPinsPartAndDisplayMode() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
    var item = try #require(archive.original.order.first.flatMap { archive.original.items[$0] }), sheet = try #require(item.schematic)
    let pin = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .pin && sheet.nodes[$0]?.part == 2 })
    var parameter = SchematicNode(recordKind: 41, content: .text("PINTWO"), properties: ["NAME": "Added"])
    parameter.parent = pin; parameter.location = try #require(sheet.nodes[pin]).location
    sheet.drawingOrder.append(sheet.nodes.append(parameter))
    func shown(_ part: Int, _ mode: Int) throws -> Bool {
        item.schematic = sheet
        return try LibraryScene.build(item, part: part, displayMode: mode).objects.contains { if case let .text(t) = $0.geometry { t.text == "PINTWO" } else { false } }
    }
    #expect(try !shown(1, 0) && shown(2, 0) && !shown(2, 1))
    var alternate = try #require(sheet.nodes[pin]); alternate.displayMode = 1; try sheet.nodes.update(pin, to: alternate)
    #expect(try !shown(2, 0) && shown(2, 1) && !shown(1, 1))
}
