import Foundation
import SwiftiumModel
import SwiftiumSession

/// What a supplier part can fill. The raw value is the persisted override key (`LibraryRegistry.supplierFields`, stable), and the first
/// six spell their `CatalogRole`; the others have no role and are written only when mapped, except `photo`, which also binds the Thumbnail column
/// (`SupplierFieldColumns.thumbnailColumn`). An older build ignores the unknown `photo` override key.
public enum SupplierField: String, CaseIterable, Sendable {
    case manufacturer, manufacturerPartNumber, description, datasheet, lifecycle, lifecycleChecked, supplierPartNumber, supplierName, productURL, rawLifecycle, rohs, reach, photo

    public var title: String {
        switch self {
        case .manufacturer: "Manufacturer"
        case .manufacturerPartNumber: "Manufacturer Part Number"
        case .description: "Description"
        case .datasheet: "Datasheet"
        case .lifecycle: "Lifecycle"
        case .lifecycleChecked: "Lifecycle Checked"
        case .supplierPartNumber: "Supplier Part Number"
        case .supplierName: "Supplier"
        case .productURL: "Product URL"
        case .rawLifecycle: "Supplier Status Text"
        case .rohs: "RoHS"
        case .reach: "REACH"
        case .photo: "Thumbnail"
        }
    }
    /// Written only into an empty cell: a set picture (the owner's file or an earlier supplier image) is never replaced (owner 2026-11-29).
    var onlyIntoEmpty: Bool { self == .photo }
    init?(role: CatalogRole) { self.init(rawValue: role.rawValue) }
    var role: CatalogRole? { CatalogRole(rawValue: rawValue) }
    /// Written only together with a lifecycle (`CatalogDraft.writesLifecycle`).
    var followsLifecycle: Bool { self == .lifecycle || self == .lifecycleChecked }
    /// Written only together with the supplier part number (3.4), as Lifecycle Checked follows Lifecycle.
    var followsSupplierPartNumber: Bool { self == .supplierName }
    /// The field a follower is written with: Lifecycle for Lifecycle Checked, the supplier part number for Supplier.
    var leader: SupplierField? { self == .lifecycleChecked ? .lifecycle : self == .supplierName ? .supplierPartNumber : nil }
    /// Ticked by its own tick; a follower has none.
    var tickable: Bool { leader == nil }
    /// The supplier's text for this field, nil when it has none; `day` is the Lifecycle Checked stamp. The supplier name exists only with a supplier part number.
    func value(in part: SupplierPart, day: String) -> String? {
        let text: String? = switch self {
        case .manufacturer: part.manufacturer
        case .manufacturerPartNumber: part.manufacturerPartNumber
        case .description: part.description
        case .datasheet: part.datasheetURL
        case .lifecycle: part.lifecycle.rawValue
        case .lifecycleChecked: day
        case .supplierPartNumber: part.supplierPartNumber
        case .supplierName: part.supplierPartNumber?.isEmpty == false ? part.provider.title : nil
        case .productURL: part.productURL
        case .rawLifecycle: part.rawLifecycle
        case .rohs: part.rohs
        case .reach: part.reach
        case .photo: part.photoURL?.trimmingCharacters(in: .whitespaces)
        }
        return text?.isEmpty == false ? text : nil
    }
    /// Column names (and DbLib labels) the name rule proposes this field for, compared by token set (`SupplierFieldColumns.tokens`); earlier names win.
    /// ponytail: fixed table of common spellings, the user confirms each one; extend it as new names appear.
    var aliases: [String] {
        switch self {
        case .manufacturer: ["manufacturer", "manufacturer 1", "manufacturer name", "mfr", "mfg", "maker", "brand"]
        case .manufacturerPartNumber: ["manufacturer part number", "manufacturer part number 1", "mpn", "manufacturer pn", "manufacturer part no", "part number"]
        case .description: ["description", "desc", "part description"]
        case .datasheet: ["datasheet", "datasheet url", "datasheet link", "datasheet document", "component link 1 url", "help url"]
        case .lifecycle: ["lifecycle", "lifecycle status", "part status", "status"]
        case .lifecycleChecked: ["lifecycle checked", "lifecycle check date", "lifecycle date", "status checked"]
        case .supplierPartNumber: ["supplier part number", "supplier part number 1", "supplier pn", "spn", "digikey part number", "digi key part number", "digikey pn", "digi key pn", "mouser part number", "mouser pn", "order code"]
        case .supplierName: ["supplier", "supplier 1", "supplier name", "vendor", "distributor"]
        case .productURL: ["product url", "product link", "product page", "supplier url", "supplier link", "url"]
        case .rawLifecycle: ["raw lifecycle", "supplier lifecycle", "supplier status", "product status"]
        // `RoHS` tokenizes as {ro, hs} (a case change splits), `ROHS` as {rohs}: both spellings are listed.
        case .rohs: ["rohs", "RoHS", "rohs status", "RoHS Status", "rohs compliance", "RoHS Compliance", "rohs compliant", "RoHS Compliant", "rohs3", "RoHS3",
                     "lead free status rohs status", "Lead Free Status RoHS Status", "environmental status", "environmental compliance", "environmental"]
        case .reach: ["reach", "reach status", "reach svhc", "svhc", "reach compliance", "reach compliant"]
        case .photo: ["thumbnail", "image", "picture", "photo"]
        }
    }
}

extension SupplierField {
    /// How a parameter's text is written (3.2): a prefix on the override key, so one parameter can feed several columns (`min:parameter:X`, `max:parameter:X`).
    public enum Transform: String, CaseIterable, Sendable {
        /// `minNumber`/`maxNumber`: the range's side, then `number`. An older build reads their keys (`minNumber:parameter:X`) as no parameter: never as whole.
        case whole, min, max, number, minNumber, maxNumber
        public var title: String {
            switch self {
            case .whole: "Whole"
            case .min: "Min"
            case .max: "Max"
            case .number: "Number"
            case .minNumber: "Min, number"
            case .maxNumber: "Max, number"
            }
        }
        /// The side of a range this transform takes: `.min` or `.max`, nil for whole and number.
        var side: Transform? {
            switch self {
            case .min, .minNumber: .min
            case .max, .maxNumber: .max
            case .whole, .number: nil
            }
        }
        var prefix: String { self == .whole ? "" : rawValue + ":" }
        var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    }
    /// A supplier parameter's override key. Field raw values are bare words, so a key with this prefix never collides with one.
    static let parameterPrefix = "parameter:"
    public static func parameterKey(_ name: String, _ transform: Transform = .whole) -> String { transform.prefix + parameterPrefix + name }
    /// The parameter name and transform behind an override key, nil for a field key.
    public static func parameter(_ key: String) -> (name: String, transform: Transform)? {
        for transform in Transform.allCases.reversed() where key.hasPrefix(transform.prefix + parameterPrefix) {
            return (String(key.dropFirst((transform.prefix + parameterPrefix).count)), transform)
        }
        return nil
    }
    /// The parameter name behind an override key (any transform), nil for a field key.
    public static func parameterName(_ key: String) -> String? { parameter(key)?.name }
    /// The supplier's non-empty value for parameter `name`.
    static func parameterValue(_ name: String, in part: SupplierPart) -> String? { part.parameters[name].flatMap { $0.isEmpty ? nil : $0 } }
    /// The title of an override key: the field's, the parameter's name, "<name> min" under a transform.
    static func title(_ key: String) -> String {
        if let field = SupplierField(rawValue: key) { return field.title }
        guard let parameter = parameter(key) else { return key }
        return parameter.transform == .whole ? parameter.name : "\(parameter.name) \(parameter.transform.title.lowercased())"
    }
    /// Fields in `allCases` order, then parameters by name and transform: the one order of cells, matrix columns and step rows.
    static func keyOrder(_ a: String, _ b: String) -> Bool {
        switch (parameter(a), parameter(b)) {
        case (nil, nil): return (SupplierField(rawValue: a).map { $0.rank } ?? .max) < (SupplierField(rawValue: b).map { $0.rank } ?? .max)
        case (nil, _): return true
        case (_, nil): return false
        case let (x?, y?): return x.name == y.name ? x.transform.rank < y.transform.rank : x.name < y.name
        }
    }
    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    /// One saved mapping entry as Settings > Libraries lists it: `source` is the field's title or the parameter's name, `transform` the
    /// Min/Max/Number title (nil for a field or a whole parameter), `column` the saved column or "Ignored" for Don't map ("").
    public struct SavedRow: Identifiable, Equatable, Sendable {
        public let key, source, column: String
        public let transform: String?
        public var id: String { key }
    }
    /// The saved mapping as display rows, in the order of the mapping step.
    public static func savedRows(_ fields: [String: String]) -> [SavedRow] {
        fields.keys.sorted(by: keyOrder).map { key in
            let parameter = parameter(key)
            return SavedRow(key: key, source: parameter?.name ?? SupplierField(rawValue: key)?.title ?? key,
                            column: fields[key]?.isEmpty == false ? fields[key]! : "Ignored",
                            transform: parameter.flatMap { $0.transform == .whole ? nil : $0.transform.title })
        }
    }

