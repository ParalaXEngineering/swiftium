#if os(macOS)
import Foundation
import Testing
import SwiftiumTestSupport
@testable import AltiumFormats
import SwiftiumModel
import SwiftiumSession
import AltiumContainer

private final class LibraryEditingCLIMarker {}
@Test func libraryEditingCLIInspectsLeasesMutatesUndoesAndExportsJSON() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appending(path:"Input.PcbLib"),output = directory.appending(path:"Output.PcbLib"),script = directory.appending(path:"edits.json")
    let original = LibraryFixture.pcb(); try original.write(to:input)
    func run(_ args: [String]) throws -> (Int32,[String:Any]) {
        let process = try TestProcess.run(Bundle(for:LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path:"swiftium"),
            args+["--json"])
        let data = Data(process.out.utf8)
        return (process.status,(try? JSONSerialization.jsonObject(with:data) as? [String:Any]) ?? [:])
    }
    let inspection = try run(["library-inspect",input.path]); #expect(inspection.0 == 0)
    let items = try #require(inspection.1["items"] as? [[String:Any]])
    #expect(items[0]["name"] as? String == "Footprint")
    let edits = """
    [{"action":"move","item":"Footprint","kind":"track","slot":0,"dx":10,"dy":20},
     {"action":"undo"},{"action":"redo"},{"action":"add-item","name":"New footprint"},
     {"action":"rename-item","item":"Footprint","name":"Renamed"}]
    """
    try Data(edits.utf8).write(to:script)
    let result = try run(["library-script",input.path,"--script",script.path,"--output",output.path])
    #expect(result.0 == 0); #expect(try Data(contentsOf:input) == original)
    let transactions = try #require(result.1["transactions"] as? [[String:Any]])
    #expect(transactions.count == 5)
    let changes = try #require(transactions[0]["changes"] as? [String:Any]); #expect(!(changes["changed"] as? [Any] ?? []).isEmpty)
    let saved = try run(["library-inspect",output.path]); #expect(saved.0 == 0)
    let savedItems = try #require(saved.1["items"] as? [[String:Any]])
    #expect(savedItems.map { $0["name"] as? String } == ["Renamed","New footprint"])
    try Data("[{\"action\":\"move\",\"item\":\"Footprint\",\"kind\":\"track\",\"slot\":99,\"dx\":1,\"dy\":1}]".utf8).write(to:script)
    #expect(try run(["library-script",input.path,"--script",script.path]).0 != 0)
    #expect(try Data(contentsOf:input) == original)
}
#endif

#if os(macOS)
@Test func libraryEditingCLIPersistencePlacementAndFailuresAreExplicitJSON() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appending(path:"Input.PcbLib"),script = directory.appending(path:"Script.json"),output = directory.appending(path:"Output.PcbLib"),original = LibraryFixture.pcb()
    try original.write(to:input)
    func run(_ steps: String,output destination: URL? = nil) throws -> (Int32,[String:Any]) {
        try Data(steps.utf8).write(to:script)
        let process = try TestProcess.run(Bundle(for:LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path:"swiftium"),
            ["library-script",input.path,"--script",script.path,"--json"]+(destination.map { ["--output",$0.path] } ?? []))
        let data = Data(process.out.utf8)
        return (process.status,try #require(JSONSerialization.jsonObject(with:data) as? [String:Any]))
    }
    let move = #"{"action":"move","item":"Footprint","kind":"track","slot":0,"dx":1,"dy":2}"#
    let rejected = #"{"action":"delete","item":"Footprint","kind":"track","slot":99}"#
    let misplaced = try run("["+move+",{\"action\":\"save\"},"+rejected+"]")
    #expect(misplaced.0 != 0); #expect(misplaced.1["failedStep"] as? Int == 1); #expect(misplaced.1["saved"] as? Bool == false); #expect((misplaced.1["transactions"] as? [Any])?.isEmpty == true)
    #expect(try Data(contentsOf:input) == original)
    let refusal = try run("["+move+","+rejected+"]")
    #expect(refusal.0 != 0); #expect(refusal.1["failedStep"] as? Int == 1); #expect(refusal.1["saved"] as? Bool == false); #expect((refusal.1["transactions"] as? [Any])?.count == 1)
    #expect(try Data(contentsOf:input) == original)
    let doubleWrite = try run("["+move+",{\"action\":\"save\"}]",output:output)
    #expect(doubleWrite.0 != 0); #expect(!FileManager.default.fileExists(atPath:output.path)); #expect(try Data(contentsOf:input) == original)
    let saved = try run("["+move+",{\"action\":\"save\"}]")
    #expect(saved.0 == 0); #expect(saved.1["saved"] as? Bool == true); #expect(try Data(contentsOf:input) != original)
}
#endif

