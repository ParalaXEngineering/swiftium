import CoreGraphics
import AltiumFormats
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorPCB

/// A sheet showing one more text label, as a sheet edit from any client.
private struct LabelSheet: Command {
    func apply(to document: SchematicDocument) throws(CommandError) -> SchematicDocument {
        let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n|RECORD=4|TEXT=Edited|LOCATION.X=10|LOCATION.Y=10\n"
        do {
            let shown = try SchematicDocument(data: Data(text.utf8)).schematic
            var result = document
            guard var label = shown.nodes[shown.drawingOrder[1]] else { throw CommandError.refused(reason: "no label") }
            label.parent = label.parent.flatMap { _ in document.schematic.drawingOrder.first }
            result.schematic.drawingOrder.append(result.schematic.nodes.append(label))
            return result
        } catch { throw .refused(reason: "\(error)") }
    }
}

@MainActor private func until(_ seconds: Int = 60, _ done: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !done(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
    return done()
}

@MainActor private final class OutputActionGate {
    private(set) var arrived = false
    private var released = false
    private var waiting: CheckedContinuation<Void, Never>?
    func pause() async {
        arrived = true
        guard !released else { return }
        await withCheckedContinuation { waiting = $0 }
    }
    func release() { released = true; waiting?.resume(); waiting = nil }
}

/// Closes a window whose OutJob is still edited: since QF1 the close asks about it, and this answers Discard (within a deadline;
/// an unanswered prompt would wait forever).
@MainActor private func closeDiscarding(_ model: BoardViewModel, seconds: Int = 60) async -> Bool {
    final class Result { var closed: Bool? }
    let result = Result()
    let closing = Task { result.closed = await model.closeAll() }
    let finished = await until(seconds) {
        if model.closePrompt != nil { model.closePrompt?.finish(.discard); model.closePrompt = nil }
        return result.closed != nil
    }
    if !finished { closing.cancel() }
    return result.closed == true
}

/// Q8-ui: the Outputs tab over Q8a's generated project and OutJob (every supported type and the Altium-only ODB), its status cache
/// beside the project in a temporary folder.
@MainActor @Suite struct OutputsTabTests {
    @Test(.isolatedSettings, arguments: [false, true]) func failedProjectPauseRollsBackBusyAfterCloseCancellation(cancelPause: Bool) async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = OutputActionGate(); job.beforeEdit = { await gate.pause() }
        job.setEnabled(1, false)
        #expect(await until { gate.arrived })
        let pausing = Task { await job.pauseForProjectChange() }
        defer { gate.release(); pausing.cancel(); model.closePrompt?.finish(.cancel) }
        #expect(await until { job.busy && !job.closing })
        let closing = try #require(model.closeTab(job.tab))
        defer { closing.cancel() }
        #expect(await until { job.closing })
        if cancelPause { pausing.cancel() }
        gate.release()
        #expect(await pausing.value == false)
        #expect(await until { model.closePrompt != nil })
        model.closePrompt?.finish(.cancel); model.closePrompt = nil
        await closing.value
        #expect(!job.busy && !job.closing && model.tabs.contains(job.tab))
        #expect(await until { job.dirty && !job.outputs[0].enabled })
        job.beforeEdit = nil; job.setEnabled(2, false)
        #expect(await until { !job.outputs[1].enabled })
        #expect(await closeDiscarding(model))
    }
    @Test(.isolatedSettings) func immediateGenerateWaitsForOwnQueuedPublicationAndRefusesExternalReindex() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = try #require(job.version), gate = OutputActionGate()
        job.beforePublication = { version in if version != initial { await gate.pause() } }
        defer { gate.release() }
        job.setVariant("Lite"); job.generate([4])
        #expect(await until { gate.arrived })
        #expect(job.running && job.records.isEmpty)
        gate.release()
        #expect(await until { !job.running && job.variant == "Lite" && job.status[4] == .upToDate })
        #expect(job.records[4] != nil && job.runError == nil)
        job.beforePublication = nil
        let blocked = OutputActionGate(); job.beforeGeneration = { await blocked.pause() }
        defer { blocked.release() }
        job.generate([4]); #expect(await until { blocked.arrived })
        let editor = try #require(job.sharedEditor)
        _ = try await editor.apply([.init(.deleteOutput(1))], base: await editor.current.token)
        blocked.release()
        #expect(await until { !job.running && job.outputs.count == 7 })
        #expect(job.records.isEmpty && job.runs.isEmpty)
        #expect(await closeDiscarding(model))
    }
    @Test(.isolatedSettings) func acceptedGatedEditDrainsBeforeCleanTabCloseCollectsDecisions() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = OutputActionGate(); job.beforeEdit = { await gate.pause() }
        job.setEnabled(1, false)
        #expect(await until { gate.arrived })
        let closing = try #require(model.closeTab(job.tab))
        defer { gate.release(); model.closePrompt?.finish(.cancel); closing.cancel() }
        #expect(await until { job.closing })
        #expect(model.closePrompt == nil)
        gate.release()
        #expect(await until { model.closePrompt != nil })
        #expect(await job.sharedEditor?.state().dirty == true)
        model.closePrompt?.finish(.cancel); model.closePrompt = nil
        await closing.value
        #expect(await until { job.dirty && !job.closing && !job.outputs[0].enabled })
        #expect(model.tabs.contains(job.tab))
        let editor = try #require(job.sharedEditor)
        #expect(await closeDiscarding(model))
        let closedVersion = await editor.current.token
        job.setEnabled(1, false); await job.drainEdits()
        #expect(job.closing)
        #expect(await editor.current.token == closedVersion)
    }
    @Test(.isolatedSettings) func scalarQueueAdvancesOwnLineageAcrossAnIntermediateObservedPublication() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        var actions = 0
        let gate = OutputActionGate()
        job.beforeEdit = { actions += 1; if actions == 2 { await gate.pause() } }
        defer { gate.release() }
        let original = try #require(job.version)
        job.setEnabled(1, false); job.setEnabled(2, false)
        #expect(await until { gate.arrived && !job.outputs[0].enabled })
        let intermediate = try #require(job.version)
        #expect(intermediate != original && job.outputs[1].enabled)
        job.setEnabled(3, false, base: intermediate)
        gate.release(); await job.drainEdits()
        #expect(await until { job.outputs.prefix(3).allSatisfy { !$0.enabled } })
        #expect(job.error == nil)
        let editor = try #require(job.sharedEditor), staleRow = try #require(job.version)
        _ = try await editor.apply([.init(.deleteOutput(1))], base: await editor.current.token)
        #expect(await until { job.outputs.count == 7 && job.version != staleRow })
        job.setEnabled(1, true, base: staleRow)
        job.selectOutput(1, base: staleRow)
        await job.drainEdits()
        #expect(job.error != nil && job.selection == nil && job.outputs[0].enabled == false)
        #expect(await closeDiscarding(model))
    }
    @Test(.isolatedSettings, arguments: [false, true]) func externalVariantOrProfileOnlySwapClearsPreviewAndRetainsPendingDraft(profile: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "outjob-identity-" + UUID().uuidString)
        try OutputJobFixture.create(at: root.appending(path: "Project"))
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Project/J.OutJob")
        var text = try OutputJobText.newJob(.init(name: "Job"))
            .replacing(.addOutput(generator: .bom, name: "Same", source: nil, medium: nil))
            .replacing(.addOutput(generator: .bom, name: "Same", source: nil, medium: nil))
            .replacing(.setMediumOutputs(medium: 1, outputs: []))
        var first = OutputGenerationSettings(), second = OutputGenerationSettings()
        first.filename = "First"; second.filename = "Second"
        // Distinct filenames in both cases: equal default names would (rightly) collide in one folder.
        text = try text.replacing(.setGenerationSettings(output: 1, first)).replacing(.setGenerationSettings(output: 2, second))
        if !profile { text = try text.replacing(.setOutputVariant(output: 1, "Lite")).replacing(.setOutputVariant(output: 2, "[No Variations]")) }
        try text.originalData.write(to: url)
        let store = DocumentStore(), (model, job, _) = try await open(root, store: store, expectedOutputs: 2)
        let (other, peer, _) = try await open(root, store: store, expectedOutputs: 2)
        job.chosenFolder = root.appending(path: "Chosen")
        job.generate([1])
        #expect(await until { !job.running && job.records[1] != nil })
        peer.refreshStatus(); #expect(await until { peer.records[1] != nil })
        job.selection = 1; job.modal = .preview; peer.selection = 1; peer.modal = .structure
        let pending = try await peer.structureDraft().applying([.renameOutput(output: 1, "Pending text")], variantNames: peer.project.variantNames)
        let before = try #require(job.version), editor = try #require(job.sharedEditor)
        let edits: [OutputJobEdit] = profile ? [.setGenerationSettings(output: 1, second), .setGenerationSettings(output: 2, first)] : [.setOutputVariant(output: 1, "[No Variations]"), .setOutputVariant(output: 2, "Lite")]
        _ = try await editor.apply(edits.map { .init($0) }, base: await editor.current.token)
        #expect(await until { job.version != before && peer.version != before && job.records.isEmpty && peer.records.isEmpty })
        #expect(job.selection == nil && job.modal == nil && peer.selection == nil && peer.modal == .structure)
        #expect(pending.job.groups[0].outputs[0].name == "Pending text")
        await #expect(throws: (any Error).self) { try await peer.applyStructure(pending) }
        #expect(peer.modal == .structure && pending.commands.count == 1)
        #expect(await closeDiscarding(other)); #expect(await closeDiscarding(model))
    }
    @Test(.isolatedSettings) func creationKeepsPartialFileAndRejectsClosedOrCancelledTarget() async throws {
        let (model, _, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try #require(model.outputJobCreationTarget), project = target.project
        let changed = try Data(contentsOf: project) + Data("\n[External]\nKeep=1\n".utf8)
        try changed.write(to: project)
        await model.createOutputJob(in: root.appending(path: "Project"), named: "Kept", for: target)
        #expect(model.error?.contains("new file was kept") == true)
        #expect(try OutputJob(contentsOf: root.appending(path: "Project/Kept.OutJob")).groups.count == 1)
        #expect(try Data(contentsOf: project) == changed)
        model.error = nil
        #expect(await closeDiscarding(model))
        await model.createOutputJob(in: root, named: "Closed", for: target)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "Closed.OutJob").path))
        let (other, _, _) = try await open(root)
        let current = try #require(other.outputJobCreationTarget), gate = OutputActionGate()
        other.beforeOpening = { _ in await gate.pause() }
        let task = Task { await other.createOutputJob(in: root, named: "Cancelled", for: current) }
        defer { gate.release(); task.cancel() }
        #expect(await until { gate.arrived }); task.cancel(); gate.release(); await task.value
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "Cancelled.OutJob").path))
        #expect(await closeDiscarding(other))
    }
    @Test(.isolatedSettings) func structuralDraftUndoClearsRenumberedRuntimeAndStaleSettingsRefuse() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try #require(job.job), oldVersion = try #require(job.version)
        job.generate([4]); #expect(await until { !job.running && job.records[4] != nil })
        job.selection = 4; job.modal = .preview
        let draft = try await job.structureDraft().applying([.deleteOutput(1), .moveOutput(output: 3, to: 1), .addGeneratedFilesMedium(name: "Review", folder: "review"), .setMediumOutputs(medium: 2, outputs: [1, 2])], variantNames: job.project.variantNames)
        try await job.applyStructure(draft)
        #expect(await until { job.outputs.count == 7 && job.outputs[0].type == "BOM_PartType" })
        #expect(job.selection == nil && job.modal == nil && job.records.isEmpty && job.runs.isEmpty && job.notices.isEmpty)
        await #expect(throws: (any Error).self) { try await job.applySettings(.init(), source: "[Project Physical Documents]", output: 4, original: original, base: oldVersion) }
        await job.undo()
        #expect(await until { job.outputs.count == 8 && job.outputs[0].type == "Gerber X2" })
        await #expect(throws: (any Error).self) { try await job.applySettings(.init(), source: "[Project Physical Documents]", output: 4, original: original, base: oldVersion) }
        await job.redo(); await job.save()
        #expect(await until { !job.dirty })
        #expect(try OutputJob(contentsOf: URL(filePath: job.tab.path)).groups[0].outputs[0].type == "BOM_PartType")
        #expect(await closeDiscarding(model))
    }
    @Test(.isolatedSettings) func queuedActionsAndASecondWindowDraftCannotEditRenumberedOccupants() async throws {
        let store = DocumentStore(), (model, job, root) = try await open(store: store)
        defer { try? FileManager.default.removeItem(at: root) }
        let (other, second, _) = try await open(root, store: store)
        let stale = try await second.structureDraft(), gate = OutputActionGate()
        job.selection = 4; job.modal = .settings
        let settingsOutput = try #require(job.settingsOutput), settingsJob = try #require(job.settingsJob), settingsBase = try #require(job.settingsBase)
        job.beforeEdit = { await gate.pause() }
        job.setEnabled(1, false); job.setEnabled(2, false)
        defer { gate.release() }
        #expect(await until { gate.arrived })
        let editor = try #require(job.sharedEditor)
        _ = try await editor.apply([.init(.deleteOutput(1))], base: await editor.current.token)
        gate.release(); await job.drainEdits()
        #expect(await until { job.outputs.count == 7 && second.outputs.count == 7 })
        #expect(job.outputs[0].enabled && job.outputs[1].enabled && job.error != nil)
        #expect(job.selection == nil && job.modal == .settings && job.settingsOutput?.index == settingsOutput.index && job.settingsBase == settingsBase)
        await #expect(throws: (any Error).self) { try await job.applySettings(settingsOutput.settings, source: "[Project Physical Documents]", output: settingsOutput.index, original: settingsJob, base: settingsBase) }
        let changed = try await stale.applying([.renameOutput(output: 1, "Wrong occupant")], variantNames: job.project.variantNames)
        await #expect(throws: (any Error).self) { try await second.applyStructure(changed) }
        #expect(try await editor.outputJob().groups[0].outputs[0].name != "Wrong occupant")
        #expect(await closeDiscarding(other)); #expect(await closeDiscarding(model))
    }
    @Test(.isolatedSettings) func structuralApplyFreezesDoubleActionsAndCancelsSuspendedGeneration() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let draft = try await job.structureDraft().applying([.deleteOutput(1)], variantNames: job.project.variantNames)
        let gate = OutputActionGate(); job.beforeGeneration = { await gate.pause() }
        job.generate([4]); #expect(await until { gate.arrived })
        let applying = Task { try await job.applyStructure(draft) }
        defer { gate.release(); applying.cancel() }
        #expect(await until { job.mutating })
        job.setEnabled(2, false); job.generate([2])
        await #expect(throws: (any Error).self) { try await job.applyStructure(draft) }
        gate.release(); try await applying.value
        #expect(await until { !job.running && job.outputs.count == 7 })
        #expect(job.records.isEmpty && job.runs.isEmpty && job.outputs[1].enabled)
        #expect(await closeDiscarding(model))
    }
    @Test(.isolatedSettings) func inheritedExplicitBaseAndNamedBaseAreDistinctAndMultipleGroupsStayInspectable() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let editor = try #require(job.sharedEditor)
        let project = root.appending(path: "Project/P.PrjPcb")
        let native = try Data(contentsOf: project) + Data("\n[ProjectVariant2]\nDescription=Base\n[ProjectVariant3]\nDescription=None\n".utf8)
        try native.write(to: project)
        let separate = try await ProjectSession.open(project, store: model.store)
        _ = try await editor.apply([.init(.setGroupVariant("Lite")), .init(.setOutputVariant(output: 1, nil)), .init(.setOutputVariant(output: 2, "[No Variations]")), .init(.setOutputVariant(output: 3, "Base"), variantNames: separate.variantNames)], base: await editor.current.token)
        let plan = OutputJobPlan(job: try await editor.outputJob(), project: separate)
        #expect(plan.outputs[0].variant == "Lite" && plan.outputs[1].variant == nil && plan.outputs[2].variant == "Base")
        #expect(OutputVariantChoice.inherit.nativeValue == nil && OutputVariantChoice.base.nativeValue == "[No Variations]" && OutputVariantChoice.named("None").nativeValue == "None")
        #expect(OutputVariantChoice.base.title != OutputVariantChoice.named("Base").title && OutputVariantChoice.base.title != OutputVariantChoice.named("None").title)
        await separate.close(); _ = try await editor.discard()
        #expect(await closeDiscarding(model))
        let url = root.appending(path: "Project/J.OutJob")
        try (Data(contentsOf: url) + Data("\n[OutputGroup2]\nName=Other\nOutputType1=Future\nOutputName1=Visible second\nConfiguration1_Item1=RAW=Keep\n".utf8)).write(to: url)
        let (again, multiple, _) = try await open(root, expectedOutputs: 0)
        #expect(await until { multiple.job?.groups.count == 2 })
        #expect(multiple.outputs.isEmpty && multiple.generatable.isEmpty && multiple.authoringIssue != nil)
        #expect(multiple.job?.groups[1].outputs[0].name == "Visible second")
        multiple.generate(); #expect(!multiple.running)
        #expect(await closeDiscarding(again))
    }
    private func open(_ root: URL? = nil, store: DocumentStore = DocumentStore(), expectedOutputs: Int = 8) async throws -> (BoardViewModel, OutputsModel, URL) {
        let root = root ?? FileManager.default.temporaryDirectory.appending(path: "q8ui-" + UUID().uuidString)
        if !FileManager.default.fileExists(atPath: root.path) { try OutputJobFixture.create(at: root.appending(path: "Project")) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: store)
        model.outputCacheURL = { _ in root.appending(path: "status.json") }
        await model.openProject(root.appending(path: "Project/P.PrjPcb"))
        let project = try #require(model.projects.first)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .outjob })
        model.open(tab)
        let job = try #require(model.outputs[tab])
        #expect(await until { job.outputs.count == expectedOutputs && (expectedOutputs == 0 ? job.job != nil : job.status.count == expectedOutputs) })
        return (model, job, root)
    }

    @Test(.isolatedSettings) func newOutputJobCommandCreatesAttachesAndOpensEditableTab() async throws {
        let (model, old, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try #require(model.outputJobCreationTarget)
        var requested: OutputJobCreationTarget?
        let command = try #require(EditorCommand.all.first { $0.id == "new-outjob" })
        let context = CommandContext(model: model, newOutputJob: { requested = $0 })
        #expect(command.isEnabled(context)); command.run(context)
        #expect(requested == target)
        old.setEnabled(1, false)
        await model.createOutputJob(in: root.appending(path: "Project"), named: "Created", for: target)
        #expect(model.error == nil, "\(model.error ?? "")")
        let tab = try #require(model.selectedTab), created = try #require(model.outputs[tab])
        #expect(tab.kind == .outjob && tab.project == target.project && tab.path.hasSuffix("Created.OutJob"))
        #expect(await until { created.job != nil && !created.dirty })
        #expect(created.authoringIssue == nil && created.outputs.isEmpty)
        let oldEditor = try await model.store.outputJobEditor(at: URL(filePath: old.tab.path))
        #expect(try await oldEditor.outputJob().groups[0].outputs[0].enabled == false)
        #expect(await oldEditor.state().dirty)
        _ = try await oldEditor.discard()
        #expect(await closeDiscarding(model))
    }

    @Test(.isolatedSettings) func checkboxMarksTheTabDirtyAndSaveWritesIt() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        job.setEnabled(1, false)
        #expect(await until { job.dirty && job.outputs.first?.enabled == false })
        #expect(job.pill(job.outputs[0]) == .disabled && !job.generatable.contains(1))
        let context = CommandContext(model: model)
        let save = try #require(EditorCommand.all.first { $0.id == "save" })
        #expect(save.isEnabled(context))
        save.run(context)
        #expect(await until { !job.dirty })
        let url = root.appending(path: "Project/J.OutJob")
        #expect(try OutputJob(contentsOf: url).groups[0].outputs[0].enabled == false)
        #expect(await closeDiscarding(model))
        let (again, reopened, _) = try await open(root)
        #expect(reopened.outputs.first?.enabled == false && !reopened.dirty)
        #expect(await closeDiscarding(again))
    }

    @Test(.isolatedSettings) func undoRestoresTheCheckbox() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try Data(contentsOf: root.appending(path: "Project/J.OutJob"))
        job.setEnabled(3, false)
        #expect(await until { job.dirty && job.canUndo })
        try #require(EditorCommand.all.first { $0.id == "undo" }).run(CommandContext(model: model))
        #expect(await until { !job.dirty && job.outputs[2].enabled })
        try #require(EditorCommand.all.first { $0.id == "redo" }).run(CommandContext(model: model))
        #expect(await until { job.dirty && !job.outputs[2].enabled })
        await job.undo()
        #expect(await until { !job.dirty })
        #expect(try Data(contentsOf: root.appending(path: "Project/J.OutJob")) == before)
        #expect(await closeDiscarding(model))
    }

    @Test(.isolatedSettings) func generatingGivesUpToDateAndASheetEditGivesStale() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let bom = try #require(job.outputs.first { $0.type == "BOM_PartType" })
        job.selection = bom.index
        try #require(EditorCommand.all.first { $0.id == "outputs-generate" }).run(CommandContext(model: model))
        #expect(job.running)
        #expect(await until(120) { !job.running && job.pill(bom) == .upToDate })
        let files = job.files(bom)
        #expect(files.count == 1 && files[0].path.hasPrefix(root.appending(path: "Project/P-outputs").path))
        #expect(job.runs.isEmpty)
        let reveal = try #require(EditorCommand.all.first { $0.id == "outputs-reveal" })
        #expect(reveal.isEnabled(CommandContext(model: model)))
        let rows = OutputsModel.rows(try Data(contentsOf: files[0]), name: files[0].lastPathComponent)
        #expect(rows.first?.isEmpty == false)
        let project = try #require(model.projects.first).session
        let sheet = try await project.schematic(at: root.appending(path: "Project/A.SchDoc").path)
        try await sheet.apply(Transaction("label", base: await sheet.current.token, commands: [LabelSheet()]))
        #expect(await until(120) { job.pill(bom) == .stale })
        #expect(job.subtitle.hasSuffix("1 stale output"))
        // Closing would ask about the edited sheet: its edit is undone first.
        _ = try await sheet.undo()
        #expect(await closeDiscarding(model))
    }

    @Test(.isolatedSettings) func anAltiumOnlyOutputHasNoGenerate() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let step = try #require(job.outputs.first { $0.type == "ODB" })
        #expect(!OutputsModel.isSupported(step) && job.pill(step) == .altium && !job.generatable.contains(step.index))
        job.selection = step.index
        #expect(try #require(EditorCommand.all.first { $0.id == "outputs-generate" }).isEnabled(CommandContext(model: model)) == false)
        #expect(EditorCommand.cluster(CommandContext(model: model)).map(\.id) == ["outputs-preview", "outputs-settings", "outputs-reveal"])
        job.generate([step.index])
        #expect(await until { !job.running })
        #expect(job.runs.isEmpty)
        #expect(await closeDiscarding(model))
    }

    // MARK: Review pass (Codex P2s)

    /// Closing a dirty Outputs tab asks Save / Discard / Cancel: Cancel keeps it, Discard reverts the shared editor, Save writes.
    @Test(.isolatedSettings) func closingADirtyTabAsksSaveDiscardCancel() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Project/J.OutJob"), original = try Data(contentsOf: url)
        func close(_ answer: CatalogCloseCoordinator.Decision) async throws {
            let task = try #require(model.closeTab(job.tab))
            #expect(await until { model.closePrompt != nil })
            model.closePrompt?.finish(answer); model.closePrompt = nil
            await task.value
        }
        job.setEnabled(1, false)
        #expect(await until { job.dirty })
        try await close(.cancel)
        #expect(model.tabs.contains(job.tab) && job.dirty)
        try await close(.discard)
        #expect(!model.tabs.contains(job.tab) && model.outputs[job.tab] == nil)
        #expect(try Data(contentsOf: url) == original)
        let editor = try await model.store.outputJobEditor(at: url)
        #expect(await editor.state().dirty == false)
        #expect(await editor.current.document.originalData == original)
        model.open(job.tab)
        let again = try #require(model.outputs[job.tab])
        #expect(await until { again.outputs.count == 8 && again.outputs[0].enabled && !again.dirty })
        again.setEnabled(1, false)
        #expect(await until { again.dirty })
        let task = try #require(model.closeTab(again.tab))
        #expect(await until { model.closePrompt != nil })
        model.closePrompt?.finish(.save); model.closePrompt = nil
        await task.value
        #expect(!model.tabs.contains(again.tab))
        #expect(try OutputJob(contentsOf: url).groups[0].outputs[0].enabled == false)
        #expect(await closeDiscarding(model))
    }

    /// The shared editor opened under other variant names (a variant created or renamed since) still serves the tab, and the
    /// tab's edits are checked against the project's current variants.
    @Test(.isolatedSettings) func changedProjectVariantsKeepTheTabAvailable() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "q8ui-" + UUID().uuidString)
        try OutputJobFixture.create(at: root.appending(path: "Project"))
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        model.outputCacheURL = { _ in root.appending(path: "status.json") }
        _ = try await model.store.outputJobEditor(at: root.appending(path: "Project/J.OutJob"), variantNames: ["Before Rename"])
        await model.openProject(root.appending(path: "Project/P.PrjPcb"))
        let project = try #require(model.projects.first)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .outjob })
        model.open(tab)
        let job = try #require(model.outputs[tab])
        #expect(await until { job.outputs.count == 8 })
        #expect(job.failure == nil)
        job.setVariant("Lite")
        #expect(await until { job.variant == "Lite" && job.dirty })
        #expect(job.error == nil)
        await job.undo()
        #expect(await until { !job.dirty })
        #expect(await closeDiscarding(model))
    }

    /// A resolved OutJob folder the app cannot write asks for a grant (a folder containing it) and then runs into the OutJob's
    /// own folder; a choice outside it is refused.
    @Test(.isolatedSettings) func anUnwritableOutJobFolderAsksForAccessAndRetries() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: "Project/P-outputs").path); try? FileManager.default.removeItem(at: root) }
        let outputs = root.appending(path: "Project/P-outputs")
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outputs.path)
        let bom = try #require(job.outputs.first { $0.type == "BOM_PartType" })
        let destination = try #require(job.folder(bom))
        #expect(!OutputsModel.writable(destination))
        job.generate([bom.index])
        #expect(await until { job.askingFolder })
        #expect(!job.running && job.accessFolder == destination && job.pendingRun == [bom.index])
        // A folder that does not contain the destination is not a grant.
        model.chooseOutputFolder(root.appending(path: "Elsewhere"), for: job)
        #expect(job.accessFolder == nil && job.pendingRun == nil && job.error?.contains("P-outputs") == true && !job.running)
        job.askingFolder = false
        job.generate([bom.index])
        #expect(await until { job.accessFolder == destination })
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outputs.path)
        model.chooseOutputFolder(outputs, for: job)
        #expect(job.accessFolder == nil && job.chosenFolder == nil)
        #expect(await until(120) { !job.running && job.pill(bom) == .upToDate })
        #expect(job.files(bom).first?.path.hasPrefix(destination.path) == true)
        #expect(OutputsModel.isPermissionDenial("Error Domain=NSCocoaErrorDomain Code=513 \"You don’t have permission\"") && !OutputsModel.isPermissionDenial("Output file names collide"))
        #expect(await closeDiscarding(model))
    }

    @Test(.isolatedSettings) func grantsTheDeniedSecondDestinationAndRetainsChosenFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "output-access-" + UUID().uuidString)
        try OutputJobFixture.create(at: root.appending(path: "Project"))
        let second = root.appending(path: "Project/Second")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: second.path); try? FileManager.default.removeItem(at: root) }
        let text = OutputJobFixture.text().replacingOccurrences(of: "OutputMedium1_Type=GeneratedFiles", with: "OutputMedium1_Type=GeneratedFiles\nOutputMedium2=Second\nOutputMedium2_Type=GeneratedFiles\nOutputEnabled4_OutputMedium2=4") + "OutputBasePath2=Second\n"
        try Data(text.utf8).write(to: root.appending(path: "Project/J.OutJob"))
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: second.path)
        let (model, job, _) = try await open(root)
        let bom = try #require(job.outputs.first { $0.type == "BOM_PartType" })
        #expect(job.folders(bom).count == 2)
        job.generate([bom.index])
        #expect(await until { job.askingFolder })
        #expect(job.accessFolder?.resolvingSymlinksInPath().standardizedFileURL.path == second.resolvingSymlinksInPath().standardizedFileURL.path)
        job.askingFolder = false
        // A grant cannot override filesystem permissions; report once instead of reopening the same prompt.
        model.chooseOutputFolder(second, for: job)
        #expect(job.pendingRun == nil && !job.askingFolder && job.error?.contains("still cannot be written") == true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: second.path)
        job.generate([bom.index])
        #expect(await until(120) { !job.running && job.pill(bom) == .upToDate })
        #expect(job.files(bom).count == 2)
        let chosen = root.appending(path: "Chosen")
        job.chosenFolder = chosen
        try await job.applySettings(bom.settings, source: "[Project Physical Documents]", output: bom.index, original: job.job)
        #expect(job.chosenFolder == chosen)
        #expect(await closeDiscarding(model))
    }

    /// An unreadable status cache is said (statuses unknown), and a run that fails before any output says why instead of
    /// marking its rows cancelled.
    @Test(.isolatedSettings) func runLevelAndStatusCacheFailuresAreShown() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not json".utf8).write(to: root.appending(path: "status.json"))
        job.refreshStatus()
        #expect(await until { job.statusError != nil })
        #expect(job.statusError?.contains("status.json") == true && job.status.isEmpty)
        let bom = try #require(job.outputs.first { $0.type == "BOM_PartType" })
        job.generate([bom.index, 5])
        #expect(await until(120) { !job.running })
        #expect(job.runError != nil)
        #expect(!job.runs.values.contains(.cancelled))
        #expect(job.runs[bom.index].map { if case .failed = $0 { true } else { false } } == true)
        try FileManager.default.removeItem(at: root.appending(path: "status.json"))
        job.refreshStatus()
        #expect(await until { job.statusError == nil && job.status.count == 8 })
        job.clearRunError()
        #expect(await closeDiscarding(model))
    }

    /// The runner's notices stay with the output's result (fabrication profile warning on a Gerber run).
    @Test(.isolatedSettings) func fabricationNoticesStayWithTheResult() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let gerber = try #require(job.outputs.first { $0.type == "Gerber X2" })
        job.generate([gerber.index])
        #expect(await until(180) { !job.running && job.pill(gerber) == .upToDate })
        #expect(job.notices[gerber.index]?.contains { $0.contains("fabrication profile") } == true)
        #expect(await closeDiscarding(model))
    }

    // MARK: Delta review (close/edit ordering)

    /// Generate right after a variant change or an unticked output (their edits still queued) uses the new OutJob state.
    @Test(.isolatedSettings) func generateAfterPendingEditsUsesTheNewState() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let bom = try #require(job.outputs.first { $0.type == "BOM_PartType" }).index
        job.setVariant("Lite")
        job.generate([bom])
        #expect(await until(120) { !job.running && job.variant == "Lite" })
        #expect(await until(60) { job.outputs.first { $0.index == bom }.map(job.pill) == .upToDate })
        #expect(job.outputs.first { $0.index == bom }?.variant == "Lite")
        let wires = try #require(job.outputs.first { $0.type == "WireListNetlist" }).index
        for output in job.outputs where output.index != wires && output.index != bom && output.enabled { job.setEnabled(output.index, false) }
        job.setEnabled(bom, false)
        job.generate()
        #expect(await until(120) { !job.running })
        #expect(await until { job.records[wires] != nil })
        #expect(job.records.keys.sorted() == [bom, wires].sorted())
        #expect(job.records[bom].map { $0.generatedAt < job.records[wires]!.generatedAt } == true)
        #expect(await closeDiscarding(model))
    }

    /// A window close: queued edits land before the decisions, an edit after them is refused (never committed then lost), the
    /// reservation holds the editor until the window releases it, and a reopened project edits again.
    @Test(.isolatedSettings) func anEditDuringWindowCloseIsRefused() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Project/J.OutJob"), original = try Data(contentsOf: url)
        job.setEnabled(1, false)
        let close = Task { await model.prepareCatalogClose() }
        #expect(await until { model.closePrompt != nil })
        let editor = try await model.store.outputJobEditor(at: url)
        // The queued edit landed before the decision was asked.
        #expect(await editor.state().dirty)
        job.setEnabled(2, false)
        #expect(job.error?.contains("closing") == true)
        model.closePrompt?.finish(.discard); model.closePrompt = nil
        #expect(await close.value)
        job.error = nil
        job.setEnabled(3, false)
        #expect(job.error?.contains("closing") == true)
        await #expect(throws: (any Error).self) { _ = try await editor.apply([.init(.setEnabled(output: 4, false))], base: await editor.current.token) }
        #expect(await editor.state().dirty == false)
        #expect(await model.closeAll(prepared: true))
        #expect(try Data(contentsOf: url) == original)
        let (again, reopened, _) = try await open(root, store: model.store)
        reopened.setEnabled(1, false)
        #expect(await until { reopened.dirty })
        await reopened.undo()
        #expect(await until { !reopened.dirty })
        #expect(await closeDiscarding(again))
    }

    @Test(.isolatedSettings) func closingOneWindowsTabKeepsTheOtherWindowsEditor() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "q8ui-" + UUID().uuidString)
        try OutputJobFixture.create(at: root.appending(path: "Project"))
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DocumentStore(), url = root.appending(path: "Project/J.OutJob"), original = try Data(contentsOf: url)
        func window() async throws -> (BoardViewModel, OutputsModel) {
            let model = BoardViewModel(scopes: SecurityScopes(), store: store)
            model.outputCacheURL = { _ in root.appending(path: "status.json") }
            await model.openProject(root.appending(path: "Project/P.PrjPcb"))
            let project = try #require(model.projects.first)
            let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .outjob })
            model.open(tab)
            let job = try #require(model.outputs[tab])
            #expect(await until { job.outputs.count == 8 })
            return (model, job)
        }
        let (a, jobA) = try await window(), (b, jobB) = try await window()
        jobA.setEnabled(1, false)
        #expect(await until { jobA.dirty && jobB.dirty && jobB.canUndo })
        let task = try #require(a.closeTab(jobA.tab))
        await task.value
        #expect(a.closePrompt == nil && !a.tabs.contains(jobA.tab))
        #expect(jobB.dirty && jobB.canUndo && jobB.outputs[0].enabled == false)
        // Window A closes: B still holds the editor, so nothing is asked and nothing is dropped.
        #expect(await closeDiscarding(a))
        #expect(jobB.dirty && jobB.canUndo)
        await jobB.undo()
        #expect(await until { !jobB.dirty && jobB.canRedo })
        await jobB.redo()
        #expect(await until { jobB.dirty })
        // B is now the last owner: its tab close asks, and Discard reverts.
        let last = try #require(b.closeTab(jobB.tab))
        #expect(await until { b.closePrompt != nil })
        b.closePrompt?.finish(.discard); b.closePrompt = nil
        await last.value
        #expect(!b.tabs.contains(jobB.tab))
        #expect(try Data(contentsOf: url) == original)
        let editor = try await store.outputJobEditor(at: url)
        #expect(await editor.state().dirty == false)
        #expect(await closeDiscarding(b))
    }

    @Test(.isolatedSettings) func variantControlWritesTheGroupVariant() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(job.variant == nil)
        job.setVariant("Lite")
        #expect(await until { job.variant == "Lite" && job.dirty })
        #expect(job.outputs.allSatisfy { $0.variant == "Lite" } && job.subtitle.hasPrefix("Lite · "))
        await job.save()
        #expect(try OutputJob(contentsOf: root.appending(path: "Project/J.OutJob")).groups[0].variantName == "Lite")
        job.setVariant(nil)
        #expect(await until { job.variant == nil })
        #expect(await closeDiscarding(model))
    }

    @Test(.isolatedSettings) func readableMessagesAndCSVCells() {
        #expect(OutputsModel.readable(#"refused(reason: "Choose a folder")"#) == "Choose a folder")
        #expect(OutputsModel.readable(#"invalidArgument("CSV only")"#) == "CSV only" && OutputsModel.readable("plain") == "plain")
        #expect(OutputsModel.csvCells("\"A\",\"B \"\"x\"\"\",C") == ["A", "B \"x\"", "C"])
    }
}


