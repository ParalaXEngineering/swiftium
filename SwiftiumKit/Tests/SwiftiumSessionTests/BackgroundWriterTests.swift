import Foundation
import Synchronization
import Testing
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport

/// An archive whose background run refuses every version and whose writer counts its runs (DF-1110).
private final class RefusingArchive: EditingArchive, Sendable {
    typealias Document = Counter
    typealias Edit = Add
    let writes = Mutex(0)
    func check(_ next: Counter, from current: Counter) async throws {}
    func savedData(_ document: Counter) async throws -> Data { writes.withLock { $0 += 1 }; throw CommandError.refused(reason: "the writer ran") }
    func backgroundVerified(_ document: Counter) async throws -> Data? { throw CommandError.refused(reason: "The writer cannot save \(document.value)") }
}

/// DF-1110: a save and a save check of a version whose background run failed refuse with that run's reason and run no writer;
/// nothing is written.
@Test func saveOfAVersionWhoseBackgroundRunFailedRefusesWithItsReason() async throws {
    let folder = Corpus.package.appending(path: ".build/df-1110/" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "counter.bin"), copy = folder.appending(path: "copy.bin")
    try Data([0]).write(to: file)
    let archive = RefusingArchive()
    let editor = EditingSession(archive: archive, session: DocumentSession(Counter()), url: file, backingURL: file, diskBytes: Data([0]))
    _ = try await editor.apply([Add(amount: 1)], base: await editor.current.token)
    await editor.awaitBackgroundWriter()
    #expect(await editor.state().writerFailure?.contains("cannot save 1") == true)
    for attempt in 0..<2 {
        do { try await editor.save(to: copy); Issue.record("saved") }
        catch { #expect(String(describing: error).contains("cannot save 1"), "\(attempt): \(error)") }
    }
    await #expect(throws: CommandError.self) { try await editor.preflightSave() }
    #expect(archive.writes.withLock { $0 } == 0 && !FileManager.default.fileExists(atPath: copy.path), "the stored refusal, no writer run")
}
