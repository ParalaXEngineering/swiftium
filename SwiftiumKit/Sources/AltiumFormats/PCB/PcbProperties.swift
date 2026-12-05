import Foundation
import SwiftiumModel

// Text property records and PCB layer ids.
// Values are read from the stream bytes in place; only the strings a table keeps are made.

/// Calls `body` with the key and value byte ranges of each `key=value` pair of a text
/// property payload, in order. Stops at the first NUL; skips segments without `=`. Keys are
/// trimmed of spaces, values of a trailing CR (Board6 section ends, 22 section 3).
func forEachProperty(_ raw: UnsafeRawBufferPointer, _ body: (Range<Int>, Range<Int>) -> Void) {
    let bar = UInt8(ascii: "|"), equals = UInt8(ascii: "="), space = UInt8(ascii: " ")
    var start = 0
    while start < raw.count, raw[start] != 0 {
        var stop = start
        var eq = -1
        while stop < raw.count, raw[stop] != bar, raw[stop] != 0 {
            if eq < 0, raw[stop] == equals { eq = stop }
            stop += 1
        }
        if eq >= 0 {
            var (keyStart, keyEnd) = (start, eq)
            while keyStart < keyEnd, raw[keyStart] == space { keyStart += 1 }
            while keyEnd > keyStart, raw[keyEnd - 1] == space { keyEnd -= 1 }
            var valueEnd = stop
            if valueEnd > eq + 1, raw[valueEnd - 1] == 0x0D { valueEnd -= 1 }
            body(keyStart..<keyEnd, eq + 1..<valueEnd)
        }
        if stop < raw.count, raw[stop] == 0 { break }
        start = stop + 1
    }
}

/// How a value is encoded, from its key's prefix; higher wins.
enum ValueEncoding: Int8, Comparable {
    case ansi = 0
    /// `UNICODE__<KEY>`: a `charlist` of UTF-16 code units.
    case charlist = 1
    /// `%UTF8%<KEY>`.
    case utf8 = 2

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

extension UnsafeRawBufferPointer {
    /// ASCII case-insensitive comparison of `range` with an upper-case name.
    func matches(_ range: Range<Int>, _ name: StaticString) -> Bool {
        guard range.count == name.utf8CodeUnitCount else { return false }
        let n = name.utf8Start
        for i in 0..<range.count {
            var c = self[range.lowerBound + i]
            if c >= 0x61, c <= 0x7A { c -= 0x20 }
            if c != n[i] { return false }
        }
        return true
    }

    func hasPrefix(_ range: Range<Int>, _ name: StaticString) -> Bool {
        range.count >= name.utf8CodeUnitCount
            && matches(range.lowerBound..<range.lowerBound + name.utf8CodeUnitCount, name)
    }

    /// The key without a `%UTF8%` or `UNICODE__` prefix, and the value encoding it implies.
    func twin(_ key: Range<Int>) -> (Range<Int>, ValueEncoding) {
        if hasPrefix(key, "%UTF8%") { return (key.lowerBound + 6..<key.upperBound, .utf8) }
        if hasPrefix(key, "UNICODE__") { return (key.lowerBound + 9..<key.upperBound, .charlist) }
        return (key, .ansi)
    }

    /// `n` when the key is `prefix`, decimal digits `n`, `suffix`.
    func index(_ key: Range<Int>, _ prefix: StaticString, _ suffix: StaticString) -> Int? {
        let (p, s) = (prefix.utf8CodeUnitCount, suffix.utf8CodeUnitCount)
        guard key.count > p + s, hasPrefix(key, prefix), matches(key.upperBound - s..<key.upperBound, suffix) else {
            return nil
        }
        var n = 0
        for i in key.lowerBound + p..<key.upperBound - s {
            let digit = Int(self[i]) - 0x30
            guard (0...9).contains(digit), n < 1_000_000 else { return nil }
            n = n * 10 + digit
        }
        return n
    }

    func string(_ range: Range<Int>, _ encoding: ValueEncoding = .ansi) -> String {
        let bytes = UnsafeRawBufferPointer(rebasing: self[range])
        switch encoding {
        case .utf8: return String(decoding: bytes, as: UTF8.self)
        case .charlist:
            var units: [UInt16] = []
            var value = 0
            for c in bytes {
                if c == UInt8(ascii: ",") {
                    units.append(UInt16(truncatingIfNeeded: value))
                    value = 0
                } else {
                    value = value &* 10 &+ (Int(c) - 0x30)
                }
            }
            if !bytes.isEmpty { units.append(UInt16(truncatingIfNeeded: value)) }
            return String(decoding: units, as: UTF16.self)
        case .ansi: return ansi(bytes)
        }
    }

