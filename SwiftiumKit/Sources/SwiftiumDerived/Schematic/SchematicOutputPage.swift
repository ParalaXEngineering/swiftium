import SwiftiumModel

/// A frozen sheet for print/PDF; dimensions are the sheet's native ticks, independent of the canvas camera.
public struct SchematicOutputPage: Sendable {
    public let name: String
    public let width: Int64
    public let height: Int64
    public let scene: SemanticScene

    public init(name: String, width: Int64, height: Int64, scene: SemanticScene) {
        self.name = name; self.width = width; self.height = height; self.scene = scene
    }
}
