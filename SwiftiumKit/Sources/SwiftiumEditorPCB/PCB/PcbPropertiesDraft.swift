import CoreGraphics
import Foundation
import Observation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

/// What the sheet shows: the facts, an off-main-actor render of the selection (nil when the board is not loaded) and, for free
/// tracks, arcs, vias, fills, pads, texts, regions or components of one kind on an editable board, their editable fields.
public struct PcbPropertiesRequest {
    public let info: ObjectInfo
    public let preview: (@Sendable () async -> CGImage?)?
    public var draft: PcbPropertiesDraft? = nil
    public init(info: ObjectInfo, preview: (@Sendable () async -> CGImage?)?, draft: PcbPropertiesDraft? = nil) {
        self.info = info; self.preview = preview; self.draft = draft
    }
}

/// The editable PCB Properties of tracks, arcs, vias, fills, pads, texts, regions or components of one kind (pcb-properties P2-P4): the session's fields
/// (`PcbProperties.fields` through `EditingState.properties`), the typed text per field, and Done's one transaction through the
/// board's shared editor. Several objects list their common fields; Done applies only the fields typed or chosen, to each.
@MainActor @Observable public final class PcbPropertiesDraft {
    public let objects: [ObjectRef]
    /// The objects' `InspectorLayout` board.
    public let board: String
    public let unit: LengthUnit
    public let locale: Locale
    private let editor: PcbConstraintsModel
    /// The version the fields were listed on: Done edits it, or is refused once the board changed.
    public private(set) var base: VersionToken?
    /// Empty until listed (the sheet shows the read-only facts meanwhile).
    public private(set) var properties: [LibraryProperty] = []
    /// Edit text per field; only text that differs from the listed value is applied, so unedited values stay exact.
    public private(set) var fields: [String: String] = [:]
    private var initial: [String: String] = [:]
    private var listed: [LibraryProperty] = []
    @ObservationIgnored private var state: PcbEditingState?
    /// The session's refusal of the last Done (the draft is kept).
    public var error: String?
    public private(set) var committing = false
    /// The version Done's own edit produced (nil until one applied), taken on the edit queue: not the shown version, which a queued edit may have replaced.
    public private(set) var committedVersion: VersionToken?
    /// The writer's refusal of the draft as typed, shown before Done; separate from `error`, which keeps Done's answer.
    public private(set) var preflight: String?
    /// The running whole-board preflight: a newer draft's preflight (never its image) waits for it, then runs once.
    @ObservationIgnored private var preflightRun: Task<String?, Never>?
    /// Bumped when Done starts: a preflight begun before it never shows (it would hide the commit's own answer).
    private var generation = 0
    /// The preview well's render of the draft, from the listed fields to Done (`drawsPreview`; owner 2026-11-04: only the draft,
    /// never the selection as opened): nil is an empty well, before the first render or for a value the session refuses (a zero
    /// width) or a draft that does not draw, never the last image. A polygon (pour-fields P4a) keeps its last image instead
    /// until the next one is drawn, a refused value included: a repour can take seconds.
    public private(set) var previewImage: CGImage?
    /// The unedited draft's render, taken by `load`: shown again when the edits are undone.
    @ObservationIgnored private var unedited: CGImage?
    /// The fields could not be listed: the modal shows the read-only facts.
    public private(set) var unlisted = false
    /// Whether the well shows `previewImage` only. Else (no renderer, no listed fields, or a very large selection, ponytail: one
    /// scratch scene per object) it shows the selection as opened, as the read-only modal does, and the draft is never drawn.
    /// A dimension is drawn by its own renderer (`renderDimensions`: its scene objects, not library primitives), a polygon by
    /// `renderPour` (its stored copper, or the draft repoured).
    public var drawsPreview: Bool {
        (board == "Dimension" ? renderDimensions != nil : board == "PCB Polygon" ? renderPour != nil && objects.count == 1 : render != nil) && objects.count <= 256 && !unlisted
    }
    /// Whether the well shows the selection as opened: only while a draft that cannot be drawn has no edits; once it has any, the well is empty.
    public var showsOpenedSelection: Bool { !drawsPreview && changes.isEmpty }
    /// A single Via's cross-section with the draft applied (nil for other kinds); refreshed with the preview.
    public private(set) var viaSection: PcbViaSection?
    public typealias Render = @Sendable ([(ref: PrimitiveRef, value: LibraryPrimitive)]) async -> CGImage?
    public typealias RenderDimensions = @Sendable ([PCBDimension]) async -> CGImage?
    /// A polygon's well (`PcbViewer.pourPreview()`): its repoured pieces, or nil for its stored copper as the opened image draws it.
    public typealias RenderPour = @Sendable (PolygonID, [PcbPour.Piece]?) async -> CGImage?
    private let render: Render?
    private let renderDimensions: RenderDimensions?
    private let renderPour: RenderPour?
    /// Polygon draw runs in flight (a newer edit starts one while the cancelled one ends): the well shows a spinner meanwhile.
    private var repourRuns = 0
    public var repouring: Bool { repourRuns > 0 }
    /// The pour engine on the listed version (whole-board copper), prepared by the first pour-setting edit and reused by the next.
    @ObservationIgnored private var engine: Task<PcbPour, Never>?
    /// U3: the last polygon draft whose repour reached the well (its changes, listed version, draft row and pieces): Done of exactly
    /// these changes hands the pieces to the commit, so its automatic repour lands them instead of rebuilding the pour.
    @ObservationIgnored private var drawnPour: (changes: [String: String], version: VersionToken, pour: PolygonID, polygon: Polygon, pieces: [PcbPour.Piece])?

