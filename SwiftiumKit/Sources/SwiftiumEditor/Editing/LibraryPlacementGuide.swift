import Foundation
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession

extension PlacementSequence {
    /// The two-corner tools keep a screen-sized dashed guide independent of their fill or text preview.
    public func box(_ tool: PlacementTool, pointer: SchematicPoint?, paused: Bool) -> SceneBounds? {
        guard !paused, points.count == 1, let first = points.first, let pointer else { return nil }
        switch tool {
        case .image, .rectangle, .roundRectangle, .textFrame, .sheetSymbol, .harnessConnector, .note:
            return .init(minX: Double(min(first.x, pointer.x)), minY: Double(min(first.y, pointer.y)),
                         maxX: Double(max(first.x, pointer.x)), maxY: Double(max(first.y, pointer.y)))
        default: return nil
        }
    }
}
