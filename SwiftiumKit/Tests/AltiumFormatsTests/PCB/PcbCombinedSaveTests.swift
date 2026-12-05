import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

/// P1b: rule and stack bytes save together with edited primitive records; a stack edit keeps primitive layers.
@Suite struct PcbCombinedSaveTests {
    private func width(_ document: inout PcbDocument, _ ticks: Int64, layer: PcbLayer? = nil) throws {
        let id = TrackID(document.board.document, 0)!
        var track = try #require(document.board.tracks[id])
        track.width = ticks
        if let layer { track.header.layer = layer }
        try document.board.tracks.update(id, to: track)
    }
    private func gap(_ board: Board) -> String? { board.rules.rules.first { $0.name == "Clearance" }?.native.first { $0.key == "GAP" }?.value }

    @Test(arguments: [true, false]) func ruleAndTrackEditsSaveTogether(ruleFirst: Bool) async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let rule = PcbConstraintEdit.RuleRef(try #require(opened.board.rules.rules.first { $0.name == "Clearance" }))
        var document = opened
        if ruleFirst { document = try document.applying([.ruleValue(rule: rule, key: "GAP", value: "12mil")]) }
        try width(&document, 150_000)
        if !ruleFirst { document = try document.applying([.ruleValue(rule: rule, key: "GAP", value: "12mil")]) }
        let data = try document.preservingData()
        try document.verifyPreservedStreams(data)
        let reopened = try await PcbDocument(data: data, document: document.board.document).board
        #expect(gap(reopened) == "12mil" && reopened.tracks[TrackID(reopened.document, 0)!]?.width == 150_000)
        #expect(PcbDocument.samePrimitives(reopened, document.board) && reopened.rules == document.board.rules)
    }

    @Test func stackEditKeepsPrimitiveLayers() async throws {
        let stack = StackFixture()
        let opened = try await PcbDocument(data: stack.data(stack.boardText, streams: [("Tracks6/Data", PcbPrimitiveFixture.freeTrack), ("Vias6/Data", PcbPrimitiveFixture.freeVia)]))
        let dielectric = try #require(opened.board.layerStack.layers.first { $0.name == "Dielectric 1" }.flatMap(PcbConstraintEdit.LayerRef.init))
        let edited = try opened.applying([.layerDielectricConstant(dielectric, "4.1")])
        var moved = edited
        try width(&moved, 150_000, layer: PcbLayer(0x0100_FFFF))
        #expect(throws: PcbWriteError.unsupported("Save the layer stack edit before changing primitive layers")) { try moved.preservingData() }
        // A via span names layers too.
        var spanned = edited
        let via = ViaID(spanned.board.document, 0)!
        var row = try #require(spanned.board.vias[via])
        row.endLayer = PcbLayer(0x0100_0002)
        try spanned.board.vias.update(via, to: row)
        #expect(throws: PcbWriteError.unsupported("Save the layer stack edit before changing primitive layers")) { try spanned.preservingData() }
        var widened = edited
        try width(&widened, 150_000)
        let data = try widened.preservingData()
        try widened.verifyPreservedStreams(data)
        let reopened = try await PcbDocument(data: data).board
        #expect(reopened.tracks[TrackID(reopened.document, 0)!]?.width == 150_000)
        #expect(reopened.layerStack.layers.first { $0.name == "Dielectric 1" }?.dielectricConstant == 4.1)

        // save-base: on the document rebased on the saved stack edit (`rebased(on:)`, as an in-place save does) the layer change
        // saves, and the file holds both.
        let saved = try edited.preservingData()
        var rebased = edited.rebased(on: try await PcbDocument(data: saved, document: edited.board.document))
        #expect(rebased.constraintStreams.isEmpty && rebased.savesBoardShapeAtOpen == edited.savesBoardShapeAtOpen)
        try width(&rebased, 150_000, layer: PcbLayer(0x0100_FFFF))
        let both = try rebased.preservingData()
        try rebased.verifyPreservedStreams(both)
        let again = try await PcbDocument(data: both).board
        #expect(again.tracks[TrackID(again.document, 0)!]?.header.layer == PcbLayer(0x0100_FFFF))
        #expect(again.layerStack.layers.first { $0.name == "Dielectric 1" }?.dielectricConstant == 4.1)
    }
}
