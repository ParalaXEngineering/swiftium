import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorWorkspace

// The sidebar manager (GUI round 3 G1, plans/gui-feedback-2026-11-11/sidebar.md section 4): every row comes from
// `BoardViewModel.navigatorRows`, ids and tags are unique, every row is one line, sections never appear or disappear.

@MainActor private func navigatorWait(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

/// A fixture catalog, its DbLib and projects referencing it (by the DbLib's file name unless `path` says otherwise).
private struct DbLibFixture {
    let root, catalog, dbLib: URL
    var projects: [URL] = []
    init(_ names: [String] = [], path: String? = nil, directory: URL? = nil) throws {
        catalog = try CatalogFixture.make(directory: directory)
        root = directory ?? catalog.deletingLastPathComponent()
        dbLib = try CatalogFixture.makeDbLib(for: catalog)
        for name in names {
            let url = root.appending(path: name + ".PrjPcb")
            try Data("[Design]\n[Document1]\nDocumentPath=\(path ?? dbLib.lastPathComponent)\n".utf8).write(to: url)
            projects.append(url)
        }
    }
    var tab: DocumentTab { DocumentTab(catalog: URL(filePath: DocumentStore.locator(dbLib.path)), integrated: false) }
}

/// A model whose Libraries settings know the DbLib with `catalog` as its Local SQLite (so it opens with a session and a summary).
@MainActor private func makeModel(_ root: URL, registering dbLib: URL? = nil, catalog: URL? = nil, store: DocumentStore = DocumentStore()) async -> BoardViewModel {
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings, store: store)
    model.startAccess = { _ in true }
    if let dbLib, let catalog {
        await settings.add([dbLib])
        if let id = settings.libraries.first?.library.id { await settings.setLocation(id, role: .catalog, url: catalog) }
    }
    return model
}

@MainActor private func catalogTab(_ project: BoardViewModel.OpenProject) -> DocumentTab? {
    project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .catalog }
}