#if os(macOS)
@Test func libraryEditingCLIAddsListsAndDeletesAVia() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appending(path:"Input.PcbLib"),script = directory.appending(path:"Script.json")
    try LibraryFixture.pcb().write(to:input)
    func run(_ args: [String]) throws -> (Int32,[String:Any]) {
        let process = try TestProcess.run(Bundle(for:LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path:"swiftium"),
            args+["--json"])
        let data = Data(process.out.utf8)
        return (process.status,(try? JSONSerialization.jsonObject(with:data) as? [String:Any]) ?? [:])
    }
    func vias(_ url: URL) throws -> [[String:Any]] {
        let items = try #require(try run(["library-inspect",url.path]).1["items"] as? [[String:Any]])
        return (items[0]["objects"] as? [[String:Any]] ?? []).filter { ($0["id"] as? [String:Any])?["via"] != nil }
    }
    // Altium's default via: Multi-Layer, Top to Bottom, 50 mil land, 28 mil hole.
    let via = #"{"via":{"_0":{"header":{"layer":{"rawValue":16973839},"flags":12},"x":100000,"y":0,"diameter":500000,"holeSize":280000,"startLayer":{"rawValue":16777217},"endLayer":{"rawValue":16842751},"mask":{"solder":40000,"paste":0,"solderMode":1,"pasteMode":0,"fromHole":false,"bottomSolder":40000,"linked":false}}}}"#
    let added = directory.appending(path:"Added.PcbLib"),removed = directory.appending(path:"Removed.PcbLib")
    try Data(("[{\"action\":\"add\",\"item\":\"Footprint\",\"value\":"+via+"}]").utf8).write(to:script)
    #expect(try run(["library-script",input.path,"--script",script.path,"--output",added.path]).0 == 0)
    let listed = try vias(added)
    #expect(listed.count == 1); #expect(((listed.first?["value"] as? [String:Any])?["via"] as? [String:Any])?["_0"] != nil)
    try Data(#"[{"action":"delete","item":"Footprint","kind":"via","slot":0}]"#.utf8).write(to:script)
    #expect(try run(["library-script",added.path,"--script",script.path,"--output",removed.path]).0 == 0)
    #expect(try vias(removed).isEmpty)
}
#endif