    public static let boards: [PrimitiveKind: String] = [.tracks: "Track", .arcs: "PCB Arc", .vias: "Via", .fills: "Fill", .pads: "Pad", .texts: "PCB String", .regions: "Region"]

    /// nil (read-only facts) unless every selected object is a track, arc, via, fill, pad, text, region, component or dimension of one kind and
    /// the board has an editor. A region is its Regions6 row (`.regions`); a canvas click on a region with a shape twin selects the
    /// twin (`.shapeBasedRegions(n)`, the same slot), which maps to the row (a slot without a live region lists nothing: read-only facts). A component-designator or comment text, or any object the session refuses, lists read-only with the reason.
    public init?(_ selection: Set<ObjectRef>, editor: PcbConstraintsModel?, unit: LengthUnit, locale: Locale = .current, render: Render? = nil, renderDimensions: RenderDimensions? = nil,
                 renderPour: RenderPour? = nil) {
        let selection = Set(selection.map { object -> ObjectRef in
            if case let .primitive(d, ref) = object, ref.kind == .shapeBasedRegions { return .primitive(d, PrimitiveRef(.regions, ref.slot)) }
            return object
        })
        let names = Set(selection.map { object -> String? in
            switch object {
            case let .primitive(_, ref): Self.boards[ref.kind]
            case .component: "Component"
            case .dimension: "Dimension"
            case .polygon: "PCB Polygon"
            default: nil
            }
        })
        guard let editor, names.count == 1, let board = names.first ?? nil else { return nil }
        objects = selection.sorted { $0.description < $1.description }
        self.board = board; self.editor = editor; self.unit = unit; self.locale = locale; self.render = render; self.renderDimensions = renderDimensions; self.renderPour = renderPour
    }

    /// "Track", "Arc", "Via", "Fill", "Pad", "Text", "Region", "Component", "Dimension", "Polygon".
    public var kind: String { board == "PCB Arc" ? "Arc" : board == "PCB String" ? "Text" : board == "PCB Polygon" ? "Polygon" : board }
    public var changes: [String: String] { fields.filter { initial[$0.key] != $0.value } }

