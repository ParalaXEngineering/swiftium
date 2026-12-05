import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSQL

/// One choosable difference Update from Library makes to a library component's parts (`Schematic.updatedPart`): skipped
/// (`ProjectSession.updateFromLibrary(_:skipping:as:)`), the parts keep the sheet's value.
public struct LibraryUpdateChange: Sendable, Encodable, Identifiable {
    public enum Kind: String, Sendable, Encodable { case identity, parameter }
    /// `libraryReference`, `description`, `designItemID`, `models` or `parameter:<NAME uppercased>`.
    public let id: String
    public let kind: Kind
    /// `Library reference`, `Description`, `Design item ID`, `Footprint and models`, or the parameter's name.
    public let title: String
    /// The sheet's distinct values across the component's parts that change, first seen first ("" for none). `models`: the current
    /// footprints.
    public internal(set) var old: [String]
    /// The library's value (`models`: the current footprint after the update).
    public let new: String
    /// The summary lines (`description: Old -> New`); `models`: the footprint line and one per model added or removed.
    public internal(set) var lines: [String]
}

/// A read-only Update from Library list (PF5 preview), project-wide: per sheet with parts to update, per part what the update
/// changes, and per library component its choosable changes and previews. Its version tokens bind the apply to the sheet
/// versions that supplied it (as `SheetSyncPlan`).
public struct LibraryUpdatePlan: Sendable {
    public struct Part: Sendable, Encodable {
        public let designator: String
        /// One short line per change (description, design item ID, parameter values, footprint, models, graphics, pins); empty:
        /// no listed change (the list is not exhaustive: the update still rebuilds the part).
        public let changes: [String]
        /// Parameters only the sheet has: they stay (not a change).
        public let sheetOnly: [String]
    }
    /// A footprint of a component preview: its name and, when it resolves through the plan's library source, the entry and resolver
    /// `CatalogPreviewViewer.load(_:resolver:)` shows (the resolver reads files only: it outlives the plan's catalog release), else
    /// why not.
    public struct Footprint: Sendable {
        public let name: String
        public let resolved: (entry: CatalogLibraryEntry, resolver: CatalogReferenceResolver)?
        public let issue: String?
    }
    /// One library component the plan updates (the code `updateFromLibraryPlan` groups by), first seen first (the selection's first).
    public struct Component: Sendable, Identifiable, Encodable {
        public struct Instance: Sendable, Encodable { public let sheet: String; public let designator: String }
        /// The code: source file name (lowercased) with the library reference, or with the table and design item ID for a DbLib row.
        public let id: String
        /// The library reference, or the design item ID for a DbLib or catalog row.
        public let name: String
        /// The source library file name.
        public let library: String
        /// One per designator per sheet (a multi-part component once).
        public internal(set) var instances: [Instance]
        /// Every part's choosable changes merged by `id` (old values gathered, lines without repeats), first seen first.
        public internal(set) var changes: [LibraryUpdateChange]
        /// Info lines, always applied: graphics, pin name, type, hidden, length, orientation, pins moved, gone or new.
        public internal(set) var drawing: [String]
        /// Names of the parameters only the sheet has (they stay).
        public internal(set) var kept: [String]
        /// The first part as on its sheet and as updated with every change: standalone fragments with their font tables, what
        /// `SchematicSceneBuilder.build(_:fonts:theme:)` draws.
        public let before, after: (fragment: Schematic, fonts: [SchematicFont])
        /// The first part's current footprint before and after; nil: none.
        public let footprintBefore, footprintAfter: Footprint?
        enum CodingKeys: CodingKey { case id, name, library, instances, changes, drawing, kept }
    }
    /// One sheet's share: its parts and pin notes, the updates prepared on `version` (part, library choice, component id). The
    /// selection's sheet comes first.
    public struct Sheet: Sendable {
        public let path: String
        public let parts: [Part]
        /// Pins moved, gone or new, per part (`U7B: pin 2 moved`).
        public let notes: [String]
        let updates: [(part: SchematicNodeID, choice: PlacingPart, component: String)]
        let version: VersionToken
        func edits(skipping: [String: Set<String>]) -> [SchematicEdit] { updates.map { .updatePart($0.part, $0.choice, skipping: skipping[$0.component] ?? []) } }
    }
    public let sheets: [Sheet]
    public let components: [Component]
    /// Update All From Libraries only (`ProjectSession.updateAllFromLibrariesPlan`): the parts left as they are, one line each
    /// (`T.SchDoc: R9: why`).
    public internal(set) var skipped: [String] = []
    public var parts: [Part] { sheets.flatMap(\.parts) }
    /// Every sheet's pin notes, each after its sheet file name when the plan spans sheets.
    public var notes: [String] { sheets.flatMap { s in s.notes.map { prefix(s) + $0 } } }
    /// The refusal of a plan made on another version of one of its sheets.
    public static let staleRefusal = "The sheet changed since the list was prepared; choose Update from Library again"
    public var changed: Bool { parts.contains { !$0.changes.isEmpty } }
    private func prefix(_ sheet: Sheet) -> String { sheets.count > 1 ? URL(filePath: sheet.path).lastPathComponent + ": " : "" }
}

/// PF5 Update from Library (Altium's Update From Libraries for the selection): placed parts rebuilt from their library source.
extension ProjectSession {
    /// `updateFromLibraryPlan` applied at once (refused when `sheet` is no longer at `base`); `notes`: the plan's pin notes.
    public func updateFromLibrary(sheet path: String, components ids: [SchematicNodeID], libraries: [URL] = [], base: VersionToken? = nil,
                                  as lease: ControlLease? = nil) async throws -> (results: [TransactionResult], notes: [String]) {
        let plan = try await updateFromLibraryPlan(sheet: path, components: ids, libraries: libraries)
        if let base, plan.sheets.first?.version != base { throw CommandError.refused(reason: LibraryUpdatePlan.staleRefusal) }
        return (try await updateFromLibrary(plan, as: lease), plan.notes)
    }

