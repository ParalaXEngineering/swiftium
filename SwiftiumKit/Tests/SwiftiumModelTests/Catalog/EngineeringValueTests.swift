import Foundation
import SwiftiumModel
import Testing

@Suite struct EngineeringValueTests {
    @Test(arguments: [
        ("16V", 16.0, "V"), ("16 V", 16, "V"), ("100nF", 1e-7, "F"), ("100 nF", 1e-7, "F"),
        ("0.1uF", 1e-7, "F"), ("0.1µF", 1e-7, "F"), ("4k7", 4700, ""), ("4K7", 4700, ""),
        ("1R5", 1.5, ""), ("2M2", 2.2e6, ""), ("10 kΩ", 1e4, "Ω"), ("1%", 1, "%"),
        ("±5%", 5, "%"), ("50mA", 0.05, "A"), ("-40°C", -40, "°C"), ("1e-3 A", 0.001, "A"),
        ("500f", 5e-13, ""), ("2 TB", 2e12, "B")
    ]) func parses(value: String, number: Double, unit: String) throws {
        let parsed = try #require(parseEngineeringValue(value))
        #expect(abs(parsed.number - number) <= max(abs(number) * 1e-12, 1e-20))
        #expect(parsed.unit == unit)
    }
    @Test(arguments: ["", "unknown", "NULL", "NaN", "1e999V", "10k/20k", "16 V?", "--5%", String(repeating: "9", count: 400) + "k7"])
    func refuses(value: String) { #expect(parseEngineeringValue(value) == nil) }
    /// The UTF-8 scan (DF-937) answers like the regular expressions it replaced, on every string up to 4 characters of a hostile alphabet.
    @Test func scanMatchesTheRegularExpressions() {
        func reference(_ text: String) -> String? {
            var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("±") { value.removeFirst() }
            value = value.replacingOccurrences(of: " ", with: "")
            let prefixes: [Character: Int] = ["f": -15, "p": -12, "n": -9, "µ": -6, "u": -6, "μ": -6, "m": -3, "k": 3, "K": 3, "M": 6, "G": 9, "T": 12, "R": 0]
            if let range = value.range(of: #"^[+-]?[0-9]+[RkKM][0-9]+$"#, options: .regularExpression), range == value.startIndex..<value.endIndex,
               let marker = value.firstIndex(where: { "RkKM".contains($0) }), let exponent = prefixes[value[marker]],
               let number = Double(value[..<marker] + "." + value[value.index(after: marker)...] + "e\(exponent)"), number.isFinite {
                return "\(number)|"
            }
            guard let range = value.range(of: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?"#, options: .regularExpression) else { return nil }
            var unit = String(value[range.upperBound...]), prefix = 0
            if let first = unit.first, let exponent = prefixes[first] { prefix = exponent; unit.removeFirst() }
            guard unit.allSatisfy({ $0.isLetter || "°Ω%".contains($0) }) else { return nil }
            let digits = value[range].lowercased().split(separator: "e", omittingEmptySubsequences: false)
            guard let exponent = digits.count == 1 ? 0 : Int(digits[1]) else { return nil }
            let scaled = exponent.addingReportingOverflow(prefix)
            guard !scaled.overflow, let number = Double(digits[0] + "e\(scaled.partialValue)"), number.isFinite else { return nil }
            return "\(number)|\(unit)"
        }
        let alphabet = ["0", "7", ".", "e", "E", "+", "-", "k", "K", "M", "R", "u", "µ", "Ω", "%", "V", " ", "±", "\t", "\u{0301}", "\u{00A0}"]
        var level = [""], texts = [""]
        for _ in 1...4 { level = level.flatMap { prefix in alphabet.map { prefix + $0 } }; texts += level }
        texts += ["1e999V", "4k7", "-1.5e+3mA", "1.e3", "12R5", "1e", "1e+", ".5k", "+.5", String(repeating: "9", count: 400) + "k7"]
        var mismatches: [String] = []
        for text in texts where parseEngineeringValue(text).map({ "\($0.number)|\($0.unit)" }) != reference(text) { mismatches.append(text) }
        #expect(mismatches.isEmpty, "\(mismatches.prefix(10).map { Array($0.unicodeScalars) })")
    }
}
