import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// A PCB tab's board: the picker of one version from the project's shared document session (its scene, board model and
/// spatial index), that version, whether the board has a 3D view (binary boards) and the import problems.
public struct BoardLoad: Sendable {
    public let has3D: Bool
    public let picker: PCBPicker
    public let version: VersionToken
    /// Import problems: their count and the first ten.
    public let problems: (total: Int, first: [String])
    /// The edited Board6 outline of this version (`PCBDocumentInfo.boardOutlineEdit`): part of the board rings' input.
    public var boardOutlineEdit: [ShapeVertex]? = nil
    public var scene: PCBScene { picker.scene }
    /// The board model (nets, layer names, cross-select).
    public var model: Board { picker.board }

    public static func load(_ url: URL, project: ProjectSession) async throws -> Self {
        let info = try await project.pcbInfo(at: url.path)
        // Picking and the Net Probe use the spatial index: the picker waits for it with the scene.
        let (version, picker) = try await project.pcbPicker(at: url.path)
        return Self(has3D: info.has3D, picker: picker, version: version, problems: (info.problemCount, info.problems),
                    boardOutlineEdit: info.boardOutlineEdit)
    }
}
