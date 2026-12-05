import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Test func componentMoveKeepsUnrelatedStackedViaBytesAndStillRefusesMalformedChildren() async throws {
    func le(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func prop(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    let track = [UInt8(1)] + le(12, 2) + le(65535, 2) + le(65535, 2) + le(0, 2) + le(-1) + [10, 20, 30, 40, 50].flatMap { le($0) }
    var via = [UInt8](repeating: 0, count: 100)
    via[0] = 74; via[1] = 12; via[29] = 1; via[30] = 32; via[74] = 2
    via.replaceSubrange(3..<13, with: [UInt8](repeating: 255, count: 10))
    via.replaceSubrange(21..<29, with: le(500_000) + le(280_000))
    let viaRecord = [3] + le(via.count) + via
    let data = Data(TestCFB([("Tracks6/Data", [4] + le(track.count) + track), ("Vias6/Data", viaRecord),
        ("Components6/Data", prop("|X=100.0000mil|Y=200.0000mil|SOURCEDESIGNATOR=C1")),
        ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom"))]).bytes)
    let document = try await PcbDocument(data: data), component = try #require(document.board.components.ids.first(where: { _ in true }))
    #expect(document.problems.contains { $0.reason.kind == "approximation" })
    let moved = try MoveComponent(component: component, deltaX: 10, deltaY: -20).apply(to: document)
    let saved = try moved.preservingData(), container = try CompoundFile(data: saved)
    #expect(try container.stream("Vias6/Data").map { try container.bytes(of: $0) } == Data(viaRecord))
    let reopened = try await PcbDocument(data: saved), savedComponent = try #require(reopened.board.components.ids.first(where: { _ in true }))
    #expect(reopened.board.components[savedComponent]?.x == 1_000_010 && reopened.board.components[savedComponent]?.y == 1_999_980)
    let malformed = try await PcbDocument(data: CompoundFile(data: data).rebuilt(changing: ["Vias6/Data": Data([3] + le(300) + via)]))
    let malformedComponent = try #require(malformed.board.components.ids.first(where: { _ in true }))
    #expect(throws: CommandError.self) { try MoveComponent(component: malformedComponent, deltaX: 10, deltaY: -20).apply(to: malformed) }
}

@Test func pcbMoveUndoRedoRestoresExactSavedVersions() async throws {
    func le(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func prop(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    let payload = [UInt8(1)] + le(12,2) + le(65535,2) + le(65535,2) + le(0,2) + le(-1) + [10,20,30,40,50].flatMap { le($0) }
    let document = try await PcbDocument(data: Data(TestCFB([
        ("Tracks6/Data", [4] + le(payload.count) + payload),
        ("Components6/Data", prop("|X=100.0000mil|Y=200.0000mil|SOURCEDESIGNATOR=C1")),
        ("Board6/Data", prop("|LAYER1NAME=Top")),
    ]).bytes))
    let session = DocumentSession(document)
    let base = await session.current
    let component = document.board.components.ids.first(where: { _ in true })!
    try await session.apply(Transaction("move", base: base.token,
        commands: [MoveComponent(component: component, deltaX: 10, deltaY: -20)]))
    let moved = await session.current
    let movedBytes = try moved.document.preservingData()
    #expect(moved.token != base.token)
    try await session.undo()
    let undone = await session.current
    #expect(try undone.document.preservingData() == document.source.container.data)
    #expect(undone.token != base.token && undone.token != moved.token)
    try await session.redo()
    let redone = await session.current
    #expect(try redone.document.preservingData() == movedBytes)
    #expect(redone.token != moved.token)
    let failed = MoveComponent(component: component, deltaX: Int64.max, deltaY: 0)
    await #expect(throws: CommandError.self) { try await session.apply(Transaction("fail", base: redone.token, commands: [failed])) }
    #expect(await session.current.token == redone.token)
}

@Test func componentLayerReadsAsItsSide() async throws {
    func le(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func prop(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    let payload = [UInt8(1)] + le(12,2) + le(65535,2) + le(65535,2) + le(0,2) + le(-1) + [10,20,30,40,50].flatMap { le($0) }
    let document = try await PcbDocument(data: Data(TestCFB([
        ("Tracks6/Data", [4] + le(payload.count) + payload),
        ("Components6/Data", prop("|LAYER=BOTTOM|SOURCEDESIGNATOR=C1")),
        ("Board6/Data", prop("|LAYER1NAME=Top")),
    ]).bytes))
    func layer(_ named: String) -> String? {
        ObjectInfo.pcb(.component(document.board.components.ids.first(where: { _ in true })!), in: document.board) { _ in named }?.properties.first { $0.name == "Layer" }?.value
    }
    #expect(layer("L10") == "Bottom Layer (L10)")
    #expect(layer("Bottom Layer") == "Bottom Layer")
}
