import Foundation
import Testing
import SwiftiumDerived
import SwiftiumModel

@Suite struct BoardDrawingTests {
    static let mm = 10_000_000 / 25.4
    /// A 50 x 30 mm board: U1 on top with a 3D body, R1 on the bottom with only pads.
    static func board() -> (Board, [[ScenePoint]]) {
        var board = Board()
        let u1 = board.components.append(.init(layer: PcbLayer(0x01000001), x: 100_000, y: 100_000, rotation: 0, designator: "U1", pattern: "SOIC"))
        let r1 = board.components.append(.init(layer: PcbLayer(0x0100FFFF), x: 1_500_000, y: 600_000, rotation: 0, designator: "R1", pattern: "R0603"))
        let body = board.contours.append(outline: [.init(x: 50_000, y: 50_000), .init(x: 150_000, y: 50_000), .init(x: 150_000, y: 150_000), .init(x: 50_000, y: 150_000)])
        _ = board.bodies.append(.init(header: .init(layer: PcbLayer(57), component: u1), contours: body, standoffHeight: 0, overallHeight: 10))
        let shape = PadShape(shape: 1, sizeX: 40_000, sizeY: 40_000)
        for x in [Int64(1_450_000), 1_550_000] {
            board.pads.append(Pad(header: .init(layer: PcbLayer(0x0100FFFF), component: r1), designator: "1", x: x, y: 600_000,
                                  top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0))
        }
        let w = 50 * mm, h = 30 * mm
        return (board, [[.init(x: 0, y: 0), .init(x: w, y: 0), .init(x: w, y: h), .init(x: 0, y: h)]])
    }
    static let title = BoardDrawing.Title(project: "Demo", board: "Demo.PcbDoc", revision: "B", date: "2026-11-30")
    static func texts(_ page: SchematicOutputPage) -> [SceneText] {
        page.scene.objects.compactMap { if case let .text(t) = $0.geometry { t } else { nil } }
    }

    /// Top then bottom page; each side lists only its components, the bottom view mirrors X, all objects are schematic-layer.
    @Test func assemblyHasOnePagePerSideWithItsDesignatorsAndMirrorsTheBottom() throws {
        let (board, rings) = Self.board()
        let pages = try BoardDrawing.assembly(board: board, rings: rings, title: Self.title)
        #expect(pages.map(\.name) == ["Assembly Top", "Assembly Bottom"])
        let top = Self.texts(pages[0]), bottom = Self.texts(pages[1])
        #expect(top.contains { $0.text == "U1" } && !top.contains { $0.text == "R1" })
        #expect(bottom.contains { $0.text == "R1" } && !bottom.contains { $0.text == "U1" })
        #expect(top.contains { $0.text == "Project: Demo" } && top.contains { $0.text.contains("Revision: B") && $0.text.contains("2026-11-30") })
        #expect(pages.allSatisfy { $0.scene.objects.allSatisfy { $0.layer == .schematic } })
        // Page = board + 20 mm margins; U1's body centre (10 um ticks: x 100,000) sits 20 mm + 0.254 mm from the left edge; R1 on
        // the mirrored bottom page sits 20 mm + (50 mm - 3.81 mm) from it.
        let u1 = try #require(top.first { $0.text == "U1" }), r1 = try #require(bottom.first { $0.text == "R1" })
        #expect(abs(u1.anchor.x - (20 * Self.mm + 100_000)) < 1)
        #expect(abs(r1.anchor.x - (20 * Self.mm + 50 * Self.mm - 1_500_000)) < 1)
        // R1 has no body: its pads' extent (1,430,000...1,570,000) is drawn as a rectangle.
        let tracks = pages[1].scene.objects.filter { if case .track = $0.geometry { true } else { false } }
        #expect(tracks.count >= 4 + 4)
    }

    /// Tools merge by size and plating, slots apart, plated first; the fab page draws a symbol per hit, both dimensions,
    /// the stack rows and the default notes.
    @Test func fabricationDrillTableStackDimensionsAndNotes() throws {
        let (_, rings) = Self.board()
        let p = ScenePoint(x: 1_000_000, y: 1_000_000)
        let tools: [(tool: PCBFabrication.DrillTool, centers: [ScenePoint])] = [
            (.init(file: "Board-PTH-L1-L2.drl", diameterMM: 0.3, hits: 2), [p, p]),
            (.init(file: "Board-PTH-L1-L2-slots.drl", diameterMM: 0.8, hits: 1), [p]),
            (.init(file: "Board-NPTH-L1-L2.drl", diameterMM: 3.2, hits: 4), [p, p, p, p]),
            (.init(file: "Board-PTH-L1-L4.drl", diameterMM: 0.3, hits: 3), [p, p, p]),
        ]
        let drills = BoardDrawing.drillTable(tools)
        #expect(drills.map(\.symbol) == ["A", "B", "C"])
        #expect(drills.map(\.count) == [5, 1, 4] && drills.map(\.plated) == [true, true, false] && drills.map(\.slot) == [false, true, false])
        let stack: [PCB3DParameters.StackLayer] = [.init(name: "Top Layer", layer: PcbLayer(0x01000001), kind: .signal, thicknessTicks: 13_780),
                                                   .init(name: "Core", layer: PcbLayer(0), kind: .core, thicknessTicks: 600_000)]
        let pages = try BoardDrawing.fabrication(rings: rings, drills: drills, stack: stack, notes: ["", " "], title: Self.title)
        let texts = Self.texts(try #require(pages.first)).map(\.text)
        #expect(pages.count == 1)
        #expect(texts.contains("50.00 mm") && texts.contains("30.00 mm"))
        #expect(texts.filter { $0 == "A" }.count == 1 + 5 && texts.contains("0.800 slot") && texts.contains("NPTH") && texts.contains("10"))
        #expect(texts.contains("Top Layer") && texts.contains("Core") && texts.contains("1.559"))
        #expect(texts.contains("1. " + BoardDrawing.defaultNotes[0]))
        let custom = try BoardDrawing.fabrication(rings: rings, drills: [], stack: [], notes: ["Use blue mask."], title: Self.title)
        #expect(Self.texts(custom[0]).contains { $0.text == "1. Use blue mask." })
    }
}
