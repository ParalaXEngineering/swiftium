import Foundation
import SwiftiumModel
import Testing

/// Stage 2 performance scenarios (workflow.md "Performance"): a scenario test prints its timing line and checks its work counts
/// against its entry in `tools/perf-baseline.json`. Counts: `WorkCount` (package) and `Perf.counts()` (app), measured in Debug.
public enum PerfBaseline {
    public enum Class: String, Sendable, Decodable { case interactive, loading, background }
    struct Scenario: Decodable { let test: String, `class`: Class, limits: [String: Int], ms: Double? }
    struct File: Decodable { let scenarios: [String: Scenario] }

    public static let file = Corpus.repo.appending(path: "tools/perf-baseline.json")

    /// Debug wall-time targets are a goal, enforced only when the process runs alone (`tools/perf_check.py` sets
    /// `SWIFTIUM_PERF_STRICT=1`); in a parallel run they print `PERF-NOTE` instead. Work counts are always enforced.
    public static var enforcesTimings: Bool { ProcessInfo.processInfo.environment["SWIFTIUM_PERF_STRICT"] == "1" }

    /// Expects `elapsed < limit` when `enforcesTimings`, else prints `PERF-NOTE target not enforced (parallel run): <name> <ms> ms`
    /// when the target is missed.
    public static func expectWithin(_ name: String, _ elapsed: Duration, _ limit: Duration, sourceLocation: SourceLocation = #_sourceLocation) {
        if enforcesTimings { #expect(elapsed < limit, "\(name) \(elapsed)", sourceLocation: sourceLocation) }
        else if elapsed >= limit {
            let (s, a) = elapsed.components
            print("PERF-NOTE target not enforced (parallel run): \(name) " + String(format: "%.1f", Double(s) * 1000 + Double(a) / 1e15) + " ms")
        }
    }

    /// `PERF <scenario> class=<interactive|loading|background> ms=<value>`, the line the `perf` agent collects.
    public static func line(_ scenario: String, _ kind: Class, _ elapsed: Duration) -> String {
        let (seconds, attoseconds) = elapsed.components
        return "PERF \(scenario) class=\(kind.rawValue) ms=" + String(format: "%.1f", Double(seconds) * 1000 + Double(attoseconds) / 1e15)
    }

    /// Prints the timing line and `PERF-COUNTS <scenario> name=value ...`, then fails for each count above the scenario's limit
    /// (a limit key missing from the counts fails, except an app `Perf` name of a hosted scenario, which `Perf.counts()` omits
    /// when zero), for a measured count above 0 whose name has no limit (`unlisted work`), for a class other than the file's, and for a scenario
    /// missing from the file (listing the measured counts). An entry with no limits yet only prints.
    public static func check(_ scenario: String, _ kind: Class, _ elapsed: Duration, _ counts: [String: Int], file: URL = file,
                             sourceLocation: SourceLocation = #_sourceLocation) {
        let measured = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        print(line(scenario, kind, elapsed))
        print("PERF-COUNTS \(scenario) \(measured)")
        let entry: Scenario?
        do { entry = try JSONDecoder().decode(File.self, from: Data(contentsOf: file)).scenarios[scenario] } catch {
            Issue.record("\(file.path): \(error)", sourceLocation: sourceLocation); return
        }
        guard let entry else { Issue.record("no \(scenario) entry in \(file.path); measured: \(measured)", sourceLocation: sourceLocation); return }
        #expect(entry.class == kind, "\(scenario) class \(kind.rawValue), file \(entry.class.rawValue)", sourceLocation: sourceLocation)
        let hosted = entry.test.hasPrefix("SwiftiumAppTests/")
        for (name, limit) in entry.limits.sorted(by: { $0.key < $1.key }) {
            guard let count = counts[name] ?? (hosted && !name.hasPrefix("work.") ? 0 : nil) else {
                Issue.record("\(scenario) has no count \(name) (renamed?); measured: \(measured)", sourceLocation: sourceLocation); continue
            }
            if count > limit { Issue.record("\(scenario) \(name)=\(count) > \(limit)", sourceLocation: sourceLocation) }
        }
        // `checkEncodes` (repour-opt I1) is gated where listed only: every commit check counts it, and the entries predating it
        // gate the check itself (`check`). ponytail: list it in those entries once their values are measured.
        for (name, count) in counts.sorted(by: { $0.key < $1.key }) where count > 0 && entry.limits[name] == nil && !entry.limits.isEmpty && !name.hasSuffix(".checkEncodes") {
            Issue.record("\(scenario) unlisted work \(name)=\(count); measured: \(measured)", sourceLocation: sourceLocation)
        }
    }

    #if DEBUG
    /// `document`'s `WorkCount` counts, zeros included, keyed `<prefix><kind>`.
    public static func work(_ document: DocumentID, prefix: String = "work.") -> [String: Int] {
        Dictionary(uniqueKeysWithValues: WorkCount.counts(document).map { (prefix + $0.key.rawValue, $0.value) })
    }
    #endif
}
