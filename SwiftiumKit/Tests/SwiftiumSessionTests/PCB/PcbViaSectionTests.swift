import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// Pcb-properties: the Via Properties cross-section from the stack, the via's span and the draft.
@Suite struct PcbViaSectionTests {
    private func section(stack: Bool, _ via: String, _ values: [String: String] = [:]) async throws -> PcbViaSection {
        let folder = Corpus.package.appending(path: ".build/pcb-via-section-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Via.PcbDoc")
        try PcbPrimitiveFixture.board(stack: stack).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let state = await (try project.pcbEditor(at: file.path)).state()
        let ref = try #require(ObjectRef(via, document: state.board.document))
        let result = try #require(state.viaSection(of: ref, setting: values, unit: .mil, locale: Locale(identifier: "en_US_POSIX")))
        await project.close()
        return result
    }

    @Test func throughViaWithoutSavedStackSpacesCopperEqually() async throws {
        let s = try await section(stack: false, "Via(0)")
        #expect(s.rows.map(\.label) == ["L1 Top", "L2 Mid-Layer 1", "L3 Bottom"])
        #expect(s.startRow == 0 && s.endRow == 2 && s.rows.allSatisfy { $0.inSpan && $0.padDiameterTicks == 500_000 })
        #expect(!s.thicknessKnown && s.holeTicks == 250_000 && !s.spanAssumed && !s.perLayerDiameters)
    }

    @Test func savedStackGivesThicknessAndDielectrics() async throws {
        let s = try await section(stack: true, "Via(0)")
        #expect(s.rows.map(\.kind) == [.copper, .dielectric, .copper, .dielectric, .copper] && s.copperCount == 3)
        #expect(s.thicknessKnown && s.rows[1].thicknessTicks == 100_000)
        #expect(s.startRow == 0 && s.endRow == 4 && s.rows[1].padDiameterTicks == nil)
    }

    @Test func draftEndLayerAndDiameterApply() async throws {
        let s = try await section(stack: true, "Via(0)", ["End layer": "Mid-Layer 1", "Diameter": "60mil"])
        #expect(s.startRow == 0 && s.endRow == 2 && s.diameterTicks == 600_000)
        #expect(s.rows.map(\.padDiameterTicks) == [600_000, nil, 600_000, nil, nil])
        #expect(s.rows.map(\.inSpan) == [true, false, true, false, false])
    }

    @Test func perLayerStackViaDrawsEachSlotsDiameter() async throws {
        let s = try await section(stack: true, "Via(1)")
        #expect(s.perLayerDiameters && s.rows.map(\.padDiameterTicks) == [500_000, nil, 700_000, nil, 400_000])
    }

    @Test func refusedDraftShowsTheVersion() async throws {
        let s = try await section(stack: true, "Via(0)", ["Diameter": "-1"])
        #expect(s.diameterTicks == 500_000)
    }

    /// An unknown start layer with a known middle end layer spans the whole stack (spanAssumed), and the reverse.
    @Test func unknownEndpointSpansTheWholeStack() async throws {
        let folder = Corpus.package.appending(path: ".build/pcb-via-section-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let board = await (try project.pcbEditor(at: file.path)).state().board
        let id = try #require(board.vias.ids.first { _ in true })
        var via = try #require(board.vias[id])
        let unknown = PcbLayer(0x0100_0007), middle = PcbLayer(0x0100_0002)
        for (start, end) in [(unknown, middle), (middle, unknown)] {
            via.startLayer = start; via.endLayer = end
            let s = PcbViaSection(via, in: board)
            #expect(s.spanAssumed && s.startRow == 0 && s.endRow == 2)
        }
        await project.close()
    }

    @Test func nonPositiveThicknessIsNotKnown() {
        func row(_ kind: PcbViaSection.Row.Kind, _ t: Int64?) -> PcbViaSection.Row {
            .init(name: "x", label: "x", kind: kind, layer: nil, thicknessTicks: t, padDiameterTicks: nil, inSpan: false)
        }
        func section(_ t: Int64?) -> PcbViaSection {
            .init(rows: [row(.copper, 14_000), row(.dielectric, t), row(.copper, 14_000)], startRow: 0, endRow: 2, diameterTicks: 1, holeTicks: 1,
                  tentedTop: false, tentedBottom: false, perLayerDiameters: false, spanAssumed: false)
        }
        #expect(section(100_000).thicknessKnown)
        #expect(!section(0).thicknessKnown && !section(-5).thicknessKnown && !section(nil).thicknessKnown)
    }

    /// Screenshot support (not a check): `SWIFTIUM_WRITE_VIA_FIXTURE=<folder>` writes the stacked fixture board and a project listing it,
    /// to open with `-openProject <folder>/viafix.PrjPcb -select 'via:#0'` (Via(1) has a per-layer stack).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTIUM_WRITE_VIA_FIXTURE"] != nil))
    func writeViaFixture() throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SWIFTIUM_WRITE_VIA_FIXTURE"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try PcbPrimitiveFixture.board(stack: true).write(to: folder.appending(path: "viafix.PcbDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=viafix.PcbDoc\n".utf8).write(to: folder.appending(path: "viafix.PrjPcb"))
    }
}
