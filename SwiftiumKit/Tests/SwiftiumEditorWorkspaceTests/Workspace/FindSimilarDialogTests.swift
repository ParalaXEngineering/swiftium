import CoreGraphics
import Foundation
import SwiftiumEditorWorkspace
import SwiftiumEditorLibrary
import Testing
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorSchematic

@MainActor private final class FindSimilarSceneGate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var reached = false
    func pause() async {
        guard !released else { return }
        reached = true
        await withCheckedContinuation { waiting.append($0) }
    }
    func resume() { released = true; let pending = waiting; waiting = []; pending.forEach { $0.resume() } }
}

@MainActor @Suite struct FindSimilarAppTests {
    private func workspaceFixture() async throws -> (BoardViewModel, DesignProbeWorkspace, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["A", "B"] {
            try schematicFixture(["|RECORD=31", "|RECORD=13|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100",
                "|RECORD=13|LOCATION.X=200|LOCATION.Y=0|CORNER.X=300|CORNER.Y=100"])
                .write(to: folder.appending(path: name + ".SchDoc"))
        }
        let file = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: file)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(file)
        try #require(await ready { model.projects.first?.snapshot != nil })
        let project = try #require(model.projects.first), tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        model.open(tab)
        let objects = try await project.session.similarObjects(), seed = try #require(objects.first { $0.match.kind == "Line" })
        let dialog = FindSimilarDialog(tab: tab, seed: seed)
        return (model, DesignProbeWorkspace(dialog: dialog), folder)
    }

    @Test(.isolatedSettings) func unifiedWorkspaceCriteriaChangeActualTilesAndZeroMatchesStayEditable() async throws {
        let (model, workspace, folder) = try await workspaceFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let dialog = try #require(workspace.dialog)
        await workspace.refresh(model)
        #expect(workspace.count == 2 && workspace.groups.flatMap { $0.state.probe.tiles }.count == 1)
        let firstIDs = Set(workspace.groups.flatMap { $0.state.probe.tiles }.flatMap(\.schematicObjects))
        dialog.scope = .project
        #expect(!workspace.canUseGroups)
        await workspace.refresh(model)
        #expect(workspace.canUseGroups)
        #expect(workspace.count == 4 && workspace.groups.flatMap { $0.state.probe.tiles }.count == 2)
        #expect(Set(workspace.groups.flatMap { $0.state.probe.tiles }.flatMap(\.schematicObjects)).count > firstIDs.count)
        let (other, _, otherFolder) = try await workspaceFixture()
        defer { try? FileManager.default.removeItem(at: otherFolder) }
        #expect(await other.closeAll())
        await model.openProject(otherFolder.appending(path: "P.PrjPcb"))
        let secondProject = try #require(model.projects.last)
        let secondTab = try #require(secondProject.references.compactMap { DocumentTab(project: secondProject.url, reference: $0) }.first)
        model.open(secondTab)
        try #require(await ready { model.projects.last?.snapshot != nil })
        dialog.scope = .open; await workspace.refresh(model)
        #expect(workspace.groups.count == 2 && Set(workspace.groups.map(\.id)).count == 2 && workspace.count == 4)
        dialog.rules = [.init("Kind", mode: .same, value: "Absent")]
        #expect(!workspace.canUseGroups)
        await workspace.refresh(model)
        #expect(workspace.count == 0 && workspace.groups.flatMap { $0.state.probe.tiles }.isEmpty && workspace.dialog === dialog)
        workspace.clear()
        let superseded = Task { await workspace.refresh(model) }
        await Task.yield()
        dialog.rules = [.init("Kind", mode: .same, value: "Absent")]
        await workspace.refresh(model); await superseded.value
        #expect(workspace.count == 0 && workspace.groups.flatMap { $0.state.probe.tiles }.isEmpty)
        workspace.clear(); await workspace.refresh(model)
        #expect(workspace.count == 4 && workspace.message == nil)
        let tile = try #require(workspace.groups.first?.state.probe.tiles.first)
        let state = try #require(workspace.groups.first?.state)
        #expect(model.focusSimilar(tile, state: state))
        let selected = try #require(model.selectedTab)
        #expect(selected.project == state.project)
        let viewer = try #require(model.viewers[selected])
        await viewer.waitUntilLoaded()
        #expect(!viewer.selection.isEmpty)
        #expect(await model.closeAll())
    }

    @Test(.isolatedSettings) func unifiedWorkspaceSelectsMatchedComponentRootsOnly() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "S.SchDoc")
        try schematicFixture(["|RECORD=31", "|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k",
            "|RECORD=13|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100"])
            .write(to: file)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openDocument(file)
        try #require(await ready { model.projects.first?.snapshot != nil })
        let project = try #require(model.projects.first), tab = try #require(model.selectedTab)
        let objects = try await project.session.similarObjects(), seed = try #require(objects.first { $0.match.kind == "Part" })
        let workspace = DesignProbeWorkspace(dialog: FindSimilarDialog(tab: tab, seed: seed))
        await workspace.refresh(model)
        let group = try #require(workspace.groups.first), tile = try #require(group.state.probe.tiles.first)
        #expect(group.roots.count == 1 && tile.schematicObjects.count > group.roots.count)
        #expect(model.focusSimilar(tile, state: group.state, roots: group.roots))
        let viewer = try #require(model.viewers[tab]); await viewer.waitUntilLoaded()
        #expect(viewer.selection == group.roots)
        #expect(await model.closeAll())
    }

    @Test(.isolatedSettings) func commandFSeedsSelectionAndSelectMatchingSupportsScopesMaskZoomAndJump() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["A", "B"] {
            try schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=Signal|LOCATION.X=100|LOCATION.Y=100",
                                  "|RECORD=25|TEXT=Other|LOCATION.X=300|LOCATION.Y=100",
                                  "|RECORD=4|TEXT=Note|LOCATION.X=500|LOCATION.Y=100"])
                .write(to: folder.appending(path: name + ".SchDoc"))
        }
        let url = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: url)
        let model = BoardViewModel(); await model.openProject(url)
        let project = try #require(model.projects.first)
        let tab = try #require(project.references.compactMap { DocumentTab(project: url, reference: $0) }.first)
        model.open(tab)
        let viewer = try #require(model.viewers[tab])
        #expect(await ready { viewer.scene != nil })
        let sheet = try #require(viewer.schematic), label = sheet.drawingOrder[1]
        let command = try #require(EditorCommand.all.first { $0.id == "find-similar" })
        #expect(command.info.shortcut == KeyShortcut("f", modifiers: .command))
        let context = CommandContext(model: model)
        command.run(context); #expect(model.navigatorSearchRequest == 1 && model.projectFind == nil && model.findSimilar == nil)
        let keyboardFind = try #require(viewer.controls.onFind)
        keyboardFind(); #expect(model.navigatorSearchRequest == 2 && model.projectFind == nil)
        viewer.selection = [sheet.drawingOrder[0]] // Sheet metadata has no Find Similar seed.
        command.run(context); #expect(model.navigatorSearchRequest == 3 && model.findSimilar == nil)
        viewer.selection = []
        let projectFind = try #require(EditorCommand.all.first { $0.id == "project-find" })
        projectFind.run(context); #expect(model.projectFind != nil)
        model.projectFind = nil
        viewer.select(label)
        keyboardFind()
        let dialog = try #require(model.findSimilar)
        #expect(dialog.seed.match.id == .node(label) && dialog.seed.match.kind == "Net Label")
        #expect(dialog.seed.properties.contains { $0.key == "Text" && $0.value == "Signal" })
        #expect(!EditorCommand.cluster(CommandContext(model: model)).contains { $0.id == "find-similar" })
        await dialog.load(model); #expect(dialog.matches.count == 2)
        let text = try #require(dialog.rules.firstIndex { $0.key == "Text" })
        dialog.rules[text].mode = .same; #expect(dialog.matches.count == 1)
        dialog.rules[text].mode = .any; #expect(dialog.matches.count == 2)
        dialog.zoom = true; dialog.mask = true
        await model.runFindSimilar(dialog)
        #expect(viewer.selection == [sheet.drawingOrder[1], sheet.drawingOrder[2]])
        #expect(viewer.controls.searchOverlayObjects?.isEmpty == false && viewer.controls.highlight != nil)
        dialog.scope = .open; await dialog.load(model); #expect(dialog.matches.count == 2)
        dialog.scope = .project; await dialog.load(model); #expect(dialog.matches.count == 4)
        await model.runFindSimilar(dialog)
        #expect(model.tabs.count == 2)
        #expect(await ready { model.viewers.values.allSatisfy { $0.selection.count == 2 } })
        let other = try #require(dialog.matches.first { $0.path != tab.path })
        model.jumpToSimilar(other, dialog: dialog)
        #expect(model.selectedTab?.path == other.path && model.findSimilar == nil)
        #expect(EditorCommand.cluster(CommandContext(model: model)).first?.id == "find-similar")
        viewer.escape(); #expect(viewer.controls.searchOverlayObjects == nil)
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func libraryButtonSearchesCurrentItemAndWholeLibrary() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "L.PcbLib"); try LibraryFixture.pcb(stackPads: true).write(to: file)
        let model = BoardViewModel(); await model.openDocument(file)
        let tab = try #require(model.selectedTab), viewer = try #require(model.libraryViewers[tab])
        await viewer.waitUntilLoaded()
        #expect(await ready { viewer.scene != nil })
        let pad = try #require(viewer.item?.board?.pads.ids.first { _ in true })
        viewer.select(.pad(pad))
        // Q13: the cluster's Similar.
        let context = CommandContext(model: model)
        try #require(EditorCommand.cluster(context).first { $0.id == "find-similar" }).run(context)
        let dialog = try #require(model.findSimilar)
        #expect(dialog.scope == .item && dialog.scopes == [.item, .library])
        let selected = FindSimilar.objects(in: try #require(viewer.library), path: tab.path, item: viewer.selectedItem, selected: viewer.selection)
        #expect(dialog.seed.match.id == .pad(pad) && dialog.seed.rules == selected.first?.rules)
        await dialog.load(model); #expect(dialog.matches.count == 2)
        dialog.scope = .library; await dialog.load(model)
        await model.runFindSimilar(dialog); #expect(viewer.selection.count == 2)
        dialog.select = false; dialog.mask = true; dialog.zoom = true
        let before = viewer.selection; await model.runFindSimilar(dialog)
        #expect(viewer.selection == before && viewer.controls.searchOverlayObjects?.isEmpty == false)
        model.findSimilar = nil
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func sharedSheetResultsKeepInitiatingProjectAndCountEachDocumentOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A", "|RECORD=25|TEXT=B", "|RECORD=4|TEXT=Note"])
            .write(to: folder.appending(path: "Shared.SchDoc"))
        let model = BoardViewModel()
        for name in ["A", "B"] {
            let file = folder.appending(path: name + ".PrjPcb")
            try Data("[Design]\n[Document1]\nDocumentPath=Shared.SchDoc\n".utf8).write(to: file)
            await model.openProject(file)
        }
        #expect(model.projects.count == 2)
        let a = try #require(model.projects.first), b = try #require(model.projects.last)
        let aTab = try #require(a.references.compactMap { DocumentTab(project: a.url, reference: $0) }.first)
        let bTab = try #require(b.references.compactMap { DocumentTab(project: b.url, reference: $0) }.first)
        model.open(aTab); model.open(bTab)
        let aViewer = try #require(model.viewers[aTab]), bViewer = try #require(model.viewers[bTab])
        #expect(await ready { aViewer.scene != nil && bViewer.scene != nil })
        let aSheet = try #require(aViewer.schematic), bSheet = try #require(bViewer.schematic)
        aViewer.select(aSheet.drawingOrder[3]); bViewer.select(bSheet.drawingOrder[1])
        model.beginFindSimilar()
        let dialog = try #require(model.findSimilar)
        for scope: FindSimilarDialog.Scope in [.current, .open, .project] {
            dialog.scope = scope
            await model.runFindSimilar(dialog)
            #expect(dialog.message == nil && dialog.matches.count == 2)
            #expect(dialog.destinations[DocumentStore.locator(bTab.path)] == bTab)
            #expect(bViewer.selection == [bSheet.drawingOrder[1], bSheet.drawingOrder[2]])
            #expect(aViewer.selection == [aSheet.drawingOrder[3]])
            #expect(model.selectedTab == bTab)
        }
        model.jumpToSimilar(try #require(dialog.matches.first), dialog: dialog)
        #expect(model.selectedTab == bTab && model.findSimilar == nil)
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func schLibSearchExcludesPaperFromMaskAndZoomAndRootFromSelection() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "L.SchLib")
        try LibraryFixture.schematic().write(to: file)
        let model = BoardViewModel(); await model.openDocument(file)
        let tab = try #require(model.selectedTab), viewer = try #require(model.libraryViewers[tab])
        await viewer.waitUntilLoaded()
        #expect(await ready { viewer.scene != nil && !viewer.isSceneLoading })
        let scene = try #require(viewer.scene), item = try #require(viewer.item)
        let first = try #require(scene.objects.dropFirst().first)
        let id = try #require(LibraryScene.object(first.identity, in: item))
        viewer.select(id); model.beginFindSimilar()
        let dialog = try #require(model.findSimilar)
        dialog.mask = true; dialog.zoom = true
        await model.runFindSimilar(dialog)
        let ids = Set(dialog.matches.map(\.id))
        let expected = scene.objects.dropFirst().filter { LibraryScene.object($0.identity, in: item).map(ids.contains) == true }
        let overlay = try #require(viewer.controls.searchOverlayObjects)
        #expect(!expected.isEmpty && overlay.count == expected.count)
        #expect(overlay.map(\.geometry.boundsCorners) == expected.map(\.geometry.boundsCorners))
        var bounds = SceneBounds.empty
        for point in expected.flatMap(\.geometry.boundsCorners) { bounds.include(point) }
        let highlight = try #require(viewer.controls.highlight)
        #expect(highlight.boundingBoxOfPath == CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height))
        #expect(scene.objects.count > expected.count + 1)
        dialog.rules[0].mode = .any
        await model.runFindSimilar(dialog)
        let root = try #require(item.schematic?.drawingOrder.first)
        #expect(!viewer.selection.contains(.node(root)))
        #expect(viewer.selection == Set(dialog.matches.map(\.id)) && !viewer.selection.isEmpty)
        model.findSimilar = nil
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func selectedFractionalRegionSeedsModalAndSelectsMatchingRegions() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Regions.PcbLib"), bytes = LibraryFixture.pcb(fractionalRegions: true)
        try bytes.write(to: file)
        let model = BoardViewModel(); await model.openDocument(file)
        let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
        await viewer.waitUntilLoaded()
        #expect(await ready { viewer.scene != nil && !viewer.isSceneLoading })
        let board = try #require(viewer.item?.board), first = try #require(board.regions.ids.first { _ in true })
        viewer.select(.region(first))
        let keyboardFind = try #require(viewer.controls.onFind); keyboardFind()
        let dialog = try #require(model.findSimilar)
        #expect(dialog.seed.match.id == .region(first) && dialog.seed.match.kind == "Region")
        #expect(dialog.seed.properties.map(\.key) == ["Layer", "Outline", "Holes"])
        await model.runFindSimilar(dialog)
        #expect(viewer.selection == Set(board.regions.ids.map(LibraryObjectID.region)))
        let outline = try #require(dialog.rules.firstIndex { $0.key == "Outline" })
        dialog.rules[outline].mode = .same
        await model.runFindSimilar(dialog)
        #expect(viewer.selection == [.region(first)])
        #expect(try Data(contentsOf: file) == bytes)
        model.findSimilar = nil
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings, arguments: [0, 1, 2]) func jumpWaitsForRequestedPartAndModeScene(change: Int) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Parts.SchLib")
        let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
        let library = archive.original, itemID = library.order[0], sheet = try #require(library.items[itemID]?.schematic)
        let targetID = sheet.drawingOrder[2], targetPart = change == 1 ? 1 : 2, targetMode = change == 0 ? 0 : 1
        var target = try #require(sheet.nodes[targetID])
        target.part = targetPart; target.displayMode = targetMode
        try archive.preservingData(LibraryEdit.replaceObject(itemID, .node(targetID), .node(target)).apply(to: library)).write(to: file)
        let model = BoardViewModel(); await model.openDocument(file)
        let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
        await viewer.waitUntilLoaded()
        #expect(await ready { viewer.scene != nil && !viewer.isSceneLoading })
        let item = try #require(viewer.item), loaded = try #require(item.schematic)
        let seedID = loaded.drawingOrder[1], resultID = loaded.drawingOrder[2]
        viewer.select(.node(seedID)); model.beginFindSimilar()
        let dialog = try #require(model.findSimilar)
        await dialog.load(model)
        let match = try #require(dialog.matches.first { $0.id == .node(resultID) })
        let gate = FindSimilarSceneGate(); viewer.sceneCheckpoint = { await gate.pause() }
        defer { gate.resume(); viewer.sceneCheckpoint = nil }
        let focus = viewer.controls.focus, revision = viewer.revision
        model.jumpToSimilar(match, dialog: dialog)
        #expect(viewer.part == targetPart && viewer.displayMode == targetMode && viewer.isSceneLoading)
        #expect(viewer.controls.focus == focus && model.findSimilar == nil)
        #expect(await ready { gate.reached })
        #expect(viewer.revision == revision && viewer.controls.focus == focus)
        gate.resume()
        #expect(await ready { !viewer.isSceneLoading && viewer.revision > revision })
        #expect(viewer.selection == [.node(resultID)] && viewer.controls.focus == focus + 1)
        let highlight = try #require(viewer.controls.highlight)
        let bounds = try #require(viewer.controls.selection?.bounds)
        #expect(highlight.boundingBoxOfPath == CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height))
        #expect(viewer.controls.selection?.shapes.allSatisfy { $0.identity.schematic == resultID } == true)
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func supersededRunDoesNotApplyPreviouslyPublishedResults() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["A", "B"] { try schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A", "|RECORD=25|TEXT=B"]).write(to: folder.appending(path: name + ".SchDoc")) }
        let file = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: file)
        let model = BoardViewModel(); await model.openProject(file)
        let project = try #require(model.projects.first), tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        model.open(tab)
        let viewer = try #require(model.viewers[tab])
        #expect(await ready { viewer.schematic != nil })
        let sheet = try #require(viewer.schematic), seed = sheet.drawingOrder[1]
        viewer.select(seed); model.beginFindSimilar()
        let dialog = try #require(model.findSimilar)
        dialog.scope = .project; await dialog.load(model)
        #expect(dialog.matches.count == 4)
        dialog.mask = true; dialog.zoom = true
        let gate = FindSimilarSceneGate(); dialog.loadCheckpoint = { await gate.pause() }
        let run = Task { await model.runFindSimilar(dialog) }
        #expect(await ready { gate.reached })
        dialog.scope = .current
        gate.resume(); await run.value
        #expect(model.tabs == [tab] && viewer.selection == [seed])
        #expect(viewer.controls.searchOverlayObjects == nil)
        dialog.loadCheckpoint = nil; await model.runFindSimilar(dialog)
        #expect(dialog.matches.count == 2 && viewer.selection.count == 2 && model.tabs == [tab])
        model.findSimilar = nil; #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func escapeCancelsQueuedSearchActionsBeforeDelayedScenePublication() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "S.SchDoc")
        try schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A", "|RECORD=25|TEXT=B"]).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        let viewer = SheetViewer(tab: tab), gate = FindSimilarSceneGate()
        let sheet = try await project.schematic(at: file.path).current.document.schematic
        viewer.sceneCheckpoint = { await gate.pause() }; viewer.load(from: project, variant: nil)
        #expect(await ready { gate.reached })
        let ids = Set(sheet.drawingOrder.dropFirst()), focus = viewer.controls.focus
        viewer.applyFindSimilar(ids, select: true, clear: true, zoom: true, mask: true)
        viewer.controls.onDeselect?()
        gate.resume(); await viewer.waitUntilLoaded()
        #expect(viewer.scene != nil && viewer.selection.isEmpty)
        #expect(viewer.controls.searchOverlayObjects == nil && viewer.controls.focus == focus)
        await project.close()
    }
    private func ready(_ done: () -> Bool) async -> Bool {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
        return done()
    }
}
