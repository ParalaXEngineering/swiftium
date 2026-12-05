import Foundation
import Testing
import SwiftiumSession
import Synchronization
@testable import SwiftiumEditor

@Test func securityScopesUpgradeReadersToWritersWithoutDroppingOwnersOrDowngradingTokens() {
    let stops = Mutex<[URL]>([]), url = URL(filePath: "/tmp/settings-shared-grant")
    let scopes = SecurityScopes { stopped in stops.withLock { $0.append(stopped) } }
    let reader = DocumentStore.Owner.make(), writer = DocumentStore.Owner.make(), dependent = DocumentStore.Owner.make()
    scopes.hold(url, for: reader)
    scopes.share(covering: url.appending(path: "library.PcbLib").path, for: dependent)
    #expect(scopes.owners(of: url) == [reader, dependent] && !scopes.isWritable(url))
    scopes.hold(url, for: writer, writable: true)
    #expect(scopes.owners(of: url) == [reader, writer, dependent] && scopes.isWritable(url))
    #expect(stops.withLock { $0.count } == 1)
    scopes.hold(url, for: reader)
    #expect(stops.withLock { $0.count } == 2 && scopes.isWritable(url))
    scopes.release(writer); scopes.release(reader)
    #expect(scopes.owners(of: url) == [dependent] && scopes.isWritable(url))
    scopes.release(dependent)
    #expect(stops.withLock { $0.count } == 3 && scopes.owners(of: url).isEmpty)
}

@Test func securityScopesFindAFolderHeldThroughASymlinkUnderEitherSpelling() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: "scopes-\(UUID())")
    let folder = base.appending(path: "library"), link = base.appending(path: "linked")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
    let stops = Mutex<[URL]>([]), owner = DocumentStore.Owner.make(), reader = DocumentStore.Owner.make()
    let scopes = SecurityScopes { stopped in stops.withLock { $0.append(stopped) } }
    scopes.hold(link, for: owner, writable: true)
    for spelling in [link, folder, folder.resolvingSymlinksInPath()] {
        #expect(scopes.owners(of: spelling) == [owner] && scopes.isWritable(spelling))
    }
    scopes.share(covering: folder.appending(path: "Parts.SchLib").path, for: reader)
    #expect(scopes.owners(of: folder) == [owner, reader])
    scopes.release(owner); scopes.release(reader)
    #expect(stops.withLock { $0 } == [link] && scopes.owners(of: link).isEmpty)
}

@Test func securityScopesKeepTheNewestWritableGrantOverAnEarlierWritableClaim() {
    let stops = Mutex<[URL]>([])
    let old = URL(filePath: "/tmp/scopes-fresh-grant", directoryHint: .isDirectory), fresh = URL(filePath: "/tmp/scopes-fresh-grant", directoryHint: .notDirectory)
    let scopes = SecurityScopes { stopped in stops.withLock { $0.append(stopped) } }
    let restored = DocumentStore.Owner.make(), picker = DocumentStore.Owner.make()
    scopes.hold(old, for: restored, writable: true)
    scopes.hold(fresh, for: picker, writable: true)
    #expect(stops.withLock { $0 } == [old] && scopes.owners(of: fresh) == [restored, picker] && scopes.isWritable(fresh))
    scopes.release(restored); scopes.release(picker)
    #expect(stops.withLock { $0 } == [old, fresh])
}
