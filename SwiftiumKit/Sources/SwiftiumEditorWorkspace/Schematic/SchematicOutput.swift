import Foundation
import SwiftiumEditor
import SwiftiumEditorSchematic
import SwiftiumSession

extension BoardViewModel {
    public var canOutputSchematic: Bool {
        acceptsDocumentActions && !isLoading && selectedTab?.kind == .schematic && projects.contains { $0.url == selectedTab?.project }
    }

    public func beginSchematicOutput(printing: Bool) {
        guard canOutputSchematic, let tab = selectedTab, let project = projects.first(where: { $0.url == tab.project }) else { return }
        schematicOutput = .init(project: project.session, sheet: tab.path, variant: project.selectedVariant, copy: tab.copy?.path, printing: printing)
    }
}
