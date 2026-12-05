import CoreGraphics
import Observation
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor

public enum OutputVariantChoice: Hashable {
    case inherit, base, named(String)
    public var nativeValue: String? { switch self { case .inherit: nil; case .base: "[No Variations]"; case let .named(name): name } }
    public var title: String { switch self { case .inherit: "Use group default"; case .base: "Base (no variations)"; case let .named(name): name + " (variant)" } }
    public init(_ value: String) { self = value.isEmpty ? .inherit : value == "[No Variations]" ? .base : .named(value) }
}

/// The Outputs tab of an OutJob (Q8-ui, "Sorties de fabrication" board): the shared OutJob editor (Q8b) for enable states and
/// the group variant, the runner's plan, run and cached status (Q8a). View state only: every write goes through the editor,
/// every generated file through the runner.
@MainActor @Observable public final class OutputsModel {
    public typealias Output = OutputJobPlan.Output
    /// A row's status pill.
    public enum Pill: String { case upToDate = "Up to Date", stale = "Stale", neverGenerated = "Never Generated", altium = "Generated elsewhere", disabled = "Disabled", unknown = "—" }
    /// A row of the current or last run; written rows clear when the run ends, failures stay until the next run.
    public enum RunState: Equatable { case queued, running, written, failed(String), cancelled }
    /// The bar's modals; `share` is the iPad Open in Files share sheet, `definition` one output or Files medium form (`definitionPage`).
    public enum Modal: String, Identifiable { case settings, preview, share, structure, inspection, definition; public var id: String { rawValue } }

    /// The PDF renderer the runner plots schematic pages with (the app's `CoreGraphicsPCBRenderer.pdf`, installed at launch by
    /// `OutputsModel.installRenderers()`); without one a PDF output throws.
    public static var pdfRenderer: OutputJobRun.PDFRenderer = { _ in throw CommandError.refused(reason: "No PDF renderer installed") }
    /// The ExportSTEP writer (the app's `STEPModelLoader.boardFile` in a build with OCCT); nil blocks ExportSTEP outputs.
    public static var stepWriter: OutputJobRun.STEPWriter?
    /// Draws a preview layer `scene` (view, width, height, palette) off the main actor: the app's `CoreGraphicsPCBRenderer`,
    /// installed at launch; without one previews have no image.
    public typealias LayerRenderer = @Sendable (PCBScene, PCBViewState, Int, Int, PCBPalette) -> CGImage?
    public static var layerRenderer: LayerRenderer?

    public let tab: DocumentTab
    public let project: ProjectSession
    public let cacheURL: URL
    public private(set) var job: OutputJob?
    public private(set) var version: VersionToken?
    public private(set) var authoringIssue: String?
    public private(set) var mutating = false
    private var reconciling = false
    private var projectChanging = false
    private var stopped = false
    public var busy: Bool { closing || mutating || reconciling || projectChanging }
    /// The first output group's outputs (Q8a runs single-group jobs only).
    public private(set) var outputs: [Output] = []
    public private(set) var failure: String?
    public private(set) var dirty = false
    public private(set) var canUndo = false
    public private(set) var canRedo = false
    public private(set) var status: [Int: OutputJobStatus.State] = [:]
    public private(set) var records: [Int: OutputJobStatus.Record] = [:]
    public private(set) var runs: [Int: RunState] = [:]
    public private(set) var running = false
    public var selection: Int?
    public var showingChecklist = false
    /// The output or medium the `definition` modal adds or edits.
    public var definitionPage: OutputStructurePage?
    public var modal: Modal? {
        didSet {
            if modal == .settings, oldValue != .settings { settingsOutput = selected; settingsJob = job; settingsBase = version }
            if modal != .settings { settingsOutput = nil; settingsJob = nil; settingsBase = nil }
        }
    }
    public private(set) var settingsOutput: Output?
    public private(set) var settingsJob: OutputJob?
    public private(set) var settingsBase: VersionToken?
    public var error: String?
    /// The project's folder for outputs whose OutJob folder cannot be resolved (asked once per project, kept in preferences).
    public var chosenFolder: URL?
    /// Asks the shell's folder importer; the run waiting for it resumes once a folder is chosen.
    public var askingFolder = false
    /// A resolved OutJob folder Swiftium may not write yet (sandbox): the importer asks for it or a folder containing it, then
    /// the run retries into the OutJob's own folder.
    public var accessFolder: URL?
    /// A failure of the whole run (no output named: a refused or unreadable status cache); cleared by the next run.
    public private(set) var runError: String?
    /// The status cache could not be read: statuses stay unknown until it can.
    public private(set) var statusError: String?
    /// Each output's notices from its last run (format substitutions, fabrication warnings), until it runs again.
    public private(set) var notices: [Int: [String]] = [:]
    @ObservationIgnored public var pendingRun: [Int]?
    /// Folders a run was refused writing into (the preflight cannot see every sandbox denial): the next run asks for them.
    @ObservationIgnored public var deniedFolders: Set<URL> = []
    @ObservationIgnored private var editor: OutputJobEditingSession?
    @ObservationIgnored private var publishedDocument: OutputJobText?
    @ObservationIgnored private var publishedSequence: UInt64?
    @ObservationIgnored private var publishing: Task<Void, Never>?
    @ObservationIgnored private var follow: Task<Void, Never>?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var runVersion: VersionToken?
    @ObservationIgnored private var grants: [URL] = []
    @ObservationIgnored private var editing: Task<(first: VersionToken, result: VersionToken)?, Never>?
    @ObservationIgnored public var beforeEdit: (() async -> Void)?
    /// DF-134: where an open or save refused by an interrupted save asks its choice (the window's prompt).
    @ObservationIgnored public var interruptedSave: InterruptedSavePrompt?
    @ObservationIgnored public var beforeGeneration: (() async -> Void)?
    @ObservationIgnored public var beforePublication: ((VersionToken) async -> Void)?

