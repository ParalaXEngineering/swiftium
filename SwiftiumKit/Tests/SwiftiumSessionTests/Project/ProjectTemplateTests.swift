import Foundation
import SwiftiumModel
@testable import SwiftiumSession
import Testing

@Suite struct ProjectTemplateTests {
    static let sample = """
    {"format":"swiftium-project-template","version":1,"name":"Starter","revision":1,"description":"",
     "schematic":{"sheetTemplate":null,"sheetSize":"A4","sheets":[{"name":"Top","role":"root","template":null}]},
     "library":{"links":[{"path":"Library/Parts.DbLib"}],"createLocalLibrary":true},
     "stackups":[{"path":"Stackups/4-layer.stackup","include":true,"default":true}],
     "boards":[{"path":"Boards/80x60.PcbDoc","include":true,"default":true}],
     "vias":null,
     "rules":[{"path":"Rules/Base.RUL","include":true}],
     "outputs":[{"path":"Outputs/Fabrication.OutJob","include":true}]}
    """
    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func refuses(_ json: String, _ fragment: String) {
        #expect { try ProjectTemplate.decode(Data(json.utf8)) } throws: { "\($0)".contains(fragment) }
    }

    @Test func absolutePathOnlyForALinkModeLibraryAndMissingLinkIsAnIssue() async throws {
        let link = Self.sample.replacingOccurrences(of: "{\"path\":\"Library/Parts.DbLib\"}", with: "{\"path\":\"/nowhere/Parts.SchLib\",\"mode\":\"link\"}")
        let template = try ProjectTemplate.decode(Data(link.utf8))
        #expect(template.entries.first?.path == "/nowhere/Parts.SchLib")
        let issues = await template.check(in: try folder())
        #expect(issues.contains { $0.severity == .error && $0.message.contains("Missing linked file") })
        refuses(link.replacingOccurrences(of: "\"link\"", with: "\"copy\""), "must be relative")
        refuses(Self.sample.replacingOccurrences(of: "Library/Parts.DbLib", with: "/abs/Parts.SchLib"), "must be relative")
        refuses(link.replacingOccurrences(of: "Stackups/4-layer.stackup", with: "/nowhere/Parts.SchLib"), "must be relative")
        refuses(link.replacingOccurrences(of: "\"role\":\"root\"", with: "\"role\":\"root\",\"content\":\"/nowhere/Parts.SchLib\""), "must be relative")
    }

    @Test func decodesSchemaAndRefusesBadFormatVersionAndPaths() throws {
        let template = try ProjectTemplate.decode(Data(Self.sample.utf8))
        #expect(template.schematic.sheetSize == .a4 && template.schematic.sheets == [.init(name: "Top", role: .root)])
        #expect(template.entries.map(\.category) == [.library, .stackups, .boards, .rules, .outputs])
        #expect(template.stackups.first?.isDefault == true && template.rules.first?.isDefault == nil)
        #expect(try ProjectTemplate.decode(template.encoded()) == template)
        refuses(Self.sample.replacingOccurrences(of: "swiftium-project-template", with: "other"), "Not a Swiftium project template")
        refuses(Self.sample.replacingOccurrences(of: "\"version\":1", with: "\"version\":3"), "newer")
        for bad in ["../Escape.RUL", "/abs/Base.RUL", "Rules\\\\Base.RUL", "Rules/../../x.RUL", "Rules//Base.RUL", "./Base.RUL"] {
            refuses(Self.sample.replacingOccurrences(of: "Rules/Base.RUL", with: bad), "must be relative")
        }
    }

    @Test func v1LoadsAndV2RoundTripsNewKeysAndKeepsUnknownKind() throws {
        let v1 = try ProjectTemplate.decode(Data(Self.sample.utf8))
        #expect(v1.schematic.titleBlock == nil && v1.schematic.sheets[0].kind == nil && v1.library.links.allSatisfy { $0.mode == nil })
        #expect(!String(decoding: try v1.encoded(), as: UTF8.self).contains("null"))
        var v2 = v1
        v2.version = 2
        v2.schematic.sheets[0].kind = "top"
        v2.schematic.sheets.append(.init(name: "Odd", role: .function, kind: "future-kind", size: .a3, content: "Sheets/Odd.SchDoc"))
        v2.schematic.titleBlock = .init(company: "ACME", logo: "Templates/logo.png", fields: ["Title", "Rev"])
        v2.library.links = [.init(path: "Library/A.SchLib", mode: .copy)]
        v2.rules[0].fab = "JLC"; v2.rules[0].profile = "4-layer"
        let back = try ProjectTemplate.decode(v2.encoded())
        #expect(back == v2 && back.schematic.sheets[1].kind == "future-kind" && back.schematic.titleBlock?.generator == "swiftium-title-block")
        #expect(back.schematic.sheets.compactMap(\.content) == ["Sheets/Odd.SchDoc"])
    }

