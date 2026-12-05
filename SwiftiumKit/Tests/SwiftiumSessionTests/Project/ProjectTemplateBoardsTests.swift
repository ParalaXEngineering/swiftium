import AltiumFormats
import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumSession

/// The Board Templates page's Session side: the generate edit and the PcbDoc reader.
@Suite struct ProjectTemplateBoardsTests {
    @Test func addGeneratesTheBoardListsItAndReadsBack() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "S.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        let path = try await ProjectTemplate.addBoard(.init(standard: .feather), named: "Feather", to: url)
        #expect(path == "Boards/Feather.PcbDoc")
        let template = try ProjectTemplate.load(from: url)
        #expect(template.boards.last == .init(path: path))
        let read = try #require(await ProjectTemplate.readBoards(template, issues: [], in: url)[path])
        #expect(read.error == nil && read.outlineClosed)
        #expect(abs(read.width - 50.8) < 0.001 && abs(read.height - 22.86) < 0.001 && abs(read.cornerRadius - 2.54) < 0.001)
        #expect(read.holes.count == 4 && read.holes.allSatisfy { abs($0.diameter - 2.54) < 0.001 })
        #expect(read.copper == ["Top Layer", "GND", "PWR", "Bottom Layer"] && read.mechanical.count == 5 && read.mechanical.contains("Templates"))
        #expect(await ProjectTemplate.check(folder: url).filter { $0.severity == .error }.isEmpty)
        // A second board of that name, or a bad name or size, is refused and changes nothing.
        let before = try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))
        for (options, name) in [(BoardGenerator.Options(standard: .feather), "Feather"), (.init(standard: .feather), "a/b"), (.init(width: 0, height: 5), "Zero")] {
            await #expect(throws: (any Error).self) { try await ProjectTemplate.addBoard(options, named: name, to: url) }
        }
        #expect(try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName)) == before)
        #expect(!FileManager.default.fileExists(atPath: url.appending(path: "Boards/Zero.PcbDoc").path))
    }

    /// A board with a fab profile: the profile's files are added, the board takes the Eurocircuits 4-layer build-up, the 6C
    /// rules and the 0.25 mm copper-to-edge margin.
    @Test func addWithAFabProfileUsesItsStackupRulesAndEdge() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "S.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        let profile = try FabProfile.named("eurocircuits-6C", layers: 4)
        let path = try await ProjectTemplate.addBoard(.init(width: 80, height: 60, holeDiameter: 3.2, holeInset: 4.2, edgeMargin: 1), named: "80x60",
                                                      fab: (profile, 4, nil), to: url)
        let template = try ProjectTemplate.load(from: url)
        #expect(template.stackups.contains { $0.path == "Stackups/eurocircuits-4L-1.55.stackup" } && template.rules.first?.path == "Rules/eurocircuits-6C.RUL")
        let board = try await PcbDocument(contentsOf: url.appending(path: path)).board
        #expect(board.layerStack.layers.filter(\.kind.isCopper).map(\.thicknessTicks) == [0.035, 0.018, 0.018, 0.035].map { Int64(($0 / 2.54e-6).rounded()) })
        func rule(_ kind: String) -> String? { board.rules.rules.first { $0.kind == kind }?.summary }
        #expect(rule("BoardOutlineClearance")?.contains("(0.25 mm)") == true, "\(rule("BoardOutlineClearance") ?? "-")")
        #expect(rule("Clearance")?.hasPrefix("Gap 5.9055 mil (0.15 mm)") == true && rule("MinimumSolderMaskSliver") != nil)
        // A second board reuses the profile's files.
        _ = try await ProjectTemplate.addBoard(.init(standard: .feather), named: "F", fab: (profile, 4, nil), to: url)
        #expect(try ProjectTemplate.load(from: url).rules.count == template.rules.count)
    }

    /// The generated PcbDoc displays the template's unit (Board6 `DISPLAYUNIT`, 0 mm, 1 mil), also through the fab rule merge's save.
    @Test func aBoardDisplaysTheTemplatesUnit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "U.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        func board6(_ path: String) async throws -> String {
            String(decoding: try #require(try await PcbDocument(contentsOf: url.appending(path: path)).source.stream("Board6/Data")).bytes, as: UTF8.self)
        }
        let mm = try await ProjectTemplate.addBoard(.init(width: 80, height: 60), named: "A", to: url)
        try ProjectTemplate.setUnit(.mil, in: url)
        let mil = try await ProjectTemplate.addBoard(.init(width: 80, height: 60), named: "B", to: url)
        let fab = try await ProjectTemplate.addBoard(.init(width: 80, height: 60), named: "C", fab: (try FabProfile.named("eurocircuits-6C", layers: 4), 4, nil), to: url)
        #expect(try await board6(mm).contains("|DISPLAYUNIT=0|"))
        #expect(try await board6(mil).contains("|DISPLAYUNIT=1|"))
        #expect(try await board6(fab).contains("|DISPLAYUNIT=1|"))
    }
}
