import CoreGraphics
import SwiftiumDerived
import SwiftiumEditorWorkspace
import SwiftiumRender

/// What the app installs at launch (`BoardViewModel.installProbeTiles()` in `Swiftium/PCB/BoardViewModel+ProbeTiles.swift`):
/// Net Probe tiles draw with `NetProbeRenderer`; without it a tile has no image. Package tests install the same closure.
@MainActor func installTestTileRenderer() {
    BoardViewModel.tileRenderer = { scene, tile, width, height, palette, paper in
        let view = NetProbeRenderer.view(tile.bounds, width: width, height: height, minimumSpan: tile.kind == .sheet ? 10_000_000 : 3_000_000)
        return try? NetProbeRenderer.image(scene: scene, highlight: tile.identities, layer: tile.layer, view: view, width: width, height: height, componentArtwork: tile.side != nil, planes: tile.planes,
                                           palette: palette, paper: paper)
    }
}
