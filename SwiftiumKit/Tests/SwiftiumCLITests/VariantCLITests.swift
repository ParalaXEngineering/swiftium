#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumSession
import SwiftiumTestSupport
import Testing

private final class VariantCLIMarker {}
@Suite struct VariantCLITests {
    @Test func alternateCommandCopiesParametersAndCurrentFootprintIntoSavedBOM() throws {
        let folder = Corpus.package.appending(path: ".build/i5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), library = folder.appending(path: "Parts.SchLib")
        try LibraryFixture.schematicAlternate().write(to: library)
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=Base|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=C1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT==Capacitance",
            "|RECORD=41|OWNERINDEX=1|NAME=Capacitance|TEXT=100uF"]).write(to: folder.appending(path: "S.SchDoc"))
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Lite").originalData.write(to: file)
        let result = try run(["variant", "alternate", file.path, "--name", "Lite", "--designator", "C1", "--uid", "\\PART0001",
            "--library", library.path, "--symbol", "Alternate", "--json"])
        try #require(result.0 == 0, "\(String(decoding: result.1, as: UTF8.self))")
        let variant = try ProjectDocument(contentsOf: file).variant(named: "Lite")
        #expect(variant.parameterVariations["C1"] == ["Comment": "=Capacitance", "Capacitance": "120uF"])
        #expect(variant.alternates["\\PART0001"]?.footprint == "B")
        let output = try run(["bom", file.path, "--variant", "Lite", "--csv", folder.appending(path: "Lite.csv").path, "--json"])
        try #require(output.0 == 0, "\(String(decoding: output.1, as: UTF8.self))")
        let bom = try JSONDecoder().decode(ProjectBOM.self, from: output.1)
        #expect(bom.lines.count == 1)
        #expect(bom.lines.first?.comment == "120uF" && bom.lines.first?.footprint == "B")
    }
    @Test func allVariantCommandsSaveNativeRowsAndRefuseBadInput() throws {
        let folder = Corpus.package.appending(path: ".build/i5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), library = folder.appending(path: "Parts.SchLib")
        try ProjectDocument.newProject().originalData.write(to: file)
        try LibraryFixture.schematic(unknown: false).write(to: library)
        func command(_ action: String, _ name: String, _ options: [String] = []) throws {
            let result = try run(["variant", action, file.path, "--name", name, "--json"] + options)
            #expect(result.0 == 0, "\(String(decoding: result.1, as: UTF8.self))")
        }
        try command("create", "Lite")
        try command("rename", "Lite", ["--to", "Reduced"])
        try command("duplicate", "Reduced", ["--to", "Copy"])
        try command("delete", "Copy")
        let identity = ["--designator", "R1_CH2", "--uid", "\\2CHANNEL1\\PART0001"]
        try command("unfit", "Reduced", identity)
        #expect(try ProjectDocument(contentsOf: file).variant(named: "Reduced").notFittedPaths == ["\\2CHANNEL1\\PART0001"])
        try command("fit", "Reduced", identity)
        #expect(try ProjectDocument(contentsOf: file).variant(named: "Reduced").notFittedPaths.isEmpty)
        try command("alternate", "Reduced", identity + ["--library", library.path, "--symbol", "Symbol"])
        #expect(try ProjectDocument(contentsOf: file).variant(named: "Reduced").alternates["\\2CHANNEL1\\PART0001"]?.designItemID == "Symbol")
        for value in ["10k", "20k"] {
            try command("param", "Reduced", ["--designator", "R1_CH2", "--parameter", "Comment", "--value", value])
            #expect(try ProjectDocument(contentsOf: file).variant(named: "Reduced").parameterVariations["R1_CH2"]?["Comment"] == value)
        }
        try command("param", "Reduced", ["--designator", "R1_CH2", "--parameter", "Comment", "--remove"])
        #expect(try ProjectDocument(contentsOf: file).variant(named: "Reduced").parameterVariations.isEmpty)
        let before = try Data(contentsOf: file)
        #expect(try run(["variant", "param", file.path, "--name", "Reduced", "--designator", "R1", "--parameter", "Comment", "--value", "bad|value"]).0 != 0)
        #expect(try Data(contentsOf: file) == before)
    }
    @Test func multipartCommandsFitUnfitAndAlternateEveryUnit() throws {
        let folder = Corpus.package.appending(path: ".build/i5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), library = folder.appending(path: "L.SchLib")
        try LibraryFixture.schematic(unknown: false).write(to: library)
        var records = ["|RECORD=31"]
        for unit in 1...2 {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=PART000\(unit)|LIBREFERENCE=DUAL|PARTCOUNT=3|CURRENTPARTID=\(unit)", "|RECORD=34|OWNERINDEX=\(owner)|TEXT=U1"]
        }
        try schematicFixture(records).write(to: folder.appending(path: "S.SchDoc"))
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Lite").originalData.write(to: file)
        for action in ["unfit", "fit", "alternate"] {
            let options = action == "alternate" ? ["--library", library.path, "--symbol", "Symbol"] : []
            let result = try run(["variant", action, file.path, "--name", "Lite", "--designator", "U1", "--uid", "\\PART0001", "--json"] + options)
            #expect(result.0 == 0, "\(String(decoding: result.1, as: UTF8.self))")
            let variant = try ProjectDocument(contentsOf: file).variant(named: "Lite")
            #expect(variant.notFittedPaths == (action == "unfit" ? ["\\PART0001", "\\PART0002"] : []))
            #expect(variant.alternates.count == (action == "alternate" ? 2 : 0))
        }
    }
    private func run(_ arguments: [String]) throws -> (Int32, Data) {
        let process = try TestProcess.run(Bundle(for: VariantCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            arguments, mergeStandardError: true)
        let data = Data(process.out.utf8)
        return (process.status, data)
    }
}
#endif
