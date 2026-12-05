import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel

extension ProjectSession {
    /// The ECO compare (eco-sync-plan E1) of the cached Base compile and a binary PcbDoc of the project: `pcb` (a path the
    /// project references), else the board the compile links. Another board than the compiled one is relinked first. Footprint
    /// availability is the compile's footprint check (project and installed PcbLibs), then the installed catalogs (EC1,
    /// `ecoCatalog`, each line's own footprint path first) for the names neither has: a name found there joins the set, an ambiguous
    /// one gets the catalog's reason.
    public func ecoDiff(pcb path: String? = nil) async throws -> EcoDiff { try await ecoCompare(pcb: path).diff }

    /// `ecoDiff`, with the board's path, the version it compared (`ecoEvaluate` plans on that version) and the catalog entries
    /// of the names only the catalog has.
    func ecoCompare(pcb path: String?) async throws -> (diff: EcoDiff, path: String, version: DocumentSession<PcbDocument>.Version, catalog: [String: EcoCatalogHit]) {
        let boards = references.filter { $0.kind == "pcbdoc" && $0.status == .found }.compactMap(\.candidates.first)
        let standard = { (p: String) in URL(filePath: p).standardizedFileURL.path }
        guard let path = path.map(standard).flatMap({ p in boards.first { standard($0) == p } }) ?? (path == nil ? mainPCB?.path : nil) else {
            throw CommandError.invalidArgument(path.map { "\($0) is not a PcbDoc of this project" } ?? "The project has no PcbDoc")
        }
        guard Self.isCompoundFile(path) else { throw CommandError.invalidArgument("\(URL(filePath: path).lastPathComponent): ASCII boards are not compared") }
        let snapshot = try await snapshot()
        let session = try await pcb(at: path)
        let (version, side) = try await session.side()
        let current = await session.current
        // Edited between the two reads: compare the newer version.
        guard current.token == version else { return try await ecoCompare(pcb: path) }
        var project = snapshot.compiled
        if snapshot.pcb.map({ standard($0.path) != standard(path) || $0.version != version }) ?? true { project = project.linked(to: side) }
        var diff = EcoDiff.compare(project, board: current.document.board, footprints: project.footprintNames)
        // No name set (no project or installed PcbLib): every placement line's name is the catalog's to find.
        let placement = diff.changes.indices.filter {
            let c = diff.changes[$0]
            return (c.kind == .componentAdded || c.kind == .footprintChanged) && (c.reason == EcoDiff.notFound(c.after) || (c.reason == nil && project.footprintNames == nil))
        }
        guard !placement.isEmpty else { return (diff, path, current, [:]) }
        var parts: [String: [EcoDiff.Part]] = [:]
        for i in placement {
            let c = diff.changes[i]
            parts[c.after.uppercased(), default: []].append((c.kind == .componentAdded ? diff.parts : diff.changedParts)[c.subject] ?? .init())
        }
        let (found, missing) = try await ecoCatalog(Dictionary(placement.map { (diff.changes[$0].after.uppercased(), diff.changes[$0].after) }) { first, _ in first },
                                                    parts: parts)
        for i in placement {
            let key = diff.changes[i].after.uppercased()
            diff.changes[i].reason = found[key] != nil ? nil : missing[key] ?? diff.changes[i].reason
        }
        return (diff, path, current, found)
    }
}
