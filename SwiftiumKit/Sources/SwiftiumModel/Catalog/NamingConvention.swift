import Foundation
import Synchronization

/// A component library's naming convention (naming plan 1): `none`, free names and values; `swiftium`, the unit in the header and an SI-prefixed
/// number in the cell. Pure and Foundation-only, like everything in this file (no I/O, Windows-portable).
public enum NamingConvention: String, Codable, Sendable, CaseIterable {
    case none, swiftium
    var title: String { self == .swiftium ? "Swiftium" : "None" }
}

// MARK: - Prefixes and units

/// SI prefix exponents, femto to tera (plan 1.2), with the input aliases `u`, `μ` (U+03BC) and `k`: the one table of `Quantity` and `parseEngineeringValue`.
let siPrefixExponents: [Character: Int] = ["f": -15, "p": -12, "n": -9, "µ": -6, "u": -6, "μ": -6, "m": -3, "k": 3, "K": 3, "M": 6, "G": 9, "T": 12]
/// The canonical letters, the only ones a header's compound denominator may carry (`V/µs`).
private let canonicalPrefixes: [Character: Int] = ["f": -15, "p": -12, "n": -9, "µ": -6, "m": -3, "K": 3, "M": 6, "G": 9, "T": 12]

/// A canonical unit of plan 1.3: its header symbol, the spellings accepted in supplier text (longest first), whether it takes prefixes, its quantity's name.
struct NamingUnit: Sendable {
    let symbol: String, aliases: [String], prefixed: Bool, quantity: String
    init(_ symbol: String, _ aliases: [String], prefixed: Bool = true, _ quantity: String) {
        self.symbol = symbol; self.aliases = aliases.sorted { $0.count > $1.count }; self.prefixed = prefixed; self.quantity = quantity
    }
    // ponytail: the owner's units plus `ºC` and `b/s` (plan 1.3); add a row when data needs one.
    static let all: [NamingUnit] = [
        .init("A", ["A", "Amp", "Amps"], "Current"),
        .init("V", ["V", "Volt", "Volts", "VDC", "VAC", "Vdc", "Vac"], "Voltage"),
        .init("F", ["F", "Farad"], "Capacitance"),
        .init("H", ["H", "Henry", "Henries"], "Inductance"),
        .init("Hz", ["Hz", "hz"], "Frequency"),
        .init("s", ["s", "sec"], "Time"),
        .init("m", ["m", "meter", "metre"], "Length"),
        .init("W", ["W", "Watt", "Watts"], "Power"),
        .init("J", ["J", "Joule"], "Energy"),
        .init("C", ["C", "Coulomb"], "Charge"),
        .init("R", ["\u{2126}", "\u{03A9}", "Ohm", "Ohms", "ohm", "ohms", "R"], "Resistance"),
        .init("°C", ["°C", "\u{00BA}C", "deg C"], prefixed: false, "Temperature"),
        .init("°", ["°", "deg", "degrees"], prefixed: false, "Angle"),
        .init("dB", ["dB"], prefixed: false, "Gain"),
        .init("dBi", ["dBi"], prefixed: false, "Gain"),
        .init("bps", ["bps", "b/s"], "Data Rate"),
        .init("lm/W", ["lm/W"], "Luminous Efficacy"),
    ]
    /// The prefix exponent when `text` is this unit, with one prefix letter if it takes them (`kOhms` gives 3); nil otherwise. `glued`: the text follows
    /// the number without a space, so a lone alias that is also a prefix letter is the prefix (`1m` is milli, `1 m` a metre).
    func exponent(_ text: String, glued: Bool = false) -> Int? {
        for alias in aliases where text.hasSuffix(alias) {
            let rest = String(text.dropLast(alias.count)).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty {
                if glued, alias.count == 1, siPrefixExponents[alias.first!] != nil { continue }
                return 0
            }
            if prefixed, rest.count == 1, let exponent = siPrefixExponents[rest.first!] { return exponent }
        }
        return nil
    }
    /// Any unit with its prefix (`mA`, `MHz`), or a compound of two (`V/us` gives the symbol `V/µs`); `glued` as in `exponent`.
    static func find(_ text: String, glued: Bool = false) -> (exponent: Int, symbol: String)? {
        for unit in all { if let exponent = unit.exponent(text, glued: glued) { return (exponent, unit.symbol) } }
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let top = all.lazy.compactMap({ u in u.exponent(parts[0]).map { ($0, u) } }).first,
              let bottom = all.lazy.compactMap({ u in u.exponent(parts[1]).map { ($0, u) } }).first else { return nil }
        let letter = bottom.0 == 0 ? "" : QuantityStyle().letter(bottom.0)
        return (top.0, top.1.symbol + "/" + letter + bottom.1.symbol)
    }
}

