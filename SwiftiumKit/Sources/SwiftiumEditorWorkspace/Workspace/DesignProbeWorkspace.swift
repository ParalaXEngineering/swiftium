import Foundation
import Observation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorSchematic

/// One transient query workspace. Documents and geometry remain owned by the shared sessions.
@MainActor @Observable public final class DesignProbeWorkspace {
    public struct Group: Identifiable {
        public let state: BoardViewModel.ProbeState
        public var roots: Set<SchematicNodeID> = []
        public var id: URL { state.project }
    }
    public let original: BoardViewModel.ProbeState?
    public var dialog: FindSimilarDialog?
    public var componentSelection: FindSimilar.ComponentSelection?
    public private(set) var groups: [Group]
    public private(set) var busy = false
    public private(set) var message: String?
    public private(set) var filtered = false
    public private(set) var prepared = true
    public private(set) var revision = 0
    private var generation = 0
    private var initialRules: [FindSimilar.Rule] = []
    private var initialScope = FindSimilarDialog.Scope.current
    private var initialSelection: FindSimilar.ComponentSelection?
    public private(set) var publishedKey: CriteriaKey?
    public var showsCriteria: Bool { original == nil || componentSelection != nil }
    public var canUseGroups: Bool { !busy && prepared && publishedKey == key }
    public init(state: BoardViewModel.ProbeState) {
        original = state
        if state.probe.components.isEmpty { groups = [.init(state: state)] }
        else {
            let selection = FindSimilar.ComponentSelection(references: state.probe.components)
            componentSelection = selection; initialSelection = selection; groups = [.init(state: state)]; prepared = false; filtered = true
        }
    }
    public init(dialog: FindSimilarDialog) {
        original = nil; self.dialog = dialog; groups = []; initialRules = dialog.rules; initialScope = dialog.scope
    }
    public var count: Int {
        let components = groups.reduce(0) { $0 + $1.state.probe.components.count }
        return componentSelection != nil && components > 0 ? components : dialog?.matches.count ?? 0
    }
    public struct CriteriaKey: Equatable { public var scope: String; public var rules: [FindSimilar.Rule]; public var components: FindSimilar.ComponentSelection? }
    public var key: CriteriaKey? {
        guard showsCriteria else { return nil }
        return .init(scope: (dialog?.scope ?? .project).rawValue, rules: dialog?.rules ?? [], components: componentSelection)
    }
    public func prepare(_ model: BoardViewModel) async {
        guard dialog == nil, componentSelection != nil, let original,
              let project = model.projects.first(where: { $0.url == original.project }) else { return }
        defer { prepared = true }
        do {
            let snapshot = try await project.session.snapshot(variant: project.selectedVariant)
            let objects = try await project.session.similarProbeObjects(for: snapshot, components: Set(componentSelection?.references ?? []))
            guard !Task.isCancelled, model.projects.first(where: { $0.url == project.url })?.session === project.session else { return }
            let selected = objects
            guard let seed = selected.first,
                  let tab = project.references.compactMap({ DocumentTab(project: project.url, reference: $0) }).first(where: { DocumentStore.locator($0.path) == DocumentStore.locator(seed.match.path) }) else { return }
            let dialog = FindSimilarDialog(tab: tab, seed: seed)
            // Only common comparison values are offered for a multi-part seed; identity remains its exact physical references.
            dialog.rules = seed.rules.filter { rule in selected.allSatisfy { object in object.rules.contains { $0.key == rule.key && $0.value == rule.value } } }
            dialog.scope = .project
            initialRules = dialog.rules; initialScope = dialog.scope; self.dialog = dialog
            if snapshot.id == original.compile, componentSelection == initialSelection {
                groups = [.init(state: original, roots: Set(selected.compactMap { if case let .node(id) = $0.match.id { id } else { nil } }))]
                dialog.showWorkspaceMatches(selected.map(\.match)); publishedKey = key
            }
        } catch { message = "Criteria unavailable: \(error)" }
    }
    public func refresh(_ model: BoardViewModel) async {
        guard showsCriteria, prepared, let owner = dialog?.tab.project ?? original?.project else { return }
        if dialog?.scope != .open, publishedKey == key, groups.allSatisfy({ group in model.projects.first { $0.url == group.state.project }?.snapshot?.id == group.state.compile }) { return }
        generation += 1; let run = generation, requestedKey = key
        busy = true; message = nil
        defer { if generation == run { busy = false } }
        do {
            if publishedKey != nil { try await Task.sleep(for: .milliseconds(80)) }
            let scope = dialog?.scope ?? .project, rules = dialog?.rules ?? [], selection = componentSelection
            let projects = model.projects.filter { $0.url == owner || scope == .open }
            var next: [Group] = [], matches: [FindSimilar.Match] = []
            for project in projects {
                try Task.checkCancellation()
                let paths: Set<String>?
                switch scope {
                case .project: paths = nil
                case .open: paths = Set(model.tabs.filter { $0.project == project.url && $0.kind == .schematic }.map { DocumentStore.locator($0.path) })
                default: paths = dialog.map { Set([DocumentStore.locator($0.tab.path)]) } ?? []
                }
                if paths?.isEmpty == true { continue }
                var querySelection = selection
                if project.url != owner, let selection {
                    if selection.mode == .same { continue }
                    if selection.mode == .different {
                        let references = (project.compiled?.components.map(\.reference) ?? []) + (project.compiled?.pcb?.components.map(\.designator) ?? [])
                        if references.isEmpty { continue }
                        querySelection = .init(references: references, mode: .same)
                    }
                }
                let result = try await project.session.similarProbe(rules, paths: paths, variant: project.selectedVariant, components: querySelection)
                guard model.projects.first(where: { $0.url == project.url })?.session === project.session else { throw CancellationError() }
                let ids = Set(result.matches.compactMap { if case let .node(id) = $0.id { id } else { nil } })
                let references = querySelection.flatMap { $0.mode == .any ? nil : Set($0.references) }
                let excluding = querySelection?.mode == .different
                let state = BoardViewModel.ProbeState(project: project.url, variant: project.selectedVariant, probe: result.probe,
                    requested: .now, compile: result.snapshot,
                    query: { try? $0.probe(objects: ids, componentReferences: references, excludingComponents: excluding) },
                    bomLines: original?.project == project.url ? original?.bomLines ?? [] : [])
                next.append(.init(state: state, roots: ids)); matches += result.matches
            }
            guard !Task.isCancelled, generation == run, key == requestedKey else { return }
            guard next.allSatisfy({ group in model.projects.first { $0.url == group.state.project }?.snapshot?.id == group.state.compile }) else { throw ProbeSearch.Error.staleSnapshot }
            groups = next; publishedKey = requestedKey; dialog?.showWorkspaceMatches(matches); filtered = true
        } catch is CancellationError {
        } catch ProbeSearch.Error.staleSnapshot {
            // The session compiled ahead of the published snapshot: keep the spinner and no key, so the publish (which re-keys the
            // view's task) retries. ponytail: no publish within 3 s ends the spin with a message; any criteria change retries.
            guard generation == run, key == requestedKey, !Task.isCancelled else { return }
            publishedKey = nil
            try? await Task.sleep(for: .seconds(3))
            guard generation == run, !Task.isCancelled else { return }
            message = "The design changed; change a criterion to search again."
        } catch {
            guard generation == run, key == requestedKey, !Task.isCancelled else { return }
            groups = []; dialog?.showWorkspaceMatches([]); publishedKey = requestedKey; filtered = true; message = String(describing: error)
        }
    }
    public func resolveOriginal(_ model: BoardViewModel) async {
        guard !showsCriteria, let original, let project = model.projects.first(where: { $0.url == original.project }), let snapshot = project.snapshot else { return }
        if groups.first?.state.compile == snapshot.id { return }
        let result = try? await cancellableDetached { original.query(snapshot.compiled) }
        guard !Task.isCancelled, model.projects.first(where: { $0.url == project.url })?.snapshot?.id == snapshot.id else { return }
        guard let probe = result else { groups = []; message = "The original selection is no longer present."; return }
        groups = [.init(state: .init(id: original.id, project: project.url, variant: project.selectedVariant, probe: probe,
            requested: original.requested, compile: snapshot.id, query: original.query, bomLines: original.bomLines))]
    }
    public func reset(_ model: BoardViewModel) {
        generation += 1; revision += 1; busy = false; message = nil
        dialog?.rules = initialRules; dialog?.scope = initialScope; componentSelection = initialSelection
        publishedKey = nil
        if !showsCriteria { Task { await resolveOriginal(model) } }
    }
    public func clear() {
        componentSelection?.mode = .any
        dialog?.rules = dialog?.rules.map { var rule = $0; rule.mode = .any; return rule } ?? []
    }
}

