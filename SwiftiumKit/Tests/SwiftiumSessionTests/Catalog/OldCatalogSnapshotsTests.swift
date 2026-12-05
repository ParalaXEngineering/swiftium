import Foundation
@testable import SwiftiumSession
import Testing

/// DF-928: the one-time launch cleanup removes only the old snapshots and their companions.
@Test func oldCatalogSnapshotsAreRemovedOnce() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "old-snapshots-" + UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for name in ["a.sqlite", "b.sqlite", "a.sqlite-wal", "keep.txt"] { try Data("x".utf8).write(to: folder.appending(path: name)) }
    let defaults = UserDefaults(suiteName: "old-snapshots-" + UUID().uuidString)!
    #expect(OldCatalogSnapshots.removeOnce(in: folder, defaults: defaults) == ["a.sqlite", "a.sqlite-wal", "b.sqlite"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["keep.txt"])
    try Data("x".utf8).write(to: folder.appending(path: "c.sqlite"))
    #expect(OldCatalogSnapshots.removeOnce(in: folder, defaults: defaults).isEmpty)
    #expect(FileManager.default.fileExists(atPath: folder.appending(path: "c.sqlite").path))
}
