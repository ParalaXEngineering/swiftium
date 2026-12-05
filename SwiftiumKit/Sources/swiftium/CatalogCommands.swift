import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumBench
import Darwin

private let catalogOptions: Set<String> = ["--schema", "--table", "--row", "--query", "--mode", "--limit", "--root", "--offset", "--sort", "--direction", "--sort-mode", "--trust", "--key"]
func catalogCommand(_ verb: String, _ args: ArraySlice<String>) async throws {
    let a = parse(args, options: catalogOptions, flags: ["--allow-unencrypted"])
    let live = a.file.pathExtension.lowercased() == "dblib"
    if live, a.options["--key"] == nil, ["catalog-inspect", "catalog-resolve"].contains(verb) { throw CatalogError.invalid("\(verb) on a live DbLib needs --key: its row IDs last one session (use catalog-search --json)") }
    let session = live ? try await DatabaseLibrary.connect(a.file, options: databaseOptions(a.options, flags: a.flags)) : try await CatalogSession.open(a.file)
    let catalog = await session.definition()
    if verb == "catalog-tables" {
        let result = await session.summary()
        if a.json {
            var references: [CatalogReferenceOutput] = []
            for use in try await session.referenceUses() {
                references.append(.init(use: use, records: try await session.referenceRecords(kind: use.kind, path: use.path, item: use.item)))
            }
            print(try jsonLine(CatalogTablesOutput(summary: result, references: references)))
        }
        else { for (table, count) in zip(result.tables, result.counts) { print("\(table.schema).\(table.name)\t\(count)") } }
        return
    }
    if verb == "catalog-search" {
        guard let mode = CatalogSearchMode(rawValue: a.options["--mode"] ?? "binary"), let limit = Int(a.options["--limit"] ?? "200") else { throw CatalogError.invalid("search mode/limit") }
        guard let offset = Int(a.options["--offset"] ?? "0"), let direction = CatalogSort.Direction(rawValue: a.options["--direction"] ?? "ascending"),
              let sortMode = CatalogSearchMode(rawValue: a.options["--sort-mode"] ?? "binary") else { throw CatalogError.invalid("page/sort options") }
        let sort = a.options["--sort"].map { CatalogSort(column: $0, direction: direction, mode: sortMode) }
        let results = try await session.page(a.options["--query"] ?? "", schema: a.options["--schema"], table: a.options["--table"], mode: mode, sort: sort, offset: offset, limit: limit)
        if a.json {
            let roles = Dictionary(results.rows.map { ("\($0.record.key.schema).\($0.record.key.table)", CatalogRoles.bindings($0.mapped)) }) { first, _ in first }
            var resolutions: [[CatalogReferenceStatus]]?
            if let root = a.options["--root"] {
                var resolved = try await CatalogReferenceResolver(root: URL(filePath: root)).resolve(results.rows.flatMap(\.references))[...]
                resolutions = results.rows.map { row in
                    defer { resolved = resolved.dropFirst(row.references.count) }
                    return resolved.prefix(row.references.count).map { .init(kind: $0.reference.kind, index: $0.reference.index, status: $0.status, item: $0.itemName, diagnostics: $0.diagnostics) }
                }
            }
            print(try jsonLine(CatalogSearchOutput(page: results, roles: roles, resolutions: resolutions)))
        } else {
            for r in results.rows { print("\(r.record.key.schema).\(r.record.key.table)#\(r.record.key.row)\t" + r.record.cells.map(catalogCellText).joined(separator: "\t")) }
            print("Showing \(results.shown) of \(results.total), offset \(results.offset)" + (results.nextOffset.map { "; next offset \($0)" } ?? ""))
        }
        return
    }
    if verb == "catalog-check" {
        guard let root = a.options["--root"] else { throw CatalogError.invalid("catalog-check requires caller-granted --root") }
        guard let limit = Int(a.options["--limit"] ?? "10000"), limit > 0 else { throw CatalogError.invalid("check limit") }
        let resolver = try CatalogReferenceResolver(root: URL(filePath: root))
        var rows: [CatalogInspection] = [], next: Int? = 0, total = 0
        while let offset = next, rows.count < limit {
            let page = try await session.page(a.options["--query"] ?? "", schema: a.options["--schema"], table: a.options["--table"], offset: offset, limit: min(10000, limit - rows.count))
            rows += page.rows; next = page.nextOffset; total = page.total
        }
        if rows.count < total { FileHandle.standardError.write(Data("Checked \(rows.count) of \(total) records; raise --limit for the rest\n".utf8)) }
        let result = try await CatalogCompatibility.check(rows, resolver: resolver)
        if a.json { print(try jsonLine(result)) }
        else {
            for r in result.records {
                let reasons = r.reasons + r.footprints.flatMap { f in f.reasons.map { "Footprint \(f.index) \(f.item ?? ""): \($0)" } }
                print("\(r.key.schema).\(r.key.table)#\(r.key.row)\t\(r.status.rawValue)\t" + reasons.joined(separator: "; "))
            }
        }
        return
    }
    let inspection: CatalogInspection
    if let key = a.options["--key"] {
        // The row by its DbLib key in this fresh session (DF-924): the key column of the table's mapping, exactly one match.
        guard let schema = a.options["--schema"], let table = a.options["--table"] else { throw CatalogError.invalid("use --schema --table --key") }
        guard let column = catalog.partColumns(schema: schema, table: table)?.key else { throw CatalogError.invalid("table \(table) has no single key column") }
        let found = try await session.rows(schema: schema, table: table, where: .anyOf(column: column, values: [.text(key)]), limit: 2)
        guard found.count == 1 else { throw CatalogError.invalid(found.isEmpty ? "no row with key \(key)" : "key \(key) is used by several rows") }
        inspection = found[0]
    } else {
        guard let schema = a.options["--schema"], let table = a.options["--table"], let row = a.options["--row"].flatMap(Int64.init), row > 0 else { throw CatalogError.invalid("use --schema --table --row (or --key)") }
        inspection = try await session.inspect(.init(catalog: catalog.catalogID, schema: schema, table: table, row: row))
    }
    if verb == "catalog-inspect" {
        if a.json { print(try jsonLine(inspection)) }
        else {
            for (c, v) in zip(inspection.columns, inspection.record.cells) { print("\(c.name): \(catalogCellText(v))") }
            for issue in inspection.diagnostics { print("diagnostic: \(issue)") }
        }
    } else {
        guard let root = a.options["--root"] else { throw CatalogError.invalid("catalog-resolve requires caller-granted --root") }
        let resolver = try CatalogReferenceResolver(root: URL(filePath: root))
        var results: [CatalogResolution] = []
        for reference in inspection.references { results.append(try await resolver.resolve(reference)) }
        if a.json { print(try jsonLine(results)) }
        else { for r in results { print("\(r.reference.kind.rawValue) \(r.reference.index): \(r.status.rawValue) \(r.diagnostics.joined(separator: "; "))") } }
    }
}
func catalogTables(_ args: ArraySlice<String>) async throws { try await catalogCommand("catalog-tables", args) }
func catalogSearch(_ args: ArraySlice<String>) async throws { try await catalogCommand("catalog-search", args) }
func catalogInspect(_ args: ArraySlice<String>) async throws { try await catalogCommand("catalog-inspect", args) }
func catalogResolve(_ args: ArraySlice<String>) async throws { try await catalogCommand("catalog-resolve", args) }
func catalogCheck(_ args: ArraySlice<String>) async throws { try await catalogCommand("catalog-check", args) }

