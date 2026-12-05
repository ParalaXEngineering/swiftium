import CryptoKit
import Darwin
import Foundation

/// One line of `resources/bench/history.jsonl` (dev plan section 8).
public struct BenchRecord: Codable, Sendable, Equatable {
    public var date: Date
    public var machine: String
    public var os: String
    public var config: String
    public var commit: String
    public var file: String
    public var fileSHA256: String
    public var metric: String
    public var value: Double
    public var unit: String

    public init(
        date: Date = .now, machine: String = Machine.model, os: String = Machine.os,
        config: String = Machine.config, commit: String, file: String, fileSHA256: String,
        metric: String, value: Double, unit: String
    ) {
        self.date = date
        self.machine = machine
        self.os = os
        self.config = config
        self.commit = commit
        self.file = file
        self.fileSHA256 = fileSHA256
        self.metric = metric
        self.value = value
        self.unit = unit
    }
}

public enum Machine {
    /// Hardware model, for example `Mac13,2` or `iPhone18,1`.
    public static let model: String = {
        #if os(macOS)
        let name = "hw.model"
        #else
        let name = "hw.machine"
        #endif
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }()

    public static let os = ProcessInfo.processInfo.operatingSystemVersionString

    /// This process's physical footprint (`task_info` `TASK_VM_INFO` `phys_footprint`, what
    /// iOS memory limits count; clean memory-mapped file pages are not included) and its
    /// lifetime peak (`ledger_phys_footprint_peak`), in bytes; nil when `task_info` fails.
    public static func footprint() -> (current: Int, peak: Int)? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (Int(info.phys_footprint), Int(info.ledger_phys_footprint_peak))
    }

    #if DEBUG
    public static let config = "debug"
    #else
    public static let config = "release"
    #endif
}

public struct Regression: Sendable, Equatable {
    public var record: BenchRecord
    public var best: Double
}

public enum BenchHistory {
    /// Allowed slowdown over the best value before a metric is flagged.
    public static let tolerance = 0.10

    public static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func line(_ record: BenchRecord) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(record), as: UTF8.self)
    }

    /// Reads every record; a missing file is an empty history.
    public static func read(_ url: URL) throws -> [BenchRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .map { try decoder.decode(BenchRecord.self, from: Data($0.utf8)) }
    }

    public static func append(_ records: [BenchRecord], to url: URL) throws {
        let text = try records.map { try line($0) + "\n" }.joined()
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            manager.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// Records more than `tolerance` worse than the best earlier value for the same
    /// machine, build config, file content and metric.
    // ponytail: every metric is lower-is-better (time, memory); add a direction field
    // when a higher-is-better metric (fps) is recorded.
    public static func regressions(of records: [BenchRecord], against history: [BenchRecord]) -> [Regression] {
        records.compactMap { record in
            let best = history.filter {
                $0.machine == record.machine && $0.config == record.config
                    && $0.fileSHA256 == record.fileSHA256 && $0.metric == record.metric
            }.map(\.value).min()
            guard let best, record.value > best * (1 + tolerance) else { return nil }
            return Regression(record: record, best: best)
        }
    }
}

/// The expected results of gate cases (`resources/bench/g1-manifest.json`, dev plan 5), from a source
/// independent of the importer: for files, rows per kind and cut problems from the record
/// walk of an independent Python oracle; for synthetic boards, the
/// primitive and pour point counts of the dev plan. Names, hashes and numbers only.
public struct GateManifest: Codable, Sendable, Equatable {
    public var source: String
    public var cases: [Case]

    public init(source: String, cases: [Case]) {
        self.source = source
        self.cases = cases
    }

    public struct Case: Codable, Sendable, Equatable {
        /// `R1`, `100k`.
        public var name: String
        public var file: String
        /// The file's SHA-256, or the history key of a synthetic board.
        public var sha256: String
        /// Rows per kind (`tracks`, ...; synthetic: `primitives`, `pourPoints`).
        public var counts: [String: Int]
        /// Every problem the load reports, as `<stream path>@<offset>`.
        public var problems: [String]

        public init(name: String, file: String, sha256: String, counts: [String: Int], problems: [String]) {
            self.name = name
            self.file = file
            self.sha256 = sha256
            self.counts = counts
            self.problems = problems
        }

        /// How measured counts and problems differ from this case; empty when they match.
        /// Kinds the case does not list are not checked; problems compare as sets.
        public func mismatches(counts measured: [String: Int], problems found: [String]) -> [String] {
            var out = counts.sorted { $0.key < $1.key }.compactMap { kind, expected in
                measured[kind] == expected ? nil : "\(kind) \(measured[kind].map(String.init) ?? "missing"), expected \(expected)"
            }
            if found.sorted() != problems.sorted() {
                out.append("problems \(found.sorted()), expected \(problems.sorted())")
            }
            return out
        }
    }

    public static func read(_ url: URL) throws -> GateManifest {
        try JSONDecoder().decode(GateManifest.self, from: Data(contentsOf: url))
    }

    public func entry(sha256: String) -> Case? { cases.first { $0.sha256 == sha256 } }
}