/// A header's unit: a canonical unit, or `X/Y` of two (`V/µs`), the denominator with a canonical prefix letter.
struct UnitSpec: Sendable {
    let symbol: String, base: NamingUnit, per: NamingUnit?, perExponent: Int
    init?(_ symbol: String) {
        self.symbol = symbol
        if let unit = NamingUnit.all.first(where: { $0.symbol == symbol }) { base = unit; per = nil; perExponent = 0; return }
        let parts = symbol.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let top = NamingUnit.all.first(where: { $0.symbol == parts[0] }) else { return nil }
        base = top
        if let unit = NamingUnit.all.first(where: { $0.symbol == parts[1] }) { per = unit; perExponent = 0; return }
        guard let first = parts[1].first, let exponent = canonicalPrefixes[first],
              let unit = NamingUnit.all.first(where: { $0.prefixed && $0.symbol == parts[1].dropFirst() }) else { return nil }
        per = unit; perExponent = exponent
    }
    var prefixed: Bool { base.prefixed }
    var isOhm: Bool { per == nil && base.symbol == "R" }
    /// The prefix exponent of `text` in this unit, rescaled to the header's denominator (`V/ms` in `V/µs` gives -3); nil when `text` is not this unit.
    func exponent(_ text: String, glued: Bool) -> Int? {
        guard let per else { return base.exponent(text, glued: glued) }
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let top = base.exponent(parts[0]), let bottom = per.exponent(parts[1]) else { return nil }
        return top + perExponent - bottom
    }
}

// MARK: - Column headers

/// One column header under the Swiftium grammar (plan 1.1, 1.4). Units are exact and case-sensitive (`V/µs` included); `(min)`/`(max)` match in any case.
public enum ColumnHeader: Sendable, Hashable {
    public enum Bound: String, Sendable, Hashable { case min, max }
    case quantity(name: String, unit: String)
    case bound(name: String, unit: String, side: Bound)
    case dual(name: String, unit: String, conditionName: String, conditionUnit: String)
    /// `_Name`, without the underscore.
    case free(String)
    /// A reserved name (1.4) or a `__swiftium_*` internal.
    case fixed(String)
    case other(String)

