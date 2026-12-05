#if os(macOS)
import Foundation
import ImageIO
import Testing
import AltiumFormats
import AltiumContainer
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport

private final class PlacementCLIMarker {}
private func placementCLI(_ command: String, input: URL, output: URL, script: URL, steps: [[String: Any]]) throws -> (Int32, [String: Any]) {
    try JSONSerialization.data(withJSONObject: steps).write(to: script)
    let process = try TestProcess.run(Bundle(for: PlacementCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        [command, input.path, "--script", script.path, "--output", output.path, "--json"])
    let data = Data(process.out.utf8)
    let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any], "status \(process.status), stderr: \(process.err)")
    #expect(process.status == 0, "\(String(decoding: data, as: UTF8.self))")
    return (process.status, result)
}
private func placementJSON<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) }

@Test(arguments: [false, true]) func smoothBezierCLIScriptsKeepExplicitPointsAndReopen(library: Bool) async throws {
    let folder = Corpus.package.appending(path: ".build/qb1-cli/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let ext = library ? "SchLib" : "SchDoc", command = library ? "library-script" : "sheet-script"
    let input = folder.appending(path: "Input." + ext), output = folder.appending(path: "Smooth." + ext)
    let script = folder.appending(path: "steps.json")
    var item: String?
    if library {
        let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        try archive.container.data.write(to: input); item = archive.original.items[archive.original.order[0]]!.name
    } else { try SchematicDocument.newSheet().originalData.write(to: input) }
    let clicks: [SchematicPoint] = [.init(), .init(x: 1_000_000, y: 2_000_000), .init(x: 3_000_000), .init(x: 5_000_000, y: 1_000_000), .init(x: 7_000_000)]
    var step: [String: Any] = ["action": "place", "tool": "bezier", "smooth": true, "points": try placementJSON(clicks)]
    if let item { step["item"] = item }
    func read(_ file: URL) throws -> (Schematic, [SchematicSourceStream]) {
        if let item {
            let symbol = try SchematicLibrary(contentsOf: file).symbol(named: item, preservingRoot: true)
            return (symbol.schematic, symbol.streams)
        }
        let document = try SchematicDocument(contentsOf: file)
        return (document.schematic, document.streams)
    }
    func curve(_ file: URL) throws -> [SchematicPoint] {
        let (sheet, _) = try read(file)
        let node = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.last { $0.record == .bezier })
        guard case let .path(points, false) = node.content else { throw CommandError.invalidArgument("Expected Bezier") }
        return points
    }
    #expect(try placementCLI(command, input: input, output: output, script: script, steps: [step]).0 == 0)
    #expect(try curve(output) == PlacementSequence.smoothBezier(clicks))
    #expect(try curve(output).count == 10)
    // Explicit cubic points retain their old meaning, including the omitted option and smooth:false.
    let explicit: [SchematicPoint] = [.init(), .init(x: 1_000_000, y: 2_000_000), .init(x: 2_000_000, y: 2_000_000), .init(x: 3_000_000)]
    step["points"] = try placementJSON(explicit); step.removeValue(forKey: "smooth")
    let original = folder.appending(path: "Explicit." + ext), unchanged = folder.appending(path: "False." + ext)
    #expect(try placementCLI(command, input: input, output: original, script: script, steps: [step]).0 == 0)
    step["smooth"] = false
    #expect(try placementCLI(command, input: input, output: unchanged, script: script, steps: [step]).0 == 0)
    #expect(try curve(original) == explicit && curve(unchanged) == explicit)
    // Compare native bytes after removing only the randomly allocated UNIQUEID value.
    func records(_ file: URL) throws -> [Data] {
        try read(file).1.flatMap { stream in
            stream.records.map { range in
                let data = stream.data.subdata(in: range)
                guard let start = data.range(of: Data("UNIQUEID=".utf8))?.upperBound else { return data }
                var normalized = data
                normalized.replaceSubrange(start..<min(start + 8, data.endIndex), with: Data(repeating: 65, count: 8))
                return normalized
            }
        }
    }
    #expect(try records(original) == records(unchanged))
    // QM-S1 writes native graphic field order and omitted defaults, including explicit-point placement.
    let prefix = "|RECORD=5" + (library ? "|OWNERINDEX=0|INDEXINSHEET=2|OWNERPARTID=1" : "|OWNERPARTID=-1")
        + "|LINEWIDTH=1|COLOR=255|LOCATIONCOUNT=4"
    let coordinates = "|X1=0|Y1=0|X2=10|Y2=20|X3=20|Y3=20|X4=30|Y4=0"
    let identity = library ? "" : "|UNIQUEID=AAAAAAAA"
    let baseline = Data((prefix + coordinates + identity).utf8) + Data([0])
    let native = try #require(records(original).last { $0.range(of: Data("|RECORD=5|".utf8)) != nil })
    #expect(native.suffix(baseline.count) == baseline)
    // Incomplete smooth input is refused before any output is published.
    step["smooth"] = true; step["points"] = try placementJSON(Array(clicks.prefix(2)))
    try JSONSerialization.data(withJSONObject: [step]).write(to: script)
    let refused = folder.appending(path: "Refused." + ext)
    let process = try TestProcess.run(Bundle(for: PlacementCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        [command, input.path, "--script", script.path, "--output", refused.path, "--json"])
    #expect(process.status != 0 && !FileManager.default.fileExists(atPath: refused.path))
}

@Test func placementCLIPartKeepsDesignatorAutoPositionTemplate() async throws {
    let folder = Corpus.package.appending(path: ".build/fix-q-l2m-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    let item = library.original.items[library.original.order[0]]!
    let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc"), parts = folder.appending(path: "Parts.SchLib")
    try library.container.data.write(to: parts)
    try SchematicDocument.newSheet().originalData.write(to: input)
    var designator = SchematicNode.altiumDefault(.designator)
    designator.properties["NOTAUTOPOSITION"] = "T"
    let steps: [[String: Any]] = [
        ["action": "placement-template", "tool": "part", "value": try placementJSON(designator)],
        ["action": "place-part", "library": parts.path, "symbol": item.name, "points": [["x": 2_000_000, "y": 3_000_000]]]]
    #expect(try placementCLI("sheet-script", input: input, output: output, script: folder.appending(path: "Steps.json"), steps: steps).0 == 0)
    let sheet = try SchematicDocument(contentsOf: output).schematic
    let placed = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .designator })
    #expect(placed.properties["NOTAUTOPOSITION"] == "T")
}

