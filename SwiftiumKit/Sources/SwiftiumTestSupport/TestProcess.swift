#if os(macOS)
import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing

/// Bounded subprocess capture for command-line and tool regression checks.
public enum TestProcess {
    public struct Result: Sendable {
        public let status: Int32
        public let out: String
        public let err: String
        /// Signal that killed the child (`terminationStatus` is then the signal number), nil for a normal exit.
        public let signal: Int32?
        public let pid: Int32
    }

    public struct Timeout: Error {}

    /// The CLI is not a test host: it gets this temp support folder, which also switches it to the keychain stand-in.
    /// The key must match `SupportFolder.environmentKey`.
    /// ponytail: the child gets its own temp folder, not the parent's; share it via an owner-approved TestSupport -> FileIO import if a test ever needs the same folder in both.
    private static let supportKey = "SWIFTIUM_TEST_SUPPORT"
    private static let supportFolder = FileManager.default.temporaryDirectory
        .appending(path: "swiftium-test-support-cli-" + UUID().uuidString, directoryHint: .isDirectory)

    /// A child that dies by a SIGKILL we did not send (OOM/jetsam, code-signature invalidation by a
    /// concurrent build, 2026-11-04 `outjob run` status 9 with empty stderr under parallel load) is an
    /// external kill, not a CLI result: it is run once more, unless an existing file or directory named by an
    /// argument changed during the killed attempt (a command that saved its input before the kill would apply
    /// its edit twice). Our own timeout kill throws `Timeout` and is never retried. A child that still ends by a
    /// signal records an issue naming it (B261/B276/B287: an empty stdout or a bare non-zero status hid whether
    /// the CLI failed or was killed).
    public static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval = 120,
                           mergeStandardError: Bool = false) throws -> Result {
        let before = fingerprint(arguments)
        var result = try runOnce(executable, arguments, timeout: timeout, mergeStandardError: mergeStandardError)
        var evidence = ""
        // Stamped before the (slow) evidence query, so the query's wait cannot change the retry decision.
        let unchanged = result.signal == SIGKILL && before != nil && fingerprint(arguments) == before
        if result.signal == SIGKILL {
            evidence = killEvidence(executable, arguments, pid: result.pid)
            print(evidence)
        }
        if unchanged {
            result = try runOnce(executable, arguments, timeout: timeout, mergeStandardError: mergeStandardError)
            if result.signal == SIGKILL {
                evidence = killEvidence(executable, arguments, pid: result.pid)
                print(evidence)
            }
        }
        if let signal = result.signal {
            Issue.record("\(executable.lastPathComponent) \(arguments.first ?? "") was killed by signal \(signal), not a CLI result; stderr: \(result.err)\n\(evidence)")
        }
        return result
    }

    /// Best-effort facts about a SIGKILL we did not send (B261/B287, sender unknown): command, pid, time, load, memory
    /// pressure and the system log lines naming the pid. Never throws; the `log` run is bounded to 25 s.
    public static func killEvidence(_ executable: URL, _ arguments: [String], pid: Int32) -> String {
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        func sysctl(_ name: String) -> String {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "n/a" }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "n/a" }
            if size == MemoryLayout<Int32>.size { return String(buffer.withUnsafeBytes { $0.load(as: Int32.self) }) }
            return "\(size) bytes"
        }
        let processes = "kernel amfid syspolicyd launchd logd ReportCrash runningboardd ReportMemoryException".split(separator: " ")
            .map { "process == \"\($0)\"" }.joined(separator: " OR ")
        let predicate = "eventMessage CONTAINS \"\(pid)\" AND (\(processes))"
        var log = "log unavailable"
        if let found = try? runOnce(URL(filePath: "/usr/bin/log"),
                                    ["show", "--last", "40s", "--style", "compact", "--predicate", predicate],
                                    timeout: 25, mergeStandardError: true) {
            log = String(found.out.split(separator: "\n", omittingEmptySubsequences: true).prefix(30).joined(separator: "\n").prefix(6000))
        }
        return "TESTPROCESS-KILL \(executable.lastPathComponent) \(arguments.first ?? "") pid \(pid) at \(Date()) "
            + "load \(load.map { String(format: "%.2f", $0) }.joined(separator: " ")) "
            + "memory-pressure-level \(sysctl("kern.memorystatus_vm_pressure_level"))\n\(log)"
    }

    /// Size, full-resolution modification time and inode of every existing path named by an argument (or the value
    /// of `--opt=path`); a directory lists all its files recursively. nil when any stamp cannot be read, so no retry
    /// happens. Paths embedded inside a script string or a config file are not seen: a child that edits such a file
    /// and is killed is rerun (limit).
    private static func fingerprint(_ arguments: [String]) -> [String]? {
        let fm = FileManager.default
        func stamp(_ path: String) throws -> String {
            let a = try fm.attributesOfItem(atPath: path)
            let time = (a[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            return "\(path) \(a[.size] ?? "") \(time) \(a[.systemFileNumber] ?? "")"
        }
        do {
            return try arguments.flatMap { argument -> [String] in
                let path = argument.hasPrefix("--") ? String(argument.drop { $0 != "=" }.dropFirst()) : argument
                var isDirectory: ObjCBool = false
                guard !path.isEmpty, fm.fileExists(atPath: path, isDirectory: &isDirectory) else { return [] }
                guard isDirectory.boolValue else { return [try stamp(path)] }
                guard let names = fm.subpaths(atPath: path) else { throw CocoaError(.fileReadUnknown) }
                return [try stamp(path)] + (try names.sorted().map { try stamp(path + "/" + $0) })
            }
        } catch {
            return nil
        }
    }

    private static func runOnce(_ executable: URL, _ arguments: [String], timeout: TimeInterval,
                                mergeStandardError: Bool) throws -> Result {
        let process = Process(), out = Pipe()
        let err = mergeStandardError ? out : Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging([supportKey: supportFolder.path]) { _, new in new }
        process.standardOutput = out
        process.standardError = err
        let exited = DispatchSemaphore(value: 0), drained = DispatchGroup()
        let output = Mutex((out: Data(), err: Data()))
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        for (pipe, stdout) in mergeStandardError ? [(out, true)] : [(out, true), (err, false)] {
            drained.enter()
            // Blocking readers must not exhaust the shared dispatch pool during concurrent CLI checks.
            Thread.detachNewThread {
                let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
                output.withLock { if stdout { $0.out = bytes } else { $0.err = bytes } }
                drained.leave()
            }
        }
        let deadline = DispatchTime.now() + timeout
        guard exited.wait(timeout: deadline) == .success else {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 5)
            throw Timeout()
        }
        guard drained.wait(timeout: deadline) == .success else { throw Timeout() }
        let signal = process.terminationReason == .uncaughtSignal ? process.terminationStatus : nil
        var errText = output.withLock { String(decoding: $0.err, as: UTF8.self) }
        if let signal, errText.isEmpty { errText = "killed by signal \(signal)" }
        return Result(status: process.terminationStatus,
                      out: output.withLock { String(decoding: $0.out, as: UTF8.self) },
                      err: errText, signal: signal, pid: process.processIdentifier)
    }
}
#endif
