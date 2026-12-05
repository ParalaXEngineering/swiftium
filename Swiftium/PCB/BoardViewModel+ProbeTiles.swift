import CoreGraphics
import SwiftiumDerived
import SwiftiumEditorWorkspace
import SwiftiumRender
import SwiftiumSession

/// The app part of the Net Probe tiles: `NetProbeRenderer` draws them and frames their camera.
extension BoardViewModel {
    /// At launch: `tileRenderer` draws with `NetProbeRenderer` through `probeView`.
    static func installProbeTiles() {
        tileRenderer = { scene, tile, width, height, palette, paper in
            let view = probeView(tile, width: width, height: height)
            return try? NetProbeRenderer.image(scene: scene, highlight: tile.identities, layer: tile.layer, view: view, width: width, height: height, componentArtwork: tile.side != nil, planes: tile.planes,
                                               palette: palette, paper: paper)
        }
    }

    /// The camera of a tile image (the Find column maps match bounds through it).
    nonisolated static func probeView(_ tile: NetProbe.Tile, width: Int, height: Int) -> PCBViewState {
        NetProbeRenderer.view(tile.bounds, width: width, height: height, minimumSpan: tile.kind == .sheet ? 10_000_000 : 3_000_000)
    }
}