#if os(macOS)
/// H3: `sheet-script` places a wire and a net label on a copy of a sheet, undoes and redoes, saves a new copy (the input stays
/// unchanged) whose nets show the label; a refused step reports its index and saves nothing.
@Test func sheetScriptPlacesWiresAndLabelsThroughTheSheetSession() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appending(path:"Input.SchDoc"),output = directory.appending(path:"Output.SchDoc"),script = directory.appending(path:"Script.json")
    let original = schematicFixture(["|RECORD=31","|RECORD=1|UNIQUEID=AAAAAAAA","|RECORD=34|OWNERINDEX=1|TEXT=R1","|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1",
                                     "|RECORD=1|UNIQUEID=BBBBBBBB","|RECORD=34|OWNERINDEX=4|TEXT=R2","|RECORD=2|OWNERINDEX=4|LOCATION.X=290|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1"])
    try original.write(to:input)
    func run(_ args: [String]) throws -> (Int32,String) {
        let process = try TestProcess.run(Bundle(for:LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path:"swiftium"),
            args)
        let data = Data(process.out.utf8)
        return (process.status,String(decoding:data,as:UTF8.self))
    }
    let steps = """
    [{"action":"place","record":"wire","points":[{"x":10000000,"y":10000000},{"x":30000000,"y":10000000}]},
     {"action":"place","record":"netLabel","points":[{"x":15000000,"y":10000000}],"text":"SIG"},
     {"action":"undo"},{"action":"redo"},{"action":"move","slots":[8],"dx":1000000,"dy":0}]
    """
    try Data(steps.utf8).write(to:script)
    let result = try run(["sheet-script",input.path,"--script",script.path,"--output",output.path,"--json"])
    #expect(result.0 == 0)
    let json = try #require(JSONSerialization.jsonObject(with:Data(result.1.utf8)) as? [String:Any])
    #expect((json["transactions"] as? [Any])?.count == 5 && json["saved"] as? Bool == true)
    #expect(try Data(contentsOf:input) == original)
    let nets = try run(["nets",output.path])
    #expect(nets.0 == 0 && nets.1.contains("SIG"))
    try Data(#"[{"action":"rotate","slots":[3],"quarterTurns":1}]"#.utf8).write(to:script)
    let refused = try run(["sheet-script",input.path,"--script",script.path,"--json"])
    let failure = try #require(JSONSerialization.jsonObject(with:Data(refused.1.utf8)) as? [String:Any])
    #expect(refused.0 != 0 && failure["failedStep"] as? Int == 0 && failure["saved"] as? Bool == false)
    #expect(try Data(contentsOf:input) == original)
}

/// H6: `sheet-script drag` with a `vertex` drags a wire's corner as its handle does (`dragVertex`): both pins stay on the net.
@Test func sheetScriptDragsAWireCornerKeepingItsPins() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appending(path:"Input.SchDoc"),output = directory.appending(path:"Output.SchDoc"),script = directory.appending(path:"Script.json")
    try schematicFixture(["|RECORD=31","|RECORD=1|UNIQUEID=AAAAAAAA","|RECORD=34|OWNERINDEX=1|TEXT=R1","|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1",
                          "|RECORD=1|UNIQUEID=BBBBBBBB","|RECORD=34|OWNERINDEX=4|TEXT=R2","|RECORD=2|OWNERINDEX=4|LOCATION.X=290|LOCATION.Y=200|PINLENGTH=10|DESIGNATOR=1"]).write(to:input)
    func run(_ args: [String]) throws -> (Int32,String) {
        let process = try TestProcess.run(Bundle(for:LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path:"swiftium"),
            args)
        let data = Data(process.out.utf8)
        return (process.status,String(decoding:data,as:UTF8.self))
    }
    let steps = """
    [{"action":"place","record":"wire","points":[{"x":10000000,"y":10000000},{"x":30000000,"y":10000000},{"x":30000000,"y":20000000}]},
     {"action":"place","record":"netLabel","points":[{"x":15000000,"y":10000000}],"text":"SIG"},
     {"action":"drag","slots":[7],"vertex":1,"dx":-5000000,"dy":3000000}]
    """
    try Data(steps.utf8).write(to:script)
    #expect(try run(["sheet-script",input.path,"--script",script.path,"--output",output.path,"--json"]).0 == 0)
    try Data("[Design]\n[Document1]\nDocumentPath=Output.SchDoc\n".utf8).write(to:directory.appending(path:"P.PrjPcb"))
    let list = try run(["netlist",directory.appending(path:"P.PrjPcb").path,"--format","json"])
    let nets = try #require((JSONSerialization.jsonObject(with:Data(list.1.utf8)) as? [String:Any])?["nets"] as? [[String:Any]])
    let sig = try #require(nets.first { $0["name"] as? String == "SIG" }?["nodes"] as? [[String:Any]])
    #expect(Set(sig.compactMap { $0["designator"] as? String }) == ["R1","R2"], "\(list.1)")
    // The corner moved alone, both runs at their angles (a whole-wire drag would leave a run left of R1's pin).
    #expect(try run(["pick",output.path,"--at","700,1300"]).1.contains(": 0 objects"))
    #expect(try run(["pick",output.path,"--at","2500,1600"]).1.contains("Wire"))
    try Data(#"[{"action":"move","slots":[7],"vertex":1,"dx":0,"dy":1}]"#.utf8).write(to:script)
    #expect(try run(["sheet-script",input.path,"--script",script.path,"--json"]).0 != 0)
}

