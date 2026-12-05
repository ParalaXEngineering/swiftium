#if os(macOS)
import Foundation
import Testing
import SwiftiumModel
import SwiftiumTestSupport

private final class VersionCLIMarker {}

@Suite struct VersionCLITests {
    /// `swiftium --version` prints `swiftium <number> (<hash>)` from `SwiftiumVersion`.
    @Test func versionLine() throws {
        let binary = Bundle(for: VersionCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let run = try TestProcess.run(binary, ["--version"], mergeStandardError: true)
        #expect(run.status == 0)
        #expect(run.out.trimmingCharacters(in: .whitespacesAndNewlines) == SwiftiumVersion.line)
        #expect(run.out.hasPrefix("swiftium \(SwiftiumVersion.number) ("), "\(run.out)")
    }
}
#endif
