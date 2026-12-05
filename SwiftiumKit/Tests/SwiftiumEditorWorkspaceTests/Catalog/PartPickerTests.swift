import CoreGraphics
import Foundation
import Network
import SwiftiumEditor
import SwiftiumEditorLibrary
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSQL
import SwiftiumEditorSchematic
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditor
import SwiftiumEditorWorkspace

private func pickerLibrary(_ name: String, description: String = "A distinct description", footprint: String = "FP", partCount: Int = 1) -> Data {
    func prop(_ value: String) -> [UInt8] {
        let bytes = Array((value + "\0").data(using: .windowsCP1252)!), count = UInt32(bytes.count)
        return (0..<4).map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) } + bytes
    }
    return Data(TestCFB([
        ("FileHeader", prop("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=\(name)|COMPDESCR0=\(description)|")),
        ("\(name)/Data", prop("|RECORD=1|LIBREFERENCE=\(name)|COMPONENTDESCRIPTION=\(description)|PARTCOUNT=\(partCount + 1)|DISPLAYMODECOUNT=1|HELPURL=www.example.test/datasheet.pdf|")
            + prop("|RECORD=34|OWNERINDEX=0|TEXT=U?|")
            + prop("|RECORD=13|OWNERINDEX=0|LOCATION.X=0|LOCATION.Y=0|CORNER.X=10|CORNER.Y=0|")
            + prop("|RECORD=41|OWNERINDEX=0|NAME=Value|TEXT=original|")
            + prop("|RECORD=44|OWNERINDEX=0|")
            + prop("|RECORD=45|OWNERINDEX=4|MODELNAME=\(footprint)|MODELTYPE=PCBLIB|ISCURRENT=T|DATAFILECOUNT=1|MODELDATAFILEENTITY0=\(footprint)|MODELDATAFILEKIND0=PCBLib|USECOMPONENTLIBRARY=T|DATALINKSLOCKED=T|DATABASEDATALINKSLOCKED=T|")
            + prop("|RECORD=46|OWNERINDEX=5|") + prop("|RECORD=48|OWNERINDEX=5|")),
    ]).bytes)
}
@MainActor func pickerWait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    #expect(condition(), sourceLocation: sourceLocation)
}
extension PartPicker {
    /// The loaded rows of the shown table, in tree order (folded groups included).
    var rows: [PartQueryRow] {
        func walk(_ group: PartQueryGroup) -> [PartQueryRow] { group.rows + group.groups.flatMap(walk) }
        return result.map { walk($0.tree) } ?? []
    }
    func table(_ name: String) -> PartCategoryID? { categories.first { $0.name == name }?.id }
}
@MainActor func pickerWindow(project: Bool = true, store: DocumentStore = .shared) async throws -> (BoardViewModel, SheetViewer, URL) {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try binarySchematic("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n").write(to: folder.appending(path: "Sheet.SchDoc"))
    try pickerLibrary("First").write(to: folder.appending(path: "A.SchLib"))
    try pickerLibrary("Chosen", description: "Découpling component", footprint: "ChosenFootprint").write(to: folder.appending(path: "B.SchLib"))
    let settings = LibrarySettingsModel(url: folder.appending(path: "libraries.json"))
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings, store: store)
    if project {
        let url = folder.appending(path: "Project.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=Sheet.SchDoc\n[Document2]\nDocumentPath=A.SchLib\n[Document3]\nDocumentPath=B.SchLib\n".utf8).write(to: url)
        await model.openProject(url)
        let p = try #require(model.projects.first)
        model.open(try #require(p.references.compactMap { DocumentTab(project: p.url, reference: $0) }.first { $0.kind == .schematic }))
    } else { await model.openDocument(folder.appending(path: "Sheet.SchDoc")) }
    let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
    try await pickerWait { viewer.document != nil && viewer.scene != nil }
    return (model, viewer, folder)
}

