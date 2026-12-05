import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel

/// eco-place E3 P3 (eco-sync-plan "P3"): the footprints the Component added and Footprint changed lines name, loaded on the session
/// before the detached plan (EC1), by upper-cased name.
struct EcoFootprints: Sendable {
    var found: [String: (name: String, board: Board)] = [:]
    /// eco-place E3 P4: the 3D bodies of a found footprint that has some (`PcbLibrary.placementBodies`), by the same key.
    var bodies: [String: [PlacedBody]] = [:]
    /// Why a name has no footprint (ambiguous, unreadable); a name in neither map is not found.
    var missing: [String: String] = [:]
}

/// A footprint the ECO compare found in an installed catalog (EC1 third source): its entry and the resolver that loads it.
struct EcoCatalogHit: Sendable {
    let resolver: CatalogReferenceResolver
    let entry: CatalogLibraryEntry
}

extension ProjectSession {
    /// EC1 third source for `names` (upper-cased key to spelling), none of which a project or installed PcbLib has: every installed
    /// catalog (`DocumentStore.installedCatalogs`). First the parts' own footprint paths (`parts`, the placement lines of each
    /// name): a part placed from an installed DbLib or Local SQLite catalog (its catalog keys name the file, table and design item) takes
    /// that row's Footprint Path of the name, else (or a part from no installed catalog) its model's library file (`MODELDATAFILE0`),
    /// resolved under the catalog's library folder as a footprint reference; a path that resolves to exactly one entry wins over every
    /// other entry of the name, and the paths of one name picking two entries make it ambiguous (a reason, no guess). A name no path
    /// picks: by name, a DbLib or Local SQLite catalog's footprint references whose item is the name (`CatalogSession.referenceUses`,
    /// one groups statement) resolved under its library folder, an IntLib's footprint entries of the name; two different entries in one
    /// catalog or across catalogs: ambiguous. `missing`: why a name has no entry (ambiguous, unresolved, unreadable); a name in neither
    /// map is not found. Opened with an own owner, released before returning; nothing is opened when no catalog is installed. Listing
    /// parses are counted on the compile. A cancelled evaluate (closed popup) stops between catalogs and throws `CancellationError`; a
    /// SQL Server that is not reachable fails after the connection timeout (`DatabaseConnectionOptions.timeout`, 15 s) with a "cannot be
    /// read" line.
    func ecoCatalog(_ names: [String: String], parts: [String: [EcoDiff.Part]] = [:]) async throws -> (found: [String: EcoCatalogHit], missing: [String: String]) {
        let catalogs = await store.installedCatalogs
        var found: [String: EcoCatalogHit] = [:], missing: [String: String] = [:]
        guard !names.isEmpty, !catalogs.isEmpty else { return (found, missing) }
        // Per name: the entries the parts' own paths pick, and every catalog's entries of the name; each with its catalog file.
        var picks: [String: [(hit: EcoCatalogHit, file: String)]] = [:], hits: [String: [(hit: EcoCatalogHit, file: String)]] = [:]
        let files = Set(catalogs.compactMap { $0.urls[.source]?.lastPathComponent.uppercased() })
        func key(_ item: String) -> String { item.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
        /// The installed catalog file a part was placed from: one of its keys is that file's `LIBRARY/TABLE\ITEM`.
        func home(_ p: EcoDiff.Part) -> String? {
            files.first { p.catalogKeys.contains($0 + "/" + p.row.table.uppercased() + "\\" + p.row.designItemID.uppercased()) }
        }
        let owner = DocumentStore.Owner.make()
        var cancelled = false
        // ponytail: every installed catalog opens (cross-catalog ambiguity needs them all); catalogs open only for names the project lacks.
        for locations in catalogs {
            if Task.isCancelled { cancelled = true; break }
            guard let url = locations.urls[.source] else { continue }
            let file = url.lastPathComponent
            do {
                let (source, issues) = try await PartCatalog.load(url, catalog: locations.urls[.catalog], root: locations.urls[.libraryRoot], store: store, owner: owner,
                                                                  connectionOptions: locations.library.connectionOptions)
                switch source {
                case .library: continue
                case let .integrated(_, r):
                    // ponytail: an IntLib is searched by name only (a part's path names a PcbLib, not the IntLib's streams).
                    let reads = await r.listingReads
                    for entry in try await r.list(url).entries where entry.kind == .footprint && names[key(entry.name)] != nil {
                        hits[key(entry.name), default: []].append((.init(resolver: r, entry: entry), file))
                    }
                    if await r.listingReads > reads { WorkCount.record(.parse, compileDocument) }
                case let .database(_, session, r):
                    let uses = try await session.referenceUses().filter { $0.kind == .footprint && names[key($0.item)] != nil }
                    var own: [(key: String, reference: CatalogLibraryReference)] = []
                    for (k, list) in parts where names[k] != nil {
                        for p in list {
                            let from = home(p)
                            if from == file.uppercased() {
                                // ponytail: one keyed read and one row read per part placed from this catalog; batch per table if ECOs place many.
                                let rows = try await session.keyedRecords(p.row.designItemID, table: p.row.table)
                                if rows.count == 1, let reference = try await session.inspect(rows[0]).references
                                    .first(where: { $0.kind == .footprint && key($0.item ?? "") == k && !($0.path ?? "").isEmpty }) { own.append((k, reference)); continue }
                            }
                            // ponytail: the model path's file name only (Altium stores absolute paths of the saving machine), found under the folder.
                            guard from == nil || from == file.uppercased(), !p.footprintPath.isEmpty else { continue }
                            own.append((k, .init(kind: .footprint, path: URL(filePath: p.footprintPath.replacingOccurrences(of: "\\", with: "/")).lastPathComponent, item: names[k])))
                        }
                    }
                    guard !uses.isEmpty || !own.isEmpty else { continue }
                    guard let r else {
                        let why = issues.first ?? "its library folder is not set in Settings > Libraries"
                        for use in uses where missing[key(use.item)] == nil { missing[key(use.item)] = "Footprint \(use.item) of \(file): \(why)" }
                        continue
                    }
                    let reads = await r.listingReads
                    let resolved = try await r.resolve(uses.map { CatalogLibraryReference(kind: .footprint, path: $0.path, item: $0.item) } + own.map(\.reference))
                    for _ in reads..<(await r.listingReads) { WorkCount.record(.parse, compileDocument) }
                    for (use, resolution) in zip(uses, resolved) {
                        if resolution.isResolved || resolution.status == .ambiguous { hits[key(use.item), default: []] += resolution.candidates.map { (.init(resolver: r, entry: $0), file) } }
                        else if missing[key(use.item)] == nil { missing[key(use.item)] = "Footprint \(use.item) of \(file): \(resolution.diagnostics.last ?? resolution.status.rawValue)" }
                    }
                    // A path that does not resolve to one entry picks nothing: the name goes by name.
                    for (o, resolution) in zip(own, resolved.dropFirst(uses.count)) where resolution.isResolved && resolution.candidates.count == 1 {
                        picks[o.key, default: []].append((.init(resolver: r, entry: resolution.candidates[0]), file))
                    }
                }
            } catch {
                // A cancelled evaluate is not an unreadable catalog: release below, then propagate.
                if error is CancellationError || Task.isCancelled { cancelled = true; break }
                // An unreadable catalog: its names go on to the next one.
                for (k, name) in names where missing[k] == nil { missing[k] = "Footprint \(name): \(file) cannot be read: \(error)" }
            }
        }
        if !(await store.releaseCatalog(owner)) { await store.abandonCatalog(owner) {} }
        if cancelled { throw CancellationError() }
        func distinct(_ list: [(hit: EcoCatalogHit, file: String)]) -> [(hit: EcoCatalogHit, file: String)] {
            var out: [(hit: EcoCatalogHit, file: String)] = []
            for h in list where !out.contains(where: { $0.hit.entry.source == h.hit.entry.source && $0.hit.entry.embeddedPath == h.hit.entry.embeddedPath && $0.hit.entry.index == h.hit.entry.index }) { out.append(h) }
            return out
        }
        func libraries(_ list: [(hit: EcoCatalogHit, file: String)]) -> String { Set(list.map(\.hit.entry.source.lastPathComponent)).sorted().joined(separator: ", ") }
        for (k, name) in names {
            let chosen = distinct(picks[k] ?? []), all = distinct(hits[k] ?? [])
            if let one = chosen.count == 1 ? chosen[0] : chosen.isEmpty && all.count == 1 ? all[0] : nil { found[k] = one.hit; missing[k] = nil }
            else if chosen.count > 1 { missing[k] = "Footprint \(name): the parts' footprint paths name \(chosen.count) different footprints (\(libraries(chosen)))" }
            else if all.count > 1 {
                var catalogFiles: [String] = []
                for h in all where !catalogFiles.contains(h.file) { catalogFiles.append(h.file) }
                missing[k] = "Footprint \(name) is in \(catalogFiles.joined(separator: ", ")) \(all.count) times (\(libraries(all)))"
            }
        }
        return (found, missing)
    }

    /// EC1 lookup of every footprint the applicable placement lines name, ignoring case, each name loaded once: project PcbLibs in
    /// PrjPcb order (an open library's unsaved edits included), then the enabled installed PcbLibs (each parsed once), then the
    /// catalog entries the compare found (`catalog`, `ecoCatalog`; each library parsed once). Two items of one name in a library:
    /// ambiguous. Nothing is loaded while the board's `savesEcoPlacements` gate is off (`gate`).
    func ecoFootprints(_ diff: EcoDiff, gate: Bool, catalog: [String: EcoCatalogHit] = [:]) async throws -> EcoFootprints {
        var out = EcoFootprints()
        guard gate else { return out }
        var wanted: [String: String] = [:]
        for c in diff.changes where (c.kind == .componentAdded || c.kind == .footprintChanged) && c.reason == nil { wanted[c.after.uppercased()] = c.after }
        for reference in references where reference.kind == "pcblib" && !wanted.isEmpty {
            guard reference.status == .found, let path = reference.candidates.first else { continue }
            let file = URL(filePath: path).lastPathComponent
            do {
                let library = try await library(at: path), version = await library.current
                var matches: [String: [EditableLibraryItemID]] = [:]
                for id in version.document.order {
                    guard let name = version.document.items[id]?.name.uppercased(), wanted[name] != nil else { continue }
                    matches[name, default: []].append(id)
                }
                for (key, ids) in matches {
                    defer { wanted[key] = nil }
                    guard ids.count == 1 else { out.missing[key] = "Footprint \(wanted[key]!) is in \(file) \(ids.count) times"; continue }
                    var item = version.document.items[ids[0]]!
                    if !item.isLoaded { item = try await library.loadedItem(ids[0]); WorkCount.record(.parse, compileDocument) }
                    guard let board = item.board, item.issue == nil else { out.missing[key] = "Footprint \(item.name) of \(file) cannot be read: \(item.issue ?? "no storage")"; continue }
                    out.found[key] = (item.name, board)
                    // ponytail: the bodies as the library was opened (an open library's unsaved body edits are not placed).
                    if board.bodies.count > 0 { out.bodies[key] = try await library.placementBodies(ids[0]) }
                }
            } catch {
                // An unreadable library: its names go on to the next library (the compile goes on without it too).
                // A later library that has the name wins (`found` is read first).
                for (key, name) in wanted where out.missing[key] == nil { out.missing[key] = "Footprint \(name): \(file) cannot be read: \(error)" }
            }
        }
        guard !wanted.isEmpty else { return out }
        for url in await store.installedPcbLibraries.urls where !wanted.isEmpty {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let library = try? PcbLibrary(contentsOf: url) else { continue }
            WorkCount.record(.parse, compileDocument)
            for (key, name) in wanted {
                do {
                    let f = try await library.footprint(named: name)
                    out.found[key] = (f.name, f.board); wanted[key] = nil
                    if f.board.bodies.count > 0 { out.bodies[key] = try library.placementBodies(f) }
                } catch LibraryError.missingItem { continue } catch {
                    if case LibraryError.ambiguousItem = error { out.missing[key] = "Footprint \(name) is in \(url.lastPathComponent) more than once" }
                    else { out.missing[key] = "Footprint \(name) of \(url.lastPathComponent): \(error)" }
                    wanted[key] = nil
                }
            }
        }
        // The catalog hits still wanted, per resolver in one batch (each library parsed once).
        var byResolver: [ObjectIdentifier: (resolver: CatalogReferenceResolver, keys: [String])] = [:]
        for (key, hit) in catalog where wanted[key] != nil { byResolver[ObjectIdentifier(hit.resolver), default: (hit.resolver, [])].keys.append(key) }
        for (resolver, keys) in byResolver.values {
            let (loaded, parses) = await resolver.placementFootprints(keys.map { catalog[$0]!.entry })
            for _ in 0..<parses { WorkCount.record(.parse, compileDocument) }
            for (key, result) in zip(keys, loaded) {
                switch result {
                case let .success(f):
                    out.found[key] = (f.name, f.board)
                    if !f.bodies.isEmpty { out.bodies[key] = f.bodies }
                case let .failure(error): out.missing[key] = "Footprint \(catalog[key]!.entry.name) of \(catalog[key]!.entry.source.lastPathComponent) cannot be read: \(error)"
                }
            }
        }
        return out
    }
}

extension EcoApply {
    static let topSideClass = "Top Side Components"

