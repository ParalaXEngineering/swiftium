#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

private final class InteractionCLIMarker {}
@Suite struct InteractionCLITests {
    private func folder() throws -> URL {
        let folder = Corpus.package.appending(path: ".build/i2-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    private func run(_ command: String, input: URL, steps: [[String: Any]], output: URL) throws -> (Int32, [String: Any]) {
        let script = output.deletingLastPathComponent().appending(path: "Steps.json")
        try JSONSerialization.data(withJSONObject: steps).write(to: script)
        let process = try TestProcess.run(Bundle(for: InteractionCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            [command, input.path, "--script", script.path, "--output", output.path, "--json"])
        let data = Data(process.out.utf8)
        return (process.status, try #require(JSONSerialization.jsonObject(with: data) as? [String: Any], "status \(process.status), stderr: \(process.err)"))
    }
    @Test func measureCLIReportsBothUnitsAndLeavesLibrariesAndSheetsUnchanged() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        for ext in ["SchDoc", "SchLib", "PcbLib", "PcbDoc"] {
            let file = folder.appending(path: "Measure." + ext)
            let properties = Array("|LAYER1NAME=Top|LAYER32NAME=Bottom".utf8) + [0]
            let block = (0..<4).map { UInt8(truncatingIfNeeded: properties.count >> (8 * $0)) } + properties
            let bytes = ext == "SchDoc" ? schematicFixture(["|RECORD=31"]) : ext == "SchLib" ? LibraryFixture.schematic() : ext == "PcbLib" ? LibraryFixture.pcb() : Data(TestCFB([("Board6/Data", block)]).bytes)
            try bytes.write(to: file)
            for unit in ["mil", "mm"] {
                let process = try TestProcess.run(Bundle(for: InteractionCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
                    ["measure", file.path, "--from", "0,0", "--to", "3000000,4000000", "--unit", unit, "--json"])
                let data = Data(process.out.utf8)
                #expect(process.status == 0)
                let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(abs(try #require(result["distance"] as? Double) - (unit == "mil" ? 500 : 12.7)) < 1e-9)
                #expect(abs(try #require(result["dx"] as? Double) - (unit == "mil" ? 300 : 7.62)) < 1e-9)
                #expect(abs(try #require(result["dy"] as? Double) - (unit == "mil" ? 400 : 10.16)) < 1e-9)
                #expect(try Data(contentsOf: file) == bytes)
            }
        }
    }
    @Test func measureCLISelectsAndValidatesSymbolPartAndDisplayMode() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Parts.SchLib")
        let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
        let library = archive.original, itemID = library.order[0], sheet = library.items[itemID]!.schematic!
        let id = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .pin && sheet.nodes[$0]?.part == 2 })
        var pin = sheet.nodes[id]!; pin.displayMode = 1
        let changed = try LibraryEdit.replaceObject(itemID, .node(id), .node(pin)).apply(to: library)
        let bytes = try archive.preservingData(changed); try bytes.write(to: file)
        let hotspot = try #require(SchematicPin(id, pin)?.hotspot)
        func measure(_ options: [String], input: URL) throws -> (Int32, Data) {
            let process = try TestProcess.run(Bundle(for: InteractionCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
                ["measure", input.path, "--from", "0,0", "--to", "\(hotspot.x + 1),\(hotspot.y + 1)", "--json"] + options)
            let data = Data(process.out.utf8)
            return (process.status, data)
        }
        for (part, mode) in [(1, 0), (2, 0), (1, 1), (2, 1)] {
            let (status, data) = try measure(["--item", "Symbol", "--part", String(part), "--display-mode", String(mode)], input: file)
            #expect(status == 0)
            let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let end = try #require(result["end"] as? [String: Double])
            let snapped = part == 2 && mode == 1
            #expect(end["x"] == Double(hotspot.x + (snapped ? 0 : 1)))
            #expect(end["y"] == Double(hotspot.y + (snapped ? 0 : 1)))
            if snapped { #expect(abs(try #require(result["distance"] as? Double) - hypot(Double(hotspot.x), Double(hotspot.y)) / 10_000) < 1e-9) }
        }
        for options in [["--part", "0"], ["--part", "3"], ["--part", "bad"], ["--display-mode", "-1"], ["--display-mode", "2"], ["--display-mode", "bad"]] {
            #expect(try measure(options, input: file).0 != 0)
        }
        let pcb = folder.appending(path: "WrongKind.PcbLib"); try LibraryFixture.pcb().write(to: pcb)
        #expect(try measure(["--part", "2"], input: pcb).0 != 0)
        #expect(try measure(["--display-mode", "1"], input: pcb).0 != 0)
        #expect(try Data(contentsOf: file) == bytes)
    }
    @Test func fractionalRegionArrangementScriptReopensAndUndoes() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Fractional.PcbLib"), output = folder.appending(path: "Changed.PcbLib")
        let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(fractionalRegions: true), kind: .pcb)
        let library = archive.original, itemID = library.order[0], region = Array(library.items[itemID]!.board!.regions.ids)[0]
        let shifted = try LibraryEdit.move(itemID, [.region(region)], dx: 125_000, dy: 175_000).apply(to: library)
        let bytes = try archive.preservingData(shifted); try bytes.write(to: file)
        let step: [String: Any] = ["action": "arrange", "item": "Footprint", "objects": [["kind": "region", "slot": 0]], "mode": "grid", "grid": 1_000_000]
        let result = try run("library-script", input: file, steps: [step], output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 1)
        let board = try await PcbLibrary(contentsOf: output).footprint(named: "Footprint").board
        let ids = Array(board.regions.ids), first = board.contours[board.regions[ids[0]]!.contours.lowerBound].first!
        #expect(first.x.doubleValue == 0.25 && first.y.doubleValue == 0.25)
        let untouched = board.contours[board.regions[ids[1]]!.contours.lowerBound].first!
        #expect(untouched.x.doubleValue == 0.5 && untouched.y.doubleValue == 0.5)
        let undo = folder.appending(path: "Undo.PcbLib")
        #expect(try run("library-script", input: file, steps: [step, ["action": "undo"]], output: undo).0 == 0)
        #expect(try Data(contentsOf: undo) == bytes && Data(contentsOf: file) == bytes)
    }
    @Test(arguments: SelectionArrangement.allCases) func arrangeScriptsSaveAndUndoOneTransaction(_ mode: SelectionArrangement) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Arrange.SchDoc"), output = folder.appending(path: "Changed.SchDoc")
        let bytes = schematicFixture(["|RECORD=31",
            "|RECORD=14|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100",
            "|RECORD=14|LOCATION.X=300|LOCATION.Y=200|CORNER.X=500|CORNER.Y=400",
            "|RECORD=14|LOCATION.X=1000|LOCATION.Y=800|CORNER.X=1100|CORNER.Y=900"])
        try bytes.write(to: file)
        let step: [String: Any] = ["action": "arrange", "slots": [1, 2, 3], "mode": mode.rawValue, "grid": 1_000_000]
        let result = try run("sheet-script", input: file, steps: [step], output: output)
        #expect(result.0 == 0)
        #expect((result.1["transactions"] as? [Any])?.count == 1)
        let before = try SchematicDocument(data: bytes).schematic
        var expected = before
        for edit in try SheetInteraction.arrange(Array(before.drawingOrder.dropFirst()), in: before, mode: mode, grid: 1_000_000) { expected = try edit.apply(to: expected) }
        let after = try SchematicDocument(contentsOf: output).schematic
        #expect(after.drawingOrder.map { after.nodes[$0]!.location } == expected.drawingOrder.map { expected.nodes[$0]!.location })
        let undo = folder.appending(path: "Undo.SchDoc")
        if try Data(contentsOf: output) != bytes {
            #expect(try run("sheet-script", input: file, steps: [step, ["action": "undo"]], output: undo).0 == 0)
            #expect(try Data(contentsOf: undo) == bytes)
        }
        for schematic in [false, true] {
            let library = folder.appending(path: schematic ? "L.SchLib" : "L.PcbLib")
            let copy = folder.appending(path: schematic ? "Copy.SchLib" : "Copy.PcbLib")
            let original = schematic ? LibraryFixture.schematic() : LibraryFixture.pcb(stackPads: true)
            try original.write(to: library)
            let objects: [[String: Any]] = schematic ? [["kind": "node", "slot": 1], ["kind": "node", "slot": 3]] : [["kind": "pad", "slot": 0], ["kind": "pad", "slot": 1]]
            let arrangement: [String: Any] = ["action": "arrange", "item": schematic ? "Symbol" : "Footprint", "objects": objects, "mode": mode.rawValue, "grid": 100_000]
            let edited = try run("library-script", input: library, steps: [arrangement], output: copy)
            #expect(edited.0 == 0 && (edited.1["transactions"] as? [Any])?.count == 1)
            if schematic { #expect(try SchematicLibrary(data: Data(contentsOf: copy)).symbol(named: "Symbol", preservingRoot: true).schematic.nodes.count > 0) }
            else { #expect(try await PcbLibrary(contentsOf: copy).footprint(named: "Footprint").board.pads.count == 2) }
            let restored = folder.appending(path: schematic ? "Undo.SchLib" : "Undo.PcbLib")
            if try Data(contentsOf: copy) != original {
                #expect(try run("library-script", input: library, steps: [arrangement, ["action": "undo"]], output: restored).0 == 0)
                #expect(try Data(contentsOf: restored) == original)
            }
            #expect(try Data(contentsOf: library) == original)
        }
    }
    @Test func sheetGridArrangementKeepsSelectedPinLabelConnectedAndUndoes() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Connected.SchDoc"), output = folder.appending(path: "Changed.SchDoc")
        let bytes = schematicFixture(["|RECORD=31",
            "|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=2|LOCATION.X_FRAC=50000",
            "|RECORD=14|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=2|LOCATION.X_FRAC=50000|CORNER.X=12|CORNER.X_FRAC=50000|CORNER.Y=10",
            "|RECORD=2|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=2|LOCATION.X_FRAC=50000|PINLENGTH=10|PINCONGLOMERATE=0|NAME=A|DESIGNATOR=1",
            "|RECORD=25|TEXT=NET|LOCATION.X=12|LOCATION.X_FRAC=50000"])
        try bytes.write(to: input)
        let step: [String: Any] = ["action": "arrange", "slots": [1, 4], "mode": "grid", "grid": 1_000_000]
        let result = try run("sheet-script", input: input, steps: [step], output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 1)
        let sheet = try SchematicDocument(contentsOf: output).schematic
        let pin = sheet.drawingOrder[3], label = sheet.drawingOrder[4]
        #expect(sheet.nodes[label]?.location == .init(x: 1_000_000, y: 0))
        #expect(sheet.nodes[label]?.location == SchematicPin(pin, sheet.nodes[pin]!)?.hotspot)
        let undo = folder.appending(path: "Undo.SchDoc")
        #expect(try run("sheet-script", input: input, steps: [step, ["action": "undo"]], output: undo).0 == 0)
        #expect(try Data(contentsOf: undo) == bytes && Data(contentsOf: input) == bytes)
    }
    @Test func sheetArrangementUsesResolvedFilenameBounds() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Long Filename.SchDoc"), output = folder.appending(path: "Changed.SchDoc")
        try schematicFixture(["|RECORD=31", "|RECORD=4|TEXT==DocumentName|LOCATION.X=0", "|RECORD=4|TEXT=Fixed|LOCATION.X=1000"]).write(to: input)
        let step: [String: Any] = ["action": "arrange", "slots": [1, 2], "mode": "right", "grid": 1]
        #expect(try run("sheet-script", input: input, steps: [step], output: output).0 == 0)
        let sheet = try SchematicDocument(contentsOf: output).schematic
        let scene = SchematicSceneBuilder.build(sheet, sourceName: input.lastPathComponent)
        let edges = sheet.drawingOrder.dropFirst().map { id -> Double in
            var box = SceneBounds.empty
            for object in scene.objects where object.identity.schematic == id {
                for point in object.geometry.boundsCorners(textAdvance: 0.62) { box.include(point) }
            }
            return box.maxX
        }
        #expect(edges.count == 2 && edges.allSatisfy { $0.isFinite && abs($0 - edges[0]) <= 1 })
    }
    @Test func propertySetsEditThreeLabelsAndTwoPadsWithOneTransactionAndUndo() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Set.SchDoc"), output = folder.appending(path: "SetCopy.SchDoc")
        let bytes = schematicFixture(["|RECORD=31|SYSTEMFONT=2|FONTIDCOUNT=2|SIZE1=10|FONTNAME1=Arial|SIZE2=12|FONTNAME2=Courier New|BOLD2=T",
            "|RECORD=25|TEXT=A|LOCATION.X=100|FONTID=0", "|RECORD=25|TEXT=B|LOCATION.X=200|FONTID=1", "|RECORD=25|TEXT=C|LOCATION.X=300|FONTID=1"])
        try bytes.write(to: input)
        let step: [String: Any] = ["action": "properties", "slots": [1, 2, 3], "fields": ["Font size": "18"]]
        let result = try run("sheet-script", input: input, steps: [step], output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 1)
        let sheet = try SchematicDocument(contentsOf: output).schematic
        let context = LibraryProperties.sheetContext(sheet, selected: nil, info: nil, context: .init(unit: .mil))
        #expect(sheet.all(SchematicNetLabel.init).map(\.text) == ["A", "B", "C"])
        #expect(sheet.drawingOrder.dropFirst().allSatisfy { context.font(sheet.nodes[$0]!.font)?.size == 18 })
        let system = try #require(context.font(sheet.nodes[sheet.drawingOrder[1]]!.font))
        #expect(system.name == "Courier New" && system.bold)
        #expect(context.font(sheet.nodes[sheet.drawingOrder[2]]!.font)?.name == "Arial")
        let undo = folder.appending(path: "SetUndo.SchDoc")
        #expect(try run("sheet-script", input: input, steps: [step, ["action": "undo"]], output: undo).0 == 0)
        #expect(try Data(contentsOf: undo) == bytes && Data(contentsOf: input) == bytes)
        let library = folder.appending(path: "Set.PcbLib"), copy = folder.appending(path: "SetCopy.PcbLib"), original = LibraryFixture.pcb(stackPads: true)
        try original.write(to: library)
        let pads: [String: Any] = ["action": "properties", "item": "Footprint", "objects": [["kind": "pad", "slot": 0], ["kind": "pad", "slot": 1]], "fields": ["Size X": "70 mil"]]
        let edited = try run("library-script", input: library, steps: [pads], output: copy)
        #expect(edited.0 == 0 && (edited.1["transactions"] as? [Any])?.count == 1)
        let board = try await PcbLibrary(contentsOf: copy).footprint(named: "Footprint").board
        #expect(board.pads.ids.allSatisfy { board.pads[$0]?.top.sizeX == 700_000 })
        let restored = folder.appending(path: "SetUndo.PcbLib")
        #expect(try run("library-script", input: library, steps: [pads, ["action": "undo"]], output: restored).0 == 0)
        #expect(try Data(contentsOf: restored) == original && Data(contentsOf: library) == original)
        let refused = folder.appending(path: "SetRefused.PcbLib")
        let bad: [String: Any] = ["action": "properties", "item": "Footprint", "objects": [["kind": "pad", "slot": 0], ["kind": "pad", "slot": 99]], "fields": ["Size X": "80 mil"]]
        let failure = try run("library-script", input: library, steps: [bad], output: refused)
        #expect(failure.0 != 0 && (failure.1["transactions"] as? [Any])?.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: refused.path))
    }
    @Test func unchangedSetPropertyAtGroupEndStillCommitsEarlierEdits() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Group.SchDoc"), output = folder.appending(path: "GroupCopy.SchDoc")
        try schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=100"]).write(to: file)
        let result = try run("sheet-script", input: file, steps: [
            ["action": "move", "slots": [1], "dx": 1_000_000, "dy": 0, "group": "Set"],
            ["action": "properties", "slots": [1], "fields": ["Text": "A"], "group": "Set"]
        ], output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 1)
        let sheet = try SchematicDocument(contentsOf: output).schematic
        #expect(sheet.nodes[sheet.drawingOrder[1]]?.location.x == 11_000_000)
    }
    @Test(arguments: [false, true]) func libraryRootPropertiesWithOwnedParametersSaveReopenAndUndo(native: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Root.SchLib"), output = folder.appending(path: "Edited.SchLib")
        if native {
            let source = Corpus.root.appending(path: "einsy-rambo/design/libraries/murata-filter.SCHLIB")
            guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("Native SchLib corpus unavailable") }
            try Data(contentsOf: source).write(to: input)
        } else { try await LibraryFile.create(at: input) }
        let bytes = try Data(contentsOf: input), archive = try await EditableLibraryArchive(data: bytes, kind: .schematic)
        let item = try #require(archive.original.items[archive.original.order[0]]), sheet = try #require(item.schematic)
        let root = try #require(sheet.drawingOrder.first)
        #expect(!LibraryProperties.ownedParameters(root, in: sheet).isEmpty)
        let step: [String: Any] = ["action": "properties", "item": item.name, "kind": "node", "slot": root.slot,
                                   "fields": ["Description": "Edited root", "Library reference": "Changed"]]
        let result = try run("library-script", input: input, steps: [step], output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 1)
        let reopened = try await EditableLibraryArchive(data: Data(contentsOf: output), kind: .schematic)
        let savedItem = try #require(reopened.original.items[reopened.original.order[0]])
        let properties = try SchLibComponent(savedItem).properties
        #expect(properties.description == "Edited root" && properties.libraryReference == "Changed")
        let before = try SchematicLibrary(data: bytes).symbol(named: item.name, preservingRoot: true)
        let after = try SchematicLibrary(contentsOf: output).symbol(named: savedItem.name, preservingRoot: true)
        func raw(_ node: SchematicNodeID, in sheet: Schematic, streams: [SchematicSourceStream]) throws -> Data {
            let source = try #require(sheet.nodes.source(of: node))
            return Data(streams[Int(source.stream)].data[source.range])
        }
        func untouchedTokens(_ data: Data) -> [Data] {
            data.dropFirst(4).dropLast().split(separator: 124).map(Data.init).filter {
                !["LIBREFERENCE", "COMPONENTDESCRIPTION"].contains(String(decoding: $0.prefix { $0 != 61 }, as: UTF8.self).uppercased())
            }
        }
        #expect(before.schematic.drawingOrder.count == after.schematic.drawingOrder.count)
        for (old, new) in zip(before.schematic.drawingOrder, after.schematic.drawingOrder) {
            let a = try raw(old, in: before.schematic, streams: before.streams), b = try raw(new, in: after.schematic, streams: after.streams)
            if old == before.schematic.drawingOrder.first { #expect(untouchedTokens(a) == untouchedTokens(b)) }
            else { #expect(a == b) }
        }
        let undo = folder.appending(path: "Undo.SchLib")
        let undone = try run("library-script", input: input, steps: [step, ["action": "undo"]], output: undo)
        #expect(undone.0 == 0 && (undone.1["transactions"] as? [Any])?.count == 2)
        #expect(try Data(contentsOf: undo) == bytes && Data(contentsOf: input) == bytes)
    }
    @Test func sheetGroupPublishesOnceAndOneUndoRestoresEveryObject() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Sheet.SchDoc"), output = folder.appending(path: "Edited.SchDoc")
        let original = schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=100|LOCATION.Y=100", "|RECORD=25|TEXT=B|LOCATION.X=300|LOCATION.Y=100"])
        try original.write(to: input)
        let steps: [[String: Any]] = [
            ["action": "move", "slots": [1], "dx": 1_000_000, "dy": 0, "group": "Move labels"],
            ["action": "move", "slots": [2], "dx": 0, "dy": 1_000_000, "group": "Move labels"]
        ]
        let result = try run("sheet-script", input: input, steps: steps, output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 1)
        let sheet = try SchematicDocument(contentsOf: output).schematic
        #expect(sheet.nodes[sheet.drawingOrder[1]]?.location.x == 11_000_000)
        #expect(sheet.nodes[sheet.drawingOrder[2]]?.location.y == 11_000_000)
        let undo = folder.appending(path: "Undo.SchDoc")
        let undone = try run("sheet-script", input: input, steps: steps + [["action": "undo"]], output: undo)
        #expect(undone.0 == 0 && (undone.1["transactions"] as? [Any])?.count == 2)
        #expect(try Data(contentsOf: undo) == original && Data(contentsOf: input) == original)
        let refused = folder.appending(path: "Refused.SchDoc")
        let failed = try run("sheet-script", input: input, steps: [steps[0], ["action": "move", "slots": [99], "dx": 1, "dy": 0, "group": "Move labels"]], output: refused)
        #expect(failed.0 != 0 && (failed.1["transactions"] as? [Any])?.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: refused.path))
    }
    @Test func libraryGroupsUseStagedValuesAndOneUndo() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Library.PcbLib"), output = folder.appending(path: "Edited.PcbLib"), original = LibraryFixture.pcb(stackPads: true)
        try original.write(to: input)
        let steps: [[String: Any]] = [
            ["action": "move", "item": "Footprint", "kind": "pad", "slot": 0, "dx": 1_000_000, "dy": 0, "group": "Edit pads"],
            ["action": "properties", "item": "Footprint", "kind": "pad", "slot": 0, "fields": ["Size X": "70 mil"], "group": "Edit pads"],
            ["action": "move", "item": "Footprint", "kind": "pad", "slot": 1, "dx": 0, "dy": 1_000_000, "group": "Edit pads"]
        ]
        let result = try run("library-script", input: input, steps: steps, output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 1)
        let board = try await PcbLibrary(contentsOf: output).footprint(named: "Footprint").board, ids = Array(board.pads.ids)
        #expect(board.pads[ids[0]]?.x == 1_000_000 && board.pads[ids[0]]?.top.sizeX == 700_000)
        #expect(board.pads[ids[1]]?.y == 1_000_000 && board.pads[ids[1]]?.top.sizeX == 600_000)
        let undo = folder.appending(path: "Undo.PcbLib")
        let undone = try run("library-script", input: input, steps: steps + [["action": "undo"]], output: undo)
        #expect(undone.0 == 0 && (undone.1["transactions"] as? [Any])?.count == 2)
        #expect(try Data(contentsOf: undo) == original && Data(contentsOf: input) == original)
        let refused = folder.appending(path: "Refused.PcbLib")
        let failure = try run("library-script", input: input, steps: [steps[0], ["action": "undo", "group": "Edit pads"]], output: refused)
        #expect(failure.0 != 0 && (failure.1["transactions"] as? [Any])?.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: refused.path))
    }
    @Test func groupedSheetInsertThenMoveKeepsStagedIDsAndOneUndo() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Sheet.SchDoc"), output = folder.appending(path: "Edited.SchDoc")
        let original = schematicFixture(["|RECORD=31"]); try original.write(to: input)
        let steps: [[String: Any]] = [
            ["action": "place", "record": "netLabel", "text": "NEW", "points": [["x": 0, "y": 0]], "group": "Insert and move"],
            ["action": "move", "slots": [1], "dx": 1_000_000, "dy": 0, "group": "Insert and move"]
        ]
        let result = try run("sheet-script", input: input, steps: steps, output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 1)
        let sheet = try SchematicDocument(contentsOf: output).schematic
        #expect(sheet.nodes[SchematicNodeID(sheet.document, 1)!]?.location == .init(x: 1_000_000))
        let undo = folder.appending(path: "Undo.SchDoc")
        let undone = try run("sheet-script", input: input, steps: steps + [["action": "undo"]], output: undo)
        #expect(undone.0 == 0 && (undone.1["transactions"] as? [Any])?.count == 2)
        #expect(try Data(contentsOf: undo) == original && Data(contentsOf: input) == original)
    }
    @Test(arguments: [false, true]) func groupedLibraryInsertThenMoveKeepsStagedIDsAndOneUndo(schematic: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let ext = schematic ? "SchLib" : "PcbLib", name = schematic ? "Symbol" : "Footprint"
        let input = folder.appending(path: "Library." + ext), output = folder.appending(path: "Edited." + ext)
        let original = schematic ? LibraryFixture.schematic(unknown: false) : LibraryFixture.pcb()
        try original.write(to: input)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: input, for: owner)
        let model = await editor.current.document, item = model.items[model.order[0]]!
        let slot = schematic ? item.schematic!.nodes.slotCount : item.board!.tracks.slotCount
        var line = SchematicNode.altiumDefault(.line)
        line.location = .init(); line.content = .path([.init(), .init(x: 1_000_000)], closed: false)
        let value: LibraryPrimitive = schematic ? .node(line) : .track(.init(header: .init(layer: .init(0x0100_0001)), startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000))
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        let steps: [[String: Any]] = [
            ["action": "add", "item": name, "value": encoded, "group": "Insert and move"],
            ["action": "move", "item": name, "kind": schematic ? "node" : "track", "slot": slot, "dx": 1_000_000, "dy": 0, "group": "Insert and move"]
        ]
        let result = try run("library-script", input: input, steps: steps, output: output)
        try #require(result.0 == 0, "\(result.1)")
        #expect((result.1["transactions"] as? [Any])?.count == 1)
        if schematic {
            let sheet = try SchematicLibrary(contentsOf: output).symbol(named: name).schematic
            #expect(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.last { $0.record == .line }?.location.x == 1_000_000)
        } else {
            let board = try await PcbLibrary(contentsOf: output).footprint(named: name).board
            #expect(board.tracks[TrackID(board.document, UInt32(slot))!]?.startX == 1_000_000)
        }
        let undo = folder.appending(path: "Undo." + ext)
        let undone = try run("library-script", input: input, steps: steps + [["action": "undo"]], output: undo)
        #expect(undone.0 == 0 && (undone.1["transactions"] as? [Any])?.count == 2)
        #expect(try Data(contentsOf: undo) == original && Data(contentsOf: input) == original)
        await store.releaseLibraryOwner(owner)
    }
    @Test(arguments: [false, true]) func libraryHandleDragKeepsJoinedTracksUnlessDetachedAndUndoesOnce(detached: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Joined.PcbLib"), output = folder.appending(path: "Edited.PcbLib")
        try await LibraryFile.create(at: input)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: input, for: owner)
        let current = await editor.current, item = current.document.order[0], name = current.document.items[item]!.name
        let header = PrimitiveHeader(layer: .init(0x0100_0001))
        let first = Track(header: header, startX: -1_000_000, startY: 0, endX: 0, endY: 0, width: 100_000)
        let second = Track(header: header, startX: 0, startY: 0, endX: 0, endY: 1_000_000, width: 100_000)
        _ = try await editor.apply([.insertObject(item, .track(first)), .insertObject(item, .track(second))], base: current.token)
        try await editor.save()
        let original = try Data(contentsOf: input)
        var step: [String: Any] = ["action": "drag-handle", "item": name, "kind": "track", "slot": 0, "handle": 1,
                                   "points": [["x": -200_000, "y": 300_000]]]
        if detached { step["detached"] = true }
        let result = try run("library-script", input: input, steps: [step], output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 1)
        let board = try await PcbLibrary(contentsOf: output).footprint(named: name).board
        let a = try #require(board.tracks[TrackID(board.document, 0)!]), b = try #require(board.tracks[TrackID(board.document, 1)!])
        if detached {
            #expect(board.tracks.count == 2 && a.endX == -200_000 && a.endY == 300_000 && b == second)
        } else {
            #expect(board.tracks.count == 3 && a.endX == -500_000 && a.endY == 0 && b.startX == 0 && b.startY == 500_000)
            let connector = try #require(board.tracks[TrackID(board.document, 2)!])
            #expect(connector.startX == a.endX && connector.startY == a.endY && connector.endX == b.startX && connector.endY == b.startY)
        }
        let undo = folder.appending(path: "Undo.PcbLib")
        let undone = try run("library-script", input: input, steps: [step, ["action": "undo"]], output: undo)
        #expect(undone.0 == 0 && (undone.1["transactions"] as? [Any])?.count == 2)
        #expect(try Data(contentsOf: undo) == original && Data(contentsOf: input) == original)
        await store.releaseLibraryOwner(owner)
    }
    @Test(arguments: [false, true]) func wholePadDragScriptPreservesConnectionsAndUndo(detached: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Joined.PcbLib"), output = folder.appending(path: "Edited.PcbLib")
        try await LibraryFile.create(at: input)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: input, for: owner)
        let current = await editor.current, item = current.document.order[0], name = current.document.items[item]!.name
        let header = PrimitiveHeader(layer: .init(0x0100_0001)), shape = PadShape(shape: 1, sizeX: 200_000, sizeY: 200_000)
        let pad = Pad(header: header, designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0)
        let track = Track(header: header, startX: 0, startY: 0, endX: 2_000_000, endY: 0, width: 100_000)
        _ = try await editor.apply([.insertObject(item, .pad(pad)), .insertObject(item, .track(track))], base: current.token)
        try await editor.save(); let original = try Data(contentsOf: input)
        let step: [String: Any] = ["action": "drag", "item": name, "kind": "pad", "slot": 0, "detached": detached,
                                   "points": [["x": 0, "y": 0], ["x": 0, "y": 1_000_000]]]
        let result = try run("library-script", input: input, steps: [step], output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 1)
        let board = try await PcbLibrary(contentsOf: output).footprint(named: name).board
        #expect(board.pads[PadID(board.document, 0)!]?.y == 1_000_000)
        if detached { #expect(board.tracks[TrackID(board.document, 0)!] == track) }
        else { #expect(board.tracks.ids.contains { board.tracks[$0]?.startY == 1_000_000 || board.tracks[$0]?.endY == 1_000_000 }) }
        let undo = folder.appending(path: "Undo.PcbLib")
        #expect(try run("library-script", input: input, steps: [step, ["action": "undo"]], output: undo).0 == 0)
        #expect(try Data(contentsOf: undo) == original && Data(contentsOf: input) == original)
        await store.releaseLibraryOwner(owner)
    }
    @Test func simpleAndTopMiddleBottomStackPropertiesUseTheSharedSchema() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Library.PcbLib"), output = folder.appending(path: "Edited.PcbLib")
        try LibraryFixture.pcb(stackPads: true).write(to: input)
        let steps: [[String: Any]] = [
            ["action": "properties", "item": "Footprint", "kind": "pad", "slot": 0, "fields": ["Size X": "70 mil"]],
            ["action": "properties", "item": "Footprint", "kind": "pad", "slot": 1, "fields": ["Stack mode": "Top-Middle-Bottom"], "group": "Stack sizes"],
            ["action": "properties", "item": "Footprint", "kind": "pad", "slot": 1, "fields": ["Top size X": "80 mil", "Middle size X": "90 mil", "Bottom size X": "100 mil"], "group": "Stack sizes"]
        ]
        let result = try run("library-script", input: input, steps: steps, output: output)
        #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 2)
        let board = try await PcbLibrary(contentsOf: output).footprint(named: "Footprint").board, pads = board.pads.ids.compactMap { board.pads[$0] }
        #expect(pads[0].stackMode == 0 && pads[0].top.sizeX == 700_000)
        #expect(pads[1].stackMode == 1 && pads[1].top.sizeX == 800_000 && pads[1].middle.sizeX == 900_000 && pads[1].bottom.sizeX == 1_000_000)
    }
    @Test func handleScriptsUseTheSessionReshapeCommands() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let library = folder.appending(path: "Library.PcbLib"), sheet = folder.appending(path: "Sheet.SchDoc")
        try LibraryFixture.pcb().write(to: library)
        try schematicFixture(["|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0"]).write(to: sheet)
        let libraryOutput = folder.appending(path: "Library-edited.PcbLib"), sheetOutput = folder.appending(path: "Sheet-edited.SchDoc")
        let point = [["x": 0, "y": 1_000_000]]
        #expect(try run("library-script", input: library, steps: [["action": "handles", "item": "Footprint", "kind": "track", "slot": 0], ["action": "drag-handle", "item": "Footprint", "kind": "track", "slot": 0, "handle": 0, "points": point]], output: libraryOutput).0 == 0)
        let board = try await PcbLibrary(contentsOf: libraryOutput).footprint(named: "Footprint").board
        #expect(board.tracks[TrackID(board.document, 0)!]?.startY == 1_000_000)
        #expect(try run("sheet-script", input: sheet, steps: [["action": "handles", "slots": [1]], ["action": "drag-handle", "slots": [1], "handle": 0, "points": point, "detached": true]], output: sheetOutput).0 == 0)
        let reopened = try SchematicDocument(contentsOf: sheetOutput).schematic
        guard case let .path(points, _)? = reopened.nodes[reopened.drawingOrder[1]]?.content else { Issue.record("Expected wire"); return }
        #expect(points[0].y == 1_000_000)
    }
    @Test(arguments: ["innerX", "innerY", "slot", "entryX", "entryY", "layerRadius", "entryRadius", "holeShape", "innerShape", "alternativeShape", "entryShape"])
    func rawPadStackGeometryRefusalsDoNotPublishOrReplaceFiles(field: String) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Library.PcbLib"), output = folder.appending(path: "Existing.PcbLib")
        let original = LibraryFixture.pcb(stackPads: true)
        try original.write(to: input); try original.write(to: output)
        let board = try await PcbLibrary(contentsOf: input).footprint(named: "Footprint").board
        let pad = try #require(board.pads.ids.first { _ in true }), row = board.pads[pad]!
        var stack = board.padStacks[Int(row.stack!)]
        switch field {
        case "innerX": stack.innerSizeX[0] = -1
        case "innerY": stack.innerSizeY[0] = -1
        case "slot": stack.slotLength = -1
        case "entryX": stack.entries[0].sizeX = -1
        case "entryY": stack.entries[0].sizeY = -1
        case "holeShape": stack.holeShape = 255
        case "innerShape": stack.innerShape[0] = 255
        case "alternativeShape": stack.alternativeShape[0] = 255
        case "entryShape": stack.entries[0].shape = 255
        case "layerRadius": stack.cornerRadius[0] = 101
        default: stack.entries[0].cornerRadius = 101
        }
        let fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(stack)) as? [String: Any])
        let step: [String: Any] = ["action": "pad-stack", "item": "Footprint", "kind": "pad", "slot": pad.slot, "stack": fields]
        let result = try run("library-script", input: input, steps: [step], output: output)
        #expect(result.0 != 0 && (result.1["transactions"] as? [Any])?.isEmpty == true)
        #expect(result.1["saved"] as? Bool == false)
        #expect(try Data(contentsOf: input) == original && Data(contentsOf: output) == original)
        let missing = folder.appending(path: "Missing.PcbLib")
        #expect(try run("library-script", input: input, steps: [step], output: missing).0 != 0)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }
    @Test func invalidFlagTextRefusesPublicationAndFileReplacement() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "L.PcbLib"), output = folder.appending(path: "Existing.PcbLib")
        let bytes = LibraryFixture.pcb(stackPads: true)
        try bytes.write(to: input); try bytes.write(to: output)
        let step: [String: Any] = ["action": "properties", "item": "Footprint", "kind": "pad", "slot": 0, "fields": ["Plated": "true"]]
        let result = try run("library-script", input: input, steps: [step], output: output)
        #expect(result.0 != 0 && (result.1["transactions"] as? [Any])?.isEmpty == true)
        #expect(result.1["saved"] as? Bool == false)
        #expect(try Data(contentsOf: input) == bytes && Data(contentsOf: output) == bytes)
    }
    @Test func nativeFullStackFieldsPreserveFramingAndUneditedBytes() async throws {
        let source = Corpus.libraries.appending(path: "ParalaX/Footprints/Opto/IN18.PcbLib")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("Native full-stack library unavailable") }
        let original = try Data(contentsOf: source), library = try PcbLibrary(data: original)
        let footprint = try await library.footprint(named: "IN-18"), board = footprint.board
        let padID = try #require(board.pads.ids.first { board.pads[$0]?.stackMode == 2 }), pad = board.pads[padID]!
        var stack = try #require(pad.stack.map { board.padStacks[Int($0)] })
        let oldStack = stack
        stack.offsetX[0] += 10_000; stack.innerSizeX[0] += 20_000
        stack.entries[1].sizeX += 30_000
        let fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(stack)) as? [String: Any])
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appending(path: "Full.PcbLib")
        let step: [String: Any] = ["action": "pad-stack", "item": "IN-18", "kind": "pad", "slot": padID.slot, "stack": fields]
        let result = try run("library-script", input: source, steps: [step], output: output)
        #expect(result.0 == 0)
        let saved = try await PcbLibrary(contentsOf: output).footprint(named: "IN-18"), savedPad = try #require(saved.board.pads[PadID(saved.board.document, padID.slot)!])
        #expect(saved.board.padStacks[Int(savedPad.stack!)] == stack)
        func raw(_ f: PcbLibraryFootprint, _ id: PadID) throws -> Data {
            let ref = try #require(f.board.pads.source(of: id))
            return Data(f.source.streams[Int(ref.stream)].bytes[ref.range])
        }
        let before = try raw(footprint, padID), after = try raw(saved, PadID(saved.board.document, padID.slot)!)
        func block(_ data: Data, _ index: Int) -> Int {
            var at = 1
            for _ in 0..<index { let n = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt32.self).littleEndian }; at += 4 + Int(n) }
            return at + 4
        }
        let sixth = block(before, 5), offset = sixth + 275
        let entry = sixth + 636 + 15 + 5
        let allowed = Set(Array(offset..<offset + 4) + Array(sixth..<sixth + 4) + Array(entry..<entry + 4))
        #expect(before.count == after.count)
        #expect((0..<before.count).allSatisfy { allowed.contains($0) || before[$0] == after[$0] })
        #expect(stack.innerSizeX[0] == oldStack.innerSizeX[0] + 20_000 && stack.entries[1].sizeX == oldStack.entries[1].sizeX + 30_000)
        let undo = folder.appending(path: "Undo.PcbLib")
        #expect(try run("library-script", input: source, steps: [step, ["action": "undo"]], output: undo).0 == 0)
        #expect(try Data(contentsOf: undo) == original && Data(contentsOf: source) == original)
        var bad = stack; bad.offsetX = []
        let invalid = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(bad)) as? [String: Any])
        let refused = folder.appending(path: "Refused.PcbLib")
        #expect(try run("library-script", input: source, steps: [["action": "pad-stack", "item": "IN-18", "kind": "pad", "slot": padID.slot, "stack": invalid]], output: refused).0 != 0)
        #expect(!FileManager.default.fileExists(atPath: refused.path))
    }
}
#endif