    /// Applies `plan`: one transaction (one undo step) per sheet, the selection's sheet first, as Sheet sync's apply
    /// (`synchronizeSheet`). Refused when any of its sheets changed since the plan or is read-only, or (with several sheets) when
    /// any sheet's edits are refused, checked on every sheet before anything applies; a refusal after an earlier sheet applied
    /// names the sheets that changed. `skipping`: per component id (`LibraryUpdatePlan.Component.id`) the change ids
    /// (`LibraryUpdateChange.id`) its parts leave as on the sheet; graphics and pins always come from the library.
    public func updateFromLibrary(_ plan: LibraryUpdatePlan, skipping: [String: Set<String>] = [:], as lease: ControlLease? = nil) async throws -> [TransactionResult] {
        let edits = plan.sheets.map { $0.edits(skipping: skipping) }
        var editors: [SheetEditingSession] = []
        for sheet in plan.sheets {
            let editor = try await sheetEditor(at: sheet.path)
            guard await editor.current.token == sheet.version else { throw CommandError.refused(reason: LibraryUpdatePlan.staleRefusal) }
            if await editor.state().isReadOnly { throw CommandError.refused(reason: "\(URL(filePath: sheet.path).lastPathComponent) is read-only") }
            editors.append(editor)
        }
        // One sheet: its apply is the check (no second dry run).
        for (index, (editor, sheet)) in zip(editors, plan.sheets).enumerated() where plan.sheets.count > 1 {
            if let reason = await editor.capability(edits[index], base: sheet.version) {
                throw CommandError.refused(reason: "\(URL(filePath: sheet.path).lastPathComponent): \(reason)")
            }
        }
        var results: [TransactionResult] = []
        for (index, (editor, sheet)) in zip(editors, plan.sheets).enumerated() {
            do { results.append(try await editor.apply(edits[index], base: sheet.version, label: "Update from Library", as: lease)) }
            catch where !results.isEmpty {
                let done = plan.sheets.prefix(results.count).map { URL(filePath: $0.path).lastPathComponent }.joined(separator: ", ")
                throw CommandError.refused(reason: "Updated \(done); \(URL(filePath: sheet.path).lastPathComponent) and the sheets after it were not (\(error)); undo those sheets' steps or update again")
            }
        }
        return results
    }

    /// The update of the parts `ids` of the sheet at `path`, with the other parts of each multi-part component, rebuilt from their library source as
    /// one transaction (one undo step): each keeps its record (but for the library's keys, `Schematic.libraryKeys`), designator,
    /// part, display mode (when the symbol still has it) and current footprint (when the library still has it); graphics, pins and models come from the library; a
    /// parameter the library has takes its value and keeps its place on the sheet, one only the sheet has stays (`Schematic.updatedPart`).
    /// The source is found by the part's `SOURCELIBRARYNAME` (file name, ignoring case) in `libraries`, then the project's SchLib and
    /// IntLib references, then the installed libraries and catalogs (Settings > Libraries): a SchLib or IntLib symbol named as its
    /// library reference, a DbLib or catalog row of its table whose key is its design item ID. Refused whole, with every reason, when
    /// a part has no source, its library is not found or has unsaved edits, its item is missing or ambiguous, or the symbol no longer has its part.
    /// Per part its change list (`Schematic.updatedPart`); `notes`: per part, pins whose hot spot moved, gone or new (wires stay where they are, as in Altium).
    /// Project-wide: every part with the same code as an updated one, on every sheet of the project (a lone sheet: that sheet), updates
    /// too. The code: the source library file name (case ignored) with the library reference for a SchLib or IntLib symbol, with the
    /// table and design item ID for a DbLib or catalog row (the keys `libraryChoice` looks up). Each source loads once; reasons on other
    /// sheets name their sheet file.
    public func updateFromLibraryPlan(sheet path: String, components ids: [SchematicNodeID], libraries: [URL] = []) async throws -> LibraryUpdatePlan {
        guard !ids.isEmpty else { throw CommandError.invalidArgument("Select parts to update") }
        let editor = try await sheetEditor(at: path), version = await editor.current, sheet = version.document.schematic
        let objects = SchematicObjects(sheet)
        var parts: [SchematicComponent] = [], refusals: [String] = [], seen: Set<SchematicNodeID> = []
        // A multi-part component's other parts (same designator, library and symbol) update with the selected one; `U?` ones do not.
        let all = sheet.drawingOrder.compactMap { objects.component($0) }
        for id in ids {
            guard let part = objects.component(id) else { refusals.append("The selection holds a record that is not a part."); continue }
            let group = part.reference.isEmpty || part.reference.hasSuffix("?") ? [part] : all.filter {
                $0.reference == part.reference && $0.sourceLibrary.caseInsensitiveCompare(part.sourceLibrary) == .orderedSame && $0.libraryReference == part.libraryReference
            }
            for part in group where seen.insert(part.id).inserted {
                if part.sourceLibrary.isEmpty { refusals.append("\(part.designator): no source library is recorded.") } else { parts.append(part) }
            }
        }
        return try await libraryUpdatePlan(selection: ((path: path, version: version, all: all), parts, seen, refusals), libraries: libraries)
    }

