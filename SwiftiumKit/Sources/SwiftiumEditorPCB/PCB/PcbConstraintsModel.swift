import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

/// The constraint editing of one binary PcbDoc in a window (owner decision 2026-10-27): its PCB, Layer Stack and Constraint
/// Manager tabs share the store's one `PcbEditingSession` of the file. View state only: the tabs read the published versions
/// (stack, rules, Swiftium's impedance estimates); every edit, undo, redo and save goes through the editor, one at a time.
@MainActor @Observable public final class PcbConstraintsModel {
    public let path: String
    /// nil while loading.
    public private(set) var stackup: Result<StackupContent, Error>?
    public private(set) var constraints: Result<ConstraintsContent, Error>?
    /// Swiftium's estimate per saved profile solution of the shown version, beside Altium's stored result.
    public private(set) var estimates: [PcbImpedanceEstimate] = []
    /// Tracks per layer ID of the shown version (the Layers detail strip), counted off the main actor; nil until the first count.
    public private(set) var trackCounts: [UInt32: Int]?
    /// The saved differential pairs routed on each layer of the shown version (the Impedances strip); nil until counted.
    public private(set) var pairRouting: PcbStackFacts.PairRouting?
    /// The shown version's via types (the Drills page); nil until grouped.
    public private(set) var viaGroups: [ViaGroup]?
    /// The Drills page's selected via type (`ViaGroup.id`); nil: the first. View state the selection bar and its Show read.
    public var selectedVia: String?
    /// The Layer Stack's selected layer (Layers, Impedances rows, the cut-away) by saved identity, per board: carried to every
    /// published version (an add, delete, undo, redo, another window's edit, whichever tab shows), so it never names another
    /// layer by a moved row id; a layer that goes leaves its nearest surviving copper neighbour selected.
    public private(set) var stackSelection: StackupLayerFacts.Selection?
    /// The selected row in the shown version.
    public var selectedLayer: PcbLayerStack.Layer.ID? { (try? stackup?.get()).flatMap { StackupLayerFacts(stack: $0.stack).row(of: stackSelection) } }
    public func selectLayer(_ id: PcbLayerStack.Layer.ID?) {
        stackSelection = (try? stackup?.get()).flatMap { StackupLayerFacts(stack: $0.stack).selection(of: id) }
    }

    /// Add Layer Above / Below (Layers cluster): the sheet's request; Delete Layer: the confirmation's.
    public struct AddLayerRequest: Identifiable {
        public let id = UUID(); public let layer: PcbLayerStack.Layer; public let below: Bool; public let title: String; public let signal: Bool, plane: Bool
        public init(layer: PcbLayerStack.Layer, below: Bool, title: String, signal: Bool, plane: Bool) {
            self.layer = layer; self.below = below; self.title = title; self.signal = signal; self.plane = plane
        }
    }
    /// The layer by saved identity: confirmed later, against whatever version is shown then.
    public struct DeleteLayerRequest: Identifiable {
        public let id = UUID(); public let layer: StackupLayerFacts.Identity; public let message: String
        public init(layer: StackupLayerFacts.Identity, message: String) { self.layer = layer; self.message = message }
    }
    public var addRequest: AddLayerRequest?
    public var deleteRequest: DeleteLayerRequest?
    /// Add Profile's sheet or Remove Profile's confirmation (`StackupProfiles.swift`).
    public var profileRequest: StackupProfileRequest?
    /// A layer add or delete in progress (the writer's checks scan the board's records): its text for the page's progress.
    public private(set) var layerWork: String?
    /// Cancel and swipe-to-dismiss of the Add Layer sheet are refused while an add runs (the sheet's own, or any work on the board).
    public func canCancelAddLayer(adding: Bool) -> Bool { !adding && layerWork == nil }

    /// Adds a copper layer (PE6) above `layer` or (`below`) under it as one "Add Layer" transaction; the new layer's GUID once
    /// it is shown, nil when refused (the writer's reason in `error`).
    public func addLayer(_ layer: PcbLayerStack.Layer, below: Bool, plane: Bool, name: String?) async -> String? {
        guard let ref = PcbConstraintEdit.LayerRef(layer) else { error = "This layer has no saved identity to edit."; return nil }
        let before = Set((try? stackup?.get())?.stack.layers.compactMap(\.guid) ?? [])
        layerWork = "Adding the layer…"; defer { layerWork = nil }
        guard await apply([.addLayer(of: ref, below: below, plane: plane, name: name)], label: "Add Layer") else { return nil }
        return (try? stackup?.get())?.stack.layers.first { $0.kind.isCopper && $0.guid.map { !before.contains($0) } == true }?.guid
    }
    /// The confirmation's Delete Layer: the requested layer as it is in the shown version (another edit may have moved or removed
    /// it); the selection then falls to its surviving neighbour with the new version (`stackSelection`).
    public func confirmDelete(_ request: DeleteLayerRequest) async -> Bool {
        guard let layer = (try? stackup?.get())?.stack.layers.first(where: request.layer.matches) else { error = "The layer is no longer in the stack."; return false }
        return await deleteLayer(layer)
    }

    /// Deletes a copper layer and the dielectric below it as one "Delete Layer" transaction; false when refused (the writer
    /// names what uses the layer, in `error`).
    public func deleteLayer(_ layer: PcbLayerStack.Layer) async -> Bool {
        guard let ref = PcbConstraintEdit.LayerRef(layer) else { error = "This layer has no saved identity to edit."; return false }
        layerWork = "Checking what uses \(layer.name)…"; defer { layerWork = nil }
        return await apply([.removeLayer(ref)], label: "Delete Layer")
    }

