import SwiftiumFileIO
import Foundation
import AltiumFormats
import SwiftiumModel

/// DF-1114: what converting a catalog to the Swiftium naming convention changes, per column, read from its current rows and mapping.
/// Made by `CatalogSession.namingPlan`, applied by `applyNaming`. The DbLib bytes stay in memory (they may hold credentials).
public struct CatalogNamingPlan: Sendable {
    public struct Conversion: Sendable, Equatable { public let row: Int64, old, new: String }
    public struct Failure: Sendable, Equatable { public let row: Int64, value, reason: String }
    public struct Column: Sendable, Equatable {
        public let schema, table, from, to: String
        /// The field maps that read the column (`remapField`), or empty with `addsMapping` when it was mapped implicitly and gets an
        /// explicit map keeping its parameter name; empty without `addsMapping` when the DbLib has no table for it.
        public let mappings: [String]
        public let addsMapping: Bool
        public let conversions: [Conversion]
        public let cannotConvert: [Failure]
    }
    /// A proposed rename that is not made, with the reason (a non-ASCII name the DbLib writer refuses, a name already used).
    public struct Refused: Sendable, Equatable { public let schema, table, from, to, reason: String }
    public let columns: [Column]
    public let refused: [Refused]
    /// The DbLib file the plan was made on (nil: the catalog's own embedded mapping), before and after the field-map edits.
    let dbLib: URL?
    let mappingBefore, mappingAfter: Data
    let edits: [NamingJournal.Edit]
    /// A naming apply renames columns: like Add Column it ends the catalog's undo history (no column-level undo).
    public var undoable: Bool { false }
    public var isEmpty: Bool { columns.isEmpty }
}

/// `applyNaming` failed after the database step landed: the sheet must not say nothing was changed.
public struct NamingPartiallyApplied: Error, CustomStringConvertible, Sendable { public let description: String }

/// What `applyNaming` did.
public struct CatalogNamingReport: Sendable, Equatable {
    /// Cells of a renamed column that were not in the reviewed plan (rows added since): the ones that parse were converted too (counted in
    /// `converted`); the ones that do not are in `skipped`.
    public let unreviewed: Int
    public struct Skipped: Sendable, Equatable { public let table, column: String, row: Int64, old, reason: String }
    public let renamed: [CatalogColumnRename]
    public let converted: Int
    public let skipped: [Skipped]
    public let refused: [CatalogNamingPlan.Refused]
}

/// The record of an unfinished naming apply. A Local SQLite holds it in its metadata (`key`), committed in the database step's own
/// transaction, so it exists exactly when that step landed; a SQL Server DbLib holds it in a file beside the DbLib (`fileURL`), written
/// before the first statement. Removed once the DbLib holds the new mapping. No DbLib bytes: the edits are replayed on the old file.
struct NamingJournal: Codable, Sendable {
    struct Edit: Codable, Sendable, Equatable {
        /// `remap` (mapping, column) or `add` (table section, column, parameter).
        let kind, target, column: String
        let parameter: String?
        /// `remap` (mapping, new column), `add` (table section, new column, parameter) or `where` (table section, new column, old column in `parameter`:
        /// the identifier is renamed inside the table's custom `UserWhereText`).
        var edit: DbLibEdit {
            switch kind {
            case "add": .addFieldMap(table: target, column: column, parameter: parameter ?? "")
            case "where": .renameInUserWhere(table: target, from: parameter ?? "", to: column)
            default: .remapField(mapping: target, column: column)
            }
        }
    }
    struct Rewrite: Codable, Sendable { let schema, table: String, row: Int64, column, from, to: String }
    static let key = "naming_journal"
    static func fileURL(_ dbLib: URL) -> URL { dbLib.deletingLastPathComponent().appending(path: dbLib.lastPathComponent + ".swiftium-naming.json") }
    /// The DbLib the journal belongs to (`DocumentStore.locator`): another file, a byte-identical copy included, never replays it.
    let dbLib: String
    /// DbLib digests before and after the edits.
    let before, after: String
    let edits: [Edit]
    let renames: [CatalogColumnRename]
    /// What rolls the database back (Local SQLite): the cells as written and the embedded mapping JSON before the apply.
    let rewrites: [Rewrite]
    let previousMapping: String?