    /// The placement lines' part of a plan, made once before the attempts: per Component added line (by line index) its placed
    /// component (EC2 slot, a UNIQUEID no other line takes, parameters), per Footprint changed line its in-place delta; pad nets are
    /// set per attempt (`Context.place`: nets added in the same delta).
    struct Placement {
        var added: [Int: BoardDelta.AddedComponent] = [:]
        var changed: [Int: BoardDelta] = [:]
        var parts: [String: EcoDiff.Part] = [:], changedParts: [String: EcoDiff.Part] = [:]
        /// `savesEcoChanges` at open: parameters go with the part only then (its built-in class members always: B1440).
        var ecoChanges = false
    }

    /// The reason of a producer or writer error, as `check` says it.
    static func reason(_ error: any Error) -> String {
        switch error {
        case let e as Unresolved: return e.reason
        case let PcbWriteError.unsupported(why), let CommandError.invalidArgument(why), let CommandError.refused(reason: why): return why
        default: return String(describing: error)
        }
    }

    /// Gives every open placement line its gate, lookup, layer or lock reason, and builds the `Placement` of the others; nil when
    /// none stays.
    static func placement(_ lines: inout [EcoChange], _ candidates: [Int], _ diff: EcoDiff, _ document: PcbDocument, _ footprints: EcoFootprints,
                          _ context: Context) -> Placement? {
        let open = candidates.filter { (lines[$0].kind == .componentAdded || lines[$0].kind == .footprintChanged) && lines[$0].reason == nil }
        guard !open.isEmpty else { return nil }
        guard document.savesEcoPlacementsAtOpen else {
            for i in open { lines[i].reason = PcbDocument.ecoPlacementRefusal }
            return nil
        }
        var p = Placement(parts: diff.parts, changedParts: diff.changedParts, ecoChanges: document.savesEcoChangesAtOpen), found: [Int: (name: String, board: Board)] = [:]
        for i in open {
            let key = lines[i].after.uppercased()
            if let f = footprints.found[key] { found[i] = f } else { lines[i].reason = footprints.missing[key] ?? EcoDiff.notFound(lines[i].after) }
        }
        var rows: [String: [BoardDelta.Added]] = [:]
        func rowsOf(_ f: (name: String, board: Board)) -> [BoardDelta.Added] {
            if let r = rows[f.name.uppercased()] { return r }
            let r = PcbFootprintPlacement.rows(f.board)
            rows[f.name.uppercased()] = r
            return r
        }
        // EC2: one slot call for every added part (sorted by designator there).
        let adds = open.filter { lines[$0].kind == .componentAdded && found[$0] != nil }
        var taken = Set<String>()
        for (i, origin) in zip(adds, PcbFootprintPlacement.slots(adds.map { (lines[$0].subject, found[$0]!.board) }, in: document)) {
            let f = found[i]!, part = diff.parts[lines[i].subject] ?? EcoDiff.Part()
            do {
                var placed = try PcbFootprintPlacement.added(f.board, name: f.name, designator: lines[i].subject, comment: part.comment.isEmpty ? f.name : part.comment,
                                                             sourceUniqueID: part.uniqueIDPath, at: origin, rows: rowsOf(f),
                                                             bodies: footprints.bodies[lines[i].after.uppercased()] ?? [], avoiding: &taken, in: document)
                // ponytail: with `savesEcoChanges` off the part goes without parameters and side class (they would refuse the save).
                if p.ecoChanges { placed.parameters = part.parameters }
                placed.component.kind = part.kind  // t21-ecofirst: the part's Type (a Standard (No BOM) part had a Component Type line next)
                p.added[i] = placed
            } catch { lines[i].reason = reason(error) }
        }
        // ponytail: one scan of every primitive table per changed footprint (its owned rows); a component-to-rows index if many lines.
        for i in open where lines[i].kind == .footprintChanged {
            guard let f = found[i] else { continue }
            do {
                let slot = try context.component(lines[i].subject).slot
                p.changed[i] = try PcbFootprintPlacement.changed(ComponentID(document.board.document, slot)!, to: f.board, name: f.name, nets: [:], rows: rowsOf(f),
                                                               bodies: footprints.bodies[lines[i].after.uppercased()] ?? [], in: document)
            } catch { lines[i].reason = reason(error) }
        }
        return p.added.isEmpty && p.changed.isEmpty ? nil : p
    }
}

extension EcoApply.Context {
    /// The placement lines of `items` into `d` (after the pin-net lines, before the component lines): a placed component with its
    /// pads on their pins' nets (`names`: the board's after this delta's renames and adds); a changed footprint replacing the component's rows (pin-net edits of its old pads dropped).
    func place(_ items: [(Int, EcoChange)], _ d: inout BoardDelta, _ bad: inout [Int: String], _ names: [String: UInt32]) {
        guard let p = placement else { return }
        let doc = board.document
        func net(_ parts: [String: EcoDiff.Part], _ subject: String, _ pad: String) throws -> NetID? {
            guard let name = parts[subject]?.nets[pad] else { return nil }
            guard let s = names[name.uppercased()] else { throw EcoApply.Unresolved(reason: "Net \(name) is not on the board (its Net added line is not applied)") }
            return NetID(doc, s)
        }
        func netted(_ rows: [BoardDelta.Added], _ parts: [String: EcoDiff.Part], _ subject: String) throws -> [BoardDelta.Added] {
            try rows.map { item in
                guard case let .pad(pad) = item.row else { return item }
                var item = item
                item.row.boardHeader?.net = try net(parts, subject, pad.designator)
                return item
            }
        }
        // B1440: the placed part's built-in side and Inside Board class members are the save's (`PcbDocument.savedClasses`).
        for (i, c) in items {
            do {
                if c.kind == .componentAdded, var placed = p.added[i] {
                    placed.rows = try netted(placed.rows, p.parts, c.subject)
                    d.addedComponents.append(placed)
                } else if c.kind == .footprintChanged, let change = p.changed[i] {
                    let added = try netted(change.added, p.changedParts, c.subject)
                    for ref in change.removed { d.changed[ref] = nil }
                    d.removed.formUnion(change.removed); d.added += added; d.addedBodies += change.addedBodies
                    for (slot, row) in change.changedComponents { d.changedComponents[slot] = row }
                }
            } catch { bad[i] = EcoApply.reason(error) }
        }
    }
}
