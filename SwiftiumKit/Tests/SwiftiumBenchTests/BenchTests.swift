import Foundation
import Testing
import SwiftiumTestSupport
@testable import SwiftiumBench

private func record(_ value: Double, machine: String = Machine.model) -> BenchRecord {
    BenchRecord(
        date: Date(timeIntervalSince1970: 1_800_000_000), machine: machine, commit: "abc",
        file: "dummy.PcbDoc", fileSHA256: BenchHistory.sha256(of: Data("dummy".utf8)),
        metric: "dummy", value: value, unit: "ms")
}

@Test func dummyMetricIsWrittenAndReadBack() throws {
    let url = FileManager.default.temporaryDirectory
        .appending(path: UUID().uuidString).appending(path: "history.jsonl")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    #expect(try BenchHistory.read(url).isEmpty)
    try BenchHistory.append([record(100)], to: url)
    try BenchHistory.append([record(90), record(120)], to: url)
    #expect(try BenchHistory.read(url) == [record(100), record(90), record(120)])
    #expect(try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count == 3)
}

@Test func flagsMetricMoreThanTenPercentWorseThanBestOnSameMachine() {
    let history = [record(100), record(90), record(50, machine: "other")]
    #expect(BenchHistory.regressions(of: [record(99)], against: history).isEmpty)
    #expect(BenchHistory.regressions(of: [record(100)], against: history) == [Regression(record: record(100), best: 90)])
    #expect(BenchHistory.regressions(of: [record(1000, machine: "new")], against: history).isEmpty)
}

@Test func recordsMachineAndKnownHash() {
    #expect(Machine.model != "unknown" && !Machine.model.isEmpty)
    #expect(BenchHistory.sha256(of: Data("abc".utf8))
        == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
}

@Test func gateManifestCaseReportsEveryMismatch() {
    let entry = GateManifest.Case(name: "R1", file: "f", sha256: "h", counts: ["tracks": 2, "vias": 1], problems: ["A/Data@3"])
    #expect(entry.mismatches(counts: ["tracks": 2, "vias": 1, "layers": 9], problems: ["A/Data@3"]).isEmpty)
    #expect(entry.mismatches(counts: ["tracks": 0], problems: []) == [
        "tracks 0, expected 2", "vias missing, expected 1", "problems [], expected [\"A/Data@3\"]",
    ])
}

/// The committed gate manifest lists R1-R3 by hash with every primitive kind, and both scales.
@Test func committedGateManifestListsTheGateCases() throws {
    let manifest = try GateManifest.read(Corpus.bench.appending(path: "g1-manifest.json"))
    #expect(manifest.cases.map(\.name) == ["R1", "R2", "R3", "100k", "1m"])
    #expect(manifest.entry(sha256: "3c6ea277bd5c1f2e77a91805f8f3057561df09b751b9e519754697cff063bacb")?.name == "R1")
    #expect(manifest.cases.prefix(3).allSatisfy { $0.counts.count == 12 && ($0.counts["tracks"] ?? 0) > 0 })
    // R3's PadViaLibraryCache reads clean with the tagged framing (it overran at 131 before).
    #expect(manifest.cases.map(\.problems) == [[], [], [], [], []])
    #expect(manifest.cases[3].counts == ["primitives": 100_000, "pourPoints": 2_000_000])
}

// MARK: Gate runs

private func gateRun(_ samples: [(current: Int, peak: Int)?], history: URL) -> GateRun {
    var samples = samples
    return GateRun(file: "board.PcbDoc", manifest: nil, history: history, commit: "test") { samples.removeFirst() }
}

/// A load that publishes after `before` and returns `after` later; its index is ready at once.
private func delayedLoad(before: Duration = .zero, after: Duration = .zero) async throws -> GateLoad {
    try await Task.sleep(for: before)
    let published = ContinuousClock.now
    try await Task.sleep(for: after)
    return GateLoad(published: published, indexed: {}, facts: { GateFacts(counts: [:], problems: [], sha256: "hash") })
}

private func temporaryHistory() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "history.jsonl")
}

