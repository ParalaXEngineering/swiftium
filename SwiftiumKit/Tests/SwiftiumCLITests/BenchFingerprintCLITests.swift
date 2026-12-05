#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumBench
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import swiftium

@Suite struct BenchFingerprintCLITests {
    @Test func warmLoadRefusesReplacedInputFingerprint() async throws {
        let folder = Corpus.package.appending(path: ".build/l2-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Board.PcbDoc"), original = PCBViewerFixture.board()
        try original.write(to: file)
        var metrics: [Metric] = []
        try await fileMetrics(original, of: file, profile: false, into: &metrics)
        #expect(metrics.contains { $0.0 == "pcb.load" })
        metrics = []
        await #expect(throws: CommandError.refused(reason: "Benchmark input changed during warm load")) {
            try await fileMetrics(original, of: file, profile: false, into: &metrics) {
                // Same decoded board, different retained bytes: its fingerprint must still differ.
                try (original + Data([0])).write(to: file)
            }
        }
    }
}
#endif
