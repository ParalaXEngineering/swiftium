import Foundation

/// The Swiftium value display (PF4): how the catalog viewers (Records, Place Part) show a row under the `ColumnHeader` grammar. Display only:
/// sort, filter and edits keep the raw columns and values. Pure and Foundation-only, like `NamingConvention.swift`.
public enum ValueDisplay {
    /// One shown cell: its header label, its text, and the header indices it reads (one, or a `(min)` and `(max)` pair).
    public struct Cell: Sendable, Hashable {
        public let label: String, text: String, columns: [Int]
    }

    /// A header as the user reads it: a quantity's name without its unit (the cells carry it), a lone bound with `(min)` or `(max)`, a `folded`
    /// bound (a pair shown as one) the bare name; leading and trailing `_` removed.
    public static func label(_ header: String, folded: Bool = false) -> String {
        let parsed = ColumnHeader.parse(header)
        let name = if case let .bound(name, _, side) = parsed, !folded { "\(name) (\(side.rawValue))" } else { parsed.name ?? header }
        return name.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    /// Each `(min)` header's index to its `(max)` partner of the same name and unit.
    public static func pairs(_ headers: [String]) -> [Int: Int] {
        let parsed = headers.map(ColumnHeader.parse)
        var result: [Int: Int] = [:], used: Set<Int> = []
        for (index, header) in parsed.enumerated() {
            guard case let .bound(name, unit, .min) = header,
                  let max = parsed.indices.first(where: { !used.contains($0) && parsed[$0] == .bound(name: name, unit: unit, side: .max) }) else { continue }
            result[index] = max; used.insert(max)
        }
        return result
    }

    /// A cell's text: one value with its header's unit (`16 V`, `4.7 KΩ`); a pair's values (min, max) as `min ~ max`, or `≥ min` / `≤ max` when
    /// one side is empty. A value that does not parse stays as it is.
    public static func text(_ values: [String], headers: [String]) -> String {
        guard values.count == 2, headers.count == 2 else { return values.first.map { Quantity.display(cell: $0, header: .parse(headers.first ?? "")) } ?? "" }
        let shown = zip(values, headers).map { value, header in
            value.trimmingCharacters(in: .whitespaces).isEmpty ? nil : Quantity.display(cell: value, header: .parse(header))
        }
        switch (shown[0], shown[1]) {
        case let (low?, high?): return low + " ~ " + high
        case let (low?, nil): return "≥ " + low
        case let (nil, high?): return "≤ " + high
        case (nil, nil): return ""
        }
    }

    /// A row as shown: each header alone, a `(min)` and `(max)` pair as one cell at the earlier one's place. `names` (default the headers) are
    /// what the labels clean, when the caller shows other names (a DbLib parameter) than the headers it parses units from.
    public static func cells(headers: [String], values: [String], names: [String]? = nil) -> [Cell] {
        let pairs = pairs(headers), byMax = Dictionary(uniqueKeysWithValues: pairs.map { ($1, $0) }), names = names ?? headers
        return headers.indices.compactMap { index in
            let group = pairs[index].map { [index, $0] } ?? byMax[index].map { [$0, index] } ?? [index]
            guard index == group.min() else { return nil }
            return Cell(label: label(names[group[0]], folded: group.count == 2),
                        text: text(group.map { values.indices.contains($0) ? values[$0] : "" }, headers: group.map { headers[$0] }), columns: group)
        }
    }
}