    /// `T` or `TRUE`, any case.
    func bool(_ range: Range<Int>) -> Bool { matches(range, "T") || matches(range, "TRUE") }

    /// A `coord-text` value (`1594.6060mil`) in ticks, rounded half away from zero at the
    /// fifth decimal; nil when it is not one.
    func coord(_ range: Range<Int>) -> Int64? {
        var i = range.lowerBound
        var end = range.upperBound
        while i < end, self[i] == UInt8(ascii: " ") { i += 1 }
        if end - i >= 3, matches(end - 3..<end, "MIL") { end -= 3 }
        let negative = i < end && self[i] == UInt8(ascii: "-")
        if negative || (i < end && self[i] == UInt8(ascii: "+")) { i += 1 }
        var ticks: Int64 = 0
        var digits = 0
        var decimals = -1
        var roundUp = false
        while i < end {
            let c = self[i]
            if c == UInt8(ascii: "."), decimals < 0 {
                decimals = 0
            } else if c >= 0x30, c <= 0x39 {
                digits += 1
                if decimals < 4 {
                    guard ticks < Int64.max / 100 else { return nil }
                    ticks = ticks * 10 + Int64(c - 0x30)
                    if decimals >= 0 { decimals += 1 }
                } else if decimals == 4 {
                    roundUp = c >= 0x35
                    decimals = 5
                }
            } else {
                return nil
            }
            i += 1
        }
        guard digits > 0 else { return nil }
        for _ in 0..<(4 - Swift.min(Swift.max(decimals, 0), 4)) {
            let (scaled, overflow) = ticks.multipliedReportingOverflow(by: 10)
            guard !overflow else { return nil }
            ticks = scaled
        }
        if roundUp { ticks += 1 }
        return negative ? -ticks : ticks
    }

    /// A `float-text` value (fixed or Delphi exponent style).
    func double(_ range: Range<Int>) -> Double? {
        Double(String(decoding: UnsafeRawBufferPointer(rebasing: self[range]), as: UTF8.self)
            .trimmingCharacters(in: .whitespaces))
    }

    func int(_ range: Range<Int>) -> Int? {
        Int(String(decoding: UnsafeRawBufferPointer(rebasing: self[range]), as: UTF8.self)
            .trimmingCharacters(in: .whitespaces))
    }
}

/// 8-bit text in the Windows-1252 code page.
func ansi(_ bytes: UnsafeRawBufferPointer) -> String {
    if bytes.allSatisfy({ $0 < 0x80 }) { return String(decoding: bytes, as: UTF8.self) }
    return String(bytes: bytes, encoding: .windowsCP1252) ?? String(decoding: bytes, as: UTF8.self)
}

/// UTF-16LE text up to the first NUL unit or the end.
func utf16(_ bytes: UnsafeRawBufferPointer) -> String {
    var units: [UInt16] = []
    units.reserveCapacity(bytes.count / 2)
    var o = 0  // `while`: Debug runs `stride` unspecialized per unit (the save rewrites every wide text entry)
    while o + 1 < bytes.count {
        let unit = UInt16(bytes[o]) | UInt16(bytes[o + 1]) << 8
        if unit == 0 { break }
        units.append(unit)
        o += 2
    }
    return String(decoding: units, as: UTF16.self)
}

extension PcbLayer {
    /// "No layer".
    static let noLayer = PcbLayer(0x0103_0000)

    /// The V7 id of a legacy (V6) layer id. An id the table does
    /// not list (above 82) keeps its raw value, which is no V7 family.
    init(legacy id: UInt8) {
        let v = UInt32(id)
        switch id {
        case 0: self = .noLayer
        case 1...31: self.init(0x0100_0000 + v)
        case 32: self.init(0x0100_FFFF)
        case 33...38: self.init(0x0103_0000 + v - 27)
        case 39...54: self.init(0x0101_0000 + v - 38)
        case 55, 56: self.init(0x0103_0000 + v - 43)
        case 57...72: self.init(0x0102_0000 + v - 56)
        case 73...82: self.init(0x0103_0000 + v - 59)
        default: self.init(v)
        }
    }