/// H3: `sheet-script` places a sheet symbol with an entry on it, a net class directive, a part from a SchLib and one from a
/// catalog row (through its DbLib), undoes and redoes; the compiled copy has both parts, the row's footprint and the entry's net.
@Test func sheetScriptPlacesPartsSheetSymbolsAndDirectives() throws {
    let catalog = try CatalogFixture.make(),directory = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at:directory) }
    try CatalogFixture.execute(catalog,sql:"UPDATE Parts SET Symbol='Symbol' WHERE __swiftium_id=7; UPDATE Parts SET MPN='OTHER' WHERE __swiftium_id=11;")
    let dblib = try CatalogFixture.makeDbLib(for:catalog),library = directory.appending(path:"part.SchLib")
    try LibraryFixture.schematic(unknown:false).write(to:library)
    let input = directory.appending(path:"Input.SchDoc"),output = directory.appending(path:"Output.SchDoc"),script = directory.appending(path:"Script.json")
    try schematicFixture(["|RECORD=31","|RECORD=1|UNIQUEID=AAAAAAAA","|RECORD=34|OWNERINDEX=1|TEXT=R1","|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1"]).write(to:input)
    func run(_ args: [String]) throws -> (Int32,String) {
        let process = try TestProcess.run(Bundle(for:LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path:"swiftium"),
            args)
        let data = Data(process.out.utf8)
        return (process.status,String(decoding:data,as:UTF8.self))
    }
    let steps = """
    [{"action":"place","record":"sheetSymbol","points":[{"x":20000000,"y":15000000},{"x":30000000,"y":5000000}],"text":"U_C","file":"C.SchDoc"},
     {"action":"place","record":"sheetEntry","slots":[4],"points":[{"x":20000000,"y":10000000}],"text":"IN"},
     {"action":"place","record":"wire","points":[{"x":10000000,"y":10000000},{"x":20000000,"y":10000000}]},
     {"action":"place","record":"parameterSet","points":[{"x":15000000,"y":10000000}],"parameters":[["ClassName","PWR"]]},
     {"action":"place-part","library":"\(library.path)","symbol":"Symbol","part":2,"points":[{"x":0,"y":30000000}]},
     {"action":"place-part","catalog":"\(catalog.path)","schema":"dbo","table":"Parts","row":7,"root":"\(directory.path)","dblib":"\(dblib.path)","points":[{"x":0,"y":50000000}]},
     {"action":"undo"},{"action":"redo"}]
    """
    try Data(steps.utf8).write(to:script)
    let result = try run(["sheet-script",input.path,"--script",script.path,"--output",output.path,"--json"])
    #expect(result.0 == 0)
    let project = directory.appending(path:"P.PrjPcb")
    try Data("[Design]\n[Document1]\nDocumentPath=Output.SchDoc\n".utf8).write(to:project)
    let compiled = try run(["compile",project.path,"--json"])
    let json = try #require((JSONSerialization.jsonObject(with:Data(compiled.1.utf8)) as? [String:Any])?["project"] as? [String:Any])
    let components = try #require(json["components"] as? [[String:Any]])
    #expect(components.count == 3 && components.contains { $0["footprint"] as? String == "FP" })
    let nets = try #require(json["nets"] as? [[String:Any]])
    let entryNets = nets.filter { ($0["namers"] as? [[String:Any]])?.contains { $0["kind"] as? String == "sheetEntry" } == true }
    #expect(entryNets.count == 1 && json["netClasses"] as? [String:[String]] == ["PWR":entryNets.compactMap { $0["name"] as? String }])
}
#endif