    /// Move Up / Move Down as one "Move Layer Up" / "Move Layer Down" transaction; the selection stays on the
    /// layer (it is kept by GUID). False when refused (the reason in `error`).
    public func moveLayer(_ layer: PcbLayerStack.Layer, up: Bool) async -> Bool {
        guard let ref = PcbConstraintEdit.LayerRef(layer) else { error = "This layer has no saved identity to edit."; return false }
        // B1799: the writer's stack edit takes a few hundred ms (Board6 decoded, edited and checked); the swapped order shows at
        // once, on every version shown until the edit lands (a fast second move too); a refused move drops out.
        let move = StackupLayerFacts.Move(layer: .init(layer), up: up)
        movesInFlight.append(move); showStack()
        let applied = await apply([.moveLayer(ref, up: up)], label: up ? "Move Layer Up" : "Move Layer Down")
        movesInFlight.removeAll { $0.id == move.id }; showStack()
        return applied
    }
    /// The moves sent and not returned yet, and the current version's stack they are shown on (`StackupLayerFacts.pending`).
    @ObservationIgnored private var movesInFlight: [StackupLayerFacts.Move] = []
    @ObservationIgnored private var versionStack: StackupContent?
    private func showStack() {
        guard var content = versionStack else { return }
        content.stack = StackupLayerFacts.pending(content.stack, &movesInFlight)
        stackup = .success(content)
    }

    /// A requested via type (`-stackupVia`) waiting for the types to be grouped.
    @ObservationIgnored private var pendingVia: String?

    /// Selects the first via type of that kind ("Blind") or span ("L1 – L2"): now when the types are grouped, else when they are.
    public func requestVia(_ name: String) { pendingVia = name; applyPendingVia() }
    private func applyPendingVia() {
        guard let name = pendingVia, let groups = viaGroups, case .success(let content)? = stackup else { return }
        pendingVia = nil
        selectedVia = DrillTable(stack: content.stack, groups: groups, rules: [], unit: .mil).row(matching: name)?.id
    }
    public private(set) var dirty = false
    public private(set) var canUndo = false
    public private(set) var canRedo = false
    /// Why the writer refuses the board's layer stack (a rigid-flex stack, no V9 rows, every row refused): the Layer Stack tab
    /// is then read-only.
    public private(set) var stackRefusal: String?
    /// Why the writer refuses single stack rows (a paste layer the stack XML omits), by `ID` GUID: those rows are read-only.
    public private(set) var layerRefusals: [String: String] = [:]
    /// The last refusal or failure, for the window's banner and the rule dialog.
    /// A success the user should know about (Add Layer across an impedance line); shown by the Layer Stack view, not the banner.
    public var notice: String?
    public var error: String? { didSet { if error != nil { errorRaises &+= 1 } } }
    /// Bumped on each non-nil `error` (the status bar's clear timer, `BoardViewModel.canvasErrorRaises`).
    public private(set) var errorRaises = 0
    /// A window or project close collects its decisions: edits are refused until it ends or stops.
    public var closing: Bool {
        get { edits.closed }
        set {
            let stopped = edits.closed && !newValue
            edits.closed = newValue
            if newValue { stopRepour() } else if stopped { Task { await rescheduleRepour() } }
        }
    }
    /// A Constraint Manager tab shows the board: its direct-scope view is built for each version only then.
    public var showsRules = false { didSet { if showsRules, !oldValue { Task { await refresh() } } } }
    /// The rule the Constraint Manager has selected: its row edits are probed on each version (`refuses`).
    public var probedRule: PcbRules.Rule.ID? { didSet { if probedRule != oldValue { Task { await probeRule() } } } }
    /// The row edits (`EditorCommand.ruleCommands` IDs) the writer refuses for `probedRule` on one version.
    public private(set) var ruleRefusals: (rule: PcbRules.Rule.ID, version: VersionToken, refused: Set<String>)?
    @ObservationIgnored public private(set) var editor: PcbEditingSession?
    /// The shown board's text context (board name, project parameters), so Test checks the copper text the viewer draws.
    @ObservationIgnored public var textContext: () -> PCBTextContext = { .init() }
    @ObservationIgnored public private(set) var board: Board?
    @ObservationIgnored private var version: VersionToken?
    @ObservationIgnored private var shownWriterFailure: String?
    @ObservationIgnored private var follow: Task<Void, Never>?
    /// `start`'s open of the shared board editor (`opened()` waits for it).
    @ObservationIgnored private var opening: Task<PcbEditingSession, Error>?
    /// Every edit, undo, redo and save in arrival order (`run`); `closed` is `closing`.
    @ObservationIgnored private let edits = EditQueue()
    /// The content build of the current version: an edit returns once it is shown.
    @ObservationIgnored private var building: Task<Void, Never>?
    private static let closingMessage = "The board is closing; edits are no longer accepted."
    /// Tests: runs as each queued edit's task starts, before it waits for the earlier ones.
    public var beforeEdit: (() async -> Void)? { get { edits.beforeEach } set { edits.beforeEach = newValue } }

    /// DF-134: where an open or save refused by an interrupted save asks its choice (the window's prompt).
    @ObservationIgnored public var interruptedSave: InterruptedSavePrompt?

    public init(path: String) { self.path = path }

    /// Opens the shared editor and follows its versions (edits, undo, saves, from any tab, window or the CLI).
    public func start(_ project: ProjectSession) {
        let opening = Task { [path] in try await project.pcbEditor(at: path) }
        self.opening = opening; declinedRepours = []; engineRefusals = []
        follow = Task { [weak self] in
            do {
                let editor = try await opening.value
                let updates = await editor.publications()
                // Weak between versions: the model holds this task, so a strong self would keep both alive.
                guard self != nil else { return }
                self?.editor = editor
                await self?.install(await editor.state(), probe: true)
                for await state in updates {
                    guard let self, !Task.isCancelled else { return }
                    await install(state)
                }
            } catch is CancellationError {
            } catch {
                self?.versionStack = nil; self?.stackup = .failure(error); self?.constraints = .failure(error)
                self?.interruptedSave?.offer(error) { [weak self] in self?.start(project) }
            }
        }
    }

    public func cancel() { follow?.cancel(); opening?.cancel(); stopRepour(); warmTask?.cancel(); edits.close() }

