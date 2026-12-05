import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

/// A generated board for scope evaluation: U1 (QFN16, top) with pads 1 (GND) and 2 (USB_P), an overlay track,
/// designator and comment; R1 (R0402, bottom) with a through-hole VCC pad; a free SMD pad 5; GND/USB_P/USB_N tracks on
/// top/IN1/bottom; a GND via; a bottom fill; the GND_POUR polygon with one top piece; a plain IN1 region saved in both
/// region tables. Classes: Power (VCC, GND), the All Nets super class, pair USB in class HS, component class Logic (U1).
private struct Fixture {
    static let top = PcbLayer(0x0100_0001), mid = PcbLayer(0x0100_0002), bottom = PcbLayer(0x0100_FFFF)
    static let overlay = PcbLayer(0x0103_0006), multi = PcbLayer(0x0103_000F)
    var board = Board()

    init(classes edit: (inout PcbClasses) -> Void = { _ in }) {
        for (layer, name) in [(Self.top, "Top Layer"), (Self.mid, "IN1"), (Self.bottom, "Bottom Layer"), (Self.overlay, "Top Overlay")] {
            board.layers.append(BoardLayer(layer: layer, name: name))
        }
        let (gnd, usbP, usbN, vcc) = (board.nets.append(Net(name: "GND")), board.nets.append(Net(name: "USB_P")),
                                      board.nets.append(Net(name: "USB_N")), board.nets.append(Net(name: "VCC")))
        let u1 = board.components.append(Component(layer: Self.top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "QFN16"))
        let r1 = board.components.append(Component(layer: Self.bottom, x: 0, y: 0, rotation: 0, designator: "R1", pattern: "R0402"))
        func track(_ layer: PcbLayer, net: NetID? = nil, component: ComponentID? = nil) {
            board.tracks.append(Track(header: .init(layer: layer, net: net, component: component), startX: 0, startY: 0, endX: 100, endY: 0, width: 10))
        }
        track(Self.top, net: gnd); track(Self.mid, net: usbP); track(Self.bottom, net: usbN); track(Self.overlay, component: u1)
        let shape = PadShape(shape: 1, sizeX: 100, sizeY: 100)
        func pad(_ designator: String, _ layer: PcbLayer, net: NetID?, component: ComponentID?, hole: Int64 = 0) {
            board.pads.append(Pad(header: .init(layer: layer, net: net, component: component), designator: designator, x: 0, y: 0,
                                  top: shape, middle: shape, bottom: shape, holeSize: hole, rotation: 0, plated: hole > 0, stackMode: 0))
        }
        pad("1", Self.top, net: gnd, component: u1); pad("2", Self.top, net: usbP, component: u1)
        pad("1", Self.multi, net: vcc, component: r1, hole: 300); pad("5", Self.top, net: nil, component: nil)
        board.vias.append(Via(header: .init(layer: Self.multi, net: gnd), x: 0, y: 0, diameter: 40, holeSize: 20, startLayer: Self.top, endLayer: Self.bottom))
        board.fills.append(Fill(header: .init(layer: Self.bottom), x1: 0, y1: 0, x2: 10, y2: 10, rotation: 0))
        board.texts.append(PcbText(header: .init(layer: Self.overlay, component: u1), x: 0, y: 0, height: 50, strokeWidth: 5, rotation: 0,
                                   mirrored: false, kind: 0, font: "", text: "U1", isDesignator: true))
        board.texts.append(PcbText(header: .init(layer: Self.overlay, component: u1), x: 0, y: 0, height: 50, strokeWidth: 5, rotation: 0,
                                   mirrored: false, kind: 0, font: "", text: "QFN16", isComment: true))
        let pour = board.polygons.append(Polygon(layer: Self.top, net: gnd, name: "GND_POUR", isSplitPlane: false, hatchStyle: "Solid",
                                                 trackWidth: 0, shelved: false, outline: 0))
        for header in [PrimitiveHeader(layer: Self.top, net: gnd, polygon: pour), PrimitiveHeader(layer: Self.mid)] {
            board.regions.append(Region(header: header, kind: 0, contours: 0..<0))
            board.shapeBasedRegions.append(ShapeBasedRegion(header: header, kind: 0, outline: 0, holes: 0..<0))
        }
        var classes = PcbClasses()
        classes.netClasses = [.init(name: "Power", members: ["VCC", "gnd"]), .init(name: "All Nets", members: [], builtIn: true)]
        classes.differentialPairs = [.init(name: "USB", positiveNet: "USB_P", negativeNet: "USB_N")]
        classes.differentialPairClasses = [.init(name: "HS", members: ["USB"])]
        classes.componentClasses = [.init(name: "Logic", members: ["U1"])]
        edit(&classes)
        board.classes = classes
    }
}

