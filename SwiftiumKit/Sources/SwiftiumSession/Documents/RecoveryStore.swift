import SwiftiumFileIO
import CryptoKit
import Foundation
import SwiftiumModel

public struct RecoveryCandidate: Encodable, Sendable, Identifiable {
    private enum CodingKeys: String, CodingKey { case path, date, externalChange, damaged }
    public var id: String { path }
    public let path: String
    public let date: Date
    public let externalChange: Bool
    public let damaged: Bool
    public let bookmark: Data?
}

/// Private recovery copies, never sidecars beside design files. The original bytes are the conflict and Undo baseline.
public actor RecoveryStore {
    struct Snapshot: Codable, Sendable {
        let path: String
        let date: Date
        let baseline, content: Data
        let bookmark: Data?
        var assets: [String: Data]? = nil
    }
    public static let applicationSupport = RecoveryStore(directory: SupportFolder.url.appending(path: "Recovery"))
    public let directory: URL
    private let delay: Duration
    enum Capture: Sendable { case unavailable, clean, snapshot(Snapshot) }
    private struct Tracked {
        let capture: @Sendable () async throws -> Capture
        var revision = UUID()
        var generation = UUID()
        var timer: Task<Void, Never>?
        var undecided = false
    }
    private var tracked: [String: Tracked] = [:]
    public private(set) var failures: [String: String] = [:]
    public init(directory: URL, delay: Duration = .seconds(30)) { self.directory = directory; self.delay = delay }
    deinit { for value in tracked.values { value.timer?.cancel() } }
    private func location(_ path: String) -> URL {
        let name = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: name + ".recovery")
    }
    func track(_ path: String, capture: @escaping @Sendable () async throws -> Capture) {
        tracked[path]?.timer?.cancel()
        tracked[path] = Tracked(capture: capture, undecided: FileManager.default.fileExists(atPath: location(path).path))
    }
    func changed(_ path: String, dirty: Bool) {
        guard tracked[path] != nil else { return }
        guard tracked[path]?.undecided == false else { return }
        tracked[path]?.timer?.cancel(); tracked[path]?.revision = UUID()
        if !dirty {
            do { try discard(path: path) } catch { failures[path] = String(describing: error) }
            return
        }
        let delay = delay
        tracked[path]?.timer = Task { [weak self] in
            do { try await Task.sleep(for: delay); try await self?.flush(path: path) }
            catch is CancellationError {} catch { await self?.failed(path, error) }
        }
    }
    private func failed(_ path: String, _ error: Error) { failures[path] = String(describing: error) }
    /// Wait for the actual debounce, including a replacement scheduled while its capture was pending.
    func waitForPendingSnapshot(path: String) async {
        let path = DocumentStore.locator(path)
        while let entry = tracked[path] {
            await entry.timer?.value
            if tracked[path]?.revision == entry.revision { return }
        }
    }
    public func flush() async throws {
        var failure: Error?
        for path in tracked.keys.sorted() {
            do { try await flush(path: path) } catch { failed(path, error); failure = failure ?? error }
        }
        if let failure { throw failure }
    }
    public func flush(path: String) async throws {
        let path = DocumentStore.locator(path)
        while let entry = tracked[path], !entry.undecided {
            try Task.checkCancellation()
            let snapshot = try await entry.capture()
            try Task.checkCancellation()
            // Explicit Discard invalidates captures already in flight, including a manual flush.
            guard tracked[path]?.generation == entry.generation else { return }
            guard tracked[path]?.revision == entry.revision else { continue }
            switch snapshot {
            case .snapshot(let snapshot):
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let bytes = try PropertyListEncoder().encode(snapshot), file = location(path)
                try SafeWrite.write(bytes, to: file)
            case .clean: try discard(path: path)
            case .unavailable: break
            }
            failures[path] = nil
            return
        }
    }
    public func candidates() throws -> [RecoveryCandidate] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        var result: [RecoveryCandidate] = []
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension == "recovery" {
            do {
                let snapshot = try PropertyListDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
                guard location(snapshot.path) == file else { throw CommandError.refused(reason: "Invalid recovery snapshot identity") }
                let current = try? Data(contentsOf: URL(filePath: snapshot.path))
                // Matching bytes can still roll back; a scan cannot acknowledge a durable save.
                result.append(.init(path: snapshot.path, date: snapshot.date, externalChange: current != snapshot.baseline, damaged: false, bookmark: snapshot.bookmark))
                failures[file.path] = nil
            } catch {
                failed(file.path, error)
                let path = tracked.keys.first { location($0) == file } ?? file.path
                result.append(.init(path: path, date: (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast, externalChange: false, damaged: true, bookmark: nil))
            }
        }
        return result.sorted { $0.path < $1.path }
    }
    func snapshot(path: String, baseline: Data) throws -> Snapshot {
        let snapshot = try PropertyListDecoder().decode(Snapshot.self, from: Data(contentsOf: location(path)))
        guard snapshot.path == path, snapshot.baseline == baseline,
              try Data(contentsOf: URL(filePath: path)) == baseline else {
            throw CommandError.refused(reason: "The file changed since the recovery snapshot; recovery cannot overwrite it. Keep the snapshot and restore the original file, or discard recovery.")
        }
        return snapshot
    }
    public func discard(path: String) throws {
        let path = DocumentStore.locator(path)
        let direct = URL(filePath: path)
        let file = DocumentStore.locator(direct.deletingLastPathComponent().path) == DocumentStore.locator(directory.path) && direct.pathExtension == "recovery" ? direct : location(path)
        if FileManager.default.fileExists(atPath: file.path) {
            if let snapshot = try? PropertyListDecoder().decode(Snapshot.self, from: Data(contentsOf: file)), location(snapshot.path) == file {
                try FileManager.default.removeItem(at: file)
            } else {
                try FileManager.default.moveItem(at: file, to: file.appendingPathExtension(UUID().uuidString + ".damaged"))
            }
        }
        for key in tracked.keys where location(key) == file {
            tracked[key]?.timer?.cancel(); tracked[key]?.timer = nil
            tracked[key]?.revision = UUID(); tracked[key]?.generation = UUID(); tracked[key]?.undecided = false
        }
        tracked[path]?.undecided = false
        failures[path] = nil
        failures[file.path] = nil
    }
    func acceptRecovery(_ path: String) { tracked[path]?.undecided = false }
}