    /// Design > Update All From Libraries (Altium's Design > Update From Libraries over the project): `updateFromLibraryPlan` seeded
    /// with every placed part of every project sheet. A part with no source library recorded, whose library is not found or cannot
    /// be read, or whose item is missing (or refuses) does not refuse the project: it stays as it is and is listed in
    /// `LibraryUpdatePlan.skipped`. A library with unsaved edits still refuses; so does nothing to update.
    public func updateAllFromLibrariesPlan(libraries: [URL] = []) async throws -> LibraryUpdatePlan {
        try await libraryUpdatePlan(selection: nil, libraries: libraries)
    }

    private typealias LibraryUpdateScan = (path: String, version: DocumentSession<SchematicDocument>.Version, all: [SchematicComponent])
    /// The plan body: the selection's sheet scan, its parts (with their multi-part siblings), their ids and refusals; nil: project-wide.
    private func libraryUpdatePlan(selection: (scan: LibraryUpdateScan, parts: [SchematicComponent], seen: Set<SchematicNodeID>, refusals: [String])?,
                                   libraries: [URL]) async throws -> LibraryUpdatePlan {
        let parts = selection?.parts ?? [], seen = selection?.seen ?? []
        var refusals = selection?.refusals ?? [], skipped: [String] = []
        // Database libraries whose server failed to answer, at load or at a part (key: lower-cased name): their parts skip the query, one line each at the end.
        var unreachable: [String: (name: String, parts: Int)] = [:]
        // The project's sheets, the selection's first (each once).
        // ponytail: every project sheet is opened and scanned (as Annotate); a sheet index by code if large projects feel it.
        var scanned: [LibraryUpdateScan] = selection.map { [$0.scan] } ?? []
        var located = Set(scanned.map { DocumentStore.locator($0.path) })
        for url in sheets where located.insert(DocumentStore.locator(url.path)).inserted {
            let other = try await sheetEditor(at: url.path), current = await other.current, objects = SchematicObjects(current.document.schematic)
            scanned.append((url.path, current, current.document.schematic.drawingOrder.compactMap { objects.component($0) }))
        }
        // What decides the codes to update: the selection, or every placed part with a source.
        let seeds = selection == nil ? scanned.flatMap(\.all).filter { !$0.sourceLibrary.isEmpty } : parts
        let owner = DocumentStore.Owner.make()
        var sources: [String: PartCatalogSource] = [:], unreadable: [String: String] = [:], unsaved: Set<String> = []
        let wanted = Set(seeds.map { $0.sourceLibrary.lowercased() })
        // In order: the given files, the project's libraries, the installed ones; the first file of a name wins.
        var candidates: [(url: URL, project: Bool, installed: ResolvedLibraryLocations?)] = libraries.map { ($0, false, nil) }
        for reference in references where ["schlib", "intlib"].contains(reference.kind) && reference.status == .found {
            if let path = reference.candidates.first { candidates.append((URL(filePath: path), true, nil)) }
        }
        for locations in await store.installedCatalogs { if let url = locations.urls[.source] { candidates.append((url, false, locations)) } }
        for (url, project, locations) in candidates {
            let name = url.lastPathComponent.lowercased()
            guard wanted.contains(name), sources[name] == nil, !unsaved.contains(name) else { continue }
            do {
                let source: PartCatalogSource
                if project {
                    source = url.pathExtension.lowercased() == "schlib" ? .library(url, try await library(at: url.path)) : .integrated(url, try CatalogReferenceResolver(file: url))
                } else {
                    source = try await PartCatalog.load(url, catalog: locations?.urls[.catalog], root: locations?.urls[.libraryRoot], store: store, owner: owner,
                                                        connectionOptions: locations?.library.connectionOptions ?? .init()).source
                }
                // A SchLib is read through its open session: its unsaved edits must not reach the sheet (as Duplicate).
                if case let .library(_, session) = source, await session.state().dirty {
                    unsaved.insert(name); unreadable[name] = "Save \(url.lastPathComponent) first."; continue
                }
                sources[name] = source
                unreadable[name] = nil; unreachable[name] = nil
            } catch {
                if Self.isConnectionFailure(error) { unreachable[name] = (url.lastPathComponent, 0) }
                else { unreadable[name] = "\(url.lastPathComponent) cannot be read: \(error)" }
            }
        }
        // The code of a part whose source loaded (the keys `libraryChoice` reads).
        func code(_ part: SchematicComponent) -> String? {
            let name = part.sourceLibrary.lowercased()
            guard let source = sources[name] else { return nil }
            if case .database = source { return "\(name)|\(part.databaseTable.lowercased())|\(part.designItemID)" }
            return "\(name)|\(part.libraryReference.lowercased())"
        }
        let codes = Set(seeds.compactMap(code))
        var sheetPlans: [LibraryUpdatePlan.Sheet] = [], choices: [String: PlacingPart] = [:]
        var components: [LibraryUpdatePlan.Component] = [], componentIndex: [String: Int] = [:], instances: Set<String> = []
        // ponytail: a SchLib part's footprints are looked up in the project's PcbLibs (PrjPcb order, each listed at most once per plan,
        // on first use); installed PcbLibs are not searched.
        let pcbLibraries = references.filter { $0.kind == "pcblib" && $0.status == .found }.compactMap { reference in
            reference.candidates.first.flatMap { path in (try? CatalogReferenceResolver(file: URL(filePath: path))).map { (url: URL(filePath: path), resolver: $0) } }
        }
        // Footprint `name` through `source` (best effort: unresolved, it says why).
        func footprint(_ name: String?, in source: PartCatalogSource, choice: PlacingPart) async -> LibraryUpdatePlan.Footprint? {
            guard let name, !name.isEmpty else { return nil }
            func named(_ entries: [CatalogLibraryEntry]) -> CatalogLibraryEntry? { entries.first { $0.kind == .footprint && $0.name.caseInsensitiveCompare(name) == .orderedSame } }
            var place = source.url.lastPathComponent
            do {
                switch source {
                case let .integrated(url, resolver):
                    if let entry = named(try await resolver.list(url).entries) { return .init(name: name, resolved: (entry, resolver), issue: nil) }
                case let .database(_, _, resolver):
                    guard let resolver else { return .init(name: name, resolved: nil, issue: "The library folder of \(place) is not set in Settings > Libraries.") }
                    let path = choice.database?.references.first { $0.kind == .footprint && $0.item?.caseInsensitiveCompare(name) == .orderedSame }?.path
                    let found = try await resolver.resolve(CatalogLibraryReference(kind: .footprint, path: path, item: name))
                    if found.isResolved, let entry = found.candidates.first { return .init(name: name, resolved: (entry, resolver), issue: nil) }
                case .library:
                    place = "the project's PcbLibs"
                    for (url, resolver) in pcbLibraries {
                        if let entry = named((try? await resolver.list(url).entries) ?? []) { return .init(name: name, resolved: (entry, resolver), issue: nil) }
                    }
                }
            } catch { return .init(name: name, resolved: nil, issue: "Footprint \(name) cannot be read: \(Self.reason(error))") }
            return .init(name: name, resolved: nil, issue: "Footprint \(name) is not in \(place).")
        }
        // Merges a part's changes into its component's (by id; old values and lines without repeats).
        func merge(_ changes: [LibraryUpdateChange], into all: inout [LibraryUpdateChange]) {
            for change in changes {
                guard let at = all.firstIndex(where: { $0.id == change.id }) else { all.append(change); continue }
                all[at].old += change.old.filter { !all[at].old.contains($0) }
                all[at].lines += change.lines.filter { !all[at].lines.contains($0) }
            }
        }
        func union(_ a: inout [String], _ b: [String]) { a += b.filter { !a.contains($0) } }
        for (index, scan) in scanned.enumerated() {
            // The selection's parts first on its sheet, then every same-code part; project-wide, every part.
            let first = selection != nil && index == 0
            let mine = selection == nil ? scan.all : (first ? parts : []) + scan.all.filter { !(first && seen.contains($0.id)) && code($0).map(codes.contains) == true }
            guard !mine.isEmpty else { continue }
            let file = first ? "" : URL(filePath: scan.path).lastPathComponent + ": ", schematic = scan.version.document.schematic
            var updates: [(part: SchematicNodeID, choice: PlacingPart, component: String)] = [], notes: [String] = [], planned: [LibraryUpdatePlan.Part] = []
            // Project-wide a part that cannot update stays as it is and is listed, but for a library with unsaved edits.
            func refuse(_ part: SchematicComponent, _ reason: String) {
                let line = "\(file)\(part.designator): " + reason
                if selection == nil && !unsaved.contains(part.sourceLibrary.lowercased()) { skipped.append(line) } else { refusals.append(line) }
            }
            for part in mine {
                guard !part.sourceLibrary.isEmpty else { refuse(part, "no source library is recorded."); continue }
                if let down = unreachable[part.sourceLibrary.lowercased()] { unreachable[part.sourceLibrary.lowercased()] = (down.name, down.parts + 1); continue }
                guard let source = sources[part.sourceLibrary.lowercased()] else {
                    refuse(part, unreadable[part.sourceLibrary.lowercased()] ?? "\(part.sourceLibrary) is not in the project or Settings > Libraries.")
                    continue
                }
                do {
                    // Prepared once per code and part number across the project.
                    let id = code(part) ?? "", key = id + "|\(part.currentPart)"
                    let choice: PlacingPart
                    if let prepared = choices[key] { choice = prepared } else { choice = try await Self.libraryChoice(for: part, in: source); choices[key] = choice }
                    let update = try schematic.updatedPart(part.id, from: choice)
                    notes += update.notes.map { "\(part.designator): \($0)" }
                    planned.append(.init(designator: part.designator, changes: update.changes.flatMap(\.lines) + update.drawing + update.notes,
                                         sheetOnly: update.sheetOnly.map { "parameter \($0) kept (sheet only)" }))
                    updates.append((part.id, choice, id))
                    // Per component: one instance per designator per sheet (`U?` parts each), the first part's previews.
                    let grouped = !part.reference.isEmpty && !part.reference.hasSuffix("?")
                    let instance = LibraryUpdatePlan.Component.Instance(sheet: scan.path, designator: grouped ? part.reference : part.designator)
                    let fresh = instances.insert(scan.path + "|" + (grouped ? part.reference : "\(part.id)")).inserted
                    if let at = componentIndex[id] {
                        if fresh { components[at].instances.append(instance) }
                        merge(update.changes, into: &components[at].changes)
                        union(&components[at].drawing, update.drawing + update.notes); union(&components[at].kept, update.sheetOnly)
                        continue
                    }
                    var database = false
                    if case .database = source { database = true }
                    // The after fragment's sheet records (the part record, the ones `kept`) index the sheet's font table.
                    var after = update.fragment, fonts = update.fonts
                    for record in [after.drawingOrder[0]] + update.kept.keys {
                        guard var node = after.nodes[record], (try? node.remapFonts(from: schematic.fontTable, into: &fonts)) != nil else { continue }
                        try after.nodes.update(record, to: node)
                    }
                    componentIndex[id] = components.count
                    components.append(.init(id: id, name: database ? part.designItemID : part.libraryReference, library: source.url.lastPathComponent, instances: [instance],
                                            changes: update.changes, drawing: update.drawing + update.notes, kept: update.sheetOnly,
                                            before: schematic.partFragment(part.id), after: (after, fonts),
                                            footprintBefore: await footprint(part.footprint, in: source, choice: choice),
                                            footprintAfter: await footprint(SchematicObjects(update.fragment).components.first?.footprint, in: source, choice: choice)))
                } catch {
                    // A connection error of a database library: say it once per library.
                    if case .database = source, Self.isConnectionFailure(error) {
                        unreachable[part.sourceLibrary.lowercased()] = (source.url.lastPathComponent, 1)
                    } else { refuse(part, Self.reason(error)) }
                }
            }
            if !updates.isEmpty { sheetPlans.append(.init(path: scan.path, parts: planned, notes: notes, updates: updates, version: scan.version.token)) }
        }
        for (name, down) in unreachable.sorted(by: { $0.key < $1.key }) where down.parts > 0 {
            let line = "\(down.name): server unreachable (\(down.parts) part\(down.parts == 1 ? "" : "s"))"
            if selection == nil && !unsaved.contains(name) { skipped.append(line) } else { refusals.append(line) }
        }
        if !(await store.releaseCatalog(owner)) { await store.abandonCatalog(owner) {} }
        await store.releaseLibraryOwner(owner)
        guard refusals.isEmpty else { throw CommandError.refused(reason: refusals.joined(separator: "\n")) }
        guard !sheetPlans.isEmpty else {
            throw CommandError.refused(reason: (["Nothing to update: no placed part of the project has a library source that resolves."] + skipped).joined(separator: "\n"))
        }
        return .init(sheets: sheetPlans, components: components, skipped: skipped)
    }