@Test func placementCLIInspectClassifiesSchematicSubtypes() throws {
    let folder = Corpus.package.appending(path: ".build/i9-selection-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc")
    try SchematicDocument.newSheet().originalData.write(to: input)
    let tools = ["powerPort", "offSheet", "parameterSet", "differentialPair"]
    let kinds = ["Power port", "Off Sheet Connector", "Parameter set", "Differential Pair"]
    let steps: [[String: Any]] = tools.enumerated().map { index, tool in
        ["action": "place", "record": tool, "points": [["x": (index + 1) * 10_000_000, "y": 10_000_000]]]
    }
    #expect(try placementCLI("sheet-script", input: input, output: output, script: folder.appending(path: "Steps.json"), steps: steps).0 == 0)
    let sheet = try SchematicDocument(contentsOf: output).schematic
    let ids = sheet.drawingOrder.filter { [.powerPort, .parameterSet].contains(sheet.nodes[$0]?.record) }
    #expect(ids.count == kinds.count)
    for (id, kind) in zip(ids, kinds) {
        let process = try TestProcess.run(Bundle(for: PlacementCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["inspect", output.path, "--object", id.description, "--json"])
        let data = Data(process.out.utf8)
        #expect(process.status == 0)
        let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((result["info"] as? [String: Any])?["kind"] as? String == kind)
    }
}

@Test func placementCLILibraryDefaultsNumberingTemplatesRoutesAndSnapping() async throws {
    let folder = Corpus.package.appending(path: ".build/a5-library-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let script = folder.appending(path: "steps.json")
    for schematic in [true, false] {
        let archive = try await EditableLibraryArchive.newLibrary(kind: schematic ? .schematic : .pcb)
        let name = archive.original.items[archive.original.order[0]]!.name
        let input = folder.appending(path: schematic ? "Input.SchLib" : "Input.PcbLib"), output = folder.appending(path: schematic ? "Output.SchLib" : "Output.PcbLib")
        try archive.container.data.write(to: input)
        let tool = schematic ? "pin" : "pad"
        var template = LibraryPlacement.defaultPrimitive(schematic ? .pin : .pad, schematic: schematic)
        if schematic, case var .node(node) = template {
            if case let .pin(length, flags, _, _) = node.content { node.content = .pin(length: length, conglomerate: flags, name: "Input", designator: "A09") }
            template = .node(node)
        } else if case var .pad(pad) = template { pad.designator = "A09"; template = .pad(pad) }
        let steps: [[String: Any]] = [
            ["action": "placement-template", "item": name, "tool": tool, "value": try placementJSON(template)],
            ["action": "turn-placement", "item": name, "tool": tool, "quarterTurns": 1],
            ["action": "place", "item": name, "tool": tool, "point": ["x": 1_440_000, "y": 2_440_000], "snap": ["grid": 1_000_000]],
            ["action": "place", "item": name, "tool": tool, "point": ["x": 3_000_000, "y": 2_000_000]],
            ["action": "wire", "item": name, "points": [["x": 10_000_000, "y": 10_000_000], ["x": 12_000_000, "y": 13_000_000]]],
            ["action": "undo"], ["action": "redo"],
            ["action": "place", "item": name, "tool": schematic ? "rectangle" : "fill", "defaults": true, "point": ["x": 20_000_000, "y": 20_000_000]]
        ]
        let result = try placementCLI("library-script", input: input, output: output, script: script, steps: steps)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 6)
        if schematic {
            let symbol = try SchematicLibrary(contentsOf: output).symbol(named: name, preservingRoot: true), pins = symbol.schematic.all(SchematicPin.init)
            #expect(pins.map(\.designator) == ["A09", "A10"])
            #expect(pins[0].location == .init(x: 1_000_000, y: 2_000_000))
            #expect(pins.allSatisfy { $0.name == "Input" })
            #expect(symbol.schematic.drawingOrder.contains { symbol.schematic.nodes[$0]?.record == .rectangle && symbol.schematic.nodes[$0]?.content == .rectangle(.init(x: 24_000_000, y: 22_000_000)) })
            let lines = symbol.schematic.drawingOrder.compactMap { symbol.schematic.nodes[$0] }.filter { $0.record == .polyline }
            #expect(lines.last?.content == .path([.init(x: 10_000_000, y: 10_000_000), .init(x: 12_000_000, y: 10_000_000), .init(x: 12_000_000, y: 13_000_000)], closed: false))
        } else {
            let board = try await PcbLibrary(contentsOf: output).footprint(named: name).board
            #expect(board.pads.ids.compactMap { board.pads[$0]?.designator } == ["A09", "A10"])
            #expect(board.pads.ids.allSatisfy { board.pads[$0]?.rotation == 90 })
            #expect(board.tracks.count == 2)
            #expect(board.fills.ids.contains { board.fills[$0]?.x2 == 24_000_000 && board.fills[$0]?.y2 == 22_000_000 })
            let snapped = folder.appending(path: "Snapped.PcbLib")
            let snappedResult = try placementCLI("library-script", input: output, output: snapped, script: script, steps: [
                ["action": "place", "item": name, "tool": "via", "point": ["x": 1_010_000, "y": 2_010_000], "snap": ["grid": 1_000_000, "objects": ["pads"], "ticksPerPoint": 10_000]]
            ])
            #expect(snappedResult.0 == 0)
            let saved = try await PcbLibrary(contentsOf: snapped).footprint(named: name).board
            #expect(saved.vias.ids.contains { saved.vias[$0]?.x == 1_000_000 && saved.vias[$0]?.y == 2_000_000 })
        }
        #expect(try Data(contentsOf: input) == archive.container.data)
    }
}

@Test func placementCLISheetRoutesNumbersResolvesOwnersAndPlacesParts() async throws {
    let folder = Corpus.package.appending(path: ".build/a5-sheet-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc"), script = folder.appending(path: "steps.json")
    let original = schematicFixture(["|RECORD=31"]); try original.write(to: input)
    let library = folder.appending(path: "Parts.SchLib"), archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    try archive.container.data.write(to: library)
    let name = archive.original.items[archive.original.order[0]]!.name
    var template = SheetPlacement.template(.netLabel); template.content = .text("SIG009"); template.color = 123
    let steps: [[String: Any]] = [
        ["action": "placement-template", "tool": "netLabel", "value": try placementJSON(template)],
        ["action": "place", "record": "wire", "points": [["x": 1_400_000, "y": 2_400_000], ["x": 4_400_000, "y": 5_400_000]], "snap": ["grid": 1_000_000]],
        ["action": "place", "record": "netLabel", "points": [["x": 1_000_000, "y": 2_000_000]]],
        ["action": "place", "record": "netLabel", "points": [["x": 4_000_000, "y": 5_000_000]]],
        ["action": "wire", "record": "bus", "points": [["x": 20_000_000, "y": 20_000_000], ["x": 23_000_000, "y": 24_000_000]]],
        ["action": "place", "record": "sheetSymbol", "text": "Child", "file": "Child.SchDoc", "points": [["x": 10_000_000, "y": 10_000_000], ["x": 15_000_000, "y": 15_000_000]]],
        ["action": "place", "record": "sheetEntry", "text": "IN", "points": [["x": 10_000_000, "y": 12_000_000]]],
        ["action": "place", "record": "note", "defaults": true, "points": [["x": 50_000_000, "y": 50_000_000]]],
        ["action": "turn-placement", "tool": "part", "quarterTurns": 1],
        ["action": "place-part", "library": library.path, "symbol": name, "text": "U09", "points": [["x": 30_000_000, "y": 30_000_000]]],
        ["action": "place-part", "library": library.path, "symbol": name, "points": [["x": 40_000_000, "y": 30_000_000]]]
    ]
    let result = try placementCLI("sheet-script", input: input, output: output, script: script, steps: steps)
    #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 9)
    let sheet = try SchematicDocument(contentsOf: output).schematic
    #expect(sheet.all(SchematicNetLabel.init).map(\.text) == ["SIG009", "SIG010"])
    let wire = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .wire })
    #expect(wire.content == .path([.init(x: 1_000_000, y: 2_000_000), .init(x: 4_000_000, y: 2_000_000), .init(x: 4_000_000, y: 5_000_000)], closed: false))
    let bus = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .bus })
    #expect(bus.content == .path([.init(x: 20_000_000, y: 20_000_000), .init(x: 23_000_000, y: 20_000_000), .init(x: 23_000_000, y: 24_000_000)], closed: false))
    let entryID = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .sheetEntry })
    #expect(sheet.nodes[entryID]?.parent.flatMap { sheet.nodes[$0]?.record } == .sheetSymbol)
    #expect(sheet.drawingOrder.contains { sheet.nodes[$0]?.record == .sheetFileName && sheet.nodes[$0]?.content == .text("Child.SchDoc") })
    let parts = SchematicObjects(sheet).components
    #expect(parts.map(\.reference) == ["U09", "U10"])
    #expect(parts.allSatisfy { sheet.nodes[$0.id]?.orientation == 1 })
    #expect(sheet.drawingOrder.contains { sheet.nodes[$0]?.record == .note && sheet.nodes[$0]?.content == .rectangle(.init(x: 54_000_000, y: 52_000_000)) })
    #expect(parts.compactMap { sheet.nodes[$0.id]?.location } == [.init(x: 30_000_000, y: 30_000_000), .init(x: 40_000_000, y: 30_000_000)])
    #expect(try Data(contentsOf: input) == original)
}