    /// Whether `file` (holding `bytes`) is the DbLib this journal belongs to: the same locator, or the recorded file is gone and `file` holds
    /// the mapping from before or after the apply (the DbLib was moved or renamed). A copy, while the recorded file exists, is never it.
    func belongs(to file: URL, bytes: Data) -> Bool {
        if dbLib == DocumentStore.locator(file.path) { return true }
        let digest = DatabaseLibrary.digest(bytes)
        return !FileManager.default.fileExists(atPath: dbLib) && (digest == before || digest == after)
    }
    var otherDbLibNotice: String { "A naming conversion was interrupted on another DbLib (\(URL(filePath: dbLib).lastPathComponent)): open that DbLib to finish it. This file was left unchanged." }

    static func edited(_ bytes: Data, _ edits: [Edit]) throws -> Data {
        var text = DbLibText(originalData: bytes)
        for edit in edits { text = try text.applying(edit.edit).text }
        return text.originalData
    }
}

extension CatalogSession {
    /// The plan for every table of this catalog. `dbLib`: the DbLib file whose field maps follow the renames (a bound or live DbLib);
    /// nil for a Swiftium SQLite opened alone (its embedded mapping follows). Reads every table whole.
    public func namingPlan(dbLib: URL? = nil) async throws -> CatalogNamingPlan {
        let catalog = await session.current.document
        let before = try dbLib.map { try Data(contentsOf: $0) } ?? Self.embeddedBytes(catalog.dblib)
        let definition = try DbLibReader.read(data: before)
        var columns: [CatalogNamingPlan.Column] = [], refused: [CatalogNamingPlan.Refused] = [], edits: [NamingJournal.Edit] = []
        var text = before
        for table in catalog.tables {
            let snapshot = try await tableSnapshot(schema: table.schema, table: table.name)
            let values = snapshot.columns.indices.map { index in snapshot.records.map { $0.cells[index].text ?? "" } }
            let plan = NamingMigration.plan(headers: snapshot.columns, values: values, convention: .swiftium)
            let section = definition.tables.first { $0.value("tablename") == table.name && ($0.value("schemaname").map { $0.isEmpty || $0 == table.schema } ?? true) }
            var taken = Set(snapshot.columns.map { $0.lowercased() })
            let keys = Set(definition.mappings.filter { $0.value("tablenameonly")?.caseInsensitiveCompare(table.name) == .orderedSame && $0.value("fieldtype") == "0" }.compactMap { $0.value("fieldnameonly")?.lowercased() })
            for rename in plan.renames {
                func refuse(_ reason: String) { refused.append(.init(schema: table.schema, table: table.name, from: rename.header, to: rename.proposed, reason: reason)) }
                // The key column is never renamed or rewritten: placed parts link by its values (DesignItemId).
                guard !keys.contains(rename.header.lowercased()) else { refuse("key field: renaming or rewriting it breaks placed parts' links"); continue }
                guard !taken.contains(rename.proposed.lowercased()) else { refuse("the table already has a column named \(rename.proposed)"); continue }
                let maps = definition.mappings.filter { $0.value("tablenameonly")?.caseInsensitiveCompare(table.name) == .orderedSame && $0.value("fieldnameonly")?.caseInsensitiveCompare(rename.header) == .orderedSame }.map(\.name)
                var own: [NamingJournal.Edit] = maps.map { .init(kind: "remap", target: $0, column: rename.proposed, parameter: nil) }
                    + (maps.isEmpty && section != nil ? [.init(kind: "add", target: section!.name, column: rename.proposed, parameter: rename.header)] : [])
                // A custom UserWhereText naming the column follows the rename (or the column is refused, with the writer's reason).
                if let section, let sql = section.value("userwheretext"), DbLibText.renamingIdentifier(in: sql, from: rename.header, to: rename.proposed) != nil {
                    own.append(.init(kind: "where", target: section.name, column: rename.proposed, parameter: rename.header))
                }
                // The DbLib writer's rules decide (printable ASCII only: `°C`, `V/µs` and non-ASCII names are refused, never transliterated,
                // since the naming grammar has no ASCII spelling of those units).
                do { text = try NamingJournal.edited(text, own) } catch { refuse("the DbLib cannot follow: \(error)"); continue }
                taken.insert(rename.proposed.lowercased()); edits += own
                let rows = snapshot.records.map(\.key.row)
                columns.append(.init(schema: table.schema, table: table.name, from: rename.header, to: rename.proposed, mappings: maps, addsMapping: maps.isEmpty && section != nil,
                    conversions: plan.conversions.filter { $0.header == rename.header }.map { .init(row: rows[$0.row], old: $0.old, new: $0.new) },
                    cannotConvert: plan.cannotConvert.filter { $0.header == rename.header }.map { .init(row: rows[$0.row], value: $0.value, reason: $0.reason) }))
            }
        }
        return CatalogNamingPlan(columns: columns, refused: refused, dbLib: dbLib, mappingBefore: before, mappingAfter: text, edits: edits)
    }

