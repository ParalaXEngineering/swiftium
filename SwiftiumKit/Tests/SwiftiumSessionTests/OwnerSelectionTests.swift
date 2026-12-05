import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Test func openRexOwnerSelectionSpeed() throws {
    let url = Corpus.root.appending(path: "openrex-v1i1/design/[03] - CPU - DDR3, DDR3 MEM.SchDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("OpenRex sample missing") }
    let sheet = try SchematicDocument(contentsOf: url).schematic
    let scene = SchematicSceneBuilder.build(sheet), clock = ContinuousClock()
    func top(_ id: SchematicNodeID) -> SchematicNodeID? {
        guard let parent = sheet.nodes[id]?.parent, sheet.nodes[parent]?.record != .sheet else { return id }
        return SchematicPicker.owner(of: parent, in: sheet).flatMap(top)
    }
    var elapsed: [Double] = [], ids = Set<SchematicNodeID>()
    for _ in 0..<5 {
        let start = clock.now
        ids = Set(scene.objects.compactMap { $0.identity.schematic.flatMap { SchematicPicker.owner(of: $0, in: sheet) }.flatMap(top) })
        let info = ObjectInfo.schematicSelection(ids, in: sheet, sheetName: "DDR3")
        let duration = clock.now - start
        elapsed.append(Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15)
        #expect(info != nil)
    }
    print("K1 Debug Cmd-A owners + info: \(elapsed) ms; median \(elapsed.sorted()[2]) ms, \(ids.count) objects")
    #expect(elapsed.min()! < 1_000, "Cmd-A must not rebuild whole-sheet inspection for every selected object")
    let part = try #require(ids.first { sheet.nodes[$0]?.record == .component }), objects = SchematicObjects(sheet)
    let inspection = ObjectInfo.schematic(part, in: sheet, sheetName: "DDR3")
    let inspecting = clock.now
    let cached = ObjectInfo.schematic(part, in: sheet, sheetName: "DDR3", objects: objects)
    print("K1 Debug cached part info: \(clock.now - inspecting)")
    #expect(cached == inspection)
    var node = SchematicNode.altiumDefault(.wire)
    node.content = .path([.init(x: 0, y: 0), .init(x: 100_000, y: 0)], closed: false)
    let preview = SheetPreview(sheet), drawing = clock.now
    _ = try preview.build([.add(node)], theme: .swiftium)
    print("K1 Debug wire preview step: \(clock.now - drawing)")
}

@Test func ownerSelectionShowsOnlyCommonProperties() throws {
    var sheet = Schematic()
    var a = SchematicNode.altiumDefault(.wire)
    a.content = .path([.init(x: 0, y: 0), .init(x: 100_000, y: 0)], closed: false)
    var b = a; b.content = .path([.init(x: 0, y: 200_000), .init(x: 300_000, y: 200_000)], closed: false)
    let ids = Set([sheet.nodes.append(a), sheet.nodes.append(b)])
    let summary = try #require(ObjectInfo.schematicSelection(ids, in: sheet, sheetName: "Sheet"))
    #expect(summary.title == "2 objects" && summary.subtitle == "2 Wire")
    #expect(summary.parameters.isEmpty && summary.links.isEmpty && summary.notes.isEmpty)
    let common = summary.properties
    #expect(common.contains { $0.name == "Line width" })
    #expect(!common.contains { $0.name == "Vertices" || $0.name == "Y" || $0.name == "Length" })
    let library = try #require(LibraryProperties.selectionInfo([.init(.node(a)), .init(.node(b))], .init(unit: .mil)))
    let expected = ObjectInfo.summary([LibraryProperties.info(.init(.node(a)), .init(unit: .mil)), LibraryProperties.info(.init(.node(b)), .init(unit: .mil))])
    #expect(library.properties.filter { $0.name != "Selection" } == expected?.properties.filter { $0.name != "Kind" })
}

@Test func ownerDragGraphAndCommitSafetyStaySeparateAndRejectAStaleBase() throws {
    var document = try SchematicDocument.newSheet()
    var wire = SchematicNode.altiumDefault(.wire)
    wire.content = .path([.init(x: 0, y: 0), .init(x: 100_000, y: 0)], closed: false)
    document = try SchematicEdit.add(wire).apply(to: document)
    let sheet = document.schematic, id = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .wire })
    let graph = try SheetDrag(sheet, [id]), ready = graph.preparingCommit()
    let preview = SheetPreview(sheet)
    let basic = try preview.build([.drag([id], dx: 0, dy: 100_000)], drag: graph)
    let prepared = try preview.build([.drag([id], dx: 0, dy: 100_000)], drag: ready)
    #expect(String(describing: basic.objects) == String(describing: prepared.objects) && basic.touched == prepared.touched)
    let moved = try SchematicEdit.preparedDrag(ready, dx: 0, dy: 100_000).apply(to: document)
    let reopened = try SchematicDocument(data: moved.preservingData(moved.schematic))
    #expect(reopened.schematic.nodes.ids.contains { node in
        guard case let .path(points, _)? = reopened.schematic.nodes[node]?.content else { return false }
        return points == [.init(x: 0, y: 100_000), .init(x: 100_000, y: 100_000)]
    })
    let changed = try SchematicEdit.move([id], dx: 100_000, dy: 0).apply(to: document)
    #expect(throws: CommandError.self) { try SchematicEdit.preparedDrag(ready, dx: 0, dy: 100_000).apply(to: changed) }
}

@Test func ownerDirectiveSelectionReadsRealCommonClasses() throws {
    var sheet = Schematic()
    var ids = Set<SchematicNodeID>(), parameters: [SchematicNodeID] = []
    for name in ["Fast", "Slow"] {
        let id = sheet.nodes.append(SchematicNode.altiumDefault(.parameterSet)); ids.insert(id); sheet.drawingOrder.append(id)
        var parameter = SchematicNode.altiumDefault(.parameter); parameter.parent = id; parameter.properties["NAME"] = "ClassName"; parameter.content = .text(name)
        let child = sheet.nodes.append(parameter); sheet.drawingOrder.append(child); parameters.append(child)
    }
    let unlike = ObjectInfo.schematicSelection(ids, in: sheet, sheetName: "Sheet")
    #expect(unlike?.properties.contains { $0.name == "Net class" } == false)
    var same = try #require(sheet.nodes[parameters[1]]); same.content = .text("Fast"); try sheet.nodes.update(parameters[1], to: same)
    let like = ObjectInfo.schematicSelection(ids, in: sheet, sheetName: "Sheet")
    #expect(like?.properties.contains { $0.name == "Net class" && $0.value == "Fast" } == true)
}

@Test func openRexOwnerColdPickingSpeed() throws {
    let url = Corpus.root.appending(path: "openrex-v1i1/design/[03] - CPU - DDR3, DDR3 MEM.SchDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("OpenRex sample missing") }
    let sheet = try SchematicDocument(contentsOf: url).schematic
    let scene = SchematicSceneBuilder.build(sheet), clock = ContinuousClock()
    let point = ScenePoint(x: scene.bounds.minX - 1_000_000, y: scene.bounds.minY - 1_000_000)
    let start = clock.now
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: 10_000).isEmpty)
    let cold = clock.now - start, warmStart = clock.now
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: 10_000).isEmpty)
    #if DEBUG
    let configuration = "Debug"
    #else
    let configuration = "Release"
    #endif
    print("K1 \(configuration) DDR3 distant pick cold: \(cold); warm: \(clock.now - warmStart); \(scene.objects.count) scene objects")
}
