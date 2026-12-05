import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumSession

public struct FabricationOutputRequest: Identifiable, Sendable {
    public let id = UUID()
    public let project: ProjectSession
    public let path: String
    public init(project: ProjectSession, path: String) { self.project = project; self.path = path }
    public func output() async throws -> PCBFabrication { try await project.fabricationOutput(at: path) }
}

extension BoardViewModel {
    public var canOutputFabrication: Bool {
        acceptsDocumentActions && !isLoading && selectedTab?.kind == .pcb && projects.contains { $0.url == selectedTab?.project }
    }
    public func beginFabricationOutput() {
        guard canOutputFabrication, let tab = selectedTab, let project = projects.first(where: { $0.url == tab.project }) else { return }
        fabricationOutput = .init(project: project.session, path: tab.path)
    }
}

