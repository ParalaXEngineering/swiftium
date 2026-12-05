import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorSchematic
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorWorkspace

@MainActor private func until(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    try #require(done(), sourceLocation: sourceLocation)
}

/// The opened project with its BOM table loaded (both lines joined to their parts).
@MainActor private func openProbeProject(_ folder: URL) async throws -> (model: BoardViewModel, bom: DocumentTab, table: BomTable) {
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    let bom = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .bom })
    model.open(bom)
    try await until {
        guard model.projects.first?.compiled != nil, case .success(let table)?? = model.boms[bom] else { return false }
        return table.totalQuantity == 2
    }
    return (model, bom, try #require(model.boms[bom].flatMap { try? $0?.get() }))
}

/// Review regressions: a sheet kind turned off while the PCB keeps the same kind reruns the search; Return during the debounce
/// selects the current query, not the shown one; Return selects matches on no tile too; the scan is cancellable.
@MainActor @Test(.isolatedSettings) func probeFindFollowsEachKindSetTheCurrentQueryAndElsewhereMatches() async throws {
    let folder = try writeProbeProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, bom, table) = try await openProbeProject(folder)
    let u1 = try #require(table.lines.first { $0.designators == ["U1"] }), r2 = try #require(table.lines.first { $0.designators == ["R2"] })
    model.revealBOM([u1.id], in: bom, action: .probe)
    await model.background.wait(for: "probe-open")
    let state = try #require(model.probe)
    let find = ProbeFind()
    find.text = "U1"
    find.show(try await model.probeMatches(find.query, of: state), tiles: state.probe.tiles, key: find.key(state.compile))
    // The query's kinds are the same union, but the shown matches no longer answer the key.
    let before = find.key(state.compile)
    find.sheetKinds.remove(.designator)
    #expect(find.query == before.query && find.key(state.compile) != before && find.shown == before)
    find.sheetKinds.insert(.designator)

    // U1 shown, R2 typed, Return before the debounce ran: R2 is selected on A.
    find.text = "R2"
    await model.submitProbeFind(find, of: state)
    #expect(model.probe == nil && model.selectedTab?.file == "A.SchDoc" && find.shown == find.key(state.compile))
    let a = try #require(model.selectedTab.flatMap { model.viewers[$0] })
    let r2Matches = try #require(find.tiles?[state.probe.tiles[0].id])
    #expect(!r2Matches.isEmpty)
    try await until { a.scene != nil && !a.selection.isEmpty }
    #expect(a.selection == Set(r2Matches.compactMap(\.object.schematic)))

    // R2's probe (A and PCB Bottom): U1 on B and on the top side is elsewhere; Return selects it on the open B and PCB tabs.
    model.revealBOM([r2.id], in: bom, action: .probe)
    await model.background.wait(for: "probe-open")
    let r2State = try #require(model.probe)
    let tabB = try #require(model.sheetTab(named: "B.SchDoc", in: r2State.project))
    let pcbTab = try #require(model.projects[0].references.compactMap { DocumentTab(project: r2State.project, reference: $0) }.first { $0.kind == .pcb })
    model.open(tabB); model.open(pcbTab)
    let b = try #require(model.viewers[tabB]), pcb = try #require(model.pcbViewers[pcbTab])
    try await until { b.scene != nil && pcb.model != nil }
    model.probe = r2State
    let elsewhere = ProbeFind()
    elsewhere.text = "U1"
    await model.submitProbeFind(elsewhere, of: r2State)
    #expect(elsewhere.elsewhere.map(\.name).contains("B.SchDoc") && model.probe == nil)
    let onB = try #require(elsewhere.others.first { $0.name == "B.SchDoc" })
    try await until { !b.selection.isEmpty && pcb.selection.count == 1 }
    #expect(b.selection == Set(onB.matches.compactMap(\.object.schematic)))

    // The worker scan stops with its caller.
    let snapshot = try #require(model.projects[0].snapshot)
    let index = try await model.projects[0].session.probeSearchIndex(for: snapshot)
    let scan = Task { try await BoardViewModel.matching(index, find.query, tiles: r2State.probe.tiles, snapshot: snapshot.id) }
    scan.cancel()
    await #expect(throws: CancellationError.self) { try await scan.value }
    #expect(await model.closeAll())
}

