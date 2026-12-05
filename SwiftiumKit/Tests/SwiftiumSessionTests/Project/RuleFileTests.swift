import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct RuleFileTests {
    /// In the package (no `/var` symlink): recovery snapshots name their file by its locator, as PcbEditingTests do.
    private func folder() throws -> URL {
        let url = Corpus.package.appending(path: ".build/rule-file-tests/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static func line(_ kind: String, _ name: String, priority: Int, id: String, scope: String = "All", _ extra: String = "") -> String {
        "|SELECTION=FALSE|RULEKIND=\(kind)|NETSCOPE=DifferentNets|LAYERKIND=SameLayer|SCOPE1EXPRESSION=\(scope)|SCOPE2EXPRESSION=All"
            + "|NAME=\(name)|ENABLED=TRUE|PRIORITY=\(priority)|COMMENT=|UNIQUEID=\(id)|DEFINEDBYLOGICALDOCUMENT=FALSE" + extra
    }
    static let gap = "|GAP=12mil|GENERICCLEARANCE=12mil|IGNOREPADTOPADCLEARANCEINFOOTPRINT=FALSE|OBJECTCLEARANCES="
    static let width = "|MINLIMIT=6mil|MAXLIMIT=30mil|PREFEREDWIDTH=12mil"
    static func file(_ lines: [String]) throws -> RuleFile { try RuleFile(data: Data(lines.map { $0 + "\r\n" }.joined().utf8)) }

    @Test func exportOfABoardReadsBackItsRecords() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let board = dir.appending(path: "Board.PcbDoc"), out = dir.appending(path: "Board.RUL")
        try Data(RuleEditorBoard.bytes).write(to: board)
        let exported = try await RuleFile.export(fromPcbDoc: board)
        try await RuleFile.write(exported, to: out)
        let read = try RuleFile.read(out), source = try await PcbDocument(contentsOf: board).board.rules
        #expect(read.rules.rules == source.rules && read.records.count == 5)
        #expect(try Data(contentsOf: out) == exported.data)
        // An ASCII PcbDoc is not a compound file.
        let ascii = dir.appending(path: "Ascii.PcbDoc")
        try Data("|RECORD=Board|KIND=Protel_Advanced_PCB\r\n".utf8).write(to: ascii)
        await #expect(throws: CommandError.self) { try await RuleFile.export(fromPcbDoc: ascii) }
    }

    @Test func writeReplacesOnlyTheUnchangedFileItRead() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "Rules.RUL"), other = dir.appending(path: "Other.rul")
        let file = try Self.file([Self.line("Clearance", "Clearance", priority: 1, id: "AAAAAAAA", Self.gap)])
        try await RuleFile.write(file, to: url)
        await #expect(throws: CommandError.self) { try await RuleFile.write(file, to: url) }
        await #expect(throws: CommandError.self) { try await RuleFile.write(file, to: dir.appending(path: "Rules.txt")) }
        let read = try RuleFile.read(url)
        try await RuleFile.write(read, to: url)
        try Data("x".utf8).write(to: other)
        await #expect(throws: CommandError.self) { try await RuleFile.write(read, to: other) }
        try (Data(contentsOf: url) + Data("\r\n".utf8)).write(to: url)
        await #expect(throws: CommandError.self) { try await RuleFile.write(read, to: url) }
    }

    @Test func mergeStatusesPrioritiesAndClasses() async throws {
        let a = try Self.file([
            Self.line("Clearance", "Clearance", priority: 2, id: "AAAAAAAA", Self.gap),
            Self.line("Clearance", "Big", priority: 1, id: "AAAAAAAB", scope: "InNetClass('Power')", Self.gap),
            Self.line("Width", "Width", priority: 1, id: "AAAAAAAC", scope: "InNetClass('Power') or InNetClass('power')", Self.width),
            Self.line("RoomDefinition", "Room", priority: 1, id: "AAAAAAAD", "|CONFINEMENTSTYLE=ConfineIn"),
            Self.line("Clearance", "clearance", priority: 3, id: "AAAAAAAE", Self.gap),
        ])
        let b = try Self.file([
            Self.line("Clearance", "CLEARANCE", priority: 1, id: "BBBBBBBA", Self.gap),
            Self.line("Clearance", "B_Clear", priority: 2, id: "BBBBBBBB", scope: "InComponentClass('Conns') and not InDifferentialPairClass('HS')", Self.gap),
            Self.line("Width", "W2", priority: 1, id: "BBBBBBBC", Self.width),
        ])
        let c = try Self.file([Self.line("Width", "Other", priority: 1, id: "CCCCCCCC", scope: "InNetClass('Gone')", Self.width)])
        let merge = try RuleMerge([.init(name: "A", file: a), .init(name: "B", file: b), .init(name: "C", file: c, enabled: false)])
        #expect(merge.rows.map { "\($0.source)/\($0.rule.name)" } == ["A/Clearance", "A/Big", "A/Width", "A/Room", "A/clearance", "B/CLEARANCE", "B/B_Clear", "B/W2", "C/Other"])
        #expect(merge.rows.map(\.status) == [.used(priority: 2), .used(priority: 1), .used(priority: 1), .skippedRoom, .overridden(source: "A", rule: "Clearance"),
                                             .overridden(source: "A", rule: "Clearance"), .used(priority: 3), .used(priority: 2), .sourceDisabled])
        #expect(merge.merged.rules.rules.map(\.name) == ["Big", "Width", "Clearance", "W2", "B_Clear"])
        #expect(merge.merged.rules.rules.map(\.priority) == [1, 1, 2, 2, 3])
        // Only PRIORITY changed: the other bytes are the sources' records.
        func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
        #expect(merge.merged.records[0] == a.records[1])
        #expect(text(merge.merged.records[3]) == text(b.records[2]).replacingOccurrences(of: "|PRIORITY=1|", with: "|PRIORITY=2|"))
        typealias Class = RuleMerge.ClassName
        // Named once, ignoring case; the disabled source's class is not required.
        #expect(merge.requiredClasses == [Class(kind: .net, name: "Power"), Class(kind: .component, name: "Conns"), Class(kind: .differentialPair, name: "HS")])
        let board = try await PcbDocument(data: Data(RuleEditorBoard.bytes)).board
        #expect(merge.missingClasses(on: board) == [Class(kind: .component, name: "Conns"), Class(kind: .differentialPair, name: "HS")])
    }

    /// A source saved with its priorities out of file order: the import gives the board the same priorities the merge shows.
    @Test func importKeepsTheMergedPriorityOrder() async throws {
        let file = try Self.file([Self.line("Width", "B", priority: 2, id: "BBBBBBBB", Self.width), Self.line("Width", "A", priority: 1, id: "AAAAAAAA", Self.width)])
        let merge = try RuleMerge([.init(name: "S", file: file)])
        #expect(merge.merged.rules.rules.map(\.name) == ["A", "B"] && merge.merged.rules.rules.map(\.priority) == [1, 2])
        let board = try await PcbDocument(data: Data(RuleEditorBoard.bytes))
        let imported = try board.applying([merge.importEdit(onto: board.board, replace: true)]).board.rules.rules
        #expect(imported.first { $0.name == "A" }?.priority == 1 && imported.first { $0.name == "B" }?.priority == 2)
    }

    @Test func readAndWriteKeepTheBytesRead() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = Self.line("Clearance", "Clearance", priority: 1, id: "AAAAAAAA", Self.gap), w = Self.line("Width", "Width", priority: 1, id: "BBBBBBBB", Self.width)
        for (i, text) in ["\(a)\n\n\(w)\n", "\(a)\r\n\r\n\(w)", "\(a)\n\(w)\n\n"].enumerated() {
            let url = dir.appending(path: "In\(i).RUL"), out = dir.appending(path: "Out\(i).RUL")
            try Data(text.utf8).write(to: url)
            let read = try RuleFile.read(url)
            try await RuleFile.write(read, to: out)
            #expect(try Data(contentsOf: out) == Data(text.utf8))
            #expect(read.data == Data(text.utf8))
        }
    }

    @Test func importMergesOrReplacesAsOneUndoableTransaction() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "Board.PcbDoc"), original = Data(RuleEditorBoard.bytes)
        try original.write(to: url)
        let project = try await ProjectSession.open(document: url, store: DocumentStore())
        let editor = try await project.pcbEditor(at: url.path)
        let merge = try RuleMerge([.init(name: "Team", file: try Self.file([
            Self.line("Clearance", "Clearance", priority: 1, id: "TEAMCLRA", Self.gap),
            Self.line("Width", "Width_Signal", priority: 1, id: "TEAMWIDA", Self.width),
        ]))])
        func names(_ board: Board, _ kind: String) -> [String] {
            board.rules.rules.filter { $0.kind == kind }.sorted { $0.priority! < $1.priority! }.map(\.name)
        }
        try await editor.importRules(merge, replace: false)
        var board = await editor.board()
        #expect(names(board, "Clearance") == ["Clearance", "Clearance_HV", "USB_Power_Clearance"])
        #expect(names(board, "Width") == ["Width_Signal", "Width_Power", "Width"])
        #expect(board.rules.rules.first { $0.name == "Clearance" }?.native.first { $0.key == "GAP" }?.value == "12mil")
        _ = try await editor.undo()
        let copy = dir.appending(path: "Undone.PcbDoc")
        try await editor.save(to: copy)
        #expect(try Data(contentsOf: copy) == original)

        try await editor.importRules(merge, replace: true)
        board = await editor.board()
        #expect(board.rules.rules.map(\.name) == ["Clearance", "Width_Signal"])
        try await editor.save()
        #expect(try await PcbDocument(contentsOf: url).board.rules == board.rules)
        _ = try await editor.undo()
        try await editor.save()
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func generatedBoardImportsRuleFiles() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let first = try Self.file([Self.line("Clearance", "Clearance", priority: 1, id: "FIRSTCLR", Self.gap),
                                   Self.line("Width", "Width_Power", priority: 1, id: "FIRSTWID", scope: "InNetClass('Power')", Self.width)])
        let second = try Self.file([Self.line("Clearance", "clearance", priority: 1, id: "SECONDCL", Self.gap),
                                    Self.line("Width", "Width_Wide", priority: 1, id: "SECONDWD", Self.width)])
        let options = BoardGenerator.Options(standard: .feather, rules: [first, second])
        let data = try await BoardGenerator.data(options)
        #expect(try await BoardGenerator.data(options) == data)  // no UNIQUEID collision: reproducible
        let url = dir.appending(path: "Board.PcbDoc")
        try await BoardGenerator.write(options, to: url)
        let rules = try await PcbDocument(contentsOf: url).board.rules.rules
        #expect(rules.map(\.name) == ["Width", "HoleSize", "BoardOutlineClearance"] + PcbDocument.altiumStockRules.map(\.kind) + ["Clearance", "Width_Power", "Width_Wide"])
        #expect(rules.filter { $0.kind == "Width" }.sorted { $0.priority! < $1.priority! }.map(\.name) == ["Width_Power", "Width_Wide", "Width"])
        #expect(rules.first { $0.name == "Clearance" }?.native.first { $0.key == "UNIQUEID" }?.value == "FIRSTCLR")
    }
}
