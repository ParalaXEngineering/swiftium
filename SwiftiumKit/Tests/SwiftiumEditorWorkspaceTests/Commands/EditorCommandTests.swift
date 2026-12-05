import AltiumFormats
import CoreGraphics
import Foundation
import SwiftiumDerived
import Testing
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

@MainActor @Test(.isolatedSettings) func commandsRouteToTheActiveTabAndEnableByItsState() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let pcbURL = folder.appendingPathComponent("Generated.PcbLib"), schURL = folder.appendingPathComponent("Generated.SchLib")
    try LibraryFixture.pcb().write(to: pcbURL); try LibraryFixture.schematic().write(to: schURL)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    func find(_ id: String) throws -> EditorCommand { try #require(EditorCommand.all.first { $0.id == id }) }
    let context = CommandContext(model: model)
    func available(_ section: EditorCommand.Section) -> Set<String> { Set(EditorCommand.all.filter { $0.section == section && $0.isAvailable(context) }.map(\.id)) }

    let save = try find("save"), undo = try find("undo"), redo = try find("redo"), delete = try find("delete"), rotate = try find("rotate")
    let properties = try find("properties"), placePin = try find("place.Pin"), placePad = try find("place.Pad"), closeWindow = try find("closeWindow")
    // No document: nothing to place, edit or save; Close Window and text Undo still work without a window context.
    #expect(available(.place).isEmpty && available(.grid).isEmpty && !rotate.isAvailable(context) && save.isAvailable(context) && !save.isEnabled(context) && closeWindow.isEnabled(nil) && undo.isEnabled(nil))
    // Open works without a window (the menu then opens one that shows the panel).
    #expect(try find("open").isEnabled(nil))

    await model.openFile(pcbURL)
    let pcbTab = try #require(model.selectedTab), pcb = try #require(model.libraryViewers[pcbTab])
    await model.openFile(schURL)
    let schTab = try #require(model.selectedTab), sch = try #require(model.libraryViewers[schTab])
    #expect(pcbTab != schTab)
    for viewer in [pcb, sch] { await viewer.waitUntilLoaded() }
    let deadline = ContinuousClock.now + .seconds(10)
    while (pcb.scene == nil || sch.scene == nil), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }

    // The SchLib tab shows symbol tools and routes Place there only.
    #expect(available(.place) == ["place.Pin", "place.Line", "place.Polygon", "place.Bezier", "place.Arc", "place.Elliptical Arc", "place.Ellipse", "place.Pie",
                                 "place.Rectangle", "place.Round Rectangle", "place.Text.sch", "place.Text Frame", "place.Parameter", "place.Image"])
    placePin.run(context)
    #expect(sch.tool == .pin && pcb.tool == .select && placePin.isOn?(context) == true)
    var imageRequested = false, imageContext = context
    imageContext.image = { imageRequested = true }
    let placeImage = try find("place.Image")
    #expect(placeImage.isEnabled(imageContext))
    placeImage.run(imageContext)
    #expect(imageRequested && sch.tool == .pin && pcb.tool == .select)

    model.selectedTab = pcbTab
    #expect(available(.place) == ["place.Pad", "place.Via", "place.Track", "place.Arc", "place.Arc Edge", "place.Full Circle", "place.Fill", "place.Region", "place.Text.pcb"])
    placePad.run(context)
    #expect(pcb.tool == .pad && sch.tool == .pin)

    // Enablement follows the active tab's selection and history.
    // Properties (Tab) edits the object being placed (editor-ux F2).
    #expect(!save.isEnabled(context) && !delete.isEnabled(context) && properties.isEnabled(context))
    // (While placing, Space turns the floating object instead: PlacementTests.)
    pcb.tool = .select
    #expect(!properties.isEnabled(context))
    let track = try #require(pcb.item?.board?.tracks.ids.first(where: { _ in true }))
    pcb.select(.track(track))
    #expect(delete.isEnabled(context) && rotate.isEnabled(context) && properties.isEnabled(context) && pcb.controls.canDelete?() == true)
    rotate.run(context)
    try await waitUntil { pcb.editState?.undoCount == 1 && !pcb.isMutating }
    #expect(save.isEnabled(context) && undo.isEnabled(context))
    model.selectedTab = schTab
    #expect(!save.isEnabled(context))
    model.selectedTab = pcbTab
    // A focused text field takes Undo first; the library history stays.
    let text = UndoManager()
    var textUndone = false
    text.registerUndo(withTarget: model) { _ in textUndone = true }
    do {
        let original = EditorCommand.textUndo
        defer { EditorCommand.textUndo = original }
        EditorCommand.textUndo = { text }
        undo.run(context)
        #expect(textUndone && pcb.editState?.undoCount == 1)
        EditorCommand.textUndo = { nil }
        undo.run(context)
    }
    try await waitUntil { pcb.editState?.dirty == false && !pcb.isMutating }
    #expect(!save.isEnabled(context) && redo.isEnabled(context) && sch.editState?.undoCount == 0)

    // Select All, Toggle Units, the snap grid and the copy prompt reach the active library.
    pcb.controls.onSelectAll?()
    #expect(!pcb.selection.isEmpty)
    // The Snap Grid steps are the presets of the tab's unit (editor-ux F5), then the grid editor (⌘G).
    let pcbGrid = pcb.grid, schGrid = sch.grid
    let grid = try #require(EditorCommand.all.first { $0.section == .grid && $0.isAvailable(context) && $0.isOn?(context) == false })
    grid.run(context); #expect(pcb.grid != pcbGrid && sch.grid == schGrid && grid.isOn?(context) == true && grid.id.hasPrefix("grid.mil."))
    try find("units").run(context); #expect(pcb.unit == .mm && sch.unit == .mil)
    #expect(available(.grid).allSatisfy { $0.hasPrefix("grid.mm.") || $0 == "gridEditor" } && available(.grid).count == GridPresets.shared[.mm].count + 1)
    let editor = try find("gridEditor"); #expect(editor.info.shortcut == KeyShortcut("g"))
    editor.run(context); #expect(pcb.editingGrid && !sch.editingGrid)
    try find("saveCopy").run(context); #expect(pcb.exportNaming && pcb.exportName == "Generated-copy" && !sch.exportNaming)
    #expect(await model.closeAll())
}

