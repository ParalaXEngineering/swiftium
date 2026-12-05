import Foundation
import Observation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
import SwiftiumModel
import SwiftiumSession

/// Update from Library's review sheet (PF5): the plan's library components, per component its choosable changes with a checkbox
/// (all checked on open), and the selected one's symbol and footprint before and after. Nothing changes before Apply, which applies
/// the checked changes of every component through `applying`: the sheet's (`SheetViewer.applyLibraryUpdate(_:skipping:)`: its queue,
/// error banner and pin notes) or the project's (`BoardViewModel.updateAllFromLibraries`); one undo step per sheet. A checkbox is
/// view state only (no session work).
@MainActor @Observable public final class LibraryUpdateReview: Identifiable {
    /// The plan (`.upToDate` keeps it for its skipped lines); nil while `state` is `.scanning` or `.failed`.
    public private(set) var plan: LibraryUpdatePlan?
    /// Update All From Libraries opens the review before its scan ends: `.scanning`, then `.review` (changes to choose from),
    /// `.upToDate` (nothing would change: no Apply) or `.failed` (the refusal). The selection's review is `.review` from the start.
    public enum State: Equatable { case scanning, review, upToDate, failed(String) }
    public private(set) var state = State.review
    @ObservationIgnored private let applying: @MainActor (LibraryUpdatePlan, [String: Set<String>]) async -> Void
    /// The component whose review shows (`LibraryUpdatePlan.Component.id`): the first on open.
    public private(set) var selected: String?
    /// Per component id its unchecked change ids (absent or empty: every change checked).
    public private(set) var unchecked: [String: Set<String>] = [:]
    /// The selected component's symbol as placed and as updated, framed as catalog previews; nil while they build.
    public private(set) var before: PCBScene?
    public private(set) var after: PCBScene?
    public private(set) var revision = 0
    public let beforeControls = CanvasControls(), afterControls = CanvasControls()
    /// The selected component's current footprint as placed and from the library; idle when it has none or it did not resolve.
    public let footprintBefore = CatalogPreviewViewer(), footprintAfter = CatalogPreviewViewer()
    /// Apply runs.
    public private(set) var busy = false
    // ponytail: scenes are built with the theme of their first selection; a Settings > Display change while the sheet is open
    // redraws only the next opened review.
    @ObservationIgnored private var scenes: [String: (before: PCBScene, after: PCBScene)] = [:]
    @ObservationIgnored private var building: Task<Void, Never>?

    /// `apply`: the plan and `skipping` applied (a refusal shows in its banner).
    public init(plan: LibraryUpdatePlan, apply: @escaping @MainActor (LibraryUpdatePlan, [String: Set<String>]) async -> Void) {
        self.plan = plan; applying = apply
        if let first = plan.components.first { select(first.id) }
    }
    /// A review still scanning (`finish(_:)` or `fail(_:)` ends it).
    public init(apply: @escaping @MainActor (LibraryUpdatePlan, [String: Set<String>]) async -> Void) { applying = apply; state = .scanning }
    /// The scan found `plan`: its review, or `.upToDate` when no component has a listed change or drawing update.
    public func finish(_ plan: LibraryUpdatePlan) {
        guard state == .scanning else { return }
        guard plan.components.contains(where: { !$0.changes.isEmpty || !$0.drawing.isEmpty }) else { self.plan = plan; state = .upToDate; return }
        self.plan = plan; state = .review
        if let first = plan.components.first { select(first.id) }
    }
    public func fail(_ message: String) { if state == .scanning { state = .failed(message) } }
    public convenience init(plan: LibraryUpdatePlan, viewer: SheetViewer) {
        self.init(plan: plan) { await viewer.applyLibraryUpdate($0, skipping: $1) }
    }
    isolated deinit { building?.cancel() }

    public var component: LibraryUpdatePlan.Component? { plan?.components.first { $0.id == selected } }
    /// Shows `id`'s review: its symbol scenes (built once off the main actor, then cached) and its footprints (loading again).
    public func select(_ id: String) {
        guard id != selected, let component = plan?.components.first(where: { $0.id == id }) else { return }
        selected = id
        building?.cancel(); building = nil
        for (preview, footprint) in [(footprintBefore, component.footprintBefore), (footprintAfter, component.footprintAfter)] {
            if let resolved = footprint?.resolved { preview.load(resolved.entry, resolver: resolved.resolver) } else { preview.cancel() }
        }
        if let cached = scenes[id] { show(cached); return }
        before = nil; after = nil; revision += 1
        let theme = DisplaySettings.theme
        building = Task { [weak self] in
            let built = await Task.detached { () -> (before: PCBScene, after: PCBScene) in
                func scene(_ part: (fragment: Schematic, fonts: [SchematicFont])) -> PCBScene {
                    CatalogPreviewViewer.framed(SchematicSceneBuilder.build(part.fragment, fonts: part.fonts, theme: theme), symbol: true, paper: theme.paper)
                }
                return (scene(component.before), scene(component.after))
            }.value
            guard let self, !Task.isCancelled, selected == id else { return }
            scenes[id] = built; show(built)
        }
    }
    private func show(_ built: (before: PCBScene, after: PCBScene)) {
        before = built.before; after = built.after; revision += 1
        beforeControls.fitAll = true; afterControls.fitAll = true
    }

    public func isChecked(_ change: String, of component: String) -> Bool { !(unchecked[component]?.contains(change) ?? false) }
    public func toggle(_ change: String, of component: String) { unchecked[component, default: []].formSymmetricDifference([change]) }
    /// Select all (`true`) or Select none for the selected component.
    public func checkAll(_ on: Bool) { if let component { unchecked[component.id] = on ? [] : Set(component.changes.map(\.id)) } }
    /// Every component's changes.
    public var total: Int { (plan?.components ?? []).reduce(0) { $0 + $1.changes.count } }
    public var checked: Int { total - unchecked.values.reduce(0) { $0 + $1.count } }
    public var applyTitle: String { checked == 0 ? "Update Drawings Only" : "Apply \(checked) Change\(checked == 1 ? "" : "s")" }
    /// What Apply leaves as on the sheet (`ProjectSession.updateFromLibrary(_:skipping:as:)`).
    public var skipping: [String: Set<String>] { unchecked.filter { !$0.value.isEmpty } }

    /// The checked changes applied (a refusal shows in the banner of `applying`); the caller then closes the sheet.
    public func apply() async {
        guard !busy, let plan else { return }
        busy = true
        await applying(plan, skipping)
        busy = false
    }
    /// Stops the scene build and the footprint previews (the sheet closed).
    public func close() async {
        building?.cancel(); building = nil
        await footprintBefore.close(); await footprintAfter.close()
    }
}