@Suite struct PcbQueryEvaluatorTests {
    let evaluator = PcbQueryEvaluator(Fixture().board)

    /// (status, primitives, components, nets, highlighted objects).
    private func counts(_ text: String) -> (PcbQueryMatch.Status, Int, Int, Int, Int) {
        let m = evaluator.match(text)
        return (m.status, m.primitiveCount, m.componentCount, m.netNames.count, m.objects.count)
    }

    @Test func objectTypesAndMembership() {
        let exact: [(String, Int, Int, Int, Int)] = [
            ("All", 14, 2, 4, 17), ("False", 0, 0, 0, 0), ("true", 14, 2, 4, 17),
            ("IsPad", 4, 0, 0, 4), ("isvia", 1, 0, 0, 1), ("IsTrack", 4, 0, 0, 4), ("IsArc", 0, 0, 0, 0), ("IsFill", 1, 0, 0, 1),
            ("IsRegion", 2, 0, 0, 2), ("IsText", 2, 0, 0, 2), ("IsDesignator", 1, 0, 0, 1), ("IsComment", 1, 0, 0, 1),
            ("IsSMTPin", 3, 0, 0, 3), ("IsThruPin", 1, 0, 0, 1), ("IsComponentTrack", 1, 0, 0, 1), ("IsComponentText", 2, 0, 0, 2),
            // Group objects highlight their children: U1's five primitives and R1's pad; the pour's piece.
            ("IsComponent", 0, 2, 0, 8), ("IsPoly", 0, 0, 0, 2), ("IsNamedPolygon('GND_POUR')", 0, 0, 0, 2),
            ("InPoly", 1, 0, 0, 2), ("InNamedPolygon('gnd_pour')", 1, 0, 0, 2),
            ("InNet('GND')", 4, 0, 1, 5), ("InNet('usb_p', 'VCC')", 3, 0, 2, 3), ("InNet('USB*')", 3, 0, 2, 3), ("InNet('US?_N')", 1, 0, 1, 1),
            ("InNet('Nothing')", 0, 0, 0, 0), ("InNetClass('Power')", 5, 0, 2, 6), ("InNetClass('All Nets')", 8, 0, 4, 9),
            // class, pair and component names take wildcards too; brackets stay literal.
            ("InNetClass('Pow*')", 5, 0, 2, 6), ("InComponentClass('Log?c')", 5, 1, 0, 6), ("InDifferentialPair('US*')", 3, 0, 2, 3),
            ("InDifferentialPairClass('H*')", 3, 0, 2, 3), ("InNetClass('P[0..7]')", 0, 0, 0, 0), ("InAnyNet", 8, 0, 4, 9),
            ("InDifferentialPair('USB')", 3, 0, 2, 3), ("InDifferentialPairClass('HS')", 3, 0, 2, 3), ("InAnyDifferentialPair", 3, 0, 2, 3),
            ("InComponent('U1')", 5, 1, 0, 6), ("InComponent('*1')", 6, 2, 0, 8), ("InComponentClass('Logic')", 5, 1, 0, 6),
            ("HasFootprint('R04*')", 1, 1, 0, 2), ("InAnyComponent", 6, 2, 0, 8),
            ("OnLayer('Top Layer')", 5, 1, 0, 10), ("OnLayer('toplayer')", 5, 1, 0, 10), ("OnLayer('MidLayer1')", 2, 0, 0, 2),
            ("OnLayer('IN1')", 2, 0, 0, 2), ("OnMultiLayer", 2, 0, 0, 2), ("OnSilkscreen", 3, 0, 0, 3), ("OnTopSilkscreen", 3, 0, 0, 3),
            ("IsPad and not InComponent('U1')", 2, 0, 0, 2), ("InNet('GND') or InComponent('R1')", 5, 1, 1, 7),
            // B820: a pad's Name is `U1-1`, or `Free-1` for a free pad; the bare designator matches no pad.
            ("IsPad and (Name = 'U1-1')", 1, 0, 0, 1), ("IsPad and (Name Like 'Free-*')", 1, 0, 0, 1), ("IsPad and (Name = '1')", 0, 0, 0, 0), ("IsPad xor InNet('GND')", 6, 0, 1, 8),
            ("(InPolygon)and(InNet('GND')or InNet('VCC'))", 1, 0, 0, 2),
        ]
        for (text, primitives, components, nets, objects) in exact {
            let got = counts(text)
            #expect(got == (.exact, primitives, components, nets, objects), "\(text): \(got)")
        }
    }

