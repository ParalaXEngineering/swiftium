import CoreGraphics
import Foundation
import SwiftiumDerived
import Testing
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

/// DF-1437: the navigator project row's Update PCB Document entries name that project's binary boards (`ecoBoards(_:_:)`, the
/// Design menu's filter): a found compound PcbDoc, not an ASCII board, a missing one or a schematic.
@MainActor @Test func projectRowBoardsAreTheProjectsBinaryBoards() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "eco-row-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]).write(to: folder.appending(path: "A.PcbDoc"))
    try Data("|RECORD=Board|".utf8).write(to: folder.appending(path: "Ascii.PcbDoc"))
    func reference(_ file: String, _ kind: String, _ status: ProjectReference.Status = .found) -> ProjectReference {
        ProjectReference(section: "Document", path: file, kind: kind, status: status, candidates: [folder.appending(path: file).path], issue: nil)
    }
    let project = folder.appending(path: "P.PrjPcb")
    let boards = BoardViewModel.ecoBoards(project, [reference("S.SchDoc", "schdoc"), reference("A.PcbDoc", "pcbdoc"), reference("Ascii.PcbDoc", "pcbdoc"),
                                                    reference("Gone.PcbDoc", "pcbdoc", .missing)])
    #expect(boards.map(\.file) == ["A.PcbDoc"] && boards.allSatisfy { $0.project == project && $0.kind == .pcb })
    #expect(EditorCommand.design(boards: boards, importing: nil, project: nil).map(\.title) == ["Update PCB Document A.PcbDoc"])
    // The compound flag is read once per path: a file rewritten as ASCII between two calls with one cache is still listed.
    var cache: [String: Bool] = [:]
    let refs = [reference("A.PcbDoc", "pcbdoc")]
    #expect(BoardViewModel.ecoBoards(project, refs, cache: &cache).count == 1)
    try Data("|RECORD=Board|".utf8).write(to: folder.appending(path: "A.PcbDoc"))
    #expect(BoardViewModel.ecoBoards(project, refs, cache: &cache).count == 1)
    #expect(BoardViewModel.ecoBoards(project, refs).isEmpty)
}
