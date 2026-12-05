import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport

private let goomba = Corpus.root.appending(path: "goomba-sb0041b/design")

@Suite struct BoardDrawingOutputTests {
    /// goomba: every component's designator on its side's page; the drill table holds the NC drill hits (82 plated, 7 not),
    /// the stack table the board's stack; the title block names the project.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: goomba.path)))
    func goombaAssemblyAndFabricationPages() async throws {
        let project = try await ProjectSession.open(goomba.appending(path: "SB0040B.PrjPCB"), store: DocumentStore())
        let pcb = goomba.appending(path: "SB0041B.PCBDOC").path
        do {
            let board = try await project.pcb(at: pcb).current.document.board
            let designators = board.components.ids.compactMap { board.components[$0]?.designator }
            let pages = try await project.boardDrawing(at: pcb, kind: .assembly)
            #expect(pages.map(\.name) == ["Assembly Top", "Assembly Bottom"])
            let texts = pages.flatMap { $0.scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } } }
            #expect(!designators.isEmpty && designators.allSatisfy(texts.contains))
            #expect(texts.contains("Project: SB0040B"))
            let fab = try await project.boardDrawing(at: pcb, kind: .fabrication, notes: ["Custom note"])
            let fabTexts = fab[0].scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }
            let tools = try PCBFabrication.drillTools(board, origin: .init(x: 0, y: 0))
            let table = BoardDrawing.drillTable(tools)
            #expect(table.filter(\.plated).map(\.count).reduce(0, +) == 82 && table.filter { !$0.plated }.map(\.count).reduce(0, +) == 7)
            #expect(fabTexts.contains("1. Custom note") && fabTexts.contains("89"))
            await project.close()
        } catch { await project.close(); throw error }
    }
}