    /// Unknown is neither a match nor a miss, also under Not; `partial` names its source.
    @Test func threeValuedLogic() {
        #expect(counts("OnTopLayer") == (.partial(unsupported: ["OnTopLayer"]), 5, 1, 0, 10))
        // The Multi-Layer pad and via stay unknown under Not; nets are on no layer, so Not makes them match.
        let not = evaluator.match("Not OnTopLayer")
        #expect(not.status == .partial(unsupported: ["OnTopLayer"]) && not.unknownCount == 2 && not.primitiveCount == 7 && not.componentCount == 1)
        #expect(counts("OnTop").0 == .partial(unsupported: ["OnTop"]) && counts("OnTop").1 == 8)
        #expect(counts("OnLayer('Nowhere')").0 == .partial(unsupported: ["OnLayer"]) && evaluator.match("OnLayer('Nowhere')").unknownCount == 17)
        let pins = evaluator.match("CompPinCount < 3")
        #expect(pins.status == .partial(unsupported: ["CompPinCount"]) && pins.primitiveCount == 6 && pins.componentCount == 2 && pins.unknownCount == 13)
        #expect(counts("IsPad and (CompPinCount < 3)") == (.partial(unsupported: ["CompPinCount"]), 3, 0, 0, 3))
        #expect(counts("Name = 'U1-2'") == (.partial(unsupported: ["Name"]), 1, 0, 0, 1))
        // Document-unit dimensions stay unknown (finding 9); a decided And/Or does not need them.
        #expect(evaluator.match("Width > 10").unknownCount == 21)
        #expect(counts("IsTrack and (Width <= 0.3)") == (.partial(unsupported: ["Width"]), 0, 0, 0, 0))
        #expect(counts("IsPad or (Width <= 0.3)").1 == 4 && counts("IsPad and Not (Width <= 0.3) or InNet('GND')").0 == .partial(unsupported: ["Width"]))
        #expect(counts("Frob and IsPad").0 == .partial(unsupported: ["Frob"]))
        #expect(counts("TouchesRoom('A') or InNamedUnion('B')").0 == .partial(unsupported: ["InNamedUnion", "TouchesRoom"]))
    }

    /// A matching net or component exposes its children: `Not IsPad` still highlights owned and netted pads.
    @Test func groupExpansion() throws {
        let m = evaluator.match("Not IsPad")
        #expect(m.status == .exact && m.primitiveCount == 10 && m.componentCount == 2 && m.netNames == ["GND", "USB_P", "USB_N", "VCC"])
        let doc = evaluator.board.document
        #expect(m.objects.count == 16 && !m.objects.contains(.primitive(doc, PrimitiveRef(.pads, 3))) && m.objects.contains(.primitive(doc, PrimitiveRef(.pads, 2))))
        // The plain region is the shape-based record the scene draws; the pour piece its Regions6 row.
        #expect(evaluator.match("IsRegion").objects == [.primitive(doc, PrimitiveRef(.regions, 0)), .primitive(doc, PrimitiveRef(.shapeBasedRegions, 1))])
    }

    @Test func invalidScopes() {
        // Operand types and catalogue signatures are checked over the whole tree, short-circuited branches included.
        for text in ["InNet('A'", "Hole and IsPad", "InNet(GND)", "'Bus[0..7]'", "Width", "not('Bus')", "IsPad('x')", "InNetClass('A', 'B')", "InNet",
                     "IsPad < 2", "True Or (IsPad < 2)", "IsPad + 1 > 0", "Name < 3", "Name Like 3", "Width = 'a'", "Width Between 'a' And 2",
                     "WithinRoom(3)", "WithinRoom", "AsMM('x') > 1", "InPadClass('A', 'B')", "IsBGA('x')", "False and IsSOIC(1)"] {
            guard case .invalid = evaluator.match(text).status else { Issue.record("\(text) is not invalid"); continue }
        }
    }

    /// Scopes the corpus holds stay valid: unsupported, but well typed.
    @Test func validUnsupportedScopes() {
        for text in ["(HoleDiameter<=AsMM(0.45))", "PadIsPlated='False'", "Layer='MultiLayer'", "(ObjectKind='Pad')", "TouchesRoom('A', 'B')",
                     "IIF(IsPad, 1, 2) > 0", "Max(Width, 2) > 1", "IsBGA"] {
            guard case .partial = evaluator.match(text).status else { Issue.record("\(text): \(evaluator.match(text).status)"); continue }
        }
    }

    /// `Like` binds tighter than `Or` (B246), so the mixed expression is Boolean and matches.
    @Test func likeBindsTighterThanOr() {
        let m = evaluator.match("InNet('gnd') Or Name Like 'U*'")
        if case .invalid(let message) = m.status { Issue.record("invalid: \(message)") }
        #expect(m.componentCount == 1)
    }

