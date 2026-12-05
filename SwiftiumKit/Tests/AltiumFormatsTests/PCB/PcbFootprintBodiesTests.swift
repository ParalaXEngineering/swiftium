import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

/// eco-place E3 P4 / pcb-paste C2: footprint bodies as a placement starts from them, then placed by a transform.
@Suite struct PcbFootprintBodiesTests {
    @Test func libraryBodiesPlaceByTranslation() async throws {
        let url = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PcbLib")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("bunny_brain_D.PcbLib unavailable (SWIFTIUM_CORPUS)") }
        let library = try PcbLibrary(contentsOf: url)
        let body = try #require(try library.placementBodies(try await library.footprint(named: "VFBGA184")).first)
        let moved = try ComponentPlacement.translation(dx: 1000, dy: -2000).placed(body, bottom: false)
        #expect(moved.outline.count == body.outline.count && moved.outline.first != body.outline.first)
    }
}
