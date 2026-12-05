import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumEditorWorkspace
import SwiftiumModel
import Testing

private func solid(loaded: Bool = true, view: PCB3DViewState = { var v = PCB3DViewState(); v.topView(bottom: false); return v }(),
                   canvas: CGSize = .zero, explode: Double = 0) -> ViewExportRequest {
    let input = loaded ? PCB3DInput(board: Board(), parameters: PCB3DParameters(), stepPayload: .success { _ in Data() }) : nil
    return ViewExportRequest(boardName: "B", content: .solid(input: input, view: view, hiddenLayers: [], hiddenBodies: []), canvasSize: canvas, explode: explode)
}

@Test func solidRefusalNamesTheFirstProblemInOrder() {
    var tilted = PCB3DViewState(); tilted.topView(bottom: false); tilted.elevation = 1
    #expect(solid().refusal == nil)
    #expect(solid(loaded: false, view: tilted, explode: 0.5).refusal == "Wait for the 3D view to finish loading")
    #expect(solid(view: tilted, explode: 0.5).refusal == "Set Explode to 0 to export")
    #expect(solid(view: tilted).refusal == "Use Orthographic Top View without tilting to export")
    #expect(ViewExportRequest(boardName: "B", content: .flat(scene: PCBScene(objects: [], layers: [], bounds: .init(minX: 0, minY: 0, maxX: 1, maxY: 1), document: DocumentID()),
                                                            view: PCBViewState(), palette: .realistic, opacity: 1, boardRings: nil)).refusal == nil)
}

@Test func solidPageTakesTheCanvasAspectWithTheLongerSide1600() {
    #expect(solid().solidPage == (1600, 1200))
    #expect(solid(canvas: .init(width: 800, height: 400)).solidPage == (1600, 800))
    #expect(solid(canvas: .init(width: 300, height: 600)).solidPage == (800, 1600))
    #expect(solid(canvas: .init(width: 10_000, height: 1)).solidPage == (1600, 32))
    #expect(solid(canvas: .init(width: CGFloat.infinity, height: 5)).solidPage == (1600, 1200))
}

@Test func fileNameAndSideFollowTheView() {
    var bottom = PCB3DViewState(); bottom.topView(bottom: true)
    #expect(solid().fileName == "B-3D-Top")
    #expect(solid(view: bottom).fileName == "B-3D-Bottom")
    #expect(solid(view: bottom).bottom)
}
