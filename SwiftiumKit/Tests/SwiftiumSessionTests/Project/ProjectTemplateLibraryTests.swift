import Foundation
@testable import SwiftiumSession
import Testing

/// Library link edits (S7) and their status rows.
@Suite struct ProjectTemplateLibraryTests {
    func fixture() async throws -> (root: URL, template: URL, library: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), template = root.appending(path: "T.PrjTpl")
        try FileManager.default.createDirectory(at: root.appending(path: "Libs"), withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: template)
        let library = root.appending(path: "Libs/Parts.SchLib")
        try await LibraryFile.create(at: library)
        return (root, template, library)
    }
    func links(_ template: URL) throws -> [ProjectTemplate.Link] { try ProjectTemplate.load(from: template).library.links }

    @Test func copyPutsTheFileInLibraryAndLinkKeepsThePath() async throws {
        let (root, template, library) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        #expect(try ProjectTemplate.addLibraryLink(library, mode: .copy, in: template) == "Library/Parts.SchLib")
        #expect(try Data(contentsOf: template.appending(path: "Library/Parts.SchLib")) == Data(contentsOf: library))
        let other = root.appending(path: "Libs/Other.PcbLib")
        try Data("x".utf8).write(to: other)
        let linked = try ProjectTemplate.addLibraryLink(other, mode: .link, in: template)
        #expect(linked == other.standardizedFileURL.path)
        #expect(try links(template) == [.init(path: "Library/Parts.SchLib", mode: .copy), .init(path: linked, mode: .link)])
        #expect(!FileManager.default.fileExists(atPath: template.appending(path: "Library/Other.PcbLib").path))
        #expect(try await ProjectTemplate.check(folder: template).allSatisfy { $0.severity != .error })
        // A listed path, a wrong extension and a missing file are refused and change nothing.
        let before = try Data(contentsOf: template.appending(path: "template.json"))
        for (url, mode) in [(library, ProjectTemplate.Link.Mode.copy), (other, .link), (root.appending(path: "Libs/a.txt"), .copy), (root.appending(path: "Libs/Gone.SchLib"), .link)] {
            await #expect(throws: (any Error).self) { try ProjectTemplate.addLibraryLink(url, mode: mode, in: template) }
        }
        #expect(try Data(contentsOf: template.appending(path: "template.json")) == before)
    }

    @Test func statusReportsFoundMissingAndAMissingDatabase() async throws {
        let (root, template, library) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appending(path: "Libs/Sql.DbLib")
        try Data("[DatabaseLinks]\r\nConnectionString=Provider=ACE;Data Source=..\\data\\parts.accdb\r\n".utf8).write(to: db)
        let absolute = root.appending(path: "Libs/Abs.DbLib")
        try Data("[DatabaseLinks]\r\nConnectionString=Provider=ACE;Data Source=C:\\data\\parts.accdb\r\n".utf8).write(to: absolute)
        let server = root.appending(path: "Libs/Srv.DbLib")
        try Data("[DatabaseLinks]\r\nConnectionString=Provider=SQLOLEDB;Data Source=192.0.2.10\r\n".utf8).write(to: server)
        for url in [library, db, absolute, server] { try ProjectTemplate.addLibraryLink(url, mode: .copy, in: template) }
        try ProjectTemplate.addLibraryLink(db, mode: .link, in: template)
        try FileManager.default.removeItem(at: template.appending(path: "Library/Parts.SchLib"))
        let rows = try ProjectTemplate.load(from: template).libraryStatus(in: template)
        #expect(rows.map(\.found) == [false, true, true, true, true])
        #expect(rows.map(\.note) == [nil, "database file not found", nil, nil, nil])
        #expect(rows.map(\.mode) == [.copy, .copy, .copy, .copy, .link])
    }

    @Test func modeSwitchCopiesInAndNeedsTheOriginToGoBack() async throws {
        let (root, template, library) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let linked = try ProjectTemplate.addLibraryLink(library, mode: .link, in: template)
        #expect(try ProjectTemplate.setLibraryLinkMode(path: linked, mode: .link, in: template) == linked)
        #expect(try ProjectTemplate.setLibraryLinkMode(path: linked, mode: .copy, in: template) == "Library/Parts.SchLib")
        #expect(try links(template) == [.init(path: "Library/Parts.SchLib", mode: .copy)])
        #expect(FileManager.default.fileExists(atPath: template.appending(path: "Library/Parts.SchLib").path))
        #expect(try ProjectTemplate.setLibraryLinkMode(path: "Library/Parts.SchLib", mode: .link, in: template) == linked)
        #expect(try links(template) == [.init(path: linked, mode: .link)])
        // A file made inside the template has no original location: copy -> link is refused with a reason.
        try Data("x".utf8).write(to: template.appending(path: "Library/Own.SchLib"))
        try ProjectTemplate.editManifest(in: template) { $0["library"] = ["links": [["path": "Library/Own.SchLib"]], "createLocalLibrary": true] }
        await #expect { try ProjectTemplate.setLibraryLinkMode(path: "Library/Own.SchLib", mode: .link, in: template) } throws: { "\($0)".contains("unknown") }
        #expect(try links(template) == [.init(path: "Library/Own.SchLib")])
    }

    @Test func removeAndLocalLibrary() async throws {
        let (root, template, library) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let path = try ProjectTemplate.addLibraryLink(library, mode: .copy, in: template)
        try ProjectTemplate.setCreateLocalLibrary(false, in: template)
        #expect(try ProjectTemplate.load(from: template).library.createLocalLibrary == false)
        try ProjectTemplate.removeLibraryLink(path: path, in: template)
        #expect(try links(template).isEmpty)
        await #expect(throws: (any Error).self) { try ProjectTemplate.removeLibraryLink(path: path, in: template) }
        try ProjectTemplate.setCreateLocalLibrary(true, in: template)
        #expect(try ProjectTemplate.load(from: template).library.createLocalLibrary)
    }
}