    public init(tab: DocumentTab, project: ProjectSession, cacheURL: URL? = nil) {
        self.tab = tab; self.project = project
        self.cacheURL = cacheURL ?? OutputJobStatus.cacheURL(for: URL(filePath: tab.path))
    }

    /// Opens the shared editor and follows its versions (undo, redo, saves and edits from the CLI or another window).
    public func start(store: DocumentStore) {
        for grant in startSavedGrants("outjobSettingsGrants", for: tab.path, start: { SecurityScopedAccess.platform.start($0) }) where grant.started { grants.append(grant.url) }
        follow = Task { [weak self, project, path = tab.path] in
            do {
                let editor = try await store.outputJobEditor(at: URL(filePath: path), variantNames: project.variantNames)
                self?.editor = editor
                let updates = await editor.publications()
                await self?.publish(await editor.state(), from: editor)
                for await state in updates {
                    guard !Task.isCancelled, let self else { return }
                    await publish(state, from: editor)
                }
            } catch is CancellationError {
            } catch {
                self?.failure = String(describing: error)
                self?.interruptedSave?.offer(error) { [weak self] in guard let self, !stopped else { return }; failure = nil; start(store: store) }
            }
        }
    }

    public func cancel() {
        stopped = true; closing = true; editing?.cancel()
        follow?.cancel(); publishing?.cancel(); statusTask?.cancel(); runTask?.cancel()
        for url in grants { SecurityScopedAccess.platform.stop(url) }; grants = []
    }
    public func grantSettingsURL(_ url: URL) {
        guard !grants.contains(url) else { return }
        if SecurityScopedAccess.platform.start(url) { grants.append(url) }
        if let data = try? SecurityScopedAccess.platform.bookmark(url, writable: true) {
            var all = EditorSettings.store.dictionary(forKey: "outjobSettingsGrants") ?? [:]
            var saved = all[tab.path] as? [Data] ?? []; if !saved.contains(data) { saved.append(data) }
            all[tab.path] = saved; EditorSettings.store.set(all, forKey: "outjobSettingsGrants")
        }
    }
    public func applySettings(_ settings: OutputGenerationSettings, source: String, output: Int, original: OutputJob?, base: VersionToken? = nil, name: String? = nil, variant: OutputVariantChoice? = nil) async throws {
        guard let editor, let base = base ?? version, !busy, !running else { throw CommandError.refused(reason: "Output job is busy or closing") }
        mutating = true; defer { mutating = false; refreshStatus() }
        await drainEdits()
        guard !closing, !running else { throw CommandError.refused(reason: "Output job is busy or closing") }
        let snapshot = try await editor.outputJobDraft(base: base), current = snapshot.job
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let original, try encoder.encode(current) == encoder.encode(original) else { throw CommandError.refused(reason: "Output job changed while settings were open; reopen Settings") }
        var edits: [OutputJobEdit] = [.setGenerationSettings(output: output, try settings.validated())]
        if source != snapshot.sources[output] { edits.insert(.setSource(output: output, source), at: 0) }
        if let name, name != current.groups.first?.outputs.first(where: { $0.index == output })?.name { edits.append(.renameOutput(output: output, name)) }
        if let variant { edits.append(.setOutputVariant(output: output, variant.nativeValue)) }
        _ = try await editor.apply(edits.map { OutputJobCommand($0, group: current.groups.first?.index ?? 1, variantNames: project.variantNames) }, base: base, label: "Output Settings")
    }

    public func structureDraft() async throws -> OutputJobDraft {
        guard let editor, let version, !busy, authoringIssue == nil else { throw CommandError.refused(reason: authoringIssue ?? "Output job is busy or closing") }
        return try await editor.outputJobDraft(base: version)
    }
    public func applyStructure(_ draft: OutputJobDraft) async throws {
        guard let editor, !busy, authoringIssue == nil, !draft.commands.isEmpty else { throw CommandError.refused(reason: authoringIssue ?? "Output job is busy, closing, or has no changes") }
        mutating = true; defer { mutating = false; refreshStatus() }
        runTask?.cancel(); await runTask?.value
        await drainEdits()
        guard !closing, !Task.isCancelled else { throw CommandError.refused(reason: Self.closingMessage) }
        _ = try await editor.apply(draft.commands, base: draft.base, label: "Output Job Structure")
        clearRuntime()
    }

    /// Opens the output or Files medium form on its own (Add Output, a medium's Edit in the folder tree).
    public func openDefinition(_ page: OutputStructurePage) { definitionPage = page; modal = .definition }
    /// One structure change from the tab (a row's Delete or Duplicate), applied as its own transaction.
    public func changeStructure(_ edits: (OutputJobDraft) throws -> [OutputJobEdit]) async {
        do {
            let draft = try await structureDraft()
            try await applyStructure(try await draft.applying(try edits(draft), variantNames: project.variantNames))
        } catch { self.error = Self.readable(String(describing: error)) }
    }
    /// A copy at the end of the definitions: same generator, source (when it is a project document), variant, settings and first
    /// Files medium.
    public func duplicate(_ output: Output) async {
        await changeStructure { draft in
            guard let generator = OutputJobGenerator(rawValue: output.type), let group = draft.job.groups.first,
                  let original = group.outputs.first(where: { $0.index == output.index }) else { throw CommandError.refused(reason: "Swiftium cannot duplicate \(output.type) outputs") }
            let n = group.outputs.count + 1, source = draft.sources[output.index].flatMap { project.outputJobSourceChoices(for: generator).contains($0) ? $0 : nil }
            let medium = original.media.first { m in group.media.contains { $0.index == m && $0.type == OutputJobGenerator.mediumType(for: output.type) } }
            return [.addOutput(generator: generator, name: output.name + " Copy", source: source, medium: medium, recordsFrom: output.index),
                    .setOutputVariant(output: n, OutputVariantChoice(group.ownVariant(original)).nativeValue), .setGenerationSettings(output: n, output.settings)]
        }
    }

