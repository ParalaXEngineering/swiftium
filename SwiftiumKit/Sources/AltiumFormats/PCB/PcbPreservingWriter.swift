import AltiumContainer
import Foundation
import SwiftiumModel
import Synchronization

public enum PcbWriteError: Error, Equatable, Sendable {
    case unsupported(String)
    case outOfRange(String)
    case verificationFailed
}

/// `checkWritable`'s answer where only the container's own checks decide (`preservingOutput(checkOnly:)`).
private struct Undecided: Error {}

/// repour-opt I1: the last passing commit check of an opened board (`PcbDocument.checkMemo`, shared by all its versions): the
/// board it checked and, per structural stream path and slot, the record it encoded (appended region rows, with the inputs
/// the row does not imply: template slot, SUBPOLYINDEX ordinal; component bodies). One per opened board, replaced by each
/// passing check (never one per undo version: pour pieces encode to megabytes). Only `checkWritable` reads and fills it.
final class PcbCheckMemo: Sendable {
    struct Entry: Sendable { let template: UInt32?, ordinal: Int?, bytes: Data }
    struct State: Sendable { var board: Board?; var records: [String: [Int: Entry]] = [:] }
    let state = Mutex(State())
}

/// Encodes known fields into their original record, keeping opaque fields verbatim.
struct RecordEncoder {
    var bytes: Data
    var payload: Int = 5
    var propertyLength: Int?
    var propertyExclusions: [Range<Int>] = []

    func propertyBytes(_ raw: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(rebasing: raw[payload..<payload + (propertyLength ?? (raw.count - payload))])
    }

    mutating func integer<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        var value = value.littleEndian
        withUnsafeBytes(of: &value) { bytes.replaceSubrange(payload + offset..<payload + offset + $0.count, with: $0) }
    }
    mutating func coord(_ value: Int64, at offset: Int) throws {
        guard let value = Int32(exactly: value) else { throw PcbWriteError.outOfRange("coordinate") }
        integer(value, at: offset)
    }
    mutating func double(_ value: Double, at offset: Int) throws {
        guard value.isFinite else { throw PcbWriteError.outOfRange("nonfinite value") }
        integer(value.bitPattern, at: offset)
    }
    mutating func boolean(_ value: Bool, at offset: Int) {
        // Noncanonical true bytes carry the same typed value; keep their representation.
        let stored = bytes[payload + offset]
        integer(UInt8((stored != 0) == value ? stored : (value ? 1 : 0)), at: offset)
    }
    /// Rewrites the `pstring` that opens sub-block `block` (pad designator, text 8-bit copy:) at any
    /// length, updating the sub-block's length prefix; bytes after the string in the sub-block stay as they are. `lossy`: a
    /// text outside Windows-1252 or over 255 bytes stores `?` for other characters and its first 255 (the PcbLib 8-bit copy
    /// beside a wide entry) instead of refusing.
    mutating func pstring(_ value: String, block: Int, lossy: Bool = false) throws {
        let at = try PcbRecordCodec.blockOffset(bytes, block: block) - 4
        let length = bytes.withUnsafeBytes { Int($0.le(at, UInt32.self)) }
        guard length > 0, Int(bytes[at + 4]) + 1 <= length else { throw PcbWriteError.unsupported("pstring framing") }
        guard !value.contains("\0") else { throw PcbWriteError.unsupported(Self.textEncodingRefusal) }
        let encoded: Data
        if let bytes = value.data(using: .windowsCP1252), bytes.count <= 255 { encoded = bytes }
        else if lossy { encoded = Data(value.prefix(255).map { $0.asciiValue ?? 63 }) }
        else if value.data(using: .windowsCP1252) == nil { throw PcbWriteError.unsupported(Self.textEncodingRefusal) }
        else { throw PcbWriteError.unsupported(Self.textLengthRefusal) }
        let stored = Int(bytes[at + 4])
        if encoded.count == stored { bytes.replaceSubrange(at + 5..<at + 5 + stored, with: encoded); return }
        let block = Data([UInt8(encoded.count)]) + encoded + bytes[at + 5 + stored..<at + 4 + length]
        bytes.replaceSubrange(at..<at + 4 + length, with: libraryLE(UInt32(block.count)) + block)
    }
    /// A text's box (pcb-editing `#text-frame`) in a record of `length` bytes: frame mode @230 (records of 232 bytes
    /// or more), size @124/@128, justification @132 with "justification valid" @240 set when the record has it (@240 = 0 reads as
    /// left-bottom), border margin @111 in margin mode (@231 = 0). Each byte only when its typed value differs from what the stored
    /// bytes read as; turning the box off keeps the size, justification and margin as stored.
    mutating func textFrame(_ frame: PcbText.Frame?, length: Int) throws {
        guard length >= 232 else { throw PcbWriteError.unsupported(Self.textFrameRefusal) }
        func byte(_ at: Int) -> UInt8 { bytes[payload + at] }
        func coordinate(_ at: Int) -> Int64 { Int64(bytes.withUnsafeBytes { $0.le(payload + at, Int32.self) }) }
        boolean(frame != nil, at: 230)
        guard let frame else { return }
        try coord(frame.width, at: 124); try coord(frame.height, at: 128)
        if frame.justification != (length > 240 && byte(240) == 0 ? 3 : byte(132)) {
            guard (1...9).contains(frame.justification) else { throw PcbWriteError.unsupported("text justification") }
            integer(frame.justification, at: 132)
            if length > 240 { integer(UInt8(1), at: 240) }
        }
        if frame.margin != (byte(231) != 0 ? 0 : coordinate(111)) {
            guard byte(231) == 0 else { throw PcbWriteError.unsupported("text box offset mode") }
            try coord(frame.margin, at: 111)
        }
    }
    static let textFrameRefusal = "This text's record has no text box flag: kept as stored"
    static let textEncodingRefusal = "Text may hold Windows-1252 characters only (no NUL)"
    static let textLengthRefusal = "Text may be at most 255 Windows-1252 bytes"
    mutating func padStack(_ stack: PadStack) throws {
        guard stack.innerSizeX.count == 29, stack.innerSizeY.count == 29, stack.innerShape.count == 29,
              stack.offsetX.count == 32, stack.offsetY.count == 32, stack.alternativeShape.count == 32,
              stack.cornerRadius.count == 32 else { throw PcbWriteError.unsupported("pad stack array size") }
        for (offset, values) in [(0, stack.innerSizeX), (116, stack.innerSizeY), (275, stack.offsetX), (403, stack.offsetY)] {
            for (i, value) in values.enumerated() { try coord(value, at: offset + 4 * i) }
        }
        for (offset, values) in [(232, stack.innerShape), (532, stack.alternativeShape), (564, stack.cornerRadius)] {
            for (i, value) in values.enumerated() { integer(value, at: offset + i) }
        }
        integer(stack.holeShape, at: 262); try coord(stack.slotLength, at: 263)
        try double(stack.slotRotation, at: 267); boolean(stack.roundedRectangle, at: 531)
        let length = bytes.withUnsafeBytes { Int($0.le(payload - 4, UInt32.self)) }
        guard stack.removed.count == (length >= 628 ? 32 : 0) else { throw PcbWriteError.unsupported("pad removed map size") }
        for (i, value) in stack.removed.enumerated() { boolean(value, at: 596 + i) }
        let count = length >= 636 ? bytes.withUnsafeBytes { Int($0.le(payload + 628, UInt32.self)) } : 0
        guard stack.entries.count == count else { throw PcbWriteError.unsupported("pad stack entry count") }
        if count > 0 {
            let stride = bytes.withUnsafeBytes { Int($0.le(payload + 632, UInt32.self)) }
            for (i, entry) in stack.entries.enumerated() {
                let at = 636 + i * stride
                integer(entry.layer.rawValue, at: at); integer(entry.shape, at: at + 4)
                try coord(entry.sizeX, at: at + 5); try coord(entry.sizeY, at: at + 9)
                integer(entry.cornerRadius, at: at + 13)
            }
        }
    }
    /// Sub-block 6 @261 ("Reserved"): 1 in all 13 corpus blocks of 636 bytes or more with a square hole, 0 in all 17,125
    /// with a round or slotted one (2026-11-06); older 596/628-byte blocks also save 1 with slots, so a shorter block keeps its byte.
    static func squareHoleFlag(_ holeShape: UInt8) -> UInt8 { holeShape == 1 ? 1 : 0 }
    /// `upgrade`: a sub-block too short for the V7 field may grow to hold it when every field it lacks is one a new record
    /// writes as zero (tracks, arcs, fills, 226-byte texts), so a move to Mechanical 17+ keeps its existing bytes.
    mutating func header(_ value: PrimitiveHeader, original: PrimitiveHeader, v7At: Int? = nil, upgrade: Bool = false) throws {
        let extended = value.layer.legacyByte.map { PcbLayer(legacy: $0) != value.layer } ?? false
        // The current sub-block's declared length, not the record's: a text's string block follows its V7 field.
        let length = bytes.withUnsafeBytes { Int($0.le(payload - 4, UInt32.self)) }
        var hasV7 = v7At.map { length >= $0 + 4 } ?? false
        if value.layer != original.layer {
            guard let v7At else { throw PcbWriteError.unsupported("outline layer change") }
            guard let legacy = value.layer.legacyByte else { throw PcbWriteError.unsupported("layer has no legacy representation") }
            if extended, !hasV7 {
                guard upgrade, length <= v7At else { throw PcbWriteError.unsupported("record too short for the V7 layer") }
                bytes.replaceSubrange(payload + length..<payload + length, with: Data(count: v7At + 4 - length))
                integer(UInt32(v7At + 4), at: -4); hasV7 = true
            }
            integer(legacy, at: 0)
            if hasV7 { integer(value.layer.rawValue, at: v7At) }
        }
        if value.layer == original.layer, v7At != nil {
            if let legacy = (0...255).first(where: { PcbLayer(legacy: UInt8($0)) == value.layer }) { integer(UInt8(legacy), at: 0) }
            // A new record on Mechanical 17+ (its legacy byte says Mechanical 16) needs the V7 id written.
            if let v7At, hasV7,
               extended || bytes.withUnsafeBytes({ $0.le(payload + v7At, UInt32.self) }) == value.layer.rawValue {
                integer(value.layer.rawValue, at: v7At)
            }
        }
        integer(value.flags, at: 1)
        func reference<K>(_ id: ID<K>?) throws -> UInt16 {
            guard let id else { return .max }
            guard let slot = UInt16(exactly: id.slot), slot != .max else { throw PcbWriteError.outOfRange("reference") }
            return slot
        }
        // Nil may be a linker-cleared dangling index; unchanged links retain their exact bytes.
        if value.net != nil || value.net != original.net || bytes.withUnsafeBytes({ $0.le(payload + 3, UInt16.self) }) == .max { integer(try reference(value.net), at: 3) }
        if value.polygon != nil || value.polygon != original.polygon || bytes.withUnsafeBytes({ $0.le(payload + 5, UInt16.self) }) == .max { integer(try reference(value.polygon), at: 5) }
        if value.component != nil || value.component != original.component || bytes.withUnsafeBytes({ $0.le(payload + 7, UInt16.self) }) == .max { integer(try reference(value.component), at: 7) }
    }
    mutating func stringProperty(_ key: StaticString, value: String, optional: Bool = false) throws {
        let pick = bytes.withUnsafeBytes { raw in Values(propertyBytes(raw), [key])[0] }
        if pick == nil, optional { return }
        guard let pick else { throw PcbWriteError.unsupported("missing string property") }
        try stringProperty(pick, value: value)
    }
    mutating func stringProperty(_ pick: Pick, value: String) throws {
        let encoded: Data?
        switch pick.encoding {
        case .ansi: encoded = value.data(using: .windowsCP1252)
        case .utf8: encoded = value.data(using: .utf8)
        case .charlist:
            let original = String(decoding: bytes[payload + pick.range.lowerBound..<payload + pick.range.upperBound], as: UTF8.self).split(separator: ",", omittingEmptySubsequences: false)
            let units = Array(value.utf16)
            guard units.count == original.count else { throw PcbWriteError.unsupported("charlist unit count change") }
            encoded = zip(units, original).map { unit, token in
                let digits = String(unit)
                return String(repeating: "0", count: max(0, token.count - digits.count)) + digits
            }.joined(separator: ",").data(using: .utf8)
        }
        guard let encoded, encoded.count == pick.range.count, !encoded.contains(0), !encoded.contains(UInt8(ascii: "|")) else {
            throw PcbWriteError.unsupported("string property size or delimiter change")
        }
        bytes.replaceSubrange(payload + pick.range.lowerBound..<payload + pick.range.upperBound, with: encoded)
    }
    /// `resizable` (DF-1495, a component move's body record): a changed value longer than the stored token resizes the record
    /// (`resizeValue`), written in the stored lexeme form where it reads back exactly; a shorter one is still padded.
    mutating func numericProperty(_ key: StaticString, value: Double, original: Double, resizable: Bool = false) throws {
        let pick = bytes.withUnsafeBytes { Values(propertyBytes($0), [key])[0] }
        guard let pick else {
            guard value == original else { throw PcbWriteError.unsupported("missing numeric property") }; return
        }
        try numericProperty(pick.range, value: value, original: original, replacement: value.bitPattern != original.bitPattern ? String(value) : nil, resizable: resizable)
    }
    /// `text` at `range`: right-aligned with spaces when shorter, the record resized when longer and `resizable`, else refused
    /// (`what` size change). A resized value never shrinks, so a body stream a move left at its opened length kept its record
    /// ranges (`CutStream.records(in:)`).
    mutating func paddedValue(_ range: Range<Int>, _ text: String, resizable: Bool, _ what: String) throws {
        guard text.utf8.count <= range.count else {
            guard resizable else { throw PcbWriteError.unsupported("\(what) size change") }
            return try resizeValue(range, to: text)
        }
        bytes.replaceSubrange(payload + range.lowerBound..<payload + range.upperBound, with: (String(repeating: " ", count: range.count - text.utf8.count) + text).utf8)
    }
    mutating func numericProperty(_ range: Range<Int>, value: Double, original: Double, replacement: String? = nil, resizable: Bool = false) throws {
        guard value.isFinite else { throw PcbWriteError.outOfRange("nonfinite numeric property") }
        let token = String(decoding: bytes[payload + range.lowerBound..<payload + range.upperBound], as: UTF8.self)
        guard let lexeme = PropertyLexeme(token), lexeme.double(original) == token else {
            guard value.bitPattern == original.bitPattern else { throw PcbWriteError.unsupported("numeric property lexical precision") }
            // Binary64 cannot reproduce every decimal (notably subnormals); exclude the token explicitly.
            propertyExclusions.append(payload + range.lowerBound..<payload + range.upperBound)
            return
        }
        // Edits keep the established same-size patch format; unchanged values use their lexical template.
        if let replacement {
            let kept = !resizable || replacement.utf8.count <= range.count ? nil : lexeme.double(value).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) == value ? $0 : nil }
            return try paddedValue(range, kept ?? replacement, resizable: resizable, "numeric property")
        }
        guard let encoded = lexeme.double(value) else { throw PcbWriteError.outOfRange("numeric property") }
        guard encoded.utf8.count == range.count else { throw PcbWriteError.unsupported("numeric property size change") }
        bytes.replaceSubrange(payload + range.lowerBound..<payload + range.upperBound, with: encoded.utf8)
    }
    /// `resizable`: a text property record (`payload` 4 after its UInt32 length) may change length, `TRUE` to `FALSE` and back;
    /// its length prefix follows.
    mutating func booleanProperty(_ range: Range<Int>, value: Bool, resizable: Bool = false) throws {
        let token = String(decoding: bytes[payload + range.lowerBound..<payload + range.upperBound], as: UTF8.self)
        let canonical: String
        switch token.uppercased() {
        case "T", "F": canonical = value ? "T" : "F"
        case "TRUE", "FALSE": canonical = value ? "TRUE" : "FALSE"
        default:
            guard !value else { throw PcbWriteError.unsupported("noncanonical boolean property edit") }
            propertyExclusions.append(payload + range.lowerBound..<payload + range.upperBound)
            return // Nonboolean false spellings are opaque, not typed encoder scope.
        }
        if canonical.count != token.count {
            guard resizable, payload == 4, propertyLength == nil,
                  let length = bytes.withUnsafeBytes({ Int(exactly: $0.le(0, UInt32.self)) }), length == bytes.count - 4,
                  let resized = UInt32(exactly: length + canonical.count - token.count) else {
                throw PcbWriteError.unsupported("boolean property size change")
            }
            let lower = token.allSatisfy(\.isLowercase)
            bytes.replaceSubrange(payload + range.lowerBound..<payload + range.upperBound, with: (lower ? canonical.lowercased() : canonical).utf8)
            integer(resized, at: -4)
            return
        }
        let encoded = zip(canonical, token).map { letter, template in template.isLowercase ? String(letter).lowercased() : String(letter) }.joined()
        bytes.replaceSubrange(payload + range.lowerBound..<payload + range.upperBound, with: encoded.utf8)
    }
    /// `resizable` (DF-1495, a component move's body record): a moved value longer than the stored token resizes the record
    /// (`resizeValue`), in the stored lexeme form (decimals, unit suffix) where it holds the value exactly; a shorter one is padded.
    mutating func coordinateProperty(_ key: StaticString, value: Int64, original: Int64, resizable: Bool = false) throws {
        let pick = bytes.withUnsafeBytes { Values(propertyBytes($0), [key])[0] }
        guard let pick else {
            guard value == original else { throw PcbWriteError.unsupported("missing coordinate property") }; return
        }
        if value != original {
            let token = String(decoding: bytes[payload + pick.range.lowerBound..<payload + pick.range.upperBound], as: UTF8.self)
            guard let lexeme = PropertyLexeme(token, coordinate: true), lexeme.coordinate(original, originalTicks: original) == token else {
                throw PcbWriteError.unsupported("coordinate property lexical precision")
            }
            if lexeme.hasCoordinateRemainder(original) {
                try coordinateProperty(pick.range, value: value, original: original, resizable: resizable)
                return
            }
            let text = coordinateText(value)
            let grown = !resizable || text.utf8.count <= pick.range.count ? nil : lexeme.coordinate(value, originalTicks: original)
            return try paddedValue(pick.range, grown ?? text, resizable: resizable, "coordinate property")
        }
        try coordinateProperty(pick.range, value: value, original: original)
    }
    mutating func coordinateProperty(_ range: Range<Int>, value: Int64, original: Int64, resizable: Bool = false) throws {
        let token = String(decoding: bytes[payload + range.lowerBound..<payload + range.upperBound], as: UTF8.self)
        guard let lexeme = PropertyLexeme(token, coordinate: true), lexeme.coordinate(original, originalTicks: original) == token else {
            throw PcbWriteError.unsupported("coordinate property lexical precision")
        }
        guard let encoded = lexeme.coordinate(value, originalTicks: original) else { throw PcbWriteError.outOfRange("coordinate property") }
        guard encoded.utf8.count == range.count || resizable else { throw PcbWriteError.unsupported("coordinate property size change") }
        try paddedValue(range, encoded, resizable: resizable, "coordinate property")
    }
    mutating func enumProperty(_ range: Range<Int>, canonical: String) throws {
        let token = String(decoding: bytes[payload + range.lowerBound..<payload + range.upperBound], as: UTF8.self)
        guard token.uppercased() == canonical.uppercased() else { throw PcbWriteError.unsupported("enum property representation") }
        let encoded = zip(canonical, token).map { letter, template in template.isLowercase ? String(letter).lowercased() : String(letter).uppercased() }.joined()
        bytes.replaceSubrange(payload + range.lowerBound..<payload + range.upperBound, with: encoded.utf8)
    }
    /// `resizable`: another layer (a component flip) writes its uppercase token, the record resized (`resizeValue`); else only
    /// the stored layer's spelling is kept.
    mutating func layerProperty(_ key: StaticString, value: PcbLayer, resizable: Bool = false, anyMechanical: Bool = false) throws {
        let pick = bytes.withUnsafeBytes { Values(propertyBytes($0), [key])[0] }
        guard let pick else { return }
        let token = String(decoding: bytes[payload + pick.range.lowerBound..<payload + pick.range.upperBound], as: UTF8.self)
        guard let canonical = value.token(preferred: token, anyMechanical: anyMechanical) else { throw PcbWriteError.unsupported("layer property representation") }
        guard resizable, canonical != token.uppercased() else { return try enumProperty(pick.range, canonical: canonical) }
        guard token == token.uppercased() else { throw PcbWriteError.unsupported("layer property representation") }
        try resizeValue(pick.range, to: canonical)
    }
    /// Replaces a property value at any length: a Components6 record (`payload` 4 after its UInt32 length) or an outline record's
    /// property block (`propertyLength` set, its UInt32 length at payload - 4 and the record block's at payload - 26).
    mutating func resizeValue(_ range: Range<Int>, to text: String) throws { try resizeValue(range, to: Data(text.utf8)) }
    mutating func resizeValue(_ range: Range<Int>, to text: Data) throws {
        let delta = text.count - range.count
        if delta != 0 {
            if let n = propertyLength {
                guard payload >= 26, let block = bytes.withUnsafeBytes({ UInt32(exactly: Int($0.le(payload - 26, UInt32.self)) + delta) }),
                      let resized = UInt32(exactly: n + delta) else { throw PcbWriteError.unsupported("property size change") }
                integer(resized, at: -4); integer(block, at: -26); propertyLength = n + delta
            } else {
                guard payload == 4, let length = bytes.withUnsafeBytes({ Int(exactly: $0.le(0, UInt32.self)) }), length == bytes.count - 4,
                      let resized = UInt32(exactly: length + delta) else { throw PcbWriteError.unsupported("property size change") }
                integer(resized, at: -4)
            }
        }
        bytes.replaceSubrange(payload + range.lowerBound..<payload + range.upperBound, with: text)
    }
    mutating func outlineKind(_ value: UInt8, original: UInt8) throws {
        let start = payload
        let previousLength = propertyLength
        propertyLength = bytes.withUnsafeBytes { Int($0.le(start + 18, UInt32.self)) }
        payload += 22
        defer { payload = start; propertyLength = previousLength }
        let pick = bytes.withUnsafeBytes { Values(propertyBytes($0), ["KIND"])[0] }
        guard let pick else {
            guard value == original else { throw PcbWriteError.unsupported("missing KIND property") }; return
        }
        try numericProperty(pick.range, value: Double(value), original: Double(original), replacement: value != original ? String(value) : nil)
    }
    /// R2b: `SUBPOLYINDEX` of a repoured pour's new piece (Altium numbers one pour's pieces distinctly); absent key: untouched.
    mutating func outlineSubPolyIndex(_ value: Int) throws {
        let start = payload
        let previousLength = propertyLength
        propertyLength = bytes.withUnsafeBytes { Int($0.le(start + 18, UInt32.self)) }
        payload += 22
        defer { payload = start; propertyLength = previousLength }
        guard let pick = bytes.withUnsafeBytes({ Values(propertyBytes($0), ["SUBPOLYINDEX"])[0] }) else { return }
        try resizeValue(pick.range, to: String(value))
    }
    mutating func outlineLayer(_ value: PcbLayer, byte: UInt8?, resizable: Bool = false, anyMechanical: Bool = false) throws {
        guard let byte else { throw PcbWriteError.unsupported("missing outline layer byte") }
        integer(byte, at: 0)
        let start = payload
        let previousLength = propertyLength
        propertyLength = bytes.withUnsafeBytes { Int($0.le(start + 18, UInt32.self)) }
        payload += 22
        defer { payload = start; propertyLength = previousLength }
        try layerProperty("V7_LAYER", value: value, resizable: resizable, anyMechanical: anyMechanical)
    }
    mutating func outlineCoordinate(_ key: StaticString, value: Int64, original: Int64) throws {
        let start = payload
        let previousLength = propertyLength
        propertyLength = bytes.withUnsafeBytes { Int($0.le(start + 18, UInt32.self)) }
        payload += 22
        defer { payload = start; propertyLength = previousLength }
        try coordinateProperty(key, value: value, original: original)
    }
}

extension PcbDocument {
    /// Preserving save (records keep their size, except text content). Unsupported edits are refused instead of silently lost.
    public func preservingData() throws -> Data {
        var exclusions: [(path: String, range: Range<Int>)] = []
        return try preservingData(exclusions: &exclusions)
    }

    /// `preservingData()` refused unless `verifyPreservedStreams` accepts it; a rebuilt container is parsed once, by the rebuild's
    /// own check, whose reread the verify reads.
    public func verifiedPreservingData() throws -> Data {
        var exclusions: [(path: String, range: Range<Int>)] = []
        let output = try preservingOutput(exclusions: &exclusions)
        try verifyPreservedStreams(output.data, reread: output.reread)
        return output.data
    }

    /// The commit check (plan D7, 1e): the refusals of `verifiedPreservingData()` that need no container, from the same code
    /// (`preservingOutput(checkOnly:)`): the board, side-table and structural rules and the record encoders over the changed and
    /// added rows, the constraint streams' consistency, the structural side streams. False when it cannot decide and the caller
    /// runs the full writer: the container's own checks would decide (`CompoundFile.canPatch`: a version other than 3, a stream
    /// the source lacks such as a kind's first row on a generated board, a damaged stream, a duplicate entry name, a file of
    /// 1 GiB or more). What it never runs is the output's verification (`verifyPreservedStreams`, the reopen check): the
    /// background run and the save do (plan D7).
    /// Counted as `WorkCount.check`, never `encode`.
    /// repour-opt I1: an appended region or shape-based region row, or a component body, that the last passing check of this
    /// opened board (`checkMemo`) encoded keeps that record when its row (and for a region its template and SUBPOLYINDEX
    /// ordinal) is unchanged and the pools agree (`records`); every rule then runs on the same bytes, so the answer is the
    /// full check's. `reusing` false: the full check, the memo neither read nor filled (tests compare the two).
    /// `wholeBodyWalk` (tests): the bodies' whole walk replaced when the pools only grew.
    public func checkWritable(reusing: Bool = true) throws -> Bool { try checkWritable(reusing: reusing, wholeBodyWalk: false) }

    func checkWritable(reusing: Bool, wholeBodyWalk: Bool) throws -> Bool {
        var exclusions: [(path: String, range: Range<Int>)] = []
        do { _ = try preservingOutput(exclusions: &exclusions, checkOnly: true, reusing: reusing, wholeBodyWalk: wholeBodyWalk); return true } catch is Undecided { return false }
    }

    /// Source property tokens deliberately outside the typed encoder scope, in stream coordinates.
    public func preservingEncodingExclusions() throws -> [(path: String, range: Range<Int>)] {
        var exclusions: [(path: String, range: Range<Int>)] = []
        _ = try preservingData(exclusions: &exclusions, encodingAll: true)
        return exclusions
    }

    /// Encodes the records of edited tables only (DF-224): a table that still shares its content with the opened one (and whose
    /// pad stack or outline pools are the opened ones) is skipped, so its stream is not in the patch and keeps the source bytes.
    /// `encodingAll` (the exclusions report) encodes every table; a component move (dependency patches, outline plans) encodes
    /// its changed rows only, its check and save alike (DF-1484).
    ///
    /// Within an edited track, arc, via, fill, pad (pad stacks unchanged), text or component table, `rowwise` encodes only rows
    /// that differ from the opened ones; the others keep their opened bytes. The same bytes as encoding every row whenever that
    /// output passes `verifyPreservedStreams`, which requires each unchanged row's record to equal its source bytes.
    func preservingData(exclusions: inout [(path: String, range: Range<Int>)], encodingAll: Bool = false, rowwise: Bool = true) throws -> Data {
        try preservingOutput(exclusions: &exclusions, encodingAll: encodingAll, rowwise: rowwise).data
    }

