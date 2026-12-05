import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct ProjectTemplateStackupTests {
    static let a = "Stackups/A.stackup", b = "Stackups/B.stackup"
    static let manifest = """
    {"format":"swiftium-project-template","version":1,"name":"T","revision":1,"description":"","x-owner":"keep",
     "schematic":{"sheetTemplate":null,"sheetSize":"A4","sheets":[{"name":"Top","role":"root"}],"x-nested":{"k":1}},
     "library":{"links":[],"createLocalLibrary":true},
     "stackups":[{"path":"\(a)","include":true,"default":true,"x-note":"keep"},{"path":"\(b)","include":true}],
     "boards":[],"vias":null,"rules":[],"outputs":[]}
    """

    /// A template folder listing A (default, starter 2-layer) and B (starter 4-layer), with unknown keys at three levels.
    func template() async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/T.PrjTpl")
        try FileManager.default.createDirectory(at: url.appending(path: "Stackups"), withIntermediateDirectories: true)
        try Data(Self.manifest.utf8).write(to: url.appending(path: ProjectTemplate.manifestName))
        let starters = try StackupFile.starterProfiles()
        try await StackupFile.write(starters[0].file, to: url.appending(path: Self.a))
        try await StackupFile.write(starters[1].file, to: url.appending(path: Self.b))
        return url
    }
    func remove(_ url: URL) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    func raw(_ url: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))) as? [String: Any])
    }
    func manifestBytes(_ url: URL) throws -> Data { try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName)) }
    func stackups(_ url: URL) throws -> [ProjectTemplate.Resource] { try ProjectTemplate.load(from: url).stackups }

    @Test func includeExcludeRoundTripKeepsUnknownKeys() async throws {
        let url = try await template(); defer { remove(url) }
        try ProjectTemplate.setStackupIncluded(Self.b, false, in: url)
        #expect(try stackups(url).map(\.include) == [true, false])
        try ProjectTemplate.setStackupIncluded(Self.b, true, in: url)
        #expect(try stackups(url).map(\.include) == [true, true])
        // Excluding the default also clears it.
        try ProjectTemplate.setStackupIncluded(Self.a, false, in: url)
        #expect(try stackups(url) == [.init(path: Self.a, include: false), .init(path: Self.b)])
        let object = try raw(url), entry = try #require((object["stackups"] as? [[String: Any]])?.first)
        #expect(object["x-owner"] as? String == "keep" && ((object["schematic"] as? [String: Any])?["x-nested"] as? [String: Int]) == ["k": 1])
        #expect(entry["x-note"] as? String == "keep" && entry["default"] == nil)
        #expect(await ProjectTemplate.check(folder: url).filter { $0.severity == .error }.isEmpty)
        let before = try manifestBytes(url)
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.setStackupIncluded("Stackups/C.stackup", true, in: url) }
        #expect(try manifestBytes(url) == before)
    }

    @Test func defaultSetClearAndRefusals() async throws {
        let url = try await template(); defer { remove(url) }
        try ProjectTemplate.setDefaultStackup(Self.b, in: url)
        #expect(try stackups(url).map(\.isDefault) == [nil, true])
        #expect(try raw(url)["x-owner"] as? String == "keep")
        try ProjectTemplate.setDefaultStackup(nil, in: url)
        #expect(try stackups(url).map(\.isDefault) == [nil, nil])
        try ProjectTemplate.setStackupIncluded(Self.a, false, in: url)
        let before = try manifestBytes(url)
        #expect { try ProjectTemplate.setDefaultStackup(Self.a, in: url) } throws: { "\($0)".contains("Include") }
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.setDefaultStackup("Stackups/C.stackup", in: url) }
        #expect(try manifestBytes(url) == before)
    }

    @Test func aManifestChangedBeforeTheWriteIsNotReplaced() async throws {
        let url = try await template(); defer { remove(url) }
        let concurrent = Data(Self.manifest.replacingOccurrences(of: "\"name\":\"T\"", with: "\"name\":\"Other\"").utf8)
        let manifest = url.appending(path: ProjectTemplate.manifestName)
        #expect {
            try SafeWrite.$checkpoint.withValue({ step, target in
                if step == .replace, target.lastPathComponent == ProjectTemplate.manifestName { try concurrent.write(to: manifest) }
            }) { try ProjectTemplate.setStackupIncluded(Self.b, false, in: url) }
        } throws: { "\($0)".contains("changed on disk") }
        #expect(try manifestBytes(url) == concurrent)
    }

    @Test func addsEachStarterAndACopy() async throws {
        let url = try await template(); defer { remove(url) }
        let starters = try StackupFile.starterProfiles()
        for (name, file) in starters {
            let path = try await ProjectTemplate.addStackup(.starter(name), named: "New \(name)", to: url)
            #expect(path == "Stackups/New \(name).stackup")
            #expect(try Data(contentsOf: url.appending(path: path)) == file.text.data)
        }
        let copy = try await ProjectTemplate.addStackup(.copy(Self.b), named: "B copy", to: url)
        #expect(try Data(contentsOf: url.appending(path: copy)) == Data(contentsOf: url.appending(path: Self.b)))
        #expect(try stackups(url).map(\.path) == [Self.a, Self.b] + starters.map { "Stackups/New \($0.name).stackup" } + [copy])
        #expect(try stackups(url).dropFirst(2).allSatisfy { $0.include && $0.isDefault == nil })
        #expect(try (raw(url)["stackups"] as? [[String: Any]])?.first?["x-note"] as? String == "keep")
        #expect(await ProjectTemplate.check(folder: url).filter { $0.severity == .error }.isEmpty)
    }

    @Test func addCreatesTheStackupsFolderAndTakesAGeneratedBoardsStack() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let url = parent.appending(path: "S.PrjTpl"), board = parent.appending(path: "Board.PcbDoc")
        try ProjectTemplate.writeStarter(to: url)
        try StackFixture().data.write(to: board)
        let path = try await ProjectTemplate.addStackup(.pcbDoc(board), named: "Board", to: url)
        #expect(try StackupFile.read(url.appending(path: path)).stack.copperLayerCount == 4)
        #expect(try stackups(url) == [.init(path: path)])
    }

    @Test func addRefusalsLeaveTheTemplateUnchanged() async throws {
        let url = try await template(); defer { remove(url) }
        let before = try manifestBytes(url)
        func refused(_ source: ProjectTemplate.StackupSource, _ name: String, _ fragment: String) async {
            await #expect { try await ProjectTemplate.addStackup(source, named: name, to: url) } throws: { "\($0)".contains(fragment) }
        }
        await refused(.starter("2-layer"), "a", "already lists")
        for bad in ["", " x", "x ", ".hidden", "a/b", "a\\b", "a:b", "CON", "x\n"] { await refused(.starter("2-layer"), bad, "Windows-compatible") }
        await refused(.starter("8-layer"), "X", "Unknown starter")
        await refused(.copy("Stackups/Missing.stackup"), "X", "Not a stackup")
        // A file on disk the manifest does not list is never replaced.
        let stray = url.appending(path: "Stackups/Stray.stackup")
        try Data("|STACKUPVERSION=1|".utf8).write(to: stray)
        await refused(.starter("2-layer"), "Stray", "already exists")
        #expect(try Data(contentsOf: stray) == Data("|STACKUPVERSION=1|".utf8))
        await #expect(throws: (any Error).self) { try await ProjectTemplate.addStackup(.pcbDoc(url.appending(path: Self.a)), named: "X", to: url) }
        #expect(try manifestBytes(url) == before)
        #expect(!FileManager.default.fileExists(atPath: url.appending(path: "Stackups/X.stackup").path))
        try Data("{}".utf8).write(to: url.appending(path: ProjectTemplate.manifestName))
        await refused(.starter("2-layer"), "Y", "Not a Swiftium project template")
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.setDefaultStackup(nil, in: url) }
    }

    @Test func aManifestChangedDuringTheAddIsRefusedAndTheNewFileRemoved() async throws {
        let url = try await template(); defer { remove(url) }
        // Valid, and still not listing Six: only the bytes differ from the manifest read when the add started.
        let concurrent = Data(Self.manifest.replacingOccurrences(of: "\"name\":\"T\"", with: "\"name\":\"Other\"").utf8)
        let manifest = url.appending(path: ProjectTemplate.manifestName)
        await #expect {
            try await SafeWrite.$checkpoint.withValue({ step, target in
                if step == .replace, target.pathExtension == "stackup" { try concurrent.write(to: manifest) }
            }) { try await ProjectTemplate.addStackup(.starter("6-layer"), named: "Six", to: url) }
        } throws: { "\($0)".contains("changed on disk") }
        #expect(try manifestBytes(url) == concurrent)
        #expect(!FileManager.default.fileExists(atPath: url.appending(path: "Stackups/Six.stackup").path))
    }

    @Test func spansReadAsDrillPairs() throws {
        var text = try #require(StackupFile.starterProfiles().first { $0.name == "4-layer" }).file.text
        #expect(StackupFile(text: text).drillPairs == ["TOP - BOTTOM"])
        let guid = Dictionary(uniqueKeysWithValues: text.stack.layers.compactMap { l in l.guid.map { (l.name, $0) } })
        // The thru span's row prefix, `VIASPAN_V8_{substack}_`.
        let via = try #require(text.entries.first { $0.key.hasPrefix("VIASPAN_V8_") && $0.key.hasSuffix("_0ID") }?.key.dropLast(3)), drill = "DRILLPAIR" + via.dropFirst("VIASPAN".count)
        func span(_ p: String, _ type: String, _ first: String?, _ last: String?) -> [StackupText.Entry] {
            [.init(key: "\(p)NAME", value: "S"), .init(key: "\(p)TYPE", value: type),
             .init(key: "\(p)FIRSTLAYERID", value: first), .init(key: "\(p)LASTLAYERID", value: last)]
        }
        text.entries += span("\(via)1", "1", guid["Top Layer"], guid["GND"]) + span("\(via)2", "2", guid["GND"], "{00000000-0000-0000-0000-00000000DEAD}")
            + span("\(drill)0", "0", guid["Bottom Layer"], guid["PWR"])
        let file = StackupFile(text: text)
        #expect(file.spanKinds == ["Thru", "Blind", "Buried", "Back drill"])
        #expect(file.drillPairs == ["TOP - BOTTOM", "TOP - MID1", "MID1 - {00000000-0000-0000-0000-00000000DEAD}", "BOTTOM - MID2"])
    }

    @Test func aFailedManifestWriteRemovesTheNewFile() async throws {
        let url = try await template(); defer { remove(url) }
        let before = try manifestBytes(url)
        await #expect(throws: CocoaError.self) {
            try await SafeWrite.$checkpoint.withValue({ step, target in
                if step == .replace, target.lastPathComponent == ProjectTemplate.manifestName { throw CocoaError(.fileWriteUnknown) }
            }) { try await ProjectTemplate.addStackup(.starter("6-layer"), named: "Six", to: url) }
        }
        #expect(!FileManager.default.fileExists(atPath: url.appending(path: "Stackups/Six.stackup").path))
        #expect(try manifestBytes(url) == before)
    }
}
