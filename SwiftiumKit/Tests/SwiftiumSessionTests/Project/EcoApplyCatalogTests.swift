import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// eco-place (eco-sync-plan EC1, third source): a footprint only an installed catalog has is found by the ECO compare and
/// placed. bunny-brain copy with one capacitor unlinked on the board (a Component added line) and its project PcbLib moved into the
/// catalog's library folder, so no project or installed PcbLib has the footprint.
@Suite(.serialized) struct EcoApplyCatalogTests {
    static let capacitor = "C0402_0.55MM_HD"

    /// The project, the Local SQLite catalog (its folder holds `Footprints/bunny_brain_D.PcbLib`) and the unlinked capacitor.
    static func setUp() async throws -> (prj: URL, catalog: URL, designator: String) {
        let prj = try EcoApplyTests.copy(EcoApplyPlaceTests.project)
        let catalog = try CatalogFixture.make(), root = catalog.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: root.appending(path: "Footprints"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: prj.deletingLastPathComponent().appending(path: "bunny_brain_D.PcbLib"), to: root.appending(path: "Footprints/bunny_brain_D.PcbLib"))
        let project = try await ProjectSession.open(prj, store: DocumentStore())
        let editor = try await project.pcbEditor(at: try #require(project.mainPCB?.path))
        let current = await editor.current, b = current.document.board
        let texts = b.designatorTexts()
        let cid = try #require(b.components.ids.filter { b.components[$0]!.pattern == capacitor && texts[$0.slot] != nil }
            .sorted { CompiledProject.natural(b.components[$0]!.designator, b.components[$1]!.designator) }
            .first { !EcoApplyPlaceTests.padNets(b, $0.slot).values.contains("") })
        var c = b.components[cid]!
        let designator = c.designator
        c.designator = "X" + c.designator.dropFirst(); c.sourceDesignator = c.designator
        c.sourceUniqueID = String(c.sourceUniqueID.dropLast()) + (c.sourceUniqueID.last == "Z" ? "Y" : "Z")
        var delta = BoardDelta()
        delta.ecoFields = true
        delta.changedComponents[cid.slot] = c
        let textSlot = try #require((0..<b.texts.slotCount).first { b.texts.isLive($0) && b.texts.columns.isDesignator[$0] && b.texts.header.component[$0] == cid.slot })
        guard case var .text(text)? = BoardDelta.row(PrimitiveRef(.texts, UInt32(textSlot)), in: b) else { throw CommandError.invalidArgument("no designator text") }
        text.text = c.designator
        delta.changed[PrimitiveRef(.texts, UInt32(textSlot))] = .text(text)
        _ = try await editor.apply([.delta(delta)], base: current.token, label: "Unlink")
        try await editor.save()
        await project.close()
        return (prj, catalog, designator)
    }

    /// The catalog with `rows` (`(path, item)` of `[Footprint Path 1]` / `[Footprint Ref 1]`), installed on `store`.
    static func install(_ catalog: URL, _ rows: [(String, String)], on store: DocumentStore) async throws {
        try await install([(catalog, rows)], on: store)
    }
    /// Several catalogs, in order; each row's MPN (the key) is `P<n>`. `root`: the library folder (default the catalog's folder).
    static func install(_ catalogs: [(URL, [(String, String)])], root: URL? = nil, on store: DocumentStore) async throws {
        var installed: [ResolvedLibraryLocations] = []
        for (catalog, rows) in catalogs {
            let values = rows.enumerated().map { "(\($0.offset + 1),'P\($0.offset)','','','','\($0.element.0)','\($0.element.1)','','',0,'')" }
            try CatalogFixture.execute(catalog, sql: "DELETE FROM Parts; INSERT INTO Parts VALUES " + values.joined(separator: ",") + ";")
            let folder = root ?? catalog.deletingLastPathComponent()
            let library = RegisteredLibrary(id: UUID(), kind: .sqlite, enabled: true, locations: [.source: catalog.path, .libraryRoot: folder.path])
            installed.append(ResolvedLibraryLocations(library: library, urls: [.source: catalog, .libraryRoot: folder], unavailable: []))
        }
        await store.setInstalledCatalogs(installed)
    }

