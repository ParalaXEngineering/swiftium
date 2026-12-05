import Foundation
import SwiftiumDerived
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// Pcb-properties P4: the region Outline vertex table over the Session's outline text.
@Suite struct PcbOutlineTextTests {
    private let posix = Locale(identifier: "en_US_POSIX")
    private let square = "0, 0; 100, 0; 100, 100; 0, 100 mil"
    private let disc = "200, 2000 arc 300, 2000 cw; 300, 2100; 300, 2000 mil"

    @Test func parsesAndRoundTrips() throws {
        let o = try #require(PcbOutlineText(disc))
        #expect(o.text == disc && o.unit == .mil && o.vertices.count == 3)
        #expect(o.vertices[0].clockwise && o.vertices[0].centre?.x == "300" && o.vertices[0].centre?.y == "2000" && o.vertices[1].centre == nil)
        #expect(o.coordinate(1, 0) == "300" && o.coordinate(1, 1) == "2100")
        #expect(o.segment(0, locale: posix) == "Arc · r 100 mil cw" && o.segment(1, locale: posix) == "Line")
        // Spacing and case are kept until edited; ccw is the default direction; a text without a unit takes the one given.
        let mm = "0,0; 1,0 arc 1,1 CCW; 1,2 MM"
        let m = try #require(PcbOutlineText(mm))
        #expect(m.text == mm && m.unit == .mm && !m.vertices[1].clockwise && m.segment(1, locale: posix) == "Arc · r 1 mm")
        #expect(PcbOutlineText("0, 0; 1, 0; 1, 1", unit: .mm)?.unit == .mm)
        for junk in ["", "abc", "1, 2, 3 mil", "1, x; 2, 2; 3, 3 mil", "1, 2 arc 3 mil", "1, 2 arc 3, 4 arc 5, 6 mil"] {
            #expect(PcbOutlineText(junk) == nil, "\(junk)")
        }
    }

    @Test func editsCells() throws {
        var o = try #require(PcbOutlineText(disc))
        o.set("2,5", vertex: 1, axis: 1, unit: .mil, locale: Locale(identifier: "de_DE"))
        o.set("1", vertex: 2, axis: 0, unit: .mm)
        o.set("7mil", vertex: 2, axis: 1, unit: .mm)
        #expect(o.text == "200, 2000 arc 300, 2000 cw; 300, 2.5; 1mm, 7mil mil")
    }

    /// The view keeps the edited table while a cell is cleared or half typed (the text no longer parses), then the retyped cell reads again.
    @Test func clearingAndRetypingACell() throws {
        var o = try #require(PcbOutlineText(disc))
        for transient in ["", "-"] {
            o.set(transient, vertex: 1, axis: 0, unit: .mil)
            #expect(PcbOutlineText(o.text) == nil)
            #expect(o.coordinate(1, 0) == transient)
        }
        o.set("350", vertex: 1, axis: 0, unit: .mil)
        let back = try #require(PcbOutlineText(o.text))
        #expect(back.coordinate(1, 0) == "350")
    }

    @Test func insertsRemovesAndTogglesArcs() throws {
        var o = try #require(PcbOutlineText(square))
        o.insert(after: 0); o.insert(after: 4)
        #expect(o.text == "0, 0; 50, 0; 100, 0; 100, 100; 0, 100; 0, 50 mil")
        var arc = try #require(PcbOutlineText(disc))
        arc.insert(after: 0)
        // Half the clockwise quarter turn: 135 degrees on the circle, both halves around (300, 2000) clockwise.
        #expect(arc.vertices.count == 4 && arc.vertices[1].clockwise && arc.vertices[1].centre == arc.vertices[0].centre)
        #expect(arc.coordinate(1, 0) == "229.2893" && arc.coordinate(1, 1) == "2070.7107")
        var r = try #require(PcbOutlineText(square))
        #expect(r.canRemove)
        r.remove(vertex: 1)
        #expect(r.text == "0, 0; 100, 100; 0, 100 mil" && !r.canRemove)
        r.remove(vertex: 0)
        #expect(r.vertices.count == 3)
        // Removing an arc's end makes the arc before it straight.
        var d = try #require(PcbOutlineText("0, 0 arc 50, 50; 100, 0; 100, 100; 0, 100 mil"))
        d.remove(vertex: 1)
        #expect(d.text == "0, 0; 100, 100; 0, 100 mil")
        var a = try #require(PcbOutlineText(square))
        a.makeArc(vertex: 0)
        #expect(a.text == "0, 0 arc 50, 50; 100, 0; 100, 100; 0, 100 mil" && a.segment(0, locale: posix) == "Arc · r 70.71 mil")
        a.makeLine(vertex: 0)
        #expect(a.text == square)
        var cw = try #require(PcbOutlineText(disc))
        cw.makeArc(vertex: 0)
        #expect(!cw.vertices[0].clockwise)
        cw.makeLine(vertex: 0)
        #expect(cw.text == "200, 2000; 300, 2100; 300, 2000 mil")
    }

    /// Every operation's text on the fixture's Region(0) (a square with a hole) and Region(1) (a quarter disc with a clockwise arc)
    /// is accepted by the Properties preview and the writer preflight.
    @Test func sessionAcceptsEveryOperation() async throws {
        let folder = Corpus.package.appending(path: ".build/pcb-outline-text-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Regions.PcbDoc")
        try PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(), clean: true, owned: true).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let state = await editor.state()
        for slot in [0, 1] {
            let region = try #require(ObjectRef("Region(\(slot))", document: state.board.document))
            let shown = try #require(state.properties(of: region, unit: .mil, locale: posix)?.first { $0.key == "Outline" }?.value)
            let opened = try #require(PcbOutlineText(shown))
            let n = opened.vertices.count
            var operations: [(String, (inout PcbOutlineText) -> Void)] = [("unchanged", { _ in }), ("set", { $0.set("310", vertex: n - 1, axis: 0, unit: .mil) })]
            for k in 0..<n {
                operations += [("insert \(k)", { $0.insert(after: k) }), ("arc \(k)", { $0.makeArc(vertex: k) }), ("line \(k)", { $0.makeLine(vertex: k) })]
                operations.append(("remove \(k)", { $0.remove(vertex: k) }))
            }
            for (name, operation) in operations {
                var o = opened
                operation(&o)
                let values = ["Outline": o.text]
                #expect((try? state.edited([region], setting: values, unit: .mil, locale: posix))?.count == 1, "Region(\(slot)) \(name): \(o.text)")
                #expect(state.preflight([region], setting: values, unit: .mil, locale: posix) == nil, "Region(\(slot)) \(name): \(o.text)")
            }
        }
        await project.close()
    }
}