    /// DF-186: AsMM/AsMils convert a length keyword from 1/10000 mil; a plain number stays unsupported.
    @Test func lengthConversions() {
        var board = Board()
        board.tracks.append(Track(header: .init(layer: Fixture.top), startX: 0, startY: 0, endX: 100, endY: 0, width: 100_000))
        let e = PcbQueryEvaluator(board)
        #expect(e.match("AsMM(Width) = 0.254").primitiveCount == 1)
        #expect(e.match("AsMils(Width) = 10").primitiveCount == 1)
        #expect(e.match("AsMils(W) > 10").primitiveCount == 0)
        #expect(e.match("AsMils(5) = 5").primitiveCount == 1)  // a constant is a plain number (Likely)
        #expect(e.match("AsMils(-5) = -5").primitiveCount == 1)  // a signed constant too
        #expect(e.match("AsMM(+5) = 5").primitiveCount == 1)
        // A literal beyond Int64 board units must not trap.
        _ = e.match("Width < AsMils(1000000000000000)")
        _ = e.match("AsMM(1e300) = AsMils(1e300)")
    }

    /// B292 (Likely, native 2026-11-17): a converted length is rounded to 3 decimals of the unit, so 59055 ticks is
    /// 5.906 mil, never 5.9055 (0), while 15.748 and 11.811 stay equal (19, 60). counted 0 on pair tracks
    /// (B324), not by rounding.
    @Test func lengthConversionRoundsToThreeDecimals() {
        var board = Board()
        for w: Int64 in [157_480, 72_835, 59_055] { board.tracks.append(Track(header: .init(layer: Fixture.top), startX: 0, startY: 0, endX: 100, endY: 0, width: w)) }
        let e = PcbQueryEvaluator(board)
        #expect(e.match("AsMils(Width) = 15.748").primitiveCount == 1)
        #expect(e.match("AsMils(Width) = 5.9055").primitiveCount == 0)
        #expect(e.match("AsMils(Width) = 5.906").primitiveCount == 1)
        #expect(e.match("AsMils(Width) = 7.284").primitiveCount == 1)
        #expect(e.match("AsMM(Width) = 0.185").primitiveCount == 1)  // 0.1850009 mm
    }

    /// (Likely, native 2026-11-17 on the metric Fastino): a plain number against a length keyword is in the board's
    /// display unit: `Width <= AsMM(0.2)` counts 7.8 mil tracks, `Width > 7.2835` none, `HoleDiameter <= 17.7165`
    /// every hole. Imperial reads mil (Guess); no saved unit stays unknown.
    @Test func plainNumberIsInTheDisplayUnit() {
        var board = Board()
        board.tracks.append(Track(header: .init(layer: Fixture.top), startX: 0, startY: 0, endX: 100, endY: 0, width: 78_000))
        let shape = PadShape(shape: 1, sizeX: 300_000, sizeY: 300_000)
        board.pads.append(Pad(header: .init(layer: Fixture.multi), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape,
                              holeSize: 177_165, rotation: 0, plated: true, stackMode: 0))
        let unknown = PcbQueryEvaluator(board).match("Width <= AsMM(0.2)")
        guard case .partial = unknown.status else { Issue.record("\(unknown.status)"); return }
        board.displayMetric = true
        var e = PcbQueryEvaluator(board)
        #expect(e.match("IsTrack And (Width <= AsMM(0.2))").primitiveCount == 1)
        #expect(e.match("IsTrack And (Width > 7.2835) And (Width < 100)").primitiveCount == 0)
        #expect(e.match("IsTrack And (0.19 < Width)").primitiveCount == 1)
        #expect(e.match("IsPad And (HoleDiameter <= 17.7165)").primitiveCount == 1)
        #expect(e.match("IsPad And (HoleDiameter <= AsMM(0.45))").primitiveCount == 1)  // 0.45 mm = 17.7165 mil
        #expect(e.match("IsPad And (HoleDiameter < AsMM(0.4))").primitiveCount == 0)
        board.displayMetric = false
        e = PcbQueryEvaluator(board)
        #expect(e.match("IsTrack And (Width < 7.81)").primitiveCount == 1)
        #expect(e.match("IsTrack And (Width < 7.79)").primitiveCount == 0)
    }