    /// Applies `plan`: the cell rewrites (a cell changed since the plan is skipped and reported, never overwritten) and the renames in
    /// one database transaction, then the DbLib field maps. Local SQLite: the transaction also writes the new embedded mapping and the
    /// journal; the DbLib is published (`SafeWrite`), then the journal removed. SQL Server: the journal file first. A crash between the
    /// steps is finished by `repairInterruptedMapping` at the next open. Ends the record undo history.
    public func applyNaming(_ plan: CatalogNamingPlan) async throws -> CatalogNamingReport {
        try await withMappingLock(live: true) { _ in
            if let reason = readOnlyReason { throw CommandError.refused(reason: reason) }
            let catalog = await session.current.document
            guard catalog.metadata[NamingJournal.key] == nil, catalog.metadata[DbLibReader.previousMappingKey] == nil else {
                throw CommandError.refused(reason: "An earlier mapping save or naming conversion is unfinished: reopen the library to repair it first")
            }
            if let dbLib = plan.dbLib, try Data(contentsOf: dbLib) != plan.mappingBefore { throw CommandError.refused(reason: "The DbLib changed since the review: review again") }
            backend.invalidate()
            var changes: [CatalogRowChange] = [], skipped: [CatalogNamingReport.Skipped] = [], rewrites: [NamingJournal.Rewrite] = [], unreviewed = 0
            for (key, group) in Dictionary(grouping: plan.columns, by: { CatalogTableKey(schema: $0.schema, table: $0.table) }) {
                let snapshot = try await tableSnapshot(schema: key.schema, table: key.table)
                var byRow = Dictionary(uniqueKeysWithValues: snapshot.records.map { ($0.key.row, $0.cells) }), changed: [Int64: [CatalogCell]] = [:]
                let ids = snapshot.records.map(\.key.row)
                let current = NamingMigration.plan(headers: snapshot.columns, values: snapshot.columns.indices.map { i in snapshot.records.map { $0.cells[i].text ?? "" } }, convention: .swiftium)
                for column in group {
                    guard let index = snapshot.columns.firstIndex(of: column.from) else { throw CommandError.refused(reason: "\(key.table) has no column \(column.from) any more: review again") }
                    // Rows added since the review: converted by the same rule (they would keep the old notation under the new name), or reported.
                    let reviewed = Set(column.conversions.map(\.row) + column.cannotConvert.map(\.row))
                    let extra = current.conversions.filter { $0.header == column.from && !reviewed.contains(ids[$0.row]) }.map { CatalogNamingPlan.Conversion(row: ids[$0.row], old: $0.old, new: $0.new) }
                    unreviewed += extra.count
                    for failure in current.cannotConvert where failure.header == column.from && !reviewed.contains(ids[failure.row]) {
                        unreviewed += 1
                        skipped.append(.init(table: key.table, column: column.from, row: ids[failure.row], old: failure.value, reason: "added since the review and cannot be converted: \(failure.reason)"))
                    }
                    for conversion in column.conversions + extra {
                        guard let cells = byRow[conversion.row], cells[index].text == conversion.old else {
                            skipped.append(.init(table: key.table, column: column.from, row: conversion.row, old: conversion.old, reason: "changed since the review")); continue
                        }
                        var next = changed[conversion.row] ?? cells; next[index] = .text(conversion.new); changed[conversion.row] = next
                        rewrites.append(.init(schema: key.schema, table: key.table, row: conversion.row, column: column.to, from: conversion.old, to: conversion.new))
                    }
                }
                for (row, after) in changed.sorted(by: { $0.key < $1.key }) { changes.append(.init(schema: key.schema, table: key.table, row: row, before: byRow[row], after: after)); byRow[row] = nil }
            }
            let renames = plan.columns.map { CatalogColumnRename(schema: $0.schema, table: $0.table, from: $0.from, to: $0.to) }
            let journal = NamingJournal(dbLib: plan.dbLib.map { DocumentStore.locator($0.path) } ?? "", before: DatabaseLibrary.digest(plan.mappingBefore), after: DatabaseLibrary.digest(plan.mappingAfter), edits: plan.edits,
                                        renames: renames, rewrites: rewrites, previousMapping: catalog.metadata["dblib"].map { String(decoding: $0, as: UTF8.self) })
            let encoded = try JSONEncoder().encode(journal)
            var metadata: [String: Data?] = [:]
            if liveOptions == nil, plan.mappingAfter != plan.mappingBefore {
                metadata["dblib"] = try Self.mergedMapping(catalog, plan.mappingAfter)
                if plan.dbLib != nil { metadata[NamingJournal.key] = encoded }
            }
            if liveOptions != nil, let dbLib = plan.dbLib { try SafeWrite.write(encoded, to: NamingJournal.fileURL(dbLib)) }
            let base = backend.base
            let rows = changes, keys = metadata
            let written = try await Task.detached { try await base.migrate(rows, renames: renames, metadata: keys) }.value
            for (change, done) in zip(changes, written) {
                guard let before = change.before, let after = change.after, let cells = done.after,
                      let table = catalog.tables.first(where: { $0.schema == change.schema && $0.name == change.table }) else { continue }
                for index in after.indices where after[index] != before[index] && cells[index] == before[index] {
                    skipped.append(.init(table: change.table, column: table.columns[index].name, row: change.row ?? 0, old: before[index].text ?? "", reason: "changed during the apply"))
                }
            }
            endHistory()
            // The database step landed: the DbLib follows, then the journal goes.
            if let dbLib = plan.dbLib, plan.mappingAfter != plan.mappingBefore {
                do { try await metadataCheckpoint?("naming dblib"); try SafeWrite.write(plan.mappingAfter, to: dbLib) }
                catch {
                    try? await adoptRenamed(catalog)
                    throw NamingPartiallyApplied(description: "The database was converted (columns renamed, values rewritten) but the DbLib could not be written yet (\(error)). Close and reopen the library: the repair finishes the DbLib.")
                }
            }
            do {
                if liveOptions != nil {
                    if let dbLib = plan.dbLib { try? FileManager.default.removeItem(at: NamingJournal.fileURL(dbLib)) }
                } else if metadata[NamingJournal.key] != nil {
                    do { _ = try await Task.detached { try await base.migrate([], renames: [], metadata: [NamingJournal.key: nil]) }.value }
                    catch { throw NamingPartiallyApplied(description: "The conversion is complete (database and DbLib), but the journal could not be cleared (\(error)). The leftover journal is cleared at the next open of the library.") }
                }
                try await adoptRenamed(catalog)
            } catch let partial as NamingPartiallyApplied { throw partial }
            catch { throw NamingPartiallyApplied(description: "The conversion is complete (database and DbLib), but this session could not reload the new names (\(error)). Close and reopen the library.") }
            let converted = written.reduce(0) { total, change in total + zip(change.before ?? [], change.after ?? []).filter { $0 != $1 }.count }
            return CatalogNamingReport(unreviewed: unreviewed, renamed: renames, converted: converted, skipped: skipped, refused: plan.refused)
        }
    }

