import SwiftUI
import SwiftiumModel

/// The rows name native PCB layers; the outline is a separate generated contour.
struct GerberLayerSelectionView: View {
    let boards: [GerberBoardLayers]
    @Binding var settings: OutputGenerationSettings

    var body: some View {
        Section("Layers to plot") {
            Text(settings.gerberLayers == nil ? "Using the job’s category defaults. Click a layer to save an explicit selection." : "Only checked layers will be plotted for each PCB.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("All Layers") { replaceWithCurrentLayers() }
                Button("Use Category Defaults") { settings.gerberLayers = nil }
            }.disabled(boards.isEmpty)
            ForEach(boards, id: \.board) { board in
                VStack(alignment: .leading, spacing: 0) {
                    Text(board.board).font(.headline).textSelection(.enabled).padding(.vertical, 8)
                    ForEach(GerberLayer.Group.allCases, id: \.self) { group in
                        let layers = board.layers.filter { $0.group == group }
                        if !layers.isEmpty {
                            HStack {
                                Text(group.rawValue).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Spacer()
                                Button("All") { set(layers, on: true, board: board) }
                                Button("None") { set(layers, on: false, board: board) }
                            }.font(.caption).padding(.vertical, 6)
                            ForEach(layers) { layer in
                                Toggle(isOn: Binding(get: { includes(layer, board: board) }, set: { set([layer], on: $0, board: board) })) {
                                    Text(layer.name + (layer.number.map { " (\($0))" } ?? "")).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .toggleStyle(InspectorCheckboxStyle())
                                .padding(.vertical, 5)
                                .accessibilityIdentifier("gerber-layer-" + board.board + "-" + String(describing: layer.id))
                                Divider()
                            }
                        }
                    }
                }
            }
            if let saved = settings.gerberLayers {
                let unavailable = saved.filter { selection in
                    guard let board = boards.first(where: { $0.board == selection.board }) else { return true }
                    return !Set(selection.layers).isSubset(of: Set(board.layers.map(\.id)))
                }
                if !unavailable.isEmpty {
                    Text("Saved choices no longer available: " + unavailable.map(\.board).joined(separator: ", ") + ". Use All Layers or Category Defaults to replace them.")
                        .font(.caption).foregroundStyle(.red)
                }
            }
            Text("Copper numbers follow stack order; mechanical numbers identify mechanical layers. Board profile exports the saved outline. If an existing export contains now-excluded layers, choose a fresh destination to preserve those files.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private func includes(_ layer: GerberLayer, board: GerberBoardLayers) -> Bool {
        guard let selected = settings.gerberLayers else { return settings.gerberDefaultIncludes(layer) }
        return selected.first { $0.board == board.board }?.layers.contains(layer.id) == true
    }
    private func replaceWithCurrentLayers() {
        settings.gerberLayers = boards.map { .init(board: $0.board, layers: $0.layers.map(\.id)) }
    }
    private func set(_ layers: [GerberLayer], on: Bool, board: GerberBoardLayers) {
        if settings.gerberLayers == nil {
            settings.gerberLayers = boards.map { .init(board: $0.board, layers: $0.layers.filter(settings.gerberDefaultIncludes).map(\.id)) }
        }
        if settings.gerberLayers?.contains(where: { $0.board == board.board }) == false {
            settings.gerberLayers?.append(.init(board: board.board, layers: []))
        }
        guard let index = settings.gerberLayers?.firstIndex(where: { $0.board == board.board }) else { return }
        var chosen = Set(settings.gerberLayers![index].layers)
        if on { chosen.formUnion(layers.map(\.id)) } else { chosen.subtract(layers.map(\.id)) }
        // Keep unknown saved IDs visible to validation until the user explicitly resets the selection.
        let known = board.layers.map(\.id).filter(chosen.contains)
        settings.gerberLayers![index].layers = known + Array(chosen.subtracting(board.layers.map(\.id)))
    }
}