    /// Memoized: every Records and Place Part cell parses its header on each draw (two regular expressions).
    public static func parse(_ header: String) -> ColumnHeader {
        if let known = parsed.withLock({ $0[header] }) { return known }
        let result = parsing(header)
        // ponytail: forgets everything past 4,096 headers; a catalog has a few hundred.
        parsed.withLock { if $0.count >= 4096 { $0 = [:] }; $0[header] = result }
        return result
    }
    private static let parsed = Mutex<[String: ColumnHeader]>([:])
    private static func parsing(_ header: String) -> ColumnHeader {
        if header.hasPrefix("__swiftium_") || header.range(of: fixedPattern, options: [.regularExpression, .caseInsensitive]) != nil { return .fixed(header) }
        if header.hasPrefix("_") { return .free(String(header.dropFirst())) }
        let parts = header.components(separatedBy: " @ ")
        if parts.count == 2, let main = nameUnit(parts[0]), let condition = nameUnit(parts[1]) {
            return .dual(name: main.name, unit: main.unit, conditionName: condition.name, conditionUnit: condition.unit)
        }
        guard parts.count == 1 else { return .other(header) }
        if let tail = header.range(of: #" \((min|max)\)$"#, options: [.regularExpression, .caseInsensitive]),
           let main = nameUnit(String(header[..<tail.lowerBound])) {
            return .bound(name: main.name, unit: main.unit, side: header[tail].lowercased().contains("min") ? .min : .max)
        }
        return nameUnit(header).map { .quantity(name: $0.name, unit: $0.unit) } ?? .other(header)
    }
    // ponytail: "n" is optional digits everywhere (`Footprint Ref`, Altium's first slot, is fixed too).
    private static let fixedPattern = #"^(library (path|ref)|footprint (path|ref)( [0-9]+)?|supplier( part number)?( [0-9]+)?|componentlink[0-9]*(description|url)|manufacturer( part number)?|description|case|series|rohs|reach|plm|stock|thumbnail|pcbcheck|schcheck|contact termination)$"#
    private static func nameUnit(_ text: String) -> (name: String, unit: String)? {
        let parts = text.components(separatedBy: ", ")
        guard parts.count == 2, let name = parts.first, !name.isEmpty, !name.contains(where: { ",@()".contains($0) }),
              name.first?.isWhitespace == false, name.last?.isWhitespace == false, UnitSpec(parts[1]) != nil else { return nil }
        return (name, parts[1])
    }

    /// The name before the unit of a quantity, bound or dual header; nil for the other kinds.
    public var name: String? {
        switch self { case let .quantity(name, _), let .bound(name, _, _), let .dual(name, _, _, _): name; default: nil }
    }
    public var unit: String? {
        switch self { case let .quantity(_, unit), let .bound(_, unit, _), let .dual(_, unit, _, _): unit; default: nil }
    }
    public var conditionName: String? { if case let .dual(_, _, name, _) = self { name } else { nil } }
    public var conditionUnit: String? { if case let .dual(_, _, _, unit) = self { unit } else { nil } }
    /// A quantity, bound or dual header: the columns whose behaviour Swiftium changes (plan 3).
    public var isQuantity: Bool { unit != nil }
    /// The quantity a canonical unit measures (`F` gives `Capacitance`, `R` `Resistance`), for `Value, <unit>` columns (3.1); nil for an unknown unit.
    public static func quantityName(unit: String) -> String? { UnitSpec(unit).flatMap { $0.per == nil ? $0.base.quantity : nil } }

    /// The column name "Store in > New column" offers for a supplier attribute and its sample value (plan 3.3). None: the attribute unchanged. Swiftium:
    /// `Name, Unit`; a range gives the (min) and (max) names; a dual sample `Name, Unit @ Condition, Unit`, the condition named from the attribute's `@`
    /// part (`Vr` gives `Voltage`, `If` `Current`) else from the condition unit; anything else `_Name`. The name drops punctuation and parenthesized parts.
    public static func newColumnName(attribute: String, sample: String, convention: NamingConvention) -> [String] {
        guard convention == .swiftium else { return [attribute] }
        let at = attribute.components(separatedBy: "@")
        // An attribute that is only a parenthesized token (`(Vf)`) keeps it as its name.
        let name = [words(at[0]), words(at[0].replacingOccurrences(of: "[()]", with: " ", options: .regularExpression))].first { !$0.isEmpty } ?? "", symbol = at.count > 1 ? words(at[1]) : ""
        // A sample the lenient parse cannot read tries its trailing parenthesized part (`0.100" (2.54mm)` gives `2.54mm`).
        let alternative = sample.range(of: #"\(([^()]*)\)$"#, options: .regularExpression).map { String(sample[$0].dropFirst().dropLast()) }
        guard let parsed = [sample, alternative].compactMap({ $0 }).lazy.compactMap({ try? Quantity.core($0, unit: nil, condition: nil, cell: false).get() }).first, let unit = parsed.unit else { return ["_" + name] }
        if case .range = parsed.quantity { return ["\(name), \(unit) (min)", "\(name), \(unit) (max)"] }
        if case .dual(_, .some) = parsed.quantity, let conditionUnit = parsed.conditionUnit {
            let condition = ["V": "Voltage", "I": "Current"][symbol.first.map(String.init) ?? ""] ?? quantityName(unit: conditionUnit) ?? conditionUnit
            return ["\(name), \(unit) @ \(condition), \(conditionUnit)"]
        }
        return ["\(name), \(unit)"]
    }
    private static func words(_ text: String) -> String {
        let bare = text.replacingOccurrences(of: #"\([^()]*\)"#, with: " ", options: .regularExpression)
        return String(bare.map { $0.isLetter || $0.isNumber ? $0 : " " }).split(separator: " ").joined(separator: " ")
    }
}

// MARK: - Quantities

/// What enrichment writes for micro and kilo (plan 1.2, 4.1); defaults `µ` (U+00B5) and `K`.
public struct QuantityStyle: Sendable, Hashable, Codable {
    public enum Micro: String, Sendable, Codable, CaseIterable { case micro = "µ", u }
    public enum Kilo: String, Sendable, Codable, CaseIterable { case upper = "K", lower = "k" }
    public var micro: Micro, kilo: Kilo
    public init(micro: Micro = .micro, kilo: Kilo = .upper) { self.micro = micro; self.kilo = kilo }
    func letter(_ exponent: Int) -> String {
        switch exponent {
        case -15: "f"; case -12: "p"; case -9: "n"; case -6: micro.rawValue; case -3: "m"
        case 3: kilo.rawValue; case 6: "M"; case 9: "G"; case 12: "T"; default: ""
        }
    }
}

/// A library's naming setting (plan 4.1): `convention` nil is Automatic (detected, 5.3), `micro` and `kilo` nil are the defaults `µ` and `K`.
/// The default value encodes as `{}`; there is no "auto" token, an absent `convention` is Automatic.
public struct NamingSetting: Sendable, Hashable, Codable {
    public var convention: NamingConvention?, micro: QuantityStyle.Micro?, kilo: QuantityStyle.Kilo?
    public init(convention: NamingConvention? = nil, micro: QuantityStyle.Micro? = nil, kilo: QuantityStyle.Kilo? = nil) {
        self.convention = convention; self.micro = micro; self.kilo = kilo
    }
    /// Lenient: an unknown or "auto" token reads as nil, so one bad field never fails the `libraries.json` decode.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        convention = try? container.decodeIfPresent(NamingConvention.self, forKey: .convention)
        micro = try? container.decodeIfPresent(QuantityStyle.Micro.self, forKey: .micro)
        kilo = try? container.decodeIfPresent(QuantityStyle.Kilo.self, forKey: .kilo)
    }
    public var style: QuantityStyle { QuantityStyle(micro: micro ?? .micro, kilo: kilo ?? .upper) }
    public var isDefault: Bool { self == NamingSetting() }
}

/// Why a text is not a quantity of the column (plan 2.1), with a few words for the UI. `range` is the write's own: a range into a single-value column.
public enum QuantityFailure: Error, Sendable, Hashable, CustomStringConvertible {
    case unitMismatch(found: String, column: String), unitNotStated, ambiguousComma, list, severalConditions, notANumber, tooManyDigits, unsupportedUnit(String), range
    public var description: String {
        switch self {
        case let .unitMismatch(found, column): "unit \(found), the column is \(column)"
        case .unitNotStated: "no unit given"
        case .ambiguousComma: "comma in a number"
        case .list: "a list of values"
        case .severalConditions: "several conditions"
        case .notANumber: "not a number"
        case .tooManyDigits: "more than 38 significant digits"
        case let .unsupportedUnit(unit): "unit \(unit) not supported"
        case .range: "a range, the column takes one value"
        }
    }
}

/// A parsed value in its column's unit, as an exact `Decimal` (never `Double`, never rounded): one value, a range, or a value at an optional condition
/// (a dual column's cell without a condition is `.dual(v, nil)`, Q9). A range may carry a condition (`1V ~ 2V @ 25°C`, `at`): a bound column takes its side `partial`.
public enum Quantity: Sendable, Hashable {
    case value(Decimal), range(Decimal, Decimal, at: Decimal? = nil), dual(Decimal, Decimal?)

    /// Reads a database cell. The header carries the unit, so the cell may omit it; a unit written in the cell is checked. Takes `4R7`-style notation.
    public static func parse(cell: String, unit: String? = nil, condition: String? = nil) -> Result<Quantity, QuantityFailure> {
        core(cell, unit: unit, condition: condition, cell: true).map(\.quantity)
    }
    /// Reads supplier text: the value must state the column's unit (`unitNotStated` otherwise), and so must a condition in a dual column.
    public static func parse(supplier: String, unit: String, condition: String? = nil) -> Result<Quantity, QuantityFailure> {
        core(supplier, unit: unit, condition: condition, cell: false).map(\.quantity)
    }
    /// Plan 2.2: the prefix that puts the mantissa in [1, 1000), within f..T; plain numbers for `°C`, `°`, `dB`, `dBi`; `R` for an unprefixed ohm value;
    /// every given digit kept, trailing fractional zeros dropped. A range is `min ~ max`, a dual value `value @ condition`, each in its own unit.
    public static func format(_ quantity: Quantity, unit: String, condition: String? = nil, style: QuantityStyle = .init()) -> String {
        let spec = UnitSpec(unit), conditionSpec = condition.flatMap(UnitSpec.init)
        switch quantity {
        case let .value(value): return text(value, spec, style, ohm: true)
        case let .range(low, high, at): return text(low, spec, style, ohm: true) + " ~ " + text(high, spec, style, ohm: true) + (at.map { " @ " + text($0, conditionSpec, style, ohm: true) } ?? "")
        case let .dual(value, condition): return text(value, spec, style, ohm: true) + (condition.map { " @ " + text($0, conditionSpec, style, ohm: true) } ?? "")
        }
    }
    /// Whether two texts give the same quantity in `header`'s unit (cells and supplier text alike: `2 mV` equals `0.002 V`, `6.8n` equals `6800 pF`).
    /// A non-quantity header compares the texts exactly; an unparsable side is not equal.
    public static func equal(_ a: String, _ b: String, header: ColumnHeader) -> Bool {
        guard let unit = header.unit else { return a == b }
        guard case let .success(x) = parse(cell: a, unit: unit, condition: header.conditionUnit),
              case let .success(y) = parse(cell: b, unit: unit, condition: header.conditionUnit) else { return false }
        if case .dual = header { return x == y }
        guard let a = single(x, header), let b = single(y, header) else { return false }
        return a.value == b.value
    }
    /// The one reduction of a parsed quantity to what the column holds (shared by `written` and `equal`): a bound column its side of a range, any other
    /// column the main value, `partial` when a condition was dropped; nil for a range into a column that takes one value.
    private static func single(_ quantity: Quantity, _ header: ColumnHeader) -> (value: Decimal, outcome: Written.Outcome)? {
        switch (header, quantity) {
        case let (.bound(_, _, side), .range(low, high, at)): (side == .min ? low : high, at == nil ? .converted : .partial)
        case (_, .range): nil
        case let (_, .value(value)): (value, .converted)
        case let (_, .dual(value, condition)): (value, condition == nil ? .converted : .partial)
        }
    }
    /// The cell with the header's unit after a space (`6.8 pF`, `383 KΩ`, `900 mV @ 10 mA`) for viewers (`ValueDisplay`); the cell unchanged when it does not parse.
    public static func display(cell: String, header: ColumnHeader, style: QuantityStyle = .init()) -> String {
        guard let unit = header.unit, case let .success(quantity) = parse(cell: cell, unit: unit, condition: header.conditionUnit) else { return cell }
        func show(_ value: Decimal, _ unit: String?) -> String {
            let spec = unit.flatMap(UnitSpec.init), prefix = text(value, spec, style, ohm: false)
            let symbol = spec?.isOhm == true ? "\u{03A9}" : unit ?? ""
            // The prefix letter sits with the unit: `4.7 KΩ`, not `4.7K Ω`.
            let number = String(prefix.prefix { $0.isNumber || $0 == "." || $0 == "-" }), tail = String(prefix.dropFirst(number.count)) + symbol
            return tail.isEmpty ? number : number + " " + tail
        }
        switch quantity {
        case let .value(value): return show(value, unit)
        case let .range(low, high, at): return show(low, unit) + " ~ " + show(high, unit) + (at.map { " @ " + show($0, header.conditionUnit) } ?? "")
        case let .dual(value, condition): return show(value, unit) + (condition.map { " @ " + show($0, header.conditionUnit) } ?? "")
        }
    }

    /// What enrichment writes for one supplier text into a column (plan 3.2, golden supplier values).
    public struct Written: Sendable, Hashable {
        public enum Outcome: Sendable, Hashable {
            /// A free, fixed or other column: the supplier's text as it is (the None behaviour).
            case asIs
            case converted
            /// A condition dropped into a column without one: the main value is written, unticked (Q5).
            case partial
            case failed(QuantityFailure)
        }
        /// The text to write; nil when the outcome is `failed`.
        public let text: String?
        public let outcome: Outcome
        public init(text: String?, outcome: Outcome) { self.text = text; self.outcome = outcome }
    }
    /// The one write rule: a quantity column takes one value (a range fails), a bound column its side of a range or of `±x`, a dual column the value and
    /// its condition; a condition into a column without one is `partial`; free, fixed and other columns take the text as is.
    public static func written(supplier: String, header: ColumnHeader, style: QuantityStyle = .init()) -> Written {
        guard let unit = header.unit else { return Written(text: supplier, outcome: .asIs) }
        let quantity: Quantity
        switch parse(supplier: supplier, unit: unit, condition: header.conditionUnit) {
        case let .failure(failure): return Written(text: nil, outcome: .failed(failure))
        case let .success(parsed): quantity = parsed
        }
        guard let one = single(quantity, header) else { return Written(text: nil, outcome: .failed(.range)) }
        if case .dual = header { return Written(text: format(quantity, unit: unit, condition: header.conditionUnit, style: style), outcome: .converted) }
        return Written(text: format(.value(one.value), unit: unit, style: style), outcome: one.outcome)
    }

    // MARK: Core

    struct Parsed { var quantity: Quantity; var unit: String?; var conditionUnit: String? }
    /// One side's value and the canonical unit it states (nil when it states none); `exponent` is the prefix it stated, `bare` a plain number without
    /// unit or prefix (a range's other side then takes that unit and prefix).
    private struct Side { var value: Decimal; var unit: String?; var exponent = 0; var bare = false }

    /// The one parser of both entry points (plan 2.1). A nil unit is lenient: any known unit is read and reported (`newColumnName`).
    static func core(_ raw: String, unit: String?, condition: String?, cell: Bool) -> Result<Parsed, QuantityFailure> {
        Result { () throws(QuantityFailure) -> Parsed in
            let main = try unit.map { u throws(QuantityFailure) in guard let s = UnitSpec(u) else { throw .unsupportedUnit(u) }; return s }
            let conditionSpec = try condition.map { u throws(QuantityFailure) in guard let s = UnitSpec(u) else { throw .unsupportedUnit(u) }; return s }
            // 1. Fold no-break and thin spaces, trim.
            var text = String(raw.map { "\u{00A0}\u{2007}\u{2009}\u{200A}\u{202F}".contains($0) ? " " : $0 }).trimmingCharacters(in: .whitespacesAndNewlines)
            // 2. The metric alternative: `0.100" (2.54mm)` gives `2.54mm`.
            if let main, let alternative = metricAlternative(text, main) { text = alternative }
            // 3. A trailing `(TA)`-style qualifier.
            if let tail = text.range(of: #"\s*\([^()]*\)$"#, options: .regularExpression), tail.lowerBound > text.startIndex { text.removeSubrange(tail) }
            // 4. Commas, conditions, ranges.
            if text.range(of: "[0-9],[0-9]", options: .regularExpression) != nil { throw .ambiguousComma }
            let parts = text.components(separatedBy: "@").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count <= 2, !(parts.count == 2 && parts[1].contains(",")) else { throw .severalConditions }
            if parts[0].contains(",") { throw .list }
            if case let (low, high)? = range(parts[0]) {
                var a = try side(low, main, cell: cell), b = try side(high, main, cell: cell)
                // `1 ~ 10 mA`: the bare side takes the stated side's unit and prefix, never the base unit.
                if a.bare, b.unit != nil { a.value = shift(a.value, b.exponent); a.unit = b.unit }
                if b.bare, a.unit != nil { b.value = shift(b.value, a.exponent); b.unit = a.unit }
                guard cell || a.unit != nil || b.unit != nil else { throw .unitNotStated }
                guard parts.count == 2 else { return Parsed(quantity: .range(a.value, b.value), unit: a.unit ?? b.unit) }
                let at = try side(parts[1], conditionSpec, cell: cell)
                guard cell || conditionSpec == nil || at.unit != nil else { throw .unitNotStated }
                return Parsed(quantity: .range(a.value, b.value, at: at.value), unit: a.unit ?? b.unit, conditionUnit: at.unit)
            }
            // 5. Each side: unit, prefix, number.
            let value = try side(parts[0], main, cell: cell)
            guard cell || value.unit != nil else { throw .unitNotStated }
            guard parts.count == 2 else { return Parsed(quantity: condition == nil ? .value(value.value) : .dual(value.value, nil), unit: value.unit) }
            let at = try side(parts[1], conditionSpec, cell: cell)
            guard cell || conditionSpec == nil || at.unit != nil else { throw .unitNotStated }
            return Parsed(quantity: .dual(value.value, at.value), unit: value.unit, conditionUnit: at.unit)
        }
    }

    /// `~`, ` to `, `…`, ` - ` or ` – ` with a digit on each side (a bare hyphen never splits: `-40`, `SOT-23`); `±x` gives `-x` and `x`.
    private static func range(_ text: String) -> (String, String)? {
        if text.hasPrefix("±") { let x = String(text.dropFirst()).trimmingCharacters(in: .whitespaces); return ("-" + x, x) }
        for separator in ["~", " to ", "\u{2026}", " - ", " \u{2013} "] {
            let sides = text.components(separatedBy: separator)
            if sides.count == 2, sides.allSatisfy({ $0.contains(where: \.isNumber) }) { return (sides[0], sides[1]) }
        }
        return nil
    }

    private static func metricAlternative(_ text: String, _ spec: UnitSpec) -> String? {
        var rest = text[...]
        while let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")") {
            let inner = String(rest[rest.index(after: open)..<close])
            if let found = try? side(inner, spec, cell: false), found.unit != nil { return inner }
            rest = rest[rest.index(after: close)...]
        }
        return nil
    }

    /// One side: the longest unit alias ending the text, then one prefix letter, then the number (plan 2.1 step 5).
    private static func side(_ raw: String, _ spec: UnitSpec?, cell: Bool) throws(QuantityFailure) -> Side {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // `4R7`, `4K7`, `4n7` in cells; `R` only in an ohm column.
        if cell, text.range(of: "^[+-]?[0-9]+[RfpnµuμmkKMGT][0-9]+$", options: .regularExpression) != nil,
           let marker = text.firstIndex(where: { !$0.isNumber && $0 != "-" && $0 != "+" }), text[marker] != "R" || spec?.isOhm ?? true,
           case let (value, _)? = number(text.replacingCharacters(in: marker...marker, with: ".")) {
            return Side(value: shift(value, siPrefixExponents[text[marker]] ?? 0), unit: nil)
        }
        guard case let (value, after)? = number(text) else {
            // Decimal holds 38 digits: say so instead of "not a number" (DF-870, refused, never rounded).
            throw text.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }.filter(\.isNumber).drop { $0 == "0" }.count > 38 ? .tooManyDigits : .notANumber
        }
        let glued = after.first.map { !$0.isWhitespace } ?? false, rest = after.trimmingCharacters(in: .whitespaces)
        if rest.isEmpty { return Side(value: value, unit: nil, bare: true) }
        if let spec, let exponent = spec.exponent(rest, glued: glued) { return Side(value: shift(value, exponent), unit: spec.symbol, exponent: exponent) }
        if spec == nil, let found = NamingUnit.find(rest, glued: glued) { return Side(value: shift(value, found.exponent), unit: found.symbol, exponent: found.exponent) }
        if rest.count == 1, let exponent = siPrefixExponents[rest.first!] {
            guard spec?.prefixed ?? true else { throw .notANumber }
            return Side(value: shift(value, exponent), unit: nil)
        }
        guard let spec else { throw .unsupportedUnit(rest) }
        throw NamingUnit.find(rest) != nil ? .unitMismatch(found: rest, column: spec.symbol) : .unsupportedUnit(rest)
    }

    /// The leading decimal of `text` (`[+-]digits[.digits][e[+-]digits]`) as an exact `Decimal`, and what follows it; nil without a digit.
    private static func number(_ text: String) -> (Decimal, String)? {
        var i = text.startIndex, negative = false, digits = "", fraction = 0, dot = false
        if i < text.endIndex, text[i] == "-" || text[i] == "+" { negative = text[i] == "-"; i = text.index(after: i) }
        while i < text.endIndex {
            if text[i].isASCII, text[i].isNumber { digits.append(text[i]); if dot { fraction += 1 } } else if text[i] == ".", !dot { dot = true } else { break }
            i = text.index(after: i)
        }
        guard !digits.isEmpty else { return nil }
        var exponent = 0
        if i < text.endIndex, text[i] == "e" || text[i] == "E" {
            var j = text.index(after: i), sign = 1
            if j < text.endIndex, text[j] == "-" || text[j] == "+" { sign = text[j] == "-" ? -1 : 1; j = text.index(after: j) }
            let start = j
            while j < text.endIndex, text[j].isASCII, text[j].isNumber { j = text.index(after: j) }
            if j > start {
                guard let e = Int(text[start..<j]), e <= 60 else { return nil }
                exponent = sign * e; i = j
            }
        }
        // ponytail: Decimal holds 38 digits; a longer number is refused, never rounded.
        let significant = digits.drop { $0 == "0" }
        // ponytail: Decimal's exponent is -128...127; a value past it (130 leading zeros) is refused, not written as 0 (margin for the prefix shift).
        guard significant.count <= 38, (-110...110).contains(exponent - fraction), let significand = significant.isEmpty ? Decimal(0) : Decimal(string: String(significant)) else { return nil }
        return (Decimal(sign: negative ? .minus : .plus, exponent: exponent - fraction, significand: significand), String(text[i...]))
    }

    private static func shift(_ value: Decimal, _ exponent: Int) -> Decimal {
        exponent == 0 ? value : Decimal(sign: value.sign, exponent: value.exponent + exponent, significand: value.significand)
    }

    /// The number with its prefix letter; `ohm` appends `R` to an unprefixed ohm value. An unknown unit prints the plain number.
    private static func text(_ value: Decimal, _ spec: UnitSpec?, _ style: QuantityStyle, ohm: Bool) -> String {
        let suffix = ohm && spec?.isOhm == true ? "R" : ""
        if value.isZero { return "0" + suffix }
        let digits = value.significand.description, exponent = value.exponent
        let magnitude = digits.count - 1 + exponent
        let prefix = spec?.prefixed == true ? min(max((magnitude >= 0 ? magnitude / 3 : -((2 - magnitude) / 3)) * 3, -15), 12) : 0
        let shift = exponent - prefix
        var mantissa: String
        if shift >= 0 {
            mantissa = digits + String(repeating: "0", count: shift)
        } else {
            let point = digits.count + shift
            mantissa = point > 0 ? String(digits.prefix(point)) + "." + String(digits.dropFirst(point)) : "0." + String(repeating: "0", count: -point) + digits
            while mantissa.hasSuffix("0") { mantissa.removeLast() }
            if mantissa.hasSuffix(".") { mantissa.removeLast() }
        }
        return (value.sign == .minus ? "-" : "") + mantissa + (prefix == 0 ? suffix : style.letter(prefix))
    }
}

// MARK: - Detection

/// Which convention a library follows, from its headers only (plan 5): Swiftium as soon as one header is a quantity, bound or dual header, else None.
public struct NamingDetection: Sendable, Hashable {
    /// Distinct names read, by kind: `quantity` counts quantity, bound and dual headers.
    public let quantity, free, fixed, other: Int
    public let otherNames: [String]
    public init(quantity: Int, free: Int, fixed: Int, other: Int, otherNames: [String]) {
        self.quantity = quantity; self.free = free; self.fixed = fixed; self.other = other; self.otherNames = otherNames
    }
    /// The number of distinct names read; 0 means not detected yet.
    public var basis: Int { quantity + free + fixed + other }
    /// The convention the headers follow; nil when no column was read.
    public var detected: NamingConvention? { basis == 0 ? nil : quantity > 0 ? .swiftium : NamingConvention.none }

