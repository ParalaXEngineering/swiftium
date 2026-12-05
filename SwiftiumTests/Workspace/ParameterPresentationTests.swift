import SwiftiumEditor
import SwiftiumSession
import SwiftiumModel
import SwiftiumDerived
import Foundation
import SwiftUI
import Testing
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@MainActor @Suite struct ParameterPresentationTests {

    @Test(.hostedWindow, .enabled(if: shotsEnabled)) func namedLinksAndCompactCriteriaScreenshots() async throws {
        let fields: [ObjectInfo.Field] = [.init("ComponentLink1Description", "Datasheet"), .init("ComponentLink1URL", "https://example.test/device.pdf"),
            .init("ComponentLink2Description", "Product page"), .init("ComponentLink2URL", "https://example.test/device"), .init("Value", "22k")]
        try await shot(PcbObjectProperties(info: .init(kind: "Component", title: "U1", parameters: fields)),
            size: .init(width: 720, height: 560), name: "parameter-links-left-label")
        let id = try #require(SchematicNodeID(DocumentID(), 1))
        var context = LibraryProperties.context(.mil); context.editingComponent = true
        let seed = FindSimilar.Object(path: "/fixture.SchDoc", id: .node(id), value: .init(.node(.altiumDefault(.component))), context: context)
        let tab = try #require(DocumentTab(project: URL(filePath: "/fixture.PrjPcb"), reference: .init(section: "Document1", path: "fixture.SchDoc", kind: "schdoc", status: .found, candidates: ["/fixture.SchDoc"], issue: nil)))
        let dialog = FindSimilarDialog(tab: tab, seed: seed)
        dialog.rules = [.init("Kind", mode: .same, value: "Part"), .init("Parameter: ComponentLink1Description", value: "Datasheet"),
            .init("Parameter: ComponentLink1URL", value: "https://example.test/device.pdf"),
            .init("Parameter: Manufacturer Part Number", value: "ABC-1234567890-EXACT-PART"), .init("Comment", value: "22k")]
        try await shot(SimilarCriteriaView(dialog: dialog, showsScope: false).padding(16),
            size: .init(width: 310, height: 420), name: "find-match-compact-links")
    }
}