@Test func placementCLIExplicitOwnerSurvivesMoveDeleteAndReopen() throws {
    let folder = Corpus.package.appending(path: ".build/a5-owner-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.SchDoc"), placed = folder.appending(path: "Placed.SchDoc"), moved = folder.appending(path: "Moved.SchDoc"), deleted = folder.appending(path: "Deleted.SchDoc"), script = folder.appending(path: "steps.json")
    let original = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=U1"])
    try original.write(to: input)
    #expect(try placementCLI("sheet-script", input: input, output: placed, script: script, steps: [
        ["action": "place", "record": "label", "slots": [1], "text": "Owned", "points": [["x": 2_000_000, "y": 3_000_000]]]
    ]).0 == 0)
    let sheet = try SchematicDocument(contentsOf: placed).schematic
    let label = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .label })
    #expect(label.parent.flatMap { sheet.nodes[$0]?.record } == .component)
    #expect(label.location == .init(x: 2_000_000, y: 3_000_000))
    let owner = try #require(label.parent)
    #expect(try placementCLI("sheet-script", input: placed, output: moved, script: script, steps: [
        ["action": "move", "slots": [owner.slot], "dx": 1_000_000, "dy": 2_000_000]
    ]).0 == 0)
    let movedSheet = try SchematicDocument(contentsOf: moved).schematic
    let movedLabel = try #require(movedSheet.drawingOrder.compactMap { movedSheet.nodes[$0] }.first { $0.record == .label })
    #expect(movedLabel.parent.flatMap { movedSheet.nodes[$0]?.record } == .component)
    #expect(movedLabel.location == .init(x: 3_000_000, y: 5_000_000))
    #expect(try placementCLI("sheet-script", input: moved, output: deleted, script: script, steps: [
        ["action": "delete", "slots": [try #require(movedLabel.parent).slot]]
    ]).0 == 0)
    let deletedSheet = try SchematicDocument(contentsOf: deleted).schematic
    #expect(!deletedSheet.drawingOrder.contains { [.component, .label, .designator].contains(deletedSheet.nodes[$0]?.record) })
    #expect(try Data(contentsOf: input) == original)
}