@MainActor private func waitUntil(_ predicate: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(predicate(), sourceLocation: sourceLocation)
}

/// Select All takes only the shown part: Delete then leaves the other part's pin.
@MainActor @Test(.isolatedSettings) func selectAllKeepsOtherSymbolPartsUnselected() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Parts.SchLib")
    try LibraryFixture.schematic().write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    await model.openFile(url)
    let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
    await viewer.waitUntilLoaded()
    try await waitUntil { viewer.scene != nil && !viewer.isSceneLoading }
    let sheet = try #require(viewer.item?.schematic)
    func pins(_ part: Int) -> [SchematicNodeID] { sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .pin && sheet.nodes[$0]?.part == part } }
    let shown = try #require(pins(1).first), other = try #require(pins(2).first)
    #expect(viewer.part == 1)
    viewer.selectAll()
    #expect(viewer.selection.contains(.node(shown)) && !viewer.selection.contains(.node(other)))
    await viewer.deleteSelection()
    #expect(viewer.item?.schematic?.nodes[other] != nil && viewer.item?.schematic?.nodes[shown] == nil)
    while viewer.canUndo { await viewer.undo() }
    #expect(viewer.editState?.dirty == false)
    #expect(await model.closeAll())
}


@MainActor @Test(.isolatedSettings) func catalogRegistrySaveUndoRedoKeepNativeTextHistory() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore(), scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = BoardViewModel(scopes: scopes, store: store)
    let browser = try #require(await model.openCatalog(url)), context = CommandContext(model: model)
    await browser.grantCatalogFolder(url.deletingLastPathComponent())
    try await waitUntil { !browser.isSearching && browser.editState != nil }
    browser.selection = browser.page?.rows.first?.record.key
    try await waitUntil { browser.selected != nil }
    let key = try #require(browser.selection)
    browser.beginDraft(); let draft = try #require(browser.draft)
    draft.text[1] = "keyboard edit"; draft.nulls[1] = false
    await browser.applyDraft()
    // Each edit is committed at once: there is nothing to save.
    try await waitUntil { browser.editState?.undoCount == 1 && browser.selected?.record.cells[1] == .text("keyboard edit") }
    func command(_ id: String) throws -> EditorCommand { try #require(EditorCommand.all.first { $0.id == id }) }
    let save = try command("save"), undo = try command("undo"), redo = try command("redo")
    #expect(!save.isEnabled(context))
    func runHistory(_ command: EditorCommand, text: UndoManager? = nil) {
        let original = EditorCommand.textUndo
        defer { EditorCommand.textUndo = original }
        EditorCommand.textUndo = { text }; command.run(context)
    }
    let text = UndoManager()
    var textUndone = false
    text.registerUndo(withTarget: model) { _ in textUndone = true }
    runHistory(undo, text: text)
    #expect(textUndone && browser.editState?.undoCount == 1)
    runHistory(undo)
    try await waitUntil { browser.editState?.undoCount == 0 && browser.editState?.redoCount == 1 }
    #expect(!save.isEnabled(context))
    runHistory(redo)
    try await waitUntil { browser.editState?.undoCount == 1 && browser.editState?.redoCount == 0 }
    try #require(browser.operationError == nil && !save.isEnabled(context))
    #expect(await model.closeAll())
    let reopened = try #require(await model.openCatalog(url))
    try await waitUntil { !reopened.isSearching }
    reopened.selection = key
    try await waitUntil { reopened.selected != nil }
    #expect(reopened.selected?.record.cells[1] == .text("keyboard edit"))
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings, arguments: ["closeWindow", "closeTab"], ["save", "discard"])
func windowRegistryCloseTargetsOriginAndHandlesDirtyWork(_ commandID: String, _ decision: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DocumentStore(), original = LibraryFixture.pcb()
    var models: [BoardViewModel] = [], viewers: [LibraryViewer] = [], contexts: [CommandContext] = []
    var destroyed: [DocumentStore.Owner] = []
    for i in 0..<2 {
        let url = folder.appending(path: "Scene\(i).PcbLib"); try original.write(to: url)
        let model = BoardViewModel(scopes: SecurityScopes(), store: store)
        await model.openFile(url)
        let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
        await viewer.waitUntilLoaded(); await viewer.renameItem("Edited\(i)")
        try await waitUntil { viewer.editState?.dirty == true && !viewer.isMutating }
        var context = CommandContext(model: model)
        context.closeWindow = { destroyed.append(model.recoveryOwner) }
        models.append(model); viewers.append(viewer); contexts.append(context)
    }
    let command = try #require(EditorCommand.all.first { $0.id == commandID })
    if commandID == "closeTab" { models[1].selectedTab = nil }
    command.run(contexts[1])
    try await waitUntil { models[1].closePrompt != nil }
    defer { models[1].closePrompt?.finish(.cancel) }
    #expect(models[0].closePrompt == nil && destroyed.isEmpty && models[0].tabs.count == 1)
    // Repeated keyboard commands must not release the first close's document-action guard.
    let prompt = models[1].closePrompt
    command.run(contexts[1])
    #expect(await models[1].closeAll() == false)
    try await Task.sleep(for: .milliseconds(20))
    #expect(models[1].preparingClose && !models[1].acceptsDocumentActions && models[1].closePrompt === prompt)
    await models[1].openFile(folder.appending(path: "Scene0.PcbLib"))
    #expect(models[1].tabs.count == 1 && destroyed.isEmpty)
    models[1].closePrompt?.finish(.cancel)
    models[1].closePrompt = nil
    try await waitUntil { !models[1].preparingClose }
    #expect(models[1].acceptsDocumentActions)
    #expect(destroyed.isEmpty && viewers[1].editState?.dirty == true && models[1].tabs.count == 1)
    if commandID == "closeTab" { models[1].selectedTab = nil }
    command.run(contexts[1])
    try await waitUntil { models[1].closePrompt != nil }
    models[1].closePrompt?.finish(decision == "save" ? .save : .discard)
    models[1].closePrompt = nil
    try await waitUntil { !destroyed.isEmpty }
    #expect(destroyed == [models[1].recoveryOwner] && models[1].tabs.isEmpty)
    #expect(models[0].tabs.count == 1 && viewers[0].editState?.dirty == true)
    #expect(try Data(contentsOf: folder.appending(path: "Scene0.PcbLib")) == original)
    let saved = try Data(contentsOf: folder.appending(path: "Scene1.PcbLib"))
    #expect(decision == "save" ? saved != original : saved == original)
    await viewers[0].undo()
    #expect(await models[0].closeAll())
}


