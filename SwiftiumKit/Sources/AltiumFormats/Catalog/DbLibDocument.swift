import Foundation
import SwiftiumModel

/// Reads metadata only. Credentials stay out of this sanitized metadata. The separate live connection reader uses SQL Server settings in memory; custom SQL is never executed.
public enum DbLibReader {
    public static func read(_ url: URL) throws -> DbLibDefinition {
        try Task.checkCancellation()
        guard url.isFileURL else { throw LibrarySettingsError.invalid("a local DbLib file is required") }
        let values = try url.standardizedFileURL.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        let limit = 8 * 1024 * 1024
        guard values.isRegularFile == true, let size = values.fileSize, size <= limit else { throw LibrarySettingsError.invalid("DbLib file size") }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw LibrarySettingsError.invalid("DbLib file size") }
        return try read(data: data)
    }
    public static func read(data: Data) throws -> DbLibDefinition {
        try Task.checkCancellation()
        guard data.count <= 8 * 1024 * 1024 else { throw LibrarySettingsError.invalid("DbLib file size") }
        let bytes = data.starts(with: [0xef, 0xbb, 0xbf]) ? Data(data.dropFirst(3)) : data
        guard let text = String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .windowsCP1252),
              !text.replacingOccurrences(of: "\r\n", with: "\n").contains("\r"),
              !text.unicodeScalars.contains(where: { [0x0b, 0x0c, 0x85, 0x2028, 0x2029].contains($0.value) }) else {
            throw LibrarySettingsError.invalid("unsupported DbLib line separators")
        }
        let parsed = try ProjectDocument.sections(of: data, utf8First: true)
        guard parsed.problems.isEmpty,
              parsed.sections.contains(where: { $0.name.caseInsensitiveCompare("OutputDatabaseLinkFile") == .orderedSame }),
              parsed.sections.contains(where: { $0.name.caseInsensitiveCompare("DatabaseLinks") == .orderedSame }) else {
            throw LibrarySettingsError.invalid("DbLib sections are missing or malformed")
        }
        return try definition(parsed.sections.map { ($0.name, $0.entries.map { [$0.key, $0.value] }) })
    }

    /// The snapshot metadata key holding the mapping a mapping save replaced, present only while that save is unfinished (`CatalogSession.saveMapping`).
    public static let previousMappingKey = "dblib_previous"
    /// The definition a snapshot's embedded mapping reads as, comparable with `read`.
    public static func embeddedDefinition(_ dblib: CatalogDbLib) throws -> DbLibDefinition {
        try definition(dblib.sections.map { ($0.name, $0.options) })
    }
    /// Refuses a mapping `next` adds or moves onto a column the snapshot does not have (rows already naming one stay as they were: diagnostics, not a new mistake).
    public static func validateChangedColumns(_ next: DbLibDefinition, from previous: DbLibDefinition, catalog: ComponentCatalog) throws {
        func target(_ map: DbLibDefinition.Section) -> [String?] { [map.value("tablenameonly"), map.value("fieldnameonly")] }
        let known = Set(previous.mappings.map(target))
        for map in next.mappings where !known.contains(target(map)) {
            let name = map.value("tablenameonly") ?? ""
            guard let table = catalog.tables.first(where: { $0.name == name }),
                  ComponentCatalog.validFieldMap(pairs: map.options, table: name, columns: table.columns.map(\.name)) != nil else {
                throw LibrarySettingsError.invalid("\(map.name) names a field absent from the SQLite table \(name)")
            }
        }
    }
    public static func validate(_ definition: DbLibDefinition, catalog: ComponentCatalog) throws {
        guard definition == (try embeddedDefinition(catalog.dblib)) else {
            if catalog.metadata[previousMappingKey] != nil {
                throw LibrarySettingsError.invalid("A mapping save was interrupted: this DbLib and its SQLite snapshot differ. Open the DbLib in Swiftium to repair it.")
            }
            throw LibrarySettingsError.invalid("DbLib tables or field mappings differ from the SQLite snapshot. Choose its matching catalog.")
        }
        for table in definition.tables {
            let schema = table.value("schemaname") ?? ""
            guard let name = table.value("tablename"), catalog.tables.contains(where: { $0.name == name && (schema.isEmpty || schema == $0.schema) }) else {
                throw LibrarySettingsError.invalid("DbLib names a table absent from the SQLite snapshot")
            }
        }
    }

    private static func definition(_ sections: [(String, [[String]])]) throws -> DbLibDefinition {
        let tableKeys = Set(["tablename", "schemaname", "enabled", "userwhere", "userwheretext"])
        let mapKeys = Set(["fieldname", "tablenameonly", "fieldnameonly", "fieldtype", "parametername", "visibleonadd", "addmode", "removemode", "updatemode"])
        let globalKeys = Set(["addmode", "removemode", "updatemode", "librarysearchpath", "searchsubdirectories", "schemaname", "usetableschemaname"])
        let secret = try NSRegularExpression(pattern: #"(?i)\b(connection\s*string|password|passwd|pwd|uid|user|username|user\s*id|user\s*name|login|loginname|pass)\s*="#)
        func safe(_ pairs: [[String]], keys: Set<String>, mapping: Bool = false) throws -> [[String]] {
            try pairs.compactMap { pair in
                guard pair.count == 2 else { throw LibrarySettingsError.invalid("malformed DbLib options") }
                let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
                guard keys.contains(key) else { return nil }
                let value = mapping ? pair[1] : pair[1].trimmingCharacters(in: .whitespaces)
                if key == "userwheretext" {
                    return [key, value]
                }
                guard secret.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil else {
                    throw LibrarySettingsError.invalid("credential-like assignment in DbLib metadata")
                }
                return [mapping ? pair[0].lowercased() : key, value]
            }
        }
        var tables: [DbLibDefinition.Section] = [], maps: [DbLibDefinition.Section] = [], defaults: [[String]] = []
        guard sections.count <= 10000 else { throw LibrarySettingsError.invalid("too many DbLib sections") }
        for (name, pairs) in sections {
            try Task.checkCancellation()
            let name = name.trimmingCharacters(in: .whitespaces).lowercased()
            if name == "databaselinks" { defaults += try safe(pairs, keys: globalKeys) }
            else if name.hasPrefix("table") {
                tables.append(.init(name: name, options: try safe(pairs, keys: tableKeys)))
            } else if name.hasPrefix("fieldmap") {
                for options in pairs where options.count == 2 && options[0].trimmingCharacters(in: .whitespaces).lowercased() == "options" {
                    let fields = options[1].trimmingCharacters(in: .whitespaces).split(separator: "|", omittingEmptySubsequences: true).map { pair -> [String] in
                        guard let equal = pair.firstIndex(of: "=") else { return [String(pair)] }
                        return [String(pair[..<equal]), String(pair[pair.index(after: equal)...])]
                    }
                    maps.append(.init(name: name, options: try safe(fields, keys: mapKeys, mapping: true)))
                }
            }
        }
        return .init(tables: tables, mappings: maps, defaults: defaults)
    }
}
