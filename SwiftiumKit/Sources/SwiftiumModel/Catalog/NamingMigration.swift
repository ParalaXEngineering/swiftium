import Foundation

/// DF-1114, the smallest useful version: what moving a library from the None convention to Swiftium would change, computed from its headers and cell
/// values alone. Nothing is applied here (no SQL, no UI): the plan lists header renames, value conversions and what cannot be converted.
// ponytail: only `.other` headers whose first parsable value states a unit are proposed; a range column (two bound columns) is left.
// Applied by `CatalogSession.applyNaming` (SwiftiumSession).
public struct NamingMigration: Sendable, Equatable {
    public struct Rename: Sendable, Equatable {
        public let header, proposed: String
        public init(header: String, proposed: String) { self.header = header; self.proposed = proposed }
    }
    public struct Conversion: Sendable, Equatable {
        public let header: String, row: Int, old, new: String
        public init(header: String, row: Int, old: String, new: String) { self.header = header; self.row = row; self.old = old; self.new = new }
    }
    public struct Failure: Sendable, Equatable { public let header: String, row: Int, value: String, reason: String }
    public var renames: [Rename] = [], conversions: [Conversion] = [], cannotConvert: [Failure] = []
    public init() {}

    /// `values[i]` holds the cells of `headers[i]`, one per row (empty cells are skipped). Anything but Swiftium plans nothing.
    public static func plan(headers: [String], values: [[String]], convention: NamingConvention) -> NamingMigration {
        var plan = NamingMigration()
        guard convention == .swiftium else { return plan }
        for (index, header) in headers.enumerated() where index < values.count {
            guard case .other = ColumnHeader.parse(header) else { continue }
            let cells = values[index]
            guard let sample = cells.first(where: { Quantity.core($0, unit: nil, condition: nil, cell: false).isSuccess }),
                  let name = ColumnHeader.newColumnName(attribute: header, sample: sample, convention: .swiftium).first,
                  case let proposed = ColumnHeader.parse(name), let unit = proposed.unit, !name.hasSuffix(")") else { continue }
            plan.renames.append(Rename(header: header, proposed: name))
            for (row, cell) in cells.enumerated() where !cell.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                switch Quantity.parse(supplier: cell, unit: unit, condition: proposed.conditionUnit) {
                case let .success(quantity):
                    let text = Quantity.format(quantity, unit: unit, condition: proposed.conditionUnit)
                    if text != cell { plan.conversions.append(Conversion(header: header, row: row, old: cell, new: text)) }
                case let .failure(failure):
                    plan.cannotConvert.append(Failure(header: header, row: row, value: cell, reason: failure.description))
                }
            }
        }
        return plan
    }
}

private extension Result { var isSuccess: Bool { if case .success = self { true } else { false } } }