extension BoardViewModel {
    /// A matching object's destination is qualified by its document and compiled instance, never just a sheet name.
    @discardableResult public func focusSimilar(_ tile: NetProbe.Tile, state: ProbeState, roots: Set<SchematicNodeID>? = nil) -> Bool {
        guard let project = projects.first(where: { $0.url == state.project }), let snapshot = project.snapshot,
              snapshot.isCurrent(state.compile) else { error = "The design changed; wait for the current matches."; return false }
        if tile.kind == .sheet {
            guard let document = tile.schematicObjects.first?.document,
                  let path = snapshot.sheets.first(where: { $0.document == document })?.path,
                  var tab = project.references.compactMap({ DocumentTab(project: project.url, reference: $0) }).first(where: { $0.path == path }) else { return false }
            if let instance = tile.instance, snapshot.compiled.instances.indices.contains(instance),
               let copy = SheetCopy(snapshot.compiled.instances[instance]) { tab = DocumentTab(copy: copy, of: tab) }
            open(tab)
            viewers[tab]?.applyFindSimilar(Set(tile.schematicObjects).intersection(roots ?? Set(tile.schematicObjects)), select: true, clear: true, zoom: true, mask: false)
        } else {
            guard let main = project.session.mainPCB?.path,
                  let tab = project.references.compactMap({ DocumentTab(project: project.url, reference: $0) }).first(where: { $0.kind == .pcb && $0.path == main }),
                  let pcb = snapshot.compiled.pcb else { return false }
            let primitives = Set(tile.pcbObjects)
            let parts = pcb.components.filter { component in
                pcb.componentPrimitives[component.geometryKey]?.contains(where: primitives.contains) == true
            }.map { BomTable.DesignSelection.Component(uniqueID: $0.uniqueID, designator: $0.designator) }
            open(tab); pcbViewers[tab]?.mirror(components: parts); pcbViewers[tab]?.controls.focus += 1
        }
        return true
    }
}

