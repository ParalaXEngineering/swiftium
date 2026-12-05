import AltiumFormats
import Foundation
@testable import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// drc-final W2: Waive is one undoable board edit: dirty, the live check marks the violation waived, undo and redo restore the
/// waiver list, a save writes it.
@Suite struct PcbWaiveSessionTests {
    @Test func waiveIsAnUndoableEditTheLiveCheckAndTheSaveFollow() async throws {
        let folder = Corpus.package.appending(path: ".build/pcb-waive-tests/" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: folder) }
        let width = "|RULEKIND=Width|NAME=Width|ENABLED=TRUE|PRIORITY=1|SCOPE1EXPRESSION=All|MINLIMIT=20mil|MAXLIMIT=30mil|PREFEREDWIDTH=20mil|UNIQUEID=WWWWWWWW"
        let file = try PcbPrimitiveFixture.write(in: folder, data: PcbPrimitiveFixture.board(headers: true, rules: [width]))
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.pcbEditor(at: file.path)
        let state = try #require(await editor.liveCheck())
        let v = try #require(state.violations.values.filter { state.rules[$0.key.rule].kind == "Width" }.min { $0.key.a < $1.key.a })
        let w = try #require(state.waiver(for: v, author: "Jane Doe"))
        let base = await editor.current.token
        _ = try await editor.apply([PcbEdit.constraints([.waive(w)])], base: base, label: "Waive Violation")
        let waived = await editor.state()
        #expect(waived.dirty && waived.undoCount == 1 && waived.document.board.waivedViolations == [w])
        #expect(try #require(await editor.liveCheck()).isWaived(v))
        _ = try await editor.undo()
        #expect(await editor.state().document.board.waivedViolations.isEmpty)
        #expect(try #require(await editor.liveCheck()).isWaived(v) == false)
        _ = try await editor.redo()
        #expect(await editor.state().document.board.waivedViolations == [w])
        try await editor.save()
        let reopened = try await PcbDocument(contentsOf: file)
        #expect(reopened.board.waivedViolations == [w])
        await project.close()
    }
}