    private func clearRuntime(closeDrafts: Bool = true) {
        statusTask?.cancel(); status = [:]; records = [:]; runs = [:]; notices = [:]
        selection = nil
        if closeDrafts || modal == .preview || modal == .share { modal = nil }
        pendingRun = nil; askingFolder = false; accessFolder = nil
        runError = nil; statusError = nil
    }

    private func publish(_ state: EditingState<OutputJobText>, from editor: OutputJobEditingSession) async {
        let next = Task<Void, Never> { [weak self, previous = publishing] in
            await previous?.value
            await self?.install(state, from: editor)
        }
        publishing = next
        await next.value
        if publishing == next { publishing = nil }
    }
    private func install(_ state: EditingState<OutputJobText>, from editor: OutputJobEditingSession) async {
        guard !stopped, !Task.isCancelled, publishedSequence.map({ state.sequence > $0 }) ?? true else { return }
        await beforePublication?(state.version)
        guard !stopped, !Task.isCancelled else { return }
        do {
            let job = try await editor.outputJob(state.document)
            let issue = await editor.outputJobAuthoringIssue(state.document)
            guard !Task.isCancelled, !stopped else { return }
            if let previous = publishedDocument, try await editor.outputJobStructureChanged(from: previous, to: state.document) {
                reconciling = true
                // A preparing run has not bound integer targets yet; it validates its own queue's exact resulting version.
                if let runVersion, runVersion != state.version { runTask?.cancel(); await runTask?.value }
                clearRuntime(closeDrafts: false); reconciling = false
            }
            // No suspension below: history flags, job, variant and outputs appear together (one waited on implies the others).
            dirty = state.dirty; canUndo = state.undoCount > 0; canRedo = state.redoCount > 0
            publishedSequence = state.sequence
            publishedDocument = state.document
            version = state.version
            self.job = job
            authoringIssue = issue
            outputs = job.groups.count == 1 ? runner(job).plan().outputs : []
            failure = nil
            refreshStatus()
        } catch { dirty = state.dirty; canUndo = state.undoCount > 0; canRedo = state.redoCount > 0; failure = String(describing: error) }
    }

    private func runner(_ job: OutputJob) -> OutputJobRun {
        OutputJobRun(job: job, url: URL(filePath: tab.path), project: project, pdf: Self.pdfRenderer, step: Self.stepWriter)
    }
    /// One output's files generated in memory (nothing written, no folder needed); throws for blocked and Altium-only outputs.
    public func preview(_ output: Output) async throws -> (files: [OutputJobRun.File], notices: [String]) {
        guard let job else { throw CommandError.refused(reason: "Output job is not loaded") }
        return try await runner(job).preview(output)
    }