@MainActor @Suite struct DesignProbePresetTests {
    @Test func componentPresetInitialResetBOMUnitsAndPropertyFiltersAgree() async throws {
        let folder = try writeProbeProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, bom, table) = try await openProbeProject(folder)
        let line = try #require(table.lines.first { $0.designators == ["U1"] })
        model.revealBOM([line.id], in: bom, action: .probe)
        await model.background.wait(for: "probe-open")
        let original = try #require(model.probe), workspace = DesignProbeWorkspace(state: original)
        #expect(workspace.showsCriteria && workspace.groups.count == 1 && !workspace.canUseGroups)
        await workspace.prepare(model)
        #expect(workspace.canUseGroups && workspace.groups.first?.state.id == original.id)
        await workspace.refresh(model)
        #expect(workspace.groups.first?.state.id == original.id)
        #expect(workspace.componentSelection?.mode == .same && workspace.componentSelection?.references == ["U1"])
        let initial = try #require(workspace.groups.first?.state)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        #expect(try encoder.encode(initial.probe) == encoder.encode(original.probe))
        #expect(initial.bomLines == [line.number] && initial.probe.sheets == 2 && workspace.count == 1)
        workspace.componentSelection?.mode = .different
        #expect(!workspace.canUseGroups)
        await workspace.refresh(model)
        #expect(workspace.groups.first?.state.probe.components == ["R2"])
        workspace.componentSelection?.mode = .any; await workspace.refresh(model)
        #expect(workspace.groups.first?.state.probe.components == ["R2", "U1"])
        workspace.dialog?.rules.append(.init("Comment", mode: .same, value: "No such comment"))
        await workspace.refresh(model)
        #expect(workspace.groups.allSatisfy { $0.state.probe.tiles.isEmpty })
        workspace.reset(model); await workspace.refresh(model)
        let reset = try #require(workspace.groups.first?.state)
        #expect(try encoder.encode(reset.probe) == encoder.encode(original.probe))
        #expect(workspace.componentSelection?.mode == .same && workspace.count == 1)
        model.probe = nil; #expect(await model.closeAll())
    }
    /// A session compile ahead of the published snapshot must not store the criteria key: the publish retries and fills the groups.
    @Test func staleSnapshotWaitsForThePublishAndRecovers() async throws {
        let folder = try writeProbeProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, bom, table) = try await openProbeProject(folder)
        let line = try #require(table.lines.first { $0.designators == ["U1"] })
        model.revealBOM([line.id], in: bom, action: .probe)
        await model.background.wait(for: "probe-open")
        let workspace = DesignProbeWorkspace(state: try #require(model.probe))
        await workspace.prepare(model)
        workspace.componentSelection?.mode = .any
        await workspace.refresh(model)
        #expect(workspace.publishedKey == workspace.key)
        let published = model.projects[0].snapshot
        model.projects[0].snapshot = nil
        let stale = Task { await workspace.refresh(model) }
        // Parked = the run hit staleSnapshot, cleared the key and now waits for the publish (publishedKey was set before).
        try await until { workspace.busy && workspace.publishedKey == nil }
        #expect(workspace.busy && workspace.publishedKey == nil && !workspace.canUseGroups && workspace.message == nil)
        // The publish re-keys the view's task: the waiting run is cancelled and a new one runs.
        model.projects[0].snapshot = published
        stale.cancel(); await stale.value
        await workspace.refresh(model)
        #expect(workspace.groups.first?.state.probe.components == ["R2", "U1"] && workspace.publishedKey == workspace.key)
        #expect(workspace.message == nil && !workspace.busy)
        #expect("\(ProbeSearch.Error.staleSnapshot)" == "The design changed; wait for the current matches.")
        model.probe = nil; #expect(await model.closeAll())
    }

    @Test func directSimilarSeedUsesEffectiveSelectedVariantValues() async throws {
        let folder = try writeProbeProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        let document = try ProjectDocument(contentsOf: file).creatingVariant("Lite")
        try document.originalData.write(to: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        _ = try await editor.editVariant(.parameters("Lite", designator: "U1", values: [.init(name: "Comment", value: "Changed"), .init(name: "Value", value: "10k")], path: "\\U1AAAAAA"), base: await editor.current.token)
        try await editor.save()
        let (model, _, _) = try await openProbeProject(folder)
        model.selectVariant("Lite", of: file)
        try await until { model.projects.first?.compiled?.variant == "Lite" }
        let project = try #require(model.projects.first)
        let tab = try #require(project.references.compactMap { DocumentTab(project: file, reference: $0) }.first { $0.kind == .schematic })
        model.open(tab)
        let viewer = try #require(model.viewers[tab])
        try await until { viewer.scene != nil && viewer.netStyle.compiled?.variant == "Lite" }
        let id = try #require(viewer.schematic?.nodes.ids.first { viewer.schematic?.nodes[$0]?.uniqueID == "U1AAAAAA" })
        viewer.select(id); model.beginFindSimilar()
        let dialog = try #require(model.findSimilar)
        #expect(dialog.seed.properties.first { $0.key == "Comment" }?.value == "Changed")
        #expect(dialog.seed.properties.first { $0.key == "Parameter: Value" }?.value == "10k")
        let index = try #require(dialog.rules.firstIndex { $0.key == "Comment" }); dialog.rules[index].mode = .same
        let workspace = DesignProbeWorkspace(dialog: dialog); await workspace.refresh(model)
        #expect(workspace.count == 1 && workspace.groups.flatMap { $0.state.probe.tiles }.count == 2)
        model.findSimilar = nil; #expect(await model.closeAll())
    }

    @Test func netProbeHasNoMisleadingPartCriteriaAndKeepsTextFind() async throws {
        let folder = try writeProbeProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, _, _) = try await openProbeProject(folder)
        model.probe(net: "CLK", in: model.projects[0].url)
        await model.background.wait(for: "probe-open")
        let original = try #require(model.probe), workspace = DesignProbeWorkspace(state: original)
        await workspace.prepare(model); await workspace.resolveOriginal(model)
        #expect(!workspace.showsCriteria && workspace.dialog == nil && workspace.componentSelection == nil)
        #expect(workspace.groups.first?.state.probe.key == original.probe.key && workspace.canUseGroups)
        let result = try await model.probeMatches(.init(text: "CLK"), of: original)
        #expect(result?.total ?? 0 > 0)
        model.probe = nil; #expect(await model.closeAll())
    }
    /// Item 15: a bus member button swaps the open probe for the member's net (new id), and a gone member reports an error the modal can show.
    @Test func busMemberClickProbesThatNetWithANewIDAndAnUnknownOneReports() async throws {
        let folder = try writeProbeProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, _, _) = try await openProbeProject(folder)
        let url = model.projects[0].url
        model.probe(nets: ["CLK"], named: "BUS", in: url)
        await model.background.wait(for: "probe-open")
        let bus = try #require(model.probe)
        #expect(bus.probe.net == "BUS" && bus.probe.members == ["CLK"])
        model.probe(net: bus.probe.memberKeys[0], in: url)
        await model.background.wait(for: "probe-open")
        let member = try #require(model.probe)
        #expect(member.id != bus.id && member.probe.net == "CLK" && member.probe.members.isEmpty)
        model.probe(net: "GONE", in: url)
        await model.background.wait(for: "probe-open")
        #expect(model.error == "No net named GONE" && model.probe?.id == member.id)
        model.error = nil; model.probe = nil; #expect(await model.closeAll())
    }
    @Test func physicalPartPresetDoesNotMatchSameDesignatorInAnotherProject() async throws {
        let first = try writeProbeProject(), second = try writeProbeProject()
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let (model, bom, table) = try await openProbeProject(first)
        let line = try #require(table.lines.first { $0.designators == ["U1"] })
        model.revealBOM([line.id], in: bom, action: .probe)
        await model.background.wait(for: "probe-open")
        let original = try #require(model.probe), workspace = DesignProbeWorkspace(state: original)
        await workspace.prepare(model)
        let owner = try #require(model.projects.first)
        model.open(try #require(owner.references.compactMap { DocumentTab(project: owner.url, reference: $0) }.first { $0.kind == .schematic }))
        await model.openProject(second.appending(path: "P.PrjPcb"))
        let other = try #require(model.projects.last)
        model.open(try #require(other.references.compactMap { DocumentTab(project: other.url, reference: $0) }.first { $0.kind == .schematic }))
        try await until { model.projects.last?.snapshot != nil }
        workspace.dialog?.scope = .open; await workspace.refresh(model)
        #expect(workspace.groups.map(\.id) == [owner.url])
        #expect(workspace.groups.first?.state.probe.components == ["U1"])
        #expect(workspace.groups.first?.state.probe.sheets == 1)
        let secondSheet = try #require(owner.references.compactMap { DocumentTab(project: owner.url, reference: $0) }.first { $0.file == "B.SchDoc" })
        model.open(secondSheet)
        await workspace.refresh(model)
        #expect(workspace.groups.first?.state.probe.sheets == 2)
        await model.closeTab(secondSheet)?.value
        await workspace.refresh(model)
        #expect(workspace.groups.first?.state.probe.sheets == 1)
        model.probe = nil; #expect(await model.closeAll())
    }
}

/// Phase 5: PCB multi-selection resolves through the shared probe queries; the Design Probe's BomDoc and Variant Manager
/// destination cards keep the probed copy and variant and say why a destination is missing.
@MainActor @Suite struct DesignProbeDestinationTests {
    @Test(.isolatedSettings) func pcbMultiSelectionKeepsPropertiesAndShowInDesign() async throws {
        let folder = try writeProbeProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, _, _) = try await openProbeProject(folder)
        let project = try #require(model.projects.first)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .pcb })
        model.open(tab)
        let pcb = try #require(model.pcbViewers[tab])
        await pcb.waitUntilLoaded()
        let ids = try #require(pcb.model.map { Array($0.components.ids) })
        try #require(ids.count == 2)
        for id in ids { pcb.select(.component(id), extending: true) }
        let context = CommandContext(model: model)
        #expect(EditorCommand.cluster(context).map(\.id) == ["properties", "show-in-design"])
        #expect(EditorCommand.cluster(context).allSatisfy { $0.isEnabled(context) })
        #expect(context.pcbPropertiesInfo?.title == "2 objects" && context.pcbPropertiesInfo?.subtitle == "2 Component")
        #expect(model.pcbDesignTarget(on: tab) == .parts(["R2", "U1"]) && model.showInDesignRefusal == nil)
        try #require(EditorCommand.command("show-in-design")).run(context)
        await model.background.wait(for: "probe-open")
        #expect(model.probe?.probe.components == ["R2", "U1"])
        model.probe = nil
        // No compile: disabled with the reason.
        let snapshot = model.projects[0].snapshot
        model.projects[0].snapshot = nil
        #expect(!model.canShowSelectionInDesign && model.showInDesignRefusal == "The design is not compiled yet.")
        model.projects[0].snapshot = snapshot
        // A failed compile keeps the older published one: refused too.
        model.projects[0].compileFailure = "A.SchDoc cannot be read"
        #expect(model.pcbDesignTarget(on: tab) == .unavailable("The last compile failed: A.SchDoc cannot be read"))
        model.projects[0].compileFailure = nil
        #expect(await model.closeAll())
    }

    /// A second PCB of the project is not the compiled board: its objects never resolve by name or ID into the main one.
    @Test(.isolatedSettings) func onlyTheCompiledPCBResolves() async throws {
        let folder = try writeProbeProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.copyItem(at: folder.appending(path: "P.PcbDoc"), to: folder.appending(path: "Q.PcbDoc"))
        let file = folder.appending(path: "P.PrjPcb")
        try (String(contentsOf: file, encoding: .utf8) + "[Document5]\nDocumentPath=Q.PcbDoc\n").write(to: file, atomically: true, encoding: .utf8)
        let (model, _, _) = try await openProbeProject(folder)
        let project = try #require(model.projects.first)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.file == "Q.PcbDoc" })
        model.open(tab)
        let pcb = try #require(model.pcbViewers[tab])
        await pcb.waitUntilLoaded()
        for id in try #require(pcb.model.map { Array($0.components.ids) }) { pcb.select(.component(id), extending: true) }
        #expect(model.pcbDesignTarget(on: tab) == .unavailable("Only the project's compiled PCB (P.PcbDoc) resolves to the design."))
        #expect(!model.canShowSelectionInDesign)
        #expect(await model.closeAll())
    }

    /// R1 on a sheet repeated twice (1R1, 2R1), a BomDoc storing its line, a variant Lite not fitting copy 2.
    private func writeChannelProject(bom: Bool = true, variants: Bool = true) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try schematicFixture(["|RECORD=31", "|RECORD=15|UNIQUEID=REPEATSS", "|RECORD=32|OWNERINDEX=1|TEXT=Repeat(M, 1, 2)",
                              "|RECORD=33|OWNERINDEX=1|TEXT=M.SchDoc"]).write(to: folder.appending(path: "Top.SchDoc"))
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=R",
                              "|RECORD=34|OWNERINDEX=1|TEXT=R1"]).write(to: folder.appending(path: "M.SchDoc"))
        var documents = ["Top.SchDoc", "M.SchDoc"]
        if bom {
            try Data("|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R\n".utf8).write(to: folder.appending(path: "P.BomDoc"))
            documents.append("P.BomDoc")
        }
        let variant = variants ? "[ProjectVariant1]\nDescription=Lite\nVariationCount=1\nVariation1=Designator=2R1|UniqueId=\\2REPEATSS\\PART0001|Kind=1\n" : ""
        try Data(("[Design]\nHierarchyMode=2\nChannelDesignatorFormatString=$ChannelIndex$Component\n"
            + documents.enumerated().map { "[Document\($0.offset + 1)]\nDocumentPath=\($0.element)\n" }.joined() + variant).utf8)
            .write(to: folder.appending(path: "P.PrjPcb"))
        return folder
    }

    /// The probe of the part selected on copy B of M.SchDoc, in `variant`.
    private func probeCopyB(_ folder: URL, variant: String?) async throws -> BoardViewModel {
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        let file = folder.appending(path: "P.PrjPcb")
        await model.openProject(file)
        if let variant { model.selectVariant(variant, of: file) }
        try await until { model.projects.first?.compiled.map { $0.variant == variant } == true }
        let project = try #require(model.projects.first), compiled = try #require(project.compiled)
        let sheet = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.file == "M.SchDoc" })
        let i = try #require(compiled.instances.indices.first { compiled.instances[$0].path == "\\2REPEATSS" })
        let copy = DocumentTab(copy: try #require(SheetCopy(compiled.instances[i])), of: sheet)
        model.open(copy)
        let viewer = try #require(model.viewers[copy])
        try await until { viewer.scene != nil && viewer.instance == i }
        viewer.select(try #require(viewer.schematic?.nodes.ids.first { viewer.schematic?.nodes[$0]?.uniqueID == "PART0001" }))
        model.showSelectionInDesign()
        await model.background.wait(for: "probe-open")
        return model
    }

    @Test(.isolatedSettings) func destinationsKeepTheCopyAndSelectedVariantAndOpenTheirRows() async throws {
        let folder = try writeChannelProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await probeCopyB(folder, variant: "Lite")
        let state = try #require(model.probe)
        #expect(state.probe.components == ["2R1"])
        let found = try #require(try await model.probeDestinations(of: state))
        let row = try #require(found.variants.first), line = try #require(found.bom.first)
        #expect(found.variant == "Lite" && found.variants.count == 1 && row.designator == "2R1" && row.fitting == .notFitted && row.id.hasPrefix("\\2REPEATSS|"))
        #expect(found.bom.count == 1 && line.designators == ["1R1", "2R1"] && line.quantity == 1)
        // Click-through: the Variant Manager on this copy's row, the BOM tab revealing the line.
        #expect(model.show(row, of: state))
        #expect(model.selectedTab?.kind == .variants && model.variantViewStates[state.project]?.selection == row.id && model.variantViewStates[state.project]?.reveal == row.id)
        model.bomView.query = "nothing matches"
        #expect(model.show(line, of: state))
        #expect(model.selectedTab?.kind == .bom && model.bomView.query.isEmpty)
        // Revealed once the BOM tab's lines are joined with the card's compile, by ID and catalog identity.
        try await until { model.bomView.reveal == line.line && model.bomSelection.ids == [line.line] }
        #expect(model.bomJoinedCompile[try #require(model.selectedTab)] == state.compile)
        model.bomView.reveal = nil; model.bomSelection.ids = []
        var renamed = line; renamed.catalogID = "L.SchLib\\OTHER"
        #expect(model.show(renamed, of: state))
        #expect(model.bomView.reveal == nil && model.bomSelection.ids.isEmpty && model.pendingBomReveal == nil)
        // Closing the BOM tab forgets its join; reopened by the card, its raw lines never take the reveal, its new join does.
        let bomTab = try #require(model.selectedTab)
        await model.closeTab(bomTab)?.value
        #expect(model.bomJoinedCompile[bomTab] == nil)
        #expect(model.show(line, of: state))
        #expect(model.bomJoinedCompile[bomTab] == nil && model.bomView.reveal == nil && model.pendingBomReveal != nil)
        try await until { model.bomView.reveal == line.line && model.bomSelection.ids == [line.line] }
        #expect(model.bomJoinedCompile[bomTab] == state.compile)
        // A refusal while a reveal waits (here an edit not compiled yet) discards it.
        model.bomView.reveal = nil; model.bomSelection.ids = []
        model.pendingBomReveal = (bomTab, line, state.compile)
        model.projects[0].editsPending = true
        model.applyBomReveal()
        #expect(model.pendingBomReveal == nil && model.bomView.reveal == nil && model.bomSelection.ids.isEmpty)
        model.projects[0].editsPending = false
        // A failed compile, another selected variant or an edit the compile has not read refuse both cards.
        model.projects[0].compileFailure = "M.SchDoc cannot be read"
        #expect(!model.show(row, of: state) && !model.show(line, of: state) && model.error == "The last compile failed: M.SchDoc cannot be read")
        model.projects[0].compileFailure = nil
        model.projects[0].selectedVariant = nil
        #expect(!model.show(row, of: state) && model.error == "The design is compiling the selected variant.")
        model.projects[0].selectedVariant = "Lite"
        model.projects[0].editsPending = true
        #expect(!model.show(line, of: state) && model.error == "The design is compiling the latest edits.")
        model.projects[0].editsPending = false
        #expect(model.show(row, of: state))
        // A newer compile (Base): the cards' rows are stale and refuse; the probe's own compile is gone.
        model.selectVariant(nil, of: state.project)
        try await until { model.projects.first?.compiled.map { $0.variant == nil } == true }
        #expect(!model.show(row, of: state) && !model.show(line, of: state))
        #expect(try await model.probeDestinations(of: state) == nil)
        model.probe = nil; #expect(await model.closeAll())
    }

    /// An edit's pending state belongs to its project session: closing and reopening the project starts clean (a new
    /// session's document versions start again at 1, so no recorded token may outlive it).
    @Test(.isolatedSettings) func pendingEditsEndWithTheProjectSession() async throws {
        let folder = try writeChannelProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(file)
        try await until { model.projects.first?.compiled != nil }
        let url = try #require(model.projects.first?.url)
        #expect(model.compileRefusal(url) == nil)
        model.projects[0].editsPending = true
        #expect(model.compileRefusal(url) == "The design is compiling the latest edits.")
        await model.closeProject(url)
        #expect(model.compileRefusal(url) == "The design is not compiled yet.")
        await model.openProject(file)
        try await until { model.projects.first?.compiled != nil }
        #expect(model.compileRefusal(url) == nil)
        #expect(await model.closeAll())
    }

    /// A variant edit replaces the project session but keeps its snapshot until the new one compiles: that retained
    /// snapshot never passes for current, so cards cannot navigate with the old fitting; the new compile clears it.
    @Test(.isolatedSettings) func variantEditKeepsTheRetainedSnapshotPending() async throws {
        let folder = try writeChannelProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await probeCopyB(folder, variant: "Lite")
        let state = try #require(model.probe), url = state.project
        let row = try #require(try await model.probeDestinations(of: state)?.variants.first)
        let before = try #require(model.projects[0].snapshot?.id), session = model.projects[0].session
        #expect(await model.editVariant(.fit("Lite", designator: "2R1", path: "\\2REPEATSS\\PART0001"), project: url))
        #expect(model.projects[0].session !== session)
        // Either the replacement has not compiled yet (its retained snapshot is refused) or it already published.
        #expect(model.projects[0].snapshot?.id != before || model.compileRefusal(url) == "The design is compiling the latest edits.")
        try await until { model.projects[0].snapshot?.id != before && model.compileRefusal(url) == nil }
        #expect(!model.show(row, of: state))
        model.probe = nil
        model.showSelectionInDesign()
        await model.background.wait(for: "probe-open")
        let fresh = try #require(model.probe)
        #expect(try await model.probeDestinations(of: fresh)?.variants.map(\.fitting) == [.fitted])
        model.probe = nil
        // The variant edit is an unsaved project edit: discard it so closing does not wait for a Save/Discard decision.
        _ = try await #require(await model.projectParameterEditor(for: url)).discard()
        try await until { !model.isLoading && model.projects[0].session.document.variantNames == ["Lite"] && model.compileRefusal(url) == nil }
        #expect(await model.closeAll())
    }

    @Test(.isolatedSettings) func missingBomDocAndVariantsAreExplicit() async throws {
        let folder = try writeChannelProject(bom: false, variants: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await probeCopyB(folder, variant: nil)
        let state = try #require(model.probe)
        let found = try #require(try await model.probeDestinations(of: state))
        #expect(found.bom.isEmpty && found.bomUnavailable == "The project has no BomDoc.")
        #expect(found.variants.isEmpty && found.variantsUnavailable == "The project has no variants.")
        model.probe = nil; #expect(await model.closeAll())
    }
}
