import Foundation
import SwiftiumModel

/// A `.RUL` file of the PCB Rules and Constraints Editor's Export Rules and Import Rules (Confirmed: Altium 26.1.1
/// export). One rule per line, each line a Rules6 record's `KEY=VALUE|KEY=VALUE` text as the binary record saves it
/// without the kind prefix, propblock header, NUL and the leading `|` (Altium's Import Rules reports "invalid
/// RUL file structure" on a leading `|` and merges records); Windows-1252 bytes, CRLF. `records` hold the Rules6 form
/// with the leading `|`; a line read without it gets one. Texts are kept as read: keys, their order and spelling and
/// unknown keys are never touched, and a file read from bytes writes back exactly those bytes (LF, blank lines, no final
/// line break); a file built from records, a document or a merge is serialized with CRLF.
public struct PcbRuleFile: Sendable {
    /// The record texts in file order.
    public let records: [Data]
    /// The rules decoded from `records` (`index` is the line's record position).
    public let rules: PcbRules
    /// The bytes `init(data:)` read.
    private let original: Data?

    /// Refused: a text that is not one rule record (see `init(data:)`) or holds a line break.
    public init(records: [Data]) throws {
        for (i, text) in records.enumerated() { try Self.check(text, at: "Rule \(i + 1)") }
        self.init(checked: records)
    }

    private init(checked records: [Data], original: Data? = nil) {
        self.original = original
        self.records = records.map { Data($0) }
        rules = PcbRules(texts: self.records, offset: 0)
    }

    /// CRLF or LF lines, with or without a leading `|`; empty lines are skipped. Altium's export ends every line with a 0xB6
    /// byte before the line break and writes an empty value as one space (B1700): one trailing 0xB6 per line is dropped and a
    /// value of exactly one space reads as empty; `data` still returns the bytes read. Refused: a Gerber DRC rules summary, a Unicode byte order mark, and a line
    /// with a NUL byte, that is not `|KEY=VALUE` text, lacks `RULEKIND` or `NAME`, or has a `RECORD` key (ASCII PcbDoc lines).
    public init(data: Data) throws {
        guard ![[0xEF, 0xBB, 0xBF], [0xFF, 0xFE], [0xFE, 0xFF]].contains(where: { data.starts(with: $0) }) else {
            throw LibraryError.malformed("The rule file starts with a Unicode byte order mark; an Export Rules file is Windows-1252 text")
        }
        guard !data.starts(with: Data("DRC Rules Export File".utf8)) else {
            throw LibraryError.malformed("This is a Gerber DRC rules summary, not an Export Rules file")
        }
        var records: [Data] = []
        for (n, line) in data.split(separator: 0x0A, omittingEmptySubsequences: false).enumerated() {
            var text = Data(line.last == 0x0D ? line.dropLast() : line)
            if text.last == 0xB6 { text.removeLast() }  // Altium's terminator byte before the line break (B1700); only that one
            guard !text.isEmpty else { continue }
            // An empty value is exported as one space (`COMMENT= `): read as empty, as the binary record holds it.
            text = Data(text.split(separator: UInt8(ascii: "|"), omittingEmptySubsequences: false).map { part -> Data in
                let eq = part.firstIndex(of: UInt8(ascii: "="))
                return eq != nil && part[(eq! + 1)...] == Data([0x20]) ? Data(part[...eq!]) : Data(part)
            }.joined(separator: [UInt8(ascii: "|")]))
            if text.first != UInt8(ascii: "|") { text.insert(UInt8(ascii: "|"), at: 0) }
            try Self.check(text, at: "Line \(n + 1)")
            records.append(text)
        }
        self.init(checked: records, original: Data(data))
    }

    /// Every Rules6 record of a binary board (rooms included), with its unsaved rule edits. Refused: a Rules6 stream that does
    /// not cut cleanly or whose Header count differs from its records (as `PcbDocument.applying`).
    public init(document: PcbDocument) throws {
        guard let stream = document.source.stream("Rules6/Data") else { throw LibraryError.unsupported("The board has no binary Rules6 storage") }
        guard stream.problems.isEmpty, stream.head.isEmpty, stream.headerCount == stream.records.count else {
            throw LibraryError.malformed("Rules6 does not cut cleanly or its Header count differs from its records")
        }
        try self.init(records: RulesEditor(document.constraintStreams[stream.path] ?? stream.bytes).records.map(\.text))
    }

    /// The bytes read, else each text without its leading `|`, followed by CRLF (Altium's export form).
    public var data: Data { original ?? records.reduce(into: Data()) { $0 += $1.dropFirst(); $0 += [0x0D, 0x0A] } }

    /// The same file with record `i`'s `PRIORITY` set to `priorities[i]` in place (an equal value keeps its spelling); a record
    /// without exactly one `PRIORITY` key is refused.
    public func settingPriorities(_ priorities: [Int]) throws -> PcbRuleFile {
        precondition(priorities.count == records.count)
        return PcbRuleFile(checked: try zip(records, priorities).map { text, priority in
            var record = RuleRecord(prefix: Data(), text: text)
            // Always looked up once: a repeated or twin PRIORITY is refused even when the first value matches.
            let saved = try record.range(of: "PRIORITY").map { record.string($0) }
            if saved.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) != priority {
                try record.replace("PRIORITY", with: Data(String(priority).utf8))
            }
            return record.text
        })
    }

    static func check(_ text: Data, at place: String) throws {
        func refused(_ why: String) -> LibraryError { .malformed("\(place) of the rule file \(why)") }
        guard !text.contains(0) else { throw refused("holds a NUL byte") }
        guard !text.contains(where: { $0 == 0x0A || $0 == 0x0D }) else { throw refused("holds a line break") }
        let segments = text.split(separator: UInt8(ascii: "|"), omittingEmptySubsequences: false).dropFirst()
        guard text.first == UInt8(ascii: "|"), segments.allSatisfy({ $0.isEmpty || ($0.firstIndex(of: UInt8(ascii: "=")) ?? $0.startIndex) > $0.startIndex }) else {
            throw refused("is not |KEY=VALUE text")
        }
        let keys = Set(PcbRules.orderedProperties(text, offset: 0).map { $0.0.uppercased() })
        guard !keys.contains("RECORD") else { throw refused("has a RECORD key: it is an ASCII PcbDoc record, not a rule") }
        for key in ["RULEKIND", "NAME"] where !keys.contains(key) { throw refused("has no \(key)") }
    }
}