    /// Lists the fields of the editor's current version, off the main actor.
    public func load() async {
        guard let session = editor.editor else { unlisted = true; return }
        let state = await session.state()
        guard let rows = await list(state, [:]) else { unlisted = true; return }
        self.state = state; base = state.version; listed = rows; properties = rows
        // DF-1541: a polygon's first pour-setting preview finds the engine of its version asked already (built when the session's
        // is not), never waited for here.
        if board == "PCB Polygon", renderPour != nil { engine = pourEngine(state) }
        await refreshSection()
        fields = Dictionary(rows.map { ($0.key, $0.mixed ? "" : $0.value) }, uniquingKeysWith: { first, _ in first }); initial = fields
        // The well's first image is the unedited draft, drawn as every edit is (one representation from open to Done); the
        // opened selection is not rendered for a draft that draws (a polygon's first image is its stored copper, drawn as the opened one).
        guard drawsPreview, let draw = await drawer(state, [:]) else { return }
        unedited = await draw()
        if changes.isEmpty { previewImage = unedited }
    }
    /// I3/U2: the session's pour engine of `state`'s version, else one built with the session's rule oracle of that version, off
    /// the main actor.
    private func pourEngine(_ state: PcbEditingState) -> Task<PcbPour, Never> {
        let session = editor.editor, version = state.version
        return Task.detached(priority: .utility) {
            if let engine = await session?.pourEngine(at: version) { return engine }
            return state.pourEngine(oracle: await session?.ruleOracle().flatMap { $0.version == version ? $0.oracle : nil })
        }
    }
    /// The render of the objects as `values` set them, on a private copy of `state` off the main actor; nil when the session
    /// refuses the values (the well is then empty).
    private func drawer(_ state: PcbEditingState, _ values: [String: String]) async -> (@Sendable () async -> CGImage?)? {
        let objects = objects, unit = unit, locale = locale
        if board == "Dimension" {
            guard let render = renderDimensions, let input = await Task.detached(priority: .userInitiated, operation: { try? state.editedDimensions(objects, setting: values, unit: unit, locale: locale) }).value else { return nil }
            return { await render(input) }
        }
        if board == "PCB Polygon" {
            // pour-fields P4a: the draft repoured by the engine on a private board, never landed. Values that change no pour setting
            // draw the stored copper; the repour runs detached and stops at its next stage when this draft's refresh is cancelled.
            guard let renderPour, case let .polygon(id) = objects.first,
                  case let .success(draft) = await Task.detached(priority: .utility, operation: { Result { try state.pourDraft(id, setting: values, unit: unit, locale: locale) } }).value
            else { return nil }
            guard let draft else { return { await renderPour(id, nil) } }
            let version = state.version, engine = engine ?? pourEngine(state)
            self.engine = engine
            return { [weak self] in
                let run = Task.detached(priority: .utility) { () -> PcbPour.Result in
                    let engine = await engine.value
                    return Task.isCancelled ? .cancelled : engine.on(draft).rebuild(id)
                }
                switch await withTaskCancellationHandler(operation: { await run.value }, onCancel: { run.cancel() }) {
                case let .pieces(pieces):
                    if let polygon = draft.polygons[id] { await self?.drew((values, version, id, polygon, pieces)) }
                    return await renderPour(id, pieces)
                // The engine refuses (an outline that does not flatten, a split plane): the pour keeps its stored copper.
                case .refused: return await renderPour(id, nil)
                case .cancelled: return nil
                }
            }
        }
        guard let render, let input = await Task.detached(priority: .userInitiated, operation: { try? state.edited(objects, setting: values, unit: unit, locale: locale) }).value else { return nil }
        return { await render(input) }
    }
    private func list(_ state: PcbEditingState, _ values: [String: String]) async -> [LibraryProperty]? {
        let objects = objects, unit = unit, locale = locale
        return await Task.detached(priority: .userInitiated) {
            // One board context and net list for the whole selection.
            guard let rows = state.properties(of: objects, setting: values, unit: unit, locale: locale), let first = rows.first else { return nil }
            return rows.count == 1 ? first : LibraryProperties.common(rows)
        }.value
    }

    /// Ignored while Done's commit runs: the fields are disabled then, and text typed meanwhile would be lost on dismissal.
    public func edit(_ key: String, _ text: String) { if !committing { fields[key] = text } }
    /// The lock toggle: an unlocked draft lists its fields editable (Done unlocks first, as `PcbPrimitiveEdit` does); listed on a
    /// private copy of the version, so nothing is published until Done.
    public func setLocked(_ on: Bool) async {
        guard !committing else { return }
        let text = on ? "Yes" : "No"
        edit("Locked", text)
        guard let state else { return }
        let values = changes["Locked"].map { ["Locked": $0] } ?? [:]
        let rows = values.isEmpty ? listed : await list(state, values)
        if let rows, fields["Locked"] == text { properties = rows }
    }

    /// The cross-section of the one selected via as the draft sets it, built off the main actor on a private copy.
    public func refreshSection() async {
        guard board == "Via", objects.count == 1, let state else { return }
        let object = objects[0], values = changes, unit = unit, locale = locale
        let section = await Task.detached(priority: .userInitiated) { state.viaSection(of: object, setting: values, unit: unit, locale: locale) }.value
        if !Task.isCancelled, values == changes { viaSection = section }
    }