    static func added(_ lines: [EcoChange], _ designator: String) throws -> EcoChange {
        try #require(lines.first { $0.kind == .componentAdded && $0.subject == designator })
    }

    @Test func catalogOnlyFootprintIsFoundAndPlaced() async throws {
        // The designator text edit is an ECO field change (`savesEcoChanges` on while it applies and saves).
        let (prj, catalog, designator) = try await PcbDocument.$savesEcoChanges.withValue(true) { try await Self.setUp() }
        defer {
            try? FileManager.default.removeItem(at: prj.deletingLastPathComponent().deletingLastPathComponent())
            try? FileManager.default.removeItem(at: catalog.deletingLastPathComponent())
        }
        try await PcbDocument.$savesEcoPlacements.withValue(true) {
            // No catalog installed: not found, as before.
            do {
                let project = try await ProjectSession.open(prj, store: DocumentStore())
                #expect(try Self.added(try await project.ecoDiff().changes, designator).reason == EcoDiff.notFound(Self.capacitor))
                await project.close()
            }
            // A catalog that lacks it: not found.
            do {
                let store = DocumentStore()
                try await Self.install(catalog, [("Footprints/bunny_brain_D.PcbLib", "NO_SUCH_FOOTPRINT")], on: store)
                let project = try await ProjectSession.open(prj, store: store)
                let plan = try await project.ecoEvaluate()
                #expect(try Self.added(plan.lines, designator).reason == EcoDiff.notFound(Self.capacitor))
                #expect(plan.delta.addedComponents.isEmpty)
                await project.close()
            }
            // Two catalog rows naming it in two libraries: ambiguous, with the reason.
            do {
                let root = catalog.deletingLastPathComponent()
                try FileManager.default.copyItem(at: root.appending(path: "Footprints/bunny_brain_D.PcbLib"), to: root.appending(path: "Footprints/second.PcbLib"))
                defer { try? FileManager.default.removeItem(at: root.appending(path: "Footprints/second.PcbLib")) }
                let store = DocumentStore()
                try await Self.install(catalog, [("Footprints/bunny_brain_D.PcbLib", Self.capacitor), ("Footprints/second.PcbLib", Self.capacitor)], on: store)
                let project = try await ProjectSession.open(prj, store: store)
                let reason = try Self.added(try await project.ecoDiff().changes, designator).reason
                #expect(reason == "Footprint \(Self.capacitor) is in catalog.sqlite 2 times (bunny_brain_D.PcbLib, second.PcbLib)")
                await project.close()
            }
            // The catalog has it (lower-case item, as a SQL cell may spell it): found by the compare and placed.
            let store = DocumentStore()
            try await Self.install(catalog, [("Footprints/bunny_brain_D.PcbLib", Self.capacitor.lowercased())], on: store)
            let project = try await ProjectSession.open(prj, store: store)
            #expect(try Self.added(try await project.ecoDiff().changes, designator).reason == nil)
            let plan = try await project.ecoEvaluate()
            #expect(try Self.added(plan.lines, designator).reason == nil)
            let placed = try #require(plan.delta.addedComponents.first)
            #expect(plan.delta.addedComponents.count == 1 && placed.component.pattern == Self.capacitor && !placed.rows.isEmpty)
            #expect(plan.footprints.found[Self.capacitor.uppercased()]?.name == Self.capacitor)
            await project.close()
        }
    }