    /// Classifies each distinct column name of `tables` once, leaving out `__swiftium_*` columns. Pass the tables the library uses (5.1).
    public static func detect(_ tables: [CatalogTable]) -> NamingDetection {
        var seen = Set<String>(), counts = [0, 0, 0, 0], others: [String] = []
        for column in tables.lazy.flatMap(\.columns) where !column.name.hasPrefix("__swiftium_") && seen.insert(column.name).inserted {
            switch ColumnHeader.parse(column.name) {
            case .quantity, .bound, .dual: counts[0] += 1
            case .free: counts[1] += 1
            case .fixed: counts[2] += 1
            case .other: counts[3] += 1; others.append(column.name)
            }
        }
        return NamingDetection(quantity: counts[0], free: counts[1], fixed: counts[2], other: counts[3], otherNames: others)
    }
    /// The same classification per table, keyed `schema.name` (DF-871): a library that mixes conventions by table gives each table its own result.
    public static func detectByTable(_ tables: [CatalogTable]) -> [String: NamingDetection] {
        Dictionary(tables.map { ("\($0.schema).\($0.name)", detect([$0])) }) { first, _ in first }
    }
    /// The setting when it is None or Swiftium (nil is Automatic), else the detected convention; None when nothing is detected yet (5.3).
    public func effective(setting: NamingConvention?) -> NamingConvention { setting ?? detected ?? NamingConvention.none }
    /// The DbLib Home text (5.2), e.g. "Swiftium (detected, 141 of 176 columns)" or "None (set in Settings; detected Swiftium, 141 of 176)".
    public func text(setting: NamingConvention?) -> String {
        let share = "\(quantity + free) of \(basis)"
        guard let setting else {
            switch detected {
            case .swiftium?: return "Swiftium (detected, \(share) columns)"
            case NamingConvention.none?: return "None (detected, no column carries a unit)"
            case nil: return "Not detected yet (no columns loaded)"
            }
        }
        let found: String? = switch detected { case .swiftium?: "Swiftium, \(share)"; case NamingConvention.none?: "None"; case nil: nil }
        return "\(setting.title) (set in Settings; " + (found.map { "detected \($0)" } ?? "not detected yet") + ")"
    }
}
