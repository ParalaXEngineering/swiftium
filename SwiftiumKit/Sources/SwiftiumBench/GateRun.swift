import Foundation

public typealias Metric = (name: String, value: Double, unit: String)

public struct BenchError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// What a gate load hands back when it returns (the loader builds it from its session).
public struct GateLoad {
    /// When version 1 became current (`DocumentSession.Version.published`), before the index
    /// build was started; `g1.publish` ends here, whenever the load returns.
    public var published: ContinuousClock.Instant
    /// Waits until the spatial index of version 1 is built.
    public var indexed: () async throws -> Void
    /// What was loaded, read after the timing.
    public var facts: () async -> GateFacts

    public init(
        published: ContinuousClock.Instant, indexed: @escaping () async throws -> Void,
        facts: @escaping () async -> GateFacts
    ) {
        self.published = published
        self.indexed = indexed
        self.facts = facts
    }
}

/// Rows per kind and problems (`<stream>@<offset>`) of a loaded document, and the case hash.
public struct GateFacts: Sendable, Equatable {
    public var counts: [String: Int]
    public var problems: [String]
    /// SHA-256 of the bytes the timed load read (the document's retained file), or the key of
    /// a synthetic case: the history and the manifest know the case by it.
    public var sha256: String

    public init(counts: [String: Int], problems: [String], sha256: String) {
        self.counts = counts
        self.problems = problems
        self.sha256 = sha256
    }
}

/// One `swiftium bench` run with gate G1 metrics (dev plan 5, 8).
public struct GateRun {
    /// The case name in the history: the file name or `synthetic-<scale>`.
    public var file: String
    /// Gate runs: the case must be listed and match after the timing.
    public var manifest: GateManifest?
    public var history: URL
    public var commit: String
    /// This process's footprint and its peak; injectable for tests.
    public var footprint: () -> (current: Int, peak: Int)?

    public init(
        file: String, manifest: GateManifest?, history: URL, commit: String,
        footprint: @escaping () -> (current: Int, peak: Int)? = Machine.footprint
    ) {
        self.file = file
        self.manifest = manifest
        self.history = history
        self.commit = commit
        self.footprint = footprint
    }

    public struct Result: Sendable {
        public var records: [BenchRecord]
        /// Records more than 10% worse than the best on this machine (appended all the same).
        public var regressions: [Regression]
        /// The manifest line, when there is a manifest.
        public var checked: String?
    }

    /// Takes the gate metrics first: `g1.publish` from the start of `load` to the publication
    /// instant it reports, `g1.index` from there until its index is built, `g1.peakMemory`
    /// the peak footprint above the footprint before loading. Then runs `stages` (the other
    /// metrics, and the SHA-256 of the bytes they read, nil when they read none). Fails,
    /// appending nothing to the history, on a load error, a failed memory sample, a gate
    /// metric that is not a positive finite number, stages that read other bytes than the
    /// timed load (the file changed in between) or a manifest mismatch; otherwise appends
    /// every record under the timed load's hash.
    public func run(
        load: () async throws -> GateLoad, stages: () async throws -> (metrics: [Metric], sha256: String?)
    ) async throws -> Result {
        let (gate, facts) = try await measure(load)
        let (more, read) = try await stages()
        let hash = facts.sha256
        if let read, read != hash {
            throw BenchError("\(file) changed between reads: timed load \(hash), later read \(read)")
        }
        var checked: String?
        if let manifest {
            guard let entry = manifest.entry(sha256: hash) else {
                throw BenchError("\(file) (\(hash)) is not a case of the manifest")
            }
            let mismatches = entry.mismatches(counts: facts.counts, problems: facts.problems)
            guard mismatches.isEmpty else {
                throw BenchError("\(file) does not match manifest case \(entry.name): \(mismatches.joined(separator: "; "))")
            }
            checked = "\(file) matches manifest case \(entry.name): \(entry.counts.count) counts, \(entry.problems.count) problems"
        }
        let records = (gate + more).map {
            BenchRecord(commit: commit, file: file, fileSHA256: hash, metric: $0.name, value: $0.value, unit: $0.unit)
        }
        let regressions = BenchHistory.regressions(of: records, against: try BenchHistory.read(history))
        try BenchHistory.append(records, to: history)
        return Result(records: records, regressions: regressions, checked: checked)
    }

    /// The gate metrics and the facts of what was loaded. The load is released on return, so
    /// it does not weigh on the stage metrics that follow.
    func measure(_ load: () async throws -> GateLoad) async throws -> ([Metric], GateFacts) {
        guard let baseline = footprint()?.current else { throw BenchError("memory sampling failed before loading") }
        let clock = ContinuousClock()
        let start = clock.now
        let loaded = try await load()
        try await loaded.indexed()
        let indexed = clock.now
        guard let peak = footprint()?.peak else { throw BenchError("memory sampling failed after loading") }
        let metrics: [Metric] = [
            ("g1.publish", (loaded.published - start) / .milliseconds(1), "ms"),
            ("g1.index", (indexed - loaded.published) / .milliseconds(1), "ms"),
            ("g1.peakMemory", Double(peak - baseline) / 1e6, "MB"),
        ]
        for metric in metrics where !(metric.value.isFinite && metric.value > 0) {
            throw BenchError("\(metric.name) not measured: \(metric.value)")
        }
        return (metrics, await loaded.facts())
    }
}
