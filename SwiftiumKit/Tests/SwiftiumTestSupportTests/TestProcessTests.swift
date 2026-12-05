#if os(macOS)
import Foundation
import SwiftiumTestSupport
import Testing

struct TestProcessTests {
    private let sh = URL(filePath: "/bin/sh")

    @Test func killedChildReportsSignalAndIsNeverSilent() throws {
        var result: TestProcess.Result?
        try withKnownIssue { result = try TestProcess.run(sh, ["-c", "kill -9 $$"]) }
        let killed = try #require(result)
        #expect(killed.signal == 9)
        #expect(killed.status == 9)
        #expect(killed.err == "killed by signal 9")
        #expect(killed.pid > 0)
        #expect(TestProcess.killEvidence(sh, ["-c"], pid: killed.pid).contains("pid \(killed.pid)"))
    }

    @Test func externalKillIsRetriedOnceByDefault() throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "testprocess-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        // First run creates the marker and kills itself; the retry finds it and exits 0.
        let script = "[ -e '\(marker.path)' ] && exit 0; : > '\(marker.path)'; kill -9 $$"
        let result = try TestProcess.run(sh, ["-c", script])
        #expect(result.signal == nil)
        #expect(result.status == 0)
    }

    @Test func killAfterEditingAnArgumentFileIsNotRetried() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "testprocess-\(UUID().uuidString)")
        try "a".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        // The child saves its input, then dies: a rerun would apply the edit twice. $1 is the file.
        var result: TestProcess.Result?
        try withKnownIssue { result = try TestProcess.run(sh, ["-c", "echo x >> \"$1\"; kill -9 $$", "sh", file.path]) }
        #expect(result?.signal == 9)
        #expect(try String(contentsOf: file, encoding: .utf8) == "ax\n")  // appended once, not twice
    }

    @Test func timeoutIsNeverRetried() throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "testprocess-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        #expect(throws: TestProcess.Timeout.self) {
            _ = try TestProcess.run(sh, ["-c", "echo x >> '\(marker.path)'; sleep 30"], timeout: 1)
        }
        #expect(try String(contentsOf: marker, encoding: .utf8) == "x\n")  // started once
    }

    @Test func normalExitHasNoSignal() throws {
        let result = try TestProcess.run(sh, ["-c", "echo hi; exit 3"])
        #expect(result.signal == nil)
        #expect(result.status == 3)
        #expect(result.out == "hi\n")
    }
}
#endif