    /// Rolls an unfinished naming apply back (Local SQLite, while the DbLib still holds the old mapping): the cells still holding the
    /// written text return to the old one, the columns to their old names and the embedded mapping to its old JSON, in one transaction.
    @discardableResult
    public func rollBackNaming(dbLib: URL) async throws -> MappingRepair {
        try await withMappingLock { _ in
            let catalog = await session.current.document
            guard let data = catalog.metadata[NamingJournal.key] else { throw CommandError.refused(reason: "No naming conversion is unfinished in this catalog") }
            let journal = try JSONDecoder().decode(NamingJournal.self, from: data)
            let bytes = try Data(contentsOf: dbLib)
            guard journal.belongs(to: dbLib, bytes: bytes) else { throw CommandError.refused(reason: journal.otherDbLibNotice) }
            guard DatabaseLibrary.digest(bytes) == journal.before else {
                throw CommandError.refused(reason: "The DbLib no longer holds the mapping from before the conversion, so it cannot be rolled back; reopen it to finish the conversion")
            }
            backend.invalidate()
            var changes: [CatalogRowChange] = []
            for (key, group) in Dictionary(grouping: journal.rewrites, by: { CatalogTableKey(schema: $0.schema, table: $0.table) }) {
                let snapshot = try await tableSnapshot(schema: key.schema, table: key.table)
                var rows = Dictionary(uniqueKeysWithValues: snapshot.records.map { ($0.key.row, ($0.cells, $0.cells)) })
                for rewrite in group {
                    guard let index = snapshot.columns.firstIndex(of: rewrite.column), let (before, after) = rows[rewrite.row], before[index].text == rewrite.to else { continue }
                    var next = after; next[index] = .text(rewrite.from); rows[rewrite.row] = (before, next)
                }
                changes += rows.filter { $0.value.0 != $0.value.1 }.sorted { $0.key < $1.key }.map { .init(schema: key.schema, table: key.table, row: $0.key, before: $0.value.0, after: $0.value.1) }
            }
            let back = journal.renames.reversed().map { CatalogColumnRename(schema: $0.schema, table: $0.table, from: $0.to, to: $0.from) }
            var metadata: [String: Data?] = [NamingJournal.key: nil]
            if let previous = journal.previousMapping { metadata["dblib"] = Data(previous.utf8) }
            let base = backend.base
            let rows = changes, keys = metadata
            _ = try await Task.detached { try await base.migrate(rows, renames: back, metadata: keys) }.value
            endHistory()
            try await adoptRenamed(catalog)
            return .rolledBack
        }
    }

