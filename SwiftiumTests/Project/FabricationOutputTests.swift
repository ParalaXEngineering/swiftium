import Foundation
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumEditorLibrary
import Testing
import SwiftiumModel
import SwiftiumSession
import SwiftiumDerived
import SwiftiumTestSupport
@testable import SwiftiumApp

@MainActor @Test func fabricationCommandUsesSelectedPCBAndSharedSessionOutput() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let text = "|LAYER1NAME=Top|LAYER1NEXT=32|LAYER32NAME=Bottom|LAYER32NEXT=0|KIND0=0|VX0=0mil|VY0=0mil|KIND1=0|VX1=100mil|VY1=0mil|KIND2=0|VX2=100mil|VY2=100mil|KIND3=0|VX3=0mil|VY3=100mil"
    let bytes = Array(text.utf8) + [0]
    let properties = (0..<4).map { UInt8(truncatingIfNeeded: bytes.count >> (8*$0)) } + bytes
    let source = folder.appending(path: "Board.PcbDoc")
    try Data(TestCFB([("Board6/Data", properties)]).bytes).write(to: source)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")))
    let command = try #require(EditorCommand.all.first { $0.id == "exportFabrication" }), context = CommandContext(model: model)
    #expect(command.submenu == "Export" && !command.isAvailable(context))
    await model.openFile(source)
    let tab = try #require(model.tabs.first { $0.kind == .pcb })
    model.selectedTab = tab
    #expect(command.isAvailable(context))
    command.run(context)
    let request = try #require(model.fabricationOutput)
    #expect(request.path == tab.path)
    let expected = try await request.project.fabricationOutput(at: tab.path)
    let actual = try await request.output()
    #expect(actual.files.map(\.name) == expected.files.map(\.name))
    func comparable(_ file: PCBFabrication.File) throws -> Data {
        guard file.name.hasSuffix(".gbrjob") else { return file.data }
        var job = try #require(JSONSerialization.jsonObject(with: file.data) as? [String: Any])
        var header = try #require(job["Header"] as? [String: Any])
        let date = try #require(header["CreationDate"] as? String)
        #expect(ISO8601DateFormatter().date(from: date) != nil)
        header["CreationDate"] = nil; job["Header"] = header
        return try JSONSerialization.data(withJSONObject: job, options: [.sortedKeys])
    }
    for (actual, expected) in zip(actual.files, expected.files) {
        #expect(try comparable(actual) == comparable(expected))
    }
    let destination = folder.appending(path: "Fabrication")
    SafeWrite.$checkpoint.withValue({ step, _ in if step == .sync { throw POSIXError(.EIO) } }) {
        #expect(throws: (any Error).self) { try actual.write(to: destination) }
    }
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    try actual.write(to: destination)
    for file in actual.files { #expect(try Data(contentsOf: destination.appending(path: file.name)) == file.data) }
    model.fabricationOutput = nil
    model.isLoading = true
    #expect(!command.isAvailable(context))
    model.isLoading = false
    model.selectedTab = nil
    #expect(!command.isAvailable(context))
    for project in model.projects { await project.session.close() }
}
