import Foundation
import SwiftiumEditor
import Testing

// B200: test suites live in the temporary directory; a plist in ~/Library/Preferences is a leak (cfprefsd recreated one per suite).

private let preferences = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appending(path: "Preferences")

@Test func testSettingsKeepTheirPlistOutOfPreferences() async throws {
    var settings: TestSettings? = TestSettings()
    settings!.defaults.set("x", forKey: "k"); settings!.defaults.synchronize()
    let suite = settings!.suite
    #expect(suite.hasPrefix(FileManager.default.temporaryDirectory.path))
    #expect(UserDefaults(suiteName: suite)?.string(forKey: "k") == "x")
    #expect(FileManager.default.fileExists(atPath: suite + ".plist"))
    let leaked = try FileManager.default.contentsOfDirectory(atPath: preferences.path).filter { $0.contains(URL(filePath: suite).lastPathComponent) }
    #expect(leaked.isEmpty)
    settings = nil // deinit removes the suite; cfprefsd may write a plist after that
    try await Task.sleep(for: .seconds(4))
    let late = try FileManager.default.contentsOfDirectory(atPath: preferences.path).filter { $0.contains(URL(filePath: suite).lastPathComponent) }
    #expect(late.isEmpty)
}

@Test func removeSuiteEmptiesTheSuite() throws {
    let name = UserDefaults.testSuite("SwiftiumTests-")
    let defaults = try #require(UserDefaults(suiteName: name)); defaults.set(1, forKey: "k"); defaults.synchronize()
    UserDefaults.removeSuite(name)
    #expect(defaults.object(forKey: "k") == nil)
    #expect(UserDefaults(suiteName: name)?.object(forKey: "k") == nil)
}