    /// DF-186: AsMM/AsMils on every Length keyword with an exact column; others stay unknown.
    @Test func lengthKeywordConversions() {
        var board = Board()
        board.tracks.append(Track(header: .init(layer: Fixture.top), startX: 0, startY: 0, endX: 100, endY: 0, width: 50_000))
        board.arcs.append(Arc(header: .init(layer: Fixture.top), centerX: 0, centerY: 0, radius: 100_000, startAngle: 0, endAngle: 90, width: 10))
        let shape = PadShape(shape: 1, sizeX: 100_000, sizeY: 200_000)
        board.pads.append(Pad(header: .init(layer: Fixture.multi), designator: "1", x: 0, y: 0, top: shape, middle: shape,
                              bottom: PadShape(shape: 1, sizeX: 300_000, sizeY: 400_000), holeSize: 177_165, rotation: 0, plated: true, stackMode: 0))
        board.vias.append(Via(header: .init(layer: Fixture.multi), x: 0, y: 0, diameter: 100_000, holeSize: 50_000, startLayer: Fixture.top, endLayer: Fixture.bottom))
        let e = PcbQueryEvaluator(board)
        func hit(_ text: String) -> Int { e.match(text).primitiveCount }
        #expect(hit("AsMils(ArcRadius) = 10") == 1)
        #expect(hit("AsMils(Hole) = 5") == 1)
        #expect(hit("AsMils(ViaDiameter) = 10") == 1)
        #expect(hit("(AsMils(PadXSize_TopLayer) = 10) And (AsMils(PadYSize_TopLayer) = 20)") == 1)
        #expect(hit("AsMils(PadXSize_BottomLayer) = 30") == 1)
        #expect(hit("AsMils(TrackWidth) = 5") == 1)
        // A candidate the keyword does not apply to is unknown, never a miss.
        guard case .partial(let names) = e.match("AsMils(ArcRadius) = 10").status else { Issue.record("not partial"); return }
        #expect(names == ["AsMils"])
        // Unsupported keywords stay unknown.
        for text in ["AsMils(PadXSize_AllLayers) = 10", "AsMils(PadXSize_MidLayerN) = 10", "AsMils(X1) = 0", "AsMils(TextHeight) = 5"] {
            guard case .partial = e.match(text).status, e.match(text).primitiveCount == 0 else { Issue.record("\(text) evaluates"); continue }
        }
    }

    /// AsMM(n)/AsMils(n) is a plain number, not a length (Likely, native): against a length keyword it is unknown, against a
    /// converted length it compares numerically.
    @Test func lengthConstants() {
        var board = Board()
        board.pads.append(Pad(header: .init(layer: Fixture.multi), designator: "1", x: 0, y: 0, top: PadShape(shape: 1, sizeX: 1, sizeY: 1),
                              middle: PadShape(shape: 1, sizeX: 1, sizeY: 1), bottom: PadShape(shape: 1, sizeX: 1, sizeY: 1),
                              holeSize: 177_165, rotation: 0, plated: true, stackMode: 0))
        for width: Int64 in [50_000, 80_000, 80_001, 100_000] {
            board.tracks.append(Track(header: .init(layer: Fixture.top), startX: 0, startY: 0, endX: 100, endY: 0, width: width))
        }
        let e = PcbQueryEvaluator(board)
        func hit(_ text: String) -> Int { e.match(text).primitiveCount }
        #expect(hit("AsMils(Width) >= AsMils(5)") == 4)
        #expect(hit("AsMils(Width) Between 5 And 8") == 3)  // 80001 ticks is 8.0001 mil, 8.000 at 3 decimals (B292)
        // A length against a plain number needs the display unit (no Board6 unit reader yet): unknown for every candidate.
        for text in ["Width = 5", "AsMils(5) = Width", "HoleDiameter <= AsMM(0.45)", "(Width >= AsMils(5)) And (Width <= AsMM(2.0))"] {
            guard case .partial = e.match(text).status, e.match(text).primitiveCount == 0 else { Issue.record("\(text) evaluates"); continue }
        }
    }