@Test func libraryNewCreatesBothFormatsAndRefusesOverwrite() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for ext in ["SchLib", "PcbLib"] {
        let url = folder.appendingPathComponent("New." + ext)
        func run() throws -> Int32 {
            let process = try TestProcess.run(Bundle(for: LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
                ["library-new", url.path, "--json"])
            return process.status
        }
        #expect(try run() == 0)
        let before = try Data(contentsOf: url)
        if ext == "SchLib" {
            let library = try SchematicLibrary(data: before)
            #expect(library.snapGrid == 1_000_000)
            let sheet = try library.symbol(named: "COMPONENT_1", preservingRoot: true).schematic
            #expect(sheet.nodes.ids.allSatisfy { id in
                let point = sheet.nodes[id]!.location
                return point.x % 1_000_000 == 0 && point.y % 1_000_000 == 0
            })
        }
        #expect(try run() != 0)
        #expect(try Data(contentsOf: url) == before)
    }
}

#if os(macOS)
@Test func sheetScriptRefusesDamagedTemplateBeforeChangingDestination() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc"), template = folder.appending(path: "Broken.SchDot"), script = folder.appending(path: "Steps.json")
    let original = schematicFixture(["|RECORD=31"]); try original.write(to: input)
    let existing = Data("existing destination".utf8); try existing.write(to: output)
    let header = "|HEADER=Protel for Windows - Schematic Capture Binary File Version 5.0|WEIGHT=2"
    let broken = Data(TestCFB([("FileHeader", schBlock(header) + schBlock("|RECORD=31") + [255,255,255,0,1])]).bytes)
    try broken.write(to: template)
    let steps = [["action":"template", "file":template.path]]
    try JSONSerialization.data(withJSONObject: steps).write(to: script)
    for destination in [input, output, folder.appending(path: "New.SchDoc")] {
        let process = try TestProcess.run(Bundle(for: LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["sheet-script", input.path, "--script", script.path, "--json"] + (destination == input ? [] : ["--output", destination.path]))
        let result = Data(process.out.utf8)
        let failure = try #require(JSONSerialization.jsonObject(with: result) as? [String:Any])
        #expect(process.status != 0 && failure["failedStep"] as? Int == 0 && failure["saved"] as? Bool == false)
        #expect(try Data(contentsOf: input) == original)
        #expect(try Data(contentsOf: output) == existing)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "New.SchDoc").path))
        #expect(try Data(contentsOf: template) == broken)
    }
}
#endif