/// The invariants every build keeps: unique ids across the sections, each selection tag on at most one row, every `opens` has a
/// tagged twin, no multi-line text.
private func check(_ rows: NavigatorRows) {
    let all = rows.all, tags = all.compactMap(\.selection)
    #expect(Set(all.map(\.id)).count == all.count, "duplicate ids")
    #expect(Set(tags).count == tags.count, "duplicate tags: \(tags)")
    for row in all { if let opens = row.opens { #expect(tags.contains(opens), "opens without a tagged twin: \(row.id)") } }
    #expect(!all.contains { $0.title.contains("\n") || $0.detail?.contains("\n") == true }, "multi-line row")
}

private func mentions(_ row: NavigatorRow, _ tab: DocumentTab) -> Bool {
    switch row.id {
    case .document(let t), .retryUses(let t): if t == tab { return true }
    case .usedBy(let library, let catalog, _): if library == tab || catalog == tab { return true }
    case .child(let selection): if selection.tab == tab { return true }
    default: break
    }
    return row.selection?.tab == tab || row.opens?.tab == tab
}

private func isReference(_ row: NavigatorRow) -> Bool { if case .reference = row.id { return true }; return false }

private actor Gate {
    private var released = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !released { await withCheckedContinuation { waiting.append($0) } } }
    func release() { released = true; waiting.forEach { $0.resume() }; waiting = [] }
}

/// 1. A project and the DbLib it references opened together: one Component Libraries row, one reference row that opens it.
@MainActor @Test(.isolatedSettings) func openProjectAndDbLibTogetherGiveOneRowEach() async throws {
    let fixture = try DbLibFixture(["P"])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = await makeModel(fixture.root, registering: fixture.dbLib, catalog: fixture.catalog)
    async let project: Void = model.openFile(fixture.projects[0])
    async let catalog: Void = model.openFile(fixture.dbLib)
    _ = await (project, catalog)
    let opened = try #require(model.projects.first), tab = try #require(catalogTab(opened))
    #expect(tab == fixture.tab)
    try await navigatorWait { model.catalogs[tab]?.summary != nil && model.projects.first?.schematicIssue != nil }
    let rows = model.navigatorRows(.init())
    check(rows)
    #expect(rows.libraries.filter { $0.id == .document(tab) }.count == 1 && rows.libraries.first?.selection == .document(tab))
    #expect(rows.libraries.contains { $0.accessibilityID == "dblib-nav-table-Parts" } && rows.templates.isEmpty)
    let reference = try #require(rows.projects.first(where: isReference))
    #expect(reference.selection == nil && reference.opens == .document(tab) && reference.title == "SQL.DbLib")
    #expect(rows.projects.first?.id == .project(opened.url) && !rows.projects.contains { $0.id == .document(tab) })
    #expect(await model.closeAll())
}

/// 2. Closing and reopening a DbLib three times leaves no row behind and gives one row after each reopen.
@MainActor @Test(.isolatedSettings) func closeAndReopenDbLibLeavesNoRowBehind() async throws {
    let fixture = try DbLibFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = await makeModel(fixture.root), tab = fixture.tab
    for round in 1...3 {
        await model.openFile(fixture.dbLib)
        try await navigatorWait { model.catalogs[tab]?.isLoading == false }
        var rows = model.navigatorRows(.init())
        check(rows)
        #expect(rows.all.filter { mentions($0, tab) }.count == 1 && rows.libraries.first?.selection == .document(tab), "round \(round)")
        await model.closeTab(tab)?.value
        rows = model.navigatorRows(.init())
        check(rows)
        #expect(model.catalogs[tab] == nil && !rows.all.contains { mentions($0, tab) } && rows.libraries.isEmpty, "round \(round)")
    }
}

/// 3. Closing the DbLib while a project opens is refused with its message; the rows stay consistent and the DbLib row stays, once.
@MainActor @Test(.isolatedSettings) func closeDbLibDuringProjectOpenIsRefusedThenRowsStayConsistent() async throws {
    let fixture = try DbLibFixture(["P"])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = await makeModel(fixture.root), tab = fixture.tab
    await model.openFile(fixture.dbLib)
    try await navigatorWait { model.catalogs[tab]?.isLoading == false }
    let gate = Gate()
    model.beforeOpening = { _ in await gate.wait() }
    let opening = Task { await model.openFile(fixture.projects[0]) }
    try await navigatorWait { model.isLoading }
    await model.closeTab(tab)?.value
    #expect(model.error == "Wait for the current file or project update to finish, then close." && model.catalogs[tab] != nil)
    check(model.navigatorRows(.init()))
    await gate.release()
    await opening.value
    let rows = model.navigatorRows(.init())
    check(rows)
    #expect(model.projects.count == 1 && rows.libraries.filter { $0.id == .document(tab) }.count == 1 && rows.all.filter { $0.selection == .document(tab) }.count == 1)
    #expect(await model.closeAll())
}

/// 4. Two projects referencing one DbLib: closed, the first reference row carries the tag and the second opens it; open, the
/// Component Libraries row carries it and both reference rows open it; closed again, back to the first.
@MainActor @Test(.isolatedSettings) func twoProjectsReferencingOneDbLibTagItOnce() async throws {
    let fixture = try DbLibFixture(["P", "Q"])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = await makeModel(fixture.root), tab = fixture.tab
    for project in fixture.projects { await model.openFile(project) }
    #expect(model.projects.count == 2)
    var rows = model.navigatorRows(.init())
    check(rows)
    #expect(rows.libraries.isEmpty && rows.projects.filter(isReference).count == 2)
    #expect(rows.projects.filter { $0.selection == .document(tab) }.count == 1 && rows.projects.filter { $0.opens == .document(tab) }.count == 1)
    model.open(tab)
    try await navigatorWait { model.catalogs[tab]?.isLoading == false }
    rows = model.navigatorRows(.init())
    check(rows)
    #expect(rows.libraries.first?.selection == .document(tab) && rows.projects.filter { $0.opens == .document(tab) }.count == 2 && !rows.projects.contains { $0.selection == .document(tab) })
    await model.closeTab(tab)?.value
    rows = model.navigatorRows(.init())
    check(rows)
    #expect(rows.libraries.isEmpty && rows.all.filter { $0.selection == .document(tab) }.count == 1 && rows.all.filter { $0.opens == .document(tab) }.count == 1)
    #expect(await model.closeAll())
}

/// 5. A sheet placed by two parents: one row under each, one tag.
@MainActor @Test(.isolatedSettings) func multiParentSheetIsTaggedOnce() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    for (name, id) in [("Top1", "SSSSSSS1"), ("Top2", "SSSSSSS2")] {
        try Data((header + "|RECORD=15|UNIQUEID=\(id)\n|RECORD=32|OWNERINDEX=1|TEXT=S1\n|RECORD=33|OWNERINDEX=1|TEXT=Ch.SchDoc\n").utf8).write(to: folder.appending(path: name + ".SchDoc"))
    }
    try Data((header + "|RECORD=1|UNIQUEID=RRRRRRRR\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n").utf8).write(to: folder.appending(path: "Ch.SchDoc"))
    try Data("[Design]\nHierarchyMode=2\n[Document1]\nDocumentPath=Top1.SchDoc\n[Document2]\nDocumentPath=Top2.SchDoc\n[Document3]\nDocumentPath=Ch.SchDoc\n".utf8)
        .write(to: folder.appending(path: "P.PrjPcb"))
    let model = await makeModel(folder)
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    try await navigatorWait { model.projects.first?.sheetTree != nil }
    let rows = model.navigatorRows(.init())
    check(rows)
    let child = rows.projects.filter { $0.title == "Ch.SchDoc" }
    #expect(child.count == 2 && child.compactMap(\.selection).count == 1 && child.compactMap(\.opens).count == 1 && child.allSatisfy { $0.depth == 3 })
    #expect(rows.projects.filter { $0.title.hasPrefix("Top") }.count == 2)
    #expect(await model.closeAll())
}