    /// The layer of a primitive: its V7 field when that names a layer the legacy byte cannot
    /// (Mechanical 17+, signal Mid31+), else the legacy byte.
    init(legacy id: UInt8, v7: UInt32?) {
        if let v7 {
            let ordinal = v7 & 0xFFFF
            switch v7 >> 16 {
            case 0x0102 where ordinal >= 17, 0x0100 where (0x20..<0xFFFF).contains(ordinal):
                self.init(v7)
                return
            default: break
            }
        }
        self.init(legacy: id)
    }

    /// The layer byte a primitive saves (V6 id 0...82); Mechanical 17+ save 72 (Mechanical 16) with the layer in the V7 field.
    /// Nil when no byte expresses it (signal Mid31+).
    var legacyByte: UInt8? {
        if rawValue >> 16 == 0x0102, rawValue & 0xFFFF >= 17 { return 72 }
        return (0...82).first { PcbLayer(legacy: UInt8($0)) == self }.map(UInt8.init)
    }

    /// The view configuration's current layer, `CFG2D.CURRENTLAYER=<token>`, in a Board6 or PcbLib
    /// header record (`record` indexes `bytes` from 0); nil when absent or no layer token.
    init?(current bytes: Data, record: Range<Int>) {
        let start = bytes.startIndex
        guard let key = bytes.range(of: Data("CFG2D.CURRENTLAYER=".utf8), in: start + record.lowerBound..<start + record.upperBound) else { return nil }
        let token = bytes[key.upperBound..<start + record.upperBound].prefix { $0 != UInt8(ascii: "`") && $0 != UInt8(ascii: "|") && $0 != 0 }
        self.init(token: String(decoding: token, as: UTF8.self))
    }

    /// A primitive text token (`TOP`, `MID3`, `MECHANICAL30`), any case.
    init?(token: String) {
        let token = token.uppercased()
        if let id = Self.tokens[token] {
            self.init(legacy: id)
        } else if token.hasPrefix("MECHANICAL"), let n = UInt32(token.dropFirst(10)), (17...65535).contains(n) {
            self.init(0x0102_0000 + n)
        } else {
            return nil
        }
    }

    /// A layer-set token (`TopLayer`, `MidLayer3`, `InternalPlane1`, `KeepOutLayer`, `Mechanical17`) or a
    /// primitive token (`TOP`, as `ACTIVELAYER.7` writes), any case.
    init?(setToken: String) {
        var token = setToken.trimmingCharacters(in: .whitespaces).uppercased()
        for (set, primitive) in [("TOPLAYER", "TOP"), ("BOTTOMLAYER", "BOTTOM"), ("MIDLAYER", "MID"), ("INTERNALPLANE", "PLANE"), ("KEEPOUTLAYER", "KEEPOUT")]
        where token.hasPrefix(set) { token = primitive + token.dropFirst(set.count); break }
        self.init(token: token)
    }

    /// `anyMechanical`: Mechanical 17+ is also written for a non-mechanical `preferred` (the region writer only; elsewhere the convention is unconfirmed).
    func token(preferred: String, anyMechanical: Bool = false) -> String? {
        let preferred = preferred.uppercased()
        // CONNECT is a spelling alias; numbered layer tokens retain their zero padding.
        if self == PcbLayer(legacy: 75) { return preferred == "CONNECT" ? "CONNECT" : "CONNECTIONS" }
        if let canonical = Self.tokens.first(where: { PcbLayer(legacy: $0.value) == self })?.key { return canonical }
        // Mechanical 17+: `MECHANICAL<n>`, padded as a stored mechanical token is (a move from another layer writes it unpadded).
        if self.rawValue >> 16 == 0x0102, anyMechanical || preferred.hasPrefix("MECHANICAL") {
            let number = String(rawValue & 0xFFFF)
            let padding = preferred.hasPrefix("MECHANICAL") ? max(0, preferred.count - 10 - number.count) : 0
            return "MECHANICAL" + String(repeating: "0", count: padding) + number
        }
        return nil
    }

