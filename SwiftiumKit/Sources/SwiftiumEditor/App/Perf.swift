import os
import Synchronization

/// Instruments Points of Interest signposts for profiling sessions (names listed in gui-handoff.md).
public enum Perf {
    static let signposter = OSSignposter(subsystem: "engineering.paralax.Swiftium", category: .pointsOfInterest)
    /// An open interval; carry it across awaits, `end` it once (`discarded` marks work thrown away).
    public struct Span: Sendable {
        let name: StaticString, state: OSSignpostIntervalState
        public func end(discarded: Bool = false) {
            if discarded { signposter.endInterval(name, state, "discarded") } else { signposter.endInterval(name, state) }
        }
    }
    /// Own ID per span: same-name intervals nest and overlap.
    public static func begin(_ name: StaticString) -> Span { count(name); return Span(name: name, state: signposter.beginInterval(name, id: signposter.makeSignpostID())) }
    /// Counts one evaluation; `let _ = Perf.event(...)` is legal in a ViewBuilder.
    public static func event(_ name: StaticString) { count(name); signposter.emitEvent(name) }
    #if DEBUG
    private static let tally = Mutex<[String: Int]>([:])
    private static func count(_ name: StaticString) { tally.withLock { $0["\(name)", default: 0] += 1 } }
    /// Debug only: per-name `event`/`begin` counts, for hosted tests that baseline the work of one action.
    public static func counts() -> [String: Int] { tally.withLock { $0 } }
    public static func resetCounts() { tally.withLock { $0 = [:] } }
    private static let bodies = Mutex<[String: Int]>([:])
    /// Debug only, not signposted: one run of a shell view's body (`let _ = Perf.body(...)`). Its own tally, so the hosted
    /// scenarios that predate it keep their `counts()`; the invalidation scenarios merge `bodyCounts()` in.
    public static func body(_ name: StaticString) { bodies.withLock { $0["\(name)", default: 0] += 1 } }
    public static func bodyCounts() -> [String: Int] { bodies.withLock { $0 } }
    public static func resetBodyCounts() { bodies.withLock { $0 = [:] } }
    #else
    @inline(__always) private static func count(_ name: StaticString) {}
    @inline(__always) public static func body(_ name: StaticString) {}
    #endif
}

/// The last duration of each named phase, for the `PERF-PHASE` lines of package timing tests (Debug only; Release records
/// nothing). Not signposted and not in `Perf.counts()`, so hosted work-count scenarios are unchanged. `end` a mark only on the
/// path that did the work: a cancelled run leaves the previous duration.
public enum PerfPhase {
    public struct Mark: Sendable {
        #if DEBUG
        let name: StaticString, start = ContinuousClock.now
        #endif
        public func end() {
            #if DEBUG
            let elapsed = ContinuousClock.now - start
            PerfPhase.last.withLock { $0["\(name)"] = elapsed }
            #endif
        }
    }
    #if DEBUG
    public static func begin(_ name: StaticString) -> Mark { Mark(name: name) }
    static let last = Mutex<[String: Duration]>([:])
    public static func durations() -> [String: Duration] { last.withLock { $0 } }
    public static func reset() { last.withLock { $0 = [:] } }
    #else
    @inline(__always) public static func begin(_ name: StaticString) -> Mark { Mark() }
    #endif
}