/// 6. A PcbDoc listed twice in one project: one document row, one board under Nets, its nets loaded once.
@MainActor @Test(.isolatedSettings) func pcbListedTwiceHasOneNetsBoard() async throws {
    let (folder, _) = try pcbProject(oneTrackBoard())
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n[Document2]\nDocumentPath=B.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let model = await makeModel(folder)
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    #expect(project.references.count == 2)
    let board = try #require(DocumentTab(project: project.url, reference: project.references[0]))
    await model.background.wait(for: "navigator nets " + project.url.path)
    #expect(model.navigatorBoardNets[board] != nil && model.navigatorNetLoadStarts == 1)
    let rows = model.navigatorRows(.init())
    check(rows)
    #expect(rows.projects.filter(isReference).count == 1 && rows.projects.filter { $0.title == "Nets" }.count == 1)
    // One board: its groups sit directly under Nets, no per-board row (two boards would each get one).
    #expect(!rows.projects.contains { $0.id == .group(ShellPresentation.netNavigatorKey(project: project.url, board: board)) })
    #expect(await model.closeAll())
}

/// 6b. The nets load opens every listed board; one no tab shows is evicted after the grace.
@MainActor @Test(.isolatedSettings) func netsLoadReleasesBoardsNoTabShows() async throws {
    let (folder, _) = try pcbProject(oneTrackBoard())
    let hidden = folder.appending(path: "Hidden.PcbDoc")
    try Data(oneTrackBoard()).write(to: hidden)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n[Document2]\nDocumentPath=Hidden.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let model = await makeModel(folder)
    // The compile (and with it the warm-up and its eviction) is held, so the only eviction is the one the nets load schedules.
    // Eviction spares documents used within the grace: the board is still open right after the load, then closed, polled with a bound.
    let compile = Gate()
    model.beforeProjectCompile = { await compile.wait() }
    model.evictionGrace = .milliseconds(400)
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    await model.background.wait(for: "navigator nets " + project.url.path)
    #expect(await project.session.isOpen(hidden.path))
    var closed = false
    for _ in 0..<200 where !closed { try await Task.sleep(for: .milliseconds(25)); closed = !(await project.session.isOpen(hidden.path)) }
    #expect(closed)
    await compile.release()
    #expect(await model.closeAll())
}

