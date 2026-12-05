import Foundation

/// Native board layer identity, or the saved board outline exported as a synthetic profile.
public enum GerberLayerID: Codable, Hashable, Sendable {
    case pcb(UInt32)
    case profile
}
public struct GerberLayer: Codable, Equatable, Identifiable, Sendable {
    public enum Group: String, Codable, CaseIterable, Sendable { case copper = "Copper", mechanical = "Mechanical", contour = "Contour", other = "Other" }
    public let id: GerberLayerID
    public let name: String
    public let group: Group
    public let number: Int?
    public init(id: GerberLayerID, name: String, group: Group, number: Int? = nil) { self.id = id; self.name = name; self.group = group; self.number = number }
}
public struct GerberBoardLayers: Codable, Equatable, Sendable {
    /// Project-relative, qualified board identity; layer numbers alone never identify a selection.
    public let board: String
    public let layers: [GerberLayer]
    public init(board: String, layers: [GerberLayer]) { self.board = board; self.layers = layers }
}
public struct GerberBoardLayerSelection: Codable, Equatable, Sendable {
    public var board: String
    public var layers: [GerberLayerID]
    public init(board: String, layers: [GerberLayerID]) { self.board = board; self.layers = layers }
}