    /// (Altium 26.1.1 checks `IsTrack And InNet('AMQ_A') And Width > AsMils('5mil')`): a quoted length is a length
    /// literal in either unit, a bare quoted number in the function's unit, exact against a length keyword without a display unit.
    @Test func quotedLengthLiterals() {
        var board = Board()
        let net = board.nets.append(Net(name: "AMQ_A"))
        for width: Int64 in [60_000, 40_000] {
            board.tracks.append(Track(header: .init(layer: Fixture.top, net: net), startX: 0, startY: 0, endX: 100, endY: 0, width: width))
        }
        let e = PcbQueryEvaluator(board)
        func hit(_ text: String) -> Int { e.match(text).primitiveCount }
        let nsp01 = e.match("IsTrack And InNet('AMQ_A') And Width > AsMils('5mil')")
        #expect(nsp01.status == .exact)
        #expect(nsp01.objects == [.primitive(board.document, PrimitiveRef(.tracks, 0))])
        #expect(hit("Width > AsMils('5 MIL')") == 1 && hit("Width > AsMM('5mil')") == 1 && hit("Width < AsMils('5')") == 1)
        #expect(hit("Width >= AsMM('0.127mm')") == 1 && hit("Width >= AsMils('0.127mm')") == 1 && hit("Width > AsMM('0.12')") == 1)
        #expect(hit("AsMils('0.152mm') < Width") == 1 && hit("Width = AsMils('6mil')") == 1 && hit("Width > AsMils('-1mil')") == 2)
        #expect(hit("Width Between AsMils('4mil') And AsMM('0.1016mm')") == 1 && hit("Width Between AsMils('3') And AsMils('7')") == 2)
        // The value is the conversion, so it also compares with a converted keyword or a number.
        #expect(hit("AsMils(Width) > AsMils('5mil')") == 1 && hit("AsMM(Width) > AsMM('5mil')") == 1 && hit("AsMils('0.127mm') = 5") == 2)
        // The Query Builder's unparenthesized comparison applies to the chain's last operand, only where the Pascal reading fails.
        #expect(hit("IsTrack And Width Between AsMils('5') And AsMils('7')") == 1 && hit("IsTrack Or IsVia = False") == 0)
        for text in ["AsMils('x') > 1", "Width > AsMils('5in')", "Width > AsMils('0x10')", "Width > AsMils('')", "IsTrack And Name > 5"] {
            guard case .invalid = e.match(text).status else { Issue.record("\(text) is not invalid"); continue }
        }
    }

    /// B325: a literal 0 is unit-independent, so `HoleSize > 0` is exact on pads (and unknown, not false, on tracks).
    @Test func zeroLiteralAgainstLength() {
        var board = Board()
        for hole: Int64 in [177_165, 0] {
            board.pads.append(Pad(header: .init(layer: Fixture.multi), designator: "1", x: 0, y: 0, top: PadShape(shape: 1, sizeX: 1, sizeY: 1),
                                  middle: PadShape(shape: 1, sizeX: 1, sizeY: 1), bottom: PadShape(shape: 1, sizeX: 1, sizeY: 1),
                                  holeSize: hole, rotation: 0, plated: true, stackMode: 0))
        }
        board.tracks.append(Track(header: .init(layer: Fixture.top), startX: 0, startY: 0, endX: 100, endY: 0, width: 50_000))
        let e = PcbQueryEvaluator(board)
        for text in ["IsPad And (HoleSize > 0)", "IsPad And (HoleDiameter > 0)", "IsPad And (0 < HoleSize)", "IsPad And (HoleSize > (0))"] {
            let m = e.match(text)
            #expect(m.status == .exact && m.primitiveCount == 1, "\(text)")
        }
        #expect(e.match("IsPad And (Hole = 0)").primitiveCount == 1 && e.match("IsPad And (HoleSize >= 0)").primitiveCount == 2)
        // A track has no hole column: unknown, never false.
        let t = e.match("HoleSize > 0")
        #expect(t.primitiveCount == 1 && t.unknownCount == 1)
        // Other bare numbers stay unknown.
        #expect(e.match("IsPad And (HoleSize > 10)").primitiveCount == 0)
    }

    /// Missing or partly decoded membership is unknown; proven members still match.
    @Test func incompleteMembership() {
        let skipped = PcbQueryEvaluator(Fixture { $0.issues = ["Class record 3 has no NAME."]; $0.classesIncomplete = true }.board)
        let power = skipped.match("InNetClass('Power')")
        #expect(power.status == .partial(unsupported: ["InNetClass"]) && power.primitiveCount == 5 && power.netNames == ["GND", "VCC"])
        // Netted non-members (USB tracks, pad 2, their nets) are unknown under Not; un-netted objects are proven outside.
        let outside = skipped.match("Not InNetClass('Power')")
        #expect(outside.unknownCount == 5 && outside.primitiveCount == 6 && outside.netNames.isEmpty)
        #expect(skipped.match("InDifferentialPair('USB')").status == .exact && skipped.match("InComponentClass('Logic')").status == .partial(unsupported: ["InComponentClass"]))
        let pairRecord = PcbQueryEvaluator(Fixture { $0.issues = ["Differential pair record 1 is missing NAME, POSITIVENETNAME or NEGATIVENETNAME."]; $0.pairsIncomplete = true }.board)
        #expect(pairRecord.match("InDifferentialPair('USB')").status == .partial(unsupported: ["InDifferentialPair"]))
        #expect(pairRecord.match("InDifferentialPair('USB')").primitiveCount == 3 && pairRecord.match("InNetClass('Power')").status == .exact)
        let missing = PcbQueryEvaluator(Fixture { $0 = PcbClasses() }.board)
        for text in ["InNetClass('Power')", "InComponentClass('Logic')", "InDifferentialPair('USB')", "InDifferentialPairClass('HS')", "InAnyDifferentialPair"] {
            let m = missing.match(text)
            #expect(m.primitiveCount == 0 && m.unknownCount > 0, "\(text)")
        }
        #expect(missing.match("Not InNetClass('Power')").unknownCount == 13)
        #expect(missing.match("InNet('GND')").status == .exact)
    }

