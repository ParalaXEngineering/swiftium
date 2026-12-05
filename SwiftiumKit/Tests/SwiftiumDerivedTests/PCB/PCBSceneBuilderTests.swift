import Dispatch
import Foundation
import Synchronization
import Testing
@testable import SwiftiumDerived
import SwiftiumModel

/// DF-342: `ClaimedJobs` runs every job exactly once, whatever the helper count and pool state.
private func runCounted(jobs: Int, helpers: Int) -> [Int] {
    let counts = Mutex([Int](repeating: 0, count: jobs))
    ClaimedJobs(jobs, helpers: helpers) { i in counts.withLock { $0[i] += 1 } }.finish()
    return counts.withLock { $0 }
}

/// A sync wrapper, so a pool thread can block (the compiler refuses `wait` inside an async closure).
private func blockBounded(_ s: DispatchSemaphore) -> DispatchTimeoutResult { s.wait(timeout: .now() + 20) }

@Test func claimedJobsRunEachJobOnceWithMoreHelpersThanJobs() {
    #expect(runCounted(jobs: 5, helpers: 12) == [1, 1, 1, 1, 1])
}

@Test func claimedJobsRunOnTheCallerWithoutHelpers() {
    #expect(runCounted(jobs: 20, helpers: 0) == [Int](repeating: 1, count: 20))
}

@Test func claimedJobsRunASingleJob() {
    #expect(runCounted(jobs: 1, helpers: 3) == [1])
}

@Test(.timeLimit(.minutes(1))) func claimedJobsFinishWhileTheCooperativePoolIsOccupied() {
    let release = DispatchSemaphore(value: 0)
    let started = DispatchSemaphore(value: 0)
    let n = ProcessInfo.processInfo.activeProcessorCount
    // Every blocker ends by itself (20 s timeout) and all are released on every exit.
    defer { for _ in 0..<n { release.signal() } }
    for _ in 0..<n { Task.detached { started.signal(); _ = blockBounded(release) } }
    // Other tests may occupy pool threads: wait at most ~5 s in total, then proceed with however many started.
    let deadline = DispatchTime.now() + 5
    for _ in 0..<max(n - 1, 1) {
        if started.wait(timeout: deadline) == .timedOut { break }
    }
    // Run from a plain thread-blocking context: the caller must run the jobs itself.
    let counts = runCounted(jobs: 40, helpers: 4)
    #expect(counts == [Int](repeating: 1, count: 40))
}

/// DF-354: a scene records the names its texts looked up, and a patch keeps the previous scene's ones (never drops a read: a later
/// parameter change must still rebuild it).
@Test func sceneTextReadsAreRecordedAndAPatchKeepsThePreviousOnes() throws {
    var board = Board()
    let top = PcbLayer(0x01000001)
    for (i, text) in [".Revision", "Plain"].enumerated() {
        board.texts.append(PcbText(header: PrimitiveHeader(layer: top), x: 0, y: Int64(i) * 100, height: 20, strokeWidth: 2, rotation: 0,
                                   mirrored: false, kind: 0, font: "", text: text, strokeFont: 1))
    }
    let context = PCBTextContext(parameters: ["Revision": "A", "Maker": "M"], now: Date(timeIntervalSince1970: 0))
    let scene = PCBScene(board, text: context)
    #expect(scene.textReads.contains("REVISION") && !scene.textReads.contains("MAKER"))
    #expect(context.agrees(with: .init(parameters: ["Revision": "A", "Maker": "other"], now: Date(timeIntervalSince1970: 0)), over: scene.textReads))
    #expect(!context.agrees(with: .init(parameters: ["REVISION": "B", "Maker": "M"], now: Date(timeIntervalSince1970: 0)), over: scene.textReads))
    var edited = board
    let first = try #require(ID<PcbText>(board.document, 0)), second = try #require(ID<PcbText>(board.document, 1))
    var plain = try #require(board.texts[first]); plain.text = "Fixed"; try edited.texts.update(first, to: plain)
    var maker = try #require(board.texts[second]); maker.text = ".Maker"; try edited.texts.update(second, to: maker)
    let patched = try #require(PCBScene(patching: scene, from: board, to: edited))
    #expect(patched.textReads.isSuperset(of: ["REVISION", "MAKER"]))
    #expect(PCBScene(edited, text: context).textReads.contains("MAKER") && !PCBScene(edited, text: context).textReads.contains("REVISION"))
}