extension OutputsTabTests {
    @Test(.isolatedSettings) func generationSettingsApplyUndoAndRejectStaleDraft() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try #require(job.job)
        var settings = OutputGenerationSettings(); settings.bomFormat = .xlsx; settings.folder = "exports"; settings.columns = ["Quantity", "Designators"]
        try await job.applySettings(settings, source: "[Project Physical Documents]", output: 4, original: original)
        #expect(await until { job.dirty && job.outputs[3].settings.bomFormat == .xlsx })
        #expect(OutputsModel.format(job.outputs[3]) == "Excel (.xlsx)")
        do {
            try await job.applySettings(settings, source: "[Project Physical Documents]", output: 4, original: original)
            Issue.record("Stale settings must refuse")
        } catch {}
        await job.undo()
        #expect(await until { !job.dirty && job.outputs[3].settings.bomFormat == .csv })
        // NavigationStack needs the hosted settingsScreenshots check; ImageRenderer cannot flatten its platform views.
        job.closing = true
        do {
            try await job.applySettings(settings, source: "[Project Physical Documents]", output: 4, original: job.job)
            Issue.record("Closing output must refuse settings")
        } catch {}
        job.closing = false
        #expect(await closeDiscarding(model))
    }
}

extension OutputsTabTests {
}

extension OutputsTabTests {
    /// A row's Duplicate and Delete each apply one structure transaction through the shared draft.
    @Test(.isolatedSettings) func duplicateAndDeleteFromTheRow() async throws {
        let (model, job, root) = try await open()
        defer { try? FileManager.default.removeItem(at: root) }
        await job.duplicate(job.outputs[3])
        #expect(await until { job.outputs.count == 9 && !job.busy }, "\(job.error ?? "")")
        #expect(job.outputs[8].name == "Name4 Copy" && job.outputs[8].type == "BOM_PartType" && job.error == nil)
        #expect(job.folderTree.rows.contains { $0.name == "Name4 Copy-P.csv" })
        await job.changeStructure { _ in [.deleteOutput(9)] }
        #expect(await until { job.outputs.count == 8 && !job.busy })
        #expect(job.error == nil)
        job.openDefinition(.output(nil))
        #expect(job.modal == .definition && job.definitionPage == .output(nil))
        job.modal = nil
        #expect(await closeDiscarding(model))
    }

    /// Library templates: the `Templates` folder in a library folder, one level below it, or beside the library file.
    @Test(.isolatedSettings) func libraryTemplatesAreListedFromTemplatesFolders() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "templates-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["ParalaX/Templates/ParalaX_BOM_PURCH.xlsx", "ParalaX/Templates/B.xltx", "ParalaX/Templates/~$open.xlsx", "ParalaX/Templates/Old.xls", "Templates/A.xlsx", "Other/C.xlsx"] {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        #expect(LibrarySettingsModel.templates(in: [root]).map(\.lastPathComponent) == ["A.xlsx", "B.xltx", "ParalaX_BOM_PURCH.xlsx"])
        #expect(LibrarySettingsModel.templates(in: [root.appending(path: "ParalaX")]).map(\.lastPathComponent) == ["B.xltx", "ParalaX_BOM_PURCH.xlsx"])
    }
}
