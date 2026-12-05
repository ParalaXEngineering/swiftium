import Foundation
import Testing
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import AltiumFormats

@Test func sheetPlacementDefaultsTemplatesNumberingAndTransforms() throws {
    let entry = SheetPlacement.template(.busEntry)
    #expect(entry.content == .path([.init(), .init(x: 1_000_000, y: 1_000_000)], closed: false))
    #expect(SheetPlacement.template(.offSheet).properties["ISCROSSSHEETCONNECTOR"] == "T")
    #expect(SheetPlacement.template(.differentialPair).properties["NAME"] == "DIFFPAIR")
    var label = SheetPlacement.template(.netLabel)
    label.location = .init(x: 2_000_000, y: 3_000_000); label.content = .text("NET009"); label.color = 123
    let remembered = try SheetPlacement.rememberedTemplate(label, tool: .netLabel)
    #expect(remembered.location == .init() && remembered.color == 123)
    let next = SheetPlacement.nextTemplate(remembered, tool: .netLabel)
    #expect(next.content == .text("NET010"))
    #expect(SheetPlacement.template(.netLabel, remembered: next) == next)
    let partTurns = SheetPlacement.partTurns(3, mirrored: false, quarterTurns: -3, flip: true)
    #expect(partTurns.turns == 2 && partTurns.mirrored)
    let turned = try SheetPlacement.transformedTemplate(next, quarterTurns: 1, flip: true)
    #expect(turned.orientation == 1 && turned.color == 123)
    let state = SheetPlacement.State(tool: .netLabel, template: next, sheet: Schematic())
    let root = try SheetPlacement.root(state, [.init(x: 4_000_000, y: 5_000_000)])
    #expect(root.location == .init(x: 4_000_000, y: 5_000_000) && root.content == .text("NET010"))
    #expect(try SheetPlacement.root(state, [.init()], typed: root) == root)
    #expect(throws: CommandError.self) { try SheetPlacement.root(state, [.init()], typed: SchematicNode.altiumDefault(.wire)) }
    var designator = SchematicNode.altiumDefault(.designator); designator.content = .text("R09")
    #expect(SheetPlacement.nextTemplate(designator, tool: .part).content == .text("R10"))
    designator.content = .text("U?")
    #expect(SheetPlacement.nextTemplate(designator, tool: .part) == designator)
    label.location.x = .min
    #expect(throws: (any Error).self) { try SheetPlacement.rememberedTemplate(label, tool: .netLabel) }
}

@Test func sheetPlacementOrthogonalRoutesAndResolvesEntryOwners() throws {
    let points: [SchematicPoint] = [.init(), .init(x: 3_000_000, y: 2_000_000), .init(x: 3_000_000, y: 2_000_000), .init(x: 3_000_000, y: 4_000_000)]
    let expected: [SchematicPoint] = [.init(), .init(x: 3_000_000, y: 0), .init(x: 3_000_000, y: 2_000_000), .init(x: 3_000_000, y: 4_000_000)]
    #expect(SheetPlacement.orthogonal(points) == expected)
    #expect(SheetPlacement.orthogonal([]).isEmpty)
    for tool: PlacementTool in [.wire, .bus, .signalHarness] {
        let placed = try #require(try SheetPlacement.placement(.init(tool: tool, sheet: Schematic()), points))
        #expect(placed.node?.content == .path(expected, closed: false))
        #expect(placed.edits.count == 1)
    }
    var sheet = Schematic()
    var box = SchematicNode.altiumDefault(.sheetSymbol)
    box.location = .init(x: 1_000_000, y: 5_000_000); box.content = .rectangle(.init(x: 5_000_000, y: 1_000_000))
    let first = sheet.nodes.append(box), last = sheet.nodes.append(box); sheet.drawingOrder = [first, last]
    let at = SchematicPoint(x: 1_000_000, y: 3_000_000)
    #expect(SheetPlacement.entryOwner(.sheetEntry, at: at, in: sheet, grid: 1_000_000) == last)
    #expect(SheetPlacement.entryOwner(.harnessEntry, at: at, in: sheet, grid: 1_000_000) == nil)
    #expect(SheetPlacement.entryOwner(.sheetEntry, at: .init(x: -1, y: 3_000_000), in: sheet, grid: 1_000_000) == nil)
    #expect(SheetPlacement.entryOwner(.sheetEntry, at: at, in: sheet, grid: .infinity) == nil)
    let entry = try #require(try SheetPlacement.placement(.init(tool: .sheetEntry, sheet: sheet, text: "IN"), [at])).node
    #expect(entry?.parent == last && entry?.properties["NAME"] == "IN")
    #expect(entry?.location == .init())
    #expect(throws: (any Error).self) { try SheetPlacement.placement(.init(tool: .harnessEntry, sheet: sheet), [at]) }
}

