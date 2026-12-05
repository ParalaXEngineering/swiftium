import Foundation
import AltiumFormats
import SwiftiumModel

/// Where Show in Library opens a placed part (`ProjectSession.librarySource`): a SchLib symbol or PcbLib footprint by name
/// (`table` nil), or a DbLib, Local SQLite or IntLib row by its key value in `table` (an IntLib: its Components table, keyed by
/// the component name). `installed`: the Settings > Libraries entry that opens the file (its grants and Local SQLite); nil for a
/// project library.
public struct LibrarySource: Sendable, Equatable {
    public let url: URL
    public let installed: UUID?
    public let table: String?
    public let name: String
}

extension ProjectSession {
    /// Show in Library (owner 2026-11-30): the library source of the part `id` on the sheet at `path`, found as Update from Library
    /// finds it: its `SOURCELIBRARYNAME` (file name, case ignored) among the project's SchLib, PcbLib, IntLib and DbLib references,
    /// then the installed libraries and catalogs. A SchLib or IntLib symbol is its library reference (an IntLib row: the design
    /// item ID, else the library reference), a DbLib or SQLite row its table and design item ID. `footprint` (a PCB component):
    /// a SchLib part's current footprint in a PcbLib (the project's, then the installed ones) instead of its symbol; DbLib and
    /// IntLib rows hold both. Refused with one line naming what was looked for when the source is not found; a database row is
    /// checked by the opened tab (`CatalogViewModel.reveal`).
    public func librarySource(sheet path: String, part id: SchematicNodeID, footprint: Bool = false) async throws -> LibrarySource {
        let sheet = await (try sheetEditor(at: path)).current.document.schematic
        guard let part = SchematicObjects(sheet).component(id) else { throw CommandError.invalidArgument("Select a part.") }
        let file = part.sourceLibrary
        guard !file.isEmpty else { throw CommandError.refused(reason: "\(part.designator): no source library is recorded.") }
        // The project's libraries, then the installed ones; the first file of a name wins.
        var candidates: [(url: URL, installed: UUID?)] = references.filter { ["schlib", "pcblib", "intlib", "dblib"].contains($0.kind) && $0.status == .found }
            .compactMap { $0.candidates.first.map { (URL(filePath: $0), nil) } }
        for locations in await store.installedCatalogs { if let url = locations.urls[.source] { candidates.append((url, locations.library.id)) } }
        func named(_ name: String) -> (url: URL, installed: UUID?)? { candidates.first { $0.url.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame } }
        // A SchLib, PcbLib or IntLib entry of `kind` named `name` in `url`.
        func has(_ kind: CatalogLibraryReference.Kind, _ name: String, in url: URL) async -> Bool {
            guard let resolver = try? CatalogReferenceResolver(file: url), let listing = try? await resolver.list(url) else { return false }
            return listing.entries.contains { $0.kind == kind && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        guard let source = named(file) else {
            throw CommandError.refused(reason: "\(part.designator): \(file) is not in the project or Settings > Libraries.")
        }
        switch source.url.pathExtension.lowercased() {
        case "schlib":
            if footprint {
                guard let name = part.footprint, !name.isEmpty else { throw CommandError.refused(reason: "\(part.designator): no footprint is recorded.") }
                for library in candidates where library.url.pathExtension.lowercased() == "pcblib" {
                    if await has(.footprint, name, in: library.url) { return .init(url: library.url, installed: library.installed, table: nil, name: name) }
                }
                throw CommandError.refused(reason: "\(part.designator): footprint \(name) is not in the project's or the installed PcbLibs.")
            }
            guard await has(.symbol, part.libraryReference, in: source.url) else {
                throw CommandError.refused(reason: "\(part.designator): symbol \(part.libraryReference) is not in \(source.url.lastPathComponent).")
            }
            return .init(url: source.url, installed: source.installed, table: nil, name: part.libraryReference)
        case "pcblib":
            let name = part.footprint ?? ""
            guard !name.isEmpty, await has(.footprint, name, in: source.url) else {
                throw CommandError.refused(reason: "\(part.designator): footprint \(name) is not in \(source.url.lastPathComponent).")
            }
            return .init(url: source.url, installed: source.installed, table: nil, name: name)
        case "intlib":
            return .init(url: source.url, installed: source.installed, table: IntegratedCatalogBackend.tableName,
                         name: part.designItemID.isEmpty ? part.libraryReference : part.designItemID)
        default:
            guard !part.designItemID.isEmpty else { throw CommandError.refused(reason: "\(part.designator): no design item ID is recorded for \(file).") }
            guard !part.databaseTable.isEmpty else { throw CommandError.refused(reason: "\(part.designator): no database table is recorded for \(file).") }
            return .init(url: source.url, installed: source.installed, table: part.databaseTable, name: part.designItemID)
        }
    }
}
