import SwiftiumDerived
import SwiftiumEditor
import SwiftiumRender
import SwiftiumEditorPCB

/// The app part of `PcbViewer`: its pick chooser thumbnails and Properties previews, drawn as Net Probe tiles draw a net.
extension PcbViewer {
    /// At launch: `thumbnails` draws with `NetProbeRenderer` (package timing tests install the same function), and so do the sheet
    /// and schematic library chooser rows (`PickChoice.sheetThumbnails`, a sheet tile framed on the object).
    static func installThumbnails() {
        thumbnails = { NetProbeRenderer.thumbnail($0, in: $1, current: $2, palette: $3, flipped: $4, pixels: $5, component: $6) }
        PickChoice.sheetThumbnails = { scene, lit, paper, pixels in
            guard !Task.isCancelled else { return nil }
            var b = SceneBounds.empty
            for object in scene.objects where lit.contains(object.identity) { for p in object.geometry.boundsCorners { b.include(p) } }
            guard !b.isEmpty, [b.minX, b.minY, b.maxX, b.maxY].allSatisfy({ $0.isFinite && abs($0) < 0x1p62 }) else { return nil }
            let box = BoundingBox(minX: Int64(b.minX.rounded(.down)), minY: Int64(b.minY.rounded(.down)), maxX: Int64(b.maxX.rounded(.up)), maxY: Int64(b.maxY.rounded(.up)))
            // At least 200 mil across, so a junction or a short wire shows its surroundings.
            let view = NetProbeRenderer.view(box, width: pixels, height: pixels, padding: 0.25, minimumSpan: 2_000_000)
            return try? NetProbeRenderer.image(scene: scene, highlight: lit, layer: nil, view: view, width: pixels, height: pixels, paper: paper)
        }
    }
}