#if os(macOS)
@Test func sheetScriptCopiesCutsPastesAndDuplicatesAsTransactions() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appending(path: "Input.SchDoc"), output = directory.appending(path: "Output.SchDoc"), script = directory.appending(path: "Script.json")
    let original = schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=Signal|LOCATION.X=10|LOCATION.Y=20|UNIQUEID=AAAAAAAA"])
    try original.write(to: input)
    try Data("""
    [{"action":"copy","slots":[1]}, {"action":"paste","points":[{"x":4400000,"y":5400000}]},
     {"action":"duplicate","slots":[1],"points":[{"x":5600000,"y":6600000}]},
     {"action":"cut","slots":[1]}, {"action":"paste","points":[{"x":8000000,"y":9000000}]},
     {"action":"paste","points":[{"x":9120000,"y":10230000}],"grid":100000},
     {"action":"undo"}, {"action":"redo"}]
    """.utf8).write(to: script)
    let process = try TestProcess.run(Bundle(for: LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
    let data = Data(process.out.utf8)
    #expect(process.status == 0)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String:Any])
    #expect((json["transactions"] as? [Any])?.count == 7 && json["saved"] as? Bool == true)
    let sheet = try SchematicDocument(contentsOf: output).schematic
    #expect(sheet.all(SchematicNetLabel.init).map(\.location) == [.init(x: 4_000_000, y: 5_000_000), .init(x: 6_000_000, y: 7_000_000), .init(x: 8_000_000, y: 9_000_000), .init(x: 9_100_000, y: 10_200_000)])
    #expect(try Data(contentsOf: input) == original)
}
/// K3: CLI exposes the dialog's preview, scope, processing order and standalone reset through the shared APIs.
@Test func annotationCLIReviewsResetsAndNumbers() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let a = directory.appending(path: "A.SchDoc"), b = directory.appending(path: "B.SchDoc"), project = directory.appending(path: "P.PrjPcb")
    let original = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA|LOCATION.Y=100", "|RECORD=34|OWNERINDEX=1|TEXT=R9", "|RECORD=1|UNIQUEID=BBBBBBBB|LOCATION.Y=0", "|RECORD=34|OWNERINDEX=3|TEXT=R?"])
    try original.write(to: a)
    try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=CCCCCCCC", "|RECORD=34|OWNERINDEX=1|TEXT=R1"]).write(to: b)
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: project)
    func run(_ args: [String]) throws -> (Int32, Data) {
        let process = try TestProcess.run(Bundle(for: LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["annotate", project.path] + args + ["--json"])
        let data = Data(process.out.utf8)
        return (process.status, data)
    }
    let preview = try run(["--preview", "--reset", "--sheet", a.path, "--order", "Up then across"])
    #expect(preview.0 == 0)
    let changes = try #require(JSONSerialization.jsonObject(with: preview.1) as? [[String: String]])
    #expect(changes.map { $0["proposed"] } == ["R2", "R3"])
    #expect(try Data(contentsOf: a) == original)
    #expect(try run(["--preview", "--save"]).0 != 0)
    #expect(try run(["--order", "unknown"]).0 != 0)
    #expect(try run(["--reset-only", "--sheet", a.path, "--save"]).0 == 0)
    func values(_ url: URL) throws -> [String] {
        let sheet = try SchematicDocument(contentsOf: url).schematic
        return SchematicObjects(sheet).components.map(\.reference)
    }
    #expect(try values(a) == ["R?", "R?"])
    #expect(try run(["--sheet", a.path, "--save"]).0 == 0)
    #expect(try values(a) == ["R2", "R3"] && values(b) == ["R1"])
}
#endif