    private func install(_ state: PcbEditingState, probe: Bool = false) async {
        // `PerfPhase` marks (Debug only; the last duration per name, the follow loop's installs included): `PcbRepourViewerPatchWorkTests`.
        let whole = PerfPhase.begin("repour.install"); defer { whole.end() }
        dirty = state.dirty; canUndo = state.undoCount > 0; canRedo = state.redoCount > 0
        // The background writer's refusal of this version (plan D7), once per failure, on the tab's error banner (`canvasError`).
        if let failure = state.writerFailure, failure != shownWriterFailure { error = Self.readable(failure) }
        shownWriterFailure = state.writerFailure
        if state.version != version {
            let previous = board
            version = state.version; board = state.board
            warmPourEngine(state, after: shown); shown = state
            scheduleRepour(state, since: previous)
            if probe, let editor { (stackRefusal, layerRefusals) = await Self.stackRefusal(editor, state) }
            Task { [weak self, board = state.board, counted = state.version] in
                let (counts, pairs, vias) = await Task.detached(priority: .utility) {
                    let a = PerfPhase.begin("repour.install.trackCounts"), counts = PcbStackFacts.trackCounts(board); a.end()
                    let b = PerfPhase.begin("repour.install.pairRouting"), pairs = PcbStackFacts.pairRouting(board); b.end()
                    let c = PerfPhase.begin("repour.install.viaGroups"), vias = ViaGroup.groups(board); c.end()
                    return (counts, pairs, vias)
                }.value
                if self?.version == counted { self?.trackCounts = counts; self?.pairRouting = pairs; self?.viaGroups = vias; self?.applyPendingVia() }
            }
            building = Task { await refresh(); Task { await probeRule() } }
        }
        let waiting = PerfPhase.begin("repour.install.building")
        await building?.value
        waiting.end()
    }

    /// The tabs' content of the current version, built off the main actor; an older build never replaces a newer one.
    private func refresh() async {
        guard let board, let version, let editor else { return }
        let rules = showsRules
        let (stack, view) = await Task.detached(priority: .userInitiated) { () -> (StackupContent, ConstraintsContent?) in
            // The impedance profiles' stack XML decodes on first access, here.
            let stack = board.layerStack
            _ = stack.impedanceProfiles
            let all = board.rules.rules
            let content = StackupContent(stack: stack, profileRules: all.filter { $0.impedanceProfileID != nil },
                                         drillRules: all.filter { ["PlaneClearance", "BackDrilling"].contains($0.kind) })
            guard rules else { return (content, nil) }
            let view = PcbConstraintView(rules: board.rules, classes: board.classes, stack: stack, nets: board.nets.ids.compactMap { board.nets[$0]?.name })
            return (content, ConstraintsContent(view: view, profiles: stack.impedanceProfiles.map { [$0.name, $0.displayName].compactMap { $0 } },
                                                classCount: board.classes.netClasses.count { !$0.builtIn }, pairCount: board.classes.differentialPairs.count))
        }.value
        let estimates = stack.stack.impedanceProfiles.isEmpty ? [] : (try? await editor.impedanceEstimates()) ?? []
        guard self.version == version else { return }
        versionStack = stack; showStack(); self.estimates = estimates
        stackSelection = StackupLayerFacts(stack: stack.stack).carried(stackSelection)
        applyPendingVia()
        if let view { constraints = .success(view) }
    }

    /// The writer's answer to an unchanged name on each identified row: a board-level refusal refuses every row and locks the
    /// tab; otherwise only the refused rows are read-only.
    private static func stackRefusal(_ editor: PcbEditingSession, _ state: PcbEditingState) async -> (String?, [String: String]) {
        let layers = state.board.layerStack.layers
        guard !layers.isEmpty else { return ("The board saves no layer stack.", [:]) }
        let identified = layers.compactMap(PcbConstraintEdit.LayerRef.init)
        guard !identified.isEmpty else { return ("The layer stack rows have no saved IDs; they are not editable.", [:]) }
        let refusals = await editor.layerRefusals().mapValues(readable)
        if identified.allSatisfy({ refusals[$0.guid] != nil }) { return (refusals[identified[0].guid], [:]) }
        return (nil, refusals)
    }

    // MARK: Edits

    /// One transaction of `edits`, on the editor's current version: a refusal (the writer's reason, from the apply's own check) applies
    /// nothing and is shown. False when refused or failed, so the field shows the saved value again. Either way it returns
    /// once the editor's current version is shown.
    @discardableResult public func apply(_ edits: [PcbConstraintEdit], label: String) async -> Bool {
        await run { editor in
            let base = await editor.current.token, commands = [PcbEdit.constraints(edits)]
            _ = try await editor.apply(commands, base: base, label: label)
        }
    }
    /// Undo and Redo check the history on the queue, so one sent while an edit runs (a Delete, a Paste) undoes or redoes it.
    public func undo() async { await run { if await $0.state().undoCount > 0 { _ = try await $0.undo() } } }
    /// Undoes only if the editor's current version is still `version`, checked on the edit queue so no queued edit slips in
    /// between. True when it undid.
    public func undo(ifCurrent version: VersionToken) async -> Bool {
        var undone = false
        await run { editor in
            guard await editor.current.token == version else { return }
            _ = try await editor.undo(); undone = true
        }
        return undone
    }
    public func redo() async { await run { if await $0.state().redoCount > 0 { _ = try await $0.redo() } } }
    /// Saves after the automatic repour lands (`settleRepour`, at most 2 s; past that the board saves unpoured and the repour starts
    /// again after the save). A save clears the declined pours (a component move's blocker goes with it).
    @discardableResult public func save() async -> Bool {
        let cancelled = await settleRepour()
        let saved = await run { [self] editor in try await editor.save(); declinedRepours = engineRefusals }
        if cancelled { await rescheduleRepour() }
        return saved
    }
    /// Lands every queued edit (a close collects its decisions after them).
    public func drain() async { await edits.drain() }

