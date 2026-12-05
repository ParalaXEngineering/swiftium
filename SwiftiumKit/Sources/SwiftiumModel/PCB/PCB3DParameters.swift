import Foundation


/// Read-only source facts needed by the optional 3D preview. Native coordinates remain ticks.
public struct PCB3DParameters: Sendable {
    public var textParameters: [String: String] = [:]
    public var boardName: String?
    public var outline: [ShapeVertex]
    /// Physical through-cuts, each an outline and optional islands retained inside it.
    public var cutouts: [[[ContourPoint]]] = []
    public var thicknessTicks: Int64?
    public var bodies: [UInt32: Body]
    public var issues: [String]
    /// Physical stack rows, top to bottom; empty when the board has no decoded stack.
    public var stack: [StackLayer] = []
    public struct StackLayer: Sendable {
        public enum Kind: Sendable { case signal, plane, core, prepreg, dielectric, solderMask, overlay, paste }
        public var name: String
        public var layer: PcbLayer
        public var kind: Kind
        /// Copper thickness for copper rows, dielectric height otherwise.
        public var thicknessTicks: Int64?
        public init(name: String, layer: PcbLayer, kind: Kind, thicknessTicks: Int64?) {
            self.name = name; self.layer = layer; self.kind = kind; self.thicknessTicks = thicknessTicks
        }
    }
    public struct Body: Sendable {
        public var modelType: Int?
        public var projection: Int?
        public var colorBGR: UInt32?
        public var overrideColor: Bool
        public var opacity: Double
        public var modelID: String?
        public var placement: Placement?
        public struct Placement: Sendable {
            public var xTicks, yTicks, zTicks: Int64
            public var rotation, rotationX, rotationY, rotationZ: Double
            public init(xTicks: Int64, yTicks: Int64, zTicks: Int64 = 0, rotation: Double = 0,
                        rotationX: Double = 0, rotationY: Double = 0, rotationZ: Double = 0) {
                self.xTicks = xTicks; self.yTicks = yTicks; self.zTicks = zTicks
                self.rotation = rotation; self.rotationX = rotationX; self.rotationY = rotationY; self.rotationZ = rotationZ
            }
        }
        public init(modelType: Int? = nil, projection: Int? = nil, colorBGR: UInt32? = nil, overrideColor: Bool = false, opacity: Double = 1, modelID: String? = nil, placement: Placement? = nil) {
            self.overrideColor = overrideColor; self.opacity = opacity
            self.modelType = modelType; self.projection = projection; self.colorBGR = colorBGR; self.modelID = modelID; self.placement = placement
        }
    }
    public init(outline: [ShapeVertex] = [], thicknessTicks: Int64? = nil, bodies: [UInt32: Body] = [:], issues: [String] = [], stack: [StackLayer] = []) {
        self.outline = outline; self.thicknessTicks = thicknessTicks; self.bodies = bodies; self.issues = issues; self.stack = stack
    }
}

/// What a 3D build reads of a binary board, as plain values (the session layer builds it from the document; the 3D loader
/// never sees the parser or the container): the board model, its 3D parameters, and the embedded models' STEP bytes by
/// model ID, read on demand, or why the embedded model storage cannot be read.
public struct PCB3DInput: Sendable {
    public let board: Board
    public let parameters: PCB3DParameters
    public let stepPayload: Result<@Sendable (_ modelID: String) throws -> Data, any Error>
    public init(board: Board, parameters: PCB3DParameters, stepPayload: Result<@Sendable (_ modelID: String) throws -> Data, any Error>) {
        self.board = board; self.parameters = parameters; self.stepPayload = stepPayload
    }
}