    @Test func wildcards() {
        #expect(PcbQueryEvaluator.matches("Bus[0..7]", "bus[0..7]", wildcards: true))
        #expect(PcbQueryEvaluator.matches("A*B?", "aXXbc", wildcards: true) && !PcbQueryEvaluator.matches("A*B?", "aXXb", wildcards: true))
        #expect(PcbQueryEvaluator.matches("*", "", wildcards: true) && !PcbQueryEvaluator.matches("A*", "ab", wildcards: false))
    }

    /// DF-800: a 2,000-link And/Or chain compiles and evaluates on a Swift Testing task stack (512 KB in Debug) and matches what
    /// its short equivalent does; the compiler used to recurse about 10 KB per link.
    @Test func longChainsDoNotRecursePerLink() {
        let misses = (0..<1999).map { "InNet('N\($0)')" }.joined(separator: " or ")
        let chains = [(misses + " or InNet('VCC')", "InNet('VCC')"), (String(repeating: "IsPad and ", count: 1999) + "InNet('GND')", "IsPad and InNet('GND')"),
                      ("OnTopLayer or " + misses, "OnTopLayer or False"), (String(repeating: "IsPad xor ", count: 2000) + "InNet('GND')", "InNet('GND')")]
        for (chain, short) in chains {
            let (long, expected) = (evaluator.match(chain), evaluator.match(short))
            #expect(long == expected, "\(short): \(long.status) \(long.primitiveCount) \(long.unknownCount)")
            #expect(evaluator.scope(chain).status == expected.status && evaluator.scope(chain).unknownCount == expected.unknownCount)
        }
    }

    /// Every scope of every corpus PcbDoc evaluates (no crash, statuses tallied); the largest board's timing is printed.
    @Test func corpusScopes() async throws {
        let files = Corpus.files()
            .filter { $0.pathExtension.lowercased() == "pcbdoc" }
        var boards = 0, scopes = 0, tally: [String: Int] = [:], unsupported: [String: Int] = [:]
        var largest: (name: String, objects: Int, index: Duration, eval: Duration, scopes: Int) = ("", 0, .zero, .zero, 0)
        let clock = ContinuousClock()
        for url in files {
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            guard data.starts(with: [0xD0, 0xCF, 0x11, 0xE0]) else { continue }
            let board = try await PcbDocument(data: data).board
            let texts = Set(board.rules.rules.flatMap { [$0.scope1, $0.scope2] })
            guard !texts.isEmpty else { continue }
            boards += 1
            var evaluator: PcbQueryEvaluator!
            let index = clock.measure { evaluator = PcbQueryEvaluator(board) }
            let eval = clock.measure {
                for text in texts {
                    let m = evaluator.match(text)
                    scopes += 1
                    switch m.status {
                    case .exact: tally["exact", default: 0] += 1
                    case .partial(let names): tally["partial", default: 0] += 1; for n in names { unsupported[n, default: 0] += 1 }
                    case .invalid(let message): tally["invalid", default: 0] += 1; print("invalid \(url.lastPathComponent): \(text): \(message)")
                    }
                }
            }
            let objects = board.primitiveTables.reduce(0) { $0 + $1.table.slotCount }
            if objects > largest.objects { largest = (url.lastPathComponent, objects, index, eval, texts.count) }
        }
        guard boards > 0 else { try Test.cancel("no PcbDoc with rules under \(Corpus.root.path)") }
        #expect(tally["exact", default: 0] > 0)
        print("corpus scope evaluation: \(boards) PcbDocs, \(scopes) board scopes, \(tally.sorted { $0.key < $1.key })")
        print("unknown sources: \(unsupported.sorted { $0.value > $1.value })")
        print("largest: \(largest.name), \(largest.objects) primitive slots, index \(largest.index), \(largest.scopes) scopes in \(largest.eval)")
    }

