import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession

/// Export View as PDF/SVG: the values of the PCB view shown when the command ran, rendered by the app (Editor targets never import Render).
public struct ViewExportRequest: Identifiable, Sendable {
    public enum Content: Sendable {
        /// The 2D canvas: the shown scene, its side/layer state, palette, opacity and the realistic board area.
        case flat(scene: PCBScene, view: PCBViewState, palette: PCBPalette, opacity: Double, boardRings: [[ScenePoint]]?)
        /// The 3D canvas: the input the shown scene was built from (nil while it loads or is replaced; the stack rows live on the GPU, so
        /// the scene is built again), with the camera and hidden rows/bodies.
        case solid(input: PCB3DInput?, view: PCB3DViewState, hiddenLayers: Set<PcbLayer>, hiddenBodies: Set<UInt32>)
    }
    public let id = UUID()
    public let boardName: String
    public let content: Content
    /// 3D only: the canvas size shown (the page takes its aspect) and its Explode setting (vector 3D has none).
    public let canvasSize: CGSize
    public let explode: Double
    public init(boardName: String, content: Content, canvasSize: CGSize = .zero, explode: Double = 0) {
        self.boardName = boardName; self.content = content; self.canvasSize = canvasSize; self.explode = explode
    }
    /// The side shown.
    public var bottom: Bool {
        switch content {
        case let .flat(_, view, _, _, _): view.flipped
        case let .solid(_, view, _, _): view.showsBottom
        }
    }
    /// Why this view cannot be exported as vector (3D: the vector page needs the straight orthographic top or bottom view and no
    /// Explode), nil when it can.
    public var refusal: String? {
        guard case let .solid(input, view, _, _) = content else { return nil }
        if input == nil { return "Wait for the 3D view to finish loading" }
        if explode != 0 { return "Set Explode to 0 to export" }
        return view.isStraightOrthographic ? nil : "Use Orthographic Top View without tilting to export"
    }
    /// The 3D page in points: the canvas aspect with the longer side 1600 (4:3 when the size is unknown), the shorter side at least 32.
    public var solidPage: (width: Int, height: Int) {
        let w = canvasSize.width, h = canvasSize.height
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return (1600, 1200) }
        let short = max(32, Int((1600 * min(w, h) / max(w, h)).rounded()))
        return w >= h ? (1600, short) : (short, 1600)
    }
    /// Default file name without extension.
    public var fileName: String { "\(boardName)-\(content.isSolid ? "3D-" : "")\(bottom ? "Bottom" : "Top")" }
}

extension ViewExportRequest.Content {
    var isSolid: Bool { if case .solid = self { true } else { false } }
}

extension BoardViewModel {
    public var canExportView: Bool {
        acceptsDocumentActions && !isLoading && selectedTab.flatMap { pcbViewers[$0] }.map { $0.board != nil } == true
    }
    public func beginViewExport() {
        guard canExportView, let tab = selectedTab, let viewer = pcbViewers[tab], let board = viewer.board else { return }
        let name = URL(filePath: tab.path).deletingPathExtension().lastPathComponent
        if viewer.showing3D {
            viewExport = .init(boardName: name, content: .solid(input: viewer.board3D.finishedInput, view: viewer.board3D.view,
                                                                hiddenLayers: viewer.controls.hiddenLayers, hiddenBodies: viewer.hiddenBodies3D),
                                canvasSize: viewer.board3D.canvasSize, explode: viewer.board3D.explode)
        } else {
            viewExport = .init(boardName: name, content: .flat(scene: board.scene, view: viewer.controls.layerView, palette: viewer.controls.palette,
                                                               opacity: viewer.controls.opacity, boardRings: viewer.controls.boardRings))
        }
    }
}