/// One distinct reference (`referenceUses`) with up to 200 of its records (`referenceRecords`).
private struct CatalogReferenceOutput: Encodable {
    let use: CatalogReferenceUse
    let records: [CatalogReferenceUse.Record]
    private enum Keys: String, CodingKey { case records }
    func encode(to encoder: any Encoder) throws {
        try use.encode(to: encoder)
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(records, forKey: .records)
    }
}
/// The summary's own fields plus `references`: each distinct symbol/footprint reference with its count and records.
private struct CatalogTablesOutput: Encodable {
    let summary: CatalogSummary
    let references: [CatalogReferenceOutput]
    private enum Keys: String, CodingKey { case references }
    func encode(to encoder: any Encoder) throws {
        try summary.encode(to: encoder)
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(references, forKey: .references)
    }
}
/// The page's own fields plus `roles` per `schema.table` and, with `--root`, `resolutions` aligned with `rows`.
private struct CatalogSearchOutput: Encodable {
    let page: CatalogPage
    let roles: [String: [CatalogRoleBinding]]
    let resolutions: [[CatalogReferenceStatus]]?
    private enum Keys: String, CodingKey { case roles, resolutions }
    func encode(to encoder: any Encoder) throws {
        try page.encode(to: encoder)
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(roles, forKey: .roles)
        try container.encodeIfPresent(resolutions, forKey: .resolutions)
    }
}
private struct CatalogReferenceStatus: Encodable {
    let kind: CatalogLibraryReference.Kind
    let index: Int
    let status: CatalogResolution.Status
    let item: String?
    let diagnostics: [String]
}

