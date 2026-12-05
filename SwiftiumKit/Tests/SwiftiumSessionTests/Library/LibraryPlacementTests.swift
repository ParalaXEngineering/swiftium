import Foundation
import Testing
import SwiftiumModel
import SwiftiumSession

@Test func libraryPlacementDefaultsNumberingAndRememberedTemplates() throws {
    let value = LibraryPlacement.defaultPrimitive(.pin, schematic: true)
    guard case let .node(defaultPin) = value else { Issue.record("Expected pin"); return }
    #expect(defaultPin.part == LibraryPlacement.followView)
    #expect(PlacementSequence.first(after: ["A09", "A2"]) == "A10")
    #expect(LibraryPlacement.nextDesignator(in: nil, remembered: "23") == "23")
    #expect(PlacementSequence.incremented("NoSuffix") == "NoSuffix")
    #expect(PlacementSequence.incremented("009") == "010")
    let placed = try #require(LibraryPlacement.primitives(.pin, points: [.init(x: 1_000_000, y: 2_000_000)], schematic: true,
                                                        part: 2, displayMode: 1, designator: "A10").first)
    #expect(LibraryPlacement.designator(of: placed) == "A10")
    let template = LibraryPlacement.rememberedTemplate(placed, part: 2, displayMode: 1)
    let next = try #require(LibraryPlacement.primitives(.pin, points: [.init()], schematic: true, template: template,
                                                      part: 3, displayMode: 2, designator: "A11").first)
    guard case let .node(node) = next else { Issue.record("Expected pin"); return }
    #expect(node.part == 3 && node.displayMode == 2)
    #expect(LibraryPlacement.designator(of: next) == "A11")
    #expect(LibraryPlacement.transformedTemplate(next, quarterTurns: -1) == LibraryPlacement.transformedTemplate(next, quarterTurns: 3))
    guard case let .node(rotated) = LibraryPlacement.transformedTemplate(next, quarterTurns: 1) else { return }
    if case let .pin(_, flags, _, _) = rotated.content, case let .pin(_, oldFlags, _, _) = node.content {
        #expect(flags & 3 == ((oldFlags & 3) + 1) % 4)
    } else { Issue.record("Expected pin content") }
}

@Test func libraryPlacementGeometryAndTypedPrecedence() throws {
    let points: [SchematicPoint] = [.init(x: 0, y: 0), .init(x: 1_000_000, y: 0), .init(x: 1_000_000, y: 1_000_000)]
    let tracks = try LibraryPlacement.primitives(.track, points: points, schematic: false, layer: .init(0x0100_0002))
    #expect(tracks.count == 2)
    guard case let .track(track) = tracks[1] else { Issue.record("Expected track"); return }
    #expect(track.startX == 1_000_000 && track.endY == 1_000_000 && track.header.layer == PcbLayer(0x0100_0002))
    let circle = try #require(LibraryPlacement.primitives(.circle, points: Array(points.prefix(2)), schematic: false).first)
    guard case let .arc(arc) = circle else { Issue.record("Expected arc"); return }
    #expect(arc.radius == 1_000_000 && arc.startAngle == 0 && arc.endAngle == 360)
    let pad = LibraryPlacement.defaultPrimitive(.pad, schematic: false)
    let rotated = LibraryPlacement.transformedTemplate(pad, quarterTurns: 1, flip: true)
    let result = try #require(LibraryPlacement.primitives(.pad, points: [points[2]], schematic: false, typed: rotated,
                                                       layer: .init(0x0100_0002), designator: "9").first)
    guard case let .pad(row) = result else { Issue.record("Expected pad"); return }
    #expect(row.rotation == 90 && row.designator == "1")
    #expect(row.header.layer == LibraryPlacement.topLayer)
    #expect(row.x == 1_000_000 && row.y == 1_000_000)
    #expect(throws: CommandError.self) { try LibraryPlacement.primitives(.track, points: points, schematic: false, template: pad) }
}

@Test func libraryPlacementSequenceCompletesAndSuppressesDoubleClickTail() {
    var sequence = PlacementSequence(.track)
    let date = Date(timeIntervalSince1970: 100), a = SchematicPoint(), b = SchematicPoint(x: 1_000_000, y: 0)
    #expect(sequence.click(a, at: date) == nil)
    #expect(sequence.click(b, at: date.addingTimeInterval(1)) == nil)
    #expect(sequence.click(b, at: date.addingTimeInterval(2)) == [a, b])
    #expect(sequence.click(b, at: date.addingTimeInterval(2.1)) == nil)
    #expect(!sequence.inProgress)
    #expect(LibraryPlacement.wholeSegments([]).isEmpty)
    #expect(LibraryPlacement.wholeSegments([a, b, a, b, a]) == [a, b, a, b])
    #expect(PlacementSequence(.ellipse).count == 3)
    #expect(PlacementSequence(.ellipticalArc).repeatsFrom == 3)
}

@Test func libraryPlacementDefaultAndIncompleteGeometryAreSharedValues() throws {
    let a = SchematicPoint(x: 1_000_000, y: 2_000_000)
    #expect(PlacementTool.pin.floats && PlacementTool.port.floats && !PlacementTool.arc.floats)
    #expect(PlacementSequence.defaultPoints(tool: .pin, at: a, grid: 1_000_000) == [a])
    #expect(PlacementSequence.defaultPoints(tool: .rectangle, at: a, grid: 1_000_000) ==
            [a, .init(x: 5_000_000, y: 4_000_000)])
    #expect(PlacementSequence.defaultPoints(tool: .ellipse, at: a, grid: 1_000_000) ==
            [a, .init(x: 5_000_000, y: 2_000_000), .init(x: 1_000_000, y: 4_000_000)])
    let polygon = PlacementSequence.defaultPoints(tool: .polygon, at: a, grid: 1_000_000)
    #expect(polygon == [a, .init(x: 5_000_000, y: 2_000_000), .init(x: 5_000_000, y: 4_000_000), .init(x: 1_000_000, y: 4_000_000)])
    #expect(polygon.count >= PlacementSequence(.polygon).minimum)
    guard case let .node(node) = try #require(LibraryPlacement.primitives(.polygon, points: polygon, schematic: true).first) else { Issue.record("Expected polygon"); return }
    #expect(node.record == .polygon && node.content == .path(polygon, closed: true))
    #expect(PlacementSequence.defaultPoints(tool: .rectangle, at: a, grid: .nan) == [a])
    var arc = PlacementSequence(.arc)
    _ = arc.click(a)
    #expect(try arc.draftPoints(tool: .arc, pointer: .init(x: 3_000_000, y: 2_000_000), grid: 1_000_000) ==
            [a, .init(x: 3_000_000, y: 2_000_000), .init(x: 1_000_000, y: 4_000_000)])
    let bezier = PlacementSequence(.bezier)
    #expect(try bezier.draftPoints(tool: .bezier, pointer: a, grid: 1_000_000) ==
            [a, .init(x: 1_000_000, y: 4_000_000), .init(x: 5_000_000, y: 4_000_000), .init(x: 5_000_000, y: 2_000_000)])
    var overflow = PlacementSequence(.arc)
    _ = overflow.click(.init(x: .min, y: 0))
    #expect(throws: CommandError.self) {
        try overflow.draftPoints(tool: .arc, pointer: .init(x: .max, y: 0), grid: 1_000_000)
    }
}
