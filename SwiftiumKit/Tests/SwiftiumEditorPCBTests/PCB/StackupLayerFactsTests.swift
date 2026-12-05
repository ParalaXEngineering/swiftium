import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorPCB

private let enUS = Locale(identifier: "en_US")

@Suite struct StackupLayerFactsTests {
    private func layer(_ stack: PcbLayerStack, _ name: String) throws -> Layer { try #require(stack.layers.first { $0.name == name }) }

    @Test func labelsTypesAndNeighbours() throws {
        let stack = sixLayers(), facts = StackupLayerFacts(stack: stack)
        #expect(stack.layers.map(facts.label) == ["L1 · Top", "PP 2116", "L2 · GND", "Core", "L3 · In1", "PP 7628", "L4 · In2", "Core 2", "L5 · PWR", "PP 2116 b", "L6 · Bottom"])
        #expect(facts.subtitle(try layer(stack, "Top")) == "Signal · outer layer")
        #expect(facts.subtitle(try layer(stack, "In1")) == "Signal · inner layer")
        #expect(facts.subtitle(try layer(stack, "PWR")) == "Plane · inner layer")
        #expect(facts.subtitle(try layer(stack, "Core")) == "Core dielectric")
        let in1 = facts.dielectrics(around: try layer(stack, "In1"))
        #expect(in1.above?.name == "Core" && in1.below?.name == "PP 7628")
        let top = facts.dielectrics(around: try layer(stack, "Top"))
        #expect(top.above == nil && top.below?.name == "PP 2116")
        let pp = facts.copper(around: try layer(stack, "PP 7628"))
        #expect(pp.above?.name == "In1" && pp.below?.name == "In2")
        // A row named after its position keeps that name alone.
        var renamed = stack
        renamed.layers[0].name = "L1"
        #expect(StackupLayerFacts(stack: renamed).label(renamed.layers[0]) == "L1")
    }

    /// B1799: Move Up / Move Down's order shown before the edit lands: two inner copper layers swap, rows by position, the
    /// dielectrics stay (the writer's order, `moveLayerSwapsTheCopperRows`); none for a move past an outer layer.
    @Test func movedSwapsInnerCopperLayers() throws {
        let stack = sixLayers(), facts = StackupLayerFacts(stack: stack)
        let down = try #require(facts.moved(try layer(stack, "In1"), up: false))
        #expect(down.layers.map(\.name) == ["Top", "PP 2116", "GND", "Core", "In2", "PP 7628", "In1", "Core 2", "PWR", "PP 2116 b", "Bottom"])
        #expect(down.layers.map(\.row) == Array(0..<11))
        let up = try #require(facts.moved(try layer(stack, "PWR"), up: true))
        #expect(up.layers.map(\.name)[6...8] == ["PWR", "Core 2", "In2"])
        let gnd = try layer(stack, "GND"), pwr = try layer(stack, "PWR"), core = try layer(stack, "Core")
        #expect(facts.moved(gnd, up: true) == nil && facts.moved(pwr, up: false) == nil && facts.moved(core, up: true) == nil)
    }

    /// B1799: a fast double move stays shown while the versions land one by one; a refused first move drops out and the second
    /// is shown on the stack as it is (never a move that did not happen).
    @Test func pendingMovesFollowTheLandedVersions() throws {
        let v0 = sixLayers(), in1 = StackupLayerFacts.Identity(try layer(v0, "In1"))
        func names(_ s: PcbLayerStack) -> [String] { s.layers.filter(\.kind.isCopper).map(\.name) }
        var moves = [StackupLayerFacts.Move(layer: in1, up: false)]
        let one = StackupLayerFacts.pending(v0, &moves)
        moves.append(.init(layer: in1, up: false))
        let both = StackupLayerFacts.pending(v0, &moves)
        #expect(names(one) == ["Top", "GND", "In2", "In1", "PWR", "Bottom"] && names(both) == ["Top", "GND", "In2", "PWR", "In1", "Bottom"])
        // The first lands (its version shown with the second still in flight), then the second.
        #expect(names(StackupLayerFacts.pending(one, &moves)) == names(both))
        #expect(names(StackupLayerFacts.pending(both, &moves)) == names(both))
        // The first refused: the second is shown on v0 alone, then lands there.
        moves.removeFirst()
        let second = StackupLayerFacts.pending(v0, &moves)
        #expect(names(second) == names(one))
        #expect(names(StackupLayerFacts.pending(second, &moves)) == names(one))
        moves.removeAll()
        #expect(names(StackupLayerFacts.pending(v0, &moves)) == names(v0))
    }

    @Test func referencePlanesAreTheNearestPlanes() throws {
        let stack = sixLayers(), facts = StackupLayerFacts(stack: stack)
        let in1 = facts.referencePlanes(for: try layer(stack, "In1"))
        #expect(in1.above?.name == "GND" && in1.below?.name == "PWR")
        let top = facts.referencePlanes(for: try layer(stack, "Top"))
        #expect(top.above == nil && top.below?.name == "GND")
        let bottom = facts.referencePlanes(for: try layer(stack, "Bottom"))
        #expect(bottom.above?.name == "PWR" && bottom.below == nil)
        let none = PcbLayerStack(source: nil, layers: [row(0, "Top", .signal, 13_780), row(1, "Core", .core, 600_000), row(2, "Bottom", .signal, 13_780)],
                                 drillPairs: [], raw: [], issues: [])
        let planes = StackupLayerFacts(stack: none).referencePlanes(for: none.layers[0])
        #expect(planes.above == nil && planes.below == nil)
        #expect(StackupLayerFacts(stack: none).items(none.layers[0], unit: .mm, tracks: [:]).first { $0.name == "Reference planes" }?.value == "None")
    }

    @Test func mirrorAndSymmetry() throws {
        var stack = sixLayers()
        var facts = StackupLayerFacts(stack: stack)
        #expect(facts.mirror(of: try layer(stack, "In1"))?.name == "In2")
        #expect(facts.mirror(of: try layer(stack, "GND"))?.name == "PWR")
        #expect(facts.mirror(of: try layer(stack, "PP 7628"))?.name == "PP 7628")
        #expect(facts.asymmetry == nil)
        #expect(facts.summary(.mm) == "Symmetric stack · total " + PropertyFormat.length(stack.totalThicknessTicks, .mm))
        #expect(facts.items(try layer(stack, "PP 7628"), unit: .mm, tracks: nil).last == .init(name: "Symmetric of", value: "Stack centre"))
        // In2 one tick thicker: In1 has no mirror, and it is the outermost mismatch.
        stack.layers[6].thicknessTicks = 7_088
        stack.layers[3].material = "FR-4 HTg"
        facts = StackupLayerFacts(stack: stack)
        #expect(facts.mirror(of: stack.layers[4]) == nil)
        #expect(facts.items(stack.layers[4], unit: .mm, tracks: nil).last == .init(name: "Symmetric of", value: "No mirror match"))
        #expect(facts.asymmetry == "Core and Core 2 differ in material")
        stack.layers[3].material = " FR-4 "
        #expect(StackupLayerFacts(stack: stack).asymmetry == "L3 · In1 and L4 · In2 differ in thickness")
        stack.layers[0].kind = .plane
        #expect(StackupLayerFacts(stack: stack).summary(.mil).hasPrefix("Not symmetric: L1 · Top and L6 · Bottom differ in type · total "))
    }

    /// A saved row counts whether or not it is enabled (the Impedances page lists disabled rows too).
    @Test func profilesWithASavedRowOnTheLayer() throws {
        var stack = sixLayers()
        func profile(_ name: String, _ rows: [(UInt32, Bool)]) -> PcbLayerStack.ImpedanceProfile {
            var p = PcbLayerStack.ImpedanceProfile(id: "{\(name)}")
            p.displayName = name
            p.solutions = rows.enumerated().map { i, r in var s = PcbLayerStack.TraceSolution(id: i); s.layer = PcbLayer(r.0); s.enabled = r.1; return s }
            return p
        }
        stack.impedanceProfiles = [profile("S50", [(0x0100_0001, true), (0x0100_0002, true)]), profile("USB 90", [(0x0100_0002, true)]),
                                   profile("D100", [(0x0100_0002, false), (0x0100_FFFF, true)])]
        let facts = StackupLayerFacts(stack: stack)
        #expect(facts.profiles(using: try layer(stack, "In1")) == ["S50", "USB 90", "D100"])
        #expect(facts.profiles(using: try layer(stack, "Bottom")) == ["D100"])
        #expect(facts.profiles(using: try layer(stack, "In2")).isEmpty)
        #expect(facts.profiles(using: try layer(stack, "Core")).isEmpty)
        // A layer whose only row is disabled still names its profile.
        stack.impedanceProfiles = [profile("D100", [(0x0100_0003, false)])]
        #expect(StackupLayerFacts(stack: stack).profiles(using: try layer(stack, "In2")) == ["D100"])
    }

    @Test func detailItemsForCopperAndDielectric() throws {
        var stack = sixLayers()
        stack.layers[4].raw = [.init(key: "ID", value: "{AA}")]
        stack.xmlLayers = [PcbLayerStack.XMLLayer(id: "aa", name: "In1", properties: ["Weight": "0.5oz"], materialIsReference: false)]
        let facts = StackupLayerFacts(stack: stack), mm = { (t: Int64) in PropertyFormat.length(t, .mm) }
        let in1 = facts.items(stack.layers[4], unit: .mm, tracks: [0x0100_0002: 214])
        #expect(in1 == [
            .init(name: "Copper", value: mm(7_087) + " · 0.5 oz"),
            .init(name: "Dielectric above", value: "FR-4 · " + mm(118_110)),
            .init(name: "Dielectric below", value: "7628 · " + mm(157_480)),
            .init(name: "Reference planes", value: "Above L2 · GND, below L5 · PWR"),
            .init(name: "Impedance profiles", value: "None"),
            .init(name: "Routed tracks", value: "214"),
            .init(name: "Symmetric of", value: "L4 · In2"),
        ])
        // While counting, and a plane: no reference planes, no saved weight.
        let gnd = facts.items(stack.layers[2], unit: .mil, tracks: nil)
        #expect(gnd.map(\.name) == ["Copper", "Dielectric above", "Dielectric below", "Impedance profiles", "Routed tracks", "Symmetric of"])
        #expect(gnd[0].value == PropertyFormat.length(13_780, .mil))
        #expect(gnd[4].value == "…")
        #expect(facts.items(stack.layers[0], unit: .mm, tracks: [:])[1] == .init(name: "Dielectric above", value: "None"))
        let core = facts.items(stack.layers[3], unit: .mm, tracks: nil)
        #expect(core == [.init(name: "Thickness", value: mm(118_110)), .init(name: "Material", value: "FR-4"),
                         .init(name: "Copper above", value: "L2 · GND"), .init(name: "Copper below", value: "L3 · In1"),
                         .init(name: "Symmetric of", value: "Core 2")])
    }

    @Test func trackCountsPerLayer() {
        var board = Board()
        for (layer, n) in [(UInt32(0x0100_0001), 3), (0x0100_0002, 1)] {
            for i in 0..<n { _ = board.tracks.append(Track(header: .init(layer: PcbLayer(layer)), startX: Int64(i), startY: 0, endX: 10, endY: 0, width: 1)) }
        }
        #expect(PcbStackFacts.trackCounts(board) == [0x0100_0001: 3, 0x0100_0002: 1])
    }

    /// Saved weights in ounces or grams read in ounces; anything else as saved.
    @Test func savedWeightsReadInOunces() throws {
        #expect(StackupLayerFacts.ounces("0.5oz") == "0.5 oz")
        #expect(StackupLayerFacts.ounces("1 oz") == "1 oz")
        #expect(StackupLayerFacts.ounces("28.34952g", locale: enUS) == "1 oz")
        #expect(StackupLayerFacts.ounces("14.17476g", locale: enUS) == "0.5 oz")
        #expect(StackupLayerFacts.ounces("56.69904 g", locale: enUS) == "2 oz")
        #expect(StackupLayerFacts.ounces("heavy") == "heavy")
        var stack = sixLayers()
        stack.layers[2].raw = [.init(key: "ID", value: "{BB}")]
        stack.xmlLayers = [PcbLayerStack.XMLLayer(id: "bb", name: "GND", properties: ["Weight": "28.34952g"], materialIsReference: false)]
        let copper = StackupLayerFacts(stack: stack, locale: enUS).items(stack.layers[2], unit: .mm, tracks: nil)[0]
        #expect(copper == .init(name: "Copper", value: PropertyFormat.length(13_780, .mm, locale: enUS) + " · 1 oz"))
        #expect(stack.xmlLayer(stack.layers[2])?.weight == "28.34952g")
    }
}