@Test func placementCLIRemembersFootprintLayerAndHonoursExplicitLayer() async throws {
    let folder = Corpus.package.appending(path: ".build/a5-layer-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.PcbLib"), output = folder.appending(path: "Output.PcbLib"), script = folder.appending(path: "steps.json")
    let archive = try await EditableLibraryArchive.newLibrary(kind: .pcb), name = archive.original.items[archive.original.order[0]]!.name
    try archive.container.data.write(to: input)
    let bottom = PcbLayer(0x0100_FFFF), overlay = PcbLayer(0x0103_0007)
    guard case var .pad(pad) = LibraryPlacement.defaultPrimitive(.pad, schematic: false),
          case var .text(text) = LibraryPlacement.defaultPrimitive(.text, schematic: false) else { Issue.record("Expected defaults"); return }
    pad.header.layer = bottom; text.header.layer = overlay
    #expect(try placementCLI("library-script", input: input, output: output, script: script, steps: [
        ["action": "placement-template", "item": name, "tool": "pad", "value": try placementJSON(LibraryPrimitive.pad(pad))],
        ["action": "place", "item": name, "tool": "pad", "point": ["x": 1_000_000, "y": 1_000_000]],
        ["action": "place", "item": name, "tool": "pad", "layer": try placementJSON(LibraryPlacement.topLayer), "point": ["x": 2_000_000, "y": 1_000_000]],
        ["action": "placement-template", "item": name, "tool": "text", "value": try placementJSON(LibraryPrimitive.text(text))],
        ["action": "place", "item": name, "tool": "text", "point": ["x": 3_000_000, "y": 1_000_000]],
        ["action": "place", "item": name, "tool": "track", "points": [["x": 4_000_000, "y": 1_000_000], ["x": 5_000_000, "y": 1_000_000]]]
    ]).0 == 0)
    let board = try await PcbLibrary(contentsOf: output).footprint(named: name).board
    #expect(board.pads.ids.compactMap { board.pads[$0]?.header.layer } == [bottom, LibraryPlacement.topLayer])
    #expect(board.texts.ids.compactMap { board.texts[$0]?.header.layer } == [overlay])
    #expect(board.tracks.ids.compactMap { board.tracks[$0]?.header.layer } == [overlay])
}

