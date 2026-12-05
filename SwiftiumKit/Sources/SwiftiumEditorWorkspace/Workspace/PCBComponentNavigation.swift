import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorSchematic
import SwiftiumEditorPCB

extension BoardViewModel {
    public var hasPCBForSelectedPart: Bool {
        guard let tab = selectedTab, let viewer = viewers[tab], viewer.selection.count == 1,
              let id = viewer.selection.first, viewer.schematic?.nodes[id]?.record == .component,
              let project = projects.first(where: { $0.url == tab.project }) else { return false }
        return project.references.contains { $0.kind == "pcbdoc" }
    }
    public var canShowInPCB: Bool {
        guard hasPCBForSelectedPart, acceptsDocumentActions, !isLoading, !locatingPCBComponent,
              let tab = selectedTab, viewers[tab]?.draft == nil,
              let project = projects.first(where: { $0.url == tab.project }) else { return false }
        return project.snapshot != nil && project.compileFailure == nil
    }
    public func showSelectedPartInPCB() {
        guard canShowInPCB, let source = selectedTab, let viewer = viewers[source], let id = viewer.selection.first,
              let project = projects.first(where: { $0.url == source.project }), let snapshot = project.snapshot,
              let instance = Self.instance(of: source, in: snapshot.compiled) else { return }
        let selected = snapshot.compiled.components.filter { $0.id == id && (instance == nil || $0.instance == instance) }
        guard !selected.isEmpty else { error = "The selected part is not in the current compile."; return }
        let references = Set(selected.map { $0.reference.uppercased() })
        let siblings = snapshot.compiled.components.filter { references.contains($0.reference.uppercased()) }
        let directPaths = Set(selected.map { $0.uniqueIDPath.uppercased() })
        let paths = Set(siblings.map { $0.uniqueIDPath.uppercased() })
        let linked = Set(selected.compactMap(\.pcbUniqueID).filter { !$0.isEmpty })
        let unit = EditorSettings.unit()
        let boards = project.references.filter { $0.kind == "pcbdoc" }
        pcbNavigationTask?.cancel()
        let run = UUID(); pcbNavigationRun = run; locatingPCBComponent = true
        pcbNavigationTask = Task {
            defer { if pcbNavigationRun == run { locatingPCBComponent = false } }
            do {
                var destinations: [PCBComponentDestination] = []
                for reference in boards {
                    try Task.checkCancellation()
                    guard reference.status == .found, let tab = DocumentTab(project: project.url, reference: reference) else {
                        throw CommandError.refused(reason: "Resolve the project's PCB references before choosing a footprint.")
                    }
                    let editor = try await project.session.pcb(at: tab.path), version = await editor.current.token
                    let board = try await project.session.board(at: tab.path)
                    let found = try await cancellableDetached {
                        let live = board.components.ids.compactMap { id in board.components[id].map { (id: id, value: $0) } }
                        let exact = live.filter { directPaths.contains($0.value.sourceUniqueID.uppercased()) }
                        let sibling = live.filter { paths.contains($0.value.sourceUniqueID.uppercased()) }
                        let main = snapshot.pcb?.path == tab.path
                        let candidates: [(id: ComponentID, value: Component)]
                        if !exact.isEmpty { candidates = exact }
                        else if !sibling.isEmpty { candidates = sibling }
                        else if main && !linked.isEmpty { candidates = live.filter { $0.value.sourceUniqueID.isEmpty && linked.contains($0.value.uniqueID) } }
                        else { candidates = live.filter { $0.value.sourceUniqueID.isEmpty && references.contains($0.value.designator.uppercased()) } }
                        return candidates.map { row in
                            PCBComponentDestination(tab: tab, component: row.id, version: version, reference: row.value.designator,
                                position: "\(PropertyFormat.length(row.value.x, unit)) · \(PropertyFormat.length(row.value.y, unit))")
                        }
                    }
                    guard await editor.current.token == version else { throw CommandError.refused(reason: "The PCB changed while finding the footprint.") }
                    destinations += found
                }
                guard try await project.session.snapshot(variant: project.selectedVariant).id == snapshot.id else { return }
                guard !Task.isCancelled, pcbNavigationRun == run, selectedTab == source, viewer.selection == [id],
                      projects.first(where: { $0.url == project.url })?.session === project.session,
                      projects.first(where: { $0.url == project.url })?.snapshot?.id == snapshot.id else { return }
                var seen: Set<ComponentID> = []
                destinations = destinations.filter { seen.insert($0.component).inserted }
                guard !destinations.isEmpty else { error = "No PCB footprint matches the selected part's identity."; return }
                let request = PCBComponentNavigationRequest(project: project.url, snapshot: snapshot.id, destinations: destinations)
                if destinations.count == 1 { await navigate(to: destinations[0], request: request) }
                else { pcbNavigation = request }
            } catch is CancellationError {
            } catch { if pcbNavigationRun == run { self.error = navigationMessage(error) } }
        }
    }
    public func choosePCBComponent(_ destination: PCBComponentDestination, request: PCBComponentNavigationRequest) {
        guard pcbNavigation?.id == request.id else { return }
        pcbNavigation = nil
        pcbNavigationTask = Task { await navigate(to: destination, request: request) }
    }
    private func navigate(to destination: PCBComponentDestination, request: PCBComponentNavigationRequest) async {
        guard acceptsDocumentActions, let project = projects.first(where: { $0.url == request.project }), project.snapshot?.id == request.snapshot else { return }
        do {
            let editor = try await project.session.pcb(at: destination.tab.path)
            guard await editor.current.token == destination.version else { throw CommandError.refused(reason: "The footprint changed. Choose Show in PCB again.") }
            open(destination.tab)
            guard let viewer = pcbViewers[destination.tab] else { return }
            await viewer.waitUntilLoaded()
            guard !Task.isCancelled, selectedTab == destination.tab, projects.first(where: { $0.url == request.project })?.snapshot?.id == request.snapshot,
                  await editor.current.token == destination.version, viewer.model?.components.contains(destination.component) == true else { return }
            // A footprint is inspected in 2D; variant fitting and the 3D body's visibility remain unchanged.
            viewer.showing3D = false
            viewer.select(.component(destination.component))
            guard let overlay = viewer.controls.selection else {
                error = "The matched footprint has no 2D copper artwork to frame."; return
            }
            let layers = Set(overlay.shapes.compactMap { $0.layer.pcb })
            viewer.controls.hiddenLayers.subtract(layers); viewer.controls.singleLayer = .off
            if let layer = viewer.model?.components[destination.component]?.layer { viewer.controls.currentLayer = layer }
            viewer.controls.focus += 1
        } catch is CancellationError {
        } catch { self.error = navigationMessage(error) }
    }
    private func navigationMessage(_ error: any Error) -> String {
        if let command = error as? CommandError, case let .refused(reason) = command { return reason }
        return String(describing: error)
    }
}
