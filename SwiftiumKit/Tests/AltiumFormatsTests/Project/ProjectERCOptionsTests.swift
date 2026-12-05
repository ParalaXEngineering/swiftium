import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

@Suite struct ProjectERCOptionsTests {
    @Test func namedDefaultsMatchNativeKeysAndWriterPreservesOtherLevels() throws {
        let file = Corpus.root.appending(path: "einsy-rambo/design/Einsy_Rambo.PrjPcb")
        guard FileManager.default.isReadableFile(atPath: file.path) else { try Test.cancel("Native ERC defaults unavailable") }
        let source = try ProjectDocument(contentsOf: file)
        for rule in ProjectERCOptions.violations {
            // Type59: the corpus file stores 0; the reader default is Warning (owner decision 2026-11-19), a stored key keeps its value.
            // Type152: this 120-key section predates it (Altium appends Type123..Type165 only on save), so the key is absent.
            #expect(source.ercOptions.levels[rule.key] == (rule.key == "Type59" ? 0 : rule.key == "Type152" ? nil : rule.defaultLevel), "\(rule.key): \(rule.name)")
            #expect(ProjectERCOptions().level(for: rule.name) == rule.defaultLevel)
        }
        for level in [0, 3] {
            var options = source.ercOptions, expected = try #require(String(data: source.originalData, encoding: .windowsCP1252))
            let newline = expected.contains("\r\n") ? "\r\n" : "\n"
            let start = try #require(expected.range(of: "[Electrical Rules Check]"))
            let range = start.lowerBound..<(expected[start.upperBound...].firstIndex(of: "[") ?? expected.endIndex)
            var section = String(expected[range])
            for key in ["Type32", "Type57", "Type58", "Type59", "Type90"] {
                let old = try #require(options.levels[key]); options.levels[key] = level
                section = section.replacingOccurrences(of: "\n\(key)=\(old)\(newline)", with: "\n\(key)=\(level)\(newline)")
            }
            expected.replaceSubrange(range, with: section)
            let changed = try source.replacingERCOptions(options)
            #expect(changed.originalData == expected.data(using: .windowsCP1252))
            #expect(try ProjectDocument(data: changed.originalData).ercOptions == options)
            #expect(try changed.replacingERCOptions(source.ercOptions).originalData == source.originalData)
        }
        let bytes = Data("[Design]\r\n\r\n[Electrical Rules Check]\r\nType14=1\r\nFuture=42\r\n\r\n".utf8)
        let original = try ProjectDocument(data: bytes)
        var options = original.ercOptions; options.levels["Type14"] = 3
        let changed = try original.replacingERCOptions(options)
        #expect(changed.originalData == Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "Type14=1", with: "Type14=3").utf8))
        #expect(try ProjectDocument(data: changed.originalData).ercOptions.level(for: "Nets with multiple names") == 3)
        #expect(try changed.replacingERCOptions(original.ercOptions).originalData == bytes)
    }
    @Test func preservingWriterChangesOnlyTheRequestedNativeValues() throws {
        let bytes = try #require("[Design]\r\nName=café\r\n\r\n[Electrical Rules Check]\r\n; comment\r\nType1=1\r\nFuture=42\r\n\r\n[ERC Connection Matrix]\r\n".data(using: .windowsCP1252))
            + Data(ProjectERCOptions.defaultMatrix.enumerated().map { "L\($0 + 1)=\($1)\r\n" }.joined().utf8) + Data("FutureRow=opaque\r\n\r\n[Tail]\r\nX=keep\r\n".utf8)
        let source = try ProjectDocument(data: bytes)
        var options = source.ercOptions; options.levels["Type1"] = 2
        var cells = Array(options.matrix[2]); cells[2] = "F"; options.matrix[2] = String(cells)
        let result = try source.replacingERCOptions(options)
        let text = try #require(String(data: bytes, encoding: .windowsCP1252))
        let expected = try #require(text.replacingOccurrences(of: "Type1=1", with: "Type1=2")
            .replacingOccurrences(of: "L3=" + source.ercOptions.matrix[2], with: "L3=" + options.matrix[2]).data(using: .windowsCP1252))
        #expect(result.originalData == expected)
        #expect(try ProjectDocument(data: result.originalData).ercOptions == options)
        #expect(try result.replacingERCOptions(options).originalData == result.originalData)
    }
    @Test func newOptionsWriteCompleteMatrixAndRefuseInvalidOrUnmappedKeys() throws {
        let source = try ProjectDocument.newProject()
        var options = source.ercOptions; options.levels["Type1"] = 2
        var row = Array(options.matrix[0]); row[0] = "E"; options.matrix[0] = String(row)
        let result = try source.replacingERCOptions(options)
        #expect(result.sections.first { $0.name == "ERC Connection Matrix" }?.entries.count == 17)
        let reread = try ProjectDocument(data: result.originalData).ercOptions
        #expect(reread.matrix == options.matrix && reread.levels["Type1"] == 2 && reread.levels.count == 165)
        options.levels["Nets with multiple names"] = 2
        #expect(throws: (any Error).self) { try source.replacingERCOptions(options) }
        options.levels.removeValue(forKey: "Nets with multiple names"); options.matrix[0] = "bad"
        #expect(throws: (any Error).self) { try source.replacingERCOptions(options) }
        let duplicate = try ProjectDocument(data: Data("[Design]\n[Electrical Rules Check]\nType1=1\nType1=1\n".utf8))
        var changed = duplicate.ercOptions; changed.levels["Type1"] = 2
        #expect(throws: (any Error).self) { try duplicate.replacingERCOptions(changed) }
    }
    @Test func creatingTheLevelsSectionWritesAltiumsFullBlock() throws {
        // Altium 26.1.1 refused a one-key section ("Index was outside the bounds of the array"); its own save of a project without
        // the section writes these 165 keys in this order.
        let source = try ProjectDocument.newProject()
        var options = source.ercOptions; options.levels["Type14"] = 3
        let section = try #require(try source.replacingERCOptions(options).sections.first { $0.name == "Electrical Rules Check" })
        let keys = section.entries.map(\.key)
        #expect(keys.count == 165)
        #expect(keys[0] == "Type1" && keys[118] == "Type119" && keys[119] == "MultiChannelAlternate" && keys[120] == "AlternateItemFail" && keys[121] == "Type122" && keys[164] == "Type165")
        #expect(section.value("Type14") == "3" && section.value("Type3") == "2" && section.value("Type66") == "3" && section.value("MultiChannelAlternate") == "0" && section.value("AlternateItemFail") == "3")
        // Untouched keys with a reader default keep it, not the AD 26.1.1 value: Type59 (AD 2; owner chose Warning 1); Type33 stays the AD 0.
        #expect(section.value("Type33") == "0" && section.value("Type100") == "2" && section.value("Type59") == "1" && section.value("Type152") == "1")
    }
    @Test func sheetNamesClashAndHarnessEntryReadTheirErrorReportingKeys() throws {
        let stored = try ProjectDocument(data: Data("[Design]\n[Electrical Rules Check]\nType100=1\nType152=3\n".utf8)).ercOptions
        #expect(stored.level(for: "Sheet Names Clash") == 1 && stored.level(for: "Unconnected Harness Entry") == 3)
        let absent = try ProjectDocument(data: Data("[Design]\n[Electrical Rules Check]\nType33=0\n".utf8)).ercOptions
        #expect(absent.level(for: "Sheet Names Clash") == 2 && absent.level(for: "Unconnected Harness Entry") == 1)
    }
    @Test func drivingSourceAndModelChecksReadAndWriteTheirNativeKeys() throws {
        let absent = try ProjectDocument.newProject().ercOptions
        #expect(absent.level(for: "Nets with no driving source") == 1 && absent.level(for: "Nets containing floating input pins") == 2 && absent.level(for: "Missing Component Models") == 1)
        let bytes = Data("[Design]\r\n\r\n[Electrical Rules Check]\r\nType10=1\r\nType11=2\r\nType43=1\r\nFuture=42\r\n\r\n".utf8)
        let source = try ProjectDocument(data: bytes)
        var options = source.ercOptions; options.levels["Type10"] = 0; options.levels["Type11"] = 1; options.levels["Type43"] = 3
        let changed = try source.replacingERCOptions(options)
        #expect(changed.originalData == Data("[Design]\r\n\r\n[Electrical Rules Check]\r\nType10=0\r\nType11=1\r\nType43=3\r\nFuture=42\r\n\r\n".utf8))
        let reread = try ProjectDocument(data: changed.originalData).ercOptions
        #expect(reread.level(for: "Nets with no driving source") == 0 && reread.level(for: "Nets containing floating input pins") == 1 && reread.level(for: "Missing Component Models") == 3)
        #expect(try changed.replacingERCOptions(source.ercOptions).originalData == bytes)
    }
    @Test func absentType59IsWarningAndStoredZeroStaysOff() throws {
        let source = try ProjectDocument.newProject()
        #expect(source.ercOptions.level(for: "Nets with only one pin") == 1)
        var options = source.ercOptions; options.levels["Type59"] = 0
        let saved = try source.replacingERCOptions(options).ercOptions
        #expect(saved.level(for: "Nets with only one pin") == 0)
    }
    @Test func corpusMatrixAndLevelEditsRestoreNativeBytes() throws {
        let file = Corpus.root.appending(path: "urukul/design/PCB/Urukul.PrjPCB")
        guard FileManager.default.isReadableFile(atPath: file.path) else { try Test.cancel("Urukul project unavailable") }
        let defaultProject = Corpus.root.appending(path: "einsy-rambo/design/Einsy_Rambo.PrjPcb")
        if FileManager.default.isReadableFile(atPath: defaultProject.path) { #expect(try ProjectDocument(contentsOf: defaultProject).ercOptions.matrix == ProjectERCOptions.defaultMatrix) }
        let bytes = try Data(contentsOf: file), source = try ProjectDocument(data: bytes)
        let key = try #require(source.ercOptions.levels.keys.sorted().first { $0.hasPrefix("Type") })
        var edited = source.ercOptions; edited.levels[key] = (edited.levels[key]! + 1) % 4
        var row = Array(edited.matrix[0]); row[0] = "F"; edited.matrix[0] = String(row)
        let changed = try source.replacingERCOptions(edited)
        #expect(try ProjectDocument(data: changed.originalData).ercOptions == edited)
        #expect(try changed.replacingERCOptions(source.ercOptions).originalData == bytes)
        #expect(try Data(contentsOf: file) == bytes)
    }
    @Test func connectionLevelReadsWorseOfPair() {
        var options = ProjectERCOptions()
        options.matrix = ProjectERCOptions.defaultMatrix
        var row = Array(options.matrix[2]); row[3] = "W"; options.matrix[2] = String(row)
        var other = Array(options.matrix[3]); other[2] = "F"; options.matrix[3] = String(other)
        #expect(options.connectionLevel(row: 2, column: 3) == "F" && options.connectionLevel(row: 3, column: 2) == "F")
        let before = options.matrix
        let wrote = options.setConnectionLevel("E", row: 4, column: 5)
        #expect(wrote)
        #expect(options.connectionLevel(row: 5, column: 4) == "E" && Array(options.matrix[4])[5] == "E" && Array(options.matrix[5])[4] == "E")
        #expect(options.matrix.indices.filter { options.matrix[$0] != before[$0] } == [4, 5])
        options.matrix = ["N"]
        #expect(options.connectionLevel(row: 0, column: 0) == "N")
    }
}
