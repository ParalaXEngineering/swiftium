import Foundation
import SwiftiumModel
import SwiftiumSQL

/// An integrated column Swiftium understands by meaning (plan D2). Structural refs stay where they are:
/// the key is `CatalogMappedValue.isKey`, symbol/footprint refs are `CatalogInspection.references`.
public enum CatalogRole: String, Codable, Sendable, CaseIterable {
    case manufacturer, manufacturerPartNumber, lifecycle, lifecycleChecked, datasheet, description, value
}
public struct CatalogRoleBinding: Codable, Equatable, Sendable {
    public let role: CatalogRole
    public let column, parameter: String
    /// This role's cell in a row of the bound table (pass rows of that table only).
    public func value(in row: CatalogInspection) -> CatalogCell? { row.mapped.first { $0.column == column }?.value }
}
public enum CatalogRoles {
    /// Parameter names per role, in priority order, compared case-insensitively without `[` `]`
    /// (so `[Description]` binds). The ` 1` forms are the first-choice names `BomQueries` also reads.
    public static let names: [CatalogRole: [String]] = [
        .manufacturer: ["Manufacturer", "Manufacturer 1"],
        .manufacturerPartNumber: ["Manufacturer Part Number", "Manufacturer Part Number 1", "MPN"],
        .lifecycle: ["Lifecycle"],
        // ISO dates `yyyy-MM-dd` stored as text.
        .lifecycleChecked: ["Lifecycle Checked"],
        .datasheet: ["Datasheet"],
        .description: ["Description"],
        .value: ["Value"],
    ]
    /// One table's mapping (any row's `CatalogInspection.mapped`) to its bound roles, in `CatalogRole` order;
    /// unbound roles are absent. An explicit DbLib mapping beats any implicit column; within each, earlier names win.
    public static func bindings(_ mapped: [CatalogMappedValue]) -> [CatalogRoleBinding] {
        CatalogRole.allCases.compactMap { role in
            for group in [mapped.filter { !$0.isImplicit }, mapped.filter(\.isImplicit)] {
                for name in names[role] ?? [] {
                    if let field = group.first(where: { $0.parameter.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).caseInsensitiveCompare(name) == .orderedSame }) {
                        return .init(role: role, column: field.column, parameter: field.parameter)
                    }
                }
            }
            return nil
        }
    }
}

extension CatalogRoles {
    /// The lifecycle columns (plan D2) one table's mapped parameter names (explicit and implicit, as `CatalogInspection.mapped`)
    /// still lack, by their first name, in role order. A role is bound when any parameter matches one of its names (`bindings`).
    public static func missingLifecycleColumns(parameters: [String]) -> [String] {
        let bound = Set(parameters.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased() })
        return [CatalogRole.lifecycle, .lifecycleChecked].compactMap { names[$0] }.filter { !$0.contains { bound.contains($0.lowercased()) } }.compactMap(\.first)
    }
    /// A new SQL Server column's type by name: Lifecycle `NVARCHAR(32)`, Lifecycle Checked `DATE` (the TDS client reads DATE as
    /// `yyyy-MM-dd` text), any other name `NVARCHAR(255)`; all NULL. `SQLServerCatalogBackend.addColumn` runs it.
    public static func sqlServerColumn(_ name: String) -> SQLNewColumn {
        func named(_ role: CatalogRole) -> Bool { names[role]?.contains { $0.caseInsensitiveCompare(name) == .orderedSame } == true }
        return SQLNewColumn(name, named(.lifecycleChecked) ? .date : named(.lifecycle) ? .nvarchar(32) : .nvarchar(255))
    }
    /// The statement shown when the login may not `ALTER` the table (`sqlServerColumn` types).
    public static func sqlServerAddColumns(schema: String? = nil, table: String, columns: [String]) throws -> String {
        guard !columns.isEmpty else { throw CatalogError.invalid("no column to add") }
        let fields = try columns.map { name in
            let type = switch sqlServerColumn(name).type { case .date: " DATE"; case let .nvarchar(length): " NVARCHAR(\(length))" }
            return try SQLQuery.quoteIdentifier(name) + type + " NULL"
        }
        // No schema: the connecting user's default schema resolves the table, as an unqualified query does.
        let qualified = try (schema.flatMap { $0.isEmpty ? nil : $0 }.map { try SQLQuery.quoteIdentifier($0) + "." } ?? "") + SQLQuery.quoteIdentifier(table)
        return "ALTER TABLE \(qualified) ADD " + fields.joined(separator: ", ") + ";"
    }
}

/// One distinct stored symbol/footprint reference (kind, path and item as written) and how many records use it
/// (`CatalogSession.referenceUses`; the records: `referenceRecords`).
public struct CatalogReferenceUse: Codable, Equatable, Sendable {
    public struct Record: Codable, Hashable, Sendable {
        public let id: CatalogRecordKey
        /// Natural key text ("" when NULL or without a single key mapping) and the bound Manufacturer Part Number.
        public let key: String
        public let mpn: String?
    }
    public let kind: CatalogLibraryReference.Kind
    public let path, item: String
    public let count: Int
}