extension BoardViewModel {
    /// The Design Probe's BomDoc and Variant Manager cards of a component probe, from the probe's own compile and off the main
    /// actor (`ProjectSession.probeDestinations`); nil for a net probe or once that compile is no longer the project's (the
    /// refreshed probe asks again).
    public func probeDestinations(of state: ProbeState) async throws -> ProbeDestinations? {
        guard !state.probe.components.isEmpty, let project = projects.first(where: { $0.url == state.project }),
              let snapshot = project.snapshot, snapshot.isCurrent(state.compile) else { return nil }
        // A failed, other-variant or pre-edit compile would show stale rows or fitting.
        if let refusal = compileRefusal(state.project) { throw DestinationRefusal(description: refusal) }
        return try await project.session.probeDestinations(state.probe.components, in: snapshot)
    }
    public struct DestinationRefusal: Error, CustomStringConvertible { public let description: String }

    /// Card navigation needs the probe's compile to be the project's current one (`compileRefusal`); else why not.
    private func destinationRefusal(_ state: ProbeState) -> String? {
        if let refusal = compileRefusal(state.project) { return refusal }
        return projects.first(where: { $0.url == state.project })?.snapshot?.isCurrent(state.compile) == true ? nil : "The design changed; wait for the current matches."
    }

    /// A BOM card: the BOM tab, its filter cleared, the line selected and centred once the table has it (`BomViewState.reveal`).
    /// The line is found again by ID and catalog identity in the tab's lines joined with the card's compile (`applyBomReveal`).
    @discardableResult public func show(_ row: ProbeDestinations.BomRow, of state: ProbeState) -> Bool {
        if let refusal = destinationRefusal(state) { error = refusal; return false }
        guard let project = projects.first(where: { $0.url == state.project }),
              let tab = project.references.compactMap({ DocumentTab(project: project.url, reference: $0) }).first(where: { $0.kind == .bom && $0.path == row.bom }) else { return false }
        bomView.query = ""; bomView.reveal = nil
        pendingBomReveal = (tab, row, state.compile)
        open(tab)
        applyBomReveal()
        return true
    }

    /// A Variant Manager card: its row (this sheet copy's part) selected and centred, as BOM Show in Variant Manager does.
    @discardableResult public func show(_ row: ProbeDestinations.VariantRow, of state: ProbeState) -> Bool {
        if let refusal = destinationRefusal(state) { error = refusal; return false }
        variantViewStates[state.project, default: .init()].selection = row.id
        variantViewStates[state.project, default: .init()].reveal = row.id
        open(DocumentTab(variantsOf: state.project))
        return true
    }
}

extension BoardViewModel {
    /// A placed part's footprint as the project's main PCB draws it (the Design Probe's component primitives, without the
    /// designator/comment strings that would cover the pads); nil when no PCB component has the designator.
    public func placedFootprint(_ designator: String, in projectURL: URL) async -> [PCBSceneObject]? {
        guard !designator.isEmpty, let project = projects.first(where: { $0.url == projectURL }), let pcb = project.compiled?.pcb,
              let path = project.session.mainPCB?.path else { return nil }
        // ponytail: matched by PCB designator; a channel copy's physical designator is the PCB's own, which the modal shows.
        let refs = Set(pcb.components.filter { $0.designator.caseInsensitiveCompare(designator) == .orderedSame }
            .flatMap { pcb.componentPrimitives[$0.geometryKey] ?? [] })
        guard !refs.isEmpty, let scene = try? await project.session.pcbScene(at: path).scene else { return nil }
        let objects = await Task.detached(priority: .userInitiated) {
            scene.objects.filter { object in
                guard let ref = object.identity.pcb, refs.contains(ref) else { return false }
                if case .text = object.geometry { return false }
                return ref.kind != .texts // stroke text is drawn as tracks
            }
        }.value
        return objects.isEmpty ? nil : objects
    }
}