    /// The connection layer's errors (a file or parse error of one row is not one: it keeps its own reason).
    private static func isConnectionFailure(_ error: any Error) -> Bool {
        error is DatabaseConnectionError || error is SQLServerError || error is SQLServerCatalogError
    }
    private static func reason(_ error: any Error) -> String {
        switch error {
        case let CommandError.invalidArgument(why), let CommandError.refused(reason: why), let CatalogError.invalid(why): why
        default: String(describing: error)
        }
    }

    /// `part`'s library item in `source`, prepared as Place Part prepares it (`PartCatalog.prepare`) showing its part.
    static func libraryChoice(for part: SchematicComponent, in source: PartCatalogSource) async throws -> PlacingPart {
        let file = source.url.lastPathComponent
        func result(_ name: String, item: EditableLibraryItemID? = nil, entry: CatalogLibraryEntry? = nil, row: CatalogRecordKey? = nil) -> PartSearchResult {
            .init(id: "", name: name, description: "", library: file, source: source, item: item, entry: entry, row: row)
        }
        let found: PartSearchResult
        switch source {
        case let .library(_, session):
            let model = await session.current.document
            let ids = model.order.filter { model.items[$0]?.name.caseInsensitiveCompare(part.libraryReference) == .orderedSame }
            guard ids.count == 1, let item = model.items[ids[0]] else { throw CatalogError.invalid(ids.isEmpty ? "Symbol \(part.libraryReference) is not in \(file)." : "Symbol \(part.libraryReference) is in \(file) \(ids.count) times.") }
            found = result(item.name, item: ids[0])
        case let .integrated(url, resolver):
            let entries = try await resolver.list(url).entries.filter { $0.kind == .symbol && $0.name.caseInsensitiveCompare(part.libraryReference) == .orderedSame }
            guard entries.count == 1 else { throw CatalogError.invalid(entries.isEmpty ? "Symbol \(part.libraryReference) is not in \(file)." : "Symbol \(part.libraryReference) is in \(file) \(entries.count) times.") }
            found = result(entries[0].name, entry: entries[0])
        case let .database(_, session, _):
            guard !part.designItemID.isEmpty else { throw CatalogError.invalid("No design item ID is recorded for \(file).") }
            let keys = try await session.keyedRecords(part.designItemID, table: part.databaseTable)
            guard keys.count == 1 else { throw CatalogError.invalid(keys.isEmpty ? "\(part.designItemID) is not in \(file) table \(part.databaseTable)." : "\(part.designItemID) is in \(file) table \(part.databaseTable) more than once.") }
            found = result(part.designItemID, row: keys[0])
        }
        return try await PartCatalog.prepare(found, part: part.currentPart)
    }
}