/// A failed memory sample, a metric that is not a positive number or a load error fails the
/// run, and nothing reaches the history.
@Test(arguments: [
    ("baseline sample", [nil, (1, 2_000_000)], "memory sampling failed before loading"),
    ("peak sample", [(1_000_000, 0), nil], "memory sampling failed after loading"),
    ("no memory above baseline", [(1_000_000, 0), (1_000_000, 1_000_000)], "g1.peakMemory not measured: 0.0"),
    ("load error", [(1, 0), (1, 2_000_000)], "no such file"),
] as [(String, [(current: Int, peak: Int)?], String)])
func gateRunFailuresRecordNothing(_ name: String, _ samples: [(current: Int, peak: Int)?], _ message: String) async throws {
    let history = temporaryHistory()
    defer { try? FileManager.default.removeItem(at: history.deletingLastPathComponent()) }
    var stagesRan = false
    await #expect(throws: BenchError(message), "\(name)") {
        try await gateRun(samples, history: history).run {
            if name == "load error" { throw BenchError("no such file") }
            return try await delayedLoad(before: .milliseconds(1))
        } stages: {
            stagesRan = true
            return ([], "hash")
        }
    }
    #expect(!stagesRan && !FileManager.default.fileExists(atPath: history.path))
}

/// A publication instant before the load started is not a measurement.
@Test func gateRunRefusesAPublicationBeforeTheStart() async throws {
    let history = temporaryHistory()
    let early = ContinuousClock.now - .seconds(1)
    let run = gateRun([(1, 0), (1, 2_000_000)], history: history)
    let error = await #expect(throws: BenchError.self) {
        try await run.run {
            GateLoad(published: early, indexed: {}, facts: { GateFacts(counts: [:], problems: [], sha256: "hash") })
        } stages: { ([], "hash") }
    }
    #expect(error?.description.hasPrefix("g1.publish not measured: -100") == true)
    #expect(!FileManager.default.fileExists(atPath: history.path))
}

/// Publication ends at the instant the load reports, not when the load returns: a loader
/// that returns 200 ms after publishing puts those 200 ms in g1.index.
@Test func gateRunTimesPublicationAtThePublishedInstant() async throws {
    let history = temporaryHistory()
    defer { try? FileManager.default.removeItem(at: history.deletingLastPathComponent()) }
    let result = try await gateRun([(1_000_000, 0), (1_000_000, 3_500_000)], history: history).run {
        try await delayedLoad(before: .milliseconds(5), after: .milliseconds(200))
    } stages: { ([("file.read", 1, "ms")], "hash") }
    let values = Dictionary(uniqueKeysWithValues: result.records.map { ($0.metric, $0.value) })
    #expect(values["g1.publish"]! >= 5 && values["g1.publish"]! < 150)
    #expect(values["g1.index"]! >= 200)
    #expect(values["g1.peakMemory"] == 2.5)
    #expect(try BenchHistory.read(history).map(\.metric) == ["g1.publish", "g1.index", "g1.peakMemory", "file.read"])
}

/// The case hash is that of the bytes the timed load read: a file replaced before the stage
/// metrics read it again fails the run, and nothing is recorded.
@Test func gateRunRejectsAFileReplacedBetweenReads() async throws {
    let history = temporaryHistory()
    let directory = history.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "board.PcbDoc")
    try Data("first".utf8).write(to: file)
    func load() async throws -> GateLoad {
        let loaded = try Data(contentsOf: file)
        return GateLoad(published: .now, indexed: { try await Task.sleep(for: .milliseconds(1)) }) {
            GateFacts(counts: [:], problems: [], sha256: BenchHistory.sha256(of: loaded))
        }
    }
    func stages(replacing: Bool) throws -> ([Metric], String?) {
        if replacing { try Data("second".utf8).write(to: file) }
        return ([], BenchHistory.sha256(of: try Data(contentsOf: file)))
    }
    let run = gateRun([(1, 0), (1, 2_000_000), (1, 0), (1, 2_000_000)], history: history)
    let error = await #expect(throws: BenchError.self) { try await run.run(load: load) { try stages(replacing: true) } }
    #expect(error?.description.hasPrefix("board.PcbDoc changed between reads: timed load "
        + BenchHistory.sha256(of: Data("first".utf8))) == true)
    #expect(!FileManager.default.fileExists(atPath: history.path))

    let kept = try await run.run(load: load) { try stages(replacing: false) }
    #expect(kept.records.allSatisfy { $0.fileSHA256 == BenchHistory.sha256(of: Data("second".utf8)) })
}