    /// Q11: the override key the on-device model's proposal names: a field's title, else a parameter's name (whole).
    static func key(named name: String) -> String { allCases.first { $0.title == name }?.rawValue ?? parameterKey(name) }
    /// Q11: what the model sees of a part, its field titles and parameter names with one value each. Not the MPN (the lookup key, never written by the sync),
    /// Lifecycle Checked (the run's date, not supplier data) nor the photo (the Thumbnail column and the name rule bind it).
    static func suggestionFields(_ part: SupplierPart) -> [(name: String, sample: String)] {
        allCases.filter { $0 != .manufacturerPartNumber && $0 != .lifecycleChecked && $0 != .photo }.compactMap { field in field.value(in: part, day: "").map { (field.title, $0) } }
            + part.parameters.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// The one value function of `CatalogDraft.fill`, `SupplierSync.proposal` and `SupplierEnrichment.rows`: the supplier's text for an override key as
    /// written to `column`. A field's value; a parameter's value under its transform (`transformed`); a parameter written to a column whose name carries a
    /// unit group (`Temp Min (°C)`, Q10) is reduced to the number it starts with (`-40°C` gives `-40`; `16-SSOP` and `SOT-23` stay). Nil when there is nothing to write.
    /// Under Swiftium a parameter written to a quantity, bound or dual column goes through `Quantity.written` (naming plan 3.2): `min:`/`max:` give it their side
    /// of the range, Number the whole text (the notation is already a number). A field is never converted.
    static func value(for key: String, in part: SupplierPart, day: String, column: String? = nil, convention: NamingConvention = .none, style: QuantityStyle = .init()) -> SupplierValue? {
        if let field = SupplierField(rawValue: key) { return field.value(in: part, day: day).map { SupplierValue(text: $0, outcome: .asIs) } }
        guard let parameter = parameter(key), let raw = parameterValue(parameter.name, in: part), let text = transformed(raw, parameter.transform) else { return nil }
        if let header = SupplierFieldColumns.quantityHeader(column, convention) {
            // minNumber/maxNumber: the side with its unit, never the bare number (the column's unit check needs it).
            let source = parameter.transform.side.map { transformed(raw, $0) ?? text } ?? raw, written = Quantity.written(supplier: source, header: header, style: style)
            switch written.outcome {
            case let .failed(failure): return SupplierValue(text: source, outcome: .unconvertible(failure.description))
            case .partial: return SupplierValue(text: written.text ?? source, outcome: .partial)
            case .converted, .asIs: return SupplierValue(text: written.text ?? source, outcome: .converted)
            }
        }
        return SupplierValue(text: column.flatMap { SupplierFieldColumns.unitGroup($0) } != nil ? number(in: text, leading: true) ?? text : text, outcome: .asIs)
    }
    /// `min`/`max` split a range on `~`, ` to `, an ellipsis or an en dash with a digit on each side (`Up to 85°C` is not one) after dropping a trailing `(TA)`-style qualifier
    /// (`-40°C ~ 85°C (TA)` gives `-40°C` and `85°C`; a hyphen never splits, so a leading minus is safe); not a range gives nil. `number` is the first signed decimal (`3.3 V` gives `3.3`), nil without one.
    /// `minNumber`/`maxNumber` take that side, then `number` of it (`-40°C ~ 85°C` gives `-40`, `85`).
    static func transformed(_ text: String, _ transform: Transform) -> String? {
        switch transform {
        case .whole: return text
        case .number: return number(in: text)
        case .minNumber, .maxNumber: return transformed(text, transform.side!).flatMap { number(in: $0) }
        case .min, .max:
            var range = text.trimmingCharacters(in: .whitespaces)
            if let tail = range.range(of: #"\s*\([^()]*\)$"#, options: .regularExpression), tail.lowerBound > range.startIndex { range.removeSubrange(tail) }
            for separator in ["~", " to ", "\u{2026}", "\u{2013}"] {
                let sides = range.components(separatedBy: separator)
                guard sides.count == 2, sides.allSatisfy({ $0.contains(where: \.isNumber) }) else { continue }
                let side = (transform == .min ? sides[0] : sides[1]).trimmingCharacters(in: .whitespaces)
                return side.isEmpty ? nil : side
            }
            return nil
        }
    }
    /// The first signed decimal of `text`; a sign after a letter or digit is none (`TO-220` gives `220`). `leading`: only at the start and not followed by a
    /// hyphen, a dot or a digit (`-40°C` gives `-40`, `100mA` `100`; `16-SSOP` nothing), the Q10 rule. Nil without one.
    static func number(in text: String, leading: Bool = false) -> String? {
        let pattern = leading ? #"^\s*[-+]?\d+(?:\.\d+)?(?![-.\d])"# : #"(?<![A-Za-z0-9])[-+]?\d+(?:\.\d+)?"#
        return text.range(of: pattern, options: .regularExpression).map { String(text[$0]).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "+", with: "") }
    }
}

/// What the one value function gives for an override key and its column (naming plan 3.2). Under None, and into a free, fixed or other column, the
/// supplier's text (`asIs`); into a Swiftium quantity column the notation, `partial` when a condition was dropped (unticked, Q5), or `unconvertible` with
/// its reason, `text` then being the supplier's text, shown and never written.
public struct SupplierValue: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable { case asIs, converted, partial, unconvertible(String) }
    public let text: String
    public let outcome: Outcome
    /// The text to write; nil when unconvertible.
    public var written: String? { reason == nil ? text : nil }
    public var reason: String? { if case let .unconvertible(reason) = outcome { reason } else { nil } }
}