@Test func sheetPlacementOwnsCompositeParametersAndPreparedParts() async throws {
    let sheet = Schematic(), point = SchematicPoint(x: 2_000_000, y: 3_000_000)
    let symbol = try await EditableLibraryArchive.newLibrary(kind: .schematic).original
    let prepared = try SchematicEdit.place(symbol.items[symbol.order[0]]!, at: .init(), library: "Parts.SchLib")
    var designator = SchematicNode.altiumDefault(.designator); designator.content = .text("U09"); designator.color = 321
    let result = try #require(try SheetPlacement.placement(.init(tool: .part, sheet: sheet, symbol: prepared, designator: designator), [point]))
    #expect(result.node?.content == .text("U09") && result.node?.color == 321)
    guard case let .insert(fragment, _) = result.edits[0] else { Issue.record("Expected prepared fragment"); return }
    #expect(fragment.nodes[fragment.drawingOrder[0]]?.location == point)
    #expect(throws: (any Error).self) { try SheetPlacement.placement(.init(tool: .part, sheet: sheet), [point]) }
    var parameter = SchematicNode.altiumDefault(.parameter); parameter.properties["NAME"] = "ClassName"; parameter.content = .text("Fast")
    parameter.location = point
    parameter = try SheetPlacement.rememberedParameters([parameter], relativeTo: point)[0]
    #expect(parameter.location == .init())
    let directive = try #require(try SheetPlacement.placement(.init(tool: .parameterSet, sheet: sheet, parameters: [parameter]), [point]))
    guard case let .insert(group, _) = directive.edits[0] else { Issue.record("Expected directive"); return }
    let child = try #require(group.nodes[group.drawingOrder.last!])
    #expect(child.parent == group.drawingOrder[0] && child.location == point && child.content == .text("Fast"))
}

@Test func sheetPlacementPreservesExplicitGraphicOwners() throws {
    var sheet = Schematic()
    let owner = sheet.nodes.append(.altiumDefault(.component)); sheet.drawingOrder = [owner]
    let point = SchematicPoint(x: 2_000_000, y: 3_000_000)
    let result = try #require(try SheetPlacement.placement(.init(tool: .text, sheet: sheet, owner: owner, text: "Owned"), [point]))
    guard case let .add(node, _) = result.edits[0] else { Issue.record("Expected owned record"); return }
    #expect(node.parent == owner && node.location == point && node.content == .text("Owned"))
}