    /// Runs `work` after the queued ones, unless a close has begun: an edit queued before the close lands (`drain`, B39).
    @discardableResult func run(_ work: @escaping @MainActor (PcbEditingSession) async throws -> Void) async -> Bool {
        guard let editor else { error = "The board is still loading."; return false }
        var applied = false
        let wait = PerfPhase.begin("repour.run.queueWait")
        let task = edits.enqueue { [self] in
            wait.end()
            // `cancel()` cancels the last queued edit: it lands nothing.
            guard !Task.isCancelled else { error = Self.closingMessage; return }
            let working = PerfPhase.begin("repour.run.work")
            do { try await work(editor); error = nil; applied = true }
            catch CommandError.staleVersion { self.error = Self.staleBase }
            catch { self.error = Self.readable(String(describing: error)); interruptedSave?.offer(error) }
            working.end()
            let after = PerfPhase.begin("repour.run.after")
            await install(await editor.state())
            after.end()
        }
        guard let task else { error = Self.closingMessage; return false }
        await task.value
        return applied
    }

    /// The former `capability` text for an edit on a base that is no longer current.
    public static let staleBase = "The document changed; reload the draft"

    /// `refused(reason: "…")` as its message alone.
    public static func readable(_ error: String) -> String {
        readableError(error)
    }

    // MARK: Rules

    /// How many rules of `kind` the shown version has (priorities run 1 to this).
    public func count(_ kind: String) -> Int { board?.rules.rules.count { $0.kind == kind } ?? 0 }
    public func canMove(_ rule: PcbRules.Rule, by delta: Int) -> Bool { rule.priority.map { (1...count(rule.kind)).contains($0 + delta) } ?? false }
    /// Priority `delta` steps up (negative) or down among its kind.
    public func move(_ rule: PcbRules.Rule, by delta: Int) async {
        guard let priority = rule.priority else { return }
        await apply([.rulePriority(.init(rule), to: priority + delta)], label: delta < 0 ? "Move Rule Up" : "Move Rule Down")
    }
    /// A copy named `<name>_<n>` (the first free, ignoring case); its ID in the version shown when applied.
    public func duplicate(_ rule: PcbRules.Rule) async -> PcbRules.Rule.ID? {
        guard let name = copyName(rule), await apply([.ruleDuplicate(from: .init(rule), name: name)], label: "Duplicate Rule") else { return nil }
        return board?.rules.rules.first { $0.name == name }?.id
    }
    /// A new rule of `kind` from Altium's default record (`PcbNewRule`), named as Altium names it, scope as Altium's default,
    /// at the lowest priority of its kind; one undo step. Its ID in the version shown when applied.
    public func create(_ kind: String) async -> PcbRules.Rule.ID? {
        guard let rules = board?.rules.rules else { return nil }
        let name = PcbNewRule.name(kind, taken: rules.map(\.name))
        guard let text = PcbNewRule.record(kind, name: name) else { return nil }
        // The import appends the record (index = record count) at priority 1; the move puts it after the kind's rules.
        let count = count(kind), added = PcbConstraintEdit.RuleRef(index: (rules.map(\.index).max() ?? -1) + 1, kind: kind, name: name)
        let edits: [PcbConstraintEdit] = [.ruleImport(records: [text], removing: [])] + (count > 0 ? [.rulePriority(added, to: count + 1)] : [])
        guard await apply(edits, label: "New Rule") else { return nil }
        return board?.rules.rules.first { $0.name == name }?.id
    }
    private func copyName(_ rule: PcbRules.Rule) -> String? {
        guard let rules = board?.rules.rules else { return nil }
        let taken = Set(rules.map { $0.name.lowercased() }), base = rule.name.isEmpty ? rule.kind : rule.name
        return (1...).lazy.map { "\(base)_\($0)" }.first { !taken.contains($0.lowercased()) }!
    }
    public func delete(_ rule: PcbRules.Rule) async -> Bool { await apply([.ruleDelete(.init(rule))], label: "Delete Rule") }

    /// Whether the writer refused `command` (a `EditorCommand.ruleCommands` ID) for `rule` on the shown version; false until
    /// probed (running it then shows the writer's reason).
    public func refuses(_ command: String, _ rule: PcbRules.Rule) -> Bool {
        guard let probed = ruleRefusals, probed.rule == rule.id, probed.version == version else { return false }
        return probed.refused.contains(command)
    }
    /// Asks the writer about each row edit of `probedRule` on the shown version, without applying any.
    private func probeRule() async {
        guard let id = probedRule, let editor, let version, let rule = board?.rules.rules.first(where: { $0.id == id }), let name = copyName(rule) else { return }
        guard ruleRefusals?.rule != id || ruleRefusals?.version != version else { return }
        let ref = PcbConstraintEdit.RuleRef(rule), priority = rule.priority ?? 0
        var edits: [(String, PcbConstraintEdit)] = [("rule.duplicate", .ruleDuplicate(from: ref, name: name)), ("rule.delete", .ruleDelete(ref))]
        if canMove(rule, by: -1) { edits.append(("rule.up", .rulePriority(ref, to: priority - 1))) }
        if canMove(rule, by: 1) { edits.append(("rule.down", .rulePriority(ref, to: priority + 1))) }
        var refused = Set<String>()
        for (command, edit) in edits where await editor.capability([PcbEdit.constraints([edit])], base: version) != nil { refused.insert(command) }
        guard self.version == version, probedRule == id else { return }
        ruleRefusals = (id, version, refused)
    }

    // MARK: Rule editor

    /// The rule editor's draft while Show on board displays a pane's matches (view state, dropped on OK and Cancel).
    public var ruleDraft: RuleDraft?
    /// The pane a PCB tab of this board shows, for its bar; nil when none.
    public var shownRule: ShownRule?
    /// Back to rule: the Constraint Manager reopens the editor on `ruleDraft` when it next appears.
    public var reopensRule = false

    /// The version the tabs show (a Test result of another is stale).
    public var shownVersion: VersionToken? { version }

    /// A rule scope's matches on the editor's current version; nil while loading.
    public func matches(_ text: String) async -> PcbQueryMatch? { await editor?.queryMatches(text) }