@MainActor @Test(.isolatedSettings) func placePartModalSearchesEveryProjectLibraryAndKeepsChosenSymbol() async throws {
    let (model, viewer, folder) = try await pickerWindow()
    defer { try? FileManager.default.removeItem(at: folder) }
    viewer.tool = .wire
    let context = CommandContext(model: model), commands = EditorCommand.all.filter { $0.isAvailable(context) }
    var letters = LetterSequence(), command: EditorCommand?
    for key in "PP" { let (_, matched) = letters.press(String(key), commands) { $0.isEnabled(context) }; command = matched ?? command }
    try #require(command).run(context)
    let picker = try #require(model.partPicker)
    #expect(viewer.tool == .wire && viewer.undoCount == 0)
    await picker.load(model: model)
    try await pickerWait { !picker.busy && picker.choice != nil }
    #expect(Set(picker.categories.map(\.name)) == ["A.SchLib", "B.SchLib"] && picker.rows.map(\.key) == ["First"])
    // The shown table has no match: the first table that has one is shown.
    picker.query = "decoupling"
    try await pickerWait { !picker.busy && picker.choice?.item.name == "Chosen" }
    #expect(picker.scene != nil && picker.footprints == ["ChosenFootprint"])
    let paper = try #require(picker.scene?.objects.first)
    #expect(paper.color == DisplaySettings.theme.paper)
    #expect({ if case .pad = paper.geometry { true } else { false } }())
    #expect(picker.parameters.first { $0.name == "Value" }?.value == "original")
    #expect(picker.datasheet?.absoluteString == "https://www.example.test/datasheet.pdf")
    model.cancelPartPicker(picker); await picker.close()
    #expect(viewer.tool == .wire && viewer.undoCount == 0)
    model.choosePart()
    let again = try #require(model.partPicker)
    #expect(again.query == "decoupling" && again.selection == picker.selection)
    await again.load(model: model)
    try await pickerWait { !again.busy && again.choice != nil }
    model.placePart(again)
    #expect(model.partPicker == nil && viewer.tool == .part)
    viewer.click(.init(x: 5_000_000, y: 5_000_000)); await viewer.editsApplied()
    try await pickerWait { viewer.isCurrent && SchematicObjects(viewer.document!).components.count == 1 }
    let part = try #require(SchematicObjects(viewer.document!).components.first)
    #expect(part.libraryReference == "Chosen" && part.footprint == "ChosenFootprint")
    #expect(viewer.undoCount == 1)
    viewer.escape(); await viewer.undo(); try await pickerWait { viewer.isCurrent }
    #expect(SchematicObjects(viewer.document!).components.isEmpty)
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartDoubleClickPreparesUnselectedResultAndDropsClosedWork() async throws {
    let (model, viewer, folder) = try await pickerWindow()
    defer { try? FileManager.default.removeItem(at: folder) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && picker.choice != nil }
    picker.select(try #require(picker.table("B.SchLib"))); try await pickerWait { !picker.busy && picker.choice?.item.name == "Chosen" }
    let chosen = try #require(picker.rows.first { $0.key == "Chosen" })
    picker.selection = nil
    #expect(await picker.preparedSelection(chosen.id))
    model.placePart(picker)
    #expect(viewer.symbol?.item.name == "Chosen" && model.partPicker == nil)
    viewer.escape(); viewer.tool = .port
    model.choosePart(); let late = try #require(model.partPicker)
    await late.load(model: model)
    late.query = "First"; model.cancelPartPicker(late); await late.close()
    #expect(!(await late.preparedSelection(chosen.id)))
    model.placePart(late)
    #expect(viewer.tool == .port && viewer.undoCount == 0)
    model.choosePart(); let switched = try #require(model.partPicker)
    model.selectedTab = nil
    #expect(model.partPicker == nil)
    await switched.load(model: model); model.placePart(switched)
    #expect(viewer.tool == .port)
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartUsesConfiguredLibrariesAndOpenOfflineCatalogRows() async throws {
    let (model, viewer, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let enabled = folder.appending(path: "B.SchLib"), disabled = folder.appending(path: "A.SchLib")
    let broken = folder.appending(path: "Broken.IntLib")
    try Data("invalid integrated library".utf8).write(to: broken)
    await model.librarySettings.add([enabled, disabled, broken])
    let entry = try #require(model.librarySettings.libraries.first { $0.library.locations[.source] == disabled.path })
    await model.librarySettings.setEnabled(entry.library, false)
    let catalogURL = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: catalogURL.deletingLastPathComponent()) }
    try CatalogFixture.execute(catalogURL, sql: "UPDATE Parts SET MPN='PART-' || __swiftium_id WHERE __swiftium_id IN (7,11)")
    try pickerLibrary("S").write(to: catalogURL.deletingLastPathComponent().appending(path: "part.SchLib"))
    let browser = try #require(await model.openCatalog(catalogURL))
    await browser.grantRoot(catalogURL.deletingLastPathComponent())
    model.selectedTab = viewer.tab
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && !picker.rows.isEmpty }
    #expect(picker.categories.contains { $0.name == "B.SchLib" })
    try await pickerWait { picker.choice != nil }
    #expect(picker.searchError != nil)
    #expect(Set(picker.sourceNames) == [enabled.lastPathComponent, catalogURL.lastPathComponent])
    #expect(!picker.categories.contains { $0.name == "A.SchLib" })
    picker.query = "second"; try await pickerWait { !picker.busy && picker.choice?.database?.record.key.row == 11 }
    #expect(picker.footprints == ["FP", "ALT"] && picker.parameters.first { $0.name == "Value" }?.value == "second")
    model.placePart(picker)
    viewer.click(.init(x: 5_000_000, y: 5_000_000)); await viewer.editsApplied()
    try await pickerWait { viewer.isCurrent && SchematicObjects(viewer.document!).components.count == 1 }
    let part = try #require(SchematicObjects(viewer.document!).components.first)
    #expect(part.parameters.first { $0.name == "Value" }?.value == "second")
    #expect(part.implementations.map(\.modelName) == ["FP", "ALT"])
    viewer.escape(); await viewer.undo(); try await pickerWait { viewer.isCurrent }
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartSettingsEnableLoadsSchLibAndReportsEmptyStates() async throws {
    let (model, _, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    model.choosePart(); let empty = try #require(model.partPicker)
    await empty.load(model: model); try await pickerWait { !empty.busy }
    #expect(empty.categories.isEmpty && empty.rows.isEmpty && empty.sourceNames.isEmpty)
    #expect(empty.emptyTitle == "No parts found")
    #expect(empty.emptyDescription == "Open a project library or enable a library in Settings > Libraries.")
    model.cancelPartPicker(empty); await empty.close()
    let library = folder.appending(path: "B.SchLib")
    let entry = try await model.librarySettings.configure(library)
    #expect(!entry.enabled)
    // These are the same model calls used by the Settings enable toggle.
    await model.librarySettings.setEnabled(entry, true)
    #expect(model.librarySettings.error == nil)
    await model.librarySettings.reload()
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy }
    #expect(picker.rows.map(\.key) == ["Chosen"] && picker.issues.isEmpty)
    #expect(picker.sourceNames == ["B.SchLib"])
    picker.query = "no matching component"
    try await pickerWait { !picker.busy }
    #expect(picker.rows.isEmpty && picker.emptyTitle == "No parts match")
    #expect(picker.emptyDescription == "Sources searched: B.SchLib.")
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings, arguments: ["unresolved", "load", "search"])
func placePartSettingsUnavailableSourcesDoNotClaimSuccessfulSearch(failure: String) async throws {
    let (model, _, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = folder.appending(path: failure == "search" ? "Unavailable.IntLib" : "Unavailable.SchLib")
    try (failure == "unresolved" ? pickerLibrary("Unavailable") : Data("invalid library".utf8)).write(to: library)
    let settings = model.librarySettings, entry = try await settings.configure(library)
    #expect(!entry.enabled)
    // Use the Settings enable toggle path before simulating lost source access.
    await settings.setEnabled(entry, true)
    #expect(settings.error == nil)
    if failure == "unresolved" {
        let url = folder.appending(path: "libraries.json")
        var config = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var entries = try #require(config["entries"] as? [[String: Any]])
        var locations = try #require(entries[0]["locations"] as? [String: Any])
        var source = try #require(locations["source"] as? [String: Any])
        source["bookmark"] = Data("invalid bookmark fixture".utf8).base64EncodedString()
        locations["source"] = source; entries[0]["locations"] = locations; config["entries"] = entries
        try JSONSerialization.data(withJSONObject: config).write(to: url)
    }
    await settings.reload()
    #expect(settings.error == nil && settings.libraries.first?.library.enabled == true)
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy }
    #expect(picker.rows.isEmpty && picker.sourceNames.isEmpty && picker.choice == nil)
    #expect(picker.emptyTitle == "No parts found")
    #expect(picker.emptyDescription == "Open a project library or enable a library in Settings > Libraries.")
    if failure == "search" {
        #expect(picker.searchError?.contains(library.lastPathComponent) == true)
    } else {
        #expect(picker.issues.contains { $0.contains(library.lastPathComponent) })
        if failure == "unresolved" { #expect(picker.issues.contains { $0.contains("source access needs relinking") }) }
    }
    picker.query = "no matching component"; try await pickerWait { !picker.busy }
    #expect(picker.sourceNames.isEmpty && picker.emptyTitle == "No parts found")
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartEnabledCatalogSurvivesInvalidFolderAndRecoversPlacement() async throws {
    let (model, _, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalog = try CatalogFixture.make(), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET MPN='PART-' || __swiftium_id WHERE __swiftium_id IN (7,11)")
    let source = try CatalogFixture.makeDbLib(for: catalog)
    try pickerLibrary("S").write(to: root.appending(path: "part.SchLib"))
    // Settings can retain a folder that the geometry resolver must refuse.
    let history = root.appending(path: "History", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
    let settings = model.librarySettings, entry = try await settings.configure(source)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    await settings.setLocation(entry.id, role: .libraryRoot, url: history)
    await settings.setEnabled(entry, true)
    #expect(settings.error == nil && settings.libraries.first?.library.enabled == true)
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy }
    #expect(!picker.rows.isEmpty && picker.sourceNames == ["SQL.DbLib"])
    #expect(picker.issues.contains { $0.contains("SQL.DbLib") && $0.contains("Library folder access needs relinking") && $0.contains("Settings > Libraries") })
    let row = try #require(picker.rows.first)
    #expect(!(await picker.preparedSelection(row.id)) && picker.choice == nil)
    picker.query = "no matching component"; try await pickerWait { !picker.busy }
    #expect(picker.rows.isEmpty && picker.emptyTitle == "No parts match")
    #expect(picker.emptyDescription.contains("SQL.DbLib") && !picker.issues.isEmpty)
    model.cancelPartPicker(picker); await picker.close()
    await settings.setLocation(entry.id, role: .libraryRoot, url: root)
    model.choosePart(); let repaired = try #require(model.partPicker)
    repaired.query = "second"
    await repaired.load(model: model)
    try await pickerWait { !repaired.busy && repaired.choice?.item.name == "S" }
    #expect(repaired.issues.isEmpty && repaired.choice?.database?.record.key.row == 11)
    model.cancelPartPicker(repaired); await repaired.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings, arguments: ["dblib", "sqlite"])
func placePartRealParalaXLibraryUsesSettingsAndResolvesSymbol(kind: String) async throws {
#if os(iOS)
    try Test.cancel("libraries corpus requires the host checkout")
#else
    let corpus = Corpus.libraries
    guard FileManager.default.fileExists(atPath: corpus.path) else { try Test.cancel("libraries corpus missing") }
    let root = corpus.appending(path: "ParalaX", directoryHint: .isDirectory)
    let catalog = root.appending(path: "Swiftium/import-2026-10-17/catalog.sqlite")
    let source = kind == "dblib" ? root.appending(path: "SQL.DbLib") : catalog
    let (model, _, folder) = try await pickerWindow(project: false, store: DocumentStore())
    defer { try? FileManager.default.removeItem(at: folder) }
    // Use the Add, location pickers and enable toggle from Settings > Libraries.
    let settings = model.librarySettings
    await settings.add([source])
    try #require(settings.error == nil, "Add library: \(settings.error ?? "none")")
    let entry = try #require(settings.libraries.first?.library)
    if kind == "dblib" {
        await settings.setLocation(entry.id, role: .catalog, url: catalog)
        try #require(settings.error == nil, "Link catalog: \(settings.error ?? "none")")
    }
    await settings.setLocation(entry.id, role: .libraryRoot, url: root)
    try #require(settings.error == nil, "Link library folder: \(settings.error ?? "none")")
    await settings.setEnabled(entry, false)
    try #require(settings.error == nil, "Disable library: \(settings.error ?? "none")")
    await settings.setEnabled(entry, true)
    try #require(settings.error == nil, "Enable library: \(settings.error ?? "none")")
    await settings.reload()
    try #require(settings.error == nil, "Reload libraries: \(settings.error ?? "none")")
    let saved = try #require(settings.libraries.first)
    #expect(saved.library.enabled && saved.library.id == entry.id)
    #expect(saved.library.kind == (kind == "dblib" ? .dblib : .sqlite))
    #expect(saved.library.locations[.source] == source.path && saved.library.locations[.libraryRoot] == root.path)
    #expect(saved.library.locations[.catalog] == (kind == "dblib" ? catalog.path : nil))
    #expect(saved.locations.allSatisfy { $0.state == .ready })
    model.choosePart(); let picker = try #require(model.partPicker)
    picker.query = "383K"
    await picker.load(model: model)
    try await pickerWait { !picker.busy }
    picker.select(try #require(picker.table("PAS_RESC"))); try await pickerWait { !picker.busy }
    #expect(!picker.rows.isEmpty && picker.sourceNames == [source.lastPathComponent])
    // Thirty-odd mapped parameters: the key, Description and four parameters show until Columns adds more.
    #expect(picker.visibleColumns.count == 6 && picker.visibleColumns.allSatisfy { !$0.isReserved } && picker.visibleColumns[0].isKey)
    #expect(picker.emptyTitle != "No parts found" && !picker.emptyDescription.contains("enable a library"))
    #expect(picker.issues.isEmpty && picker.searchError == nil)
    let row = try #require(picker.rows.first { $0.description == "RES SMD 383K OHM 1% 1/4W 1206" })
    #expect(await picker.preparedSelection(row.id))
    let choice = try #require(picker.choice)
    #expect(choice.item.name == "RESC" && choice.database?.record.key.table == "PAS_RESC")
    #expect(picker.scene != nil && picker.error == nil)
    let reference = try #require(choice.database?.references.first { $0.kind == .symbol })
    #expect(reference.path == "Symbols/Passives/RESC.SchLib" && reference.item == choice.item.name)
    let resolver = try CatalogReferenceResolver(root: root)
    let resolved = try await resolver.resolve(reference)
    #expect(resolved.status == .found && resolved.candidates.count == 1)
    #expect(resolved.candidates.first?.source == root.appending(path: "Symbols/Passives/RESC.SchLib").resolvingSymlinksInPath())
    #expect(model.catalogs.isEmpty && model.libraryViewers.isEmpty)
    // Owner decision: keyless tables stay listed, every row shown with the reason it cannot be placed.
    picker.query = ""
    for table in ["BOM_CON", "PAS_GDT"] {
        picker.select(try #require(picker.table(table)))
        try await pickerWait { !picker.busy && picker.category?.table == table && picker.result != nil }
        #expect(picker.tableRefusal?.contains("no key field") == true && picker.choice == nil)
        #expect(picker.rows.allSatisfy { $0.refusal == picker.tableRefusal } && (picker.rows.isEmpty || picker.selectedRow?.refusal != nil))
    }
    #expect(picker.categories.count == 45 && picker.categories.reduce(0) { $0 + $1.total } == 11_117)
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
#endif
}

@MainActor @Test(.isolatedSettings) func placePartUsesConfiguredOfflineDbLibWithoutOpeningLibraryTabs() async throws {
    let (model, viewer, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalog = try CatalogFixture.make(), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET MPN='PART-' || __swiftium_id WHERE __swiftium_id IN (7,11)")
    let source = try CatalogFixture.makeDbLib(for: catalog)
    try pickerLibrary("S").write(to: root.appending(path: "part.SchLib"))
    await model.librarySettings.add([source])
    let entry = try #require(model.librarySettings.libraries.first)
    await model.librarySettings.setLocation(entry.library.id, role: .catalog, url: catalog)
    await model.librarySettings.setLocation(entry.library.id, role: .libraryRoot, url: root)
    let original = try Data(contentsOf: source)
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model)
    picker.query = "café"  // SQLite LIKE folds ASCII case only, not the accent of "Café" (owner Q5)
    try await pickerWait { !picker.busy && picker.choice?.database?.record.key.row == 7 }
    #expect(model.catalogs.isEmpty && model.libraryViewers.isEmpty)
    #expect(picker.choice?.library == "SQL.DbLib" && picker.footprints == ["FP", "ALT"])
    model.placePart(picker)
    #expect(viewer.symbol?.database?.record.key.row == 7 && viewer.tool == .part)
    #expect(try Data(contentsOf: source) == original)
    viewer.escape(); #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartUsesConfiguredRootForFileOpenedRawSQLite() async throws {
    let (model, viewer, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalog = try CatalogFixture.make(), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET MPN='PART-' || __swiftium_id WHERE __swiftium_id IN (7,11)")
    try pickerLibrary("S").write(to: root.appending(path: "part.SchLib"))
    await model.librarySettings.add([catalog])
    let entry = try #require(model.librarySettings.libraries.first)
    await model.librarySettings.setLocation(entry.library.id, role: .libraryRoot, url: root)
    await model.openFile(catalog)
    let browser = try #require(model.catalogs.values.first)
    #expect(browser.libraryRoot == nil && browser.session != nil)
    model.selectedTab = viewer.tab
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); picker.query = "second"
    try await pickerWait { !picker.busy && picker.choice?.database?.record.key.row == 11 }
    #expect(picker.rows.count == 1 && picker.footprints == ["FP", "ALT"])
    model.placePart(picker)
    viewer.click(.init(x: 5_000_000, y: 5_000_000)); await viewer.editsApplied()
    try await pickerWait { viewer.isCurrent && SchematicObjects(viewer.document!).components.count == 1 }
    let part = try #require(SchematicObjects(viewer.document!).components.first)
    #expect(part.parameters.first { $0.name == "Value" }?.value == "second")
    #expect(part.implementations.map(\.modelName) == ["FP", "ALT"])
    viewer.escape(); await viewer.undo(); try await pickerWait { viewer.isCurrent }
    // A browser's explicit root wins over a subsequently changed configured root.
    await browser.grantRoot(root)
    await model.librarySettings.setLocation(entry.library.id, role: .libraryRoot, url: folder)
    model.choosePart(); let again = try #require(model.partPicker)
    await again.load(model: model); again.query = "second"
    try await pickerWait { !again.busy && again.choice?.database?.record.key.row == 11 }
    #expect(again.footprints == ["FP", "ALT"])
    model.cancelPartPicker(again); await again.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartUsesConfiguredRootForFileOpenedDbLib() async throws {
    let (model, viewer, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalog = try CatalogFixture.make(), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET MPN='PART-' || __swiftium_id WHERE __swiftium_id IN (7,11)")
    try pickerLibrary("S").write(to: root.appending(path: "part.SchLib"))
    let source = try CatalogFixture.makeDbLib(for: catalog)
    let browser = try #require(await model.openCatalog(source, backingCatalog: catalog))
    #expect(browser.libraryRoot == nil)
    await model.librarySettings.add([source])
    let entry = try #require(model.librarySettings.libraries.first)
    await model.librarySettings.setLocation(entry.library.id, role: .catalog, url: catalog)
    await model.librarySettings.setLocation(entry.library.id, role: .libraryRoot, url: root)
    #expect(browser.libraryRoot == nil && browser.session != nil)
    model.selectedTab = viewer.tab
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); picker.query = "second"
    try await pickerWait { !picker.busy && picker.choice?.database?.record.key.row == 11 }
    #expect(picker.rows.count == 1 && picker.footprints == ["FP", "ALT"])
    model.placePart(picker)
    viewer.click(.init(x: 5_000_000, y: 5_000_000)); await viewer.editsApplied()
    try await pickerWait { viewer.isCurrent && SchematicObjects(viewer.document!).components.count == 1 }
    let part = try #require(SchematicObjects(viewer.document!).components.first)
    #expect(part.parameters.first { $0.name == "Value" }?.value == "second")
    #expect(part.implementations.map(\.modelName) == ["FP", "ALT"])
    viewer.escape(); await viewer.undo(); try await pickerWait { viewer.isCurrent }
    // A browser's explicit root wins over a subsequently changed configured root.
    await browser.grantRoot(root)
    await model.librarySettings.setLocation(entry.library.id, role: .libraryRoot, url: folder)
    model.choosePart(); let again = try #require(model.partPicker)
    await again.load(model: model); again.query = "second"
    try await pickerWait { !again.busy && again.choice?.database?.record.key.row == 11 }
    #expect(again.footprints == ["FP", "ALT"])
    model.cancelPartPicker(again); await again.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartUnitBPreviewPlacementAndSessionMemory() async throws {
    let (model, viewer, folder) = try await pickerWindow()
    defer { try? FileManager.default.removeItem(at: folder) }
    try LibraryFixture.schematic(unknown: false).write(to: folder.appending(path: "B.SchLib"))
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model)
    picker.query = "Symbol"
    try await pickerWait { !picker.busy && picker.choice != nil }
    #expect(picker.partCount == 2)
    picker.part = 2
    try await pickerWait { picker.choice?.part == 2 && picker.scene != nil }
    let bScene = picker.scene
    model.cancelPartPicker(picker); await picker.close()
    model.choosePart(); let again = try #require(model.partPicker)
    await again.load(model: model)
    try await pickerWait { !again.busy && again.choice?.part == 2 }
    #expect(again.part == 2 && bScene != nil)
    model.placePart(again)
    #expect(viewer.symbol?.part == 2)
    viewer.click(.init(x: 5_000_000, y: 5_000_000)); await viewer.editsApplied()
    try await pickerWait { viewer.isCurrent && SchematicObjects(viewer.document!).components.count == 1 }
    let part = try #require(SchematicObjects(viewer.document!).components.first)
    #expect(part.currentPart == 2)
    viewer.escape(); await viewer.undo(); try await pickerWait { viewer.isCurrent }
    model.choosePart(); let other = try #require(model.partPicker)
    await other.load(model: model); other.query = "First"
    try await pickerWait { !other.busy && other.choice?.item.name == "First" }
    #expect(other.part == 1 && other.choice?.part == 1 && other.partCount == 1)
    model.cancelPartPicker(other); await other.close()
    #expect(await model.closeAll())
}

/// N3's query fixture (Parts with mapped Description/Value, keyless BOM_CON) as an enabled offline DbLib with its symbol.
@MainActor private func pickerQueryLibrary(_ model: BoardViewModel, extraRows: Int = 0, sql: String = "") async throws -> URL {
    let catalog = try CatalogFixture.makePartQuery(extraRows: extraRows), root = catalog.deletingLastPathComponent()
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET MPN='PART-' || __swiftium_id WHERE __swiftium_id IN (7,11);" + sql)
    try pickerLibrary("S").write(to: root.appending(path: "part.SchLib"))
    let source = try CatalogFixture.makeDbLib(for: catalog)
    await model.librarySettings.add([source])
    let entry = try #require(model.librarySettings.libraries.first)
    await model.librarySettings.setLocation(entry.library.id, role: .catalog, url: catalog)
    await model.librarySettings.setLocation(entry.library.id, role: .libraryRoot, url: root)
    return root
}

@MainActor @Test(.isolatedSettings) func placePartDetailsKeepHiddenEmptyAndNullParameters() async throws {
    let (model, _, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try await pickerQueryLibrary(model, sql: "UPDATE Parts SET Value='', Stock=NULL;")
    defer { try? FileManager.default.removeItem(at: root) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model)
    try await pickerWait { !picker.busy && picker.choice != nil }
    let before = picker.details
    #expect(before.contains { $0.name == "Value" && $0.value.isEmpty })
    #expect(before.contains { $0.name == "Stock" && $0.value == "NULL" })
    for column in picker.columns { picker.setColumn(column.name, visible: false) }
    #expect(picker.visibleColumns.isEmpty)
    #expect(picker.details.map(\.name) == before.map(\.name))
    #expect(picker.details.map(\.value) == before.map(\.value))
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartModalTablesFiltersGroupsKeyboardAndRememberedView() async throws {
    let (model, _, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try await pickerQueryLibrary(model, extraRows: 60)
    defer { try? FileManager.default.removeItem(at: root) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && picker.choice != nil }
    // One table at a time; reserved association columns are hidden by default.
    #expect(picker.categories.map(\.name) == ["Parts", "BOM_CON"] && picker.category?.table == "Parts")
    // Every row at once: no "more" line (owner 2026-11-22).
    #expect(picker.result?.total == picker.categories[0].total && picker.rows.count == picker.categories[0].total)
    #expect(picker.visibleColumns.map(\.name) == ["MPN", "Unmapped", "Value", "Stock"] && picker.columns.contains { $0.isReserved })
    // A keyless table stays listed; its rows show why they cannot be placed.
    picker.select(try #require(picker.table("BOM_CON"))); try await pickerWait { !picker.busy && picker.category?.table == "BOM_CON" }
    #expect(!picker.rows.isEmpty && picker.rows.allSatisfy { $0.refusal != nil } && picker.tableRefusal != nil)
    #expect(picker.selectedRow?.refusal != nil && picker.choice == nil)
    picker.select(try #require(picker.table("Parts"))); try await pickerWait { !picker.busy && picker.category?.table == "Parts" && picker.choice != nil }
    // Free text drives the table counts.
    picker.query = "capacitor"; try await pickerWait { !picker.busy && picker.result?.total == 2 }
    #expect(picker.categories.first { $0.name == "Parts" }?.matching == 2 && picker.categories.first { $0.name == "BOM_CON" }?.matching == 0)
    picker.query = ""; try await pickerWait { !picker.busy && picker.result?.total ?? 0 > 2 }
    // Value checkboxes and an engineering bound, each removable.
    // "+ Filter" values load when the popover opens a column, once per result; a superseded load (another column) is dropped.
    #expect(picker.facet("Unmapped") == nil)
    picker.loadFacet("Value"); picker.loadFacet("Unmapped"); #expect(picker.loadingFacet)
    try await pickerWait { !picker.loadingFacet && picker.facet("Unmapped") != nil }
    #expect(picker.facet("Value") == nil && picker.facet("Unmapped")?.values.contains { $0.value == "resistor" } == true)
    picker.addFilter(try #require(PartFilterChip.values("Unmapped", ["resistor"])))
    try await pickerWait { !picker.busy && picker.chips.count == 1 }
    // The new result loads the shown column again; its own filter is left out (the disjunctive rule).
    try await pickerWait { !picker.loadingFacet && picker.facet("Unmapped") != nil }
    #expect(picker.facet("Unmapped")?.values.contains { $0.value == "capacitor" } == true)
    picker.loadFacet(nil)
    let resistors = try #require(picker.result?.total)
    let bound = try #require(PartFilterChip.bound("Value", atLeast: true, "4k"))
    #expect(bound.label == "Value ≥ 4k" && PartFilterChip.bound("Value", atLeast: true, "much") == nil)
    picker.addFilter(bound); try await pickerWait { !picker.busy && picker.result?.total == resistors - 1 }
    #expect(!picker.rows.contains { $0.key == "PART-11" })
    picker.removeFilter(bound); try await pickerWait { !picker.busy && picker.result?.total == resistors }
    picker.removeFilter(picker.chips[0]); try await pickerWait { !picker.busy && picker.chips.isEmpty && picker.result?.total ?? 0 > resistors }
    // Group levels, folding, a whole open group, and the keyboard.
    picker.setGrouping(["Unmapped", "Value"]); try await pickerWait { !picker.busy && picker.result?.tree.groups.isEmpty == false }
    #expect(picker.view.grouping == ["Unmapped", "Value"])
    picker.moveGroup("Value", before: "Unmapped"); try await pickerWait { !picker.busy && picker.result?.tree.groups.contains { $0.value == "10k" } == true }
    #expect(picker.view.grouping == ["Value", "Unmapped"])
    picker.setGrouping(["Value"]); try await pickerWait { !picker.busy && picker.view.grouping == ["Value"] }
    let tenK = try #require(picker.result?.tree.groups.first { $0.value == "10k" })
    #expect(tenK.count > 50)
    if !picker.isExpanded(["10k"]) { picker.toggle(["10k"]) }
    #expect(tenK.rows.count == tenK.count)
    let row = try #require(picker.items.first { if case let .row(row) = $0 { row.cells["Value"] == .text("10k") } else { false } })
    picker.focus(row)
    picker.fold(false); #expect(picker.cursor == PartTreeItem.groupID(["10k"]))
    picker.fold(false); #expect(!picker.isExpanded(["10k"]))
    picker.fold(true); #expect(picker.isExpanded(["10k"]))
    picker.fold(true); #expect(picker.cursor == row.id && picker.selection == row.id)
    picker.move(-1); #expect(picker.cursor == PartTreeItem.groupID(["10k"]))
    // Natural sort, then hide a column.
    picker.setGrouping([]); picker.setSort(.init(column: "Value"))
    try await pickerWait { !picker.busy && picker.view.sort?.column == "Value" && picker.result?.tree.groups.isEmpty == true }
    // Database collation order (BINARY, NULL and '' first), not natural order (owner Q7).
    let values = picker.rows.compactMap { $0.cells["Value"] }.map(\.partValue).filter { $0 != "(empty)" }
    #expect(!values.isEmpty && values == values.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
    picker.setColumn("Value", visible: false)
    #expect(picker.visibleColumns.map(\.name) == ["MPN", "Unmapped", "Stock"])
    // The menu toggles several fields at once (a folded column), keeping the source order.
    picker.setColumns(["MPN", "Stock"], visible: false); #expect(picker.visibleColumns.map(\.name) == ["Unmapped"])
    picker.setColumns(["Stock", "MPN"], visible: true); #expect(picker.visibleColumns.map(\.name) == ["MPN", "Unmapped", "Stock"])
    picker.setGrouping(["Unmapped"]); try await pickerWait { !picker.busy && picker.view.grouping == ["Unmapped"] }
    picker.addFilter(try #require(PartFilterChip.values("Unmapped", ["capacitor"]))); try await pickerWait { !picker.busy && picker.result?.total == 2 }
    let category = try #require(picker.category)
    model.cancelPartPicker(picker); await picker.close()
    // The table's columns, filters, grouping and sort are remembered (app preferences).
    let chips = picker.chips
    #expect(chips.count == 1)
    #expect(PartTableView.load(category) == PartTableView(columns: ["MPN", "Unmapped", "Stock"], grouping: ["Unmapped"], sort: .init(column: "Value"), chips: chips))
    model.choosePart(); let again = try #require(model.partPicker)
    await again.load(model: model); try await pickerWait { !again.busy && again.result != nil }
    #expect(again.category == category && again.view.grouping == ["Unmapped"] && again.view.sort == .init(column: "Value"))
    #expect(again.visibleColumns.map(\.name) == ["MPN", "Unmapped", "Stock"] && again.chips == chips && again.result?.total == 2)
    model.cancelPartPicker(again); await again.close()
    #expect(await model.closeAll())
}

/// Every leaf holds all its rows (owner 2026-11-22: no paging): opening the last of 300 leaves shows its row.
@MainActor @Test(.isolatedSettings) func placePartEveryLeafHoldsItsRows() async throws {
    let (model, _, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try await pickerQueryLibrary(model, sql: "WITH RECURSIVE counter(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM counter WHERE n<300) "
        + "INSERT INTO Parts(MPN, Value, Unmapped) SELECT 'R'||n, '1k', 'bulk' FROM counter;")
    defer { try? FileManager.default.removeItem(at: root) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && picker.result != nil }
    picker.setGrouping(["MPN"]); try await pickerWait { !picker.busy && picker.result?.tree.groups.count ?? 0 > 300 }
    let last = try #require(picker.result?.tree.groups.last)
    #expect(last.rows.count == 1 && last.count == 1)
    picker.toggle(last.path)
    #expect(picker.items.contains { if case let .row(row) = $0 { row.key == last.value } else { false } })
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartAlreadyInProjectPlaceOncePlaceSeveralAndAlternate() async throws {
    let (model, viewer, folder) = try await pickerWindow()
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try await pickerQueryLibrary(model)
    defer { try? FileManager.default.removeItem(at: root) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && !picker.categories.isEmpty }
    picker.select(try #require(picker.table("Parts"))); try await pickerWait { !picker.busy && picker.category?.table == "Parts" }
    #expect(picker.inProjectCount == 0)
    let part11 = try #require(picker.rows.first { $0.key == "PART-11" })
    #expect(await picker.preparedSelection(part11.id))
    #expect(picker.designator == "U?" && picker.details.contains { $0.name == "Value" && $0.value == "2k" })
    // Return: placement repeats until Esc (Altium).
    model.placePart(picker)
    #expect(model.partPicker == nil && viewer.tool == .part)
    viewer.click(.init(x: 5_000_000, y: 5_000_000)); await viewer.editsApplied()
    try await pickerWait { viewer.isCurrent && SchematicObjects(viewer.document!).components.count == 1 }
    #expect(viewer.tool == .part)
    viewer.escape()
    // The compile names the placed (table, design item ID).
    try await pickerWait { model.projects.first?.compiled?.components.count == 1 }
    model.choosePart(); let again = try #require(model.partPicker)
    await again.load(model: model); try await pickerWait { !again.busy && again.category?.table == "Parts" }
    #expect(again.projectKeys == [PartProjectKey(table: "Parts", designItemID: "PART-11")] && again.inProjectCount == 1)
    again.onlyInProject = true; try await pickerWait { !again.busy && again.result?.total == 1 }
    #expect(again.rows.map(\.key) == ["PART-11"] && again.selection == part11.id)
    try await pickerWait { again.choice != nil }
    model.placePart(again)
    for x in [6_000_000.0, 7_000_000.0] { viewer.click(.init(x: x, y: 5_000_000)); await viewer.editsApplied() }
    try await pickerWait { viewer.isCurrent && SchematicObjects(viewer.document!).components.count == 3 }
    #expect(viewer.tool == .part)
    viewer.escape()
    // Choose Alternate Part keeps its chooser: the Return shortcut (enabled by `canPlace`, hosted tests cannot press keys)
    // calls `placePart`, which hands the row back without placing.
    do {
        let alternate = PartPicker(tab: viewer.tab)
        var chosen: PlacingPart?
        alternate.choose = { chosen = $0 }
        model.partPicker = alternate
        await alternate.load(model: model); try await pickerWait { !alternate.busy && !alternate.categories.isEmpty }
        alternate.select(try #require(alternate.table("Parts")))
        try await pickerWait { !alternate.busy && alternate.category?.table == "Parts" }
        #expect(await alternate.preparedSelection(part11.id))
        #expect(alternate.canPlace)
        model.placePart(alternate)
        #expect(chosen?.database?.record.key.row == 11 && model.partPicker == nil && viewer.tool == .select)
        await alternate.close()
    }
    #expect(SchematicObjects(viewer.document!).components.count == 3)
    for _ in 0..<3 { await viewer.undo() }
    try await pickerWait { viewer.isCurrent && SchematicObjects(viewer.document!).components.isEmpty }
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartRefreshPreparesTheRowAgainAfterAnotherWindowDuplicatesItsKey() async throws {
    let (model, viewer, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try await pickerQueryLibrary(model)
    defer { try? FileManager.default.removeItem(at: root) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && picker.category?.table == "Parts" }
    let part11 = try #require(picker.rows.first { $0.key == "PART-11" })
    #expect(await picker.preparedSelection(part11.id) && picker.canPlace)
    // Another window gives row 7 the same key: the refreshed row is refused and Place no longer uses the old inspection.
    let owner = DocumentStore.Owner.make(), session = try await DocumentStore.shared.catalog(at: root.appending(path: "catalog.sqlite"), for: owner)
    let row7 = try await session.inspect(CatalogRecordKey(catalog: UUID(uuidString: CatalogFixture.catalogID)!, schema: "dbo", table: "Parts", row: 7))
    var cells = row7.record.cells; cells[0] = .text("PART-11")
    _ = try await session.apply([.edit(key: row7.record.key, prior: row7.record.cells, cells: cells)], base: await session.summary().snapshot)
    picker.query = "PART-1"; try await pickerWait { !picker.busy && picker.selectedRow?.refusal != nil }
    #expect(picker.selection == part11.id && picker.choice == nil && !picker.canPlace)
    model.placePart(picker)
    #expect(model.partPicker === picker && viewer.tool == .select)
    _ = try await session.undo()
    picker.query = ""; try await pickerWait { !picker.busy && picker.selectedRow?.refusal == nil && picker.choice != nil }
    #expect(picker.choice?.database?.record.key.row == 11 && picker.scene != nil)
    #expect(await DocumentStore.shared.releaseCatalog(owner))
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartFilterKeepsTickedValuesAndUsesHeaderNames() async throws {
    let (model, _, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try await pickerQueryLibrary(model)
    defer { try? FileManager.default.removeItem(at: root) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && picker.category?.table == "Parts" }
    // A value ticked under a narrower search and outside the current facet page stays in the filter.
    picker.loadFacet("Unmapped"); try await pickerWait { picker.facet("Unmapped") != nil }
    let ticked: Set<CatalogCell> = [.text("absent from the facet"), .text("resistor")]
    #expect(picker.ordered(ticked, column: "Unmapped") == ["resistor", "absent from the facet"])
    let chip = try #require(picker.valuesChip("Unmapped", ticked))
    #expect(chip.filter == .anyOf(["resistor", "absent from the facet"]) && chip.label == "Description: resistor, absent from the facet")
    #expect(picker.boundChip("Value", atLeast: true, "4k")?.label == "Value ≥ 4k")
    picker.setGrouping(["Unmapped", "Value"]); try await pickerWait { !picker.busy && picker.view.grouping.count == 2 }
    #expect(picker.groupNote(["resistor"], children: 3) == "3 values" && picker.groupNote(["resistor"], children: 1) == "1 value")
    #expect(picker.groupNote(["resistor", "10k"], children: 0) == nil)
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartGroupsAndValuesKeepCanonicallyEquivalentSpellingsApart() async throws {
    let composed = "\u{00e9}", decomposed = "e\u{0301}"
    let (model, _, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try await pickerQueryLibrary(model, sql: """
    UPDATE __swiftium_metadata SET value=replace(value,'1252','65001') WHERE key='tables';
    UPDATE Parts SET Unmapped='\(composed)' WHERE __swiftium_id=7; UPDATE Parts SET Unmapped='\(decomposed)' WHERE __swiftium_id=11;
    """)
    defer { try? FileManager.default.removeItem(at: root) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && picker.category?.table == "Parts" }
    picker.setGrouping(["Unmapped"]); try await pickerWait { !picker.busy && picker.view.grouping == ["Unmapped"] }
    let groups = picker.items.compactMap { if case let .group(path, _, _, _) = $0, path[0].unicodeScalars.contains("\u{0301}") || path[0] == composed { path } else { nil } }
    #expect(groups.count == 2 && Set(groups.map(PartTreeItem.groupID)).count == 2)
    for path in groups where picker.isExpanded(path) { picker.toggle(path) }
    picker.toggle(groups[0])
    #expect(picker.isExpanded(groups[0]) && !picker.isExpanded(groups[1]))
    #expect(picker.ordered([.text(composed), .text(decomposed)], column: "Unmapped").count == 2)
    let a = try #require(picker.valuesChip("Unmapped", [.text(composed)])), b = try #require(picker.valuesChip("Unmapped", [.text(decomposed)]))
    #expect(a != b && a.id != b.id)
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartAlreadyInProjectFollowsCompilesWhileOpen() async throws {
    let (model, viewer, folder) = try await pickerWindow()
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try await pickerQueryLibrary(model)
    defer { try? FileManager.default.removeItem(at: root) }
    model.choosePart(); let first = try #require(model.partPicker)
    await first.load(model: model); try await pickerWait { !first.busy && !first.categories.isEmpty }
    first.select(try #require(first.table("Parts"))); try await pickerWait { !first.busy && first.category?.table == "Parts" }
    #expect(await first.preparedSelection(try #require(first.rows.first { $0.key == "PART-11" }).id))
    let choice = try #require(first.choice)
    model.cancelPartPicker(first); await first.close()
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && picker.category?.table == "Parts" }
    picker.onlyInProject = true; try await pickerWait { !picker.busy && picker.result?.total == 0 }
    // A part placed (and compiled) while the modal is open joins the view.
    viewer.place(choice); viewer.click(.init(x: 5_000_000, y: 5_000_000)); await viewer.editsApplied(); viewer.escape()
    try await pickerWait { model.projects.first?.compiled?.components.count == 1 }
    picker.updateProjectKeys(from: model)
    try await pickerWait { !picker.busy && picker.result?.total == 1 }
    #expect(picker.rows.map(\.key) == ["PART-11"] && picker.inProjectCount == 1)
    model.cancelPartPicker(picker); await picker.close()
    await viewer.undo(); try await pickerWait { viewer.isCurrent && SchematicObjects(viewer.document!).components.isEmpty }
    #expect(await model.closeAll())
}



@MainActor @Test(.isolatedSettings) func placePartModalReadsUnboundDbLibThroughLiveSessionBoundary() async throws {
    let (model, viewer, folder) = try await pickerWindow(project: false, store: DocumentStore())
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalog = try CatalogFixture.make(directory: folder), source = try CatalogFixture.makeDbLib(for: catalog)
    let registry = try LibraryRegistry(url: folder.appending(path: "libraries.json"))
    let entry = try #require(await registry.add([source]).first)
    try await registry.setConnectionOptions(entry.id, encryption: .allowUnencrypted)
    await model.librarySettings.reload()
    #expect(model.librarySettings.libraries.first?.library.encryption == .allowUnencrypted)
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model)
    try await pickerWait { !picker.busy }
    #expect(picker.rows.isEmpty && viewer.undoCount == 0)
    #expect(picker.issues.contains { $0.contains("Unsupported DbLib provider: FIXTURE") })
    #expect(!picker.issues.joined().contains("fixture-secret"))
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartFailedCatalogBookmarkRequiresRelinkingWithoutConnectingLive() async throws {
    let store = DocumentStore()
    let (model, _, folder) = try await pickerWindow(project: false, store: store)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalog = try CatalogFixture.make(directory: folder), source = try CatalogFixture.makeDbLib(for: catalog)
    let settings = model.librarySettings, entry = try await settings.configure(source)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    await settings.setEnabled(entry, true)
    try #require(settings.error == nil)
    let configURL = folder.appending(path: "libraries.json")
    var config = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
    var entries = try #require(config["entries"] as? [[String: Any]])
    var locations = try #require(entries[0]["locations"] as? [String: Any])
    var binding = try #require(locations["catalog"] as? [String: Any])
    binding["bookmark"] = Data("invalid catalog bookmark".utf8).base64EncodedString()
    locations["catalog"] = binding; entries[0]["locations"] = locations; config["entries"] = entries
    try JSONSerialization.data(withJSONObject: config).write(to: configURL)
    await settings.reload()
    let registry = try LibraryRegistry(url: configURL), resolved = try await registry.resolveLocations(entry.id)
    try #require(resolved.urls[.source] != nil && resolved.unavailable.contains(.catalog))
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy }
    #expect(picker.rows.isEmpty && picker.sourceNames.isEmpty && picker.choice == nil)
    #expect(picker.issues == ["SQL.DbLib: Local SQLite access needs relinking in Settings > Libraries."])
    #expect(await store.catalogOwnerCount(source) == 0)
    #expect(await store.catalogOwnerCount(catalog) == 0)
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartPreservesCertificateEndpointScope() async throws {
    let (model, _, folder) = try await pickerWindow(project: false, store: DocumentStore())
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalog = try CatalogFixture.make(directory: folder), source = try CatalogFixture.makeDbLib(for: catalog)
    let text = try String(contentsOf: source, encoding: .windowsCP1252)
        .replacingOccurrences(of: "Provider=fixture", with: "Provider=SQLOLEDB;Initial Catalog=parts")
    try Data(text.utf8).write(to: source)
    let registry = try LibraryRegistry(url: folder.appending(path: "libraries.json"))
    let entry = try #require(await registry.add([source]).first)
    try await registry.setConnectionOptions(entry.id, encryption: .required, pinnedCertificateSHA256: String(repeating: "ab", count: 32))
    try Data(text.replacingOccurrences(of: "fixture.invalid", with: "other.invalid").utf8).write(to: source)
    await model.librarySettings.reload()
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy }
    #expect(picker.rows.isEmpty && picker.issues.contains { $0.contains("SQL endpoint changed; approve its certificate again") })
    #expect(!picker.issues.joined().contains("fixture-secret"))
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

/// Package twin of the helpers in the hosted LibraryLiveDatabaseTests (they use @testable Session internals, so they cannot live in
/// SwiftiumTestSupport). N6's fake TDS server. The sandboxed Mac test host has no incoming-network entitlement, so it cannot listen there.
fileprivate func startLiveServer() async throws -> CatalogTDSServer {
    do { return try await CatalogTDSServer.start() }
    catch let error as NWError where error == .posix(.EPERM) { try Test.cancel("The app sandbox refuses the fake TDS listener (no incoming-network entitlement)") }
}

@MainActor @Test func placePartRefreshesLiveDbLibKeepingTextTableAndSelection() async throws {
    let (model, _, folder) = try await pickerWindow(project: false)
    let server = try await startLiveServer(), source = try server.makeDbLib(in: folder)
    defer { server.close(); try? FileManager.default.removeItem(at: folder) }
    let settings = model.librarySettings
    await settings.add([source])
    await settings.allowUnencrypted(try #require(settings.libraries.first?.library), true)
    await settings.releaseConnection()
    // A second table that still matches the text after the refresh: Refresh must not switch to it.
    let other = folder.appending(path: "Other.SchLib")
    try pickerLibrary("Reel", description: "Reel 10.25 mm").write(to: other)
    await settings.add([other])
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model)
    picker.query = "10.25"
    try await pickerWait { !picker.busy && picker.categories.filter { $0.matching > 0 }.count == 2 }
    let table = try #require(picker.table("Parts"))
    picker.select(table)
    try await pickerWait { !picker.busy && picker.result?.total == 1 }
    picker.addFilter(try #require(picker.valuesChip("MPN", [.text("A")])))
    try await pickerWait { !picker.busy && picker.result?.total == 1 }
    guard case .connected? = picker.liveStatus else { Issue.record("Missing live status"); return }
    // The fake serves one revision per connection; Refresh logs in again, so it reads the changed row.
    server.changeRow()
    picker.refreshLive()
    #expect(picker.refreshingLive)
    try await pickerWait { !picker.refreshingLive && !picker.busy && picker.result?.total == 0 }
    #expect(picker.query == "10.25" && picker.category == table && picker.chips.count == 1 && picker.liveIssue == nil)
    #expect(picker.categories.first { $0.name == "Other.SchLib" }?.matching == 1)
    picker.removeFilter(try #require(picker.chips.first))
    picker.query = ""
    try await pickerWait { !picker.busy && picker.result?.total == 2 }
    let kept = try #require(picker.rows.last?.id)
    picker.selection = kept
    picker.refreshLive()
    try await pickerWait { !picker.refreshingLive && !picker.busy }
    #expect(picker.selection == kept && picker.result?.total == 2 && picker.category == table)
    print("Place Part live rows: \(picker.result?.total ?? 0)")
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

/// L3: a live DbLib on a `StubCatalogBackend` (`DocumentStore(connectLive:)`, no listener, so it also runs in the sandboxed Mac host):
/// Place Part searches it, Refresh keeps text, table and selection, and a failed refresh shows the failed status (no cached copy).
@MainActor @Test func placePartRefreshKeepsStubLiveDbLibQuery() async throws {
    let fixtureRoot = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let fixture = try CatalogFixture.make(directory: fixtureRoot), stub = try StubCatalogBackend(url: fixture)
    let store = DocumentStore(connectLive: { location, options in
        let (catalog, counts) = try await stub.definition()
        return CatalogSession(url: location, backend: stub, catalog: catalog, counts: counts,
            status: .connected(host: "stub", database: "parts", time: Date(), tables: counts.count, rows: counts.reduce(0, +), encrypted: false), options: options)
    })
    let (model, _, folder) = try await pickerWindow(project: false, store: store)
    defer { try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: fixtureRoot) }
    await model.librarySettings.add([try CatalogFixture.makeDbLib(for: fixture, provider: "SQLOLEDB;Initial Catalog=parts;Data Source=127.0.0.1,1")])
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model)
    picker.query = "café"  // the stub's SQLite LIKE folds ASCII case only, not the accent (owner Q5)
    try await pickerWait { !picker.busy && picker.result?.total == 1 && picker.selection != nil }
    let table = picker.category, selected = picker.selection
    guard case .connected? = picker.liveStatus else { Issue.record("Missing live status: \(picker.issues)"); return }
    picker.refreshLive()
    try await pickerWait { !picker.refreshingLive && !picker.busy }
    #expect(picker.query == "café" && picker.category == table && picker.selection == selected && picker.result?.total == 1 && picker.liveIssue == nil)
    stub.failNext(SQLServerError.transport)
    picker.refreshLive()
    try await pickerWait { !picker.refreshingLive && !picker.busy }
    guard case .failed("Network", _)? = picker.liveStatus else { Issue.record("Expected the failed status: \(String(describing: picker.liveStatus))"); return }
    #expect(picker.liveIssue != nil && picker.query == "café" && picker.category == table)
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@Test func placePartRememberedViewKeepsChipsAndReadsOldViews() throws {
    let chip = try #require(PartFilterChip.bound("Value", atLeast: true, "4k"))
    let view = PartTableView(columns: ["MPN"], grouping: ["Value"], sort: .init(column: "Value"), chips: [chip, try #require(PartFilterChip.values("Unmapped", ["resistor"]))])
    #expect(try JSONDecoder().decode(PartTableView.self, from: JSONEncoder().encode(view)) == view)
    // A view saved before chips existed has no `chips` key.
    let old = try JSONDecoder().decode(PartTableView.self, from: Data(#"{"grouping":["Value"]}"#.utf8))
    #expect(old == PartTableView(grouping: ["Value"]) && old.columnLayout == nil)
    // The native table's column widths ride along as opaque data.
    let wide = PartTableView(grouping: ["Value"], columnLayout: Data("layout".utf8))
    #expect(try JSONDecoder().decode(PartTableView.self, from: JSONEncoder().encode(wide)).columnLayout == Data("layout".utf8))
    // The Mac grid's widths round-trip; an older layout (a SwiftUI customization) or none reads as no widths (reset once).
    #expect(PartTableView.gridWidths(PartTableView.gridLayout(["~key": 240, "Value": 90.5])) == ["~key": 240, "Value": 90.5])
    #expect(PartTableView.gridWidths(Data("layout".utf8)).isEmpty && PartTableView.gridWidths(Data(#"{"columns":{"~key":{"width":200}}}"#.utf8)).isEmpty)
    #expect(PartTableView.gridWidths(nil).isEmpty)
}

@MainActor @Test func placePartFoldsSupplierAndDocumentPairsIntoColumns() throws {
    func column(_ name: String, key: Bool = false) -> PartColumn { .init(name: name, parameter: name, isKey: key) }
    let source = ["PN", "Supplier 1", "Value", "Supplier Part Number 1", "ComponentLink1Description", "ComponentLink1URL", "Cap",
                  "ComponentLink2Description", "ComponentLink2URL", "Lonely URL", "ComponentLink3URL", "Supplier 2", "Supplier Part Number 2", "Datasheet"].map { column($0, key: $0 == "PN") }
    let folded = PartDisplayColumn.fold(source)
    #expect(folded.map(\.title) == ["PN", "Suppliers", "Value", "Documents", "Cap", "Lonely URL", "ComponentLink3URL"])
    #expect(folded.map(\.kind) == [.key, .supplier, .plain, .documents, .plain, .plain, .plain])
    #expect(folded.map(\.id)[1] == "~suppliers" && folded[1].fields == ["Supplier 1", "Supplier Part Number 1", "Supplier 2", "Supplier Part Number 2"])
    #expect(folded[3].fields == ["Datasheet", "ComponentLink1Description", "ComponentLink1URL", "ComponentLink2Description", "ComponentLink2URL"])
    let row = PartQueryRow(id: "1", key: "k", description: "", cells: [
        "Supplier 1": .text("Mouser"), "Supplier Part Number 1": .text("123"), "Supplier 2": .text("DigiKey"), "Supplier Part Number 2": .text("296-1"),
        "ComponentLink1Description": .text("Datasheet"), "ComponentLink1URL": .text("https://example.test/a.pdf"),
        "ComponentLink2Description": .text(""), "ComponentLink2URL": .null, "Datasheet": .text("https://example.test/d.pdf"),
    ], refusal: nil, record: nil)
    #expect(folded[1].contents(row) == [.supplier(name: "Mouser", part: "123"), .supplier(name: "DigiKey", part: "296-1")])
    // A supplier with no usable part number is not an entry, even with its name filled.
    let partless = PartQueryRow(id: "2", key: "k2", description: "", cells: [
        "Supplier 1": .text("Mouser"), "Supplier Part Number 1": .text("-"), "Supplier 2": .text("DigiKey"), "Supplier Part Number 2": .null,
    ], refusal: nil, record: nil)
    #expect(folded[1].contents(partless).isEmpty)
    #expect(folded[3].contents(row) == [.link(label: "Datasheet", url: URL(string: "https://example.test/d.pdf")!), .link(label: "Datasheet", url: URL(string: "https://example.test/a.pdf")!)])
}

@MainActor @Test(.isolatedSettings) func placePartDropsRememberedChipsOfAVanishedColumn() async throws {
    let (model, _, folder) = try await pickerWindow()
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try await pickerQueryLibrary(model)
    defer { try? FileManager.default.removeItem(at: root) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && !picker.categories.isEmpty }
    picker.select(try #require(picker.table("Parts"))); try await pickerWait { !picker.busy && picker.category?.table == "Parts" }
    let category = try #require(picker.category)
    model.cancelPartPicker(picker); await picker.close()
    PartTableView(chips: [try #require(PartFilterChip.bound("Gone", atLeast: true, "4k"))]).save(category)
    model.choosePart(); let again = try #require(model.partPicker)
    await again.load(model: model); try await pickerWait { !again.busy && again.result != nil }
    #expect(again.category == category && again.chips.isEmpty && PartTableView.load(category).chips.isEmpty)
    model.cancelPartPicker(again); await again.close()
    #expect(await model.closeAll())
}

@Test func placePartRememberedKeysNeverCollide() {
    let source = URL(filePath: "/tmp/SQL.DbLib")
    let keys = [PartCategoryID(source: source, schema: "a|b", table: "c"), .init(source: source, schema: "a", table: "b|c"),
                .init(source: source, schema: "", table: "c"), .init(source: source, schema: nil, table: "c"), .init(source: source)].map(PartTableView.key)
    #expect(Set(keys).count == keys.count && keys.allSatisfy { $0.hasPrefix("placePartView.") })
}

@MainActor @Test(.isolatedSettings) func placePartAddEntryOpensTheTableDraftAndSelectsTheCreatedKeyWithAPill() async throws {
    let (model, viewer, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalogURL = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: catalogURL.deletingLastPathComponent()) }
    let browser = try #require(await model.openCatalog(catalogURL))
    model.selectedTab = viewer.tab
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && !picker.rows.isEmpty }
    let category = try #require(picker.categories.first { $0.id.source == browser.url && $0.id.table != nil }?.id)
    picker.select(category); try await pickerWait { !picker.busy && !picker.rows.isEmpty }
    let record = try #require(picker.rows.first?.record)
    await model.addComponent(from: picker)
    // The picker closed; the catalog shows the table's Add Component step.
    #expect(model.partPicker == nil && model.selectedTab.flatMap { model.catalogs[$0] } === browser)
    #expect(browser.table?.name == category.table && browser.draft?.addStep != nil)
    // The created record comes back: the next Place Part selects it and marks it.
    browser.onAdded?([record])
    model.selectedTab = viewer.tab
    model.choosePart(); let again = try #require(model.partPicker)
    let id = ComponentCatalog.partID(source: category.source, key: record)
    #expect(again.selection == id && again.justAdded == id)
    await again.load(model: model); try await pickerWait { !again.busy && again.selectedRow?.id == id }
    model.cancelPartPicker(again)
    model.choosePart()
    #expect(model.partPicker?.justAdded == nil)
    browser.cancelDraft()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartStaleOnAddedAfterCancelSelectsNothing() async throws {
    let (model, viewer, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalogURL = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: catalogURL.deletingLastPathComponent()) }
    let browser = try #require(await model.openCatalog(catalogURL))
    model.selectedTab = viewer.tab
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && !picker.rows.isEmpty }
    let category = try #require(picker.categories.first { $0.id.source == browser.url && $0.id.table != nil }?.id)
    picker.select(category); try await pickerWait { !picker.busy && !picker.rows.isEmpty }
    let record = try #require(picker.rows.first?.record)
    await model.addComponent(from: picker)
    browser.cancelDraft()
    #expect(browser.onAdded == nil)
    browser.onAdded?([record])
    model.selectedTab = viewer.tab
    model.choosePart(); let again = try #require(model.partPicker)
    #expect(again.justAdded == nil)
    model.cancelPartPicker(again)
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartAddOnAnotherTableSelectsNothing() async throws {
    let (model, viewer, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalogURL = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: catalogURL.deletingLastPathComponent()) }
    let browser = try #require(await model.openCatalog(catalogURL))
    model.selectedTab = viewer.tab
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && !picker.rows.isEmpty }
    let category = try #require(picker.categories.first { $0.id.source == browser.url && $0.id.table != nil }?.id)
    picker.select(category); try await pickerWait { !picker.busy && !picker.rows.isEmpty }
    let record = try #require(picker.rows.first?.record)
    await model.addComponent(from: picker)
    browser.onAdded?([CatalogRecordKey(catalog: record.catalog, schema: record.schema, table: record.table + "-other", row: record.row)])
    model.selectedTab = viewer.tab
    model.choosePart(); let again = try #require(model.partPicker)
    #expect(again.justAdded == nil && browser.onAdded != nil)
    model.cancelPartPicker(again)
    browser.cancelDraft()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func placePartChooseModeRefusesAddComponent() async throws {
    let (model, viewer, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalogURL = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: catalogURL.deletingLastPathComponent()) }
    let browser = try #require(await model.openCatalog(catalogURL))
    model.selectedTab = viewer.tab
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && !picker.rows.isEmpty }
    let category = try #require(picker.categories.first { $0.id.source == browser.url && $0.id.table != nil }?.id)
    picker.select(category); try await pickerWait { !picker.busy && !picker.rows.isEmpty }
    picker.choose = { _ in }
    await model.addComponent(from: picker)
    #expect(model.partPicker === picker && browser.draft == nil && browser.onAdded == nil && model.error != nil)
    model.cancelPartPicker(picker)
    #expect(await model.closeAll())
}

/// Plan A3: Place Part cells come from one display table per table snapshot, equal to the per-cell functions (plain text, folded
/// one line); a keystroke reuses the table.
@MainActor @Test(.isolatedSettings) func placePartCellsComeFromOneDisplayTablePerSnapshot() async throws {
    let (model, _, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try await pickerQueryLibrary(model, extraRows: 60)
    defer { try? FileManager.default.removeItem(at: root) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model); try await pickerWait { !picker.busy && picker.category?.table == "Parts" && picker.displayTable != nil }
    let table = try #require(picker.displayTable)
    #expect(picker.displayTableBuilds == 1)
    let columns = PartDisplayColumn.fold(try #require(picker.result).columns).filter { $0.kind != .key }
    for row in picker.rows {
        for column in columns {
            #expect(table.cell(try #require(row.record), column.id) != nil)
            let cell = picker.displayCell(row, column)
            if column.kind == .plain { #expect(cell.text == column.text(row) && cell.help == cell.text) }
            else { #expect(cell == CatalogDisplayCell(folded: column.contents(row))) }
        }
    }
    picker.query = "capacitor"; try await pickerWait { !picker.busy && picker.result?.total == 2 }
    picker.query = ""; try await pickerWait { !picker.busy && picker.result?.total ?? 0 > 2 }
    #expect(picker.displayTableBuilds == 1 && picker.displayTable === table)
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}
