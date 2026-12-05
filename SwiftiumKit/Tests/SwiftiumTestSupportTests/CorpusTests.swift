import Foundation
import Testing
@testable import SwiftiumTestSupport

@Test func repositoryAndPackageRootsContainTheirMarkers() {
    #expect(Corpus.package == Corpus.repo.appending(path: "SwiftiumKit", directoryHint: .isDirectory))
    #expect(!FileManager.default.fileExists(atPath: Corpus.repo.appending(path: "Package.swift").path))
    #expect(FileManager.default.fileExists(atPath: Corpus.repo.appending(path: "AGENTS.md").path))
    #expect(FileManager.default.fileExists(atPath: Corpus.package.appending(path: "Package.swift").path))
}

@Test func listsReferenceFiles() {
    #expect(Reference.all.map(\.id) == (1...10).map { "R\($0)" })
    for reference in Reference.all {
        print("\(reference.isPresent ? "present" : "missing") \(reference)")
    }
}

@Test func missingFileSkipsOrdinaryTestAndFailsGate() throws {
    let missing = Reference(id: "RX", path: "no/such/file.PcbDoc")
    #expect(throws: Corpus.MissingFile.self) { try Corpus.gateFile(missing) }
    _ = try Corpus.file(missing)
    Issue.record("Corpus.file must cancel the test for a missing file")
}

@Test func presentFileIsReturned() throws {
    let url = try Corpus.file(.r1)
    #expect(try Corpus.gateFile(.r1) == url)
}