    /// The names of the pours whose copper changed since the file was opened (`PcbRepour`), for the rule Test block.
    public func repour() async -> [String] { await editor?.repourNames() ?? [] }
    /// Those pours (`PcbRepour.needsRepour`) on the editor's current version, for the canvas badges (DF-820).
    public func repourPours() async -> [PolygonID] { await opened()?.needsRepour() ?? [] }
    /// The live rule check of the editor's current version and that version (`PcbLiveCheck`), for the canvas markers; nil
    /// without an editor or when its build was cancelled.
    public func liveCheck() async -> (version: VersionToken, state: PcbDrc)? { await opened()?.liveCheckOfVersion() }
    /// A full rule check of the editor's current version (`fullLiveCheck`; Tools > Design Rule Check, DF-1109).
    public func fullCheck() async -> (version: VersionToken, state: PcbDrc)? { await opened()?.fullLiveCheck() }
    /// The rule oracle of the editor's current version and that version (`ruleOracle`, built off the main actor), for the route
    /// head's widths while the live check has not ended.
    public func ruleOracle() async -> (version: VersionToken, oracle: PcbRuleOracle)? { await opened()?.ruleOracle() }
    /// The editor, waited for while `start` opens it (B1210: the tab's first publish often comes first; answering nil then
    /// left the live check "Checking rules..." with no pass asked until the next edit). Nil before `start` or when the open failed.
    private func opened() async -> PcbEditingSession? {
        if let editor { return editor }
        return try? await opening?.value
    }
    /// The top-left corner of each pour's outline vertices on `board` (pours not on it are skipped): where its badge starts.
    nonisolated static func repourCorners(_ pours: [PolygonID], in board: Board) -> [ScenePoint] {
        pours.compactMap { id in
            guard let polygon = board.polygons[id] else { return nil }
            let outline = board.shapeOutlines[polygon.outline]
            guard let minX = outline.map(\.x).min(), let maxY = outline.map(\.y).max() else { return nil }
            return ScenePoint(x: Double(minX), y: Double(maxY))
        }
    }

    // MARK: Repour (pour R2d)

    /// "Repour polygons after modification" (Settings > Editor, default on), read at each new version.
    @ObservationIgnored public var repoursAfterEdits: () -> Bool = { EditorSettings.repoursAfterEdits() }
    /// U3: the Polygon modal's drawn repour of the version its Done made (`commit(_:base:label:preview:)`), until that version's run.
    @ObservationIgnored private var preview: PcbRepourPrepared?
    /// The last repour's one status bar line (Repour Selected / All: how many it repoured; any: the refused count and the first
    /// reason); cleared at the next version the automatic repour did not land (an edit, undo, redo, another window's).
    public private(set) var repourMessage: String?
    /// The automatic repour of the shown version (`scheduleRepour`): rebuilt off the main actor, landed through `edits`.
    @ObservationIgnored private var repourTask: Task<Void, Never>?
    /// Bumped by every new version, close and Save's bound: a run of an older generation lands nothing.
    @ObservationIgnored private var repourGeneration = 0
    /// Repour Selected / All runs on the queue: no automatic run meanwhile (its landings would only go stale).
    private var commandRepouring = false
    /// The automatic run found stale pours and is rebuilding or landing them (down when it ends, is stopped, or the run that
    /// supersedes it finds nothing: a superseding run keeps it up across chained runs, so the status bar does not blink).
    private var autoRepouring = false
    /// A repour runs (the command or the automatic run): the status bar says "Repouring...", the Polygon modal's Repour waits on it.
    public var repouring: Bool { commandRepouring || autoRepouring }
    /// The pours a repour declined (engine refusal, unsaveable), by polygon slot: the automatic run skips them until a
    /// version's change names them (`PcbRepour.touched`); a reopen clears them, a save all but `engineRefusals`.
    @ObservationIgnored private var declinedRepours = Set<UInt32>()
    /// The engine's refusals among them: a save keeps these (the board's pours still refuse the same way), not the unsaveable ones.
    @ObservationIgnored private var engineRefusals = Set<UInt32>()
    /// The version the automatic repour's last landing made: it keeps `repourMessage`.
    @ObservationIgnored private var repourLanded: VersionToken?

    /// After each new version (an edit, undo, redo, another window's or the CLI's edit; `previous`: the board shown before it):
    /// cancels the running automatic repour and, with the setting on and no redo standing (B would join a step it did not start
    /// from), repours the pours that need it (`needsRepour`: those the edit made stale, and any an earlier cancelled run left; less
    /// the declined ones `previous` -> this board does not name) on this version in the background. Its landing is the next
    /// version, which asks again: the fixpoint ends when the session names nothing; a declined pour lands nothing and is not asked
    /// again, so no version follows. Until B lands, the old copper and "Needs repour" stay. It does not lower `autoRepouring`
    /// itself (the next run does when it finds nothing), so chained runs show one "Repouring...".
    private func scheduleRepour(_ state: PcbEditingState, since previous: Board? = nil) {
        repourGeneration += 1; repourTask?.cancel(); repourTask = nil
        if preview?.version != state.version { preview = nil }
        if let previous {
            if state.version != repourLanded { repourMessage = nil }
            if !declinedRepours.isEmpty, !state.dirty, !state.board.isVersion(of: previous), state.samePrimitives(as: previous) {
                // save-base: a save's rebase (or a redo onto it) is the saved file read back, a reparse of the same content that
                // `touched` would name whole: the declined pours carry over by live ordinal, as `pendingRepours` does. Another
                // reparse (Revert after an undo across the save, the rebase of a board this tab never showed) takes `touched`.
                // ponytail: a structural save whose renumbering changes referring rows falls to `touched` too (its engine
                // refusals are asked once more); a rebase flag on the published version if that ever costs.
                let old = Array(previous.polygons.ids).map(\.slot), new = Array(state.board.polygons.ids).map(\.slot)
                func carried(_ slots: Set<UInt32>) -> Set<UInt32> {
                    Set(slots.compactMap { s in old.firstIndex(of: s).flatMap { new.indices.contains($0) ? new[$0] : nil } })
                }
                declinedRepours = carried(declinedRepours); engineRefusals = carried(engineRefusals)
            } else if !declinedRepours.isEmpty {
                let touched = PcbRepour.touched(state.board, since: previous).map(\.slot)
                declinedRepours.subtract(touched); engineRefusals.subtract(touched)
            }
        }
        guard state.redoCount == 0, !commandRepouring, !edits.closed, repoursAfterEdits(), let editor else { autoRepouring = false; return }
        let generation = repourGeneration, declined = declinedRepours
        repourTask = Task { [weak self] in
            let stale = await editor.needsRepour().filter { !declined.contains($0.slot) }
            guard !Task.isCancelled, let self, generation == repourGeneration else { return }
            // Only the current generation lowers it (stopRepour lowers it for the superseded run).
            defer { if generation == repourGeneration { autoRepouring = false } }
            guard !stale.isEmpty else { return }
            autoRepouring = true
            // U3: the session takes the commit's preview when it is this version's; the rest of `stale` is rebuilt in the same run.
            guard let run = try? await editor.repour(stale, at: state.version, prepared: preview) else { return }
            guard !Task.isCancelled else { return }
            await land(run, generation: generation)
        }
    }
    /// After Save's bound, a cancelled close or Repour Selected / All stopped the automatic run: asks again on the shown version
    /// (a newer one schedules its own).
    private func rescheduleRepour() async {
        guard let editor else { return }
        let state = await editor.state()
        if state.version == version { scheduleRepour(state) }
    }

