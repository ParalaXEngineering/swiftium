import Foundation
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession

public struct RuleDialogFacts {
    public let rule: PcbRules.Rule
    public let unit: LengthUnit
    /// The number format of the shown lengths (tests pass en_US).
    public let locale: Locale
    public init(rule: PcbRules.Rule, unit: LengthUnit, locale: Locale = .current) { self.rule = rule; self.unit = unit; self.locale = locale }
    public var decoded: [PcbRules.Property] { rule.constraints.map { .init(key: $0.key, value: display($0.value)) } }
    public var profile: [PcbRules.Property] {
        var rows: [PcbRules.Property] = []
        if let value = rule.impedanceProfileDriven { rows.append(.init(key: "Profile driven", value: value ? "Yes" : "No")) }
        if let value = rule.impedanceProfileID { rows.append(.init(key: "Profile ID", value: value)) }
        if let value = rule.impedanceProfileValue { rows.append(.init(key: "Profile value", value: String(value))) }
        if let value = rule.impedanceProfileDisplayName { rows.append(.init(key: "Profile display name", value: value)) }
        return rows
    }
    public func display(_ value: String) -> String {
        // The decoder's text is point-decimal: show its numbers in the instance locale.
        func shown(_ number: Substring) -> String { Double(number).map { PropertyFormat.number($0, digits: 4, locale: locale) } ?? String(number) }
        let parts = value.split(separator: " ")
        if parts.count == 4, parts[1] == "mil", parts[2].hasPrefix("("), parts[3] == "mm)" {
            return unit == .mil ? shown(parts[0]) + " mil" : shown(parts[2].dropFirst()) + " mm"
        }
        return Self.suffixed(value, locale: locale) ?? value
    }
    /// A decoded " %", "°" or " V" number in `locale`; nil for any other text.
    static func suffixed(_ value: String, locale: Locale) -> String? {
        for suffix in [" %", "°", " V"] where value.hasSuffix(suffix) {
            let number = String(value.dropLast(suffix.count))
            return Double(number).map { PropertyFormat.number($0, digits: 4, locale: locale) + suffix } ?? value
        }
        return nil
    }

    /// One kind-specific saved value as written: its Rules6 key and type, with the decoded label when exactly one decoded
    /// value matches it and it alone (else the key, so an edit never names the wrong key).
    public struct Primary: Equatable { public var field: PcbRules.NativeField, label: String }
    /// What the dialog edits: the record's keys (file order) other than the common ones and those it keeps undecoded.
    public var primary: [Primary] {
        let common: Set = ["RULEKIND", "NAME", "ENABLED", "PRIORITY", "COMMENT", "SCOPE1EXPRESSION", "SCOPE2EXPRESSION", "UNIQUEID",
                           "IMPEDANCEPROFILEDRIVEN", "IMPEDANCEPROFILEID", "IMPEDANCEPROFILEVALUE"]
        let raw = Set(rule.raw.map { $0.key.uppercased() })
        let fields = rule.native.filter { !common.contains($0.key.uppercased()) && !raw.contains($0.key.uppercased()) }
        return fields.map { field in
            let matches = rule.constraints.filter { Self.same(field, $0) }
            let unique = matches.count == 1 && fields.count(where: { Self.same($0, matches[0]) }) == 1
            return Primary(field: field, label: unique ? matches[0].key : field.key)
        }
    }
    /// The decoder's text is point-decimal whatever the user's locale.
    private static let posix = Locale(identifier: "en_US_POSIX")
    /// Whether a decoded value (`10 mil (0.254 mm)`, `Yes`, `2 %`) is this saved one.
    public static func same(_ field: PcbRules.NativeField, _ decoded: PcbRules.Property) -> Bool {
        let saved = field.value.trimmingCharacters(in: .whitespaces)
        switch field.type {
        case .length, .rawLength: return ticks(field).map { decoded.value.hasPrefix(PropertyFormat.number(Double($0) / 10_000, digits: 4, locale: posix) + " mil") } ?? false
        case .bool: return decoded.value == (saved.uppercased() == "TRUE" ? "Yes" : "No")
        case .integer, .real:
            guard let a = Double(saved), let b = decoded.value.split(separator: " ").first.flatMap({ PropertyFormat.parse(String($0), locale: posix) }) else { return false }
            return abs(a - b) < 0.005
        case .text: return decoded.value == saved
        }
    }
    /// A length field's saved value in ticks: `coord-text` (`10mil`) or a bare 1/10000 mil integer.
    public static func ticks(_ field: PcbRules.NativeField) -> Int64? {
        field.type == .rawLength ? Int64(field.value.trimmingCharacters(in: .whitespaces))
            : PropertyFormat.parseLength(field.value, .mil, locale: posix)
    }
    /// A primary value as the dialog shows it: lengths in the display unit, other values as saved.
    public func shown(_ field: PcbRules.NativeField) -> String {
        guard field.type == .length || field.type == .rawLength, let ticks = Self.ticks(field) else { return field.value.trimmingCharacters(in: .whitespaces) }
        return PropertyFormat.length(ticks, unit, locale: locale)
    }

    /// The native text of a typed primary value; nil for a length that does not parse.
    public func native(_ typed: String, for field: PcbRules.NativeField) -> String? {
        switch field.type {
        case .length: PcbConstraintsModel.length(typed, unit, locale: locale)
        case .rawLength: PropertyFormat.parseLength(typed, unit, locale: locale).map(String.init)
        default: typed
        }
    }
}
