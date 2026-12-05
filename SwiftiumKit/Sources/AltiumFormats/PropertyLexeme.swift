import Foundation

/// Formatting is separate from semantics. Only coordinate sub-tick rounding has a residual.
struct PropertyLexeme {
    let original: String
    let prefix: String
    let suffix: String
    let sign: String
    let integerDigits: Int
    let fractionalDigits: Int?
    let exponent: String
    let exponentValue: Int
    let magnitude: String

    init?(_ original: String, coordinate: Bool = false) {
        let pattern = coordinate
            ? #"^( *)([+-]?)([0-9]*)(?:\.([0-9]*))?()(mil|MIL|Mil|mIl|miL|mIL|MIl|MiL)?$"#
            : #"^(\s*)([+-]?)([0-9]*)(?:\.([0-9]*))?([eE][+-]?[0-9]+)?(\s*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: original, range: NSRange(original.startIndex..., in: original)) else { return nil }
        func group(_ n: Int) -> String { Range(match.range(at: n), in: original).map { String(original[$0]) } ?? "" }
        let whole = group(3), fraction = group(4)
        guard !whole.isEmpty || !fraction.isEmpty, whole.count + fraction.count <= 38 else { return nil }
        self.original = original
        prefix = group(1); suffix = group(6); sign = group(2)
        integerDigits = whole.count
        fractionalDigits = match.range(at: 4).location == NSNotFound ? nil : fraction.count
        exponent = group(5)
        exponentValue = exponent.isEmpty ? 0 : (Int(exponent.dropFirst()) ?? 0)
        magnitude = whole + (fractionalDigits == nil ? "" : "." + fraction)
    }

    func decorate(_ rendered: String, negative: Bool) -> String {
        let parts = rendered.split(separator: ".", omittingEmptySubsequences: false)
        let whole = String(parts[0])
        let padded = String(repeating: "0", count: max(0, integerDigits - whole.count)) + whole
        let integer = integerDigits == 0 && padded == "0" ? "" : padded
        let fraction = fractionalDigits.map { n in
            let digits = parts.count > 1 ? String(parts[1]) : ""
            return "." + digits + String(repeating: "0", count: max(0, n - digits.count))
        } ?? ""
        return prefix + (negative ? "-" : (sign == "+" ? "+" : "")) + integer + fraction + exponent + suffix
    }

    func double(_ value: Double) -> String? {
        guard value.isFinite, (-308...308).contains(exponentValue) else { return nil }
        let scaled = abs(value) / pow(10, Double(exponentValue))
        guard scaled.isFinite else { return nil }
        let text = String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), fractionalDigits ?? 0, scaled)
        return decorate(text, negative: value.sign == .minus)
    }

    func coordinate(_ ticks: Int64, originalTicks: Int64) -> String? {
        guard let source = Decimal(string: (sign == "-" ? "-" : "") + magnitude, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        let remainder = source - Decimal(originalTicks) / 10000
        // The decoder rounds half away from zero; retain only the true sub-tick remainder.
        guard abs(remainder) <= Decimal(string: "0.00005")! else { return nil }
        var value = Decimal(ticks) / 10000 + remainder
        let negative = value < 0 || (value == 0 && sign == "-")
        if negative { value = -value }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, fractionalDigits ?? 0, .plain)
        guard rounded == value else { return nil }
        let result = decorate(NSDecimalString(&value, Locale(identifier: "en_US_POSIX")), negative: negative)
        guard Array(result.utf8).withUnsafeBytes({ $0.coord(0..<$0.count) }) == ticks else { return nil }
        return result
    }

    func hasCoordinateRemainder(_ ticks: Int64) -> Bool {
        guard let source = Decimal(string: (sign == "-" ? "-" : "") + magnitude, locale: Locale(identifier: "en_US_POSIX")) else { return false }
        return source != Decimal(ticks) / 10000
    }
}