    /// Delta B through the edit queue (ordered with the user's edits), joining the top step; skipped when a newer version, the
    /// close or Save's bound came first. `.stale` and `.undone` land nothing: the newer version schedules its own run.
    private func land(_ run: PcbRepourRun, generation: Int) async {
        let task = edits.enqueue { [self] in
            guard !Task.isCancelled, generation == repourGeneration, let editor else { return }
            var message = Self.repourSummary(run.outcomes, in: run.board, command: false), declined = Set<UInt32>()
            // Before the landing's await: a version installed meanwhile schedules its next run with these refusals already known.
            declinedRepours.formUnion(Self.refused(run.outcomes)); engineRefusals.formUnion(Self.refused(run.outcomes))
            do {
                switch try await editor.land(run) {
                case let .landed(version, _): if !run.pours.isEmpty { repourLanded = version }
                case let .unsaveable(why): message = "Not repoured: " + Self.readable(why); declined.formUnion(run.pours)
                case .stale, .undone: break
                }
            } catch { message = "Not repoured: " + Self.readable(String(describing: error)) }
            // A version shown meanwhile already cleared what its change names: these refusals are of an older board.
            if generation == repourGeneration { declinedRepours.formUnion(declined) }
            await install(await editor.state())
            if let message { repourMessage = message }
        }
        await task?.value
    }

    private func stopRepour() { repourGeneration += 1; autoRepouring = false; repourTask?.cancel(); repourTask = nil }

    /// Repour plan item 3: the session's pour engine, asked once at open (the first install) so the first Repour Selected / All,
    /// automatic run or Polygon modal preview finds it built instead of paying its full build (5.0 of TI's 9.5 s Repour Selected,
    /// Debug); later versions advance from it when asked (`PcbPour.advanced`, ms). The build is the session's (utility priority,
    /// off the main actor; a publication cancels it, the old build stops early and the wait goes on with the newest version's,
    /// `pourEngine()`), so an edit during it never waits. Boards without pours ask nothing. A tab close cancels only this wait; the
    /// build stops when the session is evicted (no window holds it, `DocumentSession.dropPourEngine`).
    /// DF-1546: later, only a version the advance refuses from the one shown before (`EditingState.refusesPourAdvance(from:)`: a
    /// rule, class or net edit, a save's or another window's reparse; no row compared, decided off the main actor) warms again,
    /// as its full build would land in its next repour or modal preview. Warming each version cost an advance per edit no repour
    /// may use (+514 row compares on TI, +47 lands on Einsy).
    private func warmPourEngine(_ state: PcbEditingState, after old: PcbEditingState?) {
        guard state.board.polygons.count > 0, !edits.closed, let editor else { return }
        let earlier = warmTask
        warmTask = Task.detached(priority: .utility) {
            guard old.map(state.refusesPourAdvance(from:)) ?? true else {
                // Nothing to warm: `pourEngineWarmed()` still waits for an earlier warm-up.
                return await withTaskCancellationHandler { await earlier?.value } onCancel: { earlier?.cancel() }
            }
            _ = await editor.pourEngine()
        }
    }
    @ObservationIgnored private var warmTask: Task<Void, Never>?
    /// The version shown last (`warmPourEngine`'s comparison).
    @ObservationIgnored private var shown: PcbEditingState?
    /// Waits for the pour engine warm-ups (tests and perf phases).
    func pourEngineWarmed() async { await warmTask?.value }

    /// Save's wait for the automatic repour: the running run and the ones its landings start, at most `limit` in all; then the run
    /// is cancelled without waiting for it (it lands nothing), and the board saves unpoured ("Needs repour"), as before R2d. True
    /// when it cancelled a run.
    @discardableResult func settleRepour(within limit: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while let task = repourTask {
            let (ended, end) = AsyncStream.makeStream(of: Bool.self)
            let waits = [Task { await task.value; end.yield(true) }, Task { try? await Task.sleep(until: deadline); end.yield(false) }]
            var finished = false
            for await first in ended { finished = first; break }
            waits.forEach { $0.cancel() }; end.finish()
            guard finished else { stopRepour(); return true }
            if repourTask == task { return false }
        }
        return false
    }

    /// Repour Selected / Repour All (Tools > Polygon Pours): the session's fixpoint on `pours` (`repourSettling`) as a "Repour"
    /// step of its own, on the edit queue after the earlier edits; the automatic run stops first and asks again after it. The
    /// status bar line says how many it repoured and the first refusal.
    public func repour(pours: [PolygonID]) async {
        guard !pours.isEmpty else { return }
        let command = PerfPhase.begin("repour.command"); defer { command.end() }
        stopRepour(); commandRepouring = true
        var outcomes: [PcbRepourOutcome] = []
        let board = self.board
        let running = PerfPhase.begin("repour.command.run")
        let prepared = preview
        let ran = await run({ editor in outcomes = try await editor.repourSettling(pours, newStep: true, prepared: prepared) })
        running.end()
        if ran, let board {
            repourMessage = Self.repourSummary(outcomes, in: board, command: true)
            declinedRepours.formUnion(Self.refused(outcomes)); engineRefusals.formUnion(Self.refused(outcomes))
        }
        commandRepouring = false
        let again = PerfPhase.begin("repour.command.reschedule")
        await rescheduleRepour()
        again.end()
    }