@Test func placementCLINumberingPreservesSymbolDesignatorStyleOnReopen() async throws {
    let folder = Corpus.package.appending(path: ".build/a5-style-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc"), library = folder.appending(path: "Parts.SchLib"), script = folder.appending(path: "steps.json")
    try schematicFixture(["|RECORD=31"]).write(to: input)
    let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    var model = archive.original
    let itemID = model.order[0]
    var item = model.items[itemID]!, symbol = item.schematic!
    let id = try #require(symbol.drawingOrder.first { symbol.nodes[$0]?.record == .designator })
    var designator = symbol.nodes[id]!
    designator.font = 2; designator.hidden = true; designator.color = 123; designator.properties["READONLYSTATE"] = "1"
    try symbol.nodes.update(id, to: designator); item.schematic = symbol
    item.fonts.append(.init(name: "Arial", size: 12)); try model.items.update(itemID, to: item)
    try archive.preservingData(model).write(to: library)
    #expect(try placementCLI("sheet-script", input: input, output: output, script: script, steps: [
        ["action": "place-part", "library": library.path, "symbol": item.name, "text": "U09", "points": [["x": 10_000_000, "y": 10_000_000]]],
        ["action": "place-part", "library": library.path, "symbol": item.name, "points": [["x": 20_000_000, "y": 10_000_000]]]
    ]).0 == 0)
    let document = try SchematicDocument(contentsOf: output)
    let designators = document.schematic.drawingOrder.compactMap { document.schematic.nodes[$0] }.filter { $0.record == .designator }
    #expect(designators.map(\.content) == [.text("U09"), .text("U10")])
    #expect(designators.allSatisfy { $0.font == 2 && $0.hidden && $0.color == 123 && $0.properties["READONLYSTATE"] == "1" })
    let sheetNode = try #require(document.schematic.drawingOrder.compactMap { document.schematic.nodes[$0] }.first { $0.record == .sheet })
    guard case let .sheet(_, _, fonts) = sheetNode.content else { Issue.record("Expected sheet fonts"); return }
    #expect(fonts[1] == item.fonts[1])
}

@Test func placementCLIChangingSymbolResetsDesignatorStyleAndNumber() async throws {
    let folder = Corpus.package.appending(path: ".build/a5-symbol-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc"), script = folder.appending(path: "steps.json")
    try schematicFixture(["|RECORD=31"]).write(to: input)
    var libraries: [URL] = [], names: [String] = []
    var template = SheetPlacement.template(.part)
    for (index, font) in ["Arial", "Courier New"].enumerated() {
        let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        var model = archive.original
        let itemID = model.order[0]
        var item = model.items[itemID]!, symbol = item.schematic!
        let id = try #require(symbol.drawingOrder.first { symbol.nodes[$0]?.record == .designator })
        var designator = symbol.nodes[id]!
        designator.font = 2; designator.hidden = index == 0; designator.color = index == 0 ? 123 : 456
        try symbol.nodes.update(id, to: designator); item.schematic = symbol
        item.fonts.append(.init(name: font, size: 12)); try model.items.update(itemID, to: item)
        let library = folder.appending(path: "Parts\(index).SchLib")
        try archive.preservingData(model).write(to: library)
        libraries.append(library); names.append(item.name)
        if index == 0 { template = designator }
    }
    #expect(try placementCLI("sheet-script", input: input, output: output, script: script, steps: [
        ["action": "place-part", "library": libraries[0].path, "symbol": names[0], "text": "U09", "points": [["x": 10_000_000, "y": 10_000_000]]],
        ["action": "placement-template", "tool": "part", "value": try placementJSON(template)],
        ["action": "place-part", "library": libraries[1].path, "symbol": names[1], "text": "R1", "points": [["x": 20_000_000, "y": 10_000_000]]],
        ["action": "place-part", "library": libraries[1].path, "symbol": names[1], "points": [["x": 30_000_000, "y": 10_000_000]]],
        ["action": "place-part", "library": libraries[0].path, "symbol": names[0], "points": [["x": 40_000_000, "y": 10_000_000]]]
    ]).0 == 0)
    let sheet = try SchematicDocument(contentsOf: output).schematic
    let designators = sheet.drawingOrder.compactMap { sheet.nodes[$0] }.filter { $0.record == .designator }
    #expect(designators.map(\.content) == [.text("U09"), .text("R1"), .text("R2"), .text("*?")])
    #expect(designators.map(\.hidden) == [true, false, false, true])
    #expect(designators.map(\.color) == [123, 456, 456, 123])
    let sheetNode = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .sheet })
    guard case let .sheet(_, _, fonts) = sheetNode.content else { Issue.record("Expected sheet fonts"); return }
    #expect(designators.map { fonts[$0.font - 1].name } == ["Arial", "Courier New", "Courier New", "Arial"])
}

@Test func placementCLILibraryDefaultPolygonSavesAndReopens() async throws {
    let folder = Corpus.package.appending(path: ".build/a5-polygon-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.SchLib"), output = folder.appending(path: "Output.SchLib"), script = folder.appending(path: "steps.json")
    let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic), name = archive.original.items[archive.original.order[0]]!.name
    try archive.container.data.write(to: input)
    #expect(try placementCLI("library-script", input: input, output: output, script: script, steps: [
        ["action": "place", "item": name, "tool": "polygon", "defaults": true, "point": ["x": 1_000_000, "y": 2_000_000]]
    ]).0 == 0)
    let symbol = try SchematicLibrary(contentsOf: output).symbol(named: name, preservingRoot: true).schematic
    let polygon = try #require(symbol.drawingOrder.compactMap { symbol.nodes[$0] }.first { $0.record == .polygon })
    #expect(polygon.content == .path([.init(x: 1_000_000, y: 2_000_000), .init(x: 5_000_000, y: 2_000_000), .init(x: 5_000_000, y: 4_000_000), .init(x: 1_000_000, y: 4_000_000)], closed: true))
    #expect(try Data(contentsOf: input) == archive.container.data)
}