    /// The per-object scope test (`scope(_:)`, C7 `PcbRuleOracle`) holds exactly `match`'s objects and matched primitives, with its
    /// status and unknown count; a hypothetical primitive with an existing one's kind, layer and groups answers as it does, or
    /// unknown. `every`: test every `every`-th slot of each table (all of them for 1).
    private func expectScopeEqualsMatch(_ e: PcbQueryEvaluator, _ text: String, every: Int = 1) {
        let m = e.match(text), s = e.scope(text), doc = e.board.document
        #expect(s.status == m.status && s.unknownCount == m.unknownCount, "\(text): \(s.status) \(m.status)")
        var wrong: [String] = []
        for (kind, table) in zip(PrimitiveKind.allCases, e.board.primitiveTables.map(\.table)) {
            for slot in Swift.stride(from: 0, to: table.slotCount, by: every) {
                let ref = PrimitiveRef(kind, UInt32(slot)), object = ObjectRef.primitive(doc, ref)
                let held = s.matches(ref), itself = s.matches(ref, itself: true)
                if (held == true) != m.objects.contains(object) || (itself == true) != m.matchedPrimitives.contains(object) { wrong.append("\(ref)") }
                // The undrawn twin of a region is no candidate; a hypothetical region is.
                guard table.isLive(slot), kind != .regions, kind != .shapeBasedRegions else { continue }
                let h = table.header
                let guess = s.matches(kind: kind, layer: h.layer[slot], net: NetID(doc, h.net[slot]), component: ComponentID(doc, h.component[slot]),
                                      polygon: PolygonID(doc, h.polygon[slot]))
                if guess != nil, held != nil, guess != held { wrong.append("hypothetical \(ref)") }
            }
        }
        for slot in 0..<e.board.polygons.slotCount where s.matches(polygon: UInt32(slot)) != m.objects.contains(.polygon(PolygonID(doc, UInt32(slot))!)) {
            wrong.append("polygon \(slot)")
        }
        #expect(wrong.isEmpty, "\(text): \(wrong.count) differ, \(wrong.prefix(5))")
    }

    @Test func perObjectScopeEqualsMatch() {
        for text in ["All", "IsPad", "InNet('GND')", "InNetClass('Power')", "InComponent('U1')", "IsComponent", "InPoly", "IsNamedPolygon('GND_POUR')",
                     "InNet('GND') or InComponent('R1')", "Not IsPad", "OnTopLayer", "Not OnTopLayer", "CompPinCount < 3", "Name = '2'",
                     "IsTrack and (Width <= 0.3)", "IsSMTPin", "OnLayer('Top Layer') Or OnLayer('Multi Layer')", "InNet('A'", "Frob"] {
            expectScopeEqualsMatch(evaluator, text)
        }
        // A keep-out is tested as if it saved no net; a hypothetical primitive reads its groups, and a row scope is unknown for it.
        let gnd = evaluator.scope("InNet('GND')"), doc = evaluator.board.document
        #expect(gnd.matches(PrimitiveRef(.tracks, 0)) == true && gnd.matches(PrimitiveRef(.tracks, 0), netless: true) == false)
        #expect(gnd.matches(kind: .tracks, layer: Fixture.mid, net: NetID(doc, 0), component: nil, polygon: nil) == true)
        #expect(evaluator.scope("IsTrack and (TrackWidth > 0)").matches(kind: .tracks, layer: Fixture.top, net: nil, component: nil, polygon: nil) == nil)
        #expect(evaluator.scope("InComponent('U1') or (TrackWidth > 0)").matches(kind: .tracks, layer: Fixture.top, net: nil, component: ComponentID(doc, 0), polygon: nil) == true)
    }

    /// Every scope of the corpus boards: the per-object test equals `match` (every slot of boards up to 5,000 primitive slots, an
    /// even sample of about that many on larger ones; the groups are whole either way).
    @Test func corpusPerObjectScopes() async throws {
        var boards = 0
        for url in Corpus.files().filter({ $0.pathExtension.lowercased() == "pcbdoc" }) {
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            guard data.starts(with: [0xD0, 0xCF, 0x11, 0xE0]) else { continue }
            let board = try await PcbDocument(data: data).board
            let texts = Set(board.rules.rules.flatMap { [$0.scope1, $0.scope2] })
            guard !texts.isEmpty else { continue }
            boards += 1
            let evaluator = PcbQueryEvaluator(board), slots = board.primitiveTables.reduce(0) { $0 + $1.table.slotCount }
            for text in texts { expectScopeEqualsMatch(evaluator, text, every: max(1, slots / 5_000)) }
        }
        guard boards > 0 else { try Test.cancel("no PcbDoc with rules under \(Corpus.root.path)") }
    }
}