extension Schematic {
    /// The part record keys Update from Library takes from the library (set, or removed when the library has none), with
    /// `CUSTOMDISPLAYMODENAME<i>` and the content (`LIBREFERENCE`, `CURRENTPARTID`, `DISPLAYMODE`): what the symbol and its source
    /// define. Every other key is the sheet's and stays: unique ID, location, orientation, mirror, lock flags,
    /// `OVERIDECOLORS` and its colours, show hidden pins and fields, `COMPONENTKIND`, `ALIASLIST`, library path, vault links, unknown keys.
    static let libraryKeys: Set<String> = ["DESIGNITEMID", "COMPONENTDESCRIPTION", "PARTCOUNT", "DISPLAYMODECOUNT", "SOURCELIBRARYNAME",
                                           "DATABASETABLENAME", "ALLPINCOUNT", "DESIGNATORPREFIX"]

    /// Update from Library of the part `id` (`SchematicEdit.updatePart`): `choice` placed as `id` shows (location, orientation, mirror,
    /// part), `id`'s own record but for the library's keys (`libraryKeys`), its display mode (when the symbol has it), its designator
    /// record, its current footprint selected when the library still has a footprint of that name, its parameters the library has
    /// with the library's value (their records, places and visibility kept), and those only the sheet has (a library parameter the
    /// sheet lacks is not added). A pin keeps its unique ID
    /// by number, part and display mode. `fragment`: the records to put in place of `id`'s subtree, its root first (`id`'s record);
    /// `kept`: fragment records that are `id`'s own (by fragment ID, the sheet record they keep); `notes`: pins of the shown part and
    /// display mode whose hot spot moved, gone or new; `changes`: the choosable differences (`LibraryUpdateChange`: library
    /// reference, description, design item ID, parameter value, footprint and models: current footprint, model added or
    /// removed); `drawing`: one line per drawing difference (graphics, pin name, electrical type, hidden flag, length or
    /// orientation); `sheetOnly`: the names of the parameters only the sheet has. `skipping`: change ids that keep the sheet's
    /// value: the library reference, description or design item ID; a parameter's record whole; for
    /// `models` the sheet's implementation records whole (footprint choice and every model). Graphics and pins always come from
    /// the library; `changes` always lists every difference.
    func updatedPart(_ id: SchematicNodeID, from choice: PlacingPart, skipping skip: Set<String> = []) throws(CommandError)
        -> (fragment: Schematic, fonts: [SchematicFont], kept: [SchematicNodeID: SchematicNodeID], notes: [String], changes: [LibraryUpdateChange],
            drawing: [String], sheetOnly: [String]) {
        guard let old = nodes[id], old.record == .component, case let .component(part, mode, oldReference) = old.content else { throw .invalidArgument("Not a part") }
        // `place` mirrors first; the record turns first, then mirrors (B1813): a mirrored part's turns count back.
        guard case .insert(var fresh, let fonts) = try SchematicEdit.place(choice.item, part: part, at: old.location, library: choice.library, database: choice.database,
                                                                          quarterTurns: old.mirrored ? (4 - old.orientation % 4) % 4 : old.orientation,
                                                                          mirrored: old.mirrored, keepEmpty: true) else { throw .invalidArgument("Expected a placement") }
        let objects = SchematicObjects(self), owned = objects.children(of: id)
        guard let root = fresh.drawingOrder.first, let library = fresh.nodes[root], case let .component(_, _, reference) = library.content else { throw .invalidArgument("A symbol starts with its component record") }
        let modes = max(1, Int(library.properties["DISPLAYMODECOUNT"] ?? "") ?? 1), shown = mode < modes ? mode : 0
        var component = old; component.parent = library.parent
        component.content = .component(currentPart: part, displayMode: shown, reference: skip.contains("libraryReference") ? oldReference : reference)
        for key in Set(old.properties.keys).union(library.properties.keys) where Self.libraryKeys.contains(key) || key.hasPrefix("CUSTOMDISPLAYMODENAME") {
            component.properties[key] = library.properties[key]
        }
        for (change, key) in [("description", "COMPONENTDESCRIPTION"), ("designItemID", "DESIGNITEMID")] where skip.contains(change) { component.properties[key] = old.properties[key] }
        try fresh.nodes.update(root, to: component)
        var changes: [LibraryUpdateChange] = [], drawing: [String] = [], sheetOnly: [String] = []
        func line(_ what: String, _ old: String?, _ new: String?) -> String? {
            (old ?? "") == (new ?? "") ? nil : "\(what): \(old.flatMap { $0.isEmpty ? nil : $0 } ?? "none") -> \(new.flatMap { $0.isEmpty ? nil : $0 } ?? "none")"
        }
        func change(_ id: String, _ kind: LibraryUpdateChange.Kind, _ title: String, _ what: String, _ old: String?, _ new: String?) {
            if let line = line(what, old, new) { changes.append(.init(id: id, kind: kind, title: title, old: [old ?? ""], new: new ?? "", lines: [line])) }
        }
        change("libraryReference", .identity, "Library reference", "library reference", oldReference, reference)
        change("description", .identity, "Description", "description", old.properties["COMPONENTDESCRIPTION"], library.properties["COMPONENTDESCRIPTION"])
        change("designItemID", .identity, "Design item ID", "design item ID", old.properties["DESIGNITEMID"], library.properties["DESIGNITEMID"])
        var kept: [SchematicNodeID: SchematicNodeID] = [:]
        func children(_ record: SchematicRecord) -> [SchematicNodeID] { fresh.drawingOrder.filter { fresh.nodes[$0]?.parent == root && fresh.nodes[$0]?.record == record } }
        // The sheet's designator record, whole.
        if let mine = owned.first(where: { nodes[$0]?.record == .designator }), let theirs = children(.designator).first {
            var node = nodes[mine]!; node.parent = root; try fresh.nodes.update(theirs, to: node); kept[theirs] = mine
        }
        // Parameters by name: the sheet's record with the library's value; the sheet's own ones after the library's. One the sheet
        // lacks is never added (owner, T21 U3: the DbLib add/update modes are read, not decoded; Place Part adds).
        func key(_ node: SchematicNode?) -> String { node?.properties["NAME"]?.uppercased() ?? "" }
        func value(_ node: SchematicNode) -> String { if case let .text(text) = node.content { text } else { node.properties["TEXT"] ?? "" } }
        var mine = owned.filter { nodes[$0]?.record == .parameter }
        for theirs in children(.parameter) {
            let library = fresh.nodes[theirs]!, name = library.properties["NAME"] ?? "", cid = "parameter:" + key(library)
            guard let index = mine.firstIndex(where: { key(nodes[$0]) == key(library) }) else {
                try fresh.nodes.remove(theirs); fresh.drawingOrder.removeAll { $0 == theirs }
                continue
            }
            var node = nodes[mine[index]]!; change(cid, .parameter, name, "parameter \(name)", value(node), value(library))
            node.parent = root
            if !skip.contains(cid) { node.content = library.content; node.properties["TEXT"] = library.properties["TEXT"] }
            try fresh.nodes.update(theirs, to: node); kept[theirs] = mine.remove(at: index)
        }
        for own in mine {
            var node = nodes[own]!; node.parent = root; let added = fresh.nodes.append(node); fresh.drawingOrder.append(added); kept[added] = own
            sheetOnly.append(node.properties["NAME"] ?? "")
        }
        // The sheet's footprint choice, when the library still has a footprint of that name.
        let models = fresh.drawingOrder.filter { fresh.nodes[$0]?.record == .implementation && fresh.nodes[$0]?.properties["MODELTYPE"]?.uppercased() == "PCBLIB" }
        if let current = objects.component(id)?.footprintModel?.modelName,
           models.contains(where: { fresh.nodes[$0]?.properties["MODELNAME"]?.caseInsensitiveCompare(current) == .orderedSame }) {
            for model in models {
                var node = fresh.nodes[model]!; node.properties["ISCURRENT"] = node.properties["MODELNAME"]?.caseInsensitiveCompare(current) == .orderedSame ? "T" : "F"
                try fresh.nodes.update(model, to: node)
            }
        }
        let placed = SchematicObjects(fresh).component(root), sheetPart = objects.component(id)
        // Models by type and name (all of them, not only the current ones).
        func modelSet(_ c: SchematicComponent?) -> Set<String> { Set(c?.implementations.map { "\($0.modelType.uppercased()) \($0.modelName)" } ?? []) }
        let hadModels = modelSet(sheetPart), hasModels = modelSet(placed)
        let modelLines = [line("footprint", sheetPart?.footprint, placed?.footprint)].compactMap { $0 }
            + hadModels.subtracting(hasModels).sorted().map { "model \($0) removed" } + hasModels.subtracting(hadModels).sorted().map { "model \($0) added" }
        if !modelLines.isEmpty {
            changes.append(.init(id: "models", kind: .identity, title: "Footprint and models", old: [sheetPart?.footprint ?? ""], new: placed?.footprint ?? "", lines: modelLines))
        }
        if skip.contains("models") {
            // The sheet's implementation records whole in place of the library's (parents mapped once all are in).
            for list in children(.implementationList) {
                let gone = fresh.subtree(of: list).union([list])
                for record in gone { try fresh.nodes.remove(record) }
                fresh.drawingOrder.removeAll { gone.contains($0) }
            }
            for list in owned where nodes[list]?.record == .implementationList {
                let mine = subtree(of: list).union([list]), order = drawingOrder.filter { mine.contains($0) }
                var map: [SchematicNodeID: SchematicNodeID] = [:]
                for record in order { let added = fresh.nodes.append(nodes[record]!); map[record] = added; fresh.drawingOrder.append(added); kept[added] = record }
                for record in order {
                    var node = nodes[record]!; node.parent = record == list ? root : node.parent.flatMap { map[$0] } ?? root
                    try fresh.nodes.update(map[record]!, to: node)
                }
            }
        }
        // Graphics: the records other than designator, parameters, pins and models, compared by kind, part, mode, place and shape.
        // ponytail: properties and fonts are not compared (a sheet record keeps file keys a placed one lacks); a change only there is not listed.
        func shapes(_ sheet: Schematic, _ ids: [SchematicNodeID]) -> [SchematicNode: Int] {
            var counts: [SchematicNode: Int] = [:]
            for id in ids {
                guard var node = sheet.nodes[id], let record = node.record, ![.designator, .parameter, .pin, .implementationList].contains(record) else { continue }
                node.parent = nil; node.properties = [:]; node.font = 0
                // B1811: one geometry, one form (Altium writes min/max corners, arc angles under 360 and a mirrored part's texts
                // `ISMIRRORED`; the placement transform does not). ponytail: compare-only, the written records keep the transform's form.
                switch node.content {
                case let .rectangle(corner):
                    let a = node.location
                    node.location = .init(x: min(a.x, corner.x), y: min(a.y, corner.y)); node.content = .rectangle(.init(x: max(a.x, corner.x), y: max(a.y, corner.y)))
                case let .arc(rx, ry, start, end):
                    func angle(_ v: Double) -> Double { let r = v.truncatingRemainder(dividingBy: 360); return ((r < 0 ? r + 360 : r) * 1000).rounded() / 1000 }
                    node.content = end - start >= 360 ? .arc(radiusX: rx, radiusY: ry, start: 0, end: 360) : .arc(radiusX: rx, radiusY: ry, start: angle(start), end: angle(end))
                case .text: node.mirrored = false
                default: break
                }
                counts[node, default: 0] += 1
            }
            return counts
        }
        let was = shapes(self, owned), now = shapes(fresh, fresh.drawingOrder.filter { fresh.nodes[$0]?.parent == root })
        let differing = max(was.reduce(0) { $0 + max(0, $1.value - (now[$1.key] ?? 0)) }, now.reduce(0) { $0 + max(0, $1.value - (was[$1.key] ?? 0)) })
        if differing > 0 { drawing.append("graphics changed (\(differing) record\(differing == 1 ? "" : "s"))") }
        // Pins by number, part and display mode: the unique ID stays; name, electrical type, hidden flag, length and orientation are
        // compared for every pin; the hot spots of the shown part and mode (before, after) too.
        var oldPins: [String: SchematicNode] = [:]
        for pin in owned where nodes[pin]?.record == .pin { if let p = SchematicPin(pin, nodes[pin]!) { oldPins["\(p.part)|\(nodes[pin]!.displayMode)|\(p.designator)"] = nodes[pin]! } }
        var after: [String: SchematicPoint] = [:]
        let multiPart = (Int(library.properties["PARTCOUNT"] ?? "") ?? 2) > 2, sides = ["right", "up", "left", "down"]
        for pin in fresh.drawingOrder where fresh.nodes[pin]?.record == .pin {
            guard var node = fresh.nodes[pin], let p = SchematicPin(pin, node) else { continue }
            if p.part <= 0 || p.part == part, node.displayMode == shown { after[p.designator] = p.hotspot }
            guard let mine = oldPins["\(p.part)|\(node.displayMode)|\(p.designator)"], let was = SchematicPin(pin, mine) else { continue }
            let label = "pin \(p.designator)" + (multiPart && p.part > 0 ? " part \(p.part)" : "") + (node.displayMode > 0 ? " mode \(node.displayMode)" : "")
            drawing += [line("\(label) name", was.name, p.name), line("\(label) electrical type", was.electrical.map { "\($0)" }, p.electrical.map { "\($0)" }),
                        line("\(label) hidden", was.hidden ? "yes" : "no", p.hidden ? "yes" : "no"),
                        line("\(label) length", mil(was.length, Locale(identifier: "en_US_POSIX")), mil(p.length, Locale(identifier: "en_US_POSIX"))),
                        line("\(label) orientation", sides[was.orientation], sides[p.orientation])].compactMap { $0 }
            if let unique = mine.properties["UNIQUEID"], node.properties["UNIQUEID"] != nil {
                node.properties["UNIQUEID"] = unique; try fresh.nodes.update(pin, to: node)
            }
        }
        var notes: [String] = [], before: Set<String> = []
        for (_, node) in oldPins {
            guard let p = SchematicPin(id, node), p.part <= 0 || p.part == part, node.displayMode == mode, before.insert(p.designator).inserted else { continue }
            if let hotspot = after[p.designator] { if hotspot != p.hotspot { notes.append("pin \(p.designator) moved") } } else { notes.append("pin \(p.designator) is gone") }
        }
        notes += after.keys.filter { !before.contains($0) }.map { "pin \($0) is new" }
        return (fresh, fonts, kept, notes.sorted(), changes, drawing, sheetOnly)
    }

