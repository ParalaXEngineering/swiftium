import Foundation
import Testing

public enum GPUCoverage {
    /// The environment switch exercises unavailable coverage even on a developer's Metal-capable Mac.
    public static func requireMetal(_ available: Bool) throws {
        guard available, ProcessInfo.processInfo.environment["SWIFTIUM_TEST_METAL_UNAVAILABLE"] != "1" else {
            try Test.cancel("Metal unavailable: GPU assertions were not exercised")
        }
    }
}
