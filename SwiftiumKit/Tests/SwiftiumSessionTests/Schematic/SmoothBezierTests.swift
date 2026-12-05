import Foundation
import Testing
import SwiftiumModel
import SwiftiumSession

@Test func smoothBezierElevatesThreeClicksWithExactTickRounding() throws {
    #expect(try PlacementSequence.smoothBezier([.init(), .init(x: 3, y: 6), .init(x: 9)]) ==
            [.init(), .init(x: 2, y: 4), .init(x: 5, y: 4), .init(x: 9)])
    // Fractions round symmetrically, including coordinates beyond Double's exact integer range.
    let a = Int64(9_007_199_254_740_993)
    #expect(try PlacementSequence.smoothBezier([.init(x: a), .init(x: a + 1, y: -1), .init(x: a + 2, y: -2)]) ==
            [.init(x: a), .init(x: a + 1, y: -1), .init(x: a + 1, y: -1), .init(x: a + 2, y: -2)])
    // The two-thirds multiplication itself must not overflow for a representable offset.
    #expect(try PlacementSequence.smoothBezier([.init(), .init(x: .max), .init()])[1].x == 6_148_914_691_236_517_205)
}

@Test func smoothBezierFiveClicksKeepEveryJointTangentEqualInTicks() throws {
    let clicks: [SchematicPoint] = [.init(x: -5, y: 7), .init(x: 2, y: 11), .init(x: 13, y: -2), .init(x: 25, y: 8), .init(x: 40, y: -9)]
    let points = try PlacementSequence.smoothBezier(clicks)
    #expect(points.count == 10)
    #expect([points[0], points[3], points[6], points[9]] == [clicks[0]] + clicks.dropFirst(2))
    for i in [3, 6] {
        #expect(points[i].x - points[i - 1].x == points[i + 1].x - points[i].x)
        #expect(points[i].y - points[i - 1].y == points[i + 1].y - points[i].y)
    }
}

@Test func smoothBezierDraftUsesTwoClicksAndPointerAndFinishesAtThree() throws {
    var sequence = PlacementSequence(.bezier)
    let clicks: [SchematicPoint] = [.init(), .init(x: 3, y: 6), .init(x: 9)]
    let now = Date.now
    #expect(sequence.click(clicks[0], at: now) == nil)
    #expect(sequence.end() == nil)
    _ = sequence.click(clicks[0], at: now)
    _ = sequence.click(clicks[1], at: now + 1)
    #expect(try sequence.draftPoints(tool: .bezier, pointer: clicks[2], grid: 1_000_000) == PlacementSequence.smoothBezier(clicks))
    #expect(try sequence.draftPoints(tool: .bezier, pointer: clicks[1], grid: 1_000_000) == PlacementSequence.smoothBezier([clicks[0], clicks[1], clicks[1]]))
    #expect(sequence.end() == nil)
    for (i, point) in clicks.enumerated() { #expect(sequence.click(point, at: now + Double(i)) == nil) }
    #expect(try sequence.draftPoints(tool: .bezier, pointer: clicks.last, grid: 1_000_000) == PlacementSequence.smoothBezier(clicks))
    #expect(sequence.end() == clicks)
    for (i, point) in clicks.enumerated() { _ = sequence.click(point, at: now + Double(i)) }
    #expect(sequence.click(clicks[2], at: now + 2.1) == clicks)
    #expect(!sequence.inProgress)
}

@Test func smoothBezierRefusesIncompleteClicksAndDrawingExtentOverflow() {
    #expect(throws: CommandError.invalidArgument("Not enough placement points")) {
        try PlacementSequence.smoothBezier([.init(), .init(x: 1)])
    }
    for clicks: [SchematicPoint] in [
        [.init(x: .min), .init(x: .max), .init()],
        [.init(), .init(y: .max), .init(y: .min)],
        [.init(), .init(x: .min), .init(), .init()],
        [.init(), .init(), .init(y: .max / 2 + 1), .init()]
    ] {
        #expect(throws: CommandError.invalidArgument("Drawing extent overflow")) { try PlacementSequence.smoothBezier(clicks) }
    }
}