    /// The same, with the rebuilt container as the rebuild's check reread it (nil for an in-place patch). `checkOnly`
    /// (`checkWritable`): every rule and encoder runs, then it returns empty data before the splice instead of building the
    /// container, or throws `Undecided` where only the container's checks decide.
    /// `connections6Removals`: the D9 gate for this run, nil for `savesConnections6Removals` (tests run the OFF path with false).
    /// `reusing` (`checkWritable`, repour-opt I1): a check reads and refills `checkMemo`.
    func preservingOutput(exclusions: inout [(path: String, range: Range<Int>)], encodingAll: Bool = false, rowwise: Bool = true, checkOnly: Bool = false,
                          connections6Removals: Bool? = nil, reusing: Bool = false, wholeBodyWalk: Bool = false) throws -> (data: Data, reread: CompoundFile?) {
        // drc-final W2: a waiver of a row drawn and deleted since the open is not saved (`withoutDeadWaivers`).
        if let pruned = try withoutDeadWaivers() {
            return try pruned.preservingOutput(exclusions: &exclusions, encodingAll: encodingAll, rowwise: rowwise, checkOnly: checkOnly,
                                               connections6Removals: connections6Removals, reusing: reusing, wholeBodyWalk: wholeBodyWalk)
        }
        let b = board, old = originalBoard
        WorkCount.record(checkOnly ? .check : .encode, b.document)
        guard b.document == old.document else { throw PcbWriteError.unsupported("document identity changed") }
        if let why = polygonEditBlocker ?? ecoPlacementBlocker ?? boardShapeBlocker { throw PcbWriteError.unsupported(why) }
        // ECO E2: net, class and component parameter edits (`savesEcoChanges`, `ecoSideStreams`; the net-index renumber below).
        if let why = ecoRefusal() { throw PcbWriteError.unsupported(why) }
        let netMap = netOrdinals
        // pcb-copper C2b: moved or reshaped polygons (outline rewritten, pieces removed below); empty unless `savesPolygonEdits`.
        let savedPolygons = polygonEdits.outlines
        // R2b (DF-1410): repoured pours (new region pieces appended, the old ones removed); empty unless `savesPolygonEdits`.
        let repoured = repouredPolygons
        // DF-1253: deleted polygons (their records dropped, every later polygon index renumbered: `renumberingPolygons`).
        let polygonMap = ordinalChanges(of: .polygons)
        func deletedPolygon(_ id: PolygonID) -> Bool { polygonMap.map { Int(id.slot) < $0.map.count && $0.map[Int(id.slot)] == nil } ?? false }
        // DF-1232: deleted components (their records and rows dropped, every later component index renumbered the same way).
        let componentMap = ordinalChanges(of: .components)?.renumbering
        func renumberedIndices(_ bytes: Data, _ stream: CutStream, skipping removed: IndexSet = [], first: Int = 0) throws -> Data {
            var out = bytes
            if let polygonMap { out = try Self.renumberingPolygons(out, framing: stream.framing, polygonMap, path: stream.path, skipping: removed, first: first) }
            if let componentMap { out = try Self.renumberingPolygons(out, framing: stream.framing, componentMap, path: stream.path, skipping: removed, first: first, at: 7, what: "component") }
            return out
        }
        // With the D9 gate off, a moved polygon on a board with stored connection lines refuses (its pieces are removed below).
        if !savedPolygons.isEmpty, !(connections6Removals ?? Self.savesConnections6Removals), source.stream("Connections6/Data").map({ !$0.records.isEmpty }) == true {
            throw PcbWriteError.unsupported(Self.polygonConnectionsRefusal)
        }
        // DF-1493: the components on the other side than opened, with the flip that gives their children's layers (the side
        // change check below verifies every child). A mask-dependent row may change its layer and per-side fields only as that
        // flip does (`unflipped`, the `placement` closures), and CustomMaskShapes only as `MoveComponent` swaps it.
        let flips: [ComponentID: ComponentPlacement] = b.components.sharesContent(with: old.components) ? [:] : Dictionary(uniqueKeysWithValues: b.components.ids.compactMap { id in
            guard let o = old.components[id], o.layer != b.components[id]!.layer, let pairs = mechanicalPairs(),
                  let t = try? ComponentPlacement(o, dx: 0, dy: 0, degrees: 0, flip: true, pairs: pairs) else { return nil }
            return (id, t)
        })
        /// Whether the original row's component flipped; `h` then takes the original's layer back when it holds its flip partner.
        func unflipped(_ h: inout PrimitiveHeader, _ o: PrimitiveHeader) -> Bool {
            guard let c = o.component, let t = flips[c] else { return false }
            if (try? t.layer(o.layer)) == h.layer { h.layer = o.layer }
            return true
        }
        // DF-1641: a removed pad's entry (dropped by `structuralSideStreams`) is swapped where a flip before its removal swapped it.
        let flippedMaskPads = Set(old.customMaskShapes.keys.filter { slot in
            guard let pad = PadID(old.document, slot), b.pads[pad] != nil else { return b.customMaskShapes[slot] != old.customMaskShapes[slot] }
            return old.pads[pad]?.header.component.map { flips[$0] != nil } == true
        })
        var swappedMasks = old.customMaskShapes
        for s in flippedMaskPads { swappedMasks[s] = old.customMaskShapes[s]!.map { var e = $0; e.layer = PcbLayer($0.layer.rawValue ^ 1); return e } }
        guard b.planeIssues == old.planeIssues, b.maskIssues == old.maskIssues,
              b.primitiveMasks == old.primitiveMasks, b.customMaskShapes == swappedMasks else { throw PcbWriteError.unsupported("plane or mask side-table edits") }
        // The CustomMaskShapes bytes are the opened ones with exactly those pads' layers swapped.
        if let stream = source.stream("CustomMaskShapes/Data"), !flippedMaskPads.isEmpty || dependentStreams[stream.path] != nil {
            let opened = stream.bytes.withUnsafeBytes { Data($0) }
            guard let expected = MoveComponent.customMaskSidesSwapped(opened, stream, slots: flippedMaskPads), (dependentStreams[stream.path] ?? opened) == expected else {
                throw PcbWriteError.unsupported("plane or mask side-table edits")
            }
        }
        let stackEdited = constraintStreams["Board6/Data"] != nil
        var expected = old
        if constraintStreams.isEmpty {
            guard b.layerStack == old.layerStack else { throw PcbWriteError.unsupported("layer stack edits") }
            guard b.planeRules == old.planeRules else { throw PcbWriteError.unsupported("plane rule edits") }
            guard b.maskRules == old.maskRules else { throw PcbWriteError.unsupported("mask rule edits") }
            guard b.rules == old.rules else { throw PcbWriteError.unsupported("design rule edits") }
        } else {
            // Rule and stack edits are saved only as the Rules6 and Board6 bytes `applying(_:)` produced, alone; waiver edits alone
            // (drc-final W2) write only the violation streams. poly-mirror U2a: a component move beside them saves too: its streams
            // never include Rules6, Board6 or the violation streams (the disjointness guards before the splice refuse otherwise).
            (expected.rules, expected.planeRules, expected.maskRules) = decodedConstraints()
            if stackEdited { expected = stackDecoded(onto: expected) }
            guard b.layerStack == expected.layerStack else { throw PcbWriteError.unsupported("layer stack edits outside the edited Board6 record") }
            guard b.rules == expected.rules, b.planeRules == expected.planeRules, b.maskRules == expected.maskRules else {
                throw PcbWriteError.unsupported("design rule edits outside the edited Rules6 records")
            }
        }
        // A flip's side class members are saved as the Classes6 bytes `MoveComponent` produced (`movedClasses`, their decode).
        // Other class, pair and component parameter edits are ECO edits: `ecoRefusal` above refused them unless `savesEcoChanges`
        // saves them (`ecoSideStreams`, composed onto a flip's Classes6 bytes: poly-mirror U2b); the built-in component class
        // members follow a component removal, rename or addition there whatever the gate (B1440, `savedClasses`).
        var streams: [String: Data] = dependentStreams
        // DF-1495: a body move may grow a body record (`MoveComponent`), so an opened record's range in a resized dependency
        // stream is its range in that stream cut again (`CutStream.records(in:)`), cut once per stream and keyed by opened start.
        // Edits below stay in opened coordinates (`replaced`); the record read and the splice map them here.
        var movedRanges: [String: [Int: Range<Int>]] = [:]
        func savedRange(_ stream: CutStream, _ range: Range<Int>, in bytes: Data) throws -> Range<Int> {
            guard bytes.count != stream.bytes.count else { return range }
            if movedRanges[stream.path] == nil {
                guard let moved = stream.records(in: bytes) else { throw PcbWriteError.unsupported("\(stream.path) cannot be cut into its records after the component move") }
                movedRanges[stream.path] = Dictionary(uniqueKeysWithValues: zip(stream.records.map(\.lowerBound), moved))
            }
            guard let moved = movedRanges[stream.path]?[range.lowerBound] else { throw PcbWriteError.unsupported("record edit on \(stream.path)") }
            return moved
        }
        // pcb-perf P1 (DF-1484): a component move's check and save both encode the changed rows only, as an ordinary edit's (the
        // same code, so the check passes exactly what the save writes). An unchanged row keeps its bytes in the dependency-patched
        // stream (the splice below starts from it), never re-encoded; the save's verification is unchanged.
        let moving = !dependentStreams.isEmpty || outlineSavePlan != nil
        let encodesAll = encodingAll
        let rowwise = rowwise && !encodesAll
        let poolsUntouched = b.contours.sharesStorage(with: old.contours) && b.shapeOutlines.sharesStorage(with: old.shapeOutlines)
        func untouched<S: RowStorage>(_ table: Table<S>, _ baseline: Table<S>, pools: Bool = false) -> Bool {
            !encodesAll && table.sharesContent(with: baseline) && (!pools || poolsUntouched)
        }
        // repour-opt I1: a plain check (no whole-stream renumbering, move or stack edit) reads the last passing check's records
        // (`records`: `memoKey`, `memoRows`) and leaves its own (`memoOut`, kept only when it passes). The memo board is usable
        // when every contour and shape outline it holds reads the same points here (its rows' references passed its check, so
        // they are below its counts).
        let memoized = reusing && checkOnly && !encodesAll && !moving && !stackEdited && polygonMap == nil && componentMap == nil && netMap == nil
        let memo = memoized ? checkMemo.state.withLock { $0 } : PcbCheckMemo.State()
        let memoBoard = memo.board.flatMap { m in
            b.contours.count >= m.contours.count && b.shapeOutlines.count >= m.shapeOutlines.count
                && b.contours.sharesPrefix(with: m.contours) && b.shapeOutlines.sharesPrefix(with: m.shapeOutlines) ? m : nil
        }
        var memoOut: [String: [Int: PcbCheckMemo.Entry]] = [:]
        // `WorkCount.checkEncodes`: each `encode` and `append` call of a check (a memo reuse is not one).
        var checkEncodes = 0
        defer { if checkOnly { WorkCount.record(.checkEncodes, b.document, count: checkEncodes) } }
        // Edited records in source coordinates, applied per stream from the last one so a resized record moves only those after it.
        var replaced: [Int: [(range: Range<Int>, bytes: Data)]] = [:]
        // Structural edits by stream path (plan B1): the removed records' ordinals and the appended records, spliced below.
        var structural: [String: (removed: IndexSet, appended: [Data])] = [:]
        /// `rowwise`: an unchanged row keeps its opened record, after `kept` (its ID and source record bytes) checks it. Only the
        /// slots written since the versions parted (`Table.slotsThatMayDiffer`) are compared: every other slot holds the opened
        /// row, liveness and source record, so an edit costs its own rows (`kept` still visits every live row, in slot order).
        /// `kind` and `append`: a structural edit (a removed or appended row) drops the removed records and encodes each appended
        /// row (`append(slot, row, template row, template record)`) from its template (`structuralTemplate`, a sibling passing
        /// `compatible` whose slot is `eligible`); a table without them refuses it.
        /// repour-opt I1 (`checkMemo`; `memo` is the usable memo board's table): `memoKey` names a kind whose appended records the
        /// memo keeps, giving a slot's one input beyond its row, its template and the pools (the SUBPOLYINDEX ordinal: `append`
        /// reads nothing else); `memoRows` one whose `encode` output the memo keeps for its other rows (`encode` reads only the
        /// row, its opened row and record and the pools, the whole-stream context being the memo's plain one). A slot the memo
        /// holds with the same row, source and liveness (outside `slotsThatMayDiffer`), and for an append the same template and
        /// key, takes the memo's bytes: those the encoder returns for the same inputs.
        func records<S: RowStorage>(_ table: Table<S>, _ baseline: Table<S>, maskSlots: Set<UInt32> = [], skip: Bool? = nil, rowwise: Bool = false,
                                    kept: ((ID<S.Row>, UnsafeRawBufferPointer) throws -> Void)? = nil, encodeSlots: Set<Int> = [],
                                    kind: StructuralKind? = nil, append: ((Int, S.Row, S.Row?, Data?) throws -> Data)? = nil, compatible: (S.Row, S.Row) -> Bool = { _, _ in true },
                                    eligible: (Int) -> Bool = { _ in true }, placement: ((S.Row, S.Row) -> S.Row)? = nil,
                                    memo memoTable: Table<S>? = nil, memoKey: ((Int, S.Row) -> Int?)? = nil, memoRows: Bool = false,
                                    encode: (S.Row, S.Row, inout RecordEncoder) throws -> Void) throws where S.Row: Equatable {
            guard !(skip ?? untouched(table, baseline)) else { return }
            // `encodeSlots`: rows whose record changes with their row unchanged (pads of an edited stack).
            let slots = rowwise ? table.slotsThatMayDiffer(from: baseline, growing: true).map { Array(Set($0).union(encodeSlots)).sorted() } : nil
            // repour-opt I1: the memo's entry of a slot whose row, source and liveness are the memo board's.
            let keeps = memoized && kind != nil && (memoKey != nil || memoRows), entries = kind.flatMap { memo.records[$0.path] } ?? [:]
            let unchanged = keeps ? memoTable.flatMap { m in
                (table.slotCount >= m.slotCount ? table.slotsThatMayDiffer(from: m, growing: true) : m.slotsThatMayDiffer(from: table, growing: true)).map(Set.init)
            } : nil
            func reusable(_ slot: Int) -> PcbCheckMemo.Entry? { unchanged.flatMap { $0.contains(slot) ? nil : entries[slot] } }
            var appended: Set<Int> = []
            if let slots {
                let removed = slots.filter { baseline.isLive($0) && !table.isLive($0) }
                appended = Set(slots.filter { table.isLive($0) && !baseline.isLive($0) })
                if !removed.isEmpty || !appended.isEmpty {
                    guard let kind, let append else { throw PcbWriteError.unsupported("structural table edit") }
                    // DF-1641: beside a component move any structural edit passes: a stream the move patched is spliced from its
                    // bytes (`editingRecords(in:)`), and the pool check below takes the entries appended after the move plan.
                    // The edited Board6 bytes were checked against the opened records' layers only (as `stackLayerRefusal`).
                    guard !stackEdited else { throw PcbWriteError.unsupported(Self.stackStructuralRefusal) }
                    if !removed.isEmpty { try structuralRefusal(kind, removing: removed, connections6Removals: connections6Removals) }
                    let siblings = appended.isEmpty ? TemplateSiblings() : templateSiblings(table, baseline, kind, eligible: eligible)
                    structural[kind.path] = (IndexSet(removed), try appended.sorted().map { slot in
                        let row = table.columns.row(at: slot, document: b.document)
                        let template = structuralTemplate(table, baseline, slot: slot, siblings, compatible, eligible: eligible), key = memoKey?(slot, row)
                        let bytes: Data
                        if memoKey != nil, let entry = reusable(slot), entry.template == template?.slot, entry.ordinal == key {
                            bytes = entry.bytes
                        } else if let template, let src = baseline.source(of: template) {
                            checkEncodes += 1
                            bytes = try append(slot, row, baseline[template]!, kind.leavingUnion(source.streams[Int(src.stream)].bytes.withUnsafeBytes { Data($0[src.range]) }))
                        } else {
                            checkEncodes += 1
                            bytes = try append(slot, row, nil, nil)
                        }
                        if keeps, memoKey != nil { memoOut[kind.path, default: [:]][slot] = PcbCheckMemo.Entry(template: template?.slot, ordinal: key, bytes: bytes) }
                        return bytes
                    })
                }
            } else {
                guard table.slotCount == baseline.slotCount, Array(table.ids) == Array(baseline.ids) else {
                    throw PcbWriteError.unsupported("structural table edit")
                }
            }
            let candidates = slots.map(Set.init)
            let ids = kept == nil ? slots.map { $0.filter { table.isLive($0) && !appended.contains($0) }.map { ID<S.Row>(table.document, UInt32($0))! } } ?? Array(table.ids) : Array(table.ids)
            var keptStream: (index: UInt32, bytes: Data)?  // Debug copies the record cut per `source.streams` read
            func keep(_ id: ID<S.Row>, _ src: SourceRecord) throws {
                guard let kept else { return }
                if keptStream?.index != src.stream { keptStream = (src.stream, source.streams[Int(src.stream)].bytes) }
                try keptStream!.bytes.withUnsafeBytes { try kept(id, UnsafeRawBufferPointer(rebasing: $0[src.range])) }
            }
            for id in ids where !appended.contains(Int(id.slot)) {
                if let candidates, !candidates.contains(Int(id.slot)) { try keep(id, table.source(of: id)!); continue }
                let row = table[id]!, original = baseline[id]!
                // The row checks below hold for an unchanged row, whose record stays as opened; a changed origin falls through.
                if rowwise, row == original, !encodeSlots.contains(Int(id.slot)), let src = table.source(of: id), src == baseline.source(of: id) {
                    try keep(id, src)
                    continue
                }
                // Malformed mask records may hide references to any primitive. DF-1493: a well-formed mask entry (sizes and modes
                // centred on the primitive, no position) keeps a placement-only edit (`placement` gives the row back
                // with the original's placement, a flipped component's child its layer and per-side swaps undone: every other field
                // must be the original's).
                let maskDependent = maskSlots.contains(id.slot) || (!old.maskIssues.isEmpty && row is any PrimitiveRow)
                let unplaced = maskDependent && old.maskIssues.isEmpty && row != original ? placement?(row, original) : nil
                guard !maskDependent || row == original || unplaced == original else { throw PcbWriteError.unsupported("primitive edit with retained mask side-table dependency") }
                if let primitive = row as? any PrimitiveRow, let previous = original as? any PrimitiveRow {
                    let h = primitive.header, oldHeader = previous.header
                    if h.net != oldHeader.net, let id = h.net, (id.document != b.document || b.nets[id] == nil) { throw PcbWriteError.unsupported("invalid net reference") }
                    if h.component != oldHeader.component, let id = h.component, (id.document != b.document || b.components[id] == nil) { throw PcbWriteError.unsupported("invalid component reference") }
                    if h.polygon != oldHeader.polygon, let id = h.polygon, (id.document != b.document || (!id.isBoardOutline && b.polygons[id] == nil)) { throw PcbWriteError.unsupported("invalid polygon reference") }
                    // The edited Board6 bytes were checked against the opened records' layers (`applying(_:)`), not moved ones.
                    // poly-mirror U2a: a flipped component's child takes its flip partner (outer, overlay, mask, paste or paired
                    // mechanical layers: a flip refuses inner ones, and a stack edit adds or removes only inner layers).
                    if stackEdited, h.layer != oldHeader.layer {
                        var back = h
                        guard unflipped(&back, oldHeader), back.layer == oldHeader.layer else { throw PcbWriteError.unsupported(Self.stackLayerRefusal) }
                    }
                }
                guard let src = table.source(of: id), src == baseline.source(of: id) else {
                    throw PcbWriteError.unsupported("record origin changed")
                }
                let stream = source.streams[Int(src.stream)]
                let originalBytes = stream.bytes.withUnsafeBytes { Data($0[src.range]) }
                let input = try streams[stream.path].map { Data($0[try savedRange(stream, src.range, in: $0)]) } ?? originalBytes
                var record = RecordEncoder(bytes: input)
                if memoRows, !maskDependent, let entry = reusable(Int(id.slot)) {
                    record.bytes = entry.bytes
                } else {
                    checkEncodes += 1
                    try encode(row, original, &record)
                }
                if keeps, memoRows, !maskDependent, let kind { memoOut[kind.path, default: [:]][Int(id.slot)] = PcbCheckMemo.Entry(template: nil, ordinal: nil, bytes: record.bytes) }
                // Also catches stack/pool edits and opaque dependency patches with an unchanged row; a placement-only edit must give
                // back the stored bytes once encoded with the original placement.
                if maskDependent, record.bytes != originalBytes {
                    var check = RecordEncoder(bytes: input)
                    if let unplaced { try encode(unplaced, original, &check) }
                    guard unplaced != nil, check.bytes == originalBytes else { throw PcbWriteError.unsupported("primitive bytes changed with retained mask side-table dependency") }
                }
                exclusions += record.propertyExclusions.map { (stream.path, src.range.lowerBound + $0.lowerBound..<src.range.lowerBound + $0.upperBound) }
                if record.bytes != originalBytes {
                    // DF-1573: a resized record splices at its opened range in a stream no component move patched, else at its
                    // range in the move's bytes (`savedRange`, DF-1495): a text, pad designator, component or polygon edit of any
                    // length saves beside a move, in either order.
                    replaced[Int(src.stream), default: []].append((src.range, record.bytes))
                }
            }
        }
        func unchanged<S: RowStorage>(_ table: Table<S>, _ baseline: Table<S>) throws where S.Row: Equatable {
            guard !table.sharesContent(with: baseline) else { return }
            guard table.slotCount == baseline.slotCount, Array(table.ids) == Array(baseline.ids), table.ids.allSatisfy({ table[$0] == baseline[$0] }) else {
                throw PcbWriteError.unsupported("unsupported field or structural edit")
            }
        }
        // DF-1493: each kind's `placement` gives a mask-dependent row back with the original's placement fields (as
        // `ComponentPlacement.place` writes them) and, for a child of a flipped component, its layer and per-side swaps undone.
        try records(b.tracks, old.tracks, maskSlots: Set(old.primitiveMasks["Track", default: [:]].keys), rowwise: rowwise, kind: .tracks,
                    append: { _, r, o, raw in try PcbRecordCodec.track(r, original: o, raw: raw) },
                    placement: { r, o in var p = r; (p.startX, p.startY, p.endX, p.endY) = (o.startX, o.startY, o.endX, o.endY); _ = unflipped(&p.header, o.header); return p }) { r, o, e in
            e.bytes = try PcbRecordCodec.track(r, original: o, raw: e.bytes, mode: .preserving)
        }
        try records(b.arcs, old.arcs, maskSlots: Set(old.primitiveMasks["Arc", default: [:]].keys), rowwise: rowwise, kind: .arcs,
                    append: { _, r, o, raw in try PcbRecordCodec.arc(r, original: o, raw: raw) },
                    placement: { r, o in var p = r; (p.centerX, p.centerY, p.startAngle, p.endAngle) = (o.centerX, o.centerY, o.startAngle, o.endAngle); _ = unflipped(&p.header, o.header); return p }) { r, o, e in
            e.bytes = try PcbRecordCodec.arc(r, original: o, raw: e.bytes, mode: .preserving)
        }
        try records(b.vias, old.vias, maskSlots: Set(old.primitiveMasks["Via", default: [:]].keys), rowwise: rowwise, kind: .vias,
                    append: { _, r, o, raw in try PcbRecordCodec.via(r, original: o, raw: raw) },
                    compatible: { $0.nativeStackMode == $1.nativeStackMode && $0.removedLands == $1.removedLands },
                    placement: { r, o in
            var p = r; (p.x, p.y) = (o.x, o.y)
            if unflipped(&p.header, o.header) {
                p.header.flags = MoveComponent.sidesSwapped(p.header.flags)
                if p.mask?.linked == true, let back = p.mask?.bottomSolder, let front = p.mask?.solder { p.mask?.solder = back; p.mask?.bottomSolder = front }
            }
            return p
        }) { r, o, e in
            guard !stackEdited || (r.startLayer == o.startLayer && r.endLayer == o.endLayer) else { throw PcbWriteError.unsupported(Self.stackLayerRefusal) }
            e.bytes = try PcbRecordCodec.via(r, original: o, raw: e.bytes, mode: .preserving)
        }
        try records(b.fills, old.fills, maskSlots: Set(old.primitiveMasks["Fill", default: [:]].keys), rowwise: rowwise, kind: .fills,
                    append: { _, r, o, raw in try PcbRecordCodec.fill(r, original: o, raw: raw) },
                    placement: { r, o in var p = r; (p.x1, p.y1, p.x2, p.y2, p.rotation) = (o.x1, o.y1, o.x2, o.y2, o.rotation); _ = unflipped(&p.header, o.header); return p }) { r, o, e in
            e.bytes = try PcbRecordCodec.fill(r, original: o, raw: e.bytes, mode: .preserving)
        }
        // A stack edit re-encodes the pads using an edited stack (sub-block 6), rows unchanged; the other pads keep their records.
        // An appended pad clones a sibling with a stack block exactly when it has a stack (the codec writes its stack, maybe an
        // appended one, into that block) and with the same mask fields (none, or with or without the from-hole byte @125: the
        // codec keeps the template's field layout); a placed pad with no such sibling takes the minimal form. The stack count
        // guard below checks the appended stacks. t21-ecofirst: with no such sibling, a pad placed from a PcbLib clones its own
        // library record (`Board.padRecords`): its stack block and mask fields are its own form.
        try records(b.pads, old.pads, maskSlots: Set(old.customMaskShapes.keys).union(old.primitiveMasks["Pad", default: [:]].keys), skip: untouched(b.pads, old.pads) && b.padStacks == old.padStacks,
                    rowwise: rowwise, encodeSlots: Set(padSlotsWithEditedStacks()), kind: .pads,
                    append: { slot, r, o, raw in
            let library = raw == nil ? b.padRecords[UInt32(slot)] : nil
            return try PcbRecordCodec.pad(r, original: library?.row ?? o, raw: library.map { StructuralKind.pads.leavingUnion($0.bytes) } ?? raw,
                                          stacks: b.padStacks, originalStacks: old.padStacks)
        },
                    compatible: { ($0.stack == nil) == ($1.stack == nil) && ($0.mask == nil) == ($1.mask == nil) && ($0.mask?.fromHole == nil) == ($1.mask?.fromHole == nil) },
                    placement: { r, o in
            var p = r; p.x = o.x; p.y = o.y; p.rotation = o.rotation
            if unflipped(&p.header, o.header) {
                p.header.flags = MoveComponent.sidesSwapped(p.header.flags)
                if p.stackMode == 1 { swap(&p.top, &p.bottom) }
            }
            return p
        }) { r, o, e in
            if r.designator != o.designator, let reason = padNameReference(o.designator) { throw PcbWriteError.unsupported(reason) }
            e.bytes = try PcbRecordCodec.pad(r, original: o, raw: e.bytes, stacks: b.padStacks, originalStacks: old.padStacks, mode: .preserving)
        }
        let wideSource = untouched(b.texts, old.texts) ? nil : source.streams.first(where: { $0.path.caseInsensitiveCompare("WideStrings6/Data") == .orderedSame })
        let wideIndices = Set(wideSource?.records.map { range in wideSource!.bytes.withUnsafeBytes { $0.le(range.lowerBound, Int32.self) } } ?? [])
        var wideEdits: [Int32: String] = [:]
        let storedWideIndex = Self.storedWideIndex
        // Appended texts whose template has a wide entry: each gets its own new entry (`wideAppends`), the others index -1.
        let wideAppends = wideSource == nil ? [] : self.wideAppends()
        let wideAppended = Dictionary(uniqueKeysWithValues: wideAppends.map { ($0.slot, $0.index) })
        /// Whether the text at `index` has a WideStrings6 entry, which then saves `text`: every text sharing it, unchanged ones
        /// too, must hold the same.
        func wideEntry(_ index: Int32, _ text: String) throws -> Bool {
            guard index >= 0, wideIndices.contains(index) else { return false }
            if let other = wideEdits[index], other != text { throw PcbWriteError.unsupported("conflicting shared text edit") }
            wideEdits[index] = text
            return true
        }
        // An unchanged text's row is read only when it has a wide entry (`wideEntry` ignores the others).
        try records(b.texts, old.texts, rowwise: rowwise, kept: { id, record in
            let index = storedWideIndex(record)
            if index >= 0, wideIndices.contains(index) { _ = try wideEntry(index, b.texts.columns.text[Int(id.slot)]) }
        }, kind: .texts, append: { slot, r, o, raw in
            // The 8-bit copy is lossy only when the new entry carries the text; a clone never keeps its template's index. A framed
            // or inverted text clones a template with the same box (`textTemplate`), whose box bytes the codec keeps (DF-832);
            // without such a template it clones its own PcbLib record (`Board.textRecords`, B1929), else refuses.
            let boxed = r.frame != nil || r.inverted != nil
            let library = raw == nil ? b.textRecords[UInt32(slot)] : nil
            let (o, raw) = library.map { ($0.row, StructuralKind.texts.leavingUnion($0.bytes)) } ?? (o, raw)
            guard !boxed || (o != nil && raw != nil) else { throw PcbWriteError.unsupported(Self.framedTextRefusal) }
            if let index = wideAppended[slot] { return try PcbRecordCodec.text(r, original: o, raw: raw, string: r.text, lossy: true, wideIndex: index, keepingBox: boxed) }
            let indexed = raw.map { $0.withUnsafeBytes(storedWideIndex) >= 0 } ?? false
            return try PcbRecordCodec.text(r, original: o, raw: raw, string: r.text, wideIndex: indexed ? -1 : nil, keepingBox: boxed)
        }, compatible: Self.textTemplate) { r, o, e in
            let wideIndex = e.bytes.withUnsafeBytes(storedWideIndex)
            var string: String?
            if try wideEntry(wideIndex, r.text) {
                if r.text != o.text { string = r.text }
            } else {
                guard wideIndex < 0 || r.text == o.text else { throw PcbWriteError.unsupported("unresolved wide text edit") }
                string = r.text
            }
            e.bytes = try PcbRecordCodec.text(r, original: o, raw: e.bytes, string: string, mode: .preserving)
        }
        if !wideEdits.isEmpty || !wideAppends.isEmpty {
            guard let stream = wideSource else { throw PcbWriteError.unsupported("missing wide text stream") }
            var bytes = stream.bytes.withUnsafeBytes { Data($0) }
            var found: Set<Int32> = []
            // From the last entry, so a resized one moves only the entries after it.
            for range in stream.records.reversed() {
                let index = bytes.withUnsafeBytes { $0.le(range.lowerBound, Int32.self) }
                guard let text = wideEdits[index] else { continue }
                found.insert(index)
                let units = Array(text.utf16)
                let stored = bytes.withUnsafeBytes { utf16(UnsafeRawBufferPointer(rebasing: $0[range.lowerBound + 8..<range.upperBound])) }
                if units.count != stored.utf16.count {
                    // Index, byte length L with the terminator, UTF-16LE + `00 00`; no bytes when L = 2. Only an entry
                    // holding exactly its string is rebuilt.
                    let length = bytes.withUnsafeBytes { Int($0.le(range.lowerBound + 4, UInt32.self)) }
                    guard length == 2 * stored.utf16.count + 2 else { throw PcbWriteError.unsupported("wide text entry layout") }
                    let string = units.isEmpty ? Data() : (units + [0]).reduce(into: Data()) { $0 += libraryLE($1) }
                    bytes.replaceSubrange(range.lowerBound + 4..<range.upperBound, with: libraryLE(UInt32(2 * units.count + 2)) + string)
                    continue
                }
                // In place (one `replaceSubrange` per unit of every shared text cost Debug tens of ms on a large board).
                bytes.withUnsafeMutableBytes { raw in
                    var i = 0
                    while i < units.count { raw.storeBytes(of: units[i].littleEndian, toByteOffset: range.lowerBound + 8 + i * 2, as: UInt16.self); i += 1 }
                }
            }
            guard found == Set(wideEdits.keys) else { throw PcbWriteError.unsupported("unresolved wide text index") }
            // New entries at the end (their Header count is `structuralSideStreams`'); a removed text keeps its entry.
            for (slot, index) in wideAppends { bytes += Self.wideEntry(index, b.texts.columns.text[slot]) }
            let original = stream.bytes.withUnsafeBytes { Data($0) }
            if bytes != original { streams[stream.path] = bytes }
        }
        // The physical designator is the owned designator text (SOURCEDESIGNATOR without one); no edit path renames it.
        let designatorTexts = b.designatorTexts()
        for id in b.components.ids {
            let c = b.components[id]!
            guard c.designator == designatorTexts[id.slot] ?? c.sourceDesignator else {
                throw PcbWriteError.unsupported("component designator \(c.designator) differs from its designator text")
            }
        }
        // A side change is a flip: every child of the original board must have the layer (and the encoded per-side swaps) the flip
        // gives it (`ComponentPlacement`); geometry is not re-verified (a raw geometry edit is an ordinary primitive edit).
        for id in b.components.ids {
            guard let o = old.components[id], o.layer != b.components[id]!.layer else { continue }
            guard [PcbLayer.top, .bottom].contains(o.layer), b.components[id]!.layer == (o.layer == .top ? .bottom : .top), let pairs = mechanicalPairs(),
                  let t = try? ComponentPlacement(o, dx: 0, dy: 0, degrees: 0, flip: true, pairs: pairs) else { throw PcbWriteError.unsupported("component layer change") }
            func flipped<S: RowStorage>(_ table: Table<S>, _ original: Table<S>, same: (S.Row, S.Row) -> Bool = { _, _ in true }) -> Bool where S.Row: PrimitiveRow {
                original.ids.allSatisfy { i in
                    let was = original[i]!
                    guard was.header.component == id else { return true }
                    guard let now = table[i], let layer = try? t.layer(was.header.layer) else { return false }
                    return now.header.layer == layer && same(was, now)
                }
            }
            // Tent / test-point flags (0x20..0x100) and via per-side expansions are ordinary writable fields: the flip check leaves them
            // free (`MoveComponent` still swaps them).
            // A stack mode change (`#pad-hole-stack`) rewrote the parts: it passes only with equal top, middle and bottom parts before
            // and after (nothing to swap); a Top-Middle-Bottom pad otherwise shows the swap.
            func uniform(_ p: Pad) -> Bool { p.top == p.middle && p.middle == p.bottom }
            guard flipped(b.pads, old.pads, same: { $0.stackMode != $1.stackMode ? uniform($0) && uniform($1) : $0.stackMode != 1 || ($0.top == $1.bottom && $0.bottom == $1.top) }), flipped(b.tracks, old.tracks), flipped(b.arcs, old.arcs),
                  flipped(b.vias, old.vias),
                  flipped(b.fills, old.fills), flipped(b.texts, old.texts, same: { $0.mirrored != $1.mirrored }),
                  flipped(b.regions, old.regions, same: { $1.layerByte == (try? t.layer($0.header.layer))?.legacyByte || $0.header.layer == $1.header.layer }),
                  flipped(b.shapeBasedRegions, old.shapeBasedRegions, same: { $1.layerByte == (try? t.layer($0.header.layer))?.legacyByte || $0.header.layer == $1.header.layer }),
                  flipped(b.bodies, old.bodies, same: { $1.layerByte == (try? t.layer($0.header.layer))?.legacyByte || $0.header.layer == $1.header.layer }) else {
                throw PcbWriteError.unsupported("component layer change")
            }
        }
        // eco-place E3: a placed component appends its record (`placedComponentRecord`, PcbPreservingWriter+Place); DF-1232 removes them.
        if !savesComponentRemoveAndPlaceAtOpen, let c = ordinalChanges(of: .components), c.removes, !c.appended.isEmpty {
            throw PcbWriteError.unsupported(Self.placedWithRemovalRefusal)
        }
        try records(b.components, old.components, rowwise: rowwise, kind: .components,
                    append: { slot, r, o, raw in try placedComponentRecord(r, template: o, raw: raw, pasted: b.placedComponentRecords[UInt32(slot)]) },
                    eligible: { [template = componentTemplate()] in $0 == template }) { r, o, e in
            guard r.sourceDescription == o.sourceDescription, r.height == o.height else {
                throw PcbWriteError.unsupported("component output metadata edits")
            }
            let sides = [PcbLayer.top, .bottom]
            guard r.layer == o.layer || (sides.contains(r.layer) && sides.contains(o.layer)) else { throw PcbWriteError.unsupported("component layer change") }
            if r.uniqueID != o.uniqueID {
                guard !source.streams.contains(where: { $0.path.caseInsensitiveCompare("PrimitiveParameters/Data") == .orderedSame && $0.bytes.count > 0 }) else {
                    throw PcbWriteError.unsupported("component identity has opaque parameter dependencies")
                }
            }
            e.payload = 4
            if r.layer != o.layer, e.bytes.withUnsafeBytes({ Values(e.propertyBytes($0), ["LAYER"])[0] }) == nil { throw PcbWriteError.unsupported("missing component layer property") }
            try e.layerProperty("LAYER", value: r.layer, resizable: true)
            // DF-1495: a moved origin whose token gets longer (9998.8307mil to 10008.8307mil) resizes the record, as its body's does.
            try e.coordinateProperty("X", value: r.x, original: o.x, resizable: true)
            try e.coordinateProperty("Y", value: r.y, original: o.y, resizable: true)
            try e.numericProperty("ROTATION", value: r.rotation, original: o.rotation)
            for (key, value, original) in [("NAMEON", r.nameVisible, o.nameVisible), ("COMMENTON", r.commentVisible, o.commentVisible)] as [(StaticString, Bool, Bool)] {
                let pick = e.bytes.withUnsafeBytes { Values(e.propertyBytes($0), [key])[0] }
                if let pick { try e.booleanProperty(pick.range, value: value, resizable: true) }
                else if value != original { throw PcbWriteError.unsupported("missing component visibility property") }
            }
            // A changed lock is only rewritten where the record stores it (TRUE/FALSE resize the record), never inserted.
            for (key, value, original) in [("LOCKED", r.locked, o.locked), ("PRIMITIVELOCK", r.primitivesLocked, o.primitivesLocked)] as [(StaticString, Bool, Bool)] where value != original {
                let pick = e.bytes.withUnsafeBytes { Values(e.propertyBytes($0), [key])[0] }
                guard let pick else { throw PcbWriteError.unsupported("missing component lock property") }
                // `booleanProperty` keeps a noncanonical false spelling as it is: a changed lock needs a T/F or TRUE/FALSE token.
                let token = String(decoding: e.bytes[e.payload + pick.range.lowerBound..<e.payload + pick.range.upperBound], as: UTF8.self).uppercased()
                guard ["T", "F", "TRUE", "FALSE"].contains(token) else { throw PcbWriteError.unsupported("noncanonical component lock property") }
                try e.booleanProperty(pick.range, value: value, resizable: true)
            }
            // DF-1231: a designator or comment dragged alone sets its auto position to 0 (Manual) where the record stores it (a digit,
            // the same size); an absent key already reads 0.
            for (key, value, original) in [("NAMEAUTOPOSITION", r.nameAutoPosition, o.nameAutoPosition), ("COMMENTAUTOPOSITION", r.commentAutoPosition, o.commentAutoPosition)] as [(StaticString, Int, Int)] where value != original {
                let pick = e.bytes.withUnsafeBytes { Values(e.propertyBytes($0), [key])[0] }
                guard let pick else { throw PcbWriteError.unsupported("missing component auto position property") }
                try e.stringProperty(pick, value: String(value))
            }
            for (key, value, original) in [("SOURCEDESIGNATOR", r.sourceDesignator, o.sourceDesignator), ("PATTERN", r.pattern, o.pattern), ("UNIQUEID", r.uniqueID, o.uniqueID)] as [(StaticString, String, String)] {
                if value != original, key.description == "PATTERN" { continue }  // eco-place E3 P3: resized below
                try e.stringProperty(key, value: value, optional: value == original)
            }
            // ECO E2 relink: a SOURCEUNIQUEID of another length behind `savesEcoChanges`, the record resized.
            if r.sourceUniqueID != o.sourceUniqueID, r.sourceUniqueID.utf8.count != o.sourceUniqueID.utf8.count {
                guard savesEcoChangesAtOpen else { throw PcbWriteError.unsupported(Self.ecoChangeRefusal) }
                e.bytes = try Self.editedRecord(e.bytes, set: [("SOURCEUNIQUEID", r.sourceUniqueID)])
            } else {
                try e.stringProperty("SOURCEUNIQUEID", value: r.sourceUniqueID, optional: r.sourceUniqueID == o.sourceUniqueID)
            }
            if r.pattern != o.pattern { e.bytes = try changedPatternRecord(e.bytes, pattern: r.pattern) }
            if r.kind != o.kind { e.bytes = try Self.kindRecord(e.bytes, r.kind) }
        }
        /// `PcbRecordCodec.outlines` over this board's pools (references checked first). `resizable`: a region's outline may
        /// change its vertex count (record resized, count updated; poly-mirror U2c: beside a component move too, spliced as DF-1573).
        func outlines(_ e: inout RecordEncoder, plain: Range<UInt32>?, shape: UInt32?, holes: Range<UInt32>, resizable: Bool = false) throws {
            if let plain, (plain.isEmpty || plain.upperBound > UInt32(b.contours.count)) { throw PcbWriteError.unsupported("invalid contour reference") }
            if let shape, shape >= UInt32(b.shapeOutlines.count) { throw PcbWriteError.unsupported("invalid shape outline reference") }
            guard holes.upperBound <= UInt32(b.contours.count) else { throw PcbWriteError.unsupported("invalid hole reference") }
            try PcbRecordCodec.outlines(&e, plain: plain.map { b.contours[$0.lowerBound] }, shape: shape.map { b.shapeOutlines[$0] }, holes: holes.map { b.contours[$0] },
                                        resizable: resizable)
        }
        func sameContours(_ lhs: Range<UInt32>, in left: Board, _ rhs: Range<UInt32>, in right: Board) -> Bool {
            lhs.map { Array(left.contours[$0]) } == rhs.map { Array(right.contours[$0]) }
        }
        let regionsUntouched = untouched(b.regions, old.regions) && untouched(b.shapeBasedRegions, old.shapeBasedRegions)
        for id in b.regions.ids where !regionsUntouched {
            if let counterpart = ShapeBasedRegionID(b.document, id.slot), let plain = b.regions[id], let shape = b.shapeBasedRegions[counterpart],
               let oldPlain = old.regions[id], let oldShape = old.shapeBasedRegions[counterpart],
               (plain.kind != oldPlain.kind || shape.kind != oldShape.kind), plain.kind != shape.kind {
                throw PcbWriteError.unsupported("paired region kind mismatch")
            }
        }
        // Region adds and removes (the twin rule, DF-754): Regions6 and ShapeBasedRegions6 hold the same regions slot by slot, so
        // both change together and one ordinal map serves both; a pour piece is its pour's (repoured in Altium, 1f's policy).
        if !regionsUntouched {
            let plain = Self.ordinalChanges(b.regions, old.regions), shaped = Self.ordinalChanges(b.shapeBasedRegions, old.shapeBasedRegions)
            if let changes = plain ?? shaped {
                guard old.regions.slotCount == old.shapeBasedRegions.slotCount, plain == shaped else { throw PcbWriteError.unsupported(Self.regionTwinRefusal) }
                // R2b: an appended piece of a live pour passes (that pour is repoured, `repouredPolygons`).
                let pieces = changes.appended.contains { b.regions.columns.row(at: $0, document: b.document).header.polygon.map { !repoured.contains(Int($0.slot)) } == true }
                    // C2b: a removed piece of a polygon saved moved or reshaped in this save passes (the polygon is unpoured), and
                    // one of a deleted polygon (DF-1253) or of a repoured pour (R2b).
                    || changes.map.indices.contains { changes.map[$0] == nil && old.regions.columns.row(at: $0, document: old.document).header.polygon.map {
                        !savedPolygons.contains(Int($0.slot)) && !deletedPolygon($0) && !repoured.contains(Int($0.slot)) } == true }
                // R2b: an opened piece of a repoured pour still live would overlap the new ones.
                let kept = !repoured.isEmpty && (0..<old.regions.slotCount).contains { s in
                    old.regions.isLive(s) && b.regions.isLive(s) && old.regions.columns.row(at: s, document: old.document).header.polygon.map { repoured.contains(Int($0.slot)) } == true
                }
                guard !pieces, !kept else { throw PcbWriteError.unsupported(Self.pourPieceRefusal) }
            }
        }
        // R3b: so does an opened track, arc or fill of a repoured pour still live (a hatched pour's old tracks).
        func keeps<S: PrimitiveStorage>(_ table: Table<S>, _ baseline: Table<S>) -> Bool {
            (0..<baseline.slotCount).contains { s in
                baseline.isLive(s) && table.isLive(s) && baseline.columns.row(at: s, document: old.document).header.polygon.map { repoured.contains(Int($0.slot)) } == true
            }
        }
        // DF-1686: and a removed track, arc or fill of a live pour not saved, deleted or repoured, as a region above (a repour that
        // rebuilds no track appends none, so its pour is not in `repoured`).
        func drops<S: PrimitiveStorage>(_ table: Table<S>, _ baseline: Table<S>) -> Bool {
            guard let changes = Self.ordinalChanges(table, baseline) else { return false }
            return changes.map.indices.contains { changes.map[$0] == nil && baseline.columns.row(at: $0, document: old.document).header.polygon.map {
                b.polygons.isLive(Int($0.slot)) && !savedPolygons.contains(Int($0.slot)) && !deletedPolygon($0) && !repoured.contains(Int($0.slot)) } == true }
        }
        if !repoured.isEmpty, keeps(b.tracks, old.tracks) || keeps(b.arcs, old.arcs) || keeps(b.fills, old.fills) { throw PcbWriteError.unsupported(Self.pourPieceRefusal) }
        if drops(b.tracks, old.tracks) || drops(b.arcs, old.arcs) || drops(b.fills, old.fills) { throw PcbWriteError.unsupported(Self.pourPieceRefusal) }
        // Region outline edits (`setRegionOutline`) save when every region whose outline changed keeps its opened holes and its two
        // saved outlines agree (`regionOutlineSavable`). poly-mirror U2c: beside a component move too (before or after it, one pool
        // write: the edit's entries are the plan's or appended past them, checked below); a component's region then changed only
        // as the move placed it (its rows and their pool entries the plan's at the same slot). Lazy: computed at the first
        // unplanned outline change or pool growth past the plan (a move's own save never reads it).
        lazy var regionOutlinesSavable = !regionsUntouched
            && (0..<max(b.regions.slotCount, b.shapeBasedRegions.slotCount)).allSatisfy { s in
                func changed<S: RowStorage>(_ table: Table<S>, _ baseline: Table<S>, in base: Board, _ pools: (S.Row, S.Row) -> Bool) -> Bool {
                    s < table.slotCount && s < baseline.slotCount && table.isLive(s) && baseline.isLive(s)
                        && !pools(table.columns.row(at: s, document: b.document), baseline.columns.row(at: s, document: base.document))
                }
                func plainSame(_ base: Board) -> (Region, Region) -> Bool {
                    { r, o in r.contours.upperBound <= UInt32(b.contours.count) && sameContours(r.contours, in: b, o.contours, in: base) }
                }
                func shapeSame(_ base: Board) -> (ShapeBasedRegion, ShapeBasedRegion) -> Bool {
                    { r, o in
                        r.outline < UInt32(b.shapeOutlines.count) && r.holes.upperBound <= UInt32(b.contours.count)
                            && b.shapeOutlines[r.outline] == base.shapeOutlines[o.outline] && sameContours(r.holes, in: b, o.holes, in: base)
                    }
                }
                guard changed(b.regions, old.regions, in: old, plainSame(old)) || changed(b.shapeBasedRegions, old.shapeBasedRegions, in: old, shapeSame(old)) else { return true }
                if b.regionOutlineSavable(s, opened: old) && regionRecordRefusal(UInt32(s), outlines: false) == nil { return true }
                guard let plan = outlineSavePlan else { return false }
                // The plan's row at the slot (live there, equal, the same pool contents), else not moved by the plan.
                func planned<S: RowStorage>(_ table: Table<S>, _ target: Table<S>, _ same: (S.Row, S.Row) -> Bool) -> Bool where S.Row: Equatable {
                    !(s < table.slotCount && table.isLive(s)) || (s < target.slotCount && target.isLive(s) && {
                        let r = table.columns.row(at: s, document: b.document), p = target.columns.row(at: s, document: plan.document)
                        return r == p && same(r, p)
                    }())
                }
                let owned = (b.regions.isLive(s) ? b.regions.columns.row(at: s, document: b.document).header.component : nil) != nil
                    || (b.shapeBasedRegions.isLive(s) ? b.shapeBasedRegions.columns.row(at: s, document: b.document).header.component : nil) != nil
                return owned && planned(b.regions, plan.regions, plainSame(plan)) && planned(b.shapeBasedRegions, plan.shapeBasedRegions, shapeSame(plan))
            }
        // `planned`: a component's row the move placed (the plan's, its pool entries too); a free row is always checked.
        func outlineChange(planned: Bool, _ what: String) throws {
            guard !planned, !regionOutlinesSavable else { return }
            throw PcbWriteError.unsupported("\(what) outline change has no checked dependency plan")
        }
        // An appended region clones a free region on its layer (`regionRecordRefusal` of the opened row nil: no cutout, pad shape,
        // text outline or union record; a removed one too, for a replacement) or takes the minimal form; a row not read from a file
        // takes the template's layer byte, which the reopen reads.
        var opened = self
        opened.board = old
        // R2b: a repoured pour's new piece clones an opened pour piece (its delta's `like`: the pour's removed piece) and a free
        // region never does (`sameLayer` matches pieces with pieces).
        let freeRegion = { (slot: Int) in
            opened.regionRecordRefusal(UInt32(slot)) == nil || (!repoured.isEmpty && old.regions.isLive(slot) && old.regions.columns.row(at: slot, document: old.document).header.polygon != nil)
        }
        func sameLayer(_ header: PrimitiveHeader, _ byte: UInt8?, _ template: PrimitiveHeader, _ templateByte: UInt8?) -> Bool {
            header.layer == template.layer && (byte == nil || byte == templateByte) && (header.polygon == nil) == (template.polygon == nil)
        }
        // R2b: a repoured pour's appended pieces take SUBPOLYINDEX 0..n-1 in slot order (Regions6 and its twin alike: same slots).
        // repour-opt I1: the appended Regions6 slots by pour, listed once per check (the ordinal also keys the memo); `numbered`
        // once scanned every slot below each piece.
        let pieceSlots = repoured.isEmpty || regionsUntouched ? [:] : Dictionary(grouping: (0..<b.regions.slotCount).filter { b.regions.isLive($0) && !old.regions.isLive($0) }) {
            b.regions.columns.row(at: $0, document: b.document).header.polygon
        }
        func subPolyOrdinal(_ slot: Int, _ polygon: PolygonID?) -> Int? {
            guard let polygon, repoured.contains(Int(polygon.slot)) else { return nil }
            return pieceSlots[polygon]?.prefix { $0 < slot }.count ?? 0
        }
        func numbered(_ slot: Int, _ polygon: PolygonID?, _ record: Data) throws -> Data {
            guard let ordinal = subPolyOrdinal(slot, polygon) else { return record }
            var e = RecordEncoder(bytes: record)
            try e.outlineSubPolyIndex(ordinal)
            return e.bytes
        }
        try records(b.regions, old.regions, maskSlots: Set(old.primitiveMasks["Region", default: [:]].keys), skip: untouched(b.regions, old.regions, pools: true), rowwise: rowwise, kind: .regions,
                    append: { slot, r, o, raw in
            var r = r
            if r.layerByte == nil { r.layerByte = o?.layerByte }
            guard !r.contours.isEmpty, r.contours.upperBound <= UInt32(b.contours.count) else { throw PcbWriteError.unsupported("invalid region contour reference") }
            return try numbered(slot, r.header.polygon, try PcbRecordCodec.region(r, original: o, raw: raw, outline: b.contours[r.contours.lowerBound], holes: r.contours.dropFirst().map { b.contours[$0] }))
        }, compatible: { sameLayer($0.header, $0.layerByte, $1.header, $1.layerByte) }, eligible: freeRegion,
           placement: { r, o in var p = r; p.contours = o.contours; if unflipped(&p.header, o.header) { p.layerByte = o.layerByte }; return p },
           memo: memoBoard?.regions, memoKey: { slot, r in subPolyOrdinal(slot, r.header.polygon) }) { r, o, e in
            guard !r.contours.isEmpty, r.contours.upperBound <= UInt32(b.contours.count) else { throw PcbWriteError.unsupported("invalid region contour reference") }
            guard r.layerByte == o.layerByte || Self.flippedOutline(r.header, r.layerByte, o.header) else { throw PcbWriteError.unsupported("region layer byte change") }
            if !sameContours(r.contours,in:b,o.contours,in:old) {
                try outlineChange(planned: r.header.component != nil && outlineSavePlan.map { plan in
                    plan.regions.ids.contains(where: { plan.regions[$0] == r && sameContours(r.contours,in:b,r.contours,in:plan) })
                } ?? false, "region")
            }
            // DF-72: a text outline follows the move or turn (else refused).
            let raw = try PcbRecordCodec.textOutlineCarried(e.bytes, to: Array(b.contours[r.contours.lowerBound]))
            e.bytes = try PcbRecordCodec.region(r, original: o, raw: raw, outline: b.contours[r.contours.lowerBound], holes: r.contours.dropFirst().map { b.contours[$0] },
                                                mode: .preserving)
        }
        try records(b.shapeBasedRegions, old.shapeBasedRegions, maskSlots: Set(old.primitiveMasks["Region", default: [:]].keys), skip: untouched(b.shapeBasedRegions, old.shapeBasedRegions, pools: true),
                    rowwise: rowwise, kind: .shapeBasedRegions, append: { slot, r, o, raw in
            var r = r
            if r.layerByte == nil { r.layerByte = o?.layerByte }
            guard r.outline < UInt32(b.shapeOutlines.count), r.holes.upperBound <= UInt32(b.contours.count) else { throw PcbWriteError.unsupported("invalid shape pool reference") }
            return try numbered(slot, r.header.polygon, try PcbRecordCodec.shapeRegion(r, original: o, raw: raw, outline: b.shapeOutlines[r.outline], holes: r.holes.map { b.contours[$0] }))
        }, compatible: { sameLayer($0.header, $0.layerByte, $1.header, $1.layerByte) }, eligible: freeRegion,
           placement: { r, o in var p = r; (p.outline, p.holes) = (o.outline, o.holes); if unflipped(&p.header, o.header) { p.layerByte = o.layerByte }; return p },
           memo: memoBoard?.shapeBasedRegions, memoKey: { slot, r in subPolyOrdinal(slot, r.header.polygon) }) { r, o, e in
            guard r.layerByte == o.layerByte || Self.flippedOutline(r.header, r.layerByte, o.header) else { throw PcbWriteError.unsupported("shape region layer byte change") }
            try e.outlineLayer(r.header.layer, byte: r.layerByte, resizable: true)
            try e.outlineKind(r.kind, original: o.kind)
            guard r.outline < UInt32(b.shapeOutlines.count), r.holes.upperBound <= UInt32(b.contours.count) else { throw PcbWriteError.unsupported("invalid shape pool reference") }
            if b.shapeOutlines[r.outline] != old.shapeOutlines[o.outline] || !sameContours(r.holes,in:b,o.holes,in:old) {
                try outlineChange(planned: r.header.component != nil && outlineSavePlan.map { plan in
                    plan.shapeBasedRegions.ids.contains(where: { plan.shapeBasedRegions[$0] == r && plan.shapeOutlines[r.outline] == b.shapeOutlines[r.outline] && sameContours(r.holes,in:b,r.holes,in:plan) })
                } ?? false, "shape")
            }
            e.bytes = try PcbRecordCodec.textOutlineCarried(e.bytes, shape: true, to: b.shapeOutlines[r.outline].map { ContourPoint(x: $0.x, y: $0.y) })
            try e.header(Self.outlineHeader(r.header, o.header), original: o.header)
            try outlines(&e, plain: nil, shape: r.outline, holes: r.holes, resizable: true)
        }
        // DF-1232: a deleted component's bodies are a structural removal (rowwise, as the other kinds), and a move (DF-1484)
        // encodes its moved bodies only; other body edits keep the whole walk.
        // When the contour pool only grew (the opened prefix reads the same points) and no body slot was added or
        // removed, an unchanged body row reads unchanged points, so it keeps its record (rowwise) instead of the whole walk; any
        // other pool or slot change keeps the whole walk (its refusals unchanged).
        let bodiesRowwise = moving || ordinalChanges(of: .bodies) != nil
            || (!wholeBodyWalk && b.contours.count >= old.contours.count && b.contours.sharesPrefix(with: old.contours) && Array(b.bodies.ids) == Array(old.bodies.ids))
        try records(b.bodies, old.bodies, skip: untouched(b.bodies, old.bodies, pools: true), rowwise: rowwise && bodiesRowwise, kind: .bodies,
                    append: { slot, r, _, _ in try placedBodyRecord(slot, r) }, memo: memoBoard?.bodies, memoRows: true) { r, o, e in
            guard r.layerByte == o.layerByte || Self.flippedOutline(r.header, r.layerByte, o.header) else { throw PcbWriteError.unsupported("body layer byte change") }
            try e.outlineLayer(r.header.layer, byte: r.layerByte)
            if r.standoffHeight != o.standoffHeight || r.overallHeight != o.overallHeight {
                guard !source.streams.contains(where: { $0.path.caseInsensitiveCompare("ShapeBasedComponentBodies6/Data") == .orderedSame && !$0.records.isEmpty }) else {
                    throw PcbWriteError.unsupported("body height has opaque shape-body dependency")
                }
            }
            try e.outlineCoordinate("STANDOFFHEIGHT", value: r.standoffHeight, original: o.standoffHeight)
            try e.outlineCoordinate("OVERALLHEIGHT", value: r.overallHeight, original: o.overallHeight)
            guard !r.contours.isEmpty, r.contours.upperBound <= UInt32(b.contours.count) else { throw PcbWriteError.unsupported("invalid body contour reference") }
            if !sameContours(r.contours,in:b,o.contours,in:old) {
                guard let plan = outlineSavePlan,
                    plan.bodies.ids.contains(where: { plan.bodies[$0] == r && sameContours(r.contours,in:b,r.contours,in:plan) }) else {
                    throw PcbWriteError.unsupported("body outline change has no checked dependency plan")
                }
            }
            try e.header(Self.outlineHeader(r.header, o.header), original: o.header)
            try outlines(&e, plain: r.contours, shape: nil, holes: 0..<0)
        }
        // DF-1232: a removed body's twin record (the same ordinal) goes with it; eco-place E3 P4: a placed body appends its twin.
        if let plain = structural[StructuralKind.bodies.path], ordinalChanges(of: .shapeBasedBodies) != nil {
            structural[StructuralKind.shapeBasedBodies.path] = try placedBodyTwins(plain)
        }
        // A polygon row may change its name, pour order, ignore-violations flag and pour settings only (pcb-editing
        // `#polygon-fields`, pour-fields P1: fill, track width, grid size, pour over, the removals and their thresholds); DF-1253: a
        // removed one's record is dropped (`StructuralKind.polygons`, every later polygon index renumbered below); pcb-paste C1: a
        // pasted one (`Board.placedPolygons`) is appended, its record cloned and patched below.
        if !b.polygons.sharesContent(with: old.polygons) {
            guard b.polygons.slotCount >= old.polygons.slotCount, b.polygons.ids.allSatisfy({ id in
                guard var row = b.polygons[id] else { return false }
                guard var original = old.polygons[id] else { return b.placedPolygons[id.slot] != nil }
                row.name = original.name; row.pourIndex = original.pourIndex; row.ignoreViolations = original.ignoreViolations
                row.hatchStyle = original.hatchStyle; row.trackWidth = original.trackWidth; row.pourStale = original.pourStale
                var pour = original.pour  // the settings `polygonFields` writes; the others must be as opened
                (pour.neckWidthFromRule, pour.arcResolution, pour.obeyPolygonCutout, pour.minPrimLength, pour.useOctagons) =
                    (row.pour.neckWidthFromRule, row.pour.arcResolution, row.pour.obeyPolygonCutout, row.pour.minPrimLength, row.pour.useOctagons)
                row.pour = pour
                if savedPolygons.contains(Int(id.slot)) { row.outline = original.outline }  // C2b: the outline, written below
                return row == original
            }) else { throw PcbWriteError.unsupported("unsupported field or structural edit") }
        }
        // A polygon record: `o` the row its bytes encode with outline `opened` (the opened row, or a pasted one's clone source),
        // `r` the row to write with outline `vertices`; `reshaped`: another outline than the stored one.
        func polygonRecord(_ r: Polygon, _ o: Polygon, vertices: [ShapeVertex], opened: [ShapeVertex], reshaped: Bool, _ e: inout RecordEncoder) throws {
            e.payload = 4
            try e.layerProperty("LAYER", value: r.layer)
            let picks = e.bytes.withUnsafeBytes { raw -> [Pick?] in
                let values = Values(UnsafeRawBufferPointer(rebasing: raw[4...]), PcbImport.polygonKeys)
                return PcbImport.polygonKeys.indices.map { values[$0] }
            }
            if r.net != o.net {
                // pcb-paste C1: a pasted polygon's net by name differs from its clone source's (65535: none); a key is never inserted.
                guard let net = picks[1] else { throw PcbWriteError.unsupported("This polygon record stores no NET: its net is not saved") }
                try e.resizeValue(net.range, to: String(r.net.map { Int($0.slot) } ?? 65535))
            } else if let net = picks[1] {
                let stored = e.bytes.withUnsafeBytes { UnsafeRawBufferPointer(rebasing: $0[4...]).int(net.range) }
                // A linker-cleared dangling index is retained as opaque reference data.
                if let id = r.net { try e.numericProperty(net.range, value: Double(id.slot), original: Double(id.slot)) }
                else if stored == 65535 { try e.numericProperty(net.range, value: 65535, original: 65535) }
            }
            if var name = picks[2], r.name == o.name {
                let token = e.bytes[4 + name.range.lowerBound..<4 + name.range.upperBound]
                if name.encoding == .ansi, token.contains(UInt8(ascii: ",")), token.allSatisfy({ $0 == 44 || (48...57).contains($0) }) { name.encoding = .charlist }
                try e.stringProperty(name, value: r.name)
            }
            if let type = picks[3] { try e.enumProperty(type.range, canonical: r.isSplitPlane ? "Split Plane" : "Polygon") }
            // As stored here; a changed fill or width is written by `polygonFields`.
            if let hatch = picks[4] { try e.stringProperty(hatch, value: o.hatchStyle) }
            try e.coordinateProperty("TRACKWIDTH", value: o.trackWidth, original: o.trackWidth)
            if let shelved = picks[6] { try e.booleanProperty(shelved.range, value: r.shelved) }
            // Vertex keys use last-key-wins (unlike Values); overwritten tokens remain opaque.
            let fields = e.bytes.withUnsafeBytes { raw -> [(String, Int, Range<Int>)] in
                let p = UnsafeRawBufferPointer(rebasing: raw[4...])
                var selected: [String: (String, Int, Range<Int>)] = [:]
                forEachProperty(p) { key, range in
                    for prefix: StaticString in ["VX", "VY", "KIND", "CX", "CY", "R", "SA", "EA"] {
                        if let index = p.index(key, prefix, ""), index < vertices.count {
                            let name = "\(prefix)"
                            selected[name + String(index)] = (name, index, range)
                            break
                        }
                    }
                }
                return Array(selected.values)
            }
            // C2b: a moved or reshaped polygon (another outline, same vertex count: `polygonEdits`) writes each changed coordinate at
            // any length, from the record's end so a resized value leaves the earlier ranges valid.
            // DF-1251: another vertex count (its gate is `polygonEditBlocker`'s) rewrites the vertex key block whole.
            if opened.count != vertices.count { try Self.polygonVertexBlock(&e, opened: Array(opened), vertices: Array(vertices)) }
            // pcb-rotate R2: a changed SA or EA (a turned arc) is written in its stored lexeme where that keeps the length, else as
            // `String(value)` right-aligned in the token (ROTATION's same-size patch: " 0.00000000000000E+0000" to "  ...  90.0"), else
            // refused ("numeric property size change").
            for (field, index, range) in fields.sorted(by: { $0.2.lowerBound > $1.2.lowerBound }) where opened.count == vertices.count {
                let v = vertices[vertices.startIndex + index], before = opened[opened.startIndex + index]
                switch field {
                case "SA", "EA":
                    let (value, was) = field == "SA" ? (v.startAngle, before.startAngle) : (v.endAngle, before.endAngle)
                    let token = String(decoding: e.bytes[4 + range.lowerBound..<4 + range.upperBound], as: UTF8.self)
                    // The lexeme only when it keeps the length and reopens to exactly `value` (15 significant digits can be 1 ulp off).
                    let encoded = PropertyLexeme(token)?.double(value)
                    let fits = value.bitPattern == was.bitPattern || (encoded.map { $0.utf8.count == range.count && Double($0.trimmingCharacters(in: .whitespaces)) == value } ?? false)
                    // pcb-arcs A1: with the arc gate on, at any length (`angleText`; the record resizes as for coordinates).
                    if !fits, savesPolygonArcEditsAtOpen { try e.resizeValue(range, to: Self.angleText(value)) }
                    else { try e.numericProperty(range, value: value, original: was, replacement: fits ? nil : String(value)) }
                case "KIND":
                    let integer = e.bytes.withUnsafeBytes { UnsafeRawBufferPointer(rebasing: $0[4...]).int(range) }
                    if integer == 0 || integer == 1 { try e.numericProperty(range, value: v.isArc ? 1 : 0, original: before.isArc ? 1 : 0) }
                    else { e.propertyExclusions.append(4 + range.lowerBound..<4 + range.upperBound) }
                default:
                    func coordinate(_ v: ShapeVertex) -> Int64 {
                        switch field {
                        case "VX": v.x
                        case "VY": v.y
                        case "CX": v.centerX
                        case "CY": v.centerY
                        default: v.radius
                        }
                    }
                    let value = coordinate(v), stored = coordinate(before)
                    guard value != stored else { try e.coordinateProperty(range, value: value, original: value); break }
                    let token = String(decoding: e.bytes[4 + range.lowerBound..<4 + range.upperBound], as: UTF8.self)
                    guard let lexeme = PropertyLexeme(token, coordinate: true), lexeme.coordinate(stored, originalTicks: stored) == token else {
                        throw PcbWriteError.unsupported("coordinate property lexical precision")
                    }
                    try e.resizeValue(range, to: lexeme.coordinate(value, originalTicks: stored) ?? coordinateText(value))
                }
            }
            // An unpoured polygon (its pieces removed in the same save) stores POURED=FALSE where the record stores the key
            // (no corpus record shows it; Altium opens it unpoured and repours it). R2b: a
            // repoured one (its new pieces appended; its new outline entry is its own) keeps POURED as stored.
            if reshaped, !repoured.contains(where: { b.polygons.columns.outline[$0] == r.outline }), let poured = e.bytes.withUnsafeBytes({ Values(UnsafeRawBufferPointer(rebasing: $0[4...]), ["POURED"])[0] }) {
                // DF-1390: a nonboolean spelling (`booleanProperty` would keep it as stored) cannot store false: refused here, so
                // the commit check gives the sentence instead of the verify's bare `verificationFailed`.
                let token = String(decoding: e.bytes[4 + poured.range.lowerBound..<4 + poured.range.upperBound], as: UTF8.self).uppercased()
                guard ["T", "F", "TRUE", "FALSE"].contains(token) else { throw PcbWriteError.unsupported(Self.polygonPouredRefusal) }
                try e.booleanProperty(poured.range, value: false, resizable: true)
            }
            // A pour whose stale record a Swiftium repour made current (`Polygon.pourStale` cleared, `PcbEditingSession.land`; owner
            // rule: Swiftium's rebuild wins) stores POURED=TRUE, COPPERINVALID=FALSE, COPPERINVALIDATE=FALSE where the record stores
            // them, so it reopens poured (checked by `verifyPreservedStreams`). Read again from the end: earlier patches resize.
            if o.pourStale, !r.pourStale {
                for (key, value) in Self.pourStateKeys {
                    guard let pick = e.bytes.withUnsafeBytes({ Values(UnsafeRawBufferPointer(rebasing: $0[4...]), [key])[0] }) else { continue }
                    try e.booleanProperty(pick.range, value: value, resizable: true)
                }
            }
            try Self.polygonFields(r, o, &e)
        }
        // pcb-paste C1: a stored polygon index that named no record at the open would, as the writer maps it (`renumberingPolygons`:
        // the map, else `movedAppends`, else as stored), name a saved record, a pasted one.
        if let saved = polygonMap, !saved.appended.isEmpty, problems.contains(where: {
            guard case let .unresolved("polygon", n) = $0.reason else { return false }
            let s = Int(n)
            let new = s < saved.map.count ? saved.map[s] : (saved.movedAppends?[s] ?? s)
            return new.map { $0 < saved.count } ?? false
        }) {
            throw PcbWriteError.unsupported(Self.polygonAddDanglingRefusal)
        }
        try records(b.polygons, old.polygons, skip: untouched(b.polygons, old.polygons, pools: true), rowwise: rowwise, kind: .polygons,
                    append: { slot, r, _, _ in
            // pcb-paste C1: a pasted polygon's record is its clone source's (never another sibling's), patched to the pasted row.
            guard let placed = b.placedPolygons[UInt32(slot)], r.outline < UInt32(b.shapeOutlines.count) else { throw PcbWriteError.unsupported("Adding a polygon is not saved yet") }
            var e = RecordEncoder(bytes: placed.record)
            try polygonRecord(r, placed.row, vertices: Array(b.shapeOutlines[r.outline]), opened: placed.outline, reshaped: true, &e)
            // A copy of a union member joins no union (as `leavingUnion` for the binary kinds).
            if let union = e.bytes.withUnsafeBytes({ Values(UnsafeRawBufferPointer(rebasing: $0[4...]), ["UNIONINDEX"])[0] }),
               e.bytes.withUnsafeBytes({ UnsafeRawBufferPointer(rebasing: $0[4...]).int(union.range) }) != 0 {
                try e.resizeValue(union.range, to: "0")
            }
            return e.bytes
        }) { r, o, e in
            guard r.outline < UInt32(b.shapeOutlines.count) else { throw PcbWriteError.unsupported("invalid polygon outline") }
            let vertices = Array(b.shapeOutlines[r.outline]), reshaped = r.outline != o.outline
            let opened = reshaped && o.outline < UInt32(old.shapeOutlines.count) ? Array(old.shapeOutlines[o.outline]) : vertices
            try polygonRecord(r, o, vertices: vertices, opened: opened, reshaped: reshaped, &e)
        }
        guard b.contours.count >= old.contours.count, b.shapeOutlines.count >= old.shapeOutlines.count else {
            throw PcbWriteError.unsupported("outline pool removal")
        }
        // Growth without a component move: region outline edits (the pools' old entries are unchanged, checked below for polygons).
        // C2b: a saved polygon edit appends its outline to the shape pool (old entries checked below).
        // DF-1253: so does a polygon moved, then deleted (its appended entry is referenced by no record and not written).
        let polygonOutlinesSavable = (!savedPolygons.isEmpty || polygonMap != nil) && b.contours.count == old.contours.count && outlineSavePlan == nil && dependentStreams.isEmpty
        // eco-place E3 P4: a placed body appends its outline (a kept body's changed contour refuses in its record edit above).
        let bodyOutlinesSavable = ordinalChanges(of: .bodies)?.appended.isEmpty == false && outlineSavePlan == nil && dependentStreams.isEmpty
        // DF-1254: a polygon edit or repour after the move appends past the plan's entries; a kept row naming one refuses in its
        // record check above (a region or body must be the plan's row, a polygon is a saved one), appended rows (pour pieces,
        // DF-1641: pasted regions, placed or pasted bodies and polygons) are written from their rows. poly-mirror U2c: so does a
        // free region's outline edit after the move (`regionOutlinesSavable`; one before it is in the plan's pools).
        let pastPlan = !savedPolygons.isEmpty || !repoured.isEmpty || polygonMap != nil || !structural.isEmpty
        if (b.contours.count != old.contours.count || b.shapeOutlines.count != old.shapeOutlines.count) && !(outlineSavePlan == nil && regionOutlinesSavable) && !polygonOutlinesSavable && !bodyOutlinesSavable {
            guard let plan = outlineSavePlan, b.contours.count == plan.contours.count || ((pastPlan || regionOutlinesSavable) && b.contours.count > plan.contours.count),
                  b.shapeOutlines.count == plan.shapeOutlines.count || ((pastPlan || regionOutlinesSavable) && b.shapeOutlines.count > plan.shapeOutlines.count),
                  plan.contours.count >= old.contours.count, plan.shapeOutlines.count >= old.shapeOutlines.count,
                  (UInt32(old.contours.count)..<UInt32(plan.contours.count)).allSatisfy({ Array(b.contours[$0]) == Array(plan.contours[$0]) }),
                  (UInt32(old.shapeOutlines.count)..<UInt32(plan.shapeOutlines.count)).allSatisfy({ b.shapeOutlines[$0] == plan.shapeOutlines[$0] }) else {
                throw PcbWriteError.unsupported("outline pool growth has no dependency plan")
            }
        }
        // Untouched pools and polygons: every check below compares a pool with itself.
        if !untouched(b.polygons, old.polygons, pools: true) {
            var contourReferences: Set<UInt32> = []
            var shapeReferences: Set<UInt32> = []
            for id in b.regions.ids { contourReferences.formUnion(b.regions[id]!.contours) }
            for id in b.bodies.ids { contourReferences.formUnion(b.bodies[id]!.contours) }
            for id in b.shapeBasedRegions.ids {
                let row = b.shapeBasedRegions[id]!
                contourReferences.formUnion(row.holes); shapeReferences.insert(row.outline)
            }
            for id in b.polygons.ids {
                let row = b.polygons[id]!
                // pcb-paste C1: a pasted polygon's outline is its own appended entry.
                guard let previous = old.polygons[id] else { shapeReferences.insert(row.outline); continue }
                guard row.outline < UInt32(b.shapeOutlines.count), previous.outline < UInt32(old.shapeOutlines.count),
                      savedPolygons.contains(Int(id.slot)) || b.shapeOutlines[row.outline] == old.shapeOutlines[previous.outline] else {
                    throw PcbWriteError.unsupported("polygon outline edit")
                }
                shapeReferences.insert(row.outline)
            }
            for i in 0..<UInt32(old.contours.count) where !contourReferences.contains(i) {
                guard Array(b.contours[i]) == Array(old.contours[i]) else { throw PcbWriteError.unsupported("unreferenced contour edit") }
            }
            for i in 0..<UInt32(old.shapeOutlines.count) where !shapeReferences.contains(i) {
                guard b.shapeOutlines[i] == old.shapeOutlines[i] else { throw PcbWriteError.unsupported("unreferenced shape edit") }
            }
        }
        // ECO E2 (gated by `ecoRefusal`): a renamed net's NAME at any length, an appended net cloned from a sibling record, a
        // removed one dropped (every stored net index renumbered below).
        try records(b.nets, old.nets, rowwise: rowwise, kind: Self.netsKind, append: { slot, r, _, raw in
            // t21-ecofirst P2 (B1911): no net to copy (a new or emptied board) takes Altium's own Nets6 record.
            return try self.appendedNetRecord(raw ?? PcbBuiltInRecords.net, name: r.name, slot: slot)
        }) { r, o, e in
            e.payload = 4
            if r.name.utf8.count != o.name.utf8.count { e.bytes = try Self.editedRecord(e.bytes, set: [("NAME", r.name)]) }
            else { try e.stringProperty("NAME", value: r.name, optional: r.name == o.name) }
        }
        // t21-ecofirst B1917: Mechanical 17+ layers a placement appended (`BoardDelta.applied`) add their rows to the Board6 record.
        let layersAdded = b.layers.slotCount > old.layers.slotCount
        if layersAdded {
            guard !stackEdited else { throw PcbWriteError.unsupported(Self.stackStructuralRefusal) }
            let added = (old.layers.slotCount..<b.layers.slotCount).compactMap { b.layers[LayerID(b.document, UInt32($0))!] }
            // Slots past the opened ones may be dead (a delta tried on another version took them, `BoardDelta.applied`).
            guard b.layers.count - added.count == old.layers.count,
                  old.layers.ids.allSatisfy({ b.layers[$0] == old.layers[$0] }), let first = old.layers.ids.first(where: { _ in true }), let src = old.layers.source(of: first) else {
                throw PcbWriteError.unsupported("unsupported field or structural edit")
            }
            let stream = source.streams[Int(src.stream)]
            let record = try streams[stream.path].map { Data($0[try savedRange(stream, src.range, in: $0)]) } ?? stream.bytes.withUnsafeBytes { Data($0[src.range]) }
            replaced[Int(src.stream), default: []].append((src.range, try Self.editedRecord(record, set: try PcbBuiltInRecords.mechanicalLayerKeys(added, in: record))))
            expected.layers = b.layers
        }
        // Stack edits rename layers only through the edited Board6 bytes.
        try unchanged(b.layers, expected.layers)
        var layerSlot = 0
        let copperLayers = b.layers.ids.compactMap { b.layers[$0] }.filter { $0.stackPosition != nil }.sorted { $0.stackPosition! < $1.stackPosition! }
        if !stackEdited, !layersAdded { try records(b.layers, old.layers) { r, _, e in
            guard layerSlot < layerProperties.count else { throw PcbWriteError.unsupported("missing layer property origins") }
            let properties = layerProperties[layerSlot]
            layerSlot += 1
            e.payload = 4
            if let name = properties.name { try e.stringProperty(name, value: r.name) }
            if let enabled = properties.enabled { try e.booleanProperty(enabled, value: r.mechanicalEnabled) }
            if let id = properties.id { try e.numericProperty(id, value: Double(r.layer.rawValue), original: Double(r.layer.rawValue)) }
            if let id = properties.cacheID { try e.numericProperty(id, value: Double(r.layer.rawValue), original: Double(r.layer.rawValue)) }
            if properties.legacy != nil, let position = r.stackPosition {
                func legacy(_ position: Int) throws -> Double {
                    guard copperLayers.indices.contains(position) else { return 0 }
                    guard let n = (1...82).first(where: { PcbLayer(legacy: UInt8($0)) == copperLayers[position].layer }) else { throw PcbWriteError.unsupported("stack layer has no legacy id") }
                    return Double(n)
                }
                if let next = properties.next { let value = try legacy(position + 1); try e.numericProperty(next, value: value, original: value) }
                if let prev = properties.prev { let value = try legacy(position - 1); try e.numericProperty(prev, value: value, original: value) }
            }
        } }
        // Stacks are appended (DF-751, a pad added with its own stack), never removed. A kept pad cannot take an appended stack: the
        // codec refuses its stack reassignment, so only appended pads use one.
        guard b.padStacks.count >= old.padStacks.count else { throw PcbWriteError.unsupported("pad stack count change") }
        if b.padStacks != old.padStacks {
            let referencedStacks = Set(b.pads.ids.compactMap { b.pads[$0]?.stack })
            for i in old.padStacks.indices where !referencedStacks.contains(UInt32(i)) {
                guard b.padStacks[i] == old.padStacks[i] else { throw PcbWriteError.unsupported("unreferenced pad stack edit") }
            }
        }
        // Edited Dimensions6 records (`dimensionRecord(_:setting:)`): each one's new bytes at its source record; the shared
        // array of an unedited board costs one identity check.
        if b.dimensionRecords != old.dimensionRecords {
            let changed = try editedDimensions()
            if let index = source.streams.firstIndex(where: { $0.path.caseInsensitiveCompare("Dimensions6/Data") == .orderedSame }) {
                for (record, range) in changed {
                    guard !stackEdited || record.values.layer == old.dimensionRecords[Int(record.slot)].values.layer else { throw PcbWriteError.unsupported(Self.stackLayerRefusal) }
                    replaced[index, default: []].append((range, Data(record.bytes)))
                }
            }
        }
        /// The new storage of a kind the board has no stream for (a generated board): the appended records, each cut by the
        /// kind's own framing (props for Nets6 and Components6, binary for the primitives).
        func created(_ path: String, _ edit: (removed: IndexSet, appended: [Data])) throws -> Data {
            guard edit.removed.isEmpty else { throw PcbWriteError.unsupported("record edit on \(path)") }
            let data = edit.appended.reduce(into: Data()) { $0 += $1 }
            let cut = data.withUnsafeBytes { CutStream.walk($0, framing: PcbFraming(path: path), expected: edit.appended.count) }
            guard cut.misfit == nil, cut.records.count == edit.appended.count else { throw PcbWriteError.unsupported("appended record framing on \(path)") }
            return data
        }
        /// The row-edited records of structural stream `cut` by ordinal (each edit's range is one opened record), for the splice
        /// to compose with the removals and appends in one pass over the opened records (a resized record included).
        func replacing(_ cut: CutStream) throws -> [Int: Data] {
            guard let edits = replaced.first(where: { source.streams[$0.key].path == cut.path })?.value, !edits.isEmpty else { return [:] }
            // ponytail: one dictionary over the cut's records per structural stream with edited rows.
            let ordinals = Dictionary(uniqueKeysWithValues: cut.records.enumerated().map { ($1.lowerBound, $0) })
            var out: [Int: Data] = [:]
            for edit in edits {
                guard let i = ordinals[edit.range.lowerBound], cut.records[i] == edit.range else { throw PcbWriteError.unsupported("record edit on \(cut.path)") }
                out[i] = edit.bytes
            }
            return out
        }
        if checkOnly {
            // The streams the save writes, by path, for the stream rules; the records' bytes stay unspliced.
            var written = Set(streams.keys).union(replaced.keys.map { source.streams[$0].path })
            for (path, edit) in structural {
                written.insert(path); written.insert(String(path.dropLast(4)) + "Header")
                if let cut = source.stream(path) {
                    // The appended and the row-edited records frame alone, as the splice walks them (the others cut already).
                    try cut.checkEditingRecords(removing: edit.removed, appending: edit.appended, replacing: try replacing(cut), in: streams[cut.path])
                } else { _ = try created(path, edit) }
            }
            if !structural.isEmpty || !b.removedDimensions.isEmpty { written.formUnion(try structuralSideStreams().keys) }
            // DF-1253: the opened records the save keeps (a structural removal's are skipped), renumbered as below.
            // ponytail: one copy and walk of every primitive stream per commit check while a deletion stands.
            if polygonMap != nil || componentMap != nil {
                for i in polygonIndexStreams {
                    let stream = source.streams[i], bytes = stream.bytes.withUnsafeBytes { Data($0) }
                    let edit = structural.first { $0.key.caseInsensitiveCompare(stream.path) == .orderedSame }?.value
                    let removed = edit?.removed ?? []
                    if try renumberedIndices(bytes, stream, skipping: removed) != bytes { written.insert(stream.path) }
                    // DF-1390: the appended records too, at their saved ordinals (after the kept ones, as the splice puts them): one
                    // naming a deleted polygon or component refuses here with the save's sentence.
                    if let appended = edit?.appended, !appended.isEmpty {
                        _ = try renumberedIndices(appended.reduce(into: Data()) { $0 += $1 }, stream, first: stream.records.count - removed.count)
                    }
                }
            }
            // ECO E2: a net removal renumbers the kept records' net indices the same way (an append past dead slots renumbers
            // only the edited and appended records, which are written already).
            if let netMap, netMap.removes {
                for i in polygonIndexStreams {
                    let stream = source.streams[i], bytes = stream.bytes.withUnsafeBytes { Data($0) }
                    // The edited records are re-encoded from their rows (checked by `netRefusal`): their opened bytes are skipped.
                    var removed = structural.first { $0.key.caseInsensitiveCompare(stream.path) == .orderedSame }?.value.removed ?? []
                    if let edits = replaced[i], !edits.isEmpty {
                        let ordinals = Dictionary(uniqueKeysWithValues: stream.records.enumerated().map { ($1.lowerBound, $0) })
                        for edit in edits { if let k = ordinals[edit.range.lowerBound] { removed.insert(k) } }
                    }
                    if try Self.renumberingNets(bytes, framing: stream.framing, netMap, path: stream.path, skipping: removed) != bytes { written.insert(stream.path) }
                }
            }
            written.formUnion(try ecoSideStreams().keys)
            guard written.isDisjoint(with: constraintStreams.keys.filter { !Self.isViolationPath($0) }) else { throw PcbWriteError.unsupported("design rule or layer stack edits with other edits of the same stream") }
            guard source.container.canPatch(written.union(constraintStreams.keys)) else { throw Undecided() }
            if memoized { checkMemo.state.withLock { $0 = PcbCheckMemo.State(board: b, records: memoOut) } }
            return (Data(), nil)
        }
        // A structural stream's row edits go through its splice below (one pass over the opened records).
        let spliced = Set(structural.keys.compactMap { source.stream($0)?.path })
        for (index, edits) in replaced where !spliced.contains(source.streams[index].path) {
            let stream = source.streams[index]
            var bytes = streams[stream.path] ?? stream.bytes.withUnsafeBytes { Data($0) }
            let ranges = try edits.map { try savedRange(stream, $0.range, in: bytes) }
            for (range, edit) in zip(ranges, edits).sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) { bytes.replaceSubrange(range, with: edit.bytes) }
            streams[stream.path] = bytes
        }
        // Structural splices (plan B1): the removed records dropped, the row-edited ones replaced (of any size) and the appended
        // ones at the stream end, the Header count following (`CutStream.editingRecords`); a kind without a stream (a generated
        // board) gets a new storage. Then the side streams renumbered. DF-1641: a stream a component move patched (a body stream)
        // is spliced from the move's bytes, as the check above cuts it.
        for (path, edit) in structural.sorted(by: { $0.key < $1.key }) {
            if let cut = source.stream(path) {
                for (key, data) in try cut.editingRecords(removing: edit.removed, appending: edit.appended, replacing: try replacing(cut), in: streams[cut.path]) { streams[key] = data }
            } else {
                streams[path] = try created(path, edit); streams[String(path.dropLast(4)) + "Header"] = libraryLE(UInt32(edit.appended.count))
            }
        }
        // DF-1253: every saved record's polygon index past a deleted polygon renumbered (the kept records only: one naming a deleted
        // polygon refuses).
        if polygonMap != nil || componentMap != nil {
            for i in polygonIndexStreams {
                let stream = source.streams[i], bytes = streams[stream.path] ?? stream.bytes.withUnsafeBytes { Data($0) }
                let renumbered = try renumberedIndices(bytes, stream)
                if renumbered != bytes { streams[stream.path] = renumbered }
            }
        }
        // ECO E2: every saved record's net index at its saved ordinal (header @3 of the binary records and Connections6).
        if let netMap {
            for i in polygonIndexStreams {
                let stream = source.streams[i], bytes = streams[stream.path] ?? stream.bytes.withUnsafeBytes { Data($0) }
                let renumbered = try Self.renumberingNets(bytes, framing: stream.framing, netMap, path: stream.path)
                if renumbered != bytes { streams[stream.path] = renumbered }
            }
        }
        // B1914 (t21-ecofirst): a kind's new storage (a generated board's first pads, texts, tracks) names its component and nets by
        // slot as the kept streams do: renumbered to the saved ordinals the same way (a plan's tries leave dead slots before them).
        // Only binary primitive storages carry those indices: a created props storage (Nets6, Components6) is skipped.
        for path in structural.keys.sorted() where source.stream(path) == nil && PcbFraming(path: path) == .binary {
            guard var bytes = streams[path] else { continue }
            if let polygonMap { bytes = try Self.renumberingPolygons(bytes, framing: .binary, polygonMap, path: path) }
            if let componentMap { bytes = try Self.renumberingPolygons(bytes, framing: .binary, componentMap, path: path, at: 7, what: "component") }
            if let netMap { bytes = try Self.renumberingNets(bytes, framing: .binary, netMap, path: path) }
            streams[path] = bytes
        }
        if !structural.isEmpty || !b.removedDimensions.isEmpty { for (path, data) in try structuralSideStreams() { streams[path] = data } }
        for (path, data) in try ecoSideStreams() { streams[path] = data }
        // Rule and stack bytes save with the edited primitive records and a component move's streams (poly-mirror U2a).
        // A violation stream both write is the side streams' renumbering of the edited bytes (`structuralSideStreams`): it wins.
        guard Set(streams.keys).isDisjoint(with: constraintStreams.keys.filter { !Self.isViolationPath($0) }) else { throw PcbWriteError.unsupported("design rule or layer stack edits with other edits of the same stream") }
        let merged = streams.merging(constraintStreams) { side, _ in side }
        if merged.keys.contains(where: { source.container.stream($0) == nil }) {
            let file = try source.container.rebuiltFile(changing: merged.mapValues { Optional($0) })
            return (file.data, file)
        }
        return try source.container.patched(streams: merged)
    }

    /// One primitive kind in a structural save (plan B1): its stream, its word in the side tables (`PRIMITIVEOBJECTID`, violation
    /// `PRIM<i>KIND`, the mask table), its `PrimitiveGuids` type id and its record type (also Dimensions6
    /// `REFERENCE<i>OBJECTID`). `union`: the range of the union index in sub-block `block`'s payload (track @36, arc @48,
    /// via @70-71, pad @106 of its main block 4, all equal to the LimeSDR ASCII export's UNIONINDEX; text @119); a fill
    /// clone zeroes @37-41 (DF-793: 0 in every native fill, the slot the other kinds' union takes). The region twins share the
    /// name `Region` (one ordinal map, `PRIMITIVEOBJECTID`) and record type 11.
    struct StructuralKind {
        let path: String, name: String, guid: UInt32, type: UInt8
        var union: Range<Int>? = nil, block = 0
        var word: String { name.lowercased() }
        var header: String { String(path.dropLast(4)) + "Header" }
        /// The words a violation or waiver names the kind by (`PRIM<i>ID`, `PRIM<i>KIND`: a shape region is `PolyRegion`).
        var violationWords: [String] { type == 11 ? [name, "PolyRegion"] : type == 10 ? [name, "Poly"] : [name] }
        /// The key of its rows' reserved `PrimitiveGuids` identities: the record type, with the high bit for shape regions (the
        /// twins' type is the same).
        var identity: UInt8 { guid == Self.shapeBasedRegions.guid || guid == Self.shapeBasedBodies.guid ? type | 0x80 : type }
        /// The record offset of the union index, when `record` (with its type byte and length words) is long enough to store it.
        func unionRange(_ record: Data) -> Range<Int>? {
            guard let union else { return nil }
            let record = Data(record)
            guard let at = try? PcbRecordCodec.blockOffset(record, block: block), at + union.upperBound <= record.count else { return nil }
            return at + union.lowerBound..<at + union.upperBound
        }
        /// Whether `record` stores a non-zero union index.
        func isUnionMember(_ record: Data) -> Bool {
            guard let range = unionRange(record) else { return false }
            return record[record.startIndex + range.lowerBound..<record.startIndex + range.upperBound].contains { $0 != 0 }
        }
        /// `record` with its union index zeroed.
        func leavingUnion(_ record: Data) -> Data {
            guard isUnionMember(record), let range = unionRange(record) else { return record }
            var out = record
            out.replaceSubrange(out.startIndex + range.lowerBound..<out.startIndex + range.upperBound, with: Data(count: range.count))
            return out
        }
        static let tracks = StructuralKind(path: "Tracks6/Data", name: "Track", guid: 0x1004, type: 4, union: 36..<40)
        static let arcs = StructuralKind(path: "Arcs6/Data", name: "Arc", guid: 0x0D01, type: 1, union: 48..<52)
        static let vias = StructuralKind(path: "Vias6/Data", name: "Via", guid: 0x0F03, type: 3, union: 70..<72)
        static let fills = StructuralKind(path: "Fills6/Data", name: "Fill", guid: 0x1206, type: 6, union: 37..<42)
        static let pads = StructuralKind(path: "Pads6/Data", name: "Pad", guid: 0x0E02, type: 2, union: 106..<110, block: 4)
        static let texts = StructuralKind(path: "Texts6/Data", name: "Text", guid: 0x1105, type: 5, union: 119..<123)
        static let regions = StructuralKind(path: "Regions6/Data", name: "Region", guid: 0x1359, type: 11)
        static let shapeBasedRegions = StructuralKind(path: "ShapeBasedRegions6/Data", name: "Region", guid: 0x1459, type: 11)
        /// DF-1253: a deleted polygon (removals only, never appended). Record type 10 is Altium's polygon object id (Dimensions6
        /// `REFERENCE<i>OBJECTID`, Guess: none in the corpus); `Poly` is its waiver word; `PrimitiveGuids` type
        /// 0x040A.
        static let polygons = StructuralKind(path: "Polygons6/Data", name: "Polygon", guid: 0x040A, type: 10)
        /// eco-place E3 (appends) and DF-1232 (removals, with the rows they own): a component and its 3D bodies. Record types 9 and
        /// 12 are Altium's component and body object ids (Dimensions6 `REFERENCE<i>OBJECTID`); `PrimitiveGuids` types 0x0309 and
        /// 0x155A (a removal renumbers a stored `PrimitiveGuids`, DF-1442 `componentRemovalCheck`).
        static let components = StructuralKind(path: "Components6/Data", name: "Component", guid: 0x0309, type: 9)
        /// eco-place E3 P4: a placed footprint's bodies (`Board.placedBodies`) and their shape-based twins, slot by slot (one ordinal
        /// map, as the region twins); `PrimitiveGuids` types 0x155A and 0x165A (bunny-brain: one entry per record of each stream).
        static let bodies = StructuralKind(path: "ComponentBodies6/Data", name: "ComponentBody", guid: 0x155A, type: 12)
        static let shapeBasedBodies = StructuralKind(path: "ShapeBasedComponentBodies6/Data", name: "ComponentBody", guid: 0x165A, type: 12)
        /// Every kind a structural save writes, in the order their new `PrimitiveGuids` entries are added (batch B's four first,
        /// so their entries keep the order they hold).
        static let saved = [tracks, arcs, vias, fills, pads, texts, regions, shapeBasedRegions, polygons, components, bodies, shapeBasedBodies]
    }

    /// How a structural save renumbers one kind: `map[i]` is the new ordinal of opened record i (nil: removed), `appended` the
    /// live slots beyond or dead in the opened table (in slot order, written at the stream end after the `kept` records).
    struct OrdinalChanges: Equatable {
        var map: [Int?], appended: [Int], kept: Int
        var count: Int { kept + appended.count }
        var removes: Bool { map.contains { $0 == nil } }
        /// The appended slots saved at another ordinal (slot to ordinal; a slot burned by a discarded version, eco-place), nil when
        /// every appended slot is its ordinal. Rows name a row by slot, the saved records by ordinal.
        var movedAppends: [Int: Int]? {
            let moved = Dictionary(uniqueKeysWithValues: appended.enumerated().compactMap { i, s in s == kept + i ? nil : (s, kept + i) })
            return moved.isEmpty ? nil : moved
        }
        /// Self when a saved record's index changes (a removal or a moved append, DF-1232 and eco-place); nil when every one stays.
        var renumbering: OrdinalChanges? { removes || movedAppends != nil ? self : nil }
    }

    /// Nil when the kind's rows were neither removed nor appended (or the table is not a version of the opened one).
    static func ordinalChanges<S: RowStorage>(_ table: Table<S>, _ baseline: Table<S>) -> OrdinalChanges? {
        guard let slots = table.slotsThatMayDiffer(from: baseline, growing: true) else { return nil }
        var gone: Set<Int> = [], appended: [Int] = []
        for s in slots {
            switch (baseline.isLive(s), table.isLive(s)) {
            case (true, false): gone.insert(s)
            case (false, true): appended.append(s)
            default: break
            }
        }
        guard !gone.isEmpty || !appended.isEmpty else { return nil }
        var map = [Int?](repeating: nil, count: baseline.slotCount), next = 0
        for s in 0..<baseline.slotCount where !gone.contains(s) { map[s] = next; next += 1 }
        return OrdinalChanges(map: map, appended: appended, kept: next)
    }

    func ordinalChanges(of kind: StructuralKind) -> OrdinalChanges? {
        switch kind.guid {
        case StructuralKind.tracks.guid: Self.ordinalChanges(board.tracks, originalBoard.tracks)
        case StructuralKind.arcs.guid: Self.ordinalChanges(board.arcs, originalBoard.arcs)
        case StructuralKind.vias.guid: Self.ordinalChanges(board.vias, originalBoard.vias)
        case StructuralKind.fills.guid: Self.ordinalChanges(board.fills, originalBoard.fills)
        case StructuralKind.pads.guid: Self.ordinalChanges(board.pads, originalBoard.pads)
        case StructuralKind.texts.guid: Self.ordinalChanges(board.texts, originalBoard.texts)
        case StructuralKind.regions.guid: Self.ordinalChanges(board.regions, originalBoard.regions)
        case StructuralKind.shapeBasedRegions.guid: Self.ordinalChanges(board.shapeBasedRegions, originalBoard.shapeBasedRegions)
        case StructuralKind.polygons.guid: Self.ordinalChanges(board.polygons, originalBoard.polygons)
        case StructuralKind.components.guid: Self.ordinalChanges(board.components, originalBoard.components)
        case StructuralKind.bodies.guid: Self.ordinalChanges(board.bodies, originalBoard.bodies)
        // DF-1232: a removal leaves a board storing no shape-based body record as it is (`shapeBodyTwins`); a placed body appends its twin.
        case StructuralKind.shapeBasedBodies.guid: Self.ordinalChanges(board.bodies, originalBoard.bodies).flatMap { shapeBodyTwins != nil || !$0.appended.isEmpty ? $0 : nil }
        default: nil
        }
    }

    /// The template of appended row `slot` (plan B1 template rule, the S1 clone-and-patch): the record its source names
    /// (`BoardDelta.applied` appends with the `like` row's source) when that slot is `eligible`, else a kept sibling passing
    /// `compatible` (a via's stack mode and removed-land map, which the codec keeps as the template stores them) on an `eligible`
    /// slot, ranked: on the row's layer outside a union, outside a union, on the layer, any; nil for none (the minimal form).
    /// The writer hands the template's opened bytes, its union index zeroed (`StructuralKind.leavingUnion`: a clone joins no
    /// `SmartUnions` union), and its row to the codec as `raw` and `original`.
    func structuralTemplate<S: RowStorage>(_ table: Table<S>, _ baseline: Table<S>, slot: Int, _ siblings: TemplateSiblings<S.Row>, _ compatible: (S.Row, S.Row) -> Bool,
                                           eligible: (Int) -> Bool = { _ in true }) -> ID<S.Row>? {
        let row = table.columns.row(at: slot, document: board.document)
        let own = table.sources[slot]
        if !own.isGenerated, let template = Self.opened(own, in: baseline), eligible(Int(template.slot)), compatible(row, baseline[template]!) { return template }
        // Rank: 0 on the layer outside a union, 1 outside a union, 2 on the layer in a union, 3 in a union; the lowest rank's
        // first sibling in slot order. With no compatible sibling on the layer, a group's first compatible one is off it.
        let layer = (row as? any PrimitiveRow)?.header.layer
        for union in 0...1 {
            if let layer, let id = siblings.onLayer[union][layer]?.first(where: { compatible(row, baseline[$0]!) }) { return id }
            if let id = siblings.all[union].first(where: { compatible(row, baseline[$0]!) }) { return id }
        }
        return nil
    }

    /// `structuralTemplate`'s candidates, built once per table pass instead of a scan per appended row (DF-1542: a hatched pour
    /// appends ~14.5k tracks): the baseline's opened rows live in `table` and `eligible`, in slot order, outside a union (0)
    /// and in one (1), each also by layer.
    struct TemplateSiblings<Row> {
        var all: [[ID<Row>]] = [[], []]
        var onLayer: [[PcbLayer: [ID<Row>]]] = [[:], [:]]
    }

    func templateSiblings<S: RowStorage>(_ table: Table<S>, _ baseline: Table<S>, _ kind: StructuralKind, eligible: (Int) -> Bool = { _ in true }) -> TemplateSiblings<S.Row> {
        var siblings = TemplateSiblings<S.Row>()
        for id in baseline.ids where table.isLive(Int(id.slot)) {
            guard let src = baseline.source(of: id), !src.isGenerated, eligible(Int(id.slot)) else { continue }
            let union = kind.isUnionMember(source.streams[Int(src.stream)].bytes.withUnsafeBytes { Data($0[src.range]) }) ? 1 : 0
            siblings.all[union].append(id)
            if let layer = (baseline[id]! as? any PrimitiveRow)?.header.layer { siblings.onLayer[union][layer, default: []].append(id) }
        }
        return siblings
    }

    /// A text template's box (DF-832): a framed row clones a framed template and an unframed row an unframed one (the codec keeps
    /// the template's box bytes, `PcbRecordCodec.text(keepingBox:)`, and a changed frame follows); the inversion is the template's
    /// exactly (the codec never writes @110).
    static func textTemplate(_ row: PcbText, _ template: PcbText) -> Bool { (row.frame != nil) == (template.frame != nil) && row.inverted == template.inverted }

    /// A text record's stored WideStrings6 index (@115 of a block of 119 bytes or more), else -1.
    static func storedWideIndex(_ record: UnsafeRawBufferPointer) -> Int32 { Int(record.le(1, UInt32.self)) >= 119 ? record.le(120, Int32.self) : -1 }

    /// One WideStrings6 entry: index, byte length L with the terminator, UTF-16LE + `00 00`; no bytes when L = 2.
    static func wideEntry(_ index: Int32, _ text: String) -> Data {
        let units = Array(text.utf16)
        return libraryLE(index) + libraryLE(UInt32(2 * units.count + 2)) + (units.isEmpty ? Data() : (units + [0]).reduce(into: Data()) { $0 += libraryLE($1) })
    }

    /// The appended texts that get a new WideStrings6 entry, in slot order with the index each gets (the next free ones, past
    /// the largest stored in an entry or in a text record: a text may store an index with no entry and reads its 8-bit copy, DF-836):
    /// those whose template (`structuralTemplate`) has an entry. A clone never shares its template's entry; the others store -1.
    /// The writer and `verifyPreservedStreams` both compute it.
    func wideAppends() -> [(slot: Int, index: Int32)] {
        guard let changes = ordinalChanges(of: .texts), !changes.appended.isEmpty,
              let wide = source.streams.first(where: { $0.path.caseInsensitiveCompare("WideStrings6/Data") == .orderedSame }) else { return [] }
        let indices = Set(wide.records.map { range in wide.bytes.withUnsafeBytes { $0.le(range.lowerBound, Int32.self) } })
        func stored(_ src: SourceRecord) -> Int32 { source.streams[Int(src.stream)].bytes.withUnsafeBytes { Self.storedWideIndex(UnsafeRawBufferPointer(rebasing: $0[src.range])) } }
        // ponytail: a scan of the opened text records per structural text save (three calls: writer, side streams, verify).
        // Wrapping adds: a damaged file storing Int32.max wraps to Int32.min (which max() ignores) instead of trapping.
        var next = (indices.max() ?? -1) &+ 1, out: [(slot: Int, index: Int32)] = []
        for id in originalBoard.texts.ids { if let src = originalBoard.texts.source(of: id), !src.isGenerated { next = max(next, stored(src) &+ 1) } }
        let siblings = templateSiblings(board.texts, originalBoard.texts, .texts)
        for slot in changes.appended {
            guard let template = structuralTemplate(board.texts, originalBoard.texts, slot: slot, siblings, Self.textTemplate), let src = originalBoard.texts.source(of: template) else { continue }
            let index = stored(src)
            if index >= 0, indices.contains(index) { out.append((slot, next)); next &+= 1 }
        }
        return out
    }

    /// The identities of appended rows' `PrimitiveGuids` entries, reserved per (document, kind, slot) so a commit check and the
    /// save write the same bytes. ponytail: one process-wide registry (16 bytes per appended row for the process life).
    static let generatedIdentities = LibraryGeneratedIdentities()

    /// The ordinal changes of a structural save by kind name (the region twins share one); empty without a structural edit.
    func structuralChanges() -> [String: OrdinalChanges] {
        var changes: [String: OrdinalChanges] = [:]
        for kind in StructuralKind.saved { if let c = ordinalChanges(of: kind) { changes[kind.name] = c } }
        return changes
    }

    /// `old`'s new ordinal in a side stream naming kind `name` (nil: its row was removed); an appended slot (a waiver of a drawn
    /// row, drc-final W2) names its saved ordinal, after the kept rows; any other entry beyond the opened records moves nothing
    /// on an append.
    static func renumber(_ changes: [String: OrdinalChanges], _ name: String, _ old: Int) throws -> Int? {
        guard let c = changes[name] else { return old }
        guard old >= 0 else { throw PcbWriteError.unsupported("A side stream names \(name.lowercased()) \(old), which the board does not have") }
        if old < c.map.count { return c.map[old] }
        if let i = c.appended.firstIndex(of: old) { return c.kept + i }
        guard !c.removes else { throw PcbWriteError.unsupported("Removing a \(name.lowercased()) is not saved yet: a side stream names \(name.lowercased()) \(old), which the board does not have") }
        return old
    }

    /// The side streams a structural save rewrites, by path (plan B1, DF-791): the saved kinds' Header counts, `PrimitiveGuids`
    /// entries renumbered per kind with one new entry per appended row (identity from `generatedIdentities`), the records of the
    /// `PRIMITIVEINDEX` tables (`UniqueIDPrimitiveInformation`, `ExtendedPrimitiveInformation`, `CustomMaskShapes`,
    /// `ViaStructures`, `PadViaLibraryLinks`) and of the violation streams (`T*Violation`, `WaivedViolations`: each `PRIM<i>INDEX`
    /// whose `PRIM<i>ID` or `PRIM<i>KIND` names a saved kind) renumbered, or dropped when they name a removed row, each with its
    /// Header count, and `Dimensions6` with its `REFERENCE<i>PRIM` renumbered (`renumberedDimensionRecords`). Empty without a
    /// structural edit. The writer and `verifyPreservedStreams` both compute it (deterministic: identities are reserved).
    /// DF-1232: a removed dimension rewrites `Dimensions6` alone too (`dimensionStreams`).
    func structuralSideStreams() throws -> [String: Data] {
        let changes = structuralChanges()
        if changes[StructuralKind.components.name]?.removes == true { try componentRemovalCheck() }
        // ECO E2: a net append or removal changes the nets' `PrimitiveGuids` entries (0x0208) only.
        let nets = Self.ordinalChanges(board.nets, originalBoard.nets)
        var out = try dimensionStreams(changes)
        guard !changes.isEmpty || nets != nil else { return out }
        for kind in StructuralKind.saved {
            guard let c = kind.guid == StructuralKind.shapeBasedBodies.guid ? ordinalChanges(of: kind) : changes[kind.name] else { continue }
            if let cut = source.stream(kind.path) { out[String(cut.path.dropLast(4)) + "Header"] = libraryLE(UInt32(c.count)) }
        }
        // New WideStrings6 entries of appended texts (`wideAppends`), counted by its Header.
        let wide = wideAppends()
        if !wide.isEmpty, let cut = source.stream("WideStrings6/Data"), source.container.stream(String(cut.path.dropLast(4)) + "Header") != nil {
            out[String(cut.path.dropLast(4)) + "Header"] = libraryLE(UInt32(cut.records.count + wide.count))
        }
        func renumber(_ name: String, _ old: Int) throws -> Int? { try Self.renumber(changes, name, old) }
        if let guids = source.stream("PrimitiveGuids/Data") {
            // DF-1433: net entries (one per Nets6 record) renumber like the saved kinds'; an appended net gets one only on a board
            // that stores net entries.
            let kinds = StructuralKind.saved + [Self.netsKind]
            var guidChanges = changes
            if let nets, guids.records.contains(where: { r in r.count == 24 && guids.bytes.withUnsafeBytes { $0.le(r.lowerBound, UInt32.self) } == Self.netsKind.guid }) {
                guidChanges[Self.netsKind.name] = nets
            }
            let names = Dictionary(uniqueKeysWithValues: kinds.map { ($0.guid, $0.name) })
            let identities = Set(guids.records.filter { $0.count == 24 }.map { Data(guids.bytes[guids.bytes.startIndex + $0.lowerBound + 8..<guids.bytes.startIndex + $0.upperBound]) })
            var added: [(kind: UInt32, ordinal: Int, identity: Data)] = []
            // A placed component (and body, P4) gets an entry only where the stream holds entries of its kind (eco-place E3); so
            // does a pasted polygon (pcb-paste C1).
            let optional: Set<UInt32> = [StructuralKind.components.guid, StructuralKind.bodies.guid, StructuralKind.shapeBasedBodies.guid, StructuralKind.polygons.guid]
            let stored = optional.filter { guid in changes[names[guid] ?? ""] != nil && guids.records.contains { r in guids.bytes.withUnsafeBytes { $0.le(r.lowerBound, UInt32.self) } == guid } }
            for kind in kinds where !optional.contains(kind.guid) || stored.contains(kind.guid) {
                guard let c = guidChanges[kind.name] else { continue }
                for (i, slot) in c.appended.enumerated() {
                    added.append((kind.guid, c.kept + i, Self.generatedIdentities.guid(document: board.document, kind: kind.identity, slot: UInt32(slot), existing: identities)))
                }
            }
            let data = try PcbSideStreams.guids(guids.bytes, renumber: { kind, old in try Self.renumber(guidChanges, names[kind] ?? "", old) }, added: added)
            if data != guids.bytes {
                out[guids.path] = data
                if source.container.stream("PrimitiveGuids/Header") != nil { out[String(guids.path.dropLast(4)) + "Header"] = libraryLE(UInt32(data.count / 24)) }
            }
        }
        guard !changes.isEmpty else { return out }
        out.merge(try placedModelStreams()) { _, model in model }
        /// `cut` (whole propblock records) rewritten through `edit` (`PcbSideStreams.records`), with its Header count, when a record changes.
        /// DF-1641: a stream a component flip patched (CustomMaskShapes) is rewritten from the flip's bytes.
        func rewrite(_ cut: CutStream, _ edit: ([String: String]) throws -> [String: String]?) throws {
            var cut = cut
            // drc-final W2: a violation stream a waiver or rule edit changed is renumbered from those bytes (`constraintStreams`).
            if let edited = constraintStreams[cut.path] {
                let walked = edited.withUnsafeBytes { CutStream.walk($0, framing: cut.framing, expected: nil) }
                guard walked.misfit == nil else { throw PcbWriteError.unsupported("\(cut.path) cannot be cut into its records after the waiver edit") }
                cut = CutStream(path: cut.path, framing: cut.framing, bytes: Data(edited), head: walked.head, records: walked.records, problems: [], headerCount: walked.records.count)
            } else if let moved = dependentStreams[cut.path] {
                let walked = moved.withUnsafeBytes { CutStream.walk($0, framing: cut.framing, expected: cut.records.count) }
                guard walked.misfit == nil else { throw PcbWriteError.unsupported("\(cut.path) cannot be cut into its records after the component move") }
                cut = CutStream(path: cut.path, framing: cut.framing, bytes: moved, head: walked.head, records: walked.records, problems: cut.problems, headerCount: cut.headerCount)
            }
            guard !cut.records.isEmpty else { return }
            guard cut.problems.isEmpty, cut.head.isEmpty else { throw PcbWriteError.unsupported("\(cut.path) does not cut into whole records") }
            let properties = cut.records.map { r in cut.bytes.withUnsafeBytes { SchematicDocument.properties(Data($0[r.lowerBound + 4..<r.upperBound])) } }
            let (data, count) = try Self.typed { try PcbSideStreams.records(cut.bytes, records: cut.records, properties: properties, edit: edit) }
            guard data != cut.bytes else { return }
            out[cut.path] = data
            let header = String(cut.path.dropLast(4)) + "Header"
            if source.container.stream(header) != nil || constraintStreams[header] != nil { out[header] = libraryLE(UInt32(count)) }
        }
        // The PRIMITIVEINDEX tables: a record without PRIMITIVEOBJECTID names the stream's own kind.
        for (name, own) in [("UniqueIDPrimitiveInformation", ""), ("ExtendedPrimitiveInformation", ""), ("CustomMaskShapes", "Pad"), ("ViaStructures", "Via"), ("PadViaLibraryLinks", "Pad")] {
            guard let cut = source.stream(name + "/Data") else { continue }
            try rewrite(cut, PcbSideStreams.indexEdit(path: cut.path) { p, i in try renumber(p["PRIMITIVEOBJECTID"] ?? own, i) })
        }
        // Violation streams: a violation or waiver naming a removed row is dropped (stale: Altium re-runs DRC, a
        // waiver of a deleted object has nothing to waive); one naming a saved kind without its index refuses (`structuralRefusal`).
        let words = Dictionary(StructuralKind.saved.flatMap { kind in kind.violationWords.map { ($0, kind.name) } }, uniquingKeysWith: { first, _ in first })
        // A `WaivedViolations` stream Waive created (drc-final W2) is renumbered too (`rewrite` reads its edited bytes).
        let created = source.stream(Self.waiverData) == nil && constraintStreams[Self.waiverData] != nil
            ? [CutStream(path: Self.waiverData, framing: .props, bytes: Data(), head: 0..<0, records: [], problems: [], headerCount: 0)] : []
        for cut in source.streams + created where Self.isViolationStream(cut.path) && cut.framing == .props {
            try rewrite(cut) { p in
                var edits: [String: String] = [:]
                for (key, word) in p where key.hasPrefix("PRIM") {
                    let i = key.dropFirst(4).prefix(while: \.isNumber)
                    guard !i.isEmpty, key == "PRIM\(i)ID" || key == "PRIM\(i)KIND", let name = words[word], changes[name] != nil else { continue }
                    guard let old = Int(p["PRIM\(i)INDEX"] ?? "") else { throw PcbWriteError.unsupported("\(cut.path) names a \(name.lowercased()) without its index") }
                    guard let new = try renumber(name, old) else { return nil }
                    if new != old { edits["PRIM\(i)INDEX"] = String(new) }
                }
                return edits
            }
        }
        return out
    }

    /// `Dimensions6/Data` as saved (`savedDimensionRecords`), with its Header count when a dimension is removed; empty when no
    /// record changes. DF-1232: a removal first refuses where a stream may name a dimension by ordinal (`dimensionRemovalCheck`).
    func dimensionStreams(_ changes: [String: OrdinalChanges]) throws -> [String: Data] {
        guard !changes.isEmpty || !board.removedDimensions.isEmpty else { return [:] }
        if !board.removedDimensions.isEmpty { try dimensionRemovalCheck() }
        guard let cut = source.stream("Dimensions6/Data"), let records = try savedDimensionRecords(changes) else { return [:] }
        guard cut.problems.isEmpty, cut.head.isEmpty, cut.records.count == board.dimensionRecords.count else { throw PcbWriteError.unsupported("\(cut.path) does not cut into whole records") }
        var out = [cut.path: records.reduce(into: Data()) { $0 += $1.bytes }]
        let header = String(cut.path.dropLast(4)) + "Header"
        if !board.removedDimensions.isEmpty, source.container.stream(header) != nil { out[header] = libraryLE(UInt32(records.count)) }
        return out
    }

    /// DF-1232: refuses dropping `Dimensions6` records when a stream may name a dimension by its ordinal. The 2026-11-19 corpus
    /// scan (the 10 boards with dimensions) finds none: no `PRIMITIVEOBJECTID`, `PRIM<i>ID` or `PRIM<i>KIND` naming a dimension, no
    /// `PrimitiveGuids` type id with Altium's dimension object id 13 (`OBJECTID=13`) as its low byte; only Fastino stores
    /// `PrimitiveGuids` (with unknown type ids). ponytail: fails closed on `PrimitiveGuids`, `SharedUnion` and a side stream
    /// naming a dimension; renumber them once a native file shows how they index dimensions.
    func dimensionRemovalCheck() throws {
        func refuse(_ why: String) throws -> Never { throw PcbWriteError.unsupported("Removing a dimension is not saved yet: \(why)") }
        if let cut = source.stream("Dimensions6/Data"), !cut.problems.isEmpty || !cut.head.isEmpty || cut.records.count != board.dimensionRecords.count {
            try refuse("\(cut.path) does not cut into whole records")
        }
        for record in board.dimensionRecords where !board.removedDimensions.contains(record.slot) {
            for (key, value) in Self.dimensionProperties(record.properties) where key.hasPrefix("REFERENCE") && key.hasSuffix("OBJECTID") && value == "13" {
                try refuse("Dimension(\(record.slot)) references a dimension")
            }
        }
        if source.stream("PrimitiveGuids/Data").map({ !$0.bytes.isEmpty }) == true { try refuse("PrimitiveGuids may name dimensions by ordinal") }
        if source.stream("SharedUnion/Data").map({ !$0.bytes.isEmpty }) == true { try refuse("SharedUnion names primitives") }
        let word = Data("=Dimension".utf8)
        for stream in source.streams where stream.path.lowercased().hasSuffix("/data") && !["dimensions6/data", "board6/data"].contains(stream.path.lowercased())
            && stream.bytes.range(of: word) != nil {
            let text = String(decoding: stream.bytes, as: UTF8.self)
            if text.contains(/(PRIMITIVEOBJECTID|PRIM[0-9]+ID|PRIM[0-9]+KIND)=Dimension(?![A-Za-z])/) { try refuse("\(stream.path) names a dimension") }
        }
    }

    /// DF-1232: `ShapeBasedComponentBodies6` when it has records: each one the shape-based twin of the `ComponentBodies6` record
    /// at its ordinal (the fixture's form; the corpus stores the two with equal counts), dropped with it.
    var shapeBodyTwins: CutStream? { source.stream("ShapeBasedComponentBodies6/Data").flatMap { $0.records.isEmpty ? nil : $0 } }

    /// DF-1232: refuses dropping `Components6` records where a stream names a component (or a row it owns) by ordinal and the
    /// writer does not renumber it: a `ShapeBasedComponentBodies6` not cut into one record per body (`shapeBodyTwins`), a
    /// `PrimitiveGuids` entry of an unknown type id whose low byte is the object id of a kind a deletion removes (the object id is
    /// the low byte of the known ids but for regions and bodies, 11 and 12; Fastino stores 0x050B, refused first on
    /// `SharedUnion` today) and a `PrimitiveParameters` group named by another kind's
    /// ordinal (`ID=<Kind>#n`; the corpus has `Component#n` only). DF-1442 renumbers the rest: `PrimitiveGuids` per kind
    /// (`structuralSideStreams`), the mask side table (`structuralSideStreams`, `boardAsSaved`), `PrimitiveParameters`
    /// `ID=Component#n` (`renumberedParameterGroups`: a removed component's groups dropped) and `Polygons6` `COMPONENT=`
    /// (`ecoSideStreams`: a polygon of a removed component stays, free). Kept as stored: room rules and `Models` data (a rule
    /// query or a model entry names nothing; Altium opens such files without repair). Every component class in `Classes6`, user
    /// ones included, drops the designator as Altium's re-save does (B1440: `savedClasses`, `followingComponents`).
    func componentRemovalCheck() throws {
        func refuse(_ why: String) throws -> Never { throw PcbWriteError.unsupported("Removing a component is not saved yet: \(why)") }
        if let twins = shapeBodyTwins, !twins.problems.isEmpty || !twins.head.isEmpty || twins.records.count != source.stream(StructuralKind.bodies.path)?.records.count {
            try refuse("ShapeBasedComponentBodies6 does not hold one record per body")
        }
        if let guids = source.stream("PrimitiveGuids/Data"), !guids.bytes.isEmpty {
            let known = Set((StructuralKind.saved + [Self.netsKind]).map(\.guid))
            let removable = Set(StructuralKind.saved.filter { $0.guid != StructuralKind.polygons.guid }.flatMap { [$0.guid & 0xFF, UInt32($0.type)] })
            for at in stride(from: 0, to: guids.bytes.count - guids.bytes.count % 24, by: 24) {
                let kind = guids.bytes.withUnsafeBytes { $0.le(at, UInt32.self) }
                if !known.contains(kind), removable.contains(kind & 0xFF) { try refuse(String(format: "PrimitiveGuids type 0x%04X may name a removed row by ordinal", kind)) }
            }
        }
        if let cut = source.stream("PrimitiveParameters/Data"), String(decoding: cut.bytes, as: UTF8.self).contains(/\|ID=(?!Component#)[A-Za-z]+#\d/) {
            try refuse("PrimitiveParameters names a primitive by ordinal")
        }
    }

    /// A stored violation stream (`T<RuleKind>Violation`) or `WaivedViolations`, by its path (as `structuralRefusal` classifies them).
    static func isViolationStream(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasSuffix("/data") && lower.contains("viola")
    }
    /// A violation stream's `Data` or `Header` path (what waiver edits and a rule delete's renumbering write, drc-final W2).
    static func isViolationPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return (lower.hasSuffix("/data") || lower.hasSuffix("/header")) && lower.contains("viola")
    }

    /// DF-1253: the streams naming a polygon by its `Polygons6` ordinal in a record's primitive header, by
    /// `source.streams` index: every `binrec` stream and `Connections6` (5.14). The ASCII variant's `POLYGON=` is never saved.
    var polygonIndexStreams: [Int] {
        source.streams.indices.filter { source.streams[$0].framing == .binary || source.streams[$0].path.caseInsensitiveCompare("Connections6/Data") == .orderedSame }
    }

    /// `data` (stream `path`, cut by `framing`: `binrec` or `Connections6`) with each record's polygon index (`UInt16` at offset 5
    /// of the header block: a pad's block 4, else block 0 or the length-prefixed payload) mapped by `polygons` (opened ordinal to
    /// saved one); none (0xFFFF), the board outline (0xFFFE) and an index past the opened polygons stay. A record outside
    /// `skipping` (opened ordinals the save removes) naming a deleted polygon refuses. DF-1232: `at` 7 and `what` "component"
    /// map the component index (offset 7) by the `Components6` ordinal changes the same way; eco-place: an index
    /// naming an appended slot saved at another ordinal (`OrdinalChanges.movedAppends`) names that ordinal.
    /// `first`: the saved ordinal of `data`'s first record, for the sentence (DF-1390: the commit check walks the appended records alone).
    static func renumberingPolygons(_ data: Data, framing: PcbFraming, _ polygons: OrdinalChanges, path: String, skipping: IndexSet = [], first: Int = 0,
                                    at offset: Int = 5, what: String = "polygon") throws -> Data {
        let moved = polygons.movedAppends ?? [:]
        return try renumberingHeaders(data, framing: framing, field: offset, skipping: skipping) { old, i in
            guard old < polygons.map.count else { return moved[old] ?? old }
            guard let new = polygons.map[old] else {
                throw PcbWriteError.unsupported("Removing a \(what) is not saved yet: \(path) record \(first + i) names \(what) \(old), which is deleted")
            }
            return new
        }
    }

    /// `data` with each record's header `UInt16` at `field` of the header block (3 net, 5 polygon, 7 component) mapped by
    /// `map(old, record)`; records in `skipping` and too short ones stay.
    static func renumberingHeaders(_ data: Data, framing: PcbFraming, field: Int, skipping: IndexSet = [], _ map: (Int, Int) throws -> Int) throws -> Data {
        var out = data
        let records = data.withUnsafeBytes { CutStream.walk($0, framing: framing, expected: nil).records }
        try out.withUnsafeMutableBytes { raw in
            func u32(_ at: Int) -> Int { Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
            for (i, r) in records.enumerated() where !skipping.contains(i) {
                // `at`: the header block's payload, after its length word.
                var at = r.lowerBound + (framing == .binary ? 5 : 4)
                if framing == .binary, raw[r.lowerBound] == 2 {
                    for _ in 0..<4 where at <= r.upperBound { at += 4 + u32(at - 4) }
                }
                guard at <= r.upperBound, u32(at - 4) >= field + 2, at + field + 2 <= r.upperBound else { continue }
                let old = Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: at + field, as: UInt16.self)))
                let new = try map(old, i)
                if new != old { raw.storeBytes(of: UInt16(new).littleEndian, toByteOffset: at + field, as: UInt16.self) }
            }
        }
        return out
    }

    /// The live `Dimensions6` records (edits included) with each `REFERENCE<i>PRIM` whose `REFERENCE<i>OBJECTID` is a saved
    /// kind's record type at its new ordinal (`dimensionRecord(_:setting:)`: only that value's bytes change); nil when none
    /// changes. DF-1120: a reference to a removed row becomes a reference to no object, as Altium stores a free one
    /// (`PRIM`, `OBJECTID` and `ANCHOR` -1, `OBJECTSTRING` `NoObject`); its point and `REFERENCES_COUNT` stay, so the
    /// stored geometry is kept. ponytail: whether Altium keeps the dimension or deletes it on such a delete is not observed (Guess).
    func renumberedDimensionRecords(_ changes: [String: OrdinalChanges]) throws -> [PCBDimensionRecord]? {
        let kinds = Dictionary(StructuralKind.saved.map { (Int($0.type), $0) }, uniquingKeysWith: { first, _ in first })
        var records = board.dimensionRecords, renumbered = false
        for (slot, record) in records.enumerated() {
            let p = Self.dimensionProperties(record.properties)
            var edits: [String: DimensionValue] = [:]
            for (key, value) in p where key.hasPrefix("REFERENCE") && key.hasSuffix("PRIM") {
                let i = key.dropFirst(9).dropLast(4)
                guard Int(i) != nil, let kind = p["REFERENCE\(i)OBJECTID"].flatMap(Int.init).flatMap({ kinds[$0] }), changes[kind.name] != nil, let old = Int(value) else { continue }
                guard let new = try Self.renumber(changes, kind.name, old) else {
                    for (suffix, text) in [("PRIM", "-1"), ("OBJECTID", "-1"), ("OBJECTSTRING", "NoObject"), ("ANCHOR", "-1")] where p["REFERENCE\(i)\(suffix)"] != nil {
                        edits["REFERENCE\(i)\(suffix)"] = .text(text)
                    }
                    continue
                }
                if new != old { edits[key] = .text(String(new)) }
            }
            guard !edits.isEmpty else { continue }
            records[slot] = try Self.dimensionRecord(record, setting: edits); renumbered = true
        }
        return renumbered ? records : nil
    }

    /// The `Dimensions6` records the save writes, in order: `renumberedDimensionRecords` (else the board's) without the removed
    /// ones (DF-1232, `Board.removedDimensions`); each keeps its opened `slot`. Nil when no record changes.
    func savedDimensionRecords(_ changes: [String: OrdinalChanges]) throws -> [PCBDimensionRecord]? {
        let renumbered = try renumberedDimensionRecords(changes)
        guard !board.removedDimensions.isEmpty else { return renumbered }
        return (renumbered ?? board.dimensionRecords).enumerated().filter { !board.removedDimensions.contains(UInt32($0.offset)) }.map(\.element)
    }

    /// The board as the saved file reopens it, for a comparison with the reopen: the live rows, the dimension records with their
    /// references renumbered by a structural save, (DF-1232) the removed dimensions dropped, later records and their geometry
    /// at their saved ordinal, and (DF-1253) each primitive's polygon reference at its polygon's saved ordinal.
    public func boardAsSaved() throws -> Board {
        let changes = structuralChanges()
        var saved = board
        // ECO E2: each primitive's and polygon's net reference at its net's saved ordinal (a removal renumbers them).
        if let nets = netOrdinals {
            func renumber<S: PrimitiveStorage>(_ table: inout Table<S>) throws {
                for id in Array(table.ids) {
                    var row = table[id]!
                    guard let n = row.header.net, let new = Self.savedNet(Int(n.slot), nets), new != Int(n.slot) else { continue }
                    row.header.net = NetID(n.document, UInt32(new))
                    try table.update(id, to: row)
                }
            }
            try renumber(&saved.tracks); try renumber(&saved.arcs); try renumber(&saved.vias); try renumber(&saved.fills); try renumber(&saved.pads)
            try renumber(&saved.texts); try renumber(&saved.regions); try renumber(&saved.shapeBasedRegions); try renumber(&saved.bodies)
            for id in Array(saved.polygons.ids) {
                var row = saved.polygons[id]!
                guard let n = row.net, let new = Self.savedNet(Int(n.slot), nets), new != Int(n.slot) else { continue }
                row.net = NetID(n.document, UInt32(new))
                try saved.polygons.update(id, to: row)
            }
        }
        guard !changes.isEmpty || !board.removedDimensions.isEmpty else { return saved }
        if let records = try savedDimensionRecords(changes) {
            let slots = Dictionary(uniqueKeysWithValues: records.enumerated().map { ($1.slot, UInt32($0)) })
            saved.dimensionRecords = records.enumerated().map { PCBDimensionRecord(slot: UInt32($0), prefix: $1.prefix, bytes: $1.bytes, properties: $1.properties, values: $1.values) }
            saved.dimensions = saved.dimensions.compactMap { d in slots[d.slot].map {
                PCBDimension(layer: d.layer, lines: d.lines, text: d.text, textPosition: d.textPosition, textHeight: d.textHeight, textWidth: d.textWidth,
                             textAngle: d.textAngle, mirrored: d.mirrored, textGap: d.textGap, slot: $0)
            } }
            saved.removedDimensions = []
        }
        // DF-1442: the mask side tables at their rows' saved ordinals (a removed row's entry dropped), as `structuralSideStreams`
        // rewrites `ExtendedPrimitiveInformation` and `CustomMaskShapes`.
        if !changes.isEmpty {
            func renumbered<V>(_ entries: [UInt32: V], _ kind: String) throws -> [UInt32: V] {
                Dictionary(uniqueKeysWithValues: try entries.compactMap { slot, value in try Self.renumber(changes, kind, Int(slot)).map { (UInt32($0), value) } })
            }
            saved.primitiveMasks = try saved.primitiveMasks.reduce(into: [:]) { out, entry in
                let kept = try renumbered(entry.value, entry.key)
                if !kept.isEmpty { out[entry.key] = kept }
            }
            saved.customMaskShapes = try renumbered(saved.customMaskShapes, StructuralKind.pads.name)
        }
        let polygons = changes[StructuralKind.polygons.name], components = changes[StructuralKind.components.name]?.renumbering
        if polygons != nil || components != nil {
            // ponytail: one row read per live primitive while a deletion stands (the save's reopen check only).
            // DF-1232: each row's component reference at its component's saved ordinal too (eco-place: a placed one's, `movedAppends`).
            let moved = components?.movedAppends ?? [:]
            func renumber<S: PrimitiveStorage>(_ table: inout Table<S>) throws {
                func saved(_ slot: UInt32, _ c: OrdinalChanges?, moved: [Int: Int] = [:]) -> UInt32? {
                    guard let c, let new = Int(slot) < c.map.count ? c.map[Int(slot)] : moved[Int(slot)], new != Int(slot) else { return nil }
                    return UInt32(new)
                }
                for id in Array(table.ids) {
                    var row = table[id]!, edited = false
                    if let p = row.header.polygon, let new = saved(p.slot, polygons) { row.header.polygon = PolygonID(p.document, new); edited = true }
                    if let o = row.header.component, let new = saved(o.slot, components, moved: moved) { row.header.component = ComponentID(o.document, new); edited = true }
                    if edited { try table.update(id, to: row) }
                }
            }
            try renumber(&saved.tracks); try renumber(&saved.arcs); try renumber(&saved.vias); try renumber(&saved.fills); try renumber(&saved.pads)
            try renumber(&saved.texts); try renumber(&saved.regions); try renumber(&saved.shapeBasedRegions); try renumber(&saved.bodies)
            // DF-1442: the parameter sets by saved component ordinal (a removed component's groups are dropped, `renumberedParameterGroups`).
            if let components {
                saved.componentParameters = Dictionary(saved.componentParameters.compactMap { slot, parameters in
                    (Int(slot) < components.map.count ? components.map[Int(slot)] : moved[Int(slot)] ?? Int(slot)).map { (UInt32($0), parameters) }
                }, uniquingKeysWith: { first, _ in first })
            }
        }
        return saved
    }

    /// Library helpers throw `LibraryError`; the writer reports `PcbWriteError`.
    static func typed<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch LibraryError.unsupported(let text) { throw PcbWriteError.unsupported(text) } catch LibraryError.malformed(let text) { throw PcbWriteError.unsupported(text) }
    }

    /// Streams whose ordinal text is understood (and the S2 table); any other stream whose text names
    /// a primitive ordinal is unclassified and refuses removals.
    static func isKnownOrdinalStream(_ storage: String) -> Bool {
        let s = storage.lowercased()
        return ["padvialibrarylinks", "viastructures", "waivedviolations", "dimensions6", "uniqueidprimitiveinformation",
                "extendedprimitiveinformation"].contains(s) || (s.hasPrefix("t") && s.contains("viola"))
    }

    /// Refuses removing the `kind` records at slots `removed` when data the writer does not renumber names such a record at or
    /// above the first removed ordinal k (plan B1, the S1 rule of `StructuralSpikeTests.checkUntouchedStreams`): the mask side
    /// table (`primitiveMasks`) when it has unread records (B1838: otherwise `structuralSideStreams` renumbers it), `Connections6` with records unless the D9 gate is on (`savesConnections6Removals`, or
    /// `connections6Removals` for this run), `SharedUnion`, a violation stream (`T*Violation`, `WaivedViolations`)
    /// naming the kind (`PRIM<i>ID`, `PRIM<i>KIND`) without its `PRIM<i>INDEX`, any unclassified stream whose text names a
    /// primitive ordinal, and a scanned stream (the PRIMITIVEINDEX tables, `Dimensions6`, a violation stream) that does not cut
    /// into whole records. The classified streams are renumbered by `structuralSideStreams` (DF-791; a dimension reference to a
    /// removed row names no object, DF-1120). Appends shift no ordinal and are not refused.
    func structuralRefusal(_ kind: StructuralKind, removing removed: [Int], connections6Removals: Bool? = nil) throws {
        // A net's ordinal is not a primitive ordinal: `netRefusal` (via `ecoRefusal`) and `renumberingNets` decide its removal.
        guard kind.path != Self.netsKind.path else { return }
        let k = removed.min() ?? 0
        func refuse(_ stream: String, _ what: String) throws -> Never {
            throw PcbWriteError.unsupported("Removing a \(kind.word) is not saved yet: \(stream) \(what)")
        }
        func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
        func matches(_ pattern: String, in text: String) -> [[String]] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { m in
                (0..<m.numberOfRanges).map { Range(m.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
            }
        }
        // DF-1442, B1838: `structuralSideStreams` renumbers the mask side table (`ExtendedPrimitiveInformation`, a removed row's
        // entry dropped) and `boardAsSaved` its entries, so every removal saves past it (DM3370's repour: the entry of component
        // region 143 follows the 28 removed pour pieces below it). A table with unread records (`maskIssues`) may name the kind
        // where the writer cannot see it: an entry past the first removed row refuses there.
        if !originalBoard.maskIssues.isEmpty, let slot = originalBoard.primitiveMasks[kind.name]?.keys.filter({ Int($0) >= k }).min() {
            try refuse("the mask side table", "names \(kind.word) \(slot)")
        }
        let prim = Data("PRIM".utf8)
        for stream in source.streams where !stream.bytes.isEmpty {
            let lower = stream.path.lowercased()
            guard lower.hasSuffix("/data") else { continue }
            let storage = String(lower.dropLast(5))
            // A stream read record by record with a cut problem may hide a record naming an ordinal.
            func scanned() throws { if !stream.problems.isEmpty { try refuse(stream.path, "does not cut into whole records") } }
            switch storage {
            case "connections6":
                // D9: a record names a net, polygon and component index and two points, no primitive ordinal: with
                // the gate on the stream is kept byte for byte; off, removals refuse (pcb-editing, Connections6).
                try scanned()
                if !stream.records.isEmpty && !(connections6Removals ?? Self.savesConnections6Removals) {
                    try refuse(stream.path, "holds stored connection lines and the D9 gate is off")
                }
            case "sharedunion":
                try refuse(stream.path, "names primitives")
            case "custommaskshapes", "viastructures", "padvialibrarylinks", "dimensions6":
                try scanned()
            default:
                let violations = storage.contains("viola")
                guard violations || (!Self.isKnownOrdinalStream(storage) && [.props, .prefixedProps, .opaque].contains(stream.framing) && !storage.hasPrefix("models") && stream.bytes.count <= 20_000_000),
                      stream.bytes.range(of: prim) != nil else { continue }
                if violations {
                    // `PRIM<i>ID` or `PRIM<i>KIND` names the kind, `PRIM<i>INDEX` its ordinal; a record without the index refuses.
                    guard stream.framing == .props else { continue }
                    try scanned()
                    for r in stream.records {
                        let record = text(stream.bytes[stream.bytes.startIndex + r.lowerBound..<stream.bytes.startIndex + r.upperBound])
                        for m in matches(#"PRIM(\d+)(ID|KIND)=(\#(kind.violationWords.joined(separator: "|")))(?![A-Za-z])"#, in: record)
                        where matches(#"PRIM\#(m[1])INDEX=(\d+)"#, in: record).isEmpty {
                            try refuse(stream.path, "names \(kind.word) (no index)")
                        }
                    }
                } else if !matches(#"PRIMITIVEINDEX|PRIM\d*INDEX|REFERENCE\d+PRIM"#, in: text(stream.bytes)).isEmpty {
                    try refuse(stream.path, "names primitive ordinals the writer does not renumber")
                }
            }
        }
    }
    /// The `Dimensions6` records that differ from the opened ones, with their source record ranges: each must be its opened record
    /// with values replaced (same slot, prefix and keys, the `uint32` length matching, read back as the reader reads it).
    func editedDimensions() throws -> [(record: PCBDimensionRecord, range: Range<Int>)] {
        let new = board.dimensionRecords, old = originalBoard.dimensionRecords
        guard new != old else { return [] }
        guard let stream = source.stream("Dimensions6/Data"), new.count == old.count, stream.records.count == old.count else {
            throw PcbWriteError.unsupported("dimension record count change")
        }
        var changed: [(record: PCBDimensionRecord, range: Range<Int>)] = []
        for (record, opened) in zip(new, old) where record != opened {
            let range = stream.records[Int(opened.slot)], bytes = record.bytes
            // The length is 24 bits, the fourth byte a flag; every byte outside the value ranges is the opened one,
            // the V7 layer keys a layer change adds or cuts aside (B1802, `dimensionLayerForm`).
            func outside(_ r: PCBDimensionRecord) -> [UInt8] {
                let values = r.properties.map(\.valueRange)
                return r.bytes.indices.filter { i in !(2..<5).contains(i) && !values.contains { $0.contains(i) } }.map { r.bytes[$0] }
            }
            let (bare, openedBare) = (Self.dimensionRecordWithoutV7Layer(record), Self.dimensionRecordWithoutV7Layer(opened))
            guard record.slot == opened.slot, bytes.count >= 6,
                  bytes[2..<5].enumerated().reduce(0, { $0 | Int($1.element) << (8 * $1.offset) }) == bytes.count - 6,
                  bare.properties.map(\.key) == openedBare.properties.map(\.key), outside(bare) == outside(openedBare),
                  stream.bytes.withUnsafeBytes({ Array($0[range]) }) == opened.bytes,
                  Self.dimensionRecord(slot: record.slot, bytes: bytes) == record else { throw PcbWriteError.unsupported("dimension record edit") }
            changed.append((record, range))
        }
        return changed
    }
    /// Live pad slots whose stack index names a stack that differs from the opened board's at that index (absent in one counts
    /// as different), or that no stack holds: a stack edit may leave such a pad's row unchanged (a rounded rectangle keeps the
    /// main shape byte). Empty when the stacks are the opened ones.
    func padSlotsWithEditedStacks() -> [Int] {
        let new = board.padStacks, old = originalBoard.padStacks
        guard new != old else { return [] }
        let edited = (0..<max(new.count, old.count)).map { i in (new.indices.contains(i) ? new[i] : nil) != (old.indices.contains(i) ? old[i] : nil) }
        let pads = board.pads, stacks = pads.columns.stack
        var slots: [Int] = [], s = 0
        while s < pads.slotCount { // `while`: Debug iterates a range through generic witnesses
            if pads.isLive(s), let index = stacks[s].map(Int.init), index >= edited.count || edited[index] { slots.append(s) }
            s += 1
        }
        return slots
    }
    /// Whether an outline record (region, shape region, body) moved to another layer with its matching layer byte (a component flip).
    static func flippedOutline(_ header: PrimitiveHeader, _ byte: UInt8?, _ original: PrimitiveHeader) -> Bool {
        header.layer != original.layer && byte != nil && byte == header.layer.legacyByte
    }
    /// An outline record's header for `RecordEncoder.header`: its layer is the layer byte and V7_LAYER (`outlineLayer`).
    static func outlineHeader(_ header: PrimitiveHeader, _ original: PrimitiveHeader) -> PrimitiveHeader {
        var h = header
        h.layer = original.layer
        return h
    }
    /// The D9 gate (pcb-copper 2026-11-19): whether a structural save removes rows on a board whose `Connections6` holds records.
    /// On (Altium opens such a file with its connection lines intact, DRC drops only
    /// the removed via's Dead Copper). Read in exactly two places, both with a per-run override: `structuralRefusal`'s
    /// `Connections6` case and the moved-polygon check of `preservingOutput`.
    public static let savesConnections6Removals = true
    static let stackLayerRefusal = "Save the layer stack edit before changing primitive layers"
    static let stackStructuralRefusal = "Save the layer stack edit before adding or removing primitives"
    static let regionTwinRefusal = "Adding or removing a region is not saved: this board's Regions6 and ShapeBasedRegions6 tables do not hold the same regions slot by slot"
    static let framedTextRefusal = "Adding a framed or inverted text is not saved yet: the board has no text with the same box to copy"
    /// The C2b gate (pcb-copper 2026-11-19): whether the writer saves a moved or reshaped polygon (outline rewritten, `POURED=FALSE`
    /// where stored, pour pieces removed). On (Altium opens such a file with the
    /// polygon unpoured, Repour All pours it at its new place, DRC unchanged).
    /// Read once per opened board (`savesPolygonEditsAtOpen`, then `polygonEditBlocker`); a board opened inside
    /// `$savesPolygonEdits.withValue(false)` refuses every polygon edit.
    @TaskLocal public static var savesPolygonEdits = true
    /// The DF-1253 gate (writer-debt 2026-11-19), independent of `savesPolygonEdits`: whether the writer saves a deleted polygon
    /// (record dropped, later polygon indices renumbered). On: Altium 26.1.1
    /// opens the renumbered board, Repour All changes nothing. Read once per opened board (`savesPolygonRemovalsAtOpen`); tests
    /// open the board inside `$savesPolygonRemovals.withValue(false)` to run the refusal path.
    @TaskLocal public static var savesPolygonRemovals = true
    /// The ECO E2 gate (eco-sync plan): whether the writer saves Nets6 appends, renames of another length and removals (every
    /// stored net index renumbered), Classes6 edits, PrimitiveParameters edits of components and a `SOURCEUNIQUEID` of another
    /// length. On (Altium reads the result); stays a TaskLocal so tests can turn it off. Read once per opened
    /// board (`savesEcoChangesAtOpen`); tests open the board inside `$savesEcoChanges.withValue(false)` for the refusal.
    @TaskLocal public static var savesEcoChanges = true
    /// An ECO edit while `savesEcoChanges` is off (E2c turns it into the popup's problem line).
    public static let ecoChangeRefusal = "Net, class, parameter and source link edits are not saved on this board."
    /// The eco-place E3 gate: whether the writer saves a placed component or a changed footprint (`ecoPlacementBlocker`). On (Altium reads the result); stays a TaskLocal so tests can turn it off. Read once per opened board (`savesEcoPlacementsAtOpen`).
    @TaskLocal public static var savesEcoPlacements = true
    /// A polygon deletion while `savesPolygonRemovals` is off.
    public static let polygonRemovalRefusal = "A deleted polygon cannot be saved yet: it waits for a check of the renumbered file. Undo the deletion to save, or delete the polygon outside Swiftium."
    /// pcb-copper C2a: the save of a canvas polygon edit (move, reshape, delete: its pour pieces removed with it) while `savesPolygonEdits`
    /// is off (on by default since 2026-11-19; only a test opens a board with it off).
    public static let polygonEditRefusal = "A moved, reshaped or deleted polygon cannot be saved yet: repour it outside Swiftium, or undo the polygon edit to save."
    static let polygonConnectionsRefusal = "A moved or reshaped polygon is not saved on this board: its pour pieces are removed, the board stores connection lines (Connections6) and the D9 gate is off."
    /// DF-1390: an unpoured (moved, reshaped or pasted) polygon whose record stores POURED in a spelling other than T, F, TRUE or FALSE.
    static let polygonPouredRefusal = "A moved or reshaped polygon is not saved: its record stores POURED in a form other than T, F, TRUE or FALSE, so it cannot be marked unpoured. Repour it outside Swiftium, or undo the polygon edit to save."
    /// The DF-1251 gate (pcb-debt 2026-11-19), independent of the others: whether the writer saves a polygon outline with another
    /// vertex count (a vertex added or removed on the canvas: the record's vertex key block rewritten, `polygonVertexBlock`). On:
    /// a corner added and removed, Altium 26.1.1 reads it all good. Read once per
    /// opened board (`savesPolygonVertexCountsAtOpen`); tests open the board inside `$savesPolygonVertexCounts.withValue(false)`
    /// to run the refusal path.
    @TaskLocal public static var savesPolygonVertexCounts = true
    /// A polygon outline with another vertex count while `savesPolygonVertexCounts` is off.
    public static let polygonVertexCountRefusal = "A polygon outline with another vertex count is not saved yet."
    static let polygonVertexBlockRefusal = "A polygon outline with another vertex count is not saved: this record does not store its vertex keys as one block, vertex by vertex."
    /// The pcb-arcs A1 gate (DF-1251 arc part), independent of the others: whether the writer saves a polygon outline whose arcs
    /// were reshaped on the canvas (a corner of an arc edge dragged, a corner inserted on an arc, a corner next to an arc removed:
    /// `reshapedArcs`). On (Altium reads the result); stays a TaskLocal so tests can turn it off. Read once per
    /// opened board (`savesPolygonArcEditsAtOpen`); tests open the board inside `$savesPolygonArcEdits.withValue(false)` for the refusal.
    @TaskLocal public static var savesPolygonArcEdits = true
    /// A polygon outline with a reshaped arc while `savesPolygonArcEdits` is off.
    public static let polygonArcEditRefusal = "A polygon outline with a reshaped arc is not saved yet: it waits for a check of the saved file."
    /// The polygon slots pointed at another outline since the open (`BoardDelta.polygonMoved`, `polygonReshaped`) and whether a
    /// polygon was removed (`polygonRemoved`), whether an outline has another vertex count (DF-1251) and whether one has reshaped
    /// arcs (pcb-arcs A1: its arc vertices are not the stored ones, and it is no translation or turn, `isRigidOutline`).
    var polygonEdits: (outlines: Set<Int>, removed: Bool, recounted: Bool, reshapedArcs: Bool) {
        let a = originalBoard.polygons, b = board.polygons
        guard !b.sharesContent(with: a) else { return ([], false, false, false) }
        let slots = (b.slotCount >= a.slotCount ? b.slotsThatMayDiffer(from: a, growing: true) : a.slotsThatMayDiffer(from: b, growing: true))
            ?? Array(0..<max(a.slotCount, b.slotCount))
        var outlines: Set<Int> = [], removed = false, recounted = false, reshapedArcs = false
        for s in slots where s < a.slotCount && a.isLive(s) {
            if s >= b.slotCount || !b.isLive(s) { removed = true } else if a.columns.outline[s] != b.columns.outline[s] {
                outlines.insert(s)
                let (o, n) = (a.columns.outline[s], b.columns.outline[s])
                guard o < UInt32(originalBoard.shapeOutlines.count), n < UInt32(board.shapeOutlines.count) else { continue }
                let (was, now) = (originalBoard.shapeOutlines[o], board.shapeOutlines[n])
                if was.count != now.count { recounted = true }
                if Set(was.filter(\.isArc)) != Set(now.filter(\.isArc)), !Self.isRigidOutline(was, now) { reshapedArcs = true }
            }
        }
        return (outlines, removed, recounted, reshapedArcs)
    }
    /// Whether `new` is `old` translated, or turned a whole number of quarter turns about its first vertex and translated (the canvas
    /// move, pcb-rotate R2's `polygonTurned`): every vertex and arc centre moved as one, kinds and radii kept; or (DF-1486) an outline
    /// with an arc turned by any other angle within its tick rounding (`turnedRigidly`). Shared by the commit check and the writer's gates.
    public static func isRigidOutline<C: Collection<ShapeVertex>>(_ old: C, _ new: C) -> Bool {
        guard old.count == new.count, let o = old.first, let n = new.first else { return old.isEmpty && new.isEmpty }
        return (0..<4).contains { k in
            func moved(_ x: Int64, _ y: Int64) -> (Int64, Int64) {
                let dx = x - o.x, dy = y - o.y
                let (tx, ty): (Int64, Int64) = switch k { case 0: (dx, dy); case 1: (-dy, dx); case 2: (-dx, -dy); default: (dy, -dx) }
                return (tx + n.x, ty + n.y)
            }
            return zip(old, new).allSatisfy { a, b in
                moved(a.x, a.y) == (b.x, b.y) && b.isArc == a.isArc && (!a.isArc || (moved(a.centerX, a.centerY) == (b.centerX, b.centerY) && b.radius == a.radius))
            }
        } || turnedRigidly(Array(old), Array(new))
    }
    /// DF-1486: whether corners `b` are corners `a` (with an arc vertex) turned by any angle (the first arc's start angle gives it)
    /// and moved, as `BoardDelta.turned(_:degrees:about:)` places them: each corner and arc centre within its tick rounding (1.5 ticks
    /// per axis from the first corner), every arc's radius kept and both its angles plus the turn.
    static func turnedRigidly(_ a: [ShapeVertex], _ b: [ShapeVertex]) -> Bool {
        guard a.count == b.count, let i = a.firstIndex(where: \.isArc), b[i].isArc else { return false }
        let d = b[i].startAngle - a[i].startAngle, r = d * .pi / 180, (c, s) = (cos(r), sin(r)), (o, n) = (a[0], b[0])
        func near(_ x: Int64, _ y: Int64, _ tx: Int64, _ ty: Int64) -> Bool {
            let dx = Double(x - o.x), dy = Double(y - o.y)
            return abs(Double(n.x) + dx * c - dy * s - Double(tx)) <= 1.5 && abs(Double(n.y) + dx * s + dy * c - Double(ty)) <= 1.5
        }
        func same(_ e: Double) -> Bool { let m = abs((e - d).truncatingRemainder(dividingBy: 360)); return m < 1e-6 || m > 360 - 1e-6 }
        return zip(a, b).allSatisfy { a, b in
            near(a.x, a.y, b.x, b.y) && a.isArc == b.isArc
                && (!a.isArc || (near(a.centerX, a.centerY, b.centerX, b.centerY) && a.radius == b.radius && same(b.startAngle - a.startAngle) && same(b.endAngle - a.endAngle)))
        }
    }
    /// The DF-1232 gate (pcb-debt 2026-11-19), independent of the others: whether the writer saves a deleted dimension (its
    /// `Dimensions6` record dropped, later records one ordinal lower, the Header count following). On (Altium reads the result); stays a TaskLocal so tests can turn it off. Read once per opened board
    /// (`savesDimensionRemovalsAtOpen`); tests open the board inside `$savesDimensionRemovals.withValue(false)` for the refusal.
    @TaskLocal public static var savesDimensionRemovals = true
    /// A dimension deletion while `savesDimensionRemovals` is off.
    public static let dimensionRemovalRefusal = "A deleted dimension cannot be saved yet: it waits for a check of the file without it. Undo the deletion to save, or delete the dimension outside Swiftium."
    /// The DF-1232 component gate (pcb-debt 2026-11-19), independent of the others: whether the writer saves a deleted component
    /// (its `Components6` record and every row it owns dropped, later component indices renumbered). On (Altium reads the result); stays a TaskLocal so tests can turn it off. Read once per opened board (`savesComponentRemovalsAtOpen`).
    @TaskLocal public static var savesComponentRemovals = true
    /// The save-base gate, on (Altium reads the result): whether one save holds both a component
    /// deletion and a placement (`placedWithRemovalRefusal` while off). One `OrdinalChanges` maps every component index once: removed
    /// slots gone, survivors shifted, the appended slots after them (`movedAppends`). Stays a TaskLocal so tests can turn it off. Read
    /// once per opened board (`savesComponentRemoveAndPlaceAtOpen`); tests open the board inside `$savesComponentRemoveAndPlace.withValue(false)`.
    @TaskLocal public static var savesComponentRemoveAndPlace = true
    /// The pcb-paste C1 gate, independent of the others: whether the writer saves a polygon pasted on the canvas (a Polygons6
    /// record cloned from its source's and appended, a `PrimitiveGuids` entry where the stream stores polygon entries). On (Altium reads the
    /// result); stays a TaskLocal so tests can turn it off. Read once per opened board
    /// (`savesPolygonAddsAtOpen`); tests open the board inside `$savesPolygonAdds.withValue(false)` for the refusal.
    @TaskLocal public static var savesPolygonAdds = true
    /// A pasted polygon while `savesPolygonAdds` is off.
    public static let polygonAddRefusal = "A pasted polygon is not saved yet: it waits for a check of the saved file."
    static let polygonAddDanglingRefusal = "A pasted polygon is not saved on this board: a stored object names a polygon record the file does not hold, and the pasted polygon would take its place."
    /// A component deletion while `savesComponentRemovals` is off.
    public static let componentRemovalRefusal = "A deleted component is not saved on this board. Undo the deletion to save, or delete the component outside Swiftium."
    /// R2b (DF-1410): the live polygon slots owning a region appended since the open, a repoured pour's new pieces
    /// (`PcbPour.delta`). Saved behind the C2b gate: Regions6 and ShapeBasedRegions6 appends, the old pieces removed, POURED kept.
    /// R3b: also those owning a track appended since the open (a hatched pour's new tracks), saved as Tracks6 appends.
    var repouredPolygons: Set<Int> {
        func owners<S: PrimitiveStorage>(_ b: Table<S>, _ a: Table<S>) -> [Int] {
            guard b.slotCount > a.slotCount else { return [] }
            return (a.slotCount..<b.slotCount).compactMap { s in
                guard b.isLive(s), let p = b.columns.row(at: s, document: board.document).header.polygon, board.polygons.isLive(Int(p.slot)) else { return nil }
                return Int(p.slot)
            }
        }
        return Set(owners(board.regions, originalBoard.regions) + owners(board.tracks, originalBoard.tracks))
    }
    /// Why the writer refuses this version's polygon edits or (DF-1232) dimension removals, before any other rule; nil when none
    /// stands or it saves them (C2b). While one stands the commit check and the recovery snapshot skip the version
    /// (`PcbConstraintArchive`): the edit applies on screen and in undo, only the save refuses it.
    public var polygonEditBlocker: String? {
        if !board.removedDimensions.isEmpty, !savesDimensionRemovalsAtOpen { return Self.dimensionRemovalRefusal }
        if !savesComponentRemovalsAtOpen, ordinalChanges(of: .components)?.removes == true { return Self.componentRemovalRefusal }
        if !savesPolygonAddsAtOpen, ordinalChanges(of: .polygons)?.appended.isEmpty == false { return Self.polygonAddRefusal }
        let e = polygonEdits
        guard e.removed || !e.outlines.isEmpty || !repouredPolygons.isEmpty else { return nil }
        guard savesPolygonEditsAtOpen else { return Self.polygonEditRefusal }
        if e.removed, !savesPolygonRemovalsAtOpen { return Self.polygonRemovalRefusal }
        if e.recounted, !savesPolygonVertexCountsAtOpen { return Self.polygonVertexCountRefusal }
        if e.reshapedArcs, !savesPolygonArcEditsAtOpen { return Self.polygonArcEditRefusal }
        // DF-1254: a component move plan saves with the polygon edit (the plan's pool check).
        return nil
    }
    public static let pourPieceRefusal = "Adding or removing a piece of a polygon pour is not saved: the pour owns it (repour it outside Swiftium)"
    static let oneCharacterNameRefusal = "A one-character name cannot be stored in this polygon's character-list NAME: kept as stored"
    static let polygonNameRefusal = "This polygon name does not reopen as typed in the record's stored form (one character, or digits and commas only), kept as stored"

    /// DF-1251: a polygon record's vertex keys rewritten for `vertices`, another count than the stored `opened`. The stored keys must
    /// be one run of `KEY<i>=value` tokens, vertex by vertex, each in vertex 0's key order (every corpus record: KIND VX VY CX CY
    /// SA EA R), else it refuses. A new vertex equal to a stored one takes that one's value tokens (an arc vertex keeps its SA and
    /// EA lexemes); another vertex those of the first stored vertex of its kind (pcb-arcs A1: an arc vertex too; else vertex 0's,
    /// its KIND rewritten), its changed coordinates in their lexeme style. The tokens around the block stay byte for byte; the record resizes.
    static func polygonVertexBlock(_ e: inout RecordEncoder, opened: [ShapeVertex], vertices: [ShapeVertex]) throws {
        typealias Token = (field: String, index: Int, range: Range<Int>, value: [UInt8])
        let (tokens, stored) = e.bytes.withUnsafeBytes { raw -> ([Token], [UInt8]) in
            let p = UnsafeRawBufferPointer(rebasing: raw[4...])
            var tokens: [Token] = []
            forEachProperty(p) { key, value in
                for prefix: StaticString in ["VX", "VY", "KIND", "CX", "CY", "R", "SA", "EA"] {
                    if let index = p.index(key, prefix, "") { tokens.append(("\(prefix)", index, key.lowerBound..<value.upperBound, Array(p[value]))); break }
                }
            }
            return (tokens, tokens.first.map { Array(p[$0.range.lowerBound..<tokens.last!.range.upperBound]) } ?? [])
        }
        let template = tokens.prefix { $0.index == 0 }.map(\.field), width = template.count
        func block(_ values: [[[UInt8]]]) -> [UInt8] {
            var out: [UInt8] = []
            for (i, fields) in values.enumerated() {
                for (k, value) in fields.enumerated() {
                    if !out.isEmpty { out.append(UInt8(ascii: "|")) }
                    out += Array("\(template[k])\(i)=".utf8) + value
                }
            }
            return out
        }
        guard width > 0, tokens.count == width * opened.count,
              tokens.indices.allSatisfy({ tokens[$0].index == $0 / width && tokens[$0].field == template[$0 % width] }) else {
            throw PcbWriteError.unsupported(polygonVertexBlockRefusal)
        }
        let values = (0..<opened.count).map { j in tokens[j * width..<(j + 1) * width].map(\.value) }
        // Exactly the canonical run (no other key, spacing or case inside it).
        guard block(values) == stored else { throw PcbWriteError.unsupported(polygonVertexBlockRefusal) }
        func coordinate(_ field: String, _ v: ShapeVertex) -> Int64 {
            switch field { case "VX": v.x; case "VY": v.y; case "CX": v.centerX; case "CY": v.centerY; default: v.radius }
        }
        let written = vertices.enumerated().map { (i, v) -> [[UInt8]] in
            let same: Int? = i < opened.count && opened[i] == v ? i : opened.firstIndex(of: v)
            if let j = same { return values[j] }
            // pcb-arcs A1: the first stored vertex of its kind (an arc keeps an arc's lexemes), else vertex 0, KIND rewritten; a changed
            // angle in the Delphi real form (`angleText`). A reshaped arc saves behind `savesPolygonArcEdits` (`polygonEditBlocker`).
            let t = opened.firstIndex(where: { $0.isArc == v.isArc }) ?? 0, was = opened[t]
            var fields = values[t]
            for (k, field) in template.enumerated() {
                if field == "KIND" { if v.isArc != was.isArc { fields[k] = Array((v.isArc ? "1" : "0").utf8) }; continue }
                if field == "SA" || field == "EA" {
                    let (value, before) = field == "SA" ? (v.startAngle, was.startAngle) : (v.endAngle, was.endAngle)
                    if value.bitPattern != before.bitPattern { fields[k] = Array(angleText(value).utf8) }
                    continue
                }
                let value = coordinate(field, v), before = coordinate(field, was)
                guard value != before else { continue }
                let token = String(decoding: fields[k], as: UTF8.self)
                let lexeme = PropertyLexeme(token, coordinate: true).flatMap { $0.coordinate(before, originalTicks: before) == token ? $0 : nil }
                fields[k] = Array((lexeme?.coordinate(value, originalTicks: before) ?? coordinateText(value)).utf8)
            }
            return fields
        }
        try e.resizeValue(tokens[0].range.lowerBound..<tokens[tokens.count - 1].range.upperBound, to: Data(block(written)))
    }

    /// pcb-arcs A1: an angle as Altium writes a polygon's SA/EA, the Delphi real form " 1.80000000000000E+0002", when that reopens to
    /// exactly `value`, else `String(value)` (shortest round trip).
    static func angleText(_ value: Double) -> String {
        let s = String(format: "%.14E", locale: Locale(identifier: "en_US_POSIX"), value)
        guard let e = s.firstIndex(of: "E"), let exponent = Int(s[s.index(after: e)...]) else { return String(value) }
        let delphi = (value < 0 ? "" : " ") + s[..<e] + "E" + (exponent < 0 ? "-" : "+") + String(format: "%04d", abs(exponent))
        return Double(delphi.trimmingCharacters(in: .whitespaces)) == value ? delphi : String(value)
    }

    /// A polygon's changed `NAME` (with `AUTONAME` cleared), `POURINDEX`, `IGNOREVIOLATIONS` and pour settings (`HATCHSTYLE`,
    /// `TRACKWIDTH`, `GRIDSIZE`, `POUROVER`/`POUROVERSTYLE`, `REMOVEDEAD`, `REMOVEISLANDSBYAREA`/`AREATHRESHOLD`,
    /// `REMOVENECKS`/`NECKWIDTHTHRESHOLD`; pcb-editing `#polygon-fields`), each where the record stores
    /// it (a key is never inserted), at any length: the record and its length prefix resize, so every key is looked up afresh.
    static func polygonFields(_ r: Polygon, _ o: Polygon, _ e: inout RecordEncoder) throws {
        func pick(_ key: StaticString) -> (pick: Pick, twins: Int)? {
            e.bytes.withUnsafeBytes { raw in
                let p = UnsafeRawBufferPointer(rebasing: raw[4...])
                var twins = 0
                forEachProperty(p) { k, _ in if p.matches(p.twin(k).0, key) { twins += 1 } }
                return Values(p, [key])[0].map { ($0, twins) }
            }
        }
        if r.name != o.name {
            // A `%UTF8%`/`UNICODE__` twin would keep the old name (none in the 2026-11-06 corpus).
            guard let (name, twins) = pick("NAME"), twins == 1 else { throw PcbWriteError.unsupported("polygon name not stored as one NAME key, kept as stored") }
            let list = e.bytes.withUnsafeBytes { PcbImport.isNameList(UnsafeRawBufferPointer(rebasing: $0[4...]), name) }
            if list, r.name.utf16.count == 1 { throw PcbWriteError.unsupported(oneCharacterNameRefusal) }
            let encoded = list ? Data(r.name.utf16.map(String.init).joined(separator: ",").utf8) : name.encoding == .utf8 ? Data(r.name.utf8) : r.name.data(using: .windowsCP1252)
            guard let encoded, !encoded.contains(0), !encoded.contains(UInt8(ascii: "|")) else { throw PcbWriteError.unsupported(RecordEncoder.textEncodingRefusal + " and no |") }
            try e.resizeValue(name.range, to: encoded)
            guard let reread = pick("NAME"), e.bytes.withUnsafeBytes({ PcbImport.polygonName(UnsafeRawBufferPointer(rebasing: $0[4...]), reread.pick) }) == r.name else {
                throw PcbWriteError.unsupported(polygonNameRefusal)
            }
            // (Altium 26.1.1 2026-11-17): with AUTONAME=TRUE Altium regenerates the name on open (`3V3_WIFI_L06_P070`), so a
            // renamed polygon stores AUTONAME=FALSE where the key is stored.
            if let (auto, _) = pick("AUTONAME") { try e.booleanProperty(auto.range, value: false, resizable: true) }
        }
        if r.pourIndex != o.pourIndex {
            guard let value = r.pourIndex, let (pour, _) = pick("POURINDEX") else { throw PcbWriteError.unsupported("polygon pour order not stored in its record") }
            try e.resizeValue(pour.range, to: String(value))
        }
        if r.ignoreViolations != o.ignoreViolations {
            guard let value = r.ignoreViolations, let (flag, _) = pick("IGNOREVIOLATIONS") else { throw PcbWriteError.unsupported("polygon ignore violations not stored in its record") }
            try e.booleanProperty(flag.range, value: value, resizable: true)
        }
        // pour-fields P1: the pour settings, each where the record stores its key (never inserted), at any length.
        func refused(_ key: StaticString) -> PcbWriteError { .unsupported("polygon \(key) not stored in its record") }
        // A `%UTF8%`/`UNICODE__` twin would keep the old value, so a setting is edited only where it is stored as one key.
        func single(_ key: StaticString) throws -> Pick {
            guard let (found, twins) = pick(key) else { throw refused(key) }
            guard twins == 1 else { throw PcbWriteError.unsupported("polygon \(key) not stored as one \(key) key, kept as stored") }
            return found
        }
        if r.hatchStyle != o.hatchStyle {
            guard let style = polygonHatchStyles.first(where: { $0.caseInsensitiveCompare(r.hatchStyle) == .orderedSame }) else { throw PcbWriteError.unsupported("polygon fill style \(r.hatchStyle) is not a stored polygon fill style") }
            let hatch = try single("HATCHSTYLE")
            try e.resizeValue(hatch.range, to: style)
        }
        // A coordinate in its stored lexeme style where that holds the value (as `polygonVertexBlock`), else `coordinateText`.
        func coordinate(_ key: StaticString, _ value: Int64?, _ was: Int64?) throws {
            guard value != was else { return }
            guard let value, let was else { throw refused(key) }
            let found = try single(key)
            let token = String(decoding: e.bytes[4 + found.range.lowerBound..<4 + found.range.upperBound], as: UTF8.self)
            let lexeme = PropertyLexeme(token, coordinate: true).flatMap { $0.coordinate(was, originalTicks: was) == token ? $0 : nil }
            try e.resizeValue(found.range, to: lexeme?.coordinate(value, originalTicks: was) ?? coordinateText(value))
        }
        func flag(_ key: StaticString, _ value: Bool?, _ was: Bool?) throws {
            guard value != was else { return }
            guard let value else { throw refused(key) }
            let found = try single(key)
            try e.booleanProperty(found.range, value: value, resizable: true)
        }
        try coordinate("TRACKWIDTH", r.trackWidth, o.trackWidth)
        try coordinate("GRIDSIZE", r.pour.gridSize, o.pour.gridSize)
        try coordinate("NECKWIDTHTHRESHOLD", r.pour.neckWidthThreshold, o.pour.neckWidthThreshold)
        try flag("POUROVER", r.pour.pourOver, o.pour.pourOver)
        try flag("REMOVEDEAD", r.pour.removeDead, o.pour.removeDead)
        try flag("REMOVEISLANDSBYAREA", r.pour.removeIslandsByArea, o.pour.removeIslandsByArea)
        try flag("REMOVENECKS", r.pour.removeNecks, o.pour.removeNecks)
        if r.pour.pourOverStyle != o.pour.pourOverStyle {
            guard let value = r.pour.pourOverStyle else { throw refused("POUROVERSTYLE") }
            let style = try single("POUROVERSTYLE")
            try e.resizeValue(style.range, to: String(value))
        }
        // `AREATHRESHOLD` in ticks² as the corpus writes it: six decimals (`250000000000.000000`).
        if r.pour.areaThreshold != o.pour.areaThreshold {
            guard let value = r.pour.areaThreshold, value.isFinite, value >= 0 else { throw refused("AREATHRESHOLD") }
            let area = try single("AREATHRESHOLD")
            try e.resizeValue(area.range, to: String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value))
        }
    }
    /// `HATCHSTYLE`'s spellings (`Solid` in every corpus record, the others as the format reference lists them).
    static let polygonHatchStyles = ["Solid", "90Degree", "45Degree", "Horizontal", "Vertical", "None"]

    /// Why a pad named `name` cannot be renamed: saved data that may name pads by designator (`Designator-Pad`) and is not
    /// rewritten. From-tos, pad class members (Classes6 KIND 3, 5.3) and rule scopes or legacy scope values
    /// quoting the name (51 `HasPad`/`HasFootprintPad`); any of these, matched loosely, refuses.
    func padNameReference(_ name: String) -> String? {
        func text(_ stream: CutStream, _ range: Range<Int>) -> String {
            stream.bytes.withUnsafeBytes { String(decoding: $0[min(range.lowerBound + 4, range.upperBound)..<range.upperBound], as: UTF8.self) }
        }
        for stream in source.streams where !stream.bytes.isEmpty {
            switch stream.path.lowercased() {
            case "fromtos6/data": return "The board saves from-tos, which name pads by designator: renaming a pad is not saved yet"
            case "classes6/data":
                if !stream.problems.isEmpty { return "The board's class data could not be read completely: renaming a pad is not saved yet" }
                let padClass = stream.records.contains { range in
                    let fields = Set(text(stream, range).split(separator: "|").map { $0.trimmingCharacters(in: .controlCharacters).uppercased() })
                    return fields.contains("KIND=3") && fields.contains { $0.hasPrefix("M0=") }
                }
                if padClass { return "The board saves pad classes, which name pads by designator: renaming a pad is not saved yet" }
            default: continue
            }
        }
        let lower = name.lowercased(), suffix = "-" + lower
        // Any scope text containing "pad" refuses (HasPad, IsPad, InPadClass, ObjectKind = 'Pad'), whatever the rest.
        // A legacy `<prefix>_VALUE` names a pad only when its `<prefix>_KIND` contains "pad" (absent kind: refuse).
        let named = board.rules.rules.first { rule in
            if [rule.scope1, rule.scope2].contains(where: { $0.localizedCaseInsensitiveContains("pad") }) { return true }
            let fields = Dictionary(rule.raw.map { ($0.key.uppercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
            return fields.contains { key, value in
                guard key.hasSuffix("_VALUE"), value.lowercased() == lower || value.lowercased().hasSuffix(suffix) else { return false }
                return fields[key.dropLast(6) + "_KIND"].map { $0.localizedCaseInsensitiveContains("pad") } ?? true
            }
        }
        return named.map { "A design rule scope names pads (\($0.name)): renaming a pad is not saved yet" }
    }

    /// Refuses `data` (this document's `preservingData()`) unless every stream equals its source bytes, or its edited Rules6/Board6
    /// bytes, outside the source records of edited track, arc, via, fill, pad, text, component, polygon and region rows (and the WideStrings6
    /// records of edited texts); the typed reopen checks those records. A component move's dependency plan is checked by
    /// `MoveComponent` instead.
    public func verifyPreservedStreams(_ data: Data) throws { try verifyPreservedStreams(data, reread: nil) }

    /// The same; `reread`, when set, is `data` as parsed by the rebuild's check (`CompoundFile.rebuiltFile(changing:)`).
    func verifyPreservedStreams(_ data: Data, reread: CompoundFile?) throws {
        guard dependentStreams.isEmpty, outlineSavePlan == nil else { return }
        if let pruned = try withoutDeadWaivers() { return try pruned.verifyPreservedStreams(data, reread: reread) }
        var edited: [String: [Range<Int>]] = [:]
        /// The live IDs that may hold another row than the opened one: slots outside `slotsThatMayDiffer` hold the opened row.
        /// An appended row (dead or absent in the opened table) is left out: its record is at the stream end (`structural` below).
        func candidates<S: RowStorage>(_ table: Table<S>, _ baseline: Table<S>) -> [ID<S.Row>] {
            table.slotsThatMayDiffer(from: baseline, growing: true).map { $0.filter { table.isLive($0) && baseline.isLive($0) }.map { ID<S.Row>(table.document, UInt32($0))! } } ?? Array(table.ids)
        }
        func collect<S: RowStorage>(_ table: Table<S>, _ baseline: Table<S>) where S.Row: Equatable {
            guard !table.sharesContent(with: baseline) else { return }
            for id in candidates(table, baseline) where table[id] != baseline[id] {
                guard let src = table.source(of: id), !src.isGenerated else { continue }
                edited[source.streams[Int(src.stream)].path, default: []].append(src.range)
            }
        }
        collect(board.tracks, originalBoard.tracks); collect(board.arcs, originalBoard.arcs)
        collect(board.vias, originalBoard.vias); collect(board.fills, originalBoard.fills)
        collect(board.pads, originalBoard.pads); collect(board.texts, originalBoard.texts); collect(board.components, originalBoard.components)
        collect(board.polygons, originalBoard.polygons); collect(board.nets, originalBoard.nets)
        // t21-ecofirst B1917: a placement's added mechanical layers rewrite the Board6 record (the reopen compares the layers).
        if board.layers.slotCount > originalBoard.layers.slotCount, let src = originalBoard.layers.ids.first(where: { _ in true }).flatMap({ originalBoard.layers.source(of: $0) }) {
            edited[source.streams[Int(src.stream)].path, default: []].append(src.range)
        }
        // An edited polygon's record may change only its `polygonEditedKeys` tokens (compared below).
        // C2b: a moved or reshaped polygon's record may also change its outline vertex tokens and POURED.
        // R2b: a repoured one keeps POURED as stored (`repouredRanges`).
        // A stale pour made current (`pourStateKeys`) stores its state keys as the writer does (`clearedRanges`).
        var polygonRanges: [String: Set<Range<Int>>] = [:], reshapedRanges: Set<Range<Int>> = [], repouredRanges: Set<Range<Int>> = [], clearedRanges: Set<Range<Int>> = []
        if !board.polygons.sharesContent(with: originalBoard.polygons) {
            let reshaped = polygonEdits.outlines, repoured = repouredPolygons
            for id in candidates(board.polygons, originalBoard.polygons) where board.polygons[id] != originalBoard.polygons[id] {
                guard let src = board.polygons.source(of: id), !src.isGenerated else { continue }
                polygonRanges[source.streams[Int(src.stream)].path, default: []].insert(src.range)
                if reshaped.contains(Int(id.slot)) { reshapedRanges.insert(src.range) }
                if repoured.contains(Int(id.slot)) { repouredRanges.insert(src.range) }
                if originalBoard.polygons[id]?.pourStale == true, board.polygons[id]?.pourStale == false { clearedRanges.insert(src.range) }
            }
        }
        // Region outline edits point their rows at new pool entries (records resized).
        collect(board.regions, originalBoard.regions); collect(board.shapeBasedRegions, originalBoard.shapeBasedRegions)
        // A stack edit may leave its pad's row as it was (a rounded rectangle keeps the main shape byte).
        if board.padStacks != originalBoard.padStacks {
            func stack(_ pad: Pad?, _ b: Board) -> PadStack? { pad?.stack.flatMap { b.padStacks.indices.contains(Int($0)) ? b.padStacks[Int($0)] : nil } }
            for id in padSlotsWithEditedStacks().map({ PadID(board.document, UInt32($0))! })
            where board.pads[id] == originalBoard.pads[id] && stack(board.pads[id], board) != stack(originalBoard.pads[id], originalBoard) {
                guard let src = board.pads.source(of: id), !src.isGenerated else { continue }
                edited[source.streams[Int(src.stream)].path, default: []].append(src.range)
            }
        }
        // An edited text's wide copy (index at payload @115).
        if let wide = source.streams.first(where: { $0.path.caseInsensitiveCompare("WideStrings6/Data") == .orderedSame }), !board.texts.sharesContent(with: originalBoard.texts) {
            let texts = source.streams.first { $0.path.caseInsensitiveCompare("Texts6/Data") == .orderedSame }
            let indices = Set(candidates(board.texts, originalBoard.texts).filter { board.texts[$0]?.text != originalBoard.texts[$0]?.text }.compactMap { id -> Int32? in
                guard let texts, let src = board.texts.source(of: id), !src.isGenerated, src.range.count >= 124 else { return nil }
                return texts.bytes.withUnsafeBytes { $0.le(src.range.lowerBound + 120, Int32.self) }
            })
            for range in wide.records where indices.contains(wide.bytes.withUnsafeBytes { $0.le(range.lowerBound, Int32.self) }) { edited[wide.path, default: []].append(range) }
        }
        if let stream = source.stream("Dimensions6/Data") {
            for (_, range) in try editedDimensions() { edited[stream.path, default: []].append(range) }
        }
        func streams(_ file: CompoundFile) -> [String: Data] {
            Dictionary(file.streams.map { ($0.path, Data(file.bytes(of: $0))) }, uniquingKeysWith: { first, _ in first })
        }
        // Structural saves (plan B1): the saved kinds' streams verify by the ordinal map (record i of the opened stream at its new
        // ordinal, the appended records after the kept ones: "counts as mapped"); their side streams and Header counts equal what
        // `structuralSideStreams` gives; a kind's new storage on a generated board holds the appended count.
        var structural: [String: OrdinalChanges] = [:], created: Set<String> = []
        for kind in StructuralKind.saved {
            guard let changes = ordinalChanges(of: kind) else { continue }
            if let cut = source.stream(kind.path) { structural[cut.path] = changes } else { structural[kind.path] = changes; created.insert(kind.path); created.insert(kind.header) }
        }
        // ECO E2: Nets6 appends and removals (the writer refuses them on a board without Nets6: no record to clone).
        if let changes = Self.ordinalChanges(board.nets, originalBoard.nets) {
            if let cut = source.stream(Self.netsKind.path) { structural[cut.path] = changes } else { structural[Self.netsKind.path] = changes; created.insert(Self.netsKind.path); created.insert(Self.netsKind.header) }
        }
        // Appended texts' new WideStrings6 entries follow the kept ones (their text is checked by the reopen, `verifySaved`).
        let wide = wideAppends()
        if !wide.isEmpty, let cut = source.stream("WideStrings6/Data") {
            structural[cut.path] = OrdinalChanges(map: cut.records.indices.map { $0 }, appended: wide.map(\.slot), kept: cut.records.count)
        }
        WorkCount.record(.verify, board.document)
        let saved = streams(try reread ?? CompoundFile(data: data))
        let side = try structuralSideStreams().merging(try ecoSideStreams()) { _, eco in eco }
        var expected = streams(source.container).merging(constraintStreams) { _, edited in Data(edited) }.merging(side) { _, edited in edited }
        // DF-1253: the opened records with their polygon indices renumbered past the deleted polygons (same length, so the opened
        // record ranges hold); a removed record keeps its bytes (it is not in the save).
        // DF-1232: and their component indices past the deleted components.
        let polygons = ordinalChanges(of: .polygons), components = ordinalChanges(of: .components)?.renumbering
        if polygons != nil || components != nil {
            for i in polygonIndexStreams {
                let s = source.streams[i]
                guard var want = expected[s.path] else { continue }
                let removed = structural[s.path].map { c in IndexSet(c.map.indices.filter { c.map[$0] == nil }) } ?? []
                if let polygons { want = try Self.renumberingPolygons(want, framing: s.framing, polygons, path: s.path, skipping: removed) }
                if let components { want = try Self.renumberingPolygons(want, framing: s.framing, components, path: s.path, skipping: removed, at: 7, what: "component") }
                expected[s.path] = want
            }
        }
        // ECO E2: the same for net indices past a removed net.
        if let nets = netOrdinals {
            for i in polygonIndexStreams {
                let s = source.streams[i]
                guard let want = expected[s.path] else { continue }
                var removed = structural[s.path].map { c in IndexSet(c.map.indices.filter { c.map[$0] == nil }) } ?? []
                // Edited records are compared by the reopen, not here: their opened bytes may name the removed net.
                let editedStarts = Set((edited[s.path] ?? []).map(\.lowerBound))
                for (k, r) in s.records.enumerated() where editedStarts.contains(r.lowerBound) { removed.insert(k) }
                expected[s.path] = try Self.renumberingNets(want, framing: s.framing, nets, path: s.path, skipping: removed)
            }
        }
        guard Set(saved.keys) == Set(expected.keys).union(created) else { throw PcbWriteError.verificationFailed }
        for path in created {
            let got = saved[path]!, changes = structural[path]
            if path.hasSuffix("Header") { guard got == libraryLE(UInt32(structural[String(path.dropLast(6)) + "Data"]!.count)) else { throw PcbWriteError.verificationFailed }; continue }
            let walked = got.withUnsafeBytes { CutStream.walk($0, framing: PcbFraming(path: path), expected: changes!.count) }
            guard walked.misfit == nil, walked.records.count == changes!.count else { throw PcbWriteError.verificationFailed }
        }
        for (path, want) in expected {
            // A rewritten side stream (a renumbered Dimensions6 holds the live edits) equals its rewrite exactly.
            let got = saved[path]!, ranges = constraintStreams[path] == nil && side[path] == nil ? Set(edited[path] ?? []) : []
            guard !ranges.isEmpty || structural[path] != nil, let cut = source.stream(path) else {
                guard got == want else { throw PcbWriteError.verificationFailed }
                continue
            }
            // Edited records may change length (text content): cut the saved stream as the reader does; every other record, the
            // head and the bytes after the last record equal the source.
            let resaved = got.withUnsafeBytes { CutStream.walk($0, framing: cut.framing, expected: nil) }
            let wantEnd = cut.records.last?.upperBound ?? cut.head.upperBound, gotEnd = resaved.records.last?.upperBound ?? resaved.head.upperBound
            let changes = structural[path]
            guard resaved.head == cut.head, resaved.records.count == (changes?.count ?? cut.records.count), got[cut.head] == want[cut.head],
                  changes != nil || got[gotEnd...] == want[wantEnd...] else {
                throw PcbWriteError.verificationFailed
            }
            // memcmp per record and `while` (Debug runs zip, closures and Data slices unspecialized per record); the edited set
            // is consulted only for a record that differs.
            let same = got.withUnsafeBytes { g in want.withUnsafeBytes { w in cut.records.withUnsafeBufferPointer { c in resaved.records.withUnsafeBufferPointer { r in
                var i = 0
                while i < c.count {
                    let a = c[i]
                    guard let j = changes.map({ $0.map[i] }) ?? i else { i += 1; continue }
                    let b = r[j]
                    if a.count != b.count || memcmp(w.baseAddress! + a.lowerBound, g.baseAddress! + b.lowerBound, a.count) != 0, !ranges.contains(a) { return false }
                    i += 1
                }
                return true
            } } } }
            guard same else { throw PcbWriteError.verificationFailed }
            if let polygons = polygonRanges[path] {
                // Opaque tokens (POUROVER, ...) of an edited polygon record stay as stored; a reshaped one's POURED (where stored,
                // as the opened record's tokens give) reads false, as the writer stores it.
                // The saved record of opened record i is at its new ordinal (DF-1253: a deleted polygon's record is dropped).
                let tokensKept = got.withUnsafeBytes { g in want.withUnsafeBytes { w in
                    cut.records.indices.allSatisfy { i in
                        let a = cut.records[i]
                        guard polygons.contains(a), let j = changes.map({ $0.map[i] }) ?? i else { return true }
                        let b = resaved.records[j]
                        let outline = reshapedRanges.contains(a), saved = UnsafeRawBufferPointer(rebasing: g[b.lowerBound + 4 ..< b.upperBound])
                        let cleared = clearedRanges.contains(a), unpoured = outline && !repouredRanges.contains(a) && !cleared
                        func reads(_ key: StaticString, _ value: Bool) -> Bool {
                            Values(saved, [key])[0].map { (value ? ["T", "TRUE"] : ["F", "FALSE"]).contains(String(decoding: saved[$0.range], as: UTF8.self).uppercased()) } ?? true
                        }
                        // POURED reads false as the writer stores it (`booleanProperty`: F or FALSE in the stored letters' case, DF-1390);
                        // a repoured one's as stored; a stale one made current reads its `pourStateKeys` values.
                        return Self.polygonTokens(UnsafeRawBufferPointer(rebasing: w[a.lowerBound + 4 ..< a.upperBound]), outline: outline, unpoured: unpoured, cleared: cleared)
                            == Self.polygonTokens(saved, outline: outline, unpoured: unpoured, cleared: cleared)
                            && (!unpoured || reads("POURED", false)) && (!cleared || Self.pourStateKeys.allSatisfy { reads($0.0, $0.1) })
                    }
                } }
                guard tokensKept else { throw PcbWriteError.verificationFailed }
            }
        }
    }

    /// A repoured stale pour's state keys and the values the writer stores in them (`Polygon.pourStale` cleared).
    static let pourStateKeys: [(StaticString, Bool)] = [("COPPERINVALIDATE", false), ("COPPERINVALID", false), ("POURED", true)]

    /// The keys `polygonFields` writes: their values are checked by the reopen's row compare, not token by token.
    static let polygonEditedKeys: Set = ["NAME", "AUTONAME", "POURINDEX", "IGNOREVIOLATIONS", "HATCHSTYLE", "TRACKWIDTH", "GRIDSIZE", "POUROVER",
                                         "POUROVERSTYLE", "REMOVEDEAD", "REMOVEISLANDSBYAREA", "AREATHRESHOLD", "REMOVENECKS", "NECKWIDTHTHRESHOLD"]

    /// A polygon record's `key=value` tokens in order, but for those the editor changes (`polygonEditedKeys`); with `outline` (a moved or reshaped
    /// polygon) POURED keeps only its key and the vertex keys are left out (DF-1251: another vertex count renumbers them; their
    /// keys and values are checked by the reopen, `verifySaved`; POURED is checked false by `verifyPreservedStreams`); `unpoured`
    /// false (R2b, a repoured polygon) keeps POURED whole; `cleared` (a stale pour made current) keeps only the keys of
    /// `pourStateKeys` (their values are checked by `verifyPreservedStreams`).
    static func polygonTokens(_ payload: UnsafeRawBufferPointer, outline: Bool = false, unpoured: Bool = true, cleared: Bool = false) -> [[UInt8]] {
        var tokens: [[UInt8]] = []
        forEachProperty(payload) { key, value in
            let name = String(decoding: payload[key], as: UTF8.self).uppercased()
            guard !polygonEditedKeys.contains(name) else { return }
            if cleared, ["POURED", "COPPERINVALID", "COPPERINVALIDATE"].contains(name) { tokens.append(Array(payload[key])); return }
            let stem = name.prefix { !$0.isNumber }
            if outline, stem.count < name.count && ["VX", "VY", "CX", "CY", "KIND", "R", "SA", "EA"].contains(String(stem)) { return }
            if outline, unpoured, name == "POURED" { tokens.append(Array(payload[key])); return }
            tokens.append(Array(payload[key.lowerBound ..< value.upperBound]))
        }
        return tokens
    }

    /// Stage beside the destination, verify the staged container, then atomically rename it.
    public func savePreserving(to url: URL) async throws {
        if sourceURL?.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL.resolvingSymlinksInPath() {
            throw PcbWriteError.unsupported("save would overwrite the original source")
        }
        try await saveStaged(try preservingData(), to: url) { staged in try await verifySaved(staged) }
    }

    /// The staged file reopens with the same typed tables: the live rows in order (a structural save renumbers the slots).
    func verifySaved(_ staged: Data) async throws {
        let reopened = try await PcbDocument(data: staged, document: board.document)
        // The live rows as saved (`boardAsSaved`: dimension references and polygon indices renumbered by a structural save).
        let board = try boardAsSaved()
        func equal<S: RowStorage>(_ a: Table<S>, _ b: Table<S>, _ same: (S.Row, S.Row) -> Bool = { $0 == $1 }) -> Bool where S.Row: Equatable {
            a.count == b.count && zip(a.ids, b.ids).allSatisfy { same(a[$0]!, b[$1]!) }
        }
        let b = reopened.board
        // The reopen shares equal stacks and drops unused ones (a removed pad's, an appended duplicate): pads compare their stacks.
        func stack(_ pad: Pad, _ board: Board) -> PadStack? { pad.stack.flatMap { board.padStacks.indices.contains(Int($0)) ? board.padStacks[Int($0)] : nil } }
        let pads = board.padStacks == b.padStacks ? equal(board.pads, b.pads) : equal(board.pads, b.pads) { p, q in
            var p = p, q = q
            guard stack(p, board) == stack(q, b) else { return false }
            p.stack = nil; q.stack = nil
            return p == q
        }
        guard equal(board.tracks,b.tracks), equal(board.arcs,b.arcs), pads,
              equal(board.vias,b.vias), equal(board.fills,b.fills), equal(board.texts,b.texts),
              equal(board.components,b.components), equal(board.nets,b.nets), equal(board.layers,b.layers),
              board.rules == b.rules, board.planeRules == b.planeRules,
              board.maskRules == b.maskRules, board.layerStack == b.layerStack, board.dimensionRecords == b.dimensionRecords,
              board.primitiveMasks == b.primitiveMasks, board.customMaskShapes == b.customMaskShapes else { throw PcbWriteError.verificationFailed }
        guard keepsNetsByName(b) else { throw PcbWriteError.verificationFailed }
        // ECO E2: edited component parameters and classes reopen as edited (B1440: the built-in members as followed).
        if board.componentParameters != originalBoard.componentParameters { guard board.componentParameters == b.componentParameters else { throw PcbWriteError.verificationFailed } }
        let saved = savedClasses
        if saved != originalBoard.classes {
            let (c, d) = (saved, b.classes)
            guard c.netClasses == d.netClasses, c.componentClasses == d.componentClasses, c.differentialPairClasses == d.differentialPairClasses,
                  c.differentialPairs == d.differentialPairs else { throw PcbWriteError.verificationFailed }
        }
        // Polygon fields (`#polygon-fields`) in order (DF-1253: a deletion renumbers them); their outlines are pool entries the
        // region checks below do not move.
        guard board.polygons.count == b.polygons.count, zip(board.polygons.ids, b.polygons.ids).allSatisfy({ id, savedID in
            var saved = b.polygons[savedID]!, expected = board.polygons[id]!
            guard saved.outline < UInt32(b.shapeOutlines.count), expected.outline < UInt32(board.shapeOutlines.count),
                  b.shapeOutlines[saved.outline] == board.shapeOutlines[expected.outline] else { return false }
            // The pour state is the save's: an unpoured save writes POURED=FALSE where stored, a repoured stale pour its
            // `pourStateKeys` (checked by `verifyPreservedStreams`); a session mark the record cannot store reopens as stored.
            saved.outline = expected.outline; saved.pourStale = expected.pourStale
            return saved == expected
        }) else { throw PcbWriteError.verificationFailed }
        // Regions in order (a structural save renumbers them); a row not read from a file (no layer byte) has the byte saved for it.
        guard board.regions.count == b.regions.count, board.shapeBasedRegions.count == b.shapeBasedRegions.count else { throw PcbWriteError.verificationFailed }
        for (id, savedID) in zip(board.regions.ids, b.regions.ids) {
            var saved = b.regions[savedID]!
            let expected = board.regions[id]!
            guard expected.contours.map({ Array(board.contours[$0]) }) == saved.contours.map({ Array(b.contours[$0]) }) else { throw PcbWriteError.verificationFailed }
            saved.contours = expected.contours
            if expected.layerByte == nil { saved.layerByte = nil }
            guard saved == expected else { throw PcbWriteError.verificationFailed }
        }
        for (id, savedID) in zip(board.shapeBasedRegions.ids, b.shapeBasedRegions.ids) {
            var saved = b.shapeBasedRegions[savedID]!
            let expected = board.shapeBasedRegions[id]!
            guard board.shapeOutlines[expected.outline] == b.shapeOutlines[saved.outline],
                  expected.holes.map({ Array(board.contours[$0]) }) == saved.holes.map({ Array(b.contours[$0]) }) else { throw PcbWriteError.verificationFailed }
            saved.outline = expected.outline; saved.holes = expected.holes
            if expected.layerByte == nil { saved.layerByte = nil }
            guard saved == expected else { throw PcbWriteError.verificationFailed }
        }
        // Bodies in order (DF-1232: a deleted component's are dropped).
        guard board.bodies.count == b.bodies.count else { throw PcbWriteError.verificationFailed }
        for (id, savedID) in zip(board.bodies.ids, b.bodies.ids) {
            var saved = b.bodies[savedID]!
            let expected = board.bodies[id]!
            guard expected.contours.map({ Array(board.contours[$0]) }) == saved.contours.map({ Array(b.contours[$0]) }) else { throw PcbWriteError.verificationFailed }
            saved.contours = expected.contours
            guard saved == expected else { throw PcbWriteError.verificationFailed }
        }
    }
}

func coordinateText(_ ticks: Int64) -> String {
    let magnitude = ticks.magnitude
    let fraction = String(format: "%04llu", magnitude % 10000).replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
    return (ticks < 0 ? "-" : "") + "\(magnitude / 10000)" + (fraction.isEmpty ? "" : ".\(fraction)") + "mil"
}