/// One table's supplier field to column resolution, the one rule of `CatalogDraft.fill`, `SupplierSync.columns` and the mapping step:
/// a saved override first, else the role's name match. `overrides` maps an override key (a `SupplierField` raw value, or a parameter key with
/// its transform) to a column, "" being Don't map. An override naming no writable column (the column is gone, or is now a key outside a new record or a library
/// reference) is stale: ignored as if absent. `proposed` adds suggestions by the name rule (3.1), never silent bindings.
/// ponytail: overrides are per library and a DbLib can have several tables: tables with different column names replace each other's
/// override (the step shows again). Key them by table when a real library needs both.
struct SupplierFieldColumns {
    let base: [SupplierField: String]
    let overrides: [String: String]
    /// The writable columns in table order (`targets(_:_:)`).
    let targets: [String]
    /// A target's DbLib parameter label where it has one; the name rule matches either name.
    let labels: [String: String]
    /// The library's effective naming convention (naming plan 5.3): under Swiftium the quantity columns match and fill by the header's grammar (3.1).
    let convention: NamingConvention

    /// `photo` binds the Thumbnail column (`thumbnailColumn`) when `base` has none, the rail's rule, so fill, sync and enrichment all write it.
    init(base: [SupplierField: String], overrides: [String: String], targets: [String], labels: [String: String] = [:], convention: NamingConvention = .none) {
        var base = base
        if base[.photo] == nil { base[.photo] = Self.thumbnailColumn(targets, labels: labels) }
        self.base = base; self.overrides = overrides; self.targets = targets; self.labels = labels; self.convention = convention
    }
    /// `base` from the explicit DbLib mappings by `CatalogRoles.names` priority, else an unmapped column named like the role
    /// (DbLib exposes those as implicit parameters and `CatalogRoles.bindings` binds them the same way, after explicit ones).
    init(columns: [CatalogColumn], mappings: [CatalogDraftMapping], overrides: [String: String], convention: NamingConvention = .none, allowKey: Bool = false) {
        let names = columns.map(\.name), unmapped = names.filter { name in !mappings.contains { $0.column == name } }
        func same(_ text: String, _ name: String) -> Bool { text.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).caseInsensitiveCompare(name) == .orderedSame }
        var base: [SupplierField: String] = [:]
        for field in SupplierField.allCases {
            let roleNames = field.role.flatMap { CatalogRoles.names[$0] } ?? []
            let explicit = roleNames.compactMap { name in mappings.first { same($0.parameter, name) } }.first?.column
            base[field] = explicit.flatMap { names.contains($0) ? $0 : nil } ?? roleNames.compactMap { name in unmapped.first { same($0, name) } }.first
        }
        self.init(base: base, overrides: overrides, targets: Self.targets(columns, mappings, allowKey: allowKey), labels: Self.labels(mappings), convention: convention)
    }
    /// The columns a field may be mapped to, in table order: never a key (unless `allowKey`: a new record takes its key from the supplier), an int or a library reference column.
    static func targets(_ columns: [CatalogColumn], _ mappings: [CatalogDraftMapping], allowKey: Bool = false) -> [String] {
        let blocked = Set(mappings.filter { ($0.isKey && !allowKey) || CatalogDraft.isStructural($0.parameter) }.map(\.column))
        return columns.filter { $0.type != "int" && !blocked.contains($0.name) }.map(\.name)
    }
    /// The one Thumbnail rule (`CatalogInspection.thumbnailColumn`, the rail's picture): the first of `names` mapped to the parameter Thumbnail, else the first
    /// named Thumbnail (any case, `[ ]` trimmed); nil when neither.
    static func thumbnailColumn(_ names: [String], labels: [String: String]) -> String? {
        func thumbnail(_ text: String) -> Bool { text.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).caseInsensitiveCompare("Thumbnail") == .orderedSame }
        return names.first { labels[$0].map(thumbnail) == true } ?? names.first(where: thumbnail)
    }
    static func labels(_ mappings: [CatalogDraftMapping]) -> [String: String] {
        Dictionary(mappings.map { ($0.column, $0.parameter) }, uniquingKeysWith: { first, _ in first })
    }
    /// The column `field` fills, nil when unbound or Don't map. Only a writable column (`targets`): a role bound to a key or a library
    /// reference column (one column mapped to Description and [Library Ref]) resolves to nothing, so it is never written.
    func column(_ field: SupplierField) -> String? {
        switch overrides[field.rawValue] {
        case ""?: return nil
        case let column? where targets.contains(column): return column
        default:
            // The user's own parameter mapping to the Thumbnail column wins: the photo yields (never a shared column).
            guard let column = base[field].flatMap({ targets.contains($0) ? $0 : nil }) else { return nil }
            return field == .photo && parameterColumns.values.contains(column) ? nil : column
        }
    }
    /// The column a parameter key (name with transform) fills: only a saved override naming a writable column (a parameter has no name-match base: only an explicit or confirmed choice maps it).
    func column(key: String) -> String? {
        overrides[key].flatMap { targets.contains($0) ? $0 : nil }
    }
    /// Every saved parameter key with a writable column, key to column.
    var parameterColumns: [String: String] {
        Dictionary(overrides.keys.compactMap { key in SupplierField.parameter(key) == nil ? nil : column(key: key).map { (key, $0) } }, uniquingKeysWith: { first, _ in first })
    }
    /// The column `field` is read from: Don't map stops filling it, not reading it (the MPN sync looks up, the lookup's first query).
    func readColumn(_ field: SupplierField) -> String? { column(field) ?? base[field] }
    var resolved: [SupplierField: String] {
        Dictionary(uniqueKeysWithValues: SupplierField.allCases.compactMap { field in column(field).map { (field, $0) } })
    }

    // MARK: Name rule (3.1)

    static let synonyms = ["minimum": "min", "maximum": "max", "temperature": "temp", "mfr": "manufacturer", "mfg": "manufacturer"]
    /// The tokens of a column, label, alias or parameter name: a trailing unit group dropped (`unitGroup`), else whole-name `[ ]` trimmed; split on anything that is
    /// not a letter or digit, on lower-to-upper case changes and between letters and digits; diacritics folded, lowercased, `synonyms` applied. Two names match
    /// when their token sets are equal: `_Operating_Temperature` = `Operating Temperature (°C)`, `Digi-Key` = `DigiKey`.
    static func tokens(_ name: String) -> Set<String> {
        var text = name
        if let unit = unitGroup(text) { text.removeSubrange(unit) } else { text = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) }
        text = text.folding(options: .diacriticInsensitive, locale: nil)
        var tokens: Set<String> = [], current = "", previous: Character?
        func flush() {
            if !current.isEmpty { let word = current.lowercased(); tokens.insert(synonyms[word] ?? word); current = "" }
        }
        for character in text {
            defer { previous = character }
            guard character.isLetter || character.isNumber else { flush(); continue }
            if let previous, previous.isLetter || previous.isNumber, (previous.isLowercase && character.isUppercase) || previous.isLetter != character.isLetter { flush() }
            current.append(character)
        }
        flush()
        return tokens
    }
    /// The trailing unit group of a name (`(°C)`, `[V]`, `(mm)`): at most 5 characters without spaces after something else, neither a word of four or more letters
    /// nor a bound (`(Max)` stays a token). A parameter written to such a column is reduced to its number (Q10).
    /// ponytail: a heuristic over the owner's examples; add exceptions as owners' column names show them.
    static func unitGroup(_ name: String) -> Range<String.Index>? {
        guard let range = name.range(of: #"\s*[\(\[][^\s\(\)\[\]]{1,5}[\)\]]\s*$"#, options: .regularExpression), range.lowerBound > name.startIndex else { return nil }
        let content = name[range].trimmingCharacters(in: CharacterSet(charactersIn: "()[] ")).lowercased()
        let word = content.count >= 4 && content.allSatisfy(\.isLetter) || ["min", "max", "typ", "nom"].contains(content)
        return word ? nil : range
    }
    /// Swiftium, the column side (naming plan 3.1): a quantity, bound or dual header gives its name's tokens without the unit, a bound adds `min` or `max`,
    /// a condition is dropped; `Value, <unit>` takes the quantity's name (`Value, F` is Capacitance). Nil for a free, fixed or other header (None tokens).
    static func headerTokens(_ name: String) -> Set<String>? {
        let header = ColumnHeader.parse(name)
        guard let base = header.name, let unit = header.unit else { return nil }
        var result = tokens(base.caseInsensitiveCompare("Value") == .orderedSame ? ColumnHeader.quantityName(unit: unit) ?? base : base)
        if case let .bound(_, _, side) = header { result.insert(side.rawValue) }
        return result
    }
    /// Swiftium, the parameter side: the text after ` @ ` and parenthesized groups other than a bound word are dropped (`Voltage - Forward (Vf) (Max) @ If`
    /// gives {voltage, forward, max}).
    static func parameterSideTokens(_ name: String) -> Set<String> {
        let main = name.components(separatedBy: " @ ")[0]
        return tokens(main.replacingOccurrences(of: #"(?i)\((?!\s*(min|max|minimum|maximum)\s*\))[^()]*\)"#, with: " ", options: .regularExpression))
    }
    /// The header of `column` when Swiftium changes its behaviour (a quantity, bound or dual header); nil under None and for the other kinds.
    static func quantityHeader(_ column: String?, _ convention: NamingConvention) -> ColumnHeader? {
        guard convention == .swiftium, let column else { return nil }
        let header = ColumnHeader.parse(column)
        return header.isQuantity ? header : nil
    }
    /// Q11: the model maps a parameter to one column. Under Swiftium a range parameter it puts in a bound column becomes that side's key there plus the
    /// other side's key in the sibling bound column of `columns`, when there is one (`Voltage - VCCA` "1.2V ~ 3.6V" into `Operating Voltage A, V (min)`
    /// gives `min:` there and `max:` into `Operating Voltage A, V (max)`). Any other column whose name tokens carry one bound (`Temp Min`) splits the same way
    /// when the sample is a range (`transformed`), the sibling being the column with the same tokens and the other bound (`_Temp_Max`). Anything else stays one pair.
    static func boundSplit(_ key: String, _ column: String, sample: String?, columns: [String], _ convention: NamingConvention) -> [(key: String, column: String)] {
        guard let parameter = SupplierField.parameter(key), parameter.transform == .whole, let sample else { return [(key, column)] }
        let side: SupplierField.Transform, sibling: String?
        if case let .bound(name, unit, bound)? = quantityHeader(column, convention) {
            guard case .success(.range) = Quantity.parse(supplier: sample, unit: unit) else { return [(key, column)] }
            side = bound == .min ? .min : .max
            sibling = columns.first { ColumnHeader.parse($0) == .bound(name: name, unit: unit, side: bound == .min ? .max : .min) }
        } else {
            let names = tokens(column)
            guard names.contains("min") != names.contains("max"), SupplierField.transformed(sample, .min) != nil else { return [(key, column)] }
            side = names.contains("min") ? .min : .max
            let other = names.subtracting(["min", "max"]).union([side == .min ? "max" : "min"])
            sibling = columns.first { $0 != column && tokens($0) == other }
        }
        let otherSide: SupplierField.Transform = side == .min ? .max : .min
        return [(SupplierField.parameterKey(parameter.name, side), column)] + (sibling.map { [(SupplierField.parameterKey(parameter.name, otherSide), $0)] } ?? [])
    }
    /// The unit check (3.1): a sample fits a quantity header only when it parses in the header's unit; any sample fits another column. No sample (a field) never fits.
    static func accepts(_ sample: String?, _ header: ColumnHeader?) -> Bool {
        guard let header, let unit = header.unit else { return true }
        guard let sample, case .success = Quantity.parse(supplier: sample, unit: unit, condition: header.conditionUnit) else { return false }
        return true
    }
    /// "Same" (3.2): equal texts, or under Swiftium equal quantities in a quantity column (a cell `6800p` and a written `6.8n`), or, any convention, the same
    /// engineering value (`sameValue`). The one comparison of the enrichment rows, the sync cells and `CatalogDraft.fill`.
    static func same(_ current: String?, _ proposed: String, column: String?, _ convention: NamingConvention) -> Bool {
        guard let current else { return false }
        return current == proposed || quantityHeader(column, convention).map { Quantity.equal(current, proposed, header: $0) } == true
            || sameValue(current, proposed, column: column)
    }
    /// The same engineering value: a range proposed for a column whose name carries one bound (`Temp Min`, `…, °C (min)`) compares that side (`-40` and
    /// `-40°C ~ 85°C (TA)`); then both sides are a number with an optional SI prefix and unit, equal in value, the units equal when both have one
    /// (`-40` = `-40°C`, `1.2V` = `1200 mV`; `5V` and `5A` differ). Anything else is not the same.
    /// ponytail: one number per side and a fixed prefix set; a unit spelt two ways (`Ohm`, `Ω`) differs until an owner's data needs aliases.
    static func sameValue(_ current: String, _ proposed: String, column: String?) -> Bool {
        var proposed = proposed
        if let column, SupplierField.transformed(current, .min) == nil {
            let names = tokens(column)
            if names.contains("min") != names.contains("max"), let side = SupplierField.transformed(proposed, names.contains("min") ? .min : .max) { proposed = side }
        }
        // Two bare numbers are compared as text (`0603` is not `603`): only a prefix or a unit on one side makes it an engineering value.
        guard let a = engineering(current), let b = engineering(proposed), a.marked || b.marked else { return false }
        return abs(a.value - b.value) <= 1e-9 * max(abs(a.value), abs(b.value), 1e-30) && (a.unit.isEmpty || b.unit.isEmpty || a.unit == b.unit)
    }
    /// `-40°C` gives (-40, "c"), `4.7 kΩ` (4700, "ω"), `100mA` (0.1, "a"), `10k` (10000, ""); `marked` when a prefix or unit follows the number; nil for
    /// anything that is not one number with an optional prefix and unit.
    static func engineering(_ text: String) -> (value: Double, unit: String, marked: Bool)? {
        guard let match = text.firstMatch(of: /^\s*([-+]?\d+(?:\.\d+)?)\s*([pnuµμmkMG]?)\s*(°?[A-Za-zΩ]*)\s*$/), let number = Double(match.1) else { return nil }
        let scale: [Substring: Double] = ["p": 1e-12, "n": 1e-9, "u": 1e-6, "µ": 1e-6, "μ": 1e-6, "m": 1e-3, "k": 1e3, "M": 1e6, "G": 1e9, "": 1]
        return (number * (scale[match.2] ?? 1), match.3.replacingOccurrences(of: "°", with: "").lowercased(), !match.2.isEmpty || !match.3.isEmpty)
    }
    /// Suggested mappings (3.1, 3.3), key to column, each column once: only keys with no saved override ("" is a remembered no) and columns no saved or bound
    /// mapping uses. Fields by alias in `allCases` order (a column's name or DbLib label with the alias's tokens). `parameters` (the part's names): whole on equal
    /// tokens; a column carrying `min` or `max` goes whole to exactly one parameter carrying the same bound and containing the column's tokens (Mouser's
    /// `Minimum Operating Temperature` into `Temp Min`), else `min:`/`max:` of exactly one parameter without a bound containing the rest of the tokens (DigiKey's
    /// `Operating Temperature` range into `Temp Min` and `_Temp_Max`). A tie proposes nothing: these are suggestions. A follower (Lifecycle Checked, Supplier) is
    /// suggested only beside its suggested leader, whose tick confirms the pair: a suggestion never ticked is not written or saved, and a follower has no tick.
    /// `extra` (Q11, the on-device model's proposals by key) comes after the rules under the same openness: never over a saved key, a refusal, a rule
    /// proposal or a taken column, a parameter only among `parameters`.
    /// Under Swiftium (naming plan 3.1) a quantity, bound or dual column matches by its header's tokens (`headerTokens`) against the parameters' Swiftium
    /// tokens (`parameterSideTokens`); an unbounded one also takes the one parameter whose only extra token is max, typ or nom when none is equal (a tie
    /// proposes nothing); and a parameter (rule or model) goes to such a column only when its sample (`samples`, by name) parses in the column's unit.
    /// The model's field proposals never go to one (a field is text). Free, fixed and other columns keep the None rule.
    func proposed(parameters: [String], samples: [String: String] = [:], moreSamples: [String: [String]] = [:], counts: [String: Int] = [:], extra: [String: String] = [:]) -> [String: String] {
        let used = Set(resolved.values).union(parameterColumns.values)
        var free = targets.filter { !used.contains($0) }
        let headers = Dictionary(uniqueKeysWithValues: free.compactMap { column in Self.quantityHeader(column, convention).map { (column, $0) } })
        func columnTokens(_ column: String, _ name: String) -> Set<String> { headers[column] != nil ? Self.headerTokens(name) ?? Self.tokens(name) : Self.tokens(name) }
        let names = Dictionary(uniqueKeysWithValues: free.map { column in (column, [columnTokens(column, column)] + (labels[column].map { [columnTokens(column, $0)] } ?? [])) })
        var result: [String: String] = [:]
        func take(_ key: String, _ column: String) { result[key] = column; free.removeAll { $0 == column } }
        func exact(_ tokens: Set<String>, quantity: Bool = true) -> String? { tokens.isEmpty ? nil : free.first { (quantity || headers[$0] == nil) && names[$0]!.contains(tokens) } }
        for field in SupplierField.allCases where overrides[field.rawValue] == nil && column(field) == nil {
            if let leader = field.leader, result[leader.rawValue] == nil { continue }
            if let match = field.aliases.lazy.compactMap({ exact(Self.tokens($0)) }).first { take(field.rawValue, match) }
        }
        let parameters = Array(Set(parameters)).sorted(), noneTokens = Dictionary(uniqueKeysWithValues: parameters.map { ($0, Self.tokens($0)) })
        let swiftiumTokens = headers.isEmpty ? noneTokens : Dictionary(uniqueKeysWithValues: parameters.map { ($0, Self.parameterSideTokens($0)) })
        func parameterTokens(_ name: String, _ column: String) -> Set<String> { (headers[column] != nil ? swiftiumTokens : noneTokens)[name]! }
        // DF-873: every sample held for the parameter must fit the unit (`moreSamples`: the other parts' values), not only the first.
        func fits(_ name: String?, _ column: String) -> Bool {
            Self.accepts(name.flatMap { samples[$0] }, headers[column]) && (name.flatMap { moreSamples[$0] } ?? []).allSatisfy { Self.accepts($0, headers[column]) }
        }
        // DF-712: among candidates for one column, only the names carried by the most parts stay (`counts`); a tie of those still proposes nothing.
        func top(_ names: [String]) -> [String] { let most = names.map { counts[$0] ?? 0 }.max(); return names.filter { counts[$0] ?? 0 == most } }
        func open(_ key: String) -> Bool { overrides[key] == nil && result[key] == nil }
        for name in parameters where open(SupplierField.parameterKey(name)) {
            if let match = exact(noneTokens[name]!, quantity: false) { take(SupplierField.parameterKey(name), match) }
        }
        func bounded(_ tokens: Set<String>) -> Bool { tokens.contains("min") != tokens.contains("max") }
        for column in free where headers[column] != nil && !names[column]!.contains(where: bounded) {
            let candidates = parameters.filter { open(SupplierField.parameterKey($0)) && fits($0, column) }
            let equal = top(candidates.filter { names[column]!.contains(parameterTokens($0, column)) })
            let near = top(candidates.filter { name in
                let t = parameterTokens(name, column)
                return names[column]!.contains { $0.isSubset(of: t) && t != $0 && t.subtracting($0).isSubset(of: ["max", "typ", "nom"]) }
            })
            // A column that names Typ or Nom takes the parameter written with that bound word (dropped from the parameter's tokens), over an equal one.
            let named = candidates.filter { name in ["typ", "nom"].contains { word in name.range(of: "(\(word))", options: .caseInsensitive) != nil && names[column]!.contains(parameterTokens(name, column).union([word])) } }
            if named.count == 1 { take(SupplierField.parameterKey(named[0]), column); continue }
            if let one = equal.count == 1 ? equal.first : equal.isEmpty && near.count == 1 ? near.first : nil { take(SupplierField.parameterKey(one), column) }
        }
        for column in free {
            for tokens in names[column]! {
                let bound: SupplierField.Transform? = tokens.contains("min") == tokens.contains("max") ? nil : tokens.contains("min") ? .min : .max
                guard let bound, !tokens.subtracting([bound.rawValue]).isEmpty else { continue }
                let wholes = top(parameters.filter { tokens.isSubset(of: parameterTokens($0, column)) && open(SupplierField.parameterKey($0)) && fits($0, column) })
                if wholes.count == 1 { take(SupplierField.parameterKey(wholes[0]), column); break }
                let rest = tokens.subtracting([bound.rawValue])
                let splits = top(parameters.filter { name in
                    let t = parameterTokens(name, column)
                    return rest.isSubset(of: t) && !t.contains("min") && !t.contains("max") && open(SupplierField.parameterKey(name, bound)) && fits(name, column)
                })
                if splits.count == 1 { take(SupplierField.parameterKey(splits[0], bound), column); break }
            }
        }
        let extra = extra.flatMap { Self.boundSplit($0.key, $0.value, sample: SupplierField.parameterName($0.key).flatMap { samples[$0] }, columns: targets, convention) }
        for (key, column) in extra.sorted(by: { SupplierField.keyOrder($0.key, $1.key) }) where free.contains(column) {
            if let field = SupplierField(rawValue: key) {
                guard overrides[key] == nil, self.column(field) == nil, result[key] == nil, field.leader.map({ result[$0.rawValue] != nil }) ?? true, fits(nil, column) else { continue }
            } else {
                guard let name = SupplierField.parameterName(key), parameters.contains(name), open(key), fits(name, column) else { continue }
            }
            take(key, column)
        }
        return result
    }
}

/// Q11 (owner 2026-11-11): an on-device model's mapping proposals, injected by the app (`CatalogViewModel.supplierSuggester`; nil on a platform without one,
/// the Windows shell included, so the name rule stands alone): the supplier's field titles and parameter names with one sample value each and the table's
/// writable columns in, proposals by name to column out. The caller validates them like the name rule's (`SupplierFieldColumns.proposed(parameters:extra:)`,
/// `SupplierFieldStep.suggest`): a saved key, a refusal, a rule proposal or a taken column is never overridden; they show as Suggested, unticked, saved only when confirmed.
/// **Nil = the model did not run** (unavailable, toggle off, refusal), as `SupplierValueChecker`: when every answer is nil the band says "rules only".
public typealias SupplierSuggester = @Sendable (_ fields: [(name: String, sample: String)], _ columns: [String]) async -> [String: String]?

/// Component AI (D4): the on-device model's opinion on values the rules call different (`SupplierValueCheck`), injected by the app like `SupplierSuggester`
/// (`CatalogViewModel.supplierValueChecker`; nil where the platform has none). In: per row id the database column, its value (nil when none or when the rows
/// are the suppliers' own) and each supplier's value. Out: per row id "same fact written differently" (true) or "different" (false) with a short reason (also
/// when a value looks implausible for its column); **nil = the model did not run** (unavailable, toggle off, refusal): the caller says "Compared by rules only.".
/// It only informs: nothing is written, ticked or picked from it.
public typealias SupplierValueChecker = @Sendable (_ rows: [(id: String, column: String, database: String?, values: [(supplier: String, value: String)])]) async -> [String: (same: Bool, reason: String)]?

/// Altium's `Supplier n` / `Supplier Part Number n` column pairs (3.4, owner Q9).
public enum SupplierPair {
    /// The pairs of a table in order of n (a digit token, or none): a column whose DbLib label (else name) has the tokens {supplier, n} and one with {supplier, part, number, n}.
    static func pairs(_ columns: [String], labels: [String: String]) -> [(supplier: String, number: String)] {
        var suppliers: [String: String] = [:], numbers: [String: String] = [:]
        for column in columns {
            let tokens = SupplierFieldColumns.tokens(labels[column] ?? column), digits = tokens.filter { $0.allSatisfy(\.isNumber) }
            guard digits.count <= 1 else { continue }
            let n = digits.first ?? "", words = tokens.subtracting(digits)
            if words == ["supplier"] { suppliers[n] = suppliers[n] ?? column } else if words == ["supplier", "part", "number"] { numbers[n] = numbers[n] ?? column }
        }
        return suppliers.keys.sorted { ($0.count, $0) < ($1.count, $1) }.compactMap { n in numbers[n].map { (suppliers[n]!, $0) } }
    }
    /// Where a part of `provider` goes when `supplier` and `number` are the two columns of one pair: the pair whose Supplier cell already names the provider
    /// (`names`), else the first pair with both cells empty, else the mapped pair itself. Nil when the mapped columns are not a pair (they stand).
    /// `current` reads a record's cell by column name.
    static func slot(supplier: String?, number: String?, in columns: [String], labels: [String: String], provider: SupplierProvider, current: (String) -> String?) -> (supplier: String, number: String)? {
        let pairs = pairs(columns, labels: labels)
        guard let supplier, let number, let mapped = pairs.first(where: { $0.supplier == supplier && $0.number == number }) else { return nil }
        func empty(_ column: String) -> Bool { current(column)?.isEmpty != false }
        return pairs.first { names(current($0.supplier), provider) } ?? pairs.first { empty($0.supplier) && empty($0.number) } ?? mapped
    }
    /// Whether a Supplier cell names the provider: `Digi-Key`, `DIGIKEY` and `Digi-Key Electronics` all name DigiKey. Such a cell is kept as spelt.
    /// ponytail: letters and digits compared by prefix; a table of distributor spellings if owners' data needs more.
    static func names(_ text: String?, _ provider: SupplierProvider) -> Bool {
        func flat(_ text: String) -> String { String(text.folding(options: .diacriticInsensitive, locale: nil).lowercased().filter { $0.isLetter || $0.isNumber }) }
        return text.map { flat($0).hasPrefix(flat(provider.title)) } ?? false
    }

    // Link operations on one record (component detail plan Q1, Q5): pure; each change is one transaction and one undo step.

    /// A link change: `addColumns` first, alone in one `apply` (a history barrier; empty when a pair was free), then `edit`, which is built for the
    /// table as it is after them (new columns append, NULL in every row). `edit` is nil when nothing changes.
    public struct LinkChange: Sendable {
        public let addColumns: [CatalogEdit]
        public let edit: CatalogEdit?
    }
    /// The record's links: its pairs with a non-empty cell, in slot order (a gap skipped). `remove` and `move` index into this list.
    public static func links(_ record: CatalogRecord, table: CatalogTable, labels: [String: String]) -> [(supplier: String, number: String)] {
        func text(_ cell: CatalogCell) -> String { cell == .null ? "" : cell.text ?? cell.display }
        return used(record, slots(record, table, labels)).map { (text($0.supplier), text($0.number)) }
    }
    /// The first pair whose two cells are empty, by index into the table's pairs; nil when none is.
    public static func freeSlot(_ record: CatalogRecord, table: CatalogTable, labels: [String: String]) -> Int? {
        slots(record, table, labels).firstIndex { empty(record.cells[$0.supplier]) && empty(record.cells[$0.number]) }
    }
    /// Fills the first free pair; with none free, adds the next pair's two columns (`newPairColumns`) and fills those.
    public static func add(supplier: String, number: String, to record: CatalogRecord, table: CatalogTable, labels: [String: String]) -> LinkChange {
        guard record.cells.count == table.columns.count, !supplier.isEmpty || !number.isEmpty else { return LinkChange(addColumns: [], edit: nil) }
        var prior = record.cells, added: [CatalogEdit] = [], slot: (supplier: Int, number: Int)
        if let free = freeSlot(record, table: table, labels: labels) { slot = slots(record, table, labels)[free] } else {
            let names = newPairColumns(table.columns.map(\.name), labels: labels)
            added = [names.supplier, names.number].map { .addColumn(schema: table.schema, table: table.name, name: $0) }
            prior += [.null, .null]; slot = (prior.count - 2, prior.count - 1)
        }
        var cells = prior
        cells[slot.supplier] = .text(supplier); cells[slot.number] = .text(number)
        return LinkChange(addColumns: added, edit: .edit(key: record.key, prior: prior, cells: cells))
    }
    /// Removes link `index`: the later links move up and the last used pair is cleared. Nil when `index` is out of range.
    public static func remove(at index: Int, from record: CatalogRecord, table: CatalogTable, labels: [String: String]) -> CatalogEdit? {
        rewrite(record, table, labels) { links in
            guard links.indices.contains(index) else { return false }
            links.remove(at: index); return true
        }
    }
    /// Moves link `from` so it ends at index `to` (move up: `to: from - 1`); the pairs are rewritten without gaps. Nil when nothing changes.
    public static func move(from: Int, to: Int, in record: CatalogRecord, table: CatalogTable, labels: [String: String]) -> CatalogEdit? {
        rewrite(record, table, labels) { links in
            guard links.indices.contains(from), links.indices.contains(to) else { return false }
            links.insert(links.remove(at: from), at: to); return true
        }
    }
    /// The two column names of the next pair: n is one past the highest numbered pair (1 with none), spelt like the last pair's own column names when
    /// they carry its n (else `Supplier n` / `Supplier Part Number n`; a new column has no DbLib label), and never a name the table has.
    static func newPairColumns(_ columns: [String], labels: [String: String]) -> (supplier: String, number: String) {
        let pairs = pairs(columns, labels: labels), taken = Set(columns.map { $0.lowercased() })
        func n(_ column: String) -> Int? { SupplierFieldColumns.tokens(labels[column] ?? column).compactMap { Int($0) }.first }
        func spelt(_ column: String, _ old: Int?, _ new: Int) -> String? {
            guard let old, let digits = column.ranges(of: /[0-9]+/).last, Int(column[digits]) == old else { return nil }
            return column.replacingCharacters(in: digits, with: String(new))
        }
        var next = pairs.compactMap { n($0.supplier) }.max() ?? 0
        while true {
            next += 1
            var names = (supplier: "Supplier \(next)", number: "Supplier Part Number \(next)")
            if let last = pairs.last, let supplier = spelt(last.supplier, n(last.supplier), next), let number = spelt(last.number, n(last.supplier), next),
               Self.pairs([supplier, number], labels: [:]).count == 1 { names = (supplier, number) }
            if !taken.contains(names.supplier.lowercased()), !taken.contains(names.number.lowercased()) { return names }
        }
    }
    /// The table's pairs by cell index; empty when the record does not fit the table.
    private static func slots(_ record: CatalogRecord, _ table: CatalogTable, _ labels: [String: String]) -> [(supplier: Int, number: Int)] {
        let names = table.columns.map(\.name)
        guard record.cells.count == names.count else { return [] }
        return pairs(names, labels: labels).compactMap { pair in names.firstIndex(of: pair.supplier).flatMap { s in names.firstIndex(of: pair.number).map { (s, $0) } } }
    }
    private static func empty(_ cell: CatalogCell) -> Bool { cell == .null || cell == .text("") }
    private static func used(_ record: CatalogRecord, _ slots: [(supplier: Int, number: Int)]) -> [(supplier: CatalogCell, number: CatalogCell)] {
        slots.map { (record.cells[$0.supplier], record.cells[$0.number]) }.filter { !empty($0.supplier) || !empty($0.number) }
    }
    /// Writes `change`'s links back into the pairs in order; the pairs after them are cleared (NULL, or '' in a NOT NULL column). One whole-row edit.
    private static func rewrite(_ record: CatalogRecord, _ table: CatalogTable, _ labels: [String: String],
                                _ change: (inout [(supplier: CatalogCell, number: CatalogCell)]) -> Bool) -> CatalogEdit? {
        let slots = slots(record, table, labels)
        var links = used(record, slots), cells = record.cells
        guard change(&links) else { return nil }
        for (index, slot) in slots.enumerated() {
            let link = links.indices.contains(index) ? links[index] : nil
            for (column, value) in [(slot.supplier, link?.supplier), (slot.number, link?.number)] {
                if let value { cells[column] = value } else if !empty(cells[column]) { cells[column] = table.columns[column].nullable ? .null : .text("") }
            }
        }
        return cells == record.cells ? nil : .edit(key: record.key, prior: record.cells, cells: cells)
    }
}

/// The mapping step's state (a value: Cancel drops it). `selections` is what the view edits, one column per field, absent for Don't map.
public struct SupplierFieldStep: Identifiable {
    public struct Target: Identifiable, Equatable {
        public let column, title: String
        public var id: String { column }
    }
    /// A parameter of the picked part (or sample, or a saved key) under one transform; its override key is `key`.
    public struct ParameterRow: Identifiable, Equatable {
        public let name: String
        public internal(set) var transform: SupplierField.Transform
        /// The part's text for the parameter; nil without a part.
        let raw: String?
        public var key: String { SupplierField.parameterKey(name, transform) }
        public var id: String { key }
        /// What the transform makes of the part's text; nil without a part, or when it is not a range or has no number.
        public var value: String? { raw.flatMap { SupplierField.transformed($0, transform) } }
    }
    public struct Row: Identifiable, Equatable {
        public let field: SupplierField
        /// The picked part's (or sample's) value; nil without one.
        public let value: String?
        public var id: SupplierField { field }
    }
    public let id = UUID()
    /// The picked part Confirm fills the draft with; nil when opened from Map Fields...
    public let part: SupplierPart?
    /// A part that only supplies rows and values (Map Fields... from the lookup's results or the sync); never fills.
    public let sample: SupplierPart?
    public let targets: [Target]
    public let rows: [Row]
    public var selections: [SupplierField: String] = [:]
    /// Every saved parameter key (stale ones too, unmapped), every suggested one and a whole row per parameter of the part or sample, by name then transform.
    public private(set) var parameterRows: [ParameterRow]
    /// One column per parameter override key (name with transform), absent for Don't map.
    public var parameterSelections: [String: String] = [:]
    /// Keys whose selection is a suggestion (`SupplierFieldColumns.proposed`), shown as such; Save confirms the ones still selected.
    public private(set) var proposed: Set<String> = []
    private var openedParameters: [String: String] = [:]
    private var opened: [SupplierField: String] = [:]
    private let columns: SupplierFieldColumns
    /// The library's effective naming convention and the notation it writes (naming plan 3): the enrichment's values follow them.
    public var convention: NamingConvention { columns.convention }
    public let style: QuantityStyle
    /// The Lifecycle Checked stamp of `today` (`CatalogDraft.checkedDay`).
    public let day: String

    public init(table: CatalogTable, mappings: [CatalogDraftMapping], overrides: [String: String], part: SupplierPart? = nil, sample: SupplierPart? = nil, today: Date = Date(),
                convention: NamingConvention = .none, style: QuantityStyle = .init(), allowKey: Bool = false) {
        self.part = part; self.sample = sample; self.style = style
        let columns = SupplierFieldColumns(columns: table.columns, mappings: mappings, overrides: overrides, convention: convention, allowKey: allowKey)
        self.columns = columns
        targets = SupplierFieldColumns.targets(table.columns, mappings, allowKey: allowKey).map { Target(column: $0, title: CatalogDraft.title($0, mappings)) }
        let day = CatalogDraft.checkedDay(today), listed = part ?? sample
        self.day = day
        rows = SupplierField.allCases.map { field in Row(field: field, value: listed.flatMap { field.value(in: $0, day: day) }) }
        let names = listed.map { part in part.parameters.keys.filter { SupplierField.parameterValue($0, in: part) != nil } } ?? []
        let suggestions = columns.proposed(parameters: Array(names), samples: listed.map { part in part.parameters.filter { !$0.value.isEmpty } } ?? [:])
        for field in SupplierField.allCases {
            if let column = columns.column(field) { selections[field] = column }
            else if let column = suggestions[field.rawValue] { selections[field] = column; proposed.insert(field.rawValue) }
        }
        parameterSelections = columns.parameterColumns
        for (key, column) in suggestions where SupplierField.parameter(key) != nil { parameterSelections[key] = column; proposed.insert(key) }
        let keys = Set(overrides.keys.filter { SupplierField.parameter($0) != nil }).union(parameterSelections.keys).union(names.map { SupplierField.parameterKey($0) })
        parameterRows = keys.compactMap { key in
            SupplierField.parameter(key).map { parameter in ParameterRow(name: parameter.name, transform: parameter.transform, raw: listed.flatMap { SupplierField.parameterValue(parameter.name, in: $0) }) }
        }.sorted { SupplierField.keyOrder($0.key, $1.key) }
        openedParameters = parameterSelections
        opened = selections
    }
    /// The column the saved mapping resolves `field` to, without the suggestions.
    func savedColumn(_ field: SupplierField) -> String? { columns.column(field) }
    /// The titles of the columns two fields chose (the `CatalogDraft.sharedColumns` rule): Confirm is refused while there is one.
    public var conflicts: [String] {
        CatalogDraft.sharedColumns(Self.keyed(selections, parameterSelections)).map { column in targets.first { $0.column == column }?.title ?? column }.sorted()
    }
    /// Fields and parameters in one dictionary under their override keys, for the one sharing rule.
    static func keyed(_ fields: [SupplierField: String], _ parameters: [String: String]) -> [String: String] {
        Dictionary(fields.map { ($0.key.rawValue, $0.value) } + parameters.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
    }
    /// Changes a parameter row's transform: its selection moves to the new key (the old one becomes Don't map when it was saved); refused when that row exists.
    public mutating func setTransform(_ transform: SupplierField.Transform, forRow id: String) {
        guard let index = parameterRows.firstIndex(where: { $0.id == id }), parameterRows[index].transform != transform else { return }
        let old = parameterRows[index].key, new = SupplierField.parameterKey(parameterRows[index].name, transform)
        guard !parameterRows.contains(where: { $0.key == new }) else { return }
        parameterRows[index].transform = transform
        parameterSelections[new] = parameterSelections.removeValue(forKey: old)
        proposed.remove(old)
        parameterRows.sort { SupplierField.keyOrder($0.key, $1.key) }
    }
    /// Adds a row for `name` under the first transform it lacks (min, max, number, whole), or under `only` when it lacks that one, so a range can feed two columns.
    public mutating func addRow(for name: String, only: SupplierField.Transform? = nil) {
        guard let transform = Self.added.first(where: { transform in (only ?? transform) == transform && !parameterRows.contains { $0.name == name && $0.transform == transform } }) else { return }
        let raw = parameterRows.first { $0.name == name }?.raw
        parameterRows.append(ParameterRow(name: name, transform: transform, raw: raw))
        parameterRows.sort { SupplierField.keyOrder($0.key, $1.key) }
    }
    public func canAddRow(for name: String) -> Bool { parameterRows.filter { $0.name == name }.count < SupplierField.Transform.allCases.count }
    private static let added: [SupplierField.Transform] = [.min, .max, .number, .minNumber, .maxNumber, .whole]
    /// Q11: what the on-device model is asked with (`SupplierSuggester`): the part's or sample's fields and parameters with their values, and the writable columns; nil without one.
    public var suggestionInput: (fields: [(name: String, sample: String)], columns: [String])? {
        (part ?? sample).map { (SupplierField.suggestionFields($0), targets.map(\.column)) }
    }
    /// Q11: the model's proposals (by name), applied like the name rule's after them and marked `proposed`, so Save or a tick confirms them: only a row with
    /// no column that is neither saved nor refused ("", also one the user made while waiting: `opened` keeps it), only a free writable column, a parameter row that exists, a follower beside its suggested leader only.
    /// Under Swiftium the unit check of the name rule applies (`SupplierFieldColumns.accepts`): a quantity column takes only a parameter whose value parses in its unit, never a field.
    public mutating func suggest(_ proposals: [String: String]) {
        var used = Set(selections.values).union(parameterSelections.values)
        let pairs = proposals.flatMap { name, column in
            let key = SupplierField.key(named: name)
            return SupplierFieldColumns.boundSplit(key, column, sample: parameterRows.first { $0.key == key }?.raw, columns: targets.map(\.column), convention)
        }
        for (key, column) in pairs.sorted(by: { SupplierField.keyOrder($0.key, $1.key) }) {
            let header = SupplierFieldColumns.quantityHeader(column, convention)
            guard targets.contains(where: { $0.column == column }), !used.contains(column), columns.overrides[key] == nil else { continue }
            if let field = SupplierField(rawValue: key) {
                guard selections[field] == nil, opened[field] == nil, field.leader.map({ proposed.contains($0.rawValue) && selections[$0] != nil }) ?? true, header == nil else { continue }
                selections[field] = column; opened[field] = column
            } else {
                // A bound split (`boundSplit`) may name a min/max row the step does not show yet: added beside the whole row.
                guard let parameter = SupplierField.parameter(key), parameterSelections[key] == nil, openedParameters[key] == nil,
                      let row = parameterRows.first(where: { $0.name == parameter.name }), SupplierFieldColumns.accepts(row.raw, header) else { continue }
                if !parameterRows.contains(where: { $0.key == key }) {
                    guard parameter.transform != .whole else { continue }
                    addRow(for: parameter.name, only: parameter.transform)
                }
                parameterSelections[key] = column; openedParameters[key] = column
            }
            proposed.insert(key); used.insert(column)
        }
    }
    /// A suggestion the user took as a choice (chosen in a dropdown or ticked) is no longer a suggestion.
    mutating func confirm(_ key: String) { proposed.remove(key) }
    /// Drops a suggestion as never shown: the saved column stands and Save leaves no key for it.
    mutating func drop(_ key: String) {
        guard proposed.remove(key) != nil else { return }
        if let field = SupplierField(rawValue: key) { selections[field] = columns.column(field); opened[field] = selections[field] }
        else { parameterSelections[key] = columns.column(key: key); openedParameters[key] = parameterSelections[key] }
    }
    /// This step with the suggestions outside `confirmed` dropped: what the enrich panel's Apply saves (D4: a suggestion never ticked is not saved).
    public func confirming(_ confirmed: Set<String>) -> SupplierFieldStep {
        var next = self
        for key in proposed where !confirmed.contains(key) { next.drop(key) }
        return next
    }
    /// What Save stores. A column equal to the name match stores nothing, so the DbLib mapping stays the authority. A column shown (saved, bound or suggested)
    /// and cleared by the user is saved as Don't map (""), so a refused suggestion never returns; a row shown with no column and left alone has no key
    /// (never an implicit Don't map). A suggestion still selected is confirmed.
    public var overrides: [String: String] {
        var next = columns.overrides
        for row in rows {
            let key = row.field.rawValue
            if let column = selections[row.field] { next[key] = column == columns.base[row.field] ? nil : column }
            else if opened[row.field] != nil { next[key] = "" }
        }
        // A row whose transform moved away leaves its old key opened without a row: Don't map.
        for key in Set(parameterRows.map(\.key)).union(openedParameters.keys) {
            if let column = parameterSelections[key] { next[key] = column }
            else if openedParameters[key] != nil { next[key] = "" }
        }
        return next
    }
    /// What the registry merges instead of replacing the mapping (a second view of the library may have saved other fields): `set` the keys
    /// this step changed against the mapping it opened with (nil removes). `undecided` stays empty: the step implies no decision for an untouched row.
    public var changes: (set: [String: String?], undecided: Set<String>) {
        let next = overrides
        var set: [String: String?] = [:]
        for key in Set(next.keys).union(columns.overrides.keys) where next[key] != columns.overrides[key] { set[key] = next[key] }
        return (set, [])
    }
}