#if os(macOS)
@Test func schLibComponentCLIRenameKeepsInspectionReference() async throws {
    let root = Corpus.package
    let directory = root.appending(path:".build/a3-cli-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appending(path:"Parts.SchLib"),script = directory.appending(path:"steps.json")
    let archive = try await EditableLibraryArchive.newLibrary(kind:.schematic)
    try archive.container.data.write(to:input)
    try Data(#"[{"action":"rename-item","item":"COMPONENT_1","name":"Renamed"}]"#.utf8).write(to:script)
    let process = try TestProcess.run(Bundle(for:LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path:"swiftium"),
        ["library-script",input.path,"--script",script.path,"--json"])
    let data = Data(process.out.utf8)
    #expect(process.status == 0, "\(String(decoding:data,as:UTF8.self))")
    let result = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
    let state = try #require(result["state"] as? [String:Any]),items = try #require(state["items"] as? [[String:Any]])
    let component = try #require(items[0]["component"] as? [String:Any]),properties = try #require(component["properties"] as? [String:Any])
    #expect(items[0]["name"] as? String == "Renamed" && properties["libraryReference"] as? String == "Renamed")
    #expect(try Data(contentsOf:input) == archive.container.data)
}

@Test func schLibComponentCLIExposesEveryAuthoringOperation() async throws {
    let root = Corpus.package
    let directory = root.appending(path:".build/a3-cli-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appending(path:"Parts.SchLib"),output = directory.appending(path:"Edited.SchLib"),script = directory.appending(path:"steps.json")
    let archive = try await EditableLibraryArchive.newLibrary(kind:.schematic)
    try archive.container.data.write(to:input)
    func json<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with:JSONEncoder().encode(value)) }
    let properties = SchLibComponentProperties(libraryReference:"NewName",designItemID:"D-1",designator:"U",comment:"Part",description:"Description")
    let first: [String:Any] = ["action":"component-properties","item":"COMPONENT_1","properties":try json(properties)]
    var pin = SchematicNode(recordKind:2,content:.pin(length:2_000_000,conglomerate:24,name:"IN",designator:"1")); pin.part = 1
    let steps: [[String:Any]] = [first,
        ["action":"add-unit","item":"NewName"],
        ["action":"parameter","item":"NewName","name":"MPN","text":"First"],
        ["action":"parameter","item":"NewName","slot":4,"name":"MPN","text":"Second"],
        ["action":"add","item":"NewName","value":try json(LibraryPrimitive.node(pin))],
        ["action":"reorder-units","item":"NewName","order":[2,1]],
        ["action":"remove-unit","item":"NewName","part":1],
        ["action":"footprint","item":"NewName","footprint":try json(SchLibFootprint(name:"Old",library:"Old.PcbLib"))],
        ["action":"footprint","item":"NewName","slot":6,"footprint":try json(SchLibFootprint(name:"Package",library:"New.PcbLib",description:"Edited"))],
        ["action":"pin-map","item":"NewName","slot":6,"mappings":try json([SchLibPinMapping(pin:"1",pads:["A","B"])])],
        ["action":"footprint","item":"NewName","footprint":try json(SchLibFootprint(name:"Remove"))],
        ["action":"remove-footprint","item":"NewName","slot":10],
        ["action":"remove-parameter","item":"NewName","slot":4]]
    try JSONSerialization.data(withJSONObject:steps).write(to:script)
    let process = try TestProcess.run(Bundle(for:LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path:"swiftium"),
        ["library-script",input.path,"--script",script.path,"--output",output.path,"--json"])
    let data = Data(process.out.utf8)
    let result = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
    #expect(process.status == 0, "\(String(decoding:data,as:UTF8.self))")
    #expect((result["transactions"] as? [Any])?.count == steps.count)
    let saved = try SchematicLibrary(contentsOf:output).symbol(named:"NewName",preservingRoot:true)
    let component = try #require(SchematicObjects(saved.schematic).components.first)
    #expect(component.designItemID == "D-1" && component.reference == "U?" && component.partCount == 1)
    #expect(component.parameters.allSatisfy { $0.name != "MPN" })
    #expect(component.implementations.count == 1 && component.implementations[0].modelName == "Package")
    #expect(component.implementations[0].pinMap["1"] == ["A","B"])
    #expect(saved.schematic.nodes[component.implementations[0].id]?.properties["MODELDATAFILE0"] == "New.PcbLib")
    #expect(try Data(contentsOf:input) == archive.container.data)
}
#endif

#if os(macOS)
@Test func libraryClipboardCLICopyPasteDuplicateCutAreSingleTransactions() async throws {
    let directory = Corpus.package.appendingPathComponent(".build/library-clipboard-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("Input.PcbLib"), output = directory.appendingPathComponent("Output.PcbLib"), script = directory.appendingPathComponent("Script.json")
    let original = LibraryFixture.pcb(); try original.write(to: input)
    let external = directory.appendingPathComponent("External.PcbLib"); try original.write(to: external)
    var steps = try #require(JSONSerialization.jsonObject(with: Data(#"[{"action":"copy","item":"Footprint","kind":"track","slot":0},{"action":"paste","item":"Footprint","point":{"x":3000000,"y":2000000}},{"action":"duplicate","item":"Footprint","kind":"track","slot":0,"point":{"x":5000000,"y":2000000}},{"action":"cut","item":"Footprint","kind":"track","slot":0},{"action":"undo"}]"#.utf8)) as? [[String:Any]])
    steps[0]["library"] = external.path
    try JSONSerialization.data(withJSONObject: steps).write(to: script)
    let process = try TestProcess.run(Bundle(for: LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("swiftium"),
        ["library-script", input.path, "--script", script.path, "--output", output.path, "--json"])
    let data = Data(process.out.utf8)
    let result = try #require(JSONSerialization.jsonObject(with: data) as? [String:Any])
    #expect(process.status == 0)
    #expect((result["transactions"] as? [Any])?.count == 4)
    #expect(try Data(contentsOf: input) == original)
    #expect(try Data(contentsOf: external) == original)
    let saved = try await PcbLibrary(contentsOf: output).footprint(named: "Footprint")
    #expect(saved.board.tracks.count == 3)
}
#endif

#if os(macOS)
/// DF-72: the native shape-based region pastes too, its saved text outline matching its saved binary one.
@Test func libraryClipboardCLIRetainsNativeFontsAndPastesShapeRegions() async throws {
    let directory = Corpus.package.appendingPathComponent(".build/library-native-clipboard-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appendingPathComponent("Input.PcbLib"), output = directory.appendingPathComponent("Output.PcbLib"), script = directory.appendingPathComponent("Script.json")
    let archive = try await EditableLibraryArchive.newLibrary(kind:.pcb)
    try archive.container.data.write(to:input)
    for shape in [false,true] {
        let source = Corpus.root.appending(path:"einsy-rambo/design/libraries/3Delight.PcbLib")
        guard FileManager.default.fileExists(atPath:source.path) else { try Test.cancel("Native clipboard library unavailable") }
        let original = try Data(contentsOf:source)
        let steps: [[String:Any]] = [
            ["action":"copy","library":source.path,"item":shape ? "FIDUCIAL-2x3-Panel" : "3POL2.54-RtAngle","kind":shape ? "region" : "text","slot":0],
            ["action":"paste","item":archive.original.items[archive.original.order[0]]!.name,"point":["x":2_000_000,"y":0]]
        ]
        try JSONSerialization.data(withJSONObject:steps).write(to:script)
        let destination = shape ? directory.appendingPathComponent("Shape.PcbLib") : output
        let process = try TestProcess.run(Bundle(for:LibraryEditingCLIMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("swiftium"),
            ["library-script",input.path,"--script",script.path,"--output",destination.path,"--json"])
        let data = Data(process.out.utf8)
        if shape {
            #expect(process.status == 0, "\(process.out)")
            let pasted = try await PcbLibrary(contentsOf:destination).footprint(named:archive.original.items[archive.original.order[0]]!.name)
            let region = try #require(pasted.board.regions.ids.first { _ in true }), record = try #require(pasted.board.regions.source(of:region))
            let raw = Data(pasted.source.streams[Int(record.stream)].bytes[record.range])
            #expect(String(decoding:raw, as:UTF8.self).contains("VX0="))
            #expect(throws:Never.self) { try PcbRecordCodec.textOutlineCarried(raw) }
        } else {
            #expect(process.status == 0)
            let result = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect((result["transactions"] as? [Any])?.count == 1)
            let native = try CompoundFile(data:original), saved = try CompoundFile(data:Data(contentsOf:output))
            let before = try #require(native.stream("Library/EmbeddedFonts")), after = try #require(saved.stream("Library/EmbeddedFonts"))
            #expect(Data(native.bytes(of:before)) == Data(saved.bytes(of:after)))
            let reopened = try await PcbLibrary(contentsOf:output).footprint(named:archive.original.items[archive.original.order[0]]!.name)
            #expect(reopened.board.texts.count == 1)
            #expect(reopened.board.texts.ids.contains { reopened.board.texts[$0]?.font == "Arial" })
        }
        #expect(try Data(contentsOf:source) == original)
        #expect(try Data(contentsOf:input) == archive.container.data)
    }
}
#endif
