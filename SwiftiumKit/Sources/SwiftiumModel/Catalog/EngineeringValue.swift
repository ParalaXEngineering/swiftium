import Foundation

public struct EngineeringValue: Sendable, Equatable {
    public let number: Double
    public let unit: String
}

private let engineeringPrefixes = siPrefixExponents.merging(["R": 0]) { kept, _ in kept }

/// Parses SI prefixes and resistor notation, retaining the unit without unit conversion.
/// The two shapes, `^[+-]?[0-9]+[RkKM][0-9]+$` and the leading number `^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?`,
/// are scanned on UTF-8 (both are ASCII-only), not with a regular expression: a range filter parses every distinct value (DF-937).
public func parseEngineeringValue(_ text: String) -> EngineeringValue? {
    // Plain index loops and comparisons, no generic algorithms: they stay unspecialized (slow) in a Debug build.
    var value = text, bytes = Array(text.utf8), printable = 0
    while printable < bytes.count, bytes[printable] > 0x20, bytes[printable] < 0x7F { printable += 1 }
    // Printable ASCII without a space: trimming, "±" and space removal are no-ops, so skip their Foundation calls.
    if printable < bytes.count {
        value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("±") { value.removeFirst() }
        value = value.replacingOccurrences(of: " ", with: "")
        bytes = Array(value.utf8)
    }
    let n = bytes.count
    func scan(_ start: Int) -> Int { var i = start; while i < n, bytes[i] >= 0x30, bytes[i] <= 0x39 { i += 1 }; return i }
    let signed = n > 0 && (bytes[0] == 0x2B || bytes[0] == 0x2D) ? 1 : 0, whole = scan(signed)
    if whole > signed, whole < n, bytes[whole] == 0x52 || bytes[whole] == 0x6B || bytes[whole] == 0x4B || bytes[whole] == 0x4D,
       let exponent = engineeringPrefixes[Character(Unicode.Scalar(bytes[whole]))], scan(whole + 1) == n, n > whole + 1,
       let number = Double(String(decoding: bytes[..<whole], as: UTF8.self) + "." + String(decoding: bytes[(whole + 1)...], as: UTF8.self) + "e\(exponent)"),
       number.isFinite {
        return .init(number: number, unit: "")
    }
    // The mantissa ends at `mantissa`; an exponent `e[+-]?[0-9]+` runs from `mantissa + 1` to `end`.
    let mantissa: Int
    if whole > signed {
        mantissa = whole < n && bytes[whole] == 0x2E ? scan(whole + 1) : whole
    } else if signed < n, bytes[signed] == 0x2E, scan(signed + 1) > signed + 1 {
        mantissa = scan(signed + 1)
    } else { return nil }
    var end = mantissa
    if mantissa < n, bytes[mantissa] == 0x65 || bytes[mantissa] == 0x45 {
        let start = mantissa + 1 < n && (bytes[mantissa + 1] == 0x2B || bytes[mantissa + 1] == 0x2D) ? mantissa + 2 : mantissa + 1
        if scan(start) > start { end = scan(start) }
    }
    var unit = String(value[value.utf8.index(value.startIndex, offsetBy: end)...]), prefix = 0
    if let first = unit.first, let exponent = engineeringPrefixes[first] { prefix = exponent; unit.removeFirst() }
    guard unit.allSatisfy({ $0.isLetter || "°Ω%".contains($0) }) else { return nil }
    guard let exponent = end == mantissa ? 0 : Int(String(decoding: bytes[(mantissa + 1)..<end], as: UTF8.self)) else { return nil }
    let scaled = exponent.addingReportingOverflow(prefix)
    // Convert once so equivalent decimal spellings share inclusive filter boundaries.
    guard !scaled.overflow, let number = Double(String(decoding: bytes[..<mantissa], as: UTF8.self) + "e\(scaled.partialValue)"), number.isFinite else { return nil }
    return .init(number: number, unit: unit)
}