    /// The draft drawn in the preview well (after a pause in typing; a newer edit cancels it): the edited primitives on a private
    /// copy of the listed version, nothing published. A value the session refuses or a draft that does not draw empties the well
    /// (a polygon's keeps its last image). Then the writer's preflight for the refusal text: the image never waits for it.
    public func refreshPreview(after delay: Duration = .milliseconds(80)) async {
        let changes = changes
        // A polygon's read-only rows follow its draft (Track width for Solid, Grid size for Solid / None, Island area, Neck width): relisted with the draft's values.
        if board == "PCB Polygon", let state {
            let rows = changes.isEmpty ? listed : await list(state, changes)
            if let rows, !Task.isCancelled, changes == self.changes { properties = rows }
        }
        guard !changes.isEmpty else { previewImage = unedited; preflight = nil; await refreshSection(); return }
        guard let state else { return }
        let started = generation
        // `PerfPhase` marks: the `PERF-PHASE` steps of `PcbPropertiesPreviewTimingTests` (Debug only).
        var phase = PerfPhase.begin("preview.debounce")
        // Coalesces keystrokes (the harness types 50 ms apart); the work after it is cancellable or off this draft's path.
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled else { return }
        phase.end(); phase = PerfPhase.begin("preview.section")
        await refreshSection()
        phase.end()
        let objects = objects, unit = unit, locale = locale
        if drawsPreview {
            phase = PerfPhase.begin("preview.edited")
            let draw = await drawer(state, changes)
            guard !Task.isCancelled, changes == self.changes else { return }
            // Only the draft (owner 2026-11-04): a value the draft cannot take (a zero width) draws nothing, never the last image or
            // the selection as opened. A draft only the writer's preflight refuses (a shared pad stack) is still drawn.
            // A polygon keeps its last image while none is drawn (pour-fields P4a): the field shows the refusal.
            phase.end()
            let keeps = board == "PCB Polygon"
            if let draw {
                phase = PerfPhase.begin("preview.render")
                if keeps { repourRuns += 1 }
                let image = await draw()
                if keeps { repourRuns -= 1 }
                guard !Task.isCancelled, changes == self.changes else { return }
                phase.end()
                if image != nil || !keeps { previewImage = image }
            } else if !keeps { previewImage = nil }
        }
        phase = PerfPhase.begin("preview.preflight-wait")
        // The refusal Done would get (text length, shared stack, locked component): one writer run for the whole draft, shown before Done.
        // At most one run in flight (a cancelled task cannot stop the detached writer run); the latest draft runs once it ends.
        _ = await preflightRun?.value
        guard !Task.isCancelled, changes == self.changes, !committing, started == generation else { return }
        phase.end(); phase = PerfPhase.begin("preview.preflight")
        let run = Task.detached(priority: .userInitiated) { state.preflight(objects, setting: changes, unit: unit, locale: locale) }
        preflightRun = run
        let refusal = await run.value
        guard !Task.isCancelled, changes == self.changes, !committing, started == generation else { return }
        phase.end()
        preflight = refusal.map(PcbConstraintsModel.readable)
    }

    private func drew(_ pour: (changes: [String: String], version: VersionToken, pour: PolygonID, polygon: Polygon, pieces: [PcbPour.Piece])) {
        if pour.changes == changes { drawnPour = pour }
    }

    /// Tick rounding before Done: a typed length that is not a whole 0.0001 mil step says what is saved; text that is no length
    /// says so (Done would be refused).
    public func rounding(_ key: String) -> String? {
        guard properties.first(where: { $0.key == key })?.kind == .length, let text = changes[key], !text.isEmpty else { return nil }
        return Self.rounding(text, unit, locale: locale)
    }
    public nonisolated static func rounding(_ text: String, _ unit: LengthUnit, locale: Locale) -> String? {
        // As `PropertyFormat.parseLength` reads it, before it rounds.
        var t = text.trimmingCharacters(in: .whitespaces).lowercased(), unit = unit
        if let named = LengthUnit.allCases.first(where: { t.hasSuffix($0.rawValue) }) { unit = named; t.removeLast(named.rawValue.count) }
        guard let value = PropertyFormat.parse(t, locale: locale) else { return "Enter a length (\(unit.rawValue), or with mm or mil)" }
        let exact = value * unit.ticks, ticks = exact.rounded()
        guard abs(exact - ticks) > 1e-4 else { return nil }
        let mil = PropertyFormat.number(ticks / 10_000, digits: 4, locale: locale) + " mil"
        return "Saved as " + (unit == .mm ? PropertyFormat.number(ticks / unit.ticks, digits: 8, locale: locale) + " mm (\(mil))" : mil) + ", the nearest 0.0001 mil step"
    }

