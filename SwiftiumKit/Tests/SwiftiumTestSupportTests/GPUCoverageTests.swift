import SwiftiumTestSupport
import Testing

@Test func unavailableMetalCancelsCoverage() throws {
    try GPUCoverage.requireMetal(false)
    Issue.record("Unavailable Metal must cancel rather than pass the GPU assertions")
}
