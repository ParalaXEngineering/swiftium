import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct LibraryExtractionTests {
    /// A compiled IntLib (U3 compiler) of the fixture SchLib and PcbLib, written as `Lib.IntLib` in a new folder.
    func compiled() throws -> (folder: URL, intLib: URL, data: Data) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = try IntegratedLibraryCompiler.compile(schematicLibraries: [.init(data: LibraryFixture.schematic(), path: "C:\\src\\Parts.SchLib")],
                                                           pcbLibraries: [.init(data: LibraryFixture.pcb(), path: "C:\\src\\Pads.PcbLib")])
        let intLib = folder.appending(path: "Lib.IntLib")
        try output.data.write(to: intLib)
        return (folder, intLib, output.data)
    }

    @Test func writesLibrariesAndLibPkgThenRefusesExistingFolder() async throws {
        let (folder, intLib, _) = try compiled()
        defer { try? FileManager.default.removeItem(at: folder) }
        let out = folder.appending(path: "Lib")
        let result = try await LibraryExtraction.extract(intLib, to: out)
        // The footprint library has no LibCrossRef source path (no symbol links it): `<base>_<storage>_<stream>`.
        #expect(result.files.map(\.path) == ["Parts.SchLib", "Lib_PCBLib_0.pcblib"])
        #expect(result.files.allSatisfy { ($0.items ?? 0) >= 1 } && result.components >= 1)
        #expect(try Data(contentsOf: out.appending(path: "Parts.SchLib")) == LibraryFixture.schematic())
        let package = try String(contentsOf: result.libPkg, encoding: .utf8)
        #expect(result.libPkg.lastPathComponent == "Lib.LibPkg" && package.contains("DocumentPath=Parts.SchLib\n") && package.contains("DocumentPath=Lib_PCBLib_0.pcblib\n"))
        #expect(result.opens == result.libPkg)
        // An existing folder is refused untouched.
        let before = try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
        await #expect(throws: CommandError.self) { try await LibraryExtraction.extract(intLib, to: out) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).sorted() == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["Lib", "Lib.IntLib"])
    }

    @Test func failedReopenLeavesNothingBehind() async throws {
        let (folder, intLib, data) = try compiled()
        defer { try? FileManager.default.removeItem(at: folder) }
        // The same IntLib with an unreadable embedded SchLib (stored, not compressed): the stage's reopen fails.
        let file = try CompoundFile(data: data)
        var streams = Dictionary(uniqueKeysWithValues: file.streams.map { ($0.path, file.bytes(of: $0)) })
        let path = try #require(streams.keys.first { $0.lowercased().hasPrefix("schlib/") })
        streams[path] = Data([0, 0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1] + [UInt8](repeating: 0, count: 600))
        try CompoundFile.creating(streams: streams).write(to: intLib)
        await #expect(throws: (any Error).self) { try await LibraryExtraction.extract(intLib, to: folder.appending(path: "Lib")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Lib.IntLib"])
    }
}