    /// The open's repair (`repairInterruptedMapping`): a journal whose DbLib still holds the old mapping gets the edits replayed and
    /// published, then the journal goes. A live DbLib's journal file whose renames did not land on the server is only removed.
    func repairInterruptedNaming(dbLib source: URL) async throws -> MappingRepair? {
        let file = NamingJournal.fileURL(source)
        let live = liveOptions != nil
        let data: Data
        if live { guard let found = try? Data(contentsOf: file) else { return nil }; data = found }
        else { guard let found = await session.current.document.metadata[NamingJournal.key] else { return nil }; data = found }
        return try await withMappingLock(live: true) { _ in
            let journal = try JSONDecoder().decode(NamingJournal.self, from: data), catalog = await session.current.document
            let bytes = try Data(contentsOf: source)
            guard journal.belongs(to: source, bytes: bytes) else { throw CatalogError.invalid(journal.otherDbLibNotice) }
            if live {
                let landed = journal.renames.allSatisfy { rename in catalog.tables.contains { $0.schema == rename.schema && $0.name == rename.table && $0.columns.contains { $0.name == rename.to } } }
                guard landed else { try FileManager.default.removeItem(at: file); return .namingNotApplied }
            }
            switch DatabaseLibrary.digest(bytes) {
            case journal.after: break
            case journal.before:
                let next = try NamingJournal.edited(bytes, journal.edits)
                guard DatabaseLibrary.digest(next) == journal.after else { throw CatalogError.invalid("The naming conversion's DbLib edits no longer give the same file; restore the DbLib") }
                try SafeWrite.write(next, to: source)
            default:
                throw CatalogError.invalid("A naming conversion was interrupted and this DbLib matches neither the mapping before it nor after it. Restore the DbLib, or choose the catalog that matches it.")
            }
            if live { try FileManager.default.removeItem(at: file); try await refresh() }
            else {
                let base = backend.base
                _ = try await Task.detached { try await base.migrate([], renames: [], metadata: [NamingJournal.key: nil]) }.value
                try await adoptRenamed(catalog)
            }
            return .namingFinished
        }
    }

    /// Publishes the definition as the backend now has it (a live DbLib: a refresh, which re-reads the DbLib and the columns).
    private func adoptRenamed(_ catalog: ComponentCatalog) async throws {
        backend.invalidate()
        if liveOptions != nil { try await refresh(); return }
        let read = try await backend.schema()
        counts = read.counts
        _ = await session.republish(try Self.definition(catalog.catalogID, read, document: catalog.document))
    }
    /// The embedded mapping as DbLib bytes, in its retained encoding: its `text` when that reads as its sections, else the sections written
    /// out (a `text` holding only part of the file); the new embedded value then derives its `text` from these bytes.
    static func embeddedBytes(_ dblib: CatalogDbLib) throws -> Data {
        let encoding: String.Encoding = dblib.encoding == "windows-1252" ? .windowsCP1252 : .utf8
        if let data = dblib.text.data(using: encoding), let read = try? DbLibReader.read(data: data), read == (try? DbLibReader.embeddedDefinition(dblib)) { return data }
        let text = dblib.sections.map { "[\($0.name)]\n" + $0.options.map { $0.joined(separator: "=") + "\n" }.joined() }.joined()
        guard let data = text.data(using: encoding) else { throw CatalogError.invalid("embedded DbLib text") }
        return data
    }
    /// The new embedded mapping JSON for DbLib `bytes`: the old value's unknown keys stay, as `saveMapping` keeps them.
    static func mergedMapping(_ catalog: ComponentCatalog, _ bytes: Data) throws -> Data {
        let mapping = try DatabaseLibrary.snapshotMapping(of: bytes, retainedAs: catalog.dblib.encoding)
        var merged = try catalog.metadata["dblib"].flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        for (key, value) in try JSONSerialization.jsonObject(with: try JSONEncoder().encode(mapping)) as? [String: Any] ?? [:] { merged[key] = value }
        return try JSONSerialization.data(withJSONObject: merged, options: .sortedKeys)
    }
}
