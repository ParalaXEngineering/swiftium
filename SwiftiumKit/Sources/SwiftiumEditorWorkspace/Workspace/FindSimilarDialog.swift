import Foundation
import Observation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
import SwiftiumModel
import SwiftiumSession

@MainActor @Observable public final class FindSimilarDialog: Identifiable {
    public enum Scope: String, CaseIterable { case current = "Current sheet", open = "Open documents", project = "Whole project", item = "Current item", library = "Whole library" }
    public let id = UUID()
    public let tab: DocumentTab
    public let seed: FindSimilar.Object
    public let scopes: [Scope]
    public var scope: Scope { didSet { if scope != oldValue { generation += 1; busy = false } } }
    public var rules: [FindSimilar.Rule] { didSet { countMatches() } }
    /// What the objects are loaded for (the view reloads on a change): the scope and the Kind the rules require.
    public struct LoadKey: Hashable { public var scope: Scope; public var kind: String? }
    public var loadKey: LoadKey { .init(scope: scope, kind: FindSimilar.requiredKind(rules)) }
    public private(set) var objects: [FindSimilar.Object] = []
    public private(set) var destinations: [String: DocumentTab] = [:]
    public private(set) var matches: [FindSimilar.Match] = []
    public private(set) var busy = false
    private var generation = 0
    public var message: String?
    public var select = true
    public var zoom = false
    public var mask = false
    public var clear = true
    public init(tab: DocumentTab, seed: FindSimilar.Object) {
        self.tab = tab; self.seed = seed; rules = seed.rules
        scopes = tab.kind == .library ? [.item, .library] : [.current, .open, .project]
        scope = scopes[0]
    }
    public func showWorkspaceMatches(_ matches: [FindSimilar.Match]) { self.matches = matches }
    private func countMatches() {
        do { matches = try FindSimilar.matches(objects, rules: rules); message = nil }
        catch { matches = []; message = String(describing: error) }
    }
    @ObservationIgnored public var loadCheckpoint: (@MainActor () async -> Void)?
    @discardableResult public func load(_ model: BoardViewModel) async -> Bool {
        generation += 1; let run = generation
        busy = true; defer { if run == generation { busy = false } }
        do {
            let loaded = try await model.similarObjects(self)
            await loadCheckpoint?()
            guard run == generation, !Task.isCancelled else { return false }
            objects = loaded.objects; destinations = loaded.destinations; countMatches(); return true
        } catch {
            guard run == generation, !Task.isCancelled else { return false }
            objects = []; destinations = [:]; matches = []; message = String(describing: error); return false
        }
    }
}