    /// The pours `outcomes` refused (engine), by slot.
    nonisolated static func refused(_ outcomes: [PcbRepourOutcome]) -> Set<UInt32> {
        Set(outcomes.compactMap { if case .refused = $0.status { $0.pour.slot } else { nil } })
    }

    /// Repour Selected's pours on `board`: each selected polygon, and the polygon of each selected pour piece, in board order.
    public nonisolated static func pours(_ selection: Set<ObjectRef>, in board: Board) -> [PolygonID] {
        var slots = Set<UInt32>(), owners: [PrimitiveKind: (count: Int, polygon: Column<UInt32>)] = [:]
        lazy var tables = board.primitiveTables
        for ref in selection {
            switch ref {
            case let .polygon(id): slots.insert(id.slot)
            case let .primitive(_, primitive):
                if owners[primitive.kind] == nil { let table = tables[Int(primitive.kind.rawValue)].table; owners[primitive.kind] = (table.slotCount, table.header.polygon) }
                let (count, owner) = owners[primitive.kind]!, slot = Int(primitive.slot)
                if slot < count, owner[slot] != .max { slots.insert(owner[slot]) }
            default: break
            }
        }
        return board.polygons.ids.filter { slots.contains($0.slot) && board.polygons[$0]?.shelved == false }
    }
    /// Repour All's pours: every live, not shelved pour (the CLI's `--all`); the engine refuses unknown hatch styles.
    public nonisolated static func allPours(in board: Board) -> [PolygonID] { board.polygons.ids.filter { board.polygons[$0]?.shelved == false } }

    /// One status bar line for `outcomes`: "Repoured N pours" for a command, then "M not repoured (first name: reason)"; nil when
    /// an automatic run refused nothing.
    nonisolated static func repourSummary(_ outcomes: [PcbRepourOutcome], in board: Board, command: Bool) -> String? {
        let refused = outcomes.compactMap { o -> (PolygonID, String)? in
            switch o.status {
            case let .refused(.engine(reason)): (o.pour, reason.sentence)
            default: nil
            }
        }
        let poured = outcomes.count { if case .poured = $0.status { true } else { false } }
        var parts = command ? ["Repoured \(poured) pour\(poured == 1 ? "" : "s")"] : []
        if let (id, why) = refused.first { parts.append("\(refused.count) not repoured (\(PcbRepour.name(id, in: board)): \(why))") }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// The rule editor's OK: the draft's edits as one "Edit Rule" transaction (none: nothing), on the version whose rule is
    /// still the one the draft opened: a rule another window, tab or the CLI changed meanwhile is refused rather than
    /// overwritten. Applied, the draft is dropped; refused, it is kept with the reason in `error`.
    public func commit(_ draft: RuleDraft) async -> Bool {
        let edits = draft.edits
        let applied = edits.isEmpty ? true : await run { editor in
            // The check and the edit name one version: a later one makes the editor refuse the stale base.
            let state = await editor.state()
            guard state.board.rules.rules.first(where: { $0.id == draft.rule.id }) == draft.rule else {
                throw CommandError.refused(reason: Self.changedRule)
            }
            let commands = [PcbEdit.constraints(edits)]
            _ = try await editor.apply(commands, base: state.version, label: "Edit Rule")
        }
        guard applied else { ruleDraft = draft; return false }
        ruleDraft = nil; shownRule = nil
        return true
    }
    public static let changedRule = "The rule changed since you opened it (in another window, tab or the command line). Cancel and open it again to edit the current rule."

    // MARK: Primitive properties

    /// The PCB Properties modal's Done (pcb-properties P2): the primitive edit as one transaction on `base`, the version the
    /// modal listed: a board changed meanwhile (any edit, undo or redo) is refused rather than edited from stale fields. The
    /// session's refusal is in `error`; nil keeps the draft. Else the version this edit produced, the one `apply` returns, so no
    /// other writer's version (another window, the CLI) can be mistaken for it (the debug hook undoes only that version).
    /// `preview` (U3): the Polygon modal's repour of this very edit on `base`, stamped with the version made before its install
    /// schedules that version's automatic repour, which lands these pieces instead of rebuilding the pour (`scheduleRepour`).
    public func commit(_ edit: PcbPrimitiveEdit, base: VersionToken, label: String,
                       preview: (pour: PolygonID, polygon: Polygon, pieces: [PcbPour.Piece])? = nil) async -> VersionToken? {
        var made: VersionToken?
        await run { editor in
            do { made = try await editor.apply([.primitive(edit)], base: base, label: label).version }
            catch CommandError.staleVersion { throw CommandError.refused(reason: Self.changedBoard) }
            if let preview, let made { self.preview = PcbRepourPrepared(version: made, pour: preview.pour, polygon: preview.polygon, pieces: preview.pieces) }
        }
        return made
    }
    public static let changedBoard = "The board changed since you opened these properties (another edit, undo or redo, in this or another window or the command line). Cancel and open them again to edit the current board."

    /// A canvas move or placement (`BoardEditController`): `delta` as one transaction on `base`, the version it was dragged or
    /// started on; a board changed meanwhile is refused with `stale` (the move's text by default, `placedBoard` for a placement).
    /// As the primitive commit: nil when refused (the reason in `error`), else the version it made. `components` move by `offset`
    /// ticks with their children, each turned `degrees` counter-clockwise about its moved origin, in the same transaction (`PcbEdit.move`).
    public func commit(_ delta: BoardDelta, moving components: [ComponentID] = [], by offset: (x: Int64, y: Int64) = (0, 0), turning degrees: Double = 0,
                       base: VersionToken, label: String, stale: String = movedBoard) async -> VersionToken? {
        await commit(components.isEmpty ? .delta(delta) : .move(delta, components: components, dx: offset.x, dy: offset.y, degrees: degrees),
                     base: base, label: label, stale: stale)
    }
    /// The same with any board edit (DF-1231: `PcbEdit.componentText`, a designator dragged alone).
    public func commit(_ edit: PcbEdit, base: VersionToken, label: String, stale: String = movedBoard) async -> VersionToken? {
        var made: VersionToken?
        await run { editor in
            do { _ = try await editor.apply([edit], base: base, label: label) }
            catch CommandError.staleVersion { throw CommandError.refused(reason: stale) }
            made = await editor.current.token
        }
        return made
    }
    /// A canvas Delete, Rotate, Cut or Paste: `build` makes the delta on the board the earlier queued edits left
    /// and it applies to that version, so the edit lands after them instead of being refused as stale. A thrown refusal is shown
    /// (`error`); an empty delta commits nothing. Nil then, else the version it made.
    func commit(label: String, _ build: @escaping @MainActor (Board) throws -> BoardDelta) async -> VersionToken? {
        await commit(label: label, edit: { board in let delta = try build(board); return delta.isEmpty ? nil : .delta(delta) })
    }
    /// The same with any board edit (Rotate's component turns, `PcbEdit.turn`); nil commits nothing.
    func commit(label: String, edit build: @escaping @MainActor (Board) throws -> PcbEdit?) async -> VersionToken? {
        await commit(label: label, state: { try build($0.board) })
    }
    /// The same with the whole state (pcb-paste C1: Cut reads the document's record bytes, `PcbClipboard`).
    func commit(label: String, state build: @escaping @MainActor (PcbEditingState) throws -> PcbEdit?) async -> VersionToken? {
        var made: VersionToken?
        await run { editor in
            let current = await editor.state()
            guard let edit = try build(current) else { return }
            _ = try await editor.apply([edit], base: current.version, label: label)
            made = await editor.current.token
        }
        return made
    }
    /// Define Board Shape from Selected Objects: `refs`' tracks and arcs as the board outline, one undo step (`PcbEdit.boardShape`);
    /// an open loop's refusal is shown (`error`).
    public func defineBoardShape(from refs: [PrimitiveRef]) async {
        _ = await commit(label: "Define Board Shape", edit: { board in try PcbEdit.boardShape(from: refs, in: board) })
    }
    public static let movedBoard = "The board changed during the move (another edit, undo or redo, in this or another window or the command line); the move was not applied."
    public static let placedBoard = "The board changed while placing (another edit, undo or redo, in this or another window or the command line); the object was not placed."


    // MARK: Values

    /// A length as the writers' exact text: mil with at most 4 decimals (1 tick = 0.0001 mil).
    public nonisolated static func mil(_ ticks: Int64) -> String {
        PropertyFormat.number(Double(ticks) / 10_000, digits: 4, locale: Locale(identifier: "en_US_POSIX")) + "mil"
    }
    /// A typed length (in `unit`, or naming mm or mil) as `mil` text; nil when it is not a length.
    public nonisolated static func length(_ typed: String, _ unit: LengthUnit, locale: Locale = .current) -> String? { PropertyFormat.parseLength(typed, unit, locale: locale).map(mil) }
    /// A typed decimal with a point separator; nil when it is not a number.
    public nonisolated static func decimal(_ typed: String) -> String? {
        PropertyFormat.parse(typed).map { _ in typed.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".") }
    }