/// 7. Opening a second project never resets the first project's nets (sampled at every yield) and loads the second's board.
@MainActor @Test(.isolatedSettings) func openingASecondProjectKeepsTheFirstProjectsNets() async throws {
    let a = try pcbProject(oneTrackBoard()), b = try pcbProject(oneTrackBoard())
    defer { try? FileManager.default.removeItem(at: a.folder); try? FileManager.default.removeItem(at: b.folder) }
    let model = await makeModel(a.folder)
    await model.openProject(a.folder.appending(path: "P.PrjPcb"))
    let first = try #require(model.projects.first), firstBoard = try #require(DocumentTab(project: first.url, reference: first.references[0]))
    await model.background.wait(for: "navigator nets " + first.url.path)
    guard case .success? = model.navigatorBoardNets[firstBoard] else { Issue.record("first board's nets missing"); return }
    let sampler = Task { @MainActor in
        var kept = true
        while !Task.isCancelled { if model.navigatorBoardNets[firstBoard] == nil { kept = false }; await Task.yield() }
        return kept
    }
    await model.openProject(b.folder.appending(path: "P.PrjPcb"))
    let second = try #require(model.projects.last), secondBoard = try #require(DocumentTab(project: second.url, reference: second.references[0]))
    #expect(second.url != first.url)
    await model.background.wait(for: "navigator nets " + second.url.path)
    sampler.cancel()
    #expect(await sampler.value && model.navigatorBoardNets[secondBoard] != nil && model.navigatorNetLoadStarts == 2)
    check(model.navigatorRows(.init()))
    #expect(await model.closeAll())
}

/// 8. The same DbLib referenced through a symlinked folder and a differently cased path opens one catalog from both reference rows.
@MainActor @Test(.isolatedSettings) func differentlySpelledDbLibPathOpensOneCatalog() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), data = root.appending(path: "data")
    let fixture = try DbLibFixture(directory: data)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: data)
    var paths = ["link/SQL.DbLib"]
    // The case variant only where the volume folds case.
    if FileManager.default.fileExists(atPath: data.appending(path: "sql.dblib").path) { paths.append("data/sql.dblib") }
    for (index, path) in paths.enumerated() {
        try Data("[Design]\n[Document1]\nDocumentPath=\(path)\n".utf8).write(to: root.appending(path: "P\(index).PrjPcb"))
    }
    // Registered in Libraries too, so the open goes through the registry's source as well as the locator.
    let model = await makeModel(root, registering: fixture.dbLib, catalog: fixture.catalog)
    for index in paths.indices { await model.openFile(root.appending(path: "P\(index).PrjPcb")) }
    #expect(model.projects.count == paths.count)
    let tabs = try model.projects.map { try #require(catalogTab($0)) }
    for tab in tabs {
        model.navigatorSelection = .document(tab)
        try await navigatorWait { model.catalogs.values.allSatisfy { !$0.isLoading } && !model.catalogs.isEmpty }
    }
    let rows = model.navigatorRows(.init())
    check(rows)
    #expect(model.catalogs.count == 1 && model.tabs.count == 1 && rows.libraries.filter { $0.style == .row && $0.depth == 0 }.count == 1, "\(model.tabs.map(\.path))")
    #expect(rows.projects.filter(isReference).count == paths.count && !rows.projects.contains { $0.selection?.tab?.kind == .catalog })
    #expect(await model.closeAll())
}