@Test func sheetPlacementNumbersPreparedDesignatorWithoutReplacingStyle() async throws {
    let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    var item = archive.original.items[archive.original.order[0]]!
    var symbol = item.schematic!
    let id = try #require(symbol.drawingOrder.first { symbol.nodes[$0]?.record == .designator })
    var designator = symbol.nodes[id]!
    designator.font = 2; designator.hidden = true; designator.color = 123; designator.properties["READONLYSTATE"] = "1"
    try symbol.nodes.update(id, to: designator); item.schematic = symbol
    item.fonts.append(.init(name: "Arial", size: 12))
    let prepared = try SchematicEdit.place(item, at: .init(), library: "Parts.SchLib")
    let result = try #require(try SheetPlacement.placement(.init(tool: .part, sheet: Schematic(), symbol: prepared, text: "U09"), [.init()]))
    let numbered = try #require(result.node)
    #expect(numbered.content == .text("U09"))
    #expect(numbered.font == 2 && numbered.hidden && numbered.color == 123 && numbered.properties["READONLYSTATE"] == "1")
    #expect(SheetPlacement.nextTemplate(numbered, tool: .part).content == .text("U10"))
}

@Test func placementSnapGridObjectTargetsAndLimits() async throws {
    #expect(PlacementSnap.grid(.init(x: 1_490_000, y: -1_500_000), step: 1_000_000) == .init(x: 1_000_000, y: -2_000_000))
    #expect(PlacementSnap.grid(.init(x: 10.6, y: 20.2), step: 1_000_000, enabled: false) == .init(x: 11, y: 20))
    #expect(PlacementSnap.grid(.init(x: .infinity, y: 0), step: 1) == nil)
    #expect(PlacementSnap.grid(.init(x: Double(Int64.max), y: 0), step: 1) == nil)
    #expect(PlacementSnap.grid(.init(x: 0, y: 0), step: .nan) == nil)
    let archive = try await EditableLibraryArchive.newLibrary(kind: .pcb)
    var board = archive.original.items[archive.original.order[0]]!.board!
    let shape = PadShape(shape: 2, sizeX: 600_000, sizeY: 1_000_000), header = PrimitiveHeader(layer: .init(0x0100_0001))
    let pad = board.pads.append(.init(header: header, designator: "1", x: 1_230_000, y: 2_340_000, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0))
    let via = board.vias.append(.altiumDefault(x: 4_000_000, y: 5_000_000))
    let track = board.tracks.append(.init(header: header, startX: 6_000_000, startY: 7_000_000, endX: 8_000_000, endY: 9_000_000, width: 60_000))
    _ = board.arcs.append(.init(header: header, centerX: 10_000_000, centerY: 11_000_000, radius: 1_000_000, startAngle: 0, endAngle: 90, width: 60_000))
    let anchors = PlacementSnap.anchors(in: board, targets: [.pads,.vias,.vertices,.arcs])
    #expect(anchors.count == 7 && anchors[0] == .init(x: 1_230_000, y: 2_340_000))
    #expect(PlacementSnap.anchors(in: board, targets: [.pads,.vias], visible: [.pad(pad),.via(via)], excluding: [.via(via)]).count == 1)
    #expect(PlacementSnap.anchors(in: board, targets: [.vertices], excluding: [.track(track)]).isEmpty)
    let options = PlacementSnap.Options(grid: 1_000_000, objects: [.pads], ticksPerPoint: 10_000)
    let snapped = PlacementSnap.point(.init(x: 1_240_000, y: 2_350_000), options: options, anchors: anchors)
    #expect(snapped?.point == .init(x: 1_230_000, y: 2_340_000) && snapped?.marker == anchors[0])
    #expect(PlacementSnap.point(.init(x: 1_400_000, y: 2_400_000), options: options, anchors: anchors)?.point == .init(x: 1_000_000, y: 2_000_000))
    #expect(try PlacementSnap.points([.init(x: 1_240_000, y: 2_350_000)], options: options, board: board) == [.init(x: 1_230_000, y: 2_340_000)])
    #expect(throws: CommandError.self) { try PlacementSnap.points([.init()], options: .init(grid: -1)) }
    #expect(throws: CommandError.self) { try PlacementSnap.points([.init()], options: .init(ticksPerPoint: 0)) }
    #expect(try PlacementSnap.points([.init(x: 123, y: 456)], options: nil) == [.init(x: 123, y: 456)])
}