    /// Recomputes every output's status from the cache and current inputs (fingerprints), coalescing bursts of edits.
    public func refreshStatus() {
        guard let job, let version, !closing else { return }
        statusTask?.cancel()
        let runner = runner(job), cacheURL = cacheURL, previous = records
        statusTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            do {
                let result = try await runner.status(cacheURL: cacheURL)
                let cache = try await Task.detached { try OutputJobStatus.load(cacheURL: cacheURL) }.value
                guard !Task.isCancelled, let self, self.version == version, !busy else { return }
                status = result
                // A cached integer index is not an output identity. Only keep verified previews, or previously accepted ones.
                records = cache.records.filter { index, record in
                    result[index] == .upToDate || previous[index].map { $0.fingerprint == record.fingerprint && $0.generatedAt == record.generatedAt } == true
                }
                statusError = nil
            } catch {
                guard !Task.isCancelled, !(error is CancellationError), let self, self.version == version, !busy else { return }
                status = [:]; records = [:]
                statusError = "Cannot read the output status cache (\(cacheURL.lastPathComponent)): \(Self.readable(String(describing: error)))"
            }
        }
    }

    // MARK: Facts

    public var group: OutputJob.Group? { job?.groups.first }
    public var selected: Output? { outputs.first { $0.index == selection } }
    /// Outputs by category in the board's order (`OutputCategory<n>`), unknown categories after.
    public var sections: [(category: String, outputs: [Output])] {
        let order = ["Fabrication", "Assembly", "Documentation", "Report", "Export", "Validation", "Netlist"]
        let names = outputs.map(\.category).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .sorted { (order.firstIndex(of: $0) ?? order.count) < (order.firstIndex(of: $1) ?? order.count) }
        return names.map { name in (name, outputs.filter { $0.category == name }) }
    }
    /// The group variant, nil for none.
    public var variant: String? {
        guard let name = group?.variantName, !name.isEmpty, name != "[No Variations]" else { return nil }
        return name
    }

    public func pill(_ output: Output) -> Pill {
        guard output.enabled else { return .disabled }
        if case .altiumOnly = output.support { return .altium }
        // A blocked output (unknown variant, unresolved source) was never generated by Swiftium unless it has a record.
        if case .blocked = output.support, records[output.index] == nil { return .neverGenerated }
        switch status[output.index] {
        case .upToDate?: return .upToDate
        case .stale?: return .stale
        case .neverGenerated?: return .neverGenerated
        case .altiumOnly?: return .altium
        case nil: return .unknown
        }
    }
    public var subtitle: String {
        let stale = outputs.count { pill($0) == .stale }
        return "\(variant ?? "No variant") · \(stale) stale output\(stale == 1 ? "" : "s")"
    }

    public static func isSupported(_ output: Output) -> Bool { if case .supported = output.support { true } else { false } }
    public static func generator(_ output: Output) -> OutputJobPlan.Generator? { if case let .supported(g, _) = output.support { g } else { nil } }
    /// The generator a supported type uses, also for a blocked one (its format and preview kind).
    public static func kind(_ output: Output) -> OutputJobPlan.Generator? {
        generator(output) ?? ["Gerber X2": .gerber, "Gerber": .gerber, "NC Drill": .drill, "BOM_PartType": .bom, "Schematic Print": .schematicPDF,
                              "WireListNetlist": .wirelist, "Pick Place": .pickPlace,
                              "Assembly": .assemblyDrawing, "Drill": .fabricationDrawing, "ExportSTEP": .step][output.type]
    }
    public static func notice(_ output: Output) -> String? { if case let .supported(_, notice) = output.support { notice } else { nil } }
    public static func needsFolder(_ output: Output) -> Bool { output.folders.contains { if case .needsFolder = $0 { true } else { false } } }

    /// What Swiftium writes (Q8a's generators), not Altium's native settings for the output.
    public static func format(_ output: Output) -> String {
        switch kind(output) {
        case .gerber?: "RS-274X2 · mm 4:6"
        case .drill?: "Excellon · mm 4:6"
        case .bom?: output.settings.bomFormat == .xlsx ? "Excel (.xlsx)" : "CSV"
        case .schematicPDF?, .assemblyDrawing?, .fabricationDrawing?: "PDF"
        case .step?: "STEP AP214 · mm"
        case .wirelist?: output.settings.netlist == .json ? "JSON" : "Wire list"
        case .pickPlace?: "CSV · " + (output.settings.pickPlaceUnits ?? ((try? PickPlace.Options(pickPlaceView: output.configuration).units == .mil) == true ? "mil" : "mm"))
        case nil: output.format
        }
    }

    /// The detail line: the blocking reason, else the source documents.
    public static func detail(_ output: Output) -> String {
        if case let .blocked(reason) = output.support { return reason }
        if output.sources.isEmpty { return output.type }
        if output.sources.count > 2 { return "\(output.sources.count) documents" }
        return output.sources.map(\.lastPathComponent).joined(separator: ", ")
    }

    public static func icon(_ output: Output) -> String {
        switch output.type {
        case "Gerber X2", "Gerber": "sw.gerber"
        case "NC Drill", "Drill": "sw.nc-drill"
        case "ODB++", "IPC2581": "sw.odb-ipc2581"
        case "Pick Place": "sw.pick-and-place"
        case "Assembly": "sw.assembly-drawing"
        case "BOM_PartType": "sw.bom"
        case "Schematic Print": "sw.schematic-sheet"
        case "PCB Print", "PCB 3D Print": "sw.pcb-document"
        case "ExportSTEP": "sw.step-export"
        default: output.category == "Validation" ? "sw.erc-drc" : output.type.localizedCaseInsensitiveContains("netlist") ? "sw.signals" : "sw.export"
        }
    }

    /// Where the output goes: the OutJob's folder, else the chosen one; nil while a folder is needed.
    public func folder(_ output: Output) -> URL? { folders(output).first }
    public func folders(_ output: Output) -> [URL] {
        if Self.needsFolder(output) { return chosenFolder.map { [$0] } ?? [] }
        return output.folders.compactMap { if case let .resolved(url) = $0 { url } else { nil } }
    }
    /// The folder as the bar shows it: relative to the project folder inside it.
    public func folderText(_ url: URL) -> String {
        let root = project.url.deletingLastPathComponent().standardizedFileURL.path + "/"
        let path = url.standardizedFileURL.path
        return path.hasPrefix(root) ? String(path.dropFirst(root.count)) + "/" : path
    }

    /// The written files of the last generation that still exist.
    public func files(_ output: Output) -> [URL] {
        (records[output.index]?.files ?? []).map { URL(filePath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: Edits (Q8b)

    public func setEnabled(_ index: Int, _ on: Bool, base: VersionToken? = nil) { edit(.setEnabled(output: index, on), label: on ? "Enable Output" : "Disable Output", base: base) }
    public func setVariant(_ name: String?, base: VersionToken? = nil) {
        guard name != variant else { return }
        edit(.setGroupVariant(name), label: "Output Variant", base: base)
    }
    public func selectOutput(_ index: Int, base: VersionToken?) {
        guard base == version, !busy else { error = "Output job changed; select the current row again."; return }
        selection = index
    }
    /// A click on empty list space: nothing selected, so the pane shows the folder tree.
    public func deselect() { selection = nil }
    /// A window or project close has taken (or is taking) its decisions: edits are refused until it ends or stops.
    public var closing = false
    private static let closingMessage = "The output job is closing; edits are no longer accepted."
    /// Lands every queued edit (a close collects its decisions, Generate reads the job, after them).
    public func drainEdits() async { while let pending = editing { _ = await pending.value; if editing == pending { editing = nil } } }
    /// The shared editor, for the tab's close reservation.
    public var sharedEditor: OutputJobEditingSession? { editor }
    public func pauseForProjectChange() async -> Bool {
        guard !busy, modal == nil else { return false }
        projectChanging = true
        var paused = false
        defer { if !paused { projectChanging = false } }
        await drainEdits(); runTask?.cancel(); await runTask?.value
        guard !closing, !Task.isCancelled else { return false }
        paused = true; return true
    }
    public func resumeAfterProjectChange() { projectChanging = false; if !closing { refreshStatus() } }

    /// Edits apply in order, each on the version the previous one made (two quick checkbox clicks are two transactions).
    private func edit(_ edit: OutputJobEdit, label: String, base: VersionToken? = nil) {
        guard let editor else { return }
        guard !busy, !running, let observed = base ?? version else { error = "Output job is busy or closing"; return }
        editing = Task { [previous = editing, group = group?.index ?? 1] in
            let prior = await previous?.value
            guard !Task.isCancelled else { return nil }
            await beforeEdit?()
            guard !Task.isCancelled else { return nil }
            // Successful chained applies span only this queue's versions: an interleaved external change makes apply refuse.
            let continues = prior.map { observed.rawValue >= $0.first.rawValue && observed.rawValue <= $0.result.rawValue } ?? false
            let base = continues ? prior!.result : observed
            do {
                let result = try await editor.apply([OutputJobCommand(edit, group: group, variantNames: project.variantNames)], base: base, label: label)
                return (continues ? prior!.first : observed, result.version)
            }
            catch { self.error = String(describing: error) }
            return nil
        }
    }
    public func undo() async {
        guard let editor, canUndo else { return }
        guard !busy, !running else { error = Self.closingMessage; return }
        mutating = true; defer { mutating = false; refreshStatus() }
        await drainEdits()
        do { _ = try await editor.undo() } catch { self.error = String(describing: error) }
    }
    public func redo() async {
        guard let editor, canRedo else { return }
        guard !busy, !running else { error = Self.closingMessage; return }
        mutating = true; defer { mutating = false; refreshStatus() }
        await drainEdits()
        do { _ = try await editor.redo() } catch { self.error = String(describing: error) }
    }
    /// True when the save landed (also when there is no editor); a refusal sets `error`.
    @discardableResult public func save() async -> Bool {
        guard let editor else { return true }
        guard !busy else { error = Self.closingMessage; return false }
        mutating = true; defer { mutating = false; refreshStatus() }
        await drainEdits()
        do { try await editor.save(); return true } catch { self.error = String(describing: error); interruptedSave?.offer(error); return false }
    }
    /// Saves once queued edits land, when the editor holds unsaved ones (its own state: `dirty` may not be published yet).
    /// nil: nothing to save; else whether the save landed.
    public func saveIfDirty() async -> Bool? {
        await drainEdits()
        guard let editor, await editor.state().dirty else { return nil }
        return await save()
    }

    // MARK: Run (Q8a)

    /// The enabled supported outputs (Generate All, ⌘R).
    public var generatable: [Int] { outputs.filter { $0.enabled && Self.isSupported($0) }.map(\.index) }

    /// Runs the outputs one at a time, each into its own folder; an output whose folder is unknown asks for one first. nil: the
    /// enabled supported outputs (Generate All). Targets come from the OutJob after every queued edit (a just-changed variant
    /// or checkbox), read from the shared editor, never from the last published state.
    public func generate(_ indices: [Int]? = nil) {
        guard !running, !busy, job?.groups.count == 1, let editor, let observed = version else { return }
        accessFolder = nil // a dismissed earlier prompt's request
        running = true; error = nil; runError = nil
        let cacheURL = cacheURL, queued = editing
        runVersion = nil
        runTask = Task {
            defer { running = false; runVersion = nil; refreshStatus() }
            let prior = await queued?.value
            await drainEdits()
            await beforeGeneration?()
            guard !Task.isCancelled, !closing else { return }
            let continues = prior.map { observed.rawValue >= $0.first.rawValue && observed.rawValue <= $0.result.rawValue } ?? false
            let expected = continues ? prior!.result : observed
            let state = await editor.state()
            guard state.version == expected else { runError = "Output job changed while preparing generation; generate again."; return }
            await publish(state, from: editor)
            let actual = await editor.current.token
            guard !Task.isCancelled, !closing, version == expected, actual == expected, let current = job else { return }
            runVersion = expected
            let runner = runner(current)
            let plan = runner.plan().outputs.prefix(current.groups.first?.outputs.count ?? 0)
            let targets = plan.filter { (indices?.contains($0.index) ?? $0.enabled) && Self.isSupported($0) }
            guard !targets.isEmpty else { running = false; return }
            if chosenFolder == nil, targets.contains(where: Self.needsFolder) {
                running = false; pendingRun = targets.map(\.index); askingFolder = true; return
            }
            // A resolved OutJob folder the app may not write (no sandbox grant yet): ask once, then run into that same folder.
            let destinations = Array(Set(targets.flatMap { folders($0) })).sorted { $0.path < $1.path }
            let denied = deniedFolders
            let blocked = await Task.detached(priority: .userInitiated) {
                destinations.first { denied.contains($0) || !Self.writable($0) }
            }.value
            guard !Task.isCancelled, !closing else { running = false; return }
            if let blocked {
                error = "Swiftium needs write access to \(folderText(blocked)): choose that folder or one containing it."
                running = false; pendingRun = targets.map(\.index); accessFolder = blocked; askingFolder = true; return
            }
            for output in targets { runs[output.index] = .queued; notices[output.index] = nil }
            let chosen = chosenFolder
            run: for output in targets {
                guard !Task.isCancelled else { break }
                let events = runner.run(outputs: [output.index], destination: Self.needsFolder(output) ? chosen : nil, cacheURL: cacheURL)
                for await event in events {
                    guard let index = event.output else {
                        // The run itself failed (no output named): it stops here and says why.
                        if event.phase == .failed { runError = Self.readable(event.error ?? "Generation failed"); break run }
                        continue
                    }
                    if !event.notices.isEmpty { notices[index] = event.notices }
                    switch event.phase {
                    case .started: runs[index] = .running
                    case .written: runs[index] = .written
                    case .failed, .skipped:
                        let message = Self.readable(event.error ?? "Failed")
                        if Self.isPermissionDenial(message), let folder = event.accessFolder {
                            deniedFolders.insert(folder)
                            runs[index] = .failed("No write access to \(folderText(folder)). Generate again to grant access.")
                        } else { runs[index] = .failed(message) }
                    case .cancelled: runs[index] = .cancelled
                    case .finished: break
                    }
                }
            }
            let unfinished: RunState = runError.map { _ in .failed("Not generated: the run failed") } ?? .cancelled
            for (index, state) in runs where [.queued, .running].contains(state) { runs[index] = unfinished }
            runs = runs.filter { $0.value != .written }
            running = false
            refreshStatus()
        }
    }

    public nonisolated static func isPermissionDenial(_ message: String) -> Bool {
        ["permission", "not permitted", "Code=513", "Code=257"].contains { message.localizedCaseInsensitiveContains($0) }
    }
    /// Whether the app may write into `folder`: the folder, or its nearest existing ancestor (the run creates the rest).
    public nonisolated static func writable(_ folder: URL) -> Bool {
        var url = folder.standardizedFileURL
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url = url.deletingLastPathComponent() }
        // access(2)-based permission hints can reject sandbox grants; test the operation the runner needs.
        let probe = url.appending(path: ".swiftium-write-check-" + UUID().uuidString, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try FileManager.default.removeItem(at: probe)
            return true
        } catch { return false }
    }
    public func cancelRun() { runTask?.cancel() }
    public func clearRunError() { runError = nil }
    /// `refused(reason: "…")` / `invalidArgument("…")` as its message alone.
    public static func readable(_ error: String) -> String {
        readableError(error)
    }
    /// A folder was chosen (or the prompt dismissed): the waiting run starts.
    public func resumePending() {
        guard let pending = pendingRun else { return }
        pendingRun = nil
        if chosenFolder != nil || accessFolder == nil { generate(pending) }
    }

    // MARK: Preview

    /// One PCB layer drawn alone by the PCB renderer Net Probe tiles use, framed on its own artwork; nil without artwork.
    /// `PCBViewState.multiLayer` draws the drilled objects (the drill files' content).
    public func layerImage(_ layer: PcbLayer, board pcb: URL, width: Int, height: Int) async -> CGImage? {
        let palette = DisplaySettings.palette
        guard let (key, scene) = try? await project.pcbScene(at: pcb.path) else { return nil }
        if frames[pcb.path]?.key != key, let outline = try? await project.input3D(at: pcb.path).input.parameters.outline, outline.count > 2 {
            var b = SceneBounds.empty
            for v in outline { b.include(.init(x: Double(v.x), y: Double(v.y))) }
            frames[pcb.path] = (key, b)
        }
        let frame = frames[pcb.path].flatMap { $0.key == key ? $0.bounds : nil }
        guard let draw = Self.layerRenderer else { return nil }
        return await Task.detached(priority: .userInitiated) {
            let objects = scene.objects.filter { $0.layer.pcb == layer || (layer == PCBViewState.multiLayer && !$0.holes.isEmpty) }
            // Framed on the board outline (the scene's extent includes far-off drawings and layer captions), else on the
            // layer's own artwork when it lies outside the board.
            var b = SceneBounds.empty
            for object in objects { for p in object.geometry.boundsCorners { b.include(p) } }
            guard !b.isEmpty else { return nil }
            if let frame, frame.minX < b.maxX, b.minX < frame.maxX, frame.minY < b.maxY, b.minY < frame.maxY { b = frame }
            let view = PCBViewState(center: .init(x: (b.minX + b.maxX) / 2, y: (b.minY + b.maxY) / 2),
                                    ticksPerPixel: max((b.maxX - b.minX) * 1.08 / Double(width), (b.maxY - b.minY) * 1.08 / Double(height), 1))
            return draw(PCBScene(objects: objects, layers: [layer], bounds: b, document: scene.document), view, width, height, palette)
        }.value
    }
    /// Board outline extents by PCB path, for preview framing, tagged with the scene key (document version included) they
    /// were read for, so an edited outline reframes.
    @ObservationIgnored private var frames: [String: (key: String, bounds: SceneBounds)] = [:]

    /// The layers a Gerber or drill output plots, per board, from the PCB's layer catalogue and the output's selection (or its
    /// category defaults); a nil layer is the board's drill holes.
    public func previewLayers(_ output: Output) async throws -> [PreviewLayer] {
        let boards = try await project.gerberLayerCatalogue(sources: output.sources.map(\.path))
        let settings = output.settings, gerber = Self.kind(output) == .gerber
        return try boards.enumerated().flatMap { k, board in
            let url = try OutputGenerationSettings.path(board.board, relativeTo: project.url)
            let prefix = boards.count > 1 ? "B\(k + 1) " : ""
            let chosen = settings.gerberLayers.map { $0.first { $0.board == board.board }?.layers ?? [] }
            let layers = gerber ? board.layers.filter { chosen?.contains($0.id) ?? settings.gerberDefaultIncludes($0) } : []
            let drill = !gerber || settings.includeDrill ? [PreviewLayer(board: url, layer: nil, name: prefix + "Drill")] : []
            return layers.map { layer in
                let number = layer.number.map { (layer.group == .copper ? "L" : "M") + "\($0) " } ?? ""
                return PreviewLayer(board: url, layer: layer.id, name: prefix + number + layer.name)
            } + drill
        }
    }
    public struct PreviewLayer: Hashable {
        public let board: URL
        public let layer: GerberLayerID?
        public let name: String
        public var pcbLayer: PcbLayer? {
            switch layer { case nil: PCBViewState.multiLayer; case let .pcb(raw)?: PcbLayer(raw); case .profile?: nil }
        }
    }

    /// The first rows of a generated table: a workbook's sheet, CSV cells, or one cell per text line.
    public nonisolated static func rows(_ data: Data, name: String, limit: Int = 12) -> [[String]] {
        let ext = URL(filePath: name).pathExtension.lowercased()
        if ext == "xlsx" { return (try? ProjectBOM.workbookPreview(data, limit: limit)) ?? [] }
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).prefix(limit)
        return ext == "csv" ? lines.map { csvCells(String($0)) } : lines.map { [String($0)] }
    }
    public nonisolated static func csvCells(_ line: String) -> [String] {
        var cells: [String] = [], cell = "", quoted = false
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\"" {
                if quoted, i + 1 < chars.count, chars[i + 1] == "\"" { cell.append(c); i += 1 } else { quoted.toggle() }
            } else if c == ",", !quoted { cells.append(cell); cell = "" }
            else { cell.append(c) }
            i += 1
        }
        return cells + [cell]
    }

    // MARK: Output folders

    /// The names an output writes into each of its folders (the runner's naming functions; fabrication outputs write a folder
    /// per board). Altium-only outputs write nothing here.
    public static func expectedFiles(_ output: Output, projectName: String, sheets: [URL] = []) -> [String] {
        let stem = OutputJobRun.stem(output, kind(output) ?? .bom, project: projectName, sheets: sheets)
        let boards = 1...max(1, output.sources.count)
        switch kind(output) {
        case .bom?: return [stem + (output.settings.bomFormat == .xlsx ? ".xlsx" : ".csv")]
        case .wirelist?: return [stem + (output.settings.netlist == .json ? ".json" : ".NET")]
        case .schematicPDF?:
            guard output.settings.separateSheets else { return [stem + ".pdf"] }
            return output.sources.count > 2 ? ["\(stem)-1.pdf … \(stem)-\(output.sources.count).pdf"] : boards.map { "\(stem)-\($0).pdf" }
        case .assemblyDrawing?, .fabricationDrawing?: return OutputJobRun.drawingNames(stem, count: output.sources.count)
        case .step?: return OutputJobRun.stepNames(output)
        case .pickPlace?: return output.sources.isEmpty ? ["\(stem)-1.csv"] : output.sources.indices.map { OutputJobRun.pickPlaceName(output, output.sources[$0], $0) }
        case .gerber?, .drill?: return boards.map { "\(stem)-\($0)/" }
        case nil: return []
        }
    }

    /// A Files medium as the folder tree shows it: Altium's three parts (base, media expression, outputer folder), and the
    /// folder they resolve to now (CurrentDate, project parameters; per-output tokens stay as written).
    public struct FilesMedium: Identifiable {
        public let index: Int
        public let name: String
        public let base, media, outputer: String
        public let resolved: String
        public var id: Int { index }
        public var expression: String { [base.isEmpty ? "Project Outputs for …" : base, media, outputer].filter { !$0.isEmpty }.joined(separator: " ▸ ") }
    }
    public var filesMedia: [FilesMedium] {
        guard let job, let group else { return [] }
        let generated = job.sections.first { $0.name.caseInsensitiveCompare("GeneratedFilesSettings") == .orderedSame }
        let published = job.sections.first { $0.name.caseInsensitiveCompare("PublishSettings") == .orderedSame }
        func setting(_ key: String) -> String? { generated?.value(key) ?? published?.value(key) }
        return group.media.filter { $0.type == "GeneratedFiles" }.map { m in
            let n = m.index
            let media = setting("OutputPathMedia\(n)") == "[Media Name]" ? "[Media Name]" : setting("OutputPathMediaValue\(n)").flatMap { $0.isEmpty ? nil : $0 } ?? setting("OutputPathMedia\(n)") ?? ""
            let outputer = setting("OutputPathOutputer\(n)") == "[Output Custom]" ? setting("OutputPathOutputerValue\(n)") ?? "" : setting("OutputPathOutputer\(n)") ?? ""
            let base = setting("OutputBasePath\(n)") ?? setting("RelativeOutputPath\(n)") ?? ""
            let parts = [base.isEmpty ? "Project Outputs for " + project.url.deletingPathExtension().lastPathComponent : base, media, outputer].map { part in
                OutputJobPlan.folderPart(part, project: project, variant: variant, medium: m.name) ?? part
            }
            return FilesMedium(index: n, name: m.name, base: base, media: media, outputer: outputer, resolved: parts.filter { !$0.isEmpty }.joined(separator: " ▸ "))
        }
    }

    /// One line of the folder tree: a folder (named after its Files media at the leaf) or an output's expected file.
    public struct FolderRow: Identifiable {
        public let id: String
        public let depth: Int
        public let name: String
        public var media: String?
        public var output: Output?
    }
    /// How a run writes everything, relative to the project folder: each folder once, its outputs' expected files below it.
    /// Outputs without a Files medium go to the chosen folder; unresolved folders are listed apart with their expression.
    public var folderTree: (rows: [FolderRow], unresolved: [(output: Output, reason: String)]) {
        guard let group else { return ([], []) }
        var entries: [(folder: URL, medium: String, output: Output)] = [], unresolved: [(Output, String)] = []
        let root = project.url.deletingLastPathComponent().standardizedFileURL
        for output in outputs where Self.kind(output) != nil {
            let media = group.media.filter { m in output.settings.folder.isEmpty && m.type == "GeneratedFiles" && group.outputs.first { $0.index == output.index }?.media.contains(m.index) == true }
            for (k, folder) in output.folders.enumerated() {
                let medium = media.indices.contains(k) ? media[k].name : output.settings.folder.isEmpty ? "" : "Output override"
                switch folder {
                case let .resolved(url): entries.append((url, medium, output))
                case let .needsFolder(expression):
                    if let chosen = chosenFolder { entries.append((chosen, "Chosen folder", output)) }
                    else { unresolved.append((output, expression)) }
                }
            }
        }
        var rows: [FolderRow] = [], emitted = Set<String>()
        let folders = Dictionary(grouping: entries) { $0.folder.standardizedFileURL.path }
        for path in folders.keys.sorted() {
            let url = URL(filePath: path)
            let relative = url.path.hasPrefix(root.path + "/") ? String(url.path.dropFirst(root.path.count + 1)) : nil
            let components = relative.map { $0.split(separator: "/").map(String.init) } ?? [url.path]
            for i in components.indices {
                let key = components[...i].joined(separator: "/")
                guard emitted.insert(key).inserted else { continue }
                let media = i == components.count - 1 ? Set(folders[path]!.map(\.medium)).filter { !$0.isEmpty }.sorted().joined(separator: ", ") : ""
                rows.append(.init(id: "d:" + key, depth: i + 1, name: components[i], media: media.isEmpty ? nil : media))
            }
            var seen = Set<Int>()
            for entry in folders[path]!.sorted(by: { $0.output.index < $1.output.index }) where seen.insert(entry.output.index).inserted {
                for file in Self.expectedFiles(entry.output, projectName: project.url.deletingPathExtension().lastPathComponent, sheets: project.sheets) {
                    rows.append(.init(id: "f:\(path)/\(entry.output.index)/\(file)", depth: components.count + 1, name: file, output: entry.output))
                }
            }
        }
        return (rows, unresolved)
    }
}