    /// The parts' own footprint paths come before the by-name lookup (`ecoCatalog` with hand-made placement parts). Two Local
    /// SQLite catalogs, each over its own folder: catalog.sqlite (`Footprints/a.PcbLib`, `Footprints/b.PcbLib`) and other.sqlite
    /// (`Footprints/c.PcbLib`), each a copy of the bunny-brain PcbLib that holds the capacitor.
    @Test func ownFootprintPathComesBeforeTheName() async throws {
        let prj = try EcoApplyTests.copy(EcoApplyPlaceTests.project)
        let first = try CatalogFixture.make(), second = try CatalogFixture.make()
        let other = second.deletingLastPathComponent().appending(path: "other.sqlite")
        try FileManager.default.moveItem(at: second, to: other)
        defer {
            for url in [prj.deletingLastPathComponent().deletingLastPathComponent(), first.deletingLastPathComponent(), other.deletingLastPathComponent()] {
                try? FileManager.default.removeItem(at: url)
            }
        }
        for (catalog, name) in [(first, "a"), (first, "b"), (other, "c")] {
            let folder = catalog.deletingLastPathComponent().appending(path: "Footprints")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: prj.deletingLastPathComponent().appending(path: "bunny_brain_D.PcbLib"), to: folder.appending(path: "\(name).PcbLib"))
        }
        let c = Self.capacitor, k = c.uppercased()
        func part(_ catalog: String = "", row: String = "", path: String = "") -> EcoDiff.Part {
            var p = EcoDiff.Part()
            p.footprintPath = path; p.row = PartProjectKey(table: "Parts", designItemID: row)
            p.catalogKeys = row.isEmpty ? [] : ["\(catalog.uppercased())/PARTS\\\(row)"]
            return p
        }
        func lookup(_ parts: [EcoDiff.Part], _ catalogs: [(URL, [(String, String)])], root: URL? = nil) async throws -> (file: String?, reason: String?) {
            let store = DocumentStore()
            try await Self.install(catalogs, root: root, on: store)
            let project = try await ProjectSession.open(prj, store: store)
            let (found, missing) = try await project.ecoCatalog([k: c], parts: [k: parts])
            await project.close()
            return (found[k]?.entry.source.lastPathComponent, missing[k])
        }
        let two = [(first, [("Footprints/a.PcbLib", c), ("Footprints/b.PcbLib", c)])]
        let ambiguous = "Footprint \(c) is in catalog.sqlite 2 times (a.PcbLib, b.PcbLib)"
        // By name the two rows are ambiguous; a part placed from row P1 takes b, a part from no catalog takes a by its model's file name.
        var r = try await lookup([], two)
        #expect(r.file == nil && r.reason == ambiguous)
        r = try await lookup([part("catalog.sqlite", row: "P1")], two)
        #expect(r.file == "b.PcbLib" && r.reason == nil)
        r = try await lookup([part(path: "D:\\Altium\\Footprints\\a.PcbLib")], two)
        #expect(r.file == "a.PcbLib" && r.reason == nil)
        // Paths that do not resolve (no such file, no such row): by name, as without a path.
        r = try await lookup([part(path: "nowhere.PcbLib"), part("catalog.sqlite", row: "P9")], two)
        #expect(r.file == nil && r.reason == ambiguous)
        r = try await lookup([part(path: "nowhere.PcbLib")], [(first, [("Footprints/a.PcbLib", c)])])
        #expect(r.file == "a.PcbLib" && r.reason == nil)
        // Two lines of the name whose paths pick different entries: one reason, no guess.
        r = try await lookup([part("catalog.sqlite", row: "P0"), part("catalog.sqlite", row: "P1")], two)
        #expect(r.file == nil && r.reason == "Footprint \(c): the parts' footprint paths name 2 different footprints (a.PcbLib, b.PcbLib)")
        // Across catalogs: ambiguous by name (the first no longer wins); a part placed from other.sqlite takes its row there.
        let both = [(first, [("Footprints/a.PcbLib", c)]), (other, [("Footprints/c.PcbLib", c)])]
        r = try await lookup([], both)
        #expect(r.file == nil && r.reason == "Footprint \(c) is in catalog.sqlite, other.sqlite 2 times (a.PcbLib, c.PcbLib)")
        r = try await lookup([part("other.sqlite", row: "P0")], both)
        #expect(r.file == "c.PcbLib" && r.reason == nil)
        // A library folder that is set but cannot be opened says so (not "not set").
        r = try await lookup([], [(first, [("Footprints/a.PcbLib", c)])], root: first.deletingLastPathComponent().appending(path: "gone"))
        #expect(r.file == nil && r.reason?.hasPrefix("Footprint \(c) of catalog.sqlite: Library folder access needs relinking") == true)
    }

    // MARK: IntLibs and a DbLib in one library set (intlib-impl U5a)

    private static func le(_ n: Int) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) }) }
    private static func prop(_ text: String) -> Data { let bytes = Data(text.utf8) + [0]; return le(bytes.count) + bytes }
    private static func block(_ text: String) -> Data { let bytes = Data(text.utf8); return le(bytes.count + 1) + [UInt8(bytes.count)] + bytes }
    /// A SchLib of symbols `(name, footprint)`, each with one PCBLIB model record.
    private static func schLib(_ symbols: [(String, String)]) throws -> Data {
        var header = "|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=\(symbols.count)", keys = "|KEYCOUNT=\(symbols.count)"
        var streams: [String: Data] = [:]
        for (i, s) in symbols.enumerated() {
            header += "|%UTF8%LIBREF\(i)=\(s.0)|COMPDESCR\(i)=|PARTCOUNT\(i)=2"
            keys += "|%UTF8%LIBREF\(i)=\(s.0)|SECTIONKEY\(i)=C\(i)"
            streams["C\(i)/Data"] = prop("|RECORD=1|%UTF8%LIBREFERENCE=\(s.0)|PARTCOUNT=2|COMPONENTDESCRIPTION=") + prop("|RECORD=2|OWNERINDEX=0|OWNERPARTID=1")
                + prop("|RECORD=44") + prop("|RECORD=45|OWNERINDEX=2|MODELNAME=\(s.1)|MODELTYPE=PCBLIB|ISCURRENT=T")
        }
        streams["FileHeader"] = prop(header); streams["SectionKeys"] = prop(keys)
        return try CompoundFile.creating(streams: streams)
    }
    private static func pcbLib(_ names: [String]) throws -> Data {
        let pad = Data([2]) + (0..<6).reduce(Data()) { d, _ in d + le(0) }, track = Data([4]) + le(4) + le(0)
        var streams: [String: Data] = ["FileHeader": le(27) + [27] + Data("PCB 6.0 Binary Library File".utf8)]
        var directory = prop("|KIND=Protel_Advanced_PCB_Library") + le(names.count), keys = le(names.count)
        for (i, name) in names.enumerated() {
            directory += block(name); keys += block(name) + block("F\(i)")
            streams["F\(i)/Data"] = block(name) + pad + track; streams["F\(i)/Header"] = le(2)
            streams["F\(i)/Parameters"] = prop("|PATTERN=\(name)|HEIGHT=0mil|DESCRIPTION=")
        }
        streams["Library/Data"] = directory; streams["SectionKeys"] = keys
        return try CompoundFile.creating(streams: streams)
    }

    /// Owner goal 2026-11-26: two generated IntLibs (ALPHA1 and ALPHA2 share footprint FP_SHARED, BETA1 has FP_B) and a DbLib enabled in one
    /// `LibraryRegistry`: part search, Place Part and the ECO footprint lookup see all three; disabling one IntLib removes only its parts.
    @Test func intLibsAndADbLibWorkTogetherInOneLibrarySet() async throws {
        let catalog = try CatalogFixture.make(), folder = catalog.deletingLastPathComponent()
        let prj = try EcoApplyTests.copy(EcoApplyPlaceTests.project)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: prj.deletingLastPathComponent().deletingLastPathComponent())
        }
        try LibraryFixture.schematic(unknown: false).write(to: folder.appending(path: "part.SchLib"))
        try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET Symbol='Symbol' WHERE __swiftium_id IN (7,11); UPDATE Parts SET MPN='UNIQ' WHERE __swiftium_id=11; DELETE FROM Parts WHERE __swiftium_id=15")
        let dbLib = try CatalogFixture.makeDbLib(for: catalog)
        func compile(_ symbols: [(String, String)], _ footprints: [String], _ name: String) throws -> URL {
            let url = folder.appending(path: name)
            try IntegratedLibraryCompiler.compile(schematicLibraries: [.init(data: try Self.schLib(symbols), path: "C:\\src\\S.SchLib")],
                                                  pcbLibraries: [.init(data: try Self.pcbLib(footprints), path: "C:\\src\\P.PcbLib")]).data.write(to: url)
            return url
        }
        let a = try compile([("ALPHA1", "FP_SHARED"), ("ALPHA2", "FP_SHARED")], ["FP_SHARED"], "A.IntLib")
        let b = try compile([("BETA1", "FP_B")], ["FP_B"], "B.IntLib")
        let registry = try LibraryRegistry(url: folder.appending(path: "libraries.json"))
        let entries = try await registry.add([a, b, dbLib])
        let db = try #require(entries.first { $0.kind == .dblib }), intA = try #require(entries.first { $0.kind == .intlib && $0.locations[.source]?.hasSuffix("A.IntLib") == true })
        try await registry.setLocation(db.id, role: .catalog, url: catalog)
        try await registry.setLocation(db.id, role: .libraryRoot, url: folder)
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        /// What the app does with the enabled set: resolve every library, install the catalogs, load them as Place Part sources.
        func sourcesOfTheSet() async throws -> [PartCatalogSource] {
            var sources: [PartCatalogSource] = [], installed: [ResolvedLibraryLocations] = []
            for entry in await registry.libraries(enabledOnly: true) {
                let locations = try await registry.resolveLocations(entry.id)
                installed.append(locations)
                let (source, issues) = try await PartCatalog.load(try #require(locations.urls[.source]), catalog: locations.urls[.catalog], root: locations.urls[.libraryRoot], store: store, owner: owner)
                #expect(issues.isEmpty)
                sources.append(source)
            }
            await store.setInstalledCatalogs(installed)
            return sources
        }
        func names(_ sources: [PartCatalogSource]) async throws -> [String] { try await PartCatalog.search("", in: sources).map(\.name).sorted() }
        let project = try await ProjectSession.open(prj, store: store)
        let footprints = ["FP_SHARED": "FP_SHARED", "FP_B": "FP_B"]

        let all = try await sourcesOfTheSet()
        #expect(try await names(all) == ["ALPHA1", "ALPHA2", "BETA1", "DUP", "UNIQ"])
        // Place Part: an IntLib part gets its symbol and its footprint link, a DbLib part its symbol (and its row's footprints).
        let rows = try await PartCatalog.search("", in: all)
        for (name, footprint) in [("ALPHA2", "FP_SHARED"), ("BETA1", "FP_B")] {
            let choice = try await PartCatalog.prepare(try #require(rows.first { $0.name == name }))
            let placed = try #require(SchematicObjects(try choice.edit(at: .init()).apply(to: SchematicDocument.newSheet().schematic)).components.first)
            #expect(placed.libraryReference == name && placed.implementations.filter { $0.modelType.uppercased() == "PCBLIB" }.map(\.modelName) == [footprint])
        }
        let dbChoice = try await PartCatalog.prepare(try #require(try await PartCatalog.search("CAF", in: all).first))
        #expect(dbChoice.database != nil)
        #expect(try #require(SchematicObjects(try dbChoice.edit(at: .init()).apply(to: SchematicDocument.newSheet().schematic)).components.first).libraryReference == "Symbol")
        // ECO footprint lookup: the IntLib footprints are found by name, the shared one once.
        var (found, missing) = try await project.ecoCatalog(footprints)
        #expect(found["FP_SHARED"]?.entry.source.lastPathComponent == "A.IntLib" && found["FP_B"]?.entry.source.lastPathComponent == "B.IntLib" && missing.isEmpty)

        // Disabling one IntLib removes only its parts and footprints.
        try await registry.setEnabled(intA.id, enabled: false)
        let rest = try await sourcesOfTheSet()
        #expect(try await names(rest) == ["BETA1", "DUP", "UNIQ"])
        (found, missing) = try await project.ecoCatalog(footprints)
        #expect(found["FP_SHARED"] == nil && found["FP_B"]?.entry.source.lastPathComponent == "B.IntLib")
        await project.close()
        #expect(await store.releaseCatalog(owner))
    }
}