    /// `SchematicEdit.updatePart` on this sheet: the part record `id` keeps its slot and drawing position, its records the update keeps
    /// keep theirs; its other records go and the library's follow it, each subtree whole. `skip`: as `updatedPart`.
    mutating func updatePart(_ id: SchematicNodeID, from choice: PlacingPart, skipping skip: Set<String> = []) throws(CommandError) {
        let (fragment, fonts, kept) = try { () throws(CommandError) in let u = try updatedPart(id, from: choice, skipping: skip); return (u.fragment, u.fonts, u.kept) }()
        let fresh = try separatingImageNames(in: fragment)
        try importImages(from: fresh)
        let subtree = self.subtree(of: id), keeping = Set(kept.values)
        for gone in subtree.subtracting(keeping) { try nodes.remove(gone); copiedRecords[gone] = nil }
        drawingOrder.removeAll { subtree.contains($0) }
        // A pin's carried unique ID left with its old record; a library one another record has is replaced.
        var used: Set<String>? = Set(nodes.ids.compactMap { nodes[$0]?.properties["UNIQUEID"] })
        // The fragment's records owners first, each subtree whole (as `insert` orders them).
        var children: [SchematicNodeID: [SchematicNodeID]] = [:]
        for f in fresh.drawingOrder.dropFirst() { if let p = fresh.nodes[f]!.parent { children[p, default: []].append(f) } }
        let root = fresh.drawingOrder[0]
        var map: [SchematicNodeID: SchematicNodeID] = [root: id], stack = Array((children[root] ?? []).reversed())
        // The part record is the sheet's own (its font indexes the sheet's table).
        var node = fresh.nodes[root]!; node.parent = nodes[id]!.parent
        try nodes.update(id, to: node); copiedRecords[id] = nil
        var at = drawingOrder.firstIndex(of: id)! + 1
        while let f = stack.popLast() {
            stack += (children[f] ?? []).reversed()
            var node = fresh.nodes[f]!; node.parent = map[node.parent!]
            if let mine = kept[f] {
                try nodes.update(mine, to: node); map[f] = mine
            } else {
                try remapFonts(&node, from: fonts)
                if let unique = node.properties["UNIQUEID"] {
                    if unique.isEmpty || used!.contains(unique) { node.properties["UNIQUEID"] = newUniqueID(&used) } else { used!.insert(unique) }
                }
                map[f] = nodes.append(node)
            }
            drawingOrder.insert(map[f]!, at: at); at += 1
        }
    }