    @Test func unitIsAbsentByDefaultRoundTripsKeepsUnknownKeysAndIsRefusedOnABuiltIn() throws {
        let v1 = try ProjectTemplate.decode(Data(Self.sample.utf8))
        let encoded = String(decoding: try v1.encoded(), as: UTF8.self)
        #expect(v1.unit == nil && !encoded.contains("\"unit\""))
        var mil = v1; mil.unit = .mil
        #expect(try ProjectTemplate.decode(mil.encoded()).unit == .mil)
        refuses(Self.sample.replacingOccurrences(of: "\"revision\":1,", with: "\"revision\":1,\"unit\":\"inch\","), "Malformed")
        // The edit goes through the raw manifest: a key this version does not model stays.
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "U.PrjTpl"), manifest = url.appending(path: ProjectTemplate.manifestName)
        try ProjectTemplate.writeStarter(to: url)
        func edit(_ change: (inout [String: Any]) -> Void) throws {
            var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
            change(&object)
            try JSONSerialization.data(withJSONObject: object).write(to: manifest)
        }
        try edit { $0["futureTop"] = "keep" }
        try ProjectTemplate.setUnit(.mil, in: url)
        #expect(try ProjectTemplate.load(from: url).unit == .mil)
        try ProjectTemplate.setUnit(.mm, in: url)
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        #expect(object["unit"] as? String == "mm" && object["futureTop"] as? String == "keep")
        try edit { $0["builtIn"] = ["name": "empty", "revision": 1] }
        #expect { try ProjectTemplate.setUnit(.mil, in: url) } throws: { "\($0)".contains("Built-in template") }
        #expect(try ProjectTemplate.load(from: url).unit == .mm)
    }

    @Test func checkReportsMissingFilesDefaultsSheetsAndUncheckedDatabase() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appending(path: "T.PrjTpl")
        for path in ["Stackups/4-layer.stackup", "Boards/80x60.PcbDoc", "Outputs/Fabrication.OutJob", "Library/Parts.DbLib"] {
            let url = dir.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((path.hasSuffix("DbLib") ? "[OutputDatabaseLinkFile]\nVersion=1.1\n[DatabaseLinks]\n" : "x").utf8).write(to: url)
        }
        // A symlink to a file outside the folder is refused like an escaping path.
        try Data("x".utf8).write(to: root.appending(path: "Outside.RUL"))
        try FileManager.default.createDirectory(at: dir.appending(path: "Rules"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dir.appending(path: "Rules/Base.RUL"), withDestinationURL: root.appending(path: "Outside.RUL"))
        var json = Self.sample.replacingOccurrences(of: "\"Boards/80x60.PcbDoc\",\"include\":true,\"default\":true}",
                                                     with: "\"Boards/80x60.PcbDoc\",\"include\":true,\"default\":true},{\"path\":\"Boards/Missing.PcbDoc\",\"include\":false,\"default\":true}")
        json = json.replacingOccurrences(of: "{\"name\":\"Top\",\"role\":\"root\",\"template\":null}", with: "{\"name\":\"Top\",\"role\":\"power\"},{\"name\":\"top\",\"role\":\"root\"}")
        try Data(json.utf8).write(to: dir.appending(path: "template.json"))
        let issues = await ProjectTemplate.check(folder: dir)
        let messages = issues.filter { $0.severity == .error }.map(\.message)
        #expect(messages.contains("Missing: Boards/Missing.PcbDoc"))
        #expect(messages.contains("Resolves outside the template folder: Rules/Base.RUL"))
        #expect(messages.contains("More than one default board"))
        #expect(messages.contains("Default board is not included: Boards/Missing.PcbDoc"))
        #expect(messages.contains("Duplicate sheet name: top"))
        #expect(messages.contains("The root sheet must be exactly the first default sheet"))
        #expect(messages.count == 6, "\(messages)")
        #expect(issues.contains { $0.path == "Library/Parts.DbLib" && $0.severity == .info && $0.message.contains("connection not checked") })
        #expect(await ProjectTemplate.check(folder: root).first?.severity == .error)
    }

    @Test func starterWritesReloadsAndDuplicateRefusesExistingDestination() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let starter = root.appending(path: "Starter.PrjTpl"), copy = root.appending(path: "Mine.PrjTpl")
        try ProjectTemplate.writeStarter(to: starter)
        #expect(try ProjectTemplate.load(from: starter) == ProjectTemplate.starter())
        #expect(await ProjectTemplate.check(folder: starter).isEmpty)
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.writeStarter(to: starter) }
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.writeStarter(to: root.appending(path: "NoExtension")) }
        try Data("keep".utf8).write(to: starter.appending(path: "Notes.txt"))
        try ProjectTemplate.duplicate(from: starter, to: copy)
        #expect(try ProjectTemplate.load(from: copy).name == "Mine")
        #expect(try Data(contentsOf: copy.appending(path: "Notes.txt")) == Data("keep".utf8))
        #expect(try ProjectTemplate.load(from: starter).name == "Starter")
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.duplicate(from: starter, to: copy) }
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.duplicate(from: starter, to: starter.appending(path: "Inner.PrjTpl")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["Mine.PrjTpl", "Starter.PrjTpl"])
    }
    @Test func duplicateKeepsUnknownKeysAndChangesOnlyTheName() throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Source.PrjTpl"), copy = root.appending(path: "Copy.PrjTpl")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let json = Self.sample.replacingOccurrences(of: "\"revision\":1,", with: "\"revision\":1,\"futureTop\":{\"a\":[1,2]},")
            .replacingOccurrences(of: "\"sheetSize\":\"A4\",", with: "\"sheetSize\":\"A4\",\"futureNested\":\"keep\",")
        try Data(json.utf8).write(to: source.appending(path: "template.json"))
        try ProjectTemplate.duplicate(from: source, to: copy)
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: copy.appending(path: "template.json"))) as? [String: Any])
        #expect(object["name"] as? String == "Copy")
        #expect((object["futureTop"] as? [String: Any])?["a"] as? [Int] == [1, 2])
        #expect((object["schematic"] as? [String: Any])?["futureNested"] as? String == "keep")
        var expected = try ProjectTemplate.load(from: source); expected.name = "Copy"
        #expect(try ProjectTemplate.load(from: copy) == expected)
    }
}