@Test func placementCLIRefusesInvalidSnapWithoutWriting() async throws {
    let folder = Corpus.package.appending(path: ".build/a5-refused-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc"), script = folder.appending(path: "steps.json")
    let original = schematicFixture(["|RECORD=31"]); try original.write(to: input)
    let steps = #"[{"action":"place","record":"netLabel","points":[{"x":1000000,"y":1000000}],"snap":{"grid":-1}}]"#
    try Data(steps.utf8).write(to: script)
    let process = try TestProcess.run(Bundle(for: PlacementCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
    let data = Data(process.out.utf8)
    let failure = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(process.status != 0 && failure["failedStep"] as? Int == 0 && failure["saved"] as? Bool == false)
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(try Data(contentsOf: input) == original)
}

@Test func j7CLITemplateDefaultsToCurrentFontsAcrossUndoAndReopens() throws {
    let folder = Corpus.package.appending(path: ".build/j7-template-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "S.SchDoc"), output = folder.appending(path: "Saved.SchDoc"), script = folder.appending(path: "steps.json")
    let original = schematicFixture(["|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Times New Roman", "|RECORD=4|TEXT=Old|FONTID=1"])
    try original.write(to: input)
    let fonts: [SchematicFont] = [.init(), .init(name: "Courier New", size: 13.5, bold: true)]
    let sheet = try SchematicDocument(contentsOf: input).schematic
    var text = sheet.nodes[sheet.drawingOrder[1]]!; text.font = 2
    let result = try placementCLI("sheet-script", input: input, output: output, script: script, steps: [
        ["action": "edit", "slots": [1], "value": try placementJSON(text), "fonts": try placementJSON(fonts)],
        ["action": "placement-template", "tool": "text", "value": try placementJSON(text)],
        ["action": "undo"],
        ["action": "place", "tool": "text", "points": [["x": 1_000_000, "y": 1_000_000]]],
        ["action": "undo"],
        ["action": "place", "tool": "text", "points": [["x": 2_000_000, "y": 1_000_000]]]
    ])
    #expect((result.1["transactions"] as? [Any])?.count == 5)
    let reopened = try SchematicDocument(contentsOf: output).schematic
    guard case let .sheet(_, _, table)? = reopened.nodes[reopened.drawingOrder[0]]?.content else { Issue.record("Missing sheet"); return }
    let labels = reopened.drawingOrder.compactMap { reopened.nodes[$0] }.filter { $0.record == .label }
    #expect(table == fonts && labels.map(\.font) == [1, 2])
    #expect(labels.last?.location == .init(x: 2_000_000, y: 1_000_000))
    #expect(try Data(contentsOf: input) == original)
}

@Test func j7CLIObjectFontEditsSaveAndReopenInOneTransaction() async throws {
    let folder = Corpus.package.appending(path: ".build/j7-font-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let fonts: [SchematicFont] = [.init(), .init(name: "Courier New", size: 13.5, bold: true)]
    let script = folder.appending(path: "steps.json")
    var node = SchematicNode.altiumDefault(.label); node.font = 2; node.content = .text("CLI font")
    let input = folder.appending(path: "S.SchDoc"), output = folder.appending(path: "Saved.SchDoc")
    try schematicFixture(["|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Times New Roman", "|RECORD=4|TEXT=Old|FONTID=1"]).write(to: input)
    let originalSheet = try SchematicDocument(contentsOf: input).schematic
    node.parent = originalSheet.drawingOrder[0]
    let result = try placementCLI("sheet-script", input: input, output: output, script: script, steps: [
        ["action": "edit", "slots": [1], "value": try placementJSON(node), "fonts": try placementJSON(fonts)]
    ])
    #expect((result.1["transactions"] as? [Any])?.count == 1)
    let sheet = try SchematicDocument(contentsOf: output).schematic
    let text = try #require(sheet.nodes[sheet.drawingOrder[1]])
    guard case let .sheet(_,_,table)? = sheet.nodes[sheet.drawingOrder[0]]?.content else { Issue.record("Missing sheet"); return }
    #expect(table.count == 2 && table[text.font - 1] == fonts[1])

    let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    let item = archive.original.order[0], name = archive.original.items[item]!.name
    let model = try LibraryEdit.insertObject(item, .node(SchematicNode.altiumDefault(.label))).apply(to: archive.original)
    let library = folder.appending(path: "L.SchLib"), savedLibrary = folder.appending(path: "Saved.SchLib")
    try archive.preservingData(model).write(to: library)
    let source = try await EditableLibraryArchive(data: Data(contentsOf: library), kind: .schematic).original
    let symbol = try #require(source.items[source.order[0]]?.schematic)
    let id = try #require(symbol.drawingOrder.first { symbol.nodes[$0]?.record == .label })
    node = symbol.nodes[id]!; node.font = 2
    let edited = try placementCLI("library-script", input: library, output: savedLibrary, script: script, steps: [
        ["action": "edit", "item": name, "kind": "node", "slot": id.slot, "value": try placementJSON(LibraryPrimitive.node(node)), "fonts": try placementJSON(fonts)]
    ])
    #expect((edited.1["transactions"] as? [Any])?.count == 1)
    let reopened = try SchematicLibrary(contentsOf: savedLibrary).symbol(named: name, preservingRoot: true)
    let label = try #require(reopened.schematic.drawingOrder.compactMap { reopened.schematic.nodes[$0] }.first { $0.record == .label })
    #expect(reopened.fonts[label.font - 1] == fonts[1])
}

@Test(arguments: [false, true]) func imageReplaceCLIKeepsOrderPublishesNewBytesAndUndoes(sameFilename: Bool) async throws {
    let folder = Corpus.package.appending(path: ".build/i10-image-cli/" + UUID().uuidString)
    let sources = folder.appending(path: "sources")
    let replacements = sources.appending(path: "replacement")
    try FileManager.default.createDirectory(at: replacements, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func png(_ red: UInt8) throws -> Data {
        var bitmap = Data([0x42, 0x4D])
        func word<T: FixedWidthInteger>(_ value: T) { var v = value.littleEndian; withUnsafeBytes(of: &v) { bitmap.append(contentsOf: $0) } }
        word(UInt32(58)); word(UInt32(0)); word(UInt32(54)); word(UInt32(40)); word(Int32(1)); word(Int32(1))
        word(UInt16(1)); word(UInt16(24)); word(UInt32(0)); word(UInt32(4))
        for _ in 0..<4 { word(UInt32(0)) }; bitmap += Data([255 - red, 0, red, 0])
        let source = try #require(CGImageSourceCreateWithData(bitmap as CFData, nil)), data = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(encoder, source, 0, nil); try #require(CGImageDestinationFinalize(encoder))
        return data as Data
    }
    let name = sameFilename ? "A.png" : "B.png"
    let a = try png(255), b = try png(0), aFile = sources.appending(path: "A.png"), bFile = replacements.appending(path: name)
    try a.write(to: aFile); try b.write(to: bFile)
    for library in [false, true] {
        let ext = library ? "SchLib" : "SchDoc", command = library ? "library-script" : "sheet-script"
        let input = folder.appending(path: "Input." + ext), placed = folder.appending(path: "Placed." + ext)
        let output = folder.appending(path: "Output." + ext), undo = folder.appending(path: "Undo." + ext)
        var item: String?
        if library {
            let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
            try archive.container.data.write(to: input); item = archive.original.items[archive.original.order[0]]!.name
        } else { try SchematicDocument.newSheet().originalData.write(to: input) }
        func read(_ file: URL) async throws -> Schematic {
            if let item { return try SchematicLibrary(contentsOf: file).symbol(named: item, preservingRoot: true).schematic }
            return try SchematicDocument(contentsOf: file).schematic
        }
        var place: [String: Any] = ["action": "image", "file": aFile.path, "embedded": false, "keepAspect": false,
            "points": [["x": 1_000_000, "y": 1_000_000], ["x": 3_000_000, "y": 2_000_000]]]
        if let item { place["item"] = item }
        #expect(try placementCLI(command, input: input, output: placed, script: folder.appending(path: "place.json"), steps: [place]).0 == 0)
        let before = try await read(placed), id = try #require(before.drawingOrder.first { before.nodes[$0]?.record == .image })
        let index = try #require(before.drawingOrder.firstIndex(of: id)), original = try #require(before.nodes[id])
        if sameFilename { try FileManager.default.removeItem(at: folder.appending(path: "A.png")) }
        var replace: [String: Any] = ["action": "image-file", "id": id.slot, "file": bFile.path]
        if let item { replace["item"] = item }
        let result = try placementCLI(command, input: placed, output: output, script: folder.appending(path: "replace.json"), steps: [replace])
        #expect((result.1["transactions"] as? [Any])?.count == 1)
        let changed = try await read(output), node = try #require(changed.nodes[changed.drawingOrder[index]])
        #expect(changed.drawingOrder.count == before.drawingOrder.count && node.properties["FILENAME"] == name)
        #expect(node.location == original.location && node.content == original.content)
        #expect(node.properties["UNIQUEID"] == original.properties["UNIQUEID"] && node.properties["KEEPASPECT"] == "F" && node.properties["EMBEDIMAGE"] == "F")
        #expect(changed.imageAssets[name] == b)
        if !sameFilename { #expect(try Data(contentsOf: folder.appending(path: "A.png")) == a) }
        #expect(try Data(contentsOf: folder.appending(path: name)) == b)
        if sameFilename { try FileManager.default.removeItem(at: folder.appending(path: name)) }
        #expect(try placementCLI(command, input: placed, output: undo, script: folder.appending(path: "undo.json"), steps: [replace, ["action": "undo"]]).0 == 0)
        #expect(try await read(undo).imageAssets["A.png"] == (sameFilename ? nil : a))
        if sameFilename {
            #expect(try await read(undo).imageProblems["A.png"] != nil)
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: name).path))
        }
        var rename: [String: Any] = ["action": "properties", "fields": ["File name": "Missing.png"]]
        if let item { rename["item"] = item; rename["kind"] = "node"; rename["slot"] = id.slot }
        else { rename["slots"] = [id.slot] }
        let missing = folder.appending(path: "Missing." + ext)
        #expect(try placementCLI(command, input: placed, output: missing, script: folder.appending(path: "rename.json"), steps: [rename]).0 == 0)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Missing.png").path))
        #expect(try await read(missing).imageProblems["Missing.png"] != nil)
    }
}

@Test func imageCLISheetAndLibraryEmbeddedLinkedReopen() async throws {
    let folder = Corpus.package.appending(path: ".build/i7-image-cli/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    // One generated 24-bit BMP pixel, padded to a four-byte row.
    var bitmap = Data([0x42, 0x4D])
    func word<T: FixedWidthInteger>(_ value: T) { var v = value.littleEndian; withUnsafeBytes(of: &v) { bitmap.append(contentsOf: $0) } }
    word(UInt32(58)); word(UInt32(0)); word(UInt32(54)); word(UInt32(40)); word(Int32(1)); word(Int32(1))
    word(UInt16(1)); word(UInt16(24)); word(UInt32(0)); word(UInt32(4))
    for _ in 0..<4 { word(UInt32(0)) }; bitmap += Data([0, 0, 255, 0])
    let image = folder.appending(path: "Logo.bmp"); try bitmap.write(to: image)
    for library in [false, true] {
        let input = folder.appending(path: library ? "Input.SchLib" : "Input.SchDoc")
        let output = folder.appending(path: library ? "Output.SchLib" : "Output.SchDoc")
        var item: String?
        if library {
            let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
            try archive.container.data.write(to: input); item = archive.original.items[archive.original.order[0]]!.name
        } else { try SchematicDocument.newSheet().originalData.write(to: input) }
        let steps = [true, false].map { embedded -> [String: Any] in
            var step: [String: Any] = ["action": "image", "file": image.path, "embedded": embedded, "keepAspect": false,
                "points": [["x": 1_000_000, "y": 1_000_000], ["x": 3_000_000, "y": 2_000_000]]]
            if let item { step["item"] = item }; return step
        }
        let result = try placementCLI(library ? "library-script" : "sheet-script", input: input, output: output,
                                      script: folder.appending(path: "steps.json"), steps: steps)
        #expect(result.0 == 0)
        let sheet: Schematic
        if library { let archive = try await EditableLibraryArchive(data: Data(contentsOf: output), kind: .schematic, sourceURL: output); sheet = try #require(archive.original.items[archive.original.order[0]]?.schematic) }
        else { sheet = try SchematicDocument(contentsOf: output).schematic }
        #expect(sheet.nodes.ids.count { sheet.nodes[$0]?.record == .image } == 2)
        #expect(sheet.embeddedImages == ["Logo.bmp": bitmap])
        #expect(sheet.imageAssets["Logo.bmp"] == bitmap)
        if let item {
            let preview = try pcbViewerCLI(["render", output.path, "--item", item, "--backend", "cg", "--width", "64", "--height", "64", "--output", folder.appending(path: "preview.png").path, "--json"])
            #expect(preview.0 == 0)
            let json = try #require(JSONSerialization.jsonObject(with: preview.1) as? [String: Any])
            let rendered = try SchematicLibrary(contentsOf: output).symbol(named: item)
            #expect(json["objects"] as? Int == SchematicSceneBuilder.build(rendered.schematic, fonts: rendered.fonts).objects.count)
            let destination = folder.appending(path: "copied")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let blank = destination.appending(path: "Blank.SchLib"), copied = destination.appending(path: "Copied.SchLib")
            try await EditableLibraryArchive.newLibrary(kind: .schematic).container.data.write(to: blank)
            let result = try placementCLI("library-script", input: blank, output: copied, script: folder.appending(path: "copy.json"),
                steps: [["action": "copy-item", "library": output.path, "item": item]])
            #expect(result.0 == 0)
            let archive = try await EditableLibraryArchive(data: Data(contentsOf: copied), kind: .schematic, sourceURL: copied)
            let symbol = try #require(archive.original.items[archive.original.order.last!]?.schematic)
            #expect(symbol.nodes.ids.count { symbol.nodes[$0]?.record == .image } == 2)
            #expect(symbol.imageAssets["Logo.bmp"] == bitmap)
            #expect(try Data(contentsOf: destination.appending(path: "Logo.bmp")) == bitmap)
        }
    }
    let source = try #require(CGImageSourceCreateWithData(bitmap as CFData, nil)), png = NSMutableData()
    let encoder = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImageFromSource(encoder, source, 0, nil); try #require(CGImageDestinationFinalize(encoder))
    let pngURL = folder.appending(path: "Logo.png"), expected = try SheetImage(data: png as Data, filename: "Logo.png")
    try (png as Data).write(to: pngURL)
    for embeddedFirst in [false, true] {
        let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        let initial = try LibraryEdit.add(archive.newItem(named: "Second", in: archive.original)).apply(to: archive.original)
        let input = folder.appending(path: "Mixed\(embeddedFirst).SchLib"), output = folder.appending(path: "Saved\(embeddedFirst).SchLib")
        try archive.preservingData(initial).write(to: input)
        let steps: [[String: Any]] = initial.order.enumerated().map { index, item in
            ["action": "image", "item": initial.items[item]!.name, "file": pngURL.path, "embedded": index == 0 ? embeddedFirst : !embeddedFirst,
             "points": [["x": 1_000_000, "y": 1_000_000], ["x": 3_000_000, "y": 2_000_000]]]
        }
        #expect(try placementCLI("library-script", input: input, output: output, script: folder.appending(path: "mixed.json"), steps: steps).0 == 0)
        let saved = try await EditableLibraryArchive(data: Data(contentsOf: output), kind: .schematic, sourceURL: output).original
        for (index, item) in saved.order.enumerated() {
            let sheet = try #require(saved.items[item]?.schematic), embedded = index == 0 ? embeddedFirst : !embeddedFirst
            #expect(sheet.embeddedImages == (embedded ? ["Logo.png": expected.data.bitmap] : [:]))
            #expect(sheet.imageAssets["Logo.png"] == (embedded ? expected.data.bitmap : expected.data.original))
        }
        #expect(try Data(contentsOf: pngURL) == expected.data.original)
    }
}
#endif