/// 9. New Project twice and Create Project (B410): at most one template row per template, none once the template tab closes.
@MainActor @Test(.isolatedSettings) func newProjectFromEmptyShowsOneTemplateRow() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), parent = root.appending(path: "Projects")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = await makeModel(root)
    model.builtInTemplates = root.appending(path: "Templates")
    for _ in 0..<2 {
        await model.beginNewProject()
        let chooser = try #require(model.templateChooser)
        chooser.selection = chooser.builtIns.first { $0.builtIn == .empty }?.url
        await model.createFromChooser()
        model.projectCreation = nil
    }
    var rows = model.navigatorRows(.init())
    check(rows)
    #expect(rows.templates.filter { $0.depth == 0 }.count == 1 && rows.templates.first?.title == "Empty" && rows.templates.contains { $0.accessibilityID == "template-nav-home" })
    model.beginProjectCreation(location: parent)
    let creation = try #require(model.projectCreation)
    creation.options.name = "Demo"
    await model.createProject(creation)
    let project = try #require(model.projects.first)
    rows = model.navigatorRows(.init())
    check(rows)
    #expect(creation.error == nil && rows.templates.isEmpty && rows.projects.first?.id == .project(project.url))
    #expect(await model.closeAll())
}

/// 10b. A PcbDoc opened alone (Free Documents) lists its Layer Stack and Constraint Manager one level under its row.
@MainActor @Test(.isolatedSettings) func aFreePcbDocListsItsDesignViews() async throws {
    let (folder, board) = try pcbProject(oneTrackBoard())
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = await makeModel(folder)
    await model.openFile(board)
    let tab = try #require(model.selectedTab)
    let rows = model.navigatorRows(.init())
    check(rows)
    let document = try #require(rows.projects.first { $0.id == .freeDocument(tab.project) })
    let children = rows.projects.filter { $0.depth == document.depth + 1 && $0.selection != nil && $0.id != document.id }
    #expect(document.disclosure != nil && children.map(\.selection) == [.document(DocumentTab(stackupOf: tab)), .document(DocumentTab(rulesOf: tab))])
    #expect(await model.closeAll())
}

