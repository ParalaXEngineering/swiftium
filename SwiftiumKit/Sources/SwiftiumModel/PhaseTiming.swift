import Foundation

/// Env-gated phase timer: prints `DBLIB-PHASE <name>=<ms>ms` only when SWIFTIUM_TIMING=1; off costs one bool check.
public enum PhaseTiming {
    public static let enabled = ProcessInfo.processInfo.environment["SWIFTIUM_TIMING"] == "1"
    public static func measure<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        guard enabled else { return try body() }
        let start = ContinuousClock.now
        defer { report(name, ContinuousClock.now - start) }
        return try body()
    }
    public static func measure<T>(_ name: String, isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T) async rethrows -> T {
        guard enabled else { return try await body() }
        let start = ContinuousClock.now
        defer { report(name, ContinuousClock.now - start) }
        return try await body()
    }
    public static func report(_ name: String, _ duration: Duration) {
        guard enabled else { return }
        let c = duration.components
        print("DBLIB-PHASE \(name)=\(Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15)ms")
    }
    /// Prints a value that is not a duration (row counts).
    public static func note(_ name: String, _ value: Int) { if enabled { print("DBLIB-PHASE \(name)=\(value)") } }
}
