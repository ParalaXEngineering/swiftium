import Foundation

/// The one place defaults for Swiftium's own data (backups, output cache, recovery, starter template) resolve, so a test
/// host never touches the owner's Library. A new default location goes through `url`.
public enum SupportFolder {
    /// Set by a test process on the CLI children it spawns, so the child uses the parent's temp folder.
    public static let environmentKey = "SWIFTIUM_TEST_SUPPORT"
    // Hosted Swift Testing runs do not always set XCTestConfigurationFilePath.
    public static let isTesting = isTestHost(environment: ProcessInfo.processInfo.environment,
        bundles: Bundle.allBundles.map(\.bundleURL), hasXCTest: NSClassFromString("XCTestCase") != nil)
    public static func isTestHost(environment: [String: String], bundles: [URL], hasXCTest: Bool) -> Bool {
        hasXCTest || bundles.contains { $0.pathExtension == "xctest" }
            || ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestBundleInjectPath", "XCTestSessionIdentifier"].contains { environment[$0] != nil }
    }
    /// A test host or a CLI child of one: nothing may reach the login keychain or the real Application Support.
    public static let isolated = isTesting || ProcessInfo.processInfo.environment[environmentKey]?.isEmpty == false
    /// `~/Library/Application Support/Swiftium`; in an isolated process a temp folder (the parent's for a child).
    /// ponytail: never deleted (the OS cleans the temporary directory); add an atexit sweep if it ever grows.
    public static let url: URL = {
        if let path = ProcessInfo.processInfo.environment[environmentKey], !path.isEmpty { return URL(filePath: path, directoryHint: .isDirectory) }
        if isTesting { return FileManager.default.temporaryDirectory.appending(path: "swiftium-test-support-" + UUID().uuidString, directoryHint: .isDirectory) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Swiftium", directoryHint: .isDirectory)
    }()
}