extension BoardViewModel {
    public var canFindSimilar: Bool {
        guard selectedTab != nil, findSimilar == nil else { return false }
        if let library = selectedTab.flatMap({ libraryViewers[$0] }) { return !library.selection.isEmpty && library.draft == nil && !library.isMutating }
        return selectedTab.flatMap { viewers[$0] }.map { !$0.selection.isEmpty && $0.draft == nil && !$0.isMutating } ?? false
    }
    public func beginFindSimilar() {
        guard canFindSimilar, let tab = selectedTab else { return }
        var seed: FindSimilar.Object?
        var candidates: [FindSimilar.Object] = []
        if let viewer = libraryViewers[tab], let library = viewer.library {
            seed = FindSimilar.objects(in: library, path: tab.path, item: viewer.selectedItem, selected: viewer.selection).first
        } else if let viewer = viewers[tab], let sheet = viewer.document ?? viewer.schematic {
            let compiled = viewer.netStyle.compiled
            if compiled == nil, viewer.selection.contains(where: { sheet.nodes[$0]?.record == .component }) {
                error = "Component matching needs the current project compile."; return
            }
            let instance: Int?
            if let compiled {
                guard let current = Self.instance(of: tab, in: compiled) else { return }
                instance = current
            } else { instance = nil }
            let objects = FindSimilar.objects(in: sheet, path: tab.path, compiled: compiled, instance: instance, selected: viewer.selection)
            for object in objects {
                guard case let .node(id) = object.match.id, viewer.selection.contains(id) else { continue }
                let parts = compiled?.components.filter { $0.id == id && (instance == nil || $0.instance == instance) } ?? []
                if let compiled, !parts.isEmpty {
                    candidates += parts.map { part in
                        let placed = compiled.instances[part.instance]
                        return object.effective(part, copy: placed.channel == nil ? nil : placed.path)
                    }
                } else { candidates.append(object) }
            }
            seed = candidates.first
        }
        if let seed {
            let dialog = FindSimilarDialog(tab: tab, seed: seed)
            if candidates.count > 1 { dialog.rules = seed.rules.filter { rule in candidates.allSatisfy { $0.rules.contains { $0.key == rule.key && $0.value == rule.value } } } }
            findSimilar = dialog
        }
    }
    public func similarObjects(_ dialog: FindSimilarDialog) async throws -> (objects: [FindSimilar.Object], destinations: [String: DocumentTab]) {
        let scope = dialog.scope
        if let viewer = libraryViewers[dialog.tab], let session = viewer.session {
            // A lazily opened library loads what the scope reads: the seed's item, or every item.
            let path = dialog.tab.path, item = scope == .item ? dialog.seed.match.item : nil
            let library = try await session.loadedLibrary(items: item.map { [$0] })
            let objects = try await cancellableDetached {
                try Task.checkCancellation()
                let objects = FindSimilar.objects(in: library, path: path, item: item)
                try Task.checkCancellation()
                return objects
            }
            return (objects, [:])
        }
        let initiating = projects.filter { $0.url == dialog.tab.project }
        let candidates = initiating + (scope == .open ? projects.filter { $0.url != dialog.tab.project } : [])
        var objects: [FindSimilar.Object] = [], destinations: [String: DocumentTab] = [:]
        var seen = Set<String>()
        for project in candidates {
            let session = project.session
            let paths: Set<String>?
            switch scope {
            case .project: paths = nil
            case .open: paths = Set(tabs.filter { $0.project == project.url && $0.kind == .schematic }.map { DocumentStore.locator($0.path) }).subtracting(seen)
            default: paths = [DocumentStore.locator(dialog.tab.path)]
            }
            let loaded = try await session.similarObjects(paths: paths, kind: dialog.loadKey.kind)
            for path in Set(loaded.map { DocumentStore.locator($0.match.path) }) {
                if path == DocumentStore.locator(dialog.tab.path) { destinations[path] = dialog.tab }
                else {
                    destinations[path] = tabs.first { $0.project == project.url && $0.kind == .schematic && DocumentStore.locator($0.path) == path }
                        ?? project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .schematic && DocumentStore.locator($0.path) == path }
                }
                seen.insert(path)
            }
            objects += loaded
        }
        return (objects, destinations)
    }
    public func runFindSimilar(_ dialog: FindSimilarDialog) async {
        guard await dialog.load(self), findSimilar === dialog, dialog.message == nil else { return }
        let groups = Dictionary(grouping: dialog.matches, by: { DocumentStore.locator($0.path) })
        if let viewer = libraryViewers[dialog.tab] {
            var byItem = Dictionary(grouping: dialog.matches.compactMap { m in m.item.map { ($0, m.id) } }, by: { $0.0 }).mapValues { Set($0.map(\.1)) }
            for object in dialog.objects { if let item = object.match.item, byItem[item] == nil { byItem[item] = [] } }
            viewer.applyFindSimilar(byItem, select: dialog.select, clear: dialog.clear, zoom: dialog.zoom, mask: dialog.mask)
        } else {
            for path in dialog.destinations.keys.sorted() {
                let matches = groups[path] ?? []
                // A sheet with no match is only cleared, and only when already open.
                guard let tab = dialog.destinations[path], !matches.isEmpty || tabs.contains(tab) else { continue }
                open(tab)
                let ids = Set(matches.compactMap { if case let .node(id) = $0.id { id } else { nil } })
                viewers[tab]?.applyFindSimilar(ids, select: dialog.select, clear: dialog.clear, zoom: dialog.zoom, mask: dialog.mask)
            }
            if tabs.contains(dialog.tab) { selectedTab = dialog.tab }
        }
    }
    public func jumpToSimilar(_ match: FindSimilar.Match, dialog: FindSimilarDialog) {
        if let item = match.item, let viewer = libraryViewers[dialog.tab] {
            selectedTab = dialog.tab; viewer.reveal(match.id, in: item)
        } else if case let .node(id) = match.id {
            guard let tab = dialog.destinations[DocumentStore.locator(match.path)] else { return }
            open(tab); viewers[tab]?.reveal(id)
        }
        findSimilar = nil
    }
}

