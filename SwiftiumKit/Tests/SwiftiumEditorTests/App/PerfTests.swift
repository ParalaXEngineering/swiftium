import Testing
@testable import SwiftiumEditor

#if DEBUG
// No resets: the counters are process-global and other tests share them, so these use names nothing else records.
@Test func perfCountsOneEventAndOneSpanPerName() {
    Perf.event("perfTests.event")
    Perf.begin("perfTests.span").end()
    let counts = Perf.counts()
    #expect(counts["perfTests.event"] == 1 && counts["perfTests.span"] == 1)
}
#endif

#if DEBUG
@Test func perfPhaseKeepsTheLastDurationAndNoCount() {
    PerfPhase.begin("perfTests.phase").end()
    #expect(PerfPhase.durations()["perfTests.phase"] != nil && Perf.counts()["perfTests.phase"] == nil)
}
#endif
