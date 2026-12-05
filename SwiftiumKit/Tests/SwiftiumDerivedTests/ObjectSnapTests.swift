import Testing
@testable import SwiftiumDerived

@Test func objectSnapChoosesNearestWithinScreenReach() {
    let a = ScenePoint(x: 103, y: 200), b = ScenePoint(x: 101, y: 200)
    #expect(ObjectSnap.nearest([a, b], to: .init(x: 100, y: 200), ticksPerPoint: 1) == b)
    #expect(ObjectSnap.nearest([a], to: .init(x: 97, y: 200), ticksPerPoint: 1) == nil)
    #expect(ObjectSnap.nearest([a], to: .init(x: 97, y: 200), ticksPerPoint: 2) == a)
    #expect(ObjectSnap.nearest([], to: a, ticksPerPoint: 1) == nil)
    #expect(ObjectSnap.nearest([a], to: a, ticksPerPoint: .nan) == nil)
    #expect(ObjectSnap.nearest([a, b], to: .init(x: 102, y: 200), ticksPerPoint: 1) == a)
}
