import Foundation
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession

/// The ECO popup over one board (eco-sync-plan EC6): its model starts evaluating when the request is made.
public struct EcoRequest: Identifiable {
    public let id = UUID()
    public let model: EcoModel
    public let board: String
    public let project: String
}

extension BoardViewModel {
    private var ecoProject: OpenProject? { selectedTab.flatMap { tab in projects.first { $0.url == tab.project } } }

    /// The selected tab's project's binary boards, for Design > Update PCB Document.
    public var ecoBoards: [DocumentTab] { ecoBoards(of: selectedTab?.project) }
    /// The open project `url`'s binary boards: the Design menu's and the navigator project row's Update PCB Document entries.
    public func ecoBoards(of url: URL?) -> [DocumentTab] {
        guard let project = projects.first(where: { $0.url == url }) else { return [] }
        return Self.ecoBoards(project.url, project.references, cache: &compoundBoards)
    }
    /// A project's binary boards: each PcbDoc reference whose file is found and is a compound file (an ASCII board has no ECO).
    /// `cache` holds each board path's compound flag so a menu rebuilt on every body pass opens each file once.
    /// ponytail: a board saved from ASCII to binary while open stays unlisted until the app restarts; key by modification date if that matters.
    public static func ecoBoards(_ project: URL, _ references: [ProjectReference], cache: inout [String: Bool]) -> [DocumentTab] {
        references.filter { $0.kind == "pcbdoc" && $0.status == .found }.compactMap { DocumentTab(project: project, reference: $0) }
            .filter { tab in
                if let known = cache[tab.path] { return known }
                let compound = ProjectSession.isCompoundFile(tab.path)
                cache[tab.path] = compound
                return compound
            }
    }
    public static func ecoBoards(_ project: URL, _ references: [ProjectReference]) -> [DocumentTab] {
        var cache: [String: Bool] = [:]
        return ecoBoards(project, references, cache: &cache)
    }
    public var canUpdatePCB: Bool { acceptsDocumentActions && !isLoading }
    /// Design > Import Changes From <project>: the selected board's popup.
    public var ecoImportBoard: DocumentTab? { selectedTab?.kind == .pcb && ecoBoards.contains { $0.path == selectedTab?.path } ? selectedTab : nil }
    public var ecoProjectName: String? { ecoProject.map { $0.url.deletingPathExtension().lastPathComponent } }

    /// Opens `board` (or brings its tab forward) and shows the popup over it.
    public func beginEco(_ board: DocumentTab) {
        guard canUpdatePCB, let project = projects.first(where: { $0.url == board.project }) else { return }
        open(board)
        eco = EcoRequest(model: EcoModel(project: project.session, path: board.path), board: board.file, project: project.url.deletingPathExtension().lastPathComponent)
    }
}
