import CoreGraphics
import SwiftiumEditorWorkspace
import SwiftiumRender
import SwiftiumSTEP

/// The app part of `OutputsModel`: `CoreGraphicsPCBRenderer` plots its PDFs and preview layers, `STEPModelLoader` writes its STEP files.
extension OutputsModel {
    /// At launch: the runner's PDF pages and the layer previews draw with `CoreGraphicsPCBRenderer`.
    static func installRenderers() {
        pdfRenderer = { try CoreGraphicsPCBRenderer.pdf(pages: $0) }
        stepWriter = STEPModelLoader.boardFile
        layerRenderer = { scene, view, width, height, palette in
            var style = PCBRenderStyle(palette: palette); style.opacity = 1
            return try? CoreGraphicsPCBRenderer.image(scene: scene, view: view, width: width, height: height, style: style)
        }
    }
}
