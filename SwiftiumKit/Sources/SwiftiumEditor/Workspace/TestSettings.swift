import Foundation

/// Each test scope owns a real preferences suite; SwiftUI keeps its normal UserDefaults observation.
public final class TestSettings: @unchecked Sendable {
    public let defaults: UserDefaults
    public let suite = UserDefaults.testSuite("SwiftiumTests-")
    public init() { defaults = UserDefaults(suiteName: suite)! }
    deinit { UserDefaults.removeSuite(suite) }
}

public extension UserDefaults {
    /// A suite name for tests: an absolute path in the temporary directory, so CFPreferences keeps the plist there and
    /// never in `~/Library/Preferences`, where cfprefsd's late flush recreated a `{}` file per suite (B200).
    static func testSuite(_ prefix: String) -> String { FileManager.default.temporaryDirectory.appending(path: prefix + UUID().uuidString).path }
    /// Empties a suite made by `testSuite` and deletes its plist (cfprefsd may recreate an empty one in the temporary directory; harmless).
    static func removeSuite(_ name: String) {
        UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(atPath: name + ".plist")
    }
}