    /// Done: the changed fields of every object as one transaction on `base`. True when applied or nothing changed; refused, the
    /// draft stays with the reason in `error`. False while a commit runs: the sheet waits for that one's answer.
    public func commit() async -> Bool { await submit().value }
    /// Done's synchronous start: from this call the draft is committing (edits, Cancel and Esc wait); the answer is the task's.
    public func submit() -> Task<Bool, Never> {
        guard !committing else { return Task { false } }
        let changes = changes
        guard !changes.isEmpty else { return Task { true } }
        guard let base else { return Task { false } }
        committing = true; generation += 1
        return Task {
            defer { committing = false }
            // One command for every selected object: one writer preflight.
            let preview = drawnPour.flatMap { $0.changes == changes && $0.version == base ? ($0.pour, $0.polygon, $0.pieces) : nil }
            guard let made = await editor.commit(PcbPrimitiveEdit(objects, changes, unit: unit, locale: locale), base: base, label: "\(kind) Properties", preview: preview) else { error = editor.error; return false }
            committedVersion = made
            // A repeated Done (Return then the button) applies nothing.
            error = nil; preflight = nil; initial = fields
            return true
        }
    }

    /// The Polygon modal's Repour (pour-fields P4b): Done, then the edited polygons repoured as Tools > Polygon Pours > Repour
    /// Selected does (`PcbConstraintsModel.repour(pours:)`). A refused Done repours nothing (false, the reason in `error`). With
    /// "Repour polygons after modification" on, an edit that makes the pour stale (a pour setting: `pourDraft` is non-nil) already
    /// starts the automatic repour of it, so that is the one repour; the explicit one runs otherwise (no edit, a Name or Pour order
    /// edit the automatic run skips, or the setting off): never both, no double repour.
    public func repour() async -> Bool {
        let stale: Bool
        if case let .polygon(id) = objects.first, let state, !changes.isEmpty { stale = ((try? state.pourDraft(id, setting: changes, unit: unit, locale: locale)) ?? nil) != nil } else { stale = false }
        guard await submit().value else { return false }
        guard !(stale && editor.repoursAfterEdits()), let board = editor.board else { return true }
        await editor.repour(pours: PcbConstraintsModel.pours(Set(objects), in: board))
        return true
    }

    /// The one reason every stored field is read-only (locked, polygon- or component-owned): shown once above the sections, as
    /// the footprint modal's record reason, rather than under each row.
    public static func recordReason(_ properties: [LibraryProperty]) -> String? {
        let reasons = Set(properties.filter { $0.key != "Locked" }.compactMap { $0.editable ? "" : $0.reason })
        return reasons.count == 1 ? reasons.first.flatMap { $0.isEmpty ? nil : $0 } : nil
    }
    /// The board's sections; the derived Length (the footprint modal's identity-line fact) is a read-only Geometry row here.
    public static func blocks(_ board: String, _ properties: [LibraryProperty]) -> [InspectorBlock] {
        var blocks = InspectorLayout.resolve(board, properties)
        if properties.contains(where: { $0.key == "Length" && !$0.editable }), let i = blocks.firstIndex(where: { $0.title == "Geometry" }) {
            blocks[i].rows.append(.init("Length", "Length"))
        }
        return blocks
    }
    private func unitSuffix(_ p: LibraryProperty) -> String { p.kind == .length ? " " + unit.rawValue : p.kind == .angle ? "°" : p.kind == .percent ? "%" : "" }
    /// A number's text without its unit, which the box shows inside (a length typed with another unit keeps it), as
    /// `LibraryEditBar.numericText`.
    public func numericText(_ p: LibraryProperty) -> String {
        let suffix = unitSuffix(p), value = fields[p.key] ?? ""
        return !suffix.isEmpty && value.hasSuffix(suffix) ? String(value.dropLast(suffix.count)) : value
    }
    public func setNumericText(_ p: LibraryProperty, _ value: String) {
        let suffix = unitSuffix(p), typed = value.trimmingCharacters(in: .whitespaces).lowercased()
        let explicit = suffix.isEmpty || (p.kind == .length ? LengthUnit.allCases.contains { typed.hasSuffix($0.rawValue) } : value.hasSuffix(suffix))
        edit(p.key, value.isEmpty ? "" : value + (explicit ? "" : suffix))
    }
}