/// 10. The List's selection for a hidden child row (folded library, filtered search) is its document row; a listed one is itself.
@MainActor @Test(.isolatedSettings) func hiddenChildSelectionMapsToItsDocumentRow() async throws {
    let (folder, _) = try pcbProject(oneTrackBoard()), schLib = folder.appending(path: "Generated.SchLib")
    try LibraryFixture.schematic().write(to: schLib)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = await makeModel(folder)
    await model.openFile(schLib)
    let tab = try #require(model.selectedTab), library = try #require(model.libraryViewers[tab])
    await library.waitUntilLoaded()
    model.show(try #require(library.items.first?.id), of: tab)
    let selection = try #require(model.navigatorSelection)
    #expect(selection.tab == tab && selection != .document(tab))
    var state = NavigatorState()
    var rows = model.navigatorRows(state)
    check(rows)
    #expect(rows.selected(selection) == selection && rows.row(for: selection)?.selection == selection)
    state.collapsed.insert("library." + tab.path)
    rows = model.navigatorRows(state)
    check(rows)
    #expect(rows.selected(selection) == .document(tab) && rows.row(for: selection)?.id == .freeDocument(tab.project))
    // A search naming the item keeps its row; one matching nothing hides the document too, and the selection still falls back to it.
    state = .init(); state.query = try #require(library.items.first?.value.name)
    rows = model.navigatorRows(state)
    check(rows)
    #expect(rows.selected(selection) == selection && rows.projects.contains { $0.id == .freeDocument(tab.project) })
    state.query = "zzz-matches-nothing"
    rows = model.navigatorRows(state)
    check(rows)
    #expect(rows.selected(selection) == .document(tab) && rows.row(for: selection) == nil && !rows.projects.contains { $0.id == .freeDocument(tab.project) })
    #expect(rows.selected(nil) == nil && rows.selected(.project(folder)) == .project(folder))
    #expect(await model.closeAll())
}

/// 10b. A folded catalog hides its table rows: a table selection falls back to the catalog's row.
@MainActor @Test(.isolatedSettings) func foldedCatalogSelectionMapsToItsDocumentRow() async throws {
    let fixture = try DbLibFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = await makeModel(fixture.root, registering: fixture.dbLib, catalog: fixture.catalog), tab = fixture.tab
    await model.openFile(fixture.dbLib)
    try await navigatorWait { model.catalogs[tab]?.summary != nil }
    let selection = BoardViewModel.NavigatorSelection.catalogTable(tab, 0)
    var rows = model.navigatorRows(.init())
    check(rows)
    #expect(rows.selected(selection) == selection)
    var state = NavigatorState()
    state.collapsed.insert("catalog." + tab.path)
    rows = model.navigatorRows(state)
    check(rows)
    #expect(rows.selected(selection) == .document(tab) && rows.row(for: selection)?.id == .document(tab))
    #expect(await model.closeAll())
}

/// A title with a newline (a project file named with one) shows on one line.
@MainActor @Test(.isolatedSettings) func newlinesInTitlesBecomeSpaces() async throws {
    let fixture = try DbLibFixture(["Two\nLines"])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = await makeModel(fixture.root)
    await model.openFile(fixture.projects[0])
    let rows = model.navigatorRows(.init())
    check(rows)
    #expect(rows.projects.contains { $0.title == "Two Lines" })
    #expect(await model.closeAll())
}

/// The same library open twice (two projects, or a project and a free document) has two tabs: its used-by rows must not share ids.
@Test func usedByIdsAreKeyedByTheLibraryTab() throws {
    let a = DocumentTab(catalog: URL(filePath: "/tmp/a/X.SchLib"), integrated: false), b = DocumentTab(catalog: URL(filePath: "/tmp/b/X.SchLib"), integrated: false)
    // The record's memberwise init is internal to its module: decode one.
    let json = #"{"id":{"catalog":"\#(UUID().uuidString)","schema":"dbo","table":"Parts","row":1},"key":"R1"}"#
    let record = try JSONDecoder().decode(CatalogReferenceUse.Record.self, from: Data(json.utf8))
    #expect(NavigatorRow.ID.usedBy(library: a, catalog: a, record) != .usedBy(library: b, catalog: a, record))
}

/// R1: building rows for closed groups requests no catalog listing (closed catalog, tables closed by default, an opened table
/// shows its loading row without starting the load: the view's task does).
@MainActor @Test(.isolatedSettings) func catalogRowsForClosedGroupsRequestNoListings() async throws {
    let fixture = try DbLibFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = await makeModel(fixture.root, registering: fixture.dbLib, catalog: fixture.catalog), tab = fixture.tab
    await model.openFile(fixture.dbLib)
    try await navigatorWait { model.catalogs[tab]?.summary != nil }
    let catalog = try #require(model.catalogs[tab])
    let starts = catalog.navigatorLoadStarts, calls = catalog.navigatorGroupCalls
    var state = NavigatorState()
    state.collapsed.insert("catalog." + tab.path)
    var rows = model.navigatorRows(state)
    check(rows)
    #expect(rows.libraries.count == 1 && rows.libraries.first?.disclosure == .expanded("catalog." + tab.path))
    rows = model.navigatorRows(.init())
    check(rows)
    let table = try #require(rows.libraries.first { $0.accessibilityID == "dblib-nav-table-Parts" })
    #expect(table.detail == "3" && table.disclosure == .collapsedByDefault("catalog.table." + tab.path + "/dbo.Parts") && !rows.libraries.contains { $0.style == .progress })
    state = .init(); state.collapsed.insert("catalog.table." + tab.path + "/dbo.Parts")
    rows = model.navigatorRows(state)
    check(rows)
    #expect(rows.libraries.contains { $0.style == .progress && $0.title == "Loading records…" })
    #expect(catalog.navigatorLoadStarts == starts && catalog.navigatorGroupCalls == calls && catalog.tableRecords.isEmpty && catalog.useIndex == nil)
    #expect(await model.closeAll())
}
