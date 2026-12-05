import Foundation
import SwiftiumFileIO
@testable import SwiftiumSession
import Testing

/// Tests use temp folders only: every default location of Swiftium's own data resolves under the per-process support folder.
@Suite struct SupportFolderTests {
    @Test func defaultsStayUnderTheTemporaryDirectory() async throws {
        let temp = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        func inside(_ url: URL) -> Bool { url.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(temp + "/") }
        #expect(SupportFolder.isolated && inside(SupportFolder.url))
        #expect(inside(try SafeWrite.privateDirectory()))
        #expect(inside(OutputJobStatus.cacheURL(for: URL(filePath: "/tmp/x.OutJob"))))
        let recovery = await RecoveryStore.applicationSupport.directory
        #expect(inside(recovery))
        // The default keychain store round-trips in memory in a test host.
        let store = KeychainSupplierCredentialStore(service: "support-folder-tests-" + UUID().uuidString)
        try store.save(.mouser(apiKey: "k"))
        #expect(try store.credential(for: .mouser) == .mouser(apiKey: "k"))
        try store.delete(.mouser)
        #expect(try store.credential(for: .mouser) == nil)
    }
}