    /// Everything `id` owns, at any depth.
    func subtree(of id: SchematicNodeID) -> Set<SchematicNodeID> {
        var subtree: Set<SchematicNodeID> = [], grew = true
        while grew {
            let more = drawingOrder.filter { !subtree.contains($0) && nodes[$0]?.parent.map { $0 == id || subtree.contains($0) } == true }
            grew = !more.isEmpty; subtree.formUnion(more)
        }
        return subtree
    }

    /// The font table of the sheet record (empty without one).
    var fontTable: [SchematicFont] {
        if let root = drawingOrder.first, case let .sheet(_, _, table)? = nodes[root]?.content { table } else { [] }
    }

    /// The part `id` with everything it owns as a standalone fragment (the part without owner, drawing order kept, its images'
    /// bytes) and this sheet's font table: the Update from Library "before" preview, drawn as a placed fragment.
    func partFragment(_ id: SchematicNodeID) -> (fragment: Schematic, fonts: [SchematicFont]) {
        let mine = subtree(of: id).union([id])
        var fragment = Schematic(), map: [SchematicNodeID: SchematicNodeID] = [:]
        for record in drawingOrder where mine.contains(record) { map[record] = fragment.nodes.append(nodes[record]!); fragment.drawingOrder.append(map[record]!) }
        for record in drawingOrder where mine.contains(record) {
            var node = nodes[record]!; node.parent = record == id ? nil : node.parent.flatMap { map[$0] }
            try? fragment.nodes.update(map[record]!, to: node)
            if node.record == .image, let name = node.properties["FILENAME"] { fragment.imageAssets[name] = imageAssets[name] }
        }
        return (fragment, fontTable)
    }
}