/// Text output retains the cell type: quoted JSON strings distinguish NULL, "" and "NULL".
private func catalogCellText(_ cell: CatalogCell) -> String {
    switch cell {
    case let .text(text):
        let encoder = JSONEncoder(); encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try! encoder.encode(text), as: UTF8.self)
    case let .integer(value): return String(value)
    case .null: return "NULL"
    }
}

private struct CatalogScriptStep: Decodable {
    let action: String
    let schema, table: String?
    let row: Int64?
    let bind, target: String?
    let cells: [CatalogCell]?
    let kind: CatalogLibraryReference.Kind?
    let index: Int?
    let path, item: CatalogCell?
    let name: String?
    /// The row as the script's author read it: the step refuses when the row changed since.
    let prior: [CatalogCell]?
}
private struct CatalogMemorySample: Encodable {
    let step: Int
    let liveBytes, footprintBytes, peakBytes: Int
}
private struct CatalogScriptResult: Encodable {
    let transactions: [TransactionResult]
    let state: CatalogState
    let elapsedMilliseconds: Double
    let memory: [CatalogMemorySample]
}
/// One process owns one headless lease and history; each edit is one committed transaction. Steps target rows by key; their prior
/// cells are read with `inspect` just before the step, and a step carrying `prior` refuses when the row no longer matches it.
func catalogScript(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args, options: ["--script"])
    guard let path = arguments.options["--script"] else { throw CatalogError.invalid("catalog-script requires --script JSON-file") }
    let scriptURL = URL(filePath: path), scriptLimit = 16 * 1024 * 1024
    let attributes = try scriptURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard attributes.isRegularFile == true, let size = attributes.fileSize, size <= scriptLimit else { throw CatalogError.limit("script bytes") }
    let file = try FileHandle(forReadingFrom: scriptURL)
    defer { try? file.close() }
    let bytes = try file.read(upToCount: scriptLimit + 1) ?? Data()
    guard bytes.count <= scriptLimit else { throw CatalogError.limit("script bytes") }
    let steps = try JSONDecoder().decode([CatalogScriptStep].self, from: bytes)
    guard steps.count <= 10000 else { throw CatalogError.limit("script steps") }
    let session = try await CatalogSession.open(arguments.file)
    let lease = try await session.acquireControl(client: "swiftium catalog-script")
    let start = ContinuousClock.now
    var results: [TransactionResult] = []
    var references: [String: CatalogRecordKey] = [:]
    var memory: [CatalogMemorySample] = []
    func sample(_ step: Int) {
        var stats = malloc_statistics_t(); malloc_zone_statistics(nil, &stats)
        let footprint = Machine.footprint() ?? (0, 0)
        memory.append(.init(step: step, liveBytes: Int(stats.size_in_use), footprintBytes: footprint.current, peakBytes: footprint.peak))
    }
    sample(0)
    do {
        for (index, step) in steps.enumerated() {
            switch step.action {
            case "undo": results.append(try await session.undo(as: lease))
            case "redo": results.append(try await session.redo(as: lease))
            default:
                let summary = await session.summary()
                let edit: CatalogEdit
                if step.action == "add" {
                    guard let schema = step.schema, let table = step.table, let cells = step.cells else { throw CatalogError.invalid("add requires schema/table/cells") }
                    edit = .add(schema: schema, table: table, cells: cells)
                } else if step.action == "add-column" {
                    guard let schema = step.schema, let table = step.table, let name = step.name else { throw CatalogError.invalid("add-column requires schema/table/name") }
                    edit = .addColumn(schema: schema, table: table, name: name)
                } else {
                    let key: CatalogRecordKey
                    if let target = step.target {
                        guard let bound = references[target] else { throw CatalogError.invalid("unknown script row reference") }
                        key = bound
                    } else {
                        guard let schema = step.schema, let table = step.table, let row = step.row else { throw CatalogError.invalid("edit requires schema/table/row or target") }
                        key = .init(catalog: summary.catalogID, schema: schema, table: table, row: row)
                    }
                    let prior = try await session.inspect(key).record.cells
                    if let expected = step.prior, expected != prior { throw CatalogError.invalid("step \(index + 1): the row changed since the script was written") }
                    switch step.action {
                    case "edit":
                        guard let cells = step.cells else { throw CatalogError.invalid("edit requires cells") }
                        edit = .edit(key: key, prior: prior, cells: cells)
                    case "association":
                        guard let kind = step.kind, let index = step.index, let path = step.path, let item = step.item else {
                            throw CatalogError.invalid("association requires kind/index/path/item typed cells")
                        }
                        edit = .association(key: key, prior: prior, kind: kind, index: index, path: path, item: item)
                    case "duplicate": edit = .duplicate(key: key, cells: step.cells)
                    case "delete": edit = .delete(key: key, prior: prior)
                    default: throw CatalogError.invalid("unknown script action")
                    }
                }
                if let bind = step.bind {
                    guard references[bind] == nil, ["add", "duplicate"].contains(step.action) else { throw CatalogError.invalid("bind requires an unused add/duplicate reference") }
                }
                let result = try await session.apply([edit], base: summary.snapshot, label: step.action, as: lease)
                if let bind = step.bind {
                    guard let key = result.changes.added.first?.catalogKey else { throw CatalogError.invalid("bind requires add or duplicate") }
                    references[bind] = key
                }
                results.append(result)
            }
            if (index + 1) % 25 == 0 { sample(index + 1) }
        }
        try await session.releaseControl(lease)
    } catch { try? await session.releaseControl(lease); throw error }
    sample(steps.count)
    let duration = start.duration(to: .now).components
    let result = CatalogScriptResult(transactions: results, state: await session.state(),
        elapsedMilliseconds: Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15, memory: memory)
    print(try jsonLine(result))
}

/// Prints the ALTER TABLE a live SQL Server needs (Swiftium never writes there); default: the lifecycle columns.
func catalogAlterSQL(_ args: ArraySlice<String>) async throws {
    var rest: [String] = [], columns: [String] = [], remaining = args
    while let argument = remaining.popFirst() {
        if argument == "--column" { guard let value = remaining.popFirst() else { fail(usage) }; columns.append(value) } else { rest.append(argument) }
    }
    let arguments = parse(rest[...], options: ["--schema", "--table"], fileRequired: false)
    guard arguments.path == nil, let schema = arguments.options["--schema"], let table = arguments.options["--table"] else { fail(usage) }
    let names = columns.isEmpty ? [CatalogRole.lifecycle, .lifecycleChecked].compactMap { CatalogRoles.names[$0]?.first } : columns
    let sql = try CatalogRoles.sqlServerAddColumns(schema: schema, table: table, columns: names)
    print(arguments.json ? try jsonLine(["sql": sql]) : sql)
}