extension BoardViewModel {
    private static let outputFolderKey = "outputFolderBookmarks"
    /// Write grants for OutJob folders, by project path (each a bookmark list).
    private static let outputAccessKey = "outputAccessBookmarks"
    /// The project's output folder chosen in the importer: leased writable for the project, remembered by project path. When
    /// the run asked for access to an OutJob folder (`accessFolder`), the choice is that grant instead: it must contain the
    /// folder, which stays the destination.
    public func chooseOutputFolder(_ folder: URL, for job: OutputsModel) {
        guard let opened = projects.first(where: { $0.url == job.tab.project }) else { return }
        if let needed = job.accessFolder {
            let root = folder.resolvingSymlinksInPath().standardizedFileURL.path
            let target = needed.resolvingSymlinksInPath().standardizedFileURL.path
            guard target == root || target.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
                job.accessFolder = nil; job.pendingRun = nil
                job.error = "Choose \(job.folderText(needed)) or a folder containing it to generate there."
                return
            }
            if startAccess(folder) { projectScopes.hold(folder, for: opened.session.owner, writable: true) }
            if let data = try? SecurityScopedAccess.platform.bookmark(folder, writable: true) {
                var grants = EditorSettings.store.dictionary(forKey: Self.outputAccessKey) ?? [:]
                grants[opened.url.path] = ((grants[opened.url.path] as? [Data]) ?? []) + [data]
                EditorSettings.store.set(grants, forKey: Self.outputAccessKey)
            }
            job.deniedFolders = job.deniedFolders.filter {
                let path = $0.resolvingSymlinksInPath().standardizedFileURL.path
                return path != root && !path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
            }
            job.accessFolder = nil
            guard OutputsModel.writable(needed) else {
                job.pendingRun = nil
                job.error = "The selected folder still cannot be written: \(needed.path). Check its permissions or choose another destination in Settings."
                return
            }
            job.resumePending()
            return
        }
        if startAccess(folder) { projectScopes.hold(folder, for: opened.session.owner, writable: true) }
        if let data = try? SecurityScopedAccess.platform.bookmark(folder, writable: true) {
            var bookmarks = EditorSettings.store.dictionary(forKey: Self.outputFolderKey) ?? [:]
            bookmarks[opened.url.path] = data
            EditorSettings.store.set(bookmarks, forKey: Self.outputFolderKey)
        }
        for model in outputs.values where model.tab.project == opened.url { model.chosenFolder = folder }
        job.resumePending()
    }

    /// The remembered output folder of a project, its access started and leased; nil without one.
    public func restoreOutputFolder(for project: ProjectSession) -> URL? {
        for grant in startSavedGrants(Self.outputAccessKey, for: project.url.path, start: startAccess) where grant.started {
            projectScopes.hold(grant.url, for: project.owner, writable: true)
        }
        guard let folder = startSavedGrants(Self.outputFolderKey, for: project.url.path, start: startAccess).first else { return nil }
        if folder.started { projectScopes.hold(folder.url, for: project.owner, writable: true) }
        return folder.url
    }
}

/// Resolves and starts the writable grants saved in `key` for `path` (one bookmark or a list); a stale bookmark is renewed
/// in place while its access is started.
@MainActor private func startSavedGrants(_ key: String, for path: String, start: (URL) -> Bool) -> [(url: URL, started: Bool)] {
    var all = EditorSettings.store.dictionary(forKey: key) ?? [:]
    let single = all[path] as? Data
    var saved = single.map { [$0] } ?? all[path] as? [Data] ?? []
    var result: [(url: URL, started: Bool)] = [], renewed = false
    for (index, data) in saved.enumerated() {
        guard case let (url, stale)? = try? SecurityScopedAccess.platform.resolve(data) else { continue }
        let started = start(url)
        if stale, let fresh = try? SecurityScopedAccess.platform.bookmark(url, writable: true) { saved[index] = fresh; renewed = true }
        result.append((url, started))
    }
    if renewed { all[path] = single == nil ? saved as Any : saved[0]; EditorSettings.store.set(all, forKey: key) }
    return result
}