@MainActor @Test(.isolatedSettings) func variantCommandsAreAvailableOnAVariantsTabAndRenameOpensThePrompt() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "P.PrjPcb")
    try Data("[Design]\n".utf8).write(to: file)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    let context = CommandContext(model: model)
    let ids = ["variant.new", "variant.rename", "variant.duplicate", "variant.delete"]
    func command(_ id: String) throws -> EditorCommand { try #require(EditorCommand.all.first { $0.id == id }) }
    for id in ids { #expect(try !command(id).isAvailable(context)) }
    await model.openProject(file)
    model.open(DocumentTab(variantsOf: file))
    for id in ids { #expect(try command(id).isAvailable(context)) }
    // Base selected: only New Variant applies.
    #expect(try command("variant.new").isEnabled(context))
    for id in ids.dropFirst() { #expect(try !command(id).isEnabled(context)) }
    model.selectVariant("Lite", of: file)
    #expect(try command("variant.rename").isEnabled(context))
    try command("variant.rename").run(context)
    let state = try #require(model.variantViewStates[file])
    #expect(state.nameAction == "Rename Variant" && state.variantName == "Lite")
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func catalogRecordCommandsAreAvailableOnACatalogTabAndRunTheRecordActions() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore(), scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = BoardViewModel(scopes: scopes, store: store)
    let browser = try #require(await model.openCatalog(url)), context = CommandContext(model: model)
    await browser.grantCatalogFolder(url.deletingLastPathComponent())
    try await waitUntil { !browser.isSearching && browser.editState != nil }
    func command(_ id: String) throws -> EditorCommand { try #require(EditorCommand.all.first { $0.id == id }) }
    let ids = ["catalog.add", "catalog.edit", "catalog.duplicate", "catalog.delete"]
    for id in ids { #expect(try command(id).isAvailable(context)) }
    // The editor Duplicate (also Cmd-D) is not available on a catalog tab.
    #expect(try !command("duplicate").isAvailable(context))
    // No bare key equivalents: they would be swallowed in text fields (catalog-search, draft fields).
    for id in ids { #expect(try command(id).info.shortcut.map { $0.modifiers.contains(.command) } ?? true) }
    #expect(try command("catalog.add").isEnabled(context))
    for id in ids.dropFirst() { #expect(try !command(id).isEnabled(context)) }
    // Plan D2: Add Lifecycle Columns is a table command (no selection needed), off while a draft is open.
    let lifecycle = try command("catalog.addLifecycleColumns")
    #expect(lifecycle.isAvailable(context) && lifecycle.isEnabled(context) && lifecycle.info.section == .edit)
    // Add Component: Import opens the new-record draft on S1 "From a supplier"; refused while a draft is open.
    #expect(try command("catalog.importSupplier").isAvailable(context) && command("catalog.importSupplier").isEnabled(context))
    try command("catalog.importSupplier").run(context)
    #expect(browser.draft?.isAdding == true && browser.draft?.addStep?.source == .supplier)
    #expect(try !command("catalog.importSupplier").isEnabled(context) && !command("catalog.add").isEnabled(context) && !lifecycle.isEnabled(context))
    browser.draft = nil
    // L7: Sync with Suppliers opens the several-components page on the loaded page (no selection: every record with an MPN); the record commands stay on (D3).
    browser.supplierCredentials = InMemorySupplierCredentialStore()
    let sync = try command("catalog.syncSuppliers")
    #expect(sync.isAvailable(context) && sync.isEnabled(context) && sync.info.section == .edit)
    sync.run(context)
    // The command re-reads the saved mapping before the review opens (a Task).
    try await waitUntil { browser.supplierSync != nil }
    #expect(browser.componentBatch?.keys.count == 2 && browser.supplierSync?.total == 2 && browser.visiblePage == .component)
    browser.closeComponent()
    // Without a loaded page (a table switch clears it until the search lands) there is nothing to sync.
    browser.tableIndex = 1
    #expect(browser.page == nil && !sync.isEnabled(context))
    browser.tableIndex = 0
    try await waitUntil { browser.page != nil && !browser.isSearching }
    browser.selection = browser.page?.rows.first?.record.key
    try await waitUntil { browser.selected != nil }
    for id in ids { #expect(try command(id).isEnabled(context)) }
    // Add opens S1 on the last used source.
    AddComponent.lastSource = .scratch
    try command("catalog.add").run(context)
    #expect(browser.draft?.isAdding == true && browser.draft?.addStep?.source == .scratch)
    browser.draft = nil
    try command("catalog.edit").run(context)
    #expect(browser.component != nil && browser.visiblePage == .component && browser.draft == nil)
    browser.closeComponent()
    #expect(browser.component == nil && browser.visiblePage == .records)
    try command("catalog.duplicate").run(context)
    #expect(browser.draft != nil)
    browser.draft = nil
    try command("catalog.delete").run(context)
    #expect(browser.confirmingDelete)
    browser.confirmingDelete = false
    // Local SQLite: one committed edit adds both columns (a history barrier, Q17: clears undo history), then nothing is missing.
    lifecycle.run(context)
    try await waitUntil { browser.table?.columns.suffix(2).map(\.name) == ["Lifecycle", "Lifecycle Checked"] && !browser.isMutating }
    #expect(!lifecycle.isEnabled(context) && browser.editState?.undoCount == 0)
    // A live DbLib not connected (not registered in Libraries, no session): the command opens the statement sheet and writes nothing.
    let live = try #require(await model.openCatalog(CatalogFixture.makeDbLib(for: url, provider: "SQLOLEDB")))
    #expect(live.isLiveDbLib && lifecycle.isAvailable(context) && lifecycle.isEnabled(context))
    lifecycle.run(context)
    try await waitUntil { live.showingLifecycleSQL }
    #expect(live.session == nil && live.lifecycleColumnsSQL?.hasPrefix("ALTER TABLE [dbo].[Parts] ADD [Lifecycle]") == true)
    #expect(await model.closeAll())
}

/// 6a has the `component.*` commands and cluster, 6b the `batch.*` ones, Records neither; Back (`component.back`) is on both pages.
@MainActor @Test(.isolatedSettings) func componentAndBatchCommandsFollowTheVisiblePage() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore(), scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = BoardViewModel(scopes: scopes, store: store)
    let browser = try #require(await model.openCatalog(url)), context = CommandContext(model: model)
    await browser.grantCatalogFolder(url.deletingLastPathComponent())
    try await waitUntil { !browser.isSearching && browser.editState != nil }
    let component = ["component.apply", "component.discard", "component.addSeries", "component.suggestMapping", "component.stop"]
    let batch = ["batch.apply", "batch.suggestMapping", "batch.setSymbol", "batch.setFootprint", "batch.addDocument"]
    func available(_ ids: [String]) -> [Bool] { ids.map { id in EditorCommand.all.first { $0.id == id }?.isAvailable(context) == true } }
    #expect(available(component + batch).allSatisfy { !$0 } && EditorCommand.cluster(context).allSatisfy { !$0.id.hasPrefix("component.") && !$0.id.hasPrefix("batch.") })
    browser.selection = browser.page?.rows.first?.record.key
    try await waitUntil { browser.selected != nil }
    try #require(EditorCommand.all.first { $0.id == "catalog.edit" }).run(context)
    #expect(available(["component.back"]) == [true])
    #expect(browser.component != nil && available(component).allSatisfy { $0 } && available(batch).allSatisfy { !$0 })
    #expect(EditorCommand.cluster(context).map(\.id).contains("component.apply") && !EditorCommand.cluster(context).contains { $0.id.hasPrefix("batch.") })
    // Add Series is enabled only once Enhance found a supplier part to start from.
    #expect(try #require(EditorCommand.all.first { $0.id == "component.addSeries" }).isEnabled(context) == false && browser.seriesSeed == nil)
    browser.closeComponent()
    browser.selection = nil
    browser.supplierCredentials = InMemorySupplierCredentialStore()
    try #require(EditorCommand.all.first { $0.id == "catalog.syncSuppliers" }).run(context)
    try await waitUntil { browser.supplierSync != nil }
    #expect(available(batch).allSatisfy { $0 } && available(component).allSatisfy { !$0 })
    #expect(EditorCommand.cluster(context).map(\.id).contains("batch.apply") && !EditorCommand.cluster(context).contains { $0.id.hasPrefix("component.") })
    browser.closeComponent()
    #expect(available(component + batch).allSatisfy { !$0 })
    #expect(await model.closeAll())
}

/// A DigiKey stub that finds a part for any MPN.
private struct FoundClient: SupplierClient {
    let provider = SupplierProvider.digikey
    func found(_ mpn: String) -> SupplierPart { SupplierPart(provider: .digikey, manufacturer: "Acme", manufacturerPartNumber: mpn, description: "Part", parameters: [:], series: "S", seriesID: "1") }
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] { [found(keyword)] }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? { found(manufacturerPartNumber) }
    func part(supplierPartNumber: String) async throws -> SupplierPart? { nil }
    func seriesPage(of seed: SupplierPart, offset: Int, limit: Int, packageFilter: SupplierParameterID?) async throws -> SupplierSeriesPage { SupplierSeriesPage(parts: [], total: 0, seriesFiltered: true) }
}

/// Add Series is enabled once Enhance found a supplier part (the seed), and runs the series page.
@MainActor @Test(.isolatedSettings) func addSeriesIsEnabledAfterEnhance() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore(), scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = BoardViewModel(scopes: scopes, store: store)
    let browser = try #require(await model.openCatalog(url)), context = CommandContext(model: model)
    let credentials = InMemorySupplierCredentialStore()
    try credentials.save(.digikey(clientID: "id", clientSecret: "secret"))
    browser.supplierCredentials = credentials
    browser.supplierClientFactory = { _ in FoundClient() }
    await browser.grantCatalogFolder(url.deletingLastPathComponent())
    try await waitUntil { !browser.isSearching && browser.editState != nil }
    browser.selection = browser.page?.rows.first?.record.key
    try await waitUntil { browser.selected != nil }
    try #require(EditorCommand.all.first { $0.id == "catalog.edit" }).run(context)
    let addSeries = try #require(EditorCommand.all.first { $0.id == "component.addSeries" })
    #expect(addSeries.isEnabled(context) == false)
    try #require(EditorCommand.all.first { $0.id == "component.suggestMapping" }).run(context)
    try await waitUntil { browser.seriesSeed != nil }
    #expect(addSeries.isEnabled(context))
    addSeries.run(context)
    #expect(browser.componentSeries != nil)
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func recentCommandWithoutAWindowSetsThePendingLaunch() throws {
    RecentDocuments.remember(URL(filePath: NSTemporaryDirectory()), name: "Launch", kind: .document)
    defer { RecentDocuments.clear(); EditorCommand.pendingLaunch = nil }
    let entry = try #require(RecentDocuments.entries.first { $0.name == "Launch" })
    EditorCommand.recentCommand(entry).run(nil)
    #expect(EditorCommand.pendingLaunch == .recent(entry))
}

@MainActor @Test(.isolatedSettings) func sectionLookupMatchesTheTableInOrder() {
    let sections: [EditorCommand.Section] = [.open, .file, .history, .system, .edit, .align, .report, .view, .grid, .place, .tools, .touch]
    for section in sections { #expect(EditorCommand.commands(in: section).map(\.id) == EditorCommand.all.filter { $0.section == section }.map(\.id)) }
}

/// Design (eco-sync) per tab: Update PCB Document per board (D U with one board; several: listed without a letter), Import
/// Changes From on a board tab (D I), one disabled entry without a board. Built from `[DocumentTab]`: a project with two binary
/// boards open in a `BoardViewModel` is a corpus fixture; `design(_ context:)` only feeds `ecoBoards`/`ecoImportBoard` in.
@MainActor @Test func designEntriesFollowTheProjectsBoards() {
    func board(_ file: String) -> DocumentTab {
        DocumentTab(project: URL(filePath: "/p/P.PrjPcb"), reference: ProjectReference(section: "Document", path: file, kind: "pcbdoc", status: .found, candidates: ["/p/" + file], issue: nil))!
    }
    let two = EditorCommand.design(boards: [board("A.PcbDoc"), board("B.PcbDoc")], importing: nil, project: "P")
    #expect(two.map(\.title) == ["Update PCB Document A.PcbDoc", "Update PCB Document B.PcbDoc"] && two.allSatisfy { $0.section == .design && $0.sequence == nil })
    #expect(Set(two.map(\.id)).count == 2 && !two[0].isEnabled(nil))
    let one = EditorCommand.design(boards: [board("A.PcbDoc")], importing: nil, project: "P")
    #expect(one.map(\.sequence) == ["DU"] && one.first?.accelerator == "U")
    let pull = EditorCommand.design(boards: [], importing: board("A.PcbDoc"), project: "P")
    #expect(pull.map(\.title) == ["Import Changes From P"] && pull.first?.sequence == "DI")
    let none = EditorCommand.design(nil)
    #expect(none.map(\.title) == ["Update PCB Document"] && none.first?.isEnabled(nil) == false)
    // The canvas keys: D opens the Design popup, U runs the one board's entry.
    var letters = LetterSequence()
    #expect(letters.press("D", one) { _ in true }.0 == .opened("Design"))
    #expect(letters.press("U", one) { _ in true }.0 == .ran(one[0].id))
}

/// U1/U2: Extract Sources is an IntLib tab's command only: it asks for the parent folder, writes `<IntLib base name>/` there and opens
/// its LibPkg as a navigator project (Variants none, Libraries listed); a folder that exists is refused as the tab's error. Compile
/// Integrated Library is that project's command (a PrjPcb's Properties and Variant Manager are not), writing `Project Outputs for`.
@MainActor @Test(.isolatedSettings) func extractSourcesOpensTheLibPkgProjectWhichCompilesIntoProjectOutputs() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let intLib = folder.appending(path: "Parts.IntLib")
    try IntegratedLibraryCompiler.compile(schematicLibraries: [.init(data: LibraryFixture.schematic(), path: "C:\\src\\Parts.SchLib")],
                                          pcbLibraries: [.init(data: LibraryFixture.pcb(), path: "C:\\src\\Pads.PcbLib")]).data.write(to: intLib)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")))
    var picking = false
    var context = CommandContext(model: model)
    context.extractSources = { picking = true }
    let extract = try #require(EditorCommand.all.first { $0.id == "catalog.extractSources" })
    #expect(!extract.isAvailable(context))
    await model.openFile(intLib)
    let tab = try #require(model.selectedTab), browser = try #require(model.catalogs[tab])
    try await waitUntil { browser.listing != nil }
    #expect(tab.kind == .integratedLibrary && extract.isAvailable(context) && extract.isEnabled(context) && extract.info.section == .file)
    // intlib-catalog U2: the IntLib's actions are its bottom bar cluster; Edit Symbol and Edit Footprint need one selected record.
    try await waitUntil { browser.summary != nil && browser.page?.rows.isEmpty == false && browser.pageResolutions.count == browser.page?.rows.count }
    #expect(EditorCommand.cluster(context).map(\.id) == ["catalog.open", "catalog.extractSources"])
    let record = try #require(browser.page?.rows.first { browser.pageResolutions[$0.record.key]?.first?.isResolved == true })
    browser.selectedKeys = [record.record.key]
    try await waitUntil { browser.selected?.record.key == record.record.key }
    #expect(EditorCommand.cluster(context).map(\.id) == ["catalog.open", "catalog.editSymbol", "catalog.editFootprint", "catalog.extractSources"])
    let editSymbol = try #require(EditorCommand.command("catalog.editSymbol"))
    #expect(editSymbol.isEnabled(context) && editSymbol.label == "Edit Symbol" && browser.embeddedEntry(.symbol)?.embeddedPath?.hasPrefix("SchLib/") == true)
    browser.openComponents([record.record.key])
    #expect(EditorCommand.cluster(context).map(\.id) == ["catalog.editSymbol", "catalog.editFootprint", "catalog.extractSources"])
    browser.closeComponent()
    extract.run(context)
    #expect(picking)
    let parent = folder.appending(path: "Picked")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    await model.extractSources(tab, into: parent)
    #expect(browser.error == nil && !browser.extracting)
    // The footprint library has no LibCrossRef source path (no symbol links it): its fallback name.
    #expect(try FileManager.default.contentsOfDirectory(atPath: parent.appending(path: "Parts").path).sorted() == ["Parts.LibPkg", "Parts.SchLib", "Parts_PCBLib_0.pcblib"])
    let project = try #require(model.projects.first { $0.isLibraryPackage })
    #expect(project.url.lastPathComponent == "Parts.LibPkg" && !project.isDocument && !project.isBoardProject && project.references.count == 2)
    let rows = model.navigatorRows(.init()).projects.map(\.title)
    #expect(rows.contains("Parts") && rows.contains("Libraries") && !rows.contains("Variants") && rows.contains("Parts.SchLib") && rows.contains("Parts_PCBLib_0.pcblib"))
    await model.extractSources(tab, into: parent)
    #expect(browser.error?.contains("already exists") == true)

    // A PrjPcb in front: no Compile Integrated Library; the LibPkg in front: no project properties or variants.
    let board = folder.appending(path: "Board.PrjPcb")
    try Data("[Design]\nVersion=1.0\n[Document1]\nDocumentPath=Picked\\Parts\\Parts.SchLib\n".utf8).write(to: board)
    await model.openFile(board)
    let compile = try #require(EditorCommand.all.first { $0.id == "project.compileIntLib" })
    let properties = try #require(EditorCommand.all.first { $0.id == "projectProperties" }), variants = try #require(EditorCommand.all.first { $0.id == "variantManager" })
    let prjPcb = try #require(model.projects.first { $0.isBoardProject })
    model.navigatorSelection = .project(prjPcb.url)
    #expect(!compile.isAvailable(context) && properties.isAvailable(context) && variants.isAvailable(context))
    model.navigatorSelection = .project(project.url)
    #expect(compile.isAvailable(context) && compile.isEnabled(context) && !properties.isAvailable(context) && !variants.isAvailable(context))
    #expect(model.outputJobCreationTarget == nil && model.newSheetProject == nil)
    await model.compileIntegratedLibrary(project.url)
    let built = parent.appending(path: "Parts/Project Outputs for Parts/Parts.IntLib")
    #expect(model.error == nil && model.notice?.text.hasPrefix("Compiled") == true && (try? IntegratedLibrary(contentsOf: built))?.components.isEmpty == false)
    // The bar's progress is gone once the compile ended.
    #expect(model.compileProgress == nil && !model.isCompiling)
    // Edit Symbol on the IntLib's selected record opens its embedded SchLib (intlib-catalog U2).
    model.selectedTab = tab
    editSymbol.run(context)
    // B1877: the viewer exists from the open's start; the open (isLoading) ends with its load, and a close before that is refused.
    try await waitUntil { !model.isLoading && model.libraryViewers.values.contains { EmbeddedLibrary.container(of: URL(filePath: $0.tab.path))?.intLib.lastPathComponent == "Parts.IntLib" } }
    #expect(await model.closeAll())
}