    // MARK: Solve Width / Solve Gap

    /// Sets the width of `profile`'s solution on `layer` to the one Swiftium's estimate gives the profile's target.
    public func solveWidth(profile index: Int, layer: UInt32) async { await solve(.width, profile: index, layer: layer) }
    /// Sets the pair gap of `profile`'s (differential) solution on `layer` likewise.
    public func solveGap(profile index: Int, layer: UInt32) async { await solve(.gap, profile: index, layer: layer) }

    /// One transaction of the solved value, through the existing trace width / gap edit.
    private func solve(_ dimension: PcbImpedanceDetail.Dimension, profile index: Int, layer: UInt32) async {
        guard case .success(let content)? = stackup, content.stack.impedanceProfiles.indices.contains(index) else { return }
        let stack = content.stack, profile = stack.impedanceProfiles[index]
        guard let ref = PcbConstraintEdit.ProfileRef(profile), let row = stack.layers.first(where: { $0.layerID == layer }).flatMap(PcbConstraintEdit.LayerRef.init) else {
            error = "This profile or layer has no saved identity to edit."; return
        }
        do {
            let ticks = try await Task.detached(priority: .userInitiated) { try PcbImpedanceDetail.solved(stack, profile: index, layer: layer, dimension) }.value
            let edit: PcbConstraintEdit = dimension == .width ? .traceWidth(ref, layer: row, Self.mil(ticks)) : .traceGap(ref, layer: row, Self.mil(ticks))
            await apply([edit], label: dimension == .width ? "Solve Width" : "Solve Gap")
        } catch { self.error = (error as? Refusal)?.reason ?? String(describing: error) }
    }

    public typealias Refusal = PcbImpedanceDetail.Refusal

    /// The width (ticks) whose estimate is nearest the profile's target (`PcbImpedanceDetail.solved`).
    public nonisolated static func solvedWidth(_ stack: PcbLayerStack, profile index: Int, layer: UInt32) throws -> Int64 {
        try PcbImpedanceDetail.solved(stack, profile: index, layer: layer, .width)
    }
}

/// A constraint field's typed text and its commits: Return then focus loss sends one commit; each finished commit (accepted,
/// refused or normalised, such as `10.0 mil`) drops the typed text so the field shows the live value.
@MainActor @Observable public final class ConstraintDraft {
    /// The typed text; nil shows the live value.
    public var text: String?
    public init() {}
    /// The typed text being committed.
    public private(set) var sent: String?

    @discardableResult public func send(_ value: String, _ commit: @escaping (String) async -> Bool) -> Task<Void, Never>? {
        guard let typed = text?.trimmingCharacters(in: .whitespaces), typed != sent else { return nil }
        guard typed != value else { text = nil; return nil }
        sent = typed
        return Task {
            _ = await commit(typed)
            if sent == typed { sent = nil }
            if text?.trimmingCharacters(in: .whitespaces) == typed { text = nil }
        }
    }
}