    private static let tokens: [String: UInt8] = {
        var table: [String: UInt8] = [
            "UNKNOWN": 0, "TOP": 1, "BOTTOM": 32, "TOPOVERLAY": 33, "BOTTOMOVERLAY": 34, "TOPPASTE": 35,
            "BOTTOMPASTE": 36, "TOPSOLDER": 37, "BOTTOMSOLDER": 38, "DRILLGUIDE": 55, "KEEPOUT": 56,
            "DRILLDRAWING": 73, "MULTILAYER": 74, "CONNECTIONS": 75, "CONNECT": 75, "BACKGROUND": 76,
            "DRCERRORMARKERS": 77, "SELECTIONS": 78, "VISIBLEGRID1": 79, "VISIBLEGRID2": 80, "PADHOLES": 81,
            "VIAHOLES": 82,
        ]
        for n in 1...30 { table["MID\(n)"] = UInt8(1 + n) }
        for n in 1...16 {
            table["PLANE\(n)"] = UInt8(38 + n)
            table["MECHANICAL\(n)"] = UInt8(56 + n)
        }
        return table
    }()
}

extension Board {
    /// The view state of a Board6 header record (`record` indexes `bytes` from 0, its 4-byte length first;
    /// the current layer, the last 2D viewport `VP.*` (int-text ticks; all four or none) and the legacy layers
    /// `TOGGLELAYERS` hides (character k is legacy layer k, `0` hidden). The top-level `TOGGLELAYERS` is read: in the corpus
    /// it equals the first 82 characters of `CFG2D.TOGGLELAYERS`.
    mutating func readView(_ bytes: Data, record: Range<Int>) {
        currentLayer = PcbLayer(current: bytes, record: record)
        guard record.count > 4 else { return }
        var vp = [Int64?](repeating: nil, count: 4), hidden: Set<PcbLayer>?, metric: Bool?, snap: Double?, snapX: Double?
        bytes.withUnsafeBytes { all in
            let p = UnsafeRawBufferPointer(rebasing: all[record.lowerBound + 4..<record.upperBound])
            forEachProperty(p) { key, value in
                if p.hasPrefix(key, "VP.") {
                    for (i, name): (Int, StaticString) in [(0, "VP.LX"), (1, "VP.LY"), (2, "VP.HX"), (3, "VP.HY")] where p.matches(key, name) {
                        vp[i] = p.int(value).map(Int64.init)
                    }
                } else if p.matches(key, "TOGGLELAYERS") {
                    hidden = Set(p[value].prefix(82).enumerated().filter { $0.element == UInt8(ascii: "0") }.map { PcbLayer(legacy: UInt8($0.offset + 1)) })
                } else if p.matches(key, "DISPLAYUNIT") {
                    metric = p.int(value).flatMap { [0: true, 1: false][$0] }
                } else if p.matches(key, "SNAPGRIDSIZE") {
                    snap = p.double(value)
                } else if p.matches(key, "SNAPGRIDSIZEX") {
                    snapX = p.double(value)
                }
            }
        }
        if let lx = vp[0], let ly = vp[1], let hx = vp[2], let hy = vp[3] { viewport = .init(minX: lx, minY: ly, maxX: hx, maxY: hy) }
        hiddenLayers = hidden; displayMetric = metric; snapGridSize = snap ?? snapX
    }
}

extension PcbLayerStack {
    /// Drill pairs (`LAYERPAIR<i>LOW`-`HIGH`) as layers, empty when the board saves none; nil when any pair names a layer
    /// token that does not read, or a saved end is not part of the consecutive pairs decoded (incomplete or skipped index).
    public var drillPairLayers: [(low: PcbLayer, high: PcbLayer)]? {
        let ends = raw.filter { p in
            guard p.key.hasPrefix("LAYERPAIR"), let end = ["LOW", "HIGH"].first(where: { p.key.hasSuffix($0) }) else { return false }
            return !p.key.dropFirst(9).dropLast(end.count).isEmpty && p.key.dropFirst(9).dropLast(end.count).allSatisfy(\.isNumber)
        }
        guard ends.count == 2 * drillPairs.count else { return nil }
        var pairs: [(low: PcbLayer, high: PcbLayer)] = []
        for pair in drillPairs {
            let ends = pair.components(separatedBy: " - ")
            guard ends.count == 2, let low = PcbLayer(setToken: ends[0]), let high = PcbLayer(setToken: ends[1]) else { return nil }
            pairs.append((low, high))
        }
        return pairs
    }
}
