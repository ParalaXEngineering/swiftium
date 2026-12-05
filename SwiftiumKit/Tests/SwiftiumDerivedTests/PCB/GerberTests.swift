import Foundation
import CoreGraphics
import CoreText
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumDerived

@Suite struct GerberTests {
    let origin = ScenePoint(x: 1_000_000, y: -1_000_000)

    @Test func inlinePCBCountsReachGerberAndUnqualifiedCountsWarn() throws {
        var board = Board()
        let mechanical = PcbLayer(0x01020020)
        _ = board.tracks.append(.init(header: .init(layer: mechanical), startX: 0, startY: 0, endX: 100_000, endY: 0, width: 10_000))
        _ = board.nets.append(.init(name: "GND"))
        let id = board.texts.append(.init(header: .init(layer: mechanical), x: 0, y: 0, height: 590_551, strokeWidth: 98_425,
            rotation: 0, mirrored: false, kind: 0, font: "", text: "", strokeFont: 1))
        let date = Date(timeIntervalSince1970: 0)
        func output(_ board: Board) throws -> PCBFabrication {
            try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: date)
        }
        for (source, expected) in [("Track_Count=.Track_Count", "Track_Count=1"), ("Component Count=.Component_Count", "Component Count=0"),
                                   ("Pad_Count=.Pad_Count", "Pad_Count=0"), ("Net_Count=.Net_Count", "Net_Count=1"), ("Hole_Count=.Hole_Count", "Hole_Count=0")] {
            var text = board.texts[id]!; text.text = source; try board.texts.update(id, to: text)
            let actual = try output(board)
            #expect(!actual.warnings.contains { $0.hasPrefix("Special string unresolved:") })
            #expect(plotsText(PCBScene(board, artwork: true), board, expected))
            text.text = expected; try board.texts.update(id, to: text)
            #expect(actual.files.map(\.data) == (try output(board)).files.map(\.data))
        }
        for source in ["Via_Count=.Via_Count", "Arc_Count=.Arc_Count"] {
            var text = board.texts[id]!; text.text = source; try board.texts.update(id, to: text)
            let actual = try output(board)
            #expect(actual.warnings.contains { $0.hasPrefix("Special string unresolved: PcbText(0)") })
            #expect(plotsText(PCBScene(board, artwork: true), board, source))
        }
        let land = PadShape(shape: 1, sizeX: 100_000, sizeY: 100_000)
        _ = board.pads.append(.init(header: .init(layer: mechanical), designator: "", x: 0, y: 0,
            top: land, middle: land, bottom: land, holeSize: 0, rotation: 0, plated: false, stackMode: 0))
        var padText = board.texts[id]!; padText.text = "Pad_Count=.Pad_Count"; try board.texts.update(id, to: padText)
        #expect(try output(board).warnings.contains { $0.hasPrefix("Special string unresolved: PcbText(0)") })
        board.dimensionIssues = ["Unsupported dimension"]
        var text = board.texts[id]!; text.text = "Track_Count=.Track_Count"; try board.texts.update(id, to: text)
        #expect(PCBScene(board, artwork: true).issues.contains { $0.message.hasPrefix("Special string unresolved: PcbText(0)") })
        #expect(try output(board).warnings.contains("Unsupported dimension")) // A malformed dimension warns.
    }

    @Test func quotedComponentDesignatorsReachSceneAndGerberWithoutLiteralArtwork() throws {
        let date = Date(timeIntervalSince1970: 0)
        for layer in [PcbLayer(0x01020005), PcbLayer(0x01020014)] {
            var board = Board()
            let owner = board.components.append(.init(layer: layer, x: 0, y: 0, rotation: 0, designator: "C21", pattern: "C", nameVisible: false))
            let id = board.texts.append(.init(header: .init(layer: layer, flags: 0x000C, component: owner),
                x: 0, y: 0, height: 275_591, strokeWidth: 50_000, rotation: 360, mirrored: layer == PcbLayer(0x01020014),
                kind: 1, font: "Arial", text: "'.Designator'"))
            let scene = PCBScene(board)
            let lines = scene.objects.compactMap { if case let .text(line) = $0.geometry { line.text } else { nil } }
            #expect(lines == ["C21"]) // Ordinary owned text stays visible even when the designated name is hidden.
            let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: date)
            #expect(!output.warnings.contains { $0.hasPrefix("Special string unresolved:") })
            var literal = board.texts[id]!
            literal.text = "C21"; try board.texts.update(id, to: literal)
            let expected = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: date)
            #expect(output.files.map(\.data) == expected.files.map(\.data))
            // DF-183, B289: double-quoted resolves like single-quoted but keeps its quotes around the value.
            literal.text = "\".Designator\""; try board.texts.update(id, to: literal)
            let doubleQuoted = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: date)
            literal.text = "\"C21\""; try board.texts.update(id, to: literal)
            let quotedLiteral = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: date)
            #expect(doubleQuoted.files.map(\.data) == quotedLiteral.files.map(\.data))
            // DF-183: a missing quoted name now behaves like the unquoted one: literal artwork plus a warning, no refusal.
            literal.text = "'.Missing'"; try board.texts.update(id, to: literal)
            let missing = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
            #expect(missing.warnings.contains { $0.hasPrefix("Special string unresolved:") })
            for source in ["'.Designator"] {
                literal.text = source; try board.texts.update(id, to: literal)
                #expect(try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board").warnings.contains { $0.hasPrefix("Special string unresolved:") })
            }
            literal.text = "'.Designator'"; literal.header.component = nil; try board.texts.update(id, to: literal)
            #expect(try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board").warnings.contains { $0.hasPrefix("Special string unresolved:") })
        }
    }

    @Test func negativePlanePadSuperclassWinsBeforeDirectViaRule() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010002), bottom = PcbLayer(0x0100FFFF)
        for (i,l) in [top,plane,bottom].enumerated() { _ = board.layers.append(.init(layer:l,name:"L\(i)",stackPosition:i,planePullback:0)) }
        let gnd = board.nets.append(.init(name:"GND")), signal = board.nets.append(.init(name:"SG0"))
        let boundary = board.shapeOutlines.append(Self.outline)
        _ = board.polygons.append(.init(layer:plane,net:gnd,name:"",isSplitPlane:true,hatchStyle:"",trackWidth:0,shelved:false,outline:boundary))
        // FURU: file order deliberately reversed, priority 1 All Pads relief before priority 2 All direct.
        board.planeRules = [.init(priority:2,style:"Direct"),
            .init(scope:"InPadClass('All Pads')",priority:1,style:"Relief",expansion:200_000,airGap:100_000,conductorWidth:100_000,entries:4),
            .init(isClearance:true,clearance:98_425)]
        let land = PadShape(shape:1,sizeX:500_000,sizeY:500_000)
        _ = board.pads.append(.init(header:.init(layer:PcbLayer(0x0103000F),flags:0x006C,net:gnd),designator:"1",x:1_000_000,y:1_000_000,top:land,middle:land,bottom:land,holeSize:393_701,rotation:0,plated:true,stackMode:0))
        for (net,x) in [(gnd,Int64(500_000)),(signal,1_500_000)] {
            _ = board.vias.append(.init(header:.init(layer:PcbLayer(0x0103000F),flags:0x006C,net:net),x:x,y:500_000,diameter:150_000,holeSize:78_740,startLayer:top,endLayer:bottom))
        }
        func film(_ board:Board) throws -> String {
            let output = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Board")
            return String(decoding:try #require(output.files.first { $0.name == "Board-L2.gbr" }).data,as:UTF8.self)
        }
        let text = try film(board)
        #expect(text.contains("%TF.FilePolarity,Negative*%") && !text.contains("%IPNEG") && !text.contains("%LPC"))
        // Native 1 mm pad hole: inner 2.016 / outer 2.524 mm thermal, diagonal 0.254 mm spokes.
        #expect(text.contains("G36*"))
        let thermals = PCBScene(board,negativePlaneArtwork:true).objects.filter { $0.layer == plane && $0.identity.kind == .pads }
        let radii = thermals.flatMap { object -> [Double] in
            guard case let .polygon(rings,_) = object.geometry else { return [] }
            return rings.joined().map { hypot($0.x-1_000_000,$0.y-1_000_000)*0.00000254 }
        }
        #expect(abs(try #require(radii.min()) - 1.008) < 0.00001)
        #expect(abs(try #require(radii.max()) - 1.262) < 0.00001)
        #expect(text.contains("C,0.699999*%")) // Exact ticks round to native C,0.7000 at Altium's four decimals.
        #expect(text.components(separatedBy:"D03*").count - 1 == 1) // signal via only; GND via connects directly.
        board.planeRules[1].scope = "InPadClass('User Pads')"
        #expect(try !(PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")).warnings.isEmpty) // exports with a warning
        board.planeRules[1].scope = "InPadClass('All Pads')"
        board.planeRules[1].secondScope = "IsPad"
        #expect(try !(PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")).warnings.isEmpty) // exports with a warning
        board.planeRules[1].enabled = false
        #expect(try !film(board).contains("G36*"))
    }

    @Test func catalogueAndWriterUseSameNativeLayersAndMechanicalEligibility() throws {
        var board = Board()
        let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), assembly = PcbLayer(0x0102_0003), construction = PcbLayer(0x0102_0004)
        _ = board.layers.append(.init(layer: top, name: "Signal top", stackPosition: 0))
        _ = board.layers.append(.init(layer: bottom, name: "Signal bottom", stackPosition: 1))
        _ = board.layers.append(.init(layer: assembly, name: "Assembly", mechanicalEnabled: true))
        _ = board.tracks.append(.init(header: .init(layer: assembly), startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000))
        _ = board.tracks.append(.init(header: .init(layer: construction, flags: 0x0200), startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000))
        let catalogue = GerberLayers.available(in: board)
        #expect(catalogue.filter { $0.group == .copper }.map(\.name) == ["Signal top", "Signal bottom"])
        #expect(catalogue.filter { $0.group == .copper }.map(\.number) == [1, 2])
        #expect(catalogue.filter { $0.group == .mechanical }.map(\.id) == [.pcb(assembly.rawValue)])
        #expect(catalogue.first { $0.id == .profile }?.number == nil)
        let files = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board").files
        #expect(Set(files.compactMap(\.layer)) == Set(catalogue.map(\.id)))
        #expect(!files.contains { $0.name.contains("Mechanical4") })
    }

    @Test func aperturesUseMillimetresShapesRotationAndFunctions() throws {
        var writer = GerberWriter(function: "Copper,L1,Top,Signal", origin: origin)
        for (shape, size, rotation, corner) in [(UInt8(1), ScenePoint(x: 100_000, y: 100_000), 0.0, 0.0),
                (1, .init(x: 200_000, y: 100_000), 0, 0), (2, .init(x: 200_000, y: 100_000), 0, 0),
                (2, .init(x: 200_000, y: 100_000), 45, 0), (3, .init(x: 200_000, y: 100_000), 30, 0),
                (9, .init(x: 200_000, y: 100_000), 90, 25_000)] {
            try writer.pad(center: origin, size: size, rotation: rotation, shape: shape, corner: corner, function: "SMDPad,CuDef")
        }
        try writer.pad(center: origin, size: .init(x: 100_000, y: 100_000), rotation: 90, shape: 1, corner: 0, function: "ViaPad")
        let text = String(decoding: writer.data, as: UTF8.self)
        #expect(text.contains("%FSLAX46Y46*%") && text.contains("%MOMM*%") && text.contains("%TF.Part,Single*%"))
        #expect(text.contains("%ADD10C,0.254000*%") && text.contains("%ADD11O,0.508000X0.254000*%"))
        #expect(text.contains("%ADD12R,0.508000X0.254000*%") && text.contains("21,1,0.508000,0.254000,0,0,45.000000*"))
        #expect(text.contains("4,1,8,") && text.contains("1,1,0.127000,"))
        #expect(text.contains("%TA.AperFunction,ViaPad*%") && text.components(separatedBy: "X0Y0D03*").count == 8)
        #expect(throws: CommandError.self) { try writer.pad(center: origin, size: .init(x: 1, y: 1), rotation: 0, shape: 255, corner: 0, function: "ViaPad") }
        #expect(throws: CommandError.self) { try writer.track(origin, .init(x: .infinity, y: 0), width: 100, function: "Conductor") }
    }

    @Test func arcsHaveSignedOffsetsFullCirclesAndOriginCoordinates() throws {
        var writer = GerberWriter(function: "Copper,L1,Top,Signal", origin: origin)
        try writer.arc(center: origin, radius: 1_000_000, start: 0, end: 90, width: 100_000, function: "Conductor")
        try writer.arc(center: origin, radius: 1_000_000, start: 0, end: 360, width: 100_000, function: "Conductor")
        try writer.arc(center: origin, radius: 1_000_000, start: 0, end: 90, width: 100_000, function: "Profile", clockwise: true)
        let text = String(decoding: writer.data, as: UTF8.self)
        #expect(text.contains("X2540000Y0D02*\nG03*\nX0Y2540000I-2540000J0D01*"))
        #expect(text.contains("X2540000Y0D02*\nG03*\nX2540000Y0I-2540000J0D01*"))
        #expect(text.contains("X0Y2540000D02*\nG02*\nX2540000Y0I0J-2540000D01*"))
        #expect(text.components(separatedBy: "%ADD").count == 3) // Same circle, different aperture function.
        #expect(throws: CommandError.self) { try writer.arc(center: origin, radius: 1, start: .nan, end: 1, width: 1, function: "Conductor") }
    }

    @Test func regionsKeepLocalHolesWithoutClearingEarlierCopper() throws {
        let outer = [ScenePoint(x: 0, y: 0), .init(x: 1_000_000, y: 0), .init(x: 1_000_000, y: 1_000_000), .init(x: 0, y: 1_000_000)]
        let hole = [ScenePoint(x: 200_000, y: 200_000), .init(x: 800_000, y: 200_000), .init(x: 800_000, y: 800_000), .init(x: 200_000, y: 800_000)]
        var writer = GerberWriter(function: "Copper,L1,Top,Signal", origin: .init(x: 0, y: 0))
        try writer.region([outer, hole], function: "Conductor")
        let text = String(decoding: writer.data, as: UTF8.self)
        #expect(!text.contains("%LPC"))
        let paths = try regionPaths(text)
        for x in stride(from: 0.13, through: 2.5, by: 0.21) {
            for y in stride(from: 0.17, through: 2.5, by: 0.19) {
                let ink = paths.contains { $0.contains(.init(x: x, y: y)) }
                #expect(ink == !(x > 0.508 && x < 2.032 && y > 0.508 && y < 2.032))
            }
        }
        // A pre-existing track through the hole survives: exported regions contain only dark operations.
        try writer.track(.init(x: 0, y: 500_000), .init(x: 1_000_000, y: 500_000), width: 10_000, function: "Conductor")
        #expect(!String(decoding: writer.data, as: UTF8.self).contains("%LPC"))
        #expect(throws: SceneTriangulationError.self) { try writer.region([[outer[0], outer[2], outer[1], outer[3]]], function: "Conductor") }
    }

    @Test func roundedShortAndNearFullArcsKeepTheirSweep() throws {
        for clockwise in [false, true] {
            for origin in [ScenePoint(x: 0, y: 0), .init(x: 0.17, y: -0.19)] {
                var short = GerberWriter(function: "Copper,L1,Top,Signal", origin: origin)
                try short.arc(center: .init(x: 0, y: 0), radius: 1_000_000, start: 0, end: 0.00001, width: 100_000, function: "Conductor", clockwise: clockwise)
                let text = String(decoding: short.data, as: UTF8.self)
                #expect(!text.contains("G03*") && !text.contains("G02*"))
                #expect(text.contains("D01*"))
                var tiny = GerberWriter(function: "Copper,L1,Top,Signal", origin: origin)
                try tiny.arc(center: .init(x: 0, y: 0), radius: 0.1, start: 0, end: 180, width: 100_000, function: "Conductor", clockwise: clockwise)
                #expect(!String(decoding: tiny.data, as: UTF8.self).contains(clockwise ? "G02*" : "G03*"))
                for end in [359.99999, 359.99998] {
                    var full = GerberWriter(function: "Copper,L1,Top,Signal", origin: origin)
                    try full.arc(center: .init(x: 0, y: 0), radius: 1_000_000, start: 0, end: end, width: 100_000, function: "Conductor", clockwise: clockwise)
                    let arcs = String(decoding: full.data, as: UTF8.self)
                    #expect(arcs.components(separatedBy: clockwise ? "G02*" : "G03*").count == 3)
                    #expect(arcs.contains("X-2540000"))
                }
            }
        }
    }

    /// B62 (TI, Altium 22.7): zero-width lines use a zero-size aperture (no image), kind-2 regions plot nothing; a board cutout joins the profile.
    @Test func zeroWidthLinesAndKind2RegionsHaveNoImageAndCutoutsJoinTheProfile() throws {
        var board = Board()
        let top = PcbLayer(0x0100_0001), mechanical = PcbLayer(0x0102_0037), paste = PcbLayer(0x0103_0008), mask = PcbLayer(0x0103_000A)
        _ = board.layers.append(.init(layer: top, name: "Top", stackPosition: 0))
        _ = board.layers.append(.init(layer: PcbLayer(0x0100_FFFF), name: "Bottom", stackPosition: 1))
        _ = board.tracks.append(.init(header: .init(layer: mechanical), startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 0))
        _ = board.tracks.append(.init(header: .init(layer: mechanical), startX: 0, startY: 100_000, endX: 1_000_000, endY: 100_000, width: 10_000))
        _ = board.arcs.append(.init(header: .init(layer: paste), centerX: 500_000, centerY: 500_000, radius: 100_000, startAngle: 0, endAngle: 180, width: 0))
        let square = board.contours.append(outline: [ContourPoint(x: 200_000, y: 200_000), .init(x: 400_000, y: 200_000), .init(x: 400_000, y: 400_000), .init(x: 200_000, y: 400_000)])
        for layer in [paste, mask] { _ = board.regions.append(.init(header: .init(layer: layer), kind: 2, contours: square)) }
        let cut = [ContourPoint(x: 1_200_000, y: 1_200_000), .init(x: 1_600_000, y: 1_200_000), .init(x: 1_600_000, y: 1_600_000)]
        let result = try PCBFabrication(board: board, outline: Self.outline, cutouts: [[cut]], origin: .init(x: 0, y: 0), name: "Board")
        func text(_ name: String) throws -> String { String(decoding: try #require(result.files.first { $0.name == name }).data, as: UTF8.self) }
        let mech = try text("Board-Mechanical55.gbr")
        #expect(mech.components(separatedBy: "D01*").count == 2 && mech.contains("X2540000Y254000D01*"))
        for name in ["Board-TopPaste.gbr", "Board-TopMask.gbr"] { #expect(try !text(name).contains("D01*") && !text(name).contains("G36*")) }
        let profile = try text("Board-Profile.gbr")
        #expect(profile.contains("X3048000Y3048000D02*") && profile.contains("X4064000Y3048000D01*") && profile.contains("X3048000Y3048000D01*"))
        // Omissions outside the evidenced layers (zero width: Top Paste; kind 2: solder mask) are named.
        #expect(result.warnings.contains("1 zero-width lines not drawn on layer 0x01020037 (1)"))
        #expect(result.warnings.contains("1 kind-2 regions not drawn on layer 0x01030008 (1)"))
        #expect(result.warnings.contains { $0.hasPrefix("Board cutouts") })
        // Outside, crossing and overlapping cutouts use board-minus-cutouts semantics.
        let outside = cut.map { ContourPoint(x: $0.x.whole + 5_000_000, y: $0.y.whole) }
        let crossing = cut.map { ContourPoint(x: $0.x.whole + 600_000, y: $0.y.whole) }
        let overlap = cut.map { ContourPoint(x: $0.x.whole + 100_000, y: $0.y.whole) }
        for cuts in [[[outside]], [[crossing]], [[cut], [overlap]]] {
            _ = try PCBFabrication(board: board, outline: Self.outline, cutouts: cuts, origin: .init(x: 0, y: 0), name: "Board")
        }
        // Triangulation cleans these paths, but the saved profile would retain a spike or zero-length edge.
        for bad in [[cut[0], cut[1], cut[0], cut[1], cut[2]], [cut[0], cut[1], .init(x: 1_400_000, y: 1_200_000), cut[1], cut[2]],
                    [cut[0], cut[0], cut[1], cut[2]], cut + [cut[0]]] {
            for start in bad.indices {
                let ring = Array(bad[start...] + bad[..<start])
                _ = try SceneTriangulation.triangulate([ring.map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) }])
                // The 3D board shape rejects it; the profile is written as saved, with the 3D viewer's issue.
                let written = try PCBFabrication(board: board, outline: Self.outline, cutouts: [[ring]], origin: .init(x: 0, y: 0), name: "Board")
                #expect(written.warnings.contains("Board outline rejected: \(CommandError.invalidArgument("PCB board cutout has a retraced or zero-length edge; the routed profile would not match its validated outline"))."))
                #expect(written.files.contains { $0.name == "Board-Profile.gbr" })
            }
        }
        // A negative width is not drawn, with a warning; board material inside a cutout (an island) is left out of 3D and the profile alike.
        var negative = board
        _ = negative.tracks.append(.init(header: .init(layer: mechanical), startX: 0, startY: 0, endX: 1, endY: 0, width: -1))
        #expect(try PCBFabrication(board: negative, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board").warnings.contains("Non-positive track width"))
        let island = try PCBFabrication(board: board, outline: Self.outline, cutouts: [[cut, cut]], origin: .init(x: 0, y: 0), name: "Board")
        #expect(island.warnings.contains("Board material inside cutouts not drawn (1)"))
        var issues: [String] = []
        #expect(PCB3DScene.cutoutRings([[cut, cut], [Array(cut.prefix(2))]], issues: &issues).count == 1)
        #expect(issues == ["Board material inside cutouts not drawn (1)", "Board cutouts with fewer than 3 vertices not drawn (1)"])
    }

    @Test func boardShapeUnionsPinchesSubtractsCrossingCutoutsAndRefusesSplitOrEmpty() throws {
        func points(_ xy: [(Double, Double)]) -> [ScenePoint] { xy.map { .init(x: $0.0, y: $0.1) } }
        let square = points([(0,0), (1000,0), (1000,1000), (0,1000)])
        let notch = points([(400,800), (600,800), (600,1200), (400,1200)])
        let shape = try PCB3DScene.boardShape(square, cutouts: [notch])
        #expect(shape.count == 1 && abs(SceneTriangulation.area(shape[0])) == 960_000)
        #expect(!SceneTriangulation.contains(.init(x: 500, y: 900), in: shape[0]))
        let pinch = points([(0,0), (1000,0), (1000,1000), (500,1000), (501,999.99), (499,1000), (0,1000)])
        #expect(try PCB3DScene.boardShape(pinch, cutouts: []).count == 1)
        let touching = points([(0,0), (100,0), (100,100), (200,100), (200,200), (100,200), (100,100), (0,100)])
        #expect(throws: CommandError.self) { try PCB3DScene.boardShape(touching, cutouts: []) }
        let split = points([(400,-100), (600,-100), (600,1100), (400,1100)])
        let empty = points([(-100,-100), (1100,-100), (1100,1100), (-100,1100)])
        for cut in [split, empty] { #expect(throws: CommandError.self) { try PCB3DScene.boardShape(square, cutouts: [cut]) } }
        let bowtie = points([(0,0), (1000,1000), (0,1000), (1000,0)])
        #expect(throws: CommandError.self) { try PCB3DScene.boardShape(bowtie, cutouts: []) }
        // A pentagram can union into one outer contour; it is still an unevidenced substantial crossing.
        let star = points([(0,1000), (588,-809), (-951,309), (951,309), (-588,-809)])
        #expect(throws: CommandError.self) { try PCB3DScene.boardShape(star, cutouts: []) }
        let tinyLobe = points([(0,0), (20_000_000,0), (20_000_000,20_000_000), (10_000_000,20_000_000),
            (10_018_000,20_001_000), (10_019_000,20_001_000), (10_000_000,20_000_000), (0,20_000_000)])
        #expect(try PCB3DScene.boardShape(tinyLobe, cutouts: []).count == 1)
        #expect(throws: CommandError.self) {
            try PCB3DScene.boardShape(tinyLobe.map { .init(x: $0.x * 2, y: $0.y * 2) }, cutouts: [])
        }
        var joinedLobe = tinyLobe
        joinedLobe.swapAt(4, 5)
        #expect(try PCB3DScene.boardShape(joinedLobe, cutouts: []).count == 1)
        #expect(throws: CommandError.self) {
            try PCB3DScene.boardShape(joinedLobe.map { .init(x: $0.x * 2, y: $0.y * 2) }, cutouts: [])
        }
        let separated = points([(0,0), (100,0), (100,100), (0,100), (0,0), (200,0), (300,0), (300,100), (200,100), (200,0), (0,0)])
        #expect(throws: CommandError.self) { try PCB3DScene.boardShape(separated, cutouts: []) }
        let vertices = pinch.map { ShapeVertex(x: Int64($0.x), y: Int64($0.y)) }
        _ = try PCBFabrication(board: Board(), outline: vertices, origin: .init(x: 0, y: 0), name: "Pinch")
        var parameters = PCB3DParameters(); parameters.outline = vertices
        #expect(!PCB3DScene.bare(board: Board(), parameters: parameters).issues.contains { $0.contains("Board outline rejected") })
    }

    @Test func sfbFAZUREProfileAndFBUNNYMaskEvidence() async throws {
        let azure = Corpus.root.appending(path: "azure-mt3620-exmstlp/design/Altium P-MT3620EXMSTLP-2-0/P-MT3620EXMSTLP-2-0.PcbDoc")
        let bunny = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PCBdoc")
        guard FileManager.default.fileExists(atPath: azure.path), FileManager.default.fileExists(atPath: bunny.path) else {
            try Test.cancel("Optional SFB native-output copies absent")
        }
        let azureDocument = try await PcbDocument(contentsOf: azure)
        let parameters = azureDocument.preview3DParameters()
        let points = try PCB3DScene.outlinePoints(parameters.outline)
        let cuts = parameters.cutouts.map { $0[0].map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) } }
        #expect(try PCB3DScene.boardShape(points, cutouts: cuts).count == 1)
        let profile = try PCBFabrication(board: Board(), outline: parameters.outline, cutouts: parameters.cutouts, origin: .init(x: 0, y: 0), name: "FAZURE")
        #expect(profile.files.contains { $0.layer == .profile })
        let bare = PCB3DScene.bare(board: azureDocument.board, parameters: parameters)
        #expect(!bare.issues.contains { $0.hasPrefix("Board outline rejected") })
        #expect(bare.stack.count == 11)

        let bunnyDocument = try await PcbDocument(contentsOf: bunny)
        let scene = PCBScene(bunnyDocument.board, artwork: true)
        // B84: Altium plotted 0.7112 mm where the saved rule gives 0.8128 mm; viewer and export draw the rule, without a warning.
        #expect(!scene.issues.contains { $0.message.contains("B84") || $0.message.contains("opening") })
        let openings = scene.objects.filter { [0x0103000A, 0x0103000B].contains($0.layer.rawValue) && (381...389).contains($0.identity.pcb?.slot ?? .max) }
        #expect(openings.count == 18)
        for opening in openings {
            guard case let .pad(_, size, _, shape, _) = opening.geometry else { Issue.record("Expected solder pad"); continue }
            #expect(size == .init(x: 320_000, y: 320_000))
            #expect(shape == 1)
        }
        let output = try PCBFabrication(board: bunnyDocument.board, outline: bunnyDocument.preview3DParameters().outline, origin: .init(x: 0, y: 0), name: "FBUNNY")
        #expect(!output.warnings.contains { $0.contains("B84") || $0.contains("opening") })
    }

    @Test func customPasteWithoutUsableEntryExportsNoPaste() throws {
        for size: (Int64, Int64)? in [nil, (0, 680_000), (680_000, 0)] {
            var board = Board()
            let shape = PadShape(shape: 1, sizeX: 100_000, sizeY: 100_000)
            _ = board.pads.append(.init(header: .init(layer: PcbLayer(0x01000001)), designator: "1", x: 0, y: 0,
                top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0,
                mask: .init(solder: 0, paste: -999_990_000, solderMode: 2, pasteMode: 2)))
            board.customMaskShapes[0] = [.init(layer: PcbLayer(size == nil ? 0x0103000A : 0x01030008), shape: 1,
                sizeX: size?.0 ?? 680_000, sizeY: size?.1 ?? 680_000, cornerRadius: 0)]
            // The active paste sentinel without a usable entry (none, or a zero dimension) opens no paste, without a warning.
            let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Paste")
            #expect(!output.warnings.contains { $0.hasPrefix("Custom") || $0.contains("opening") }, "\(output.warnings)")
            #expect(!PCBScene(board, artwork: true).objects.contains { $0.layer.rawValue == 0x01030008 })
        }
    }

    @Test func sfbFOAK613AndFFASTFCW308Controls() async throws {
        let oak = Corpus.root.appending(path: "oak-dm3370-rae/design/PCB/DM3370.PcbDoc")
        guard FileManager.default.fileExists(atPath: oak.path) else { try Test.cancel("Optional FOAK 613 evidence absent") }
        let oakDocument = try await PcbDocument(contentsOf: oak)
        var frameBoard = Board()
        frameBoard.embeddedFonts = oakDocument.board.embeddedFonts
        _ = frameBoard.texts.append(oakDocument.board.texts.columns.row(at: 613, document: oakDocument.board.document))
        #expect(try PCBFabrication(board: frameBoard, outline: Self.outline, origin: .init(x: 0, y: 0), name: "FOAK613").files.contains { $0.name == "FOAK613-TopLegend.gbr" })
        for path in ["fixtures/design/kicad_kicad/pcbnew/plugins/altium/issue24456/Fastino_Ground_Isolator.PcbDoc", "cw308t-stm32f/design/altium_src/CW308T_STM32F415.PcbDoc"] {
            let url = Corpus.root.appending(path: path)
            guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Optional SFB mask control absent: \(path)") }
            let document = try await PcbDocument(contentsOf: url)
            var board = document.board
            // Isolate masks from concurrent special-string work and known unrelated text failures.
            board.texts = Board().texts
            let output = try PCBFabrication(board: board, outline: document.preview3DParameters().outline, origin: .init(x: 0, y: 0), name: "Control")
            #expect(output.files.contains { $0.name == "Control-TopPaste.gbr" })
            #expect(output.files.contains { $0.name == "Control-TopMask.gbr" })
            #expect(output.files.contains { $0.name == "Control-BottomMask.gbr" })
        }
    }

    @Test func throughHoleComponentPadsKeepTheirFunctionOnInnerLayers() throws {
        var board = Board()
        for (i, layer) in [PcbLayer(0x01000001), PcbLayer(0x01000002), PcbLayer(0x0100FFFF)].enumerated() {
            _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i))
        }
        let shape = PadShape(shape: 1, sizeX: 100_000, sizeY: 100_000)
        _ = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "1", x: 200_000, y: 200_000, top: shape, middle: shape, bottom: shape, holeSize: 50_000, rotation: 0, plated: true, stackMode: 0))
        let result = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
        for layer in 1...3 {
            let file = try #require(result.files.first { $0.name == "Board-L\(layer).gbr" })
            let text = String(decoding: file.data, as: UTF8.self)
            #expect(text.contains("%TA.AperFunction,ComponentPad*%"))
            #expect(!text.contains("%TA.AperFunction,ViaPad*%"))
        }
    }

    /// B57: Altium's `IncludeUnconnectedMidLayerPads=False` drops only inner lands without same-net copper contact.
    @Test func excludingUnconnectedMidLayerPadsDropsOnlyUnusedInnerLands() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), mid = PcbLayer(0x01000002), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, mid, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i)) }
        let net = board.nets.append(.init(name: "GND")), shape = PadShape(shape: 1, sizeX: 100_000, sizeY: 100_000)
        for x: Int64 in [200_000, 600_000] {
            _ = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F), net: net), designator: "1", x: x, y: 200_000, top: shape, middle: shape, bottom: shape, holeSize: 50_000, rotation: 0, plated: true, stackMode: 0))
        }
        _ = board.tracks.append(.init(header: .init(layer: mid, net: net), startX: 200_000, startY: 200_000, endX: 200_000, endY: 600_000, width: 20_000))
        func export(_ include: Bool) throws -> PCBFabrication {
            try PCBFabrication(board: board.withMaskDefaults(solder: 40_000, paste: 0), outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: Date(timeIntervalSince1970: 0), includeUnconnectedMidLayerPads: include)
        }
        let kept = try export(true), removed = try export(false)
        func flashes(_ result: PCBFabrication, _ suffix: String) throws -> Int {
            String(decoding: try #require(result.files.first { $0.name.hasSuffix(suffix) }).data, as: UTF8.self).components(separatedBy: "D03*").count - 1
        }
        #expect(try flashes(kept, "L2.gbr") == 2)
        #expect(try flashes(removed, "L2.gbr") == 1)
        let removedL2 = String(decoding: try #require(removed.files.first { $0.name.hasSuffix("L2.gbr") }).data, as: UTF8.self)
        #expect(removedL2.contains("X508000Y508000D03*") && !removedL2.contains("X1524000Y508000D03*"))
        for suffix in ["L1.gbr", "L3.gbr", "TopMask.gbr", "BottomMask.gbr"] { #expect(try flashes(removed, suffix) == flashes(kept, suffix)) }
        #expect(removed.drills == kept.drills)
        #expect(removed.files.filter { $0.name.hasSuffix(".drl") }.map(\.data) == kept.files.filter { $0.name.hasSuffix(".drl") }.map(\.data))
        #expect(removed.warnings.contains { $0.contains("without local same-net copper contact are removed") })
        #expect(kept.warnings.contains { $0.contains("other unused inner lands are kept") })
    }

    /// B57 review: an uncertain land contact keeps the land, with a warning; a shelved pour is no contact.
    /// B60: artwork (fabrication and `render --artwork`) drops keep-outs, which the viewer still shows.
    @Test func artworkDropsKeepoutsAndShelvedPoursAndKeepsUncertainLandContacts() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), mid = PcbLayer(0x01000002), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, mid, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i)) }
        let net = board.nets.append(.init(name: "GND"))
        _ = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F), net: net), x: 200_000, y: 200_000, diameter: 100_000, holeSize: 50_000, startLayer: top, endLayer: bottom))
        let points = [ShapeVertex(x: 100_000, y: 100_000), .init(x: 300_000, y: 100_000), .init(x: 300_000, y: 300_000), .init(x: 100_000, y: 300_000)]
        let polygon = board.polygons.append(.init(layer: mid, net: net, name: "GND", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: true, outline: board.shapeOutlines.append(points)))
        _ = board.regions.append(.init(header: .init(layer: mid, polygon: polygon), kind: 0, contours: board.contours.append(outline: points.map { .init(x: $0.x, y: $0.y) })))
        // Keep-out track (flags2 = 2), 0.3048 mm wide; no other object uses that aperture.
        _ = board.tracks.append(.init(header: .init(layer: top, flags: 0x020C), startX: 500_000, startY: 500_000, endX: 900_000, endY: 500_000, width: 120_000))
        #expect(PCBScene(board).objects.contains { $0.identity.kind == .tracks })
        #expect(!PCBScene(board, artwork: true).objects.contains { $0.identity.kind == .tracks || $0.identity.kind == .regions })
        func export(_ include: Bool) throws -> PCBFabrication {
            try PCBFabrication(board: board.withMaskDefaults(solder: 40_000, paste: 0), outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", includeUnconnectedMidLayerPads: include)
        }
        func text(_ result: PCBFabrication, _ suffix: String) throws -> String { String(decoding: try #require(result.files.first { $0.name.hasSuffix(suffix) }).data, as: UTF8.self) }
        let removed = try export(false)
        #expect(try !text(removed, "L1.gbr").contains("0.304800"))
        #expect(try !text(removed, "L2.gbr").contains("D03*"))
        #expect(try text(removed, "L1.gbr").contains("D03*"))
        _ = board.arcs.append(.init(header: .init(layer: mid, net: net), centerX: 200_000, centerY: 200_000, radius: 30_000, startAngle: 0, endAngle: 360, width: 10_000))
        #expect(try export(false).warnings.contains { $0.hasPrefix("Manufacturing land removal retained uncertain contacts") })
        #expect(try text(export(false), "L2.gbr").contains("D03*"))
        #expect(try text(export(true), "L2.gbr").contains("D03*"))
        // A definite same-net contact decides even when an arc's contact is undecidable.
        _ = board.tracks.append(.init(header: .init(layer: mid, net: net), startX: 200_000, startY: 200_000, endX: 400_000, endY: 200_000, width: 20_000))
        #expect(try text(export(false), "L2.gbr").contains("D03*"))
    }

    @Test func fabricationLayersUseMaskDefaultsTentingAndPolarity() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010001), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, plane, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 0)) }
        let net = board.nets.append(.init(name: "GND")), outline = Self.outline
        let boundary = board.shapeOutlines.append(outline)
        _ = board.polygons.append(.init(layer: plane, net: net, name: "Plane", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: boundary))
        let shape = PadShape(shape: 1, sizeX: 100_000, sizeY: 100_000)
        _ = board.pads.append(.init(header: .init(layer: top), designator: "1", x: 200_000, y: 200_000, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0))
        _ = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F), flags: 0x006C), x: 500_000, y: 500_000, diameter: 100_000, holeSize: 50_000, startLayer: top, endLayer: bottom))
        board.planeRules = [.init(isClearance: true, clearance: 20_000)]
        let result = try PCBFabrication(board: board.withMaskDefaults(solder: 40_000, paste: 0), outline: outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: Date(timeIntervalSince1970: 0))
        func file(_ suffix: String) throws -> String { String(decoding: try #require(result.files.first { $0.name.hasSuffix(suffix) }).data, as: UTF8.self) }
        #expect(try file("TopMask.gbr").contains("%ADD10C,0.457200*%"))
        #expect(try file("TopMask.gbr").contains("%TF.FilePolarity,Negative*%"))
        #expect(try file("TopMask.gbr").contains("%TA.AperFunction,Material*%"))
        #expect(try file("TopPaste.gbr").contains("%ADD10C,0.254000*%"))
        #expect(try file("L2.gbr").contains("%TF.FileFunction,Copper,L2,Inr,Plane*%"))
        #expect(try file("L2.gbr").contains("%TF.FilePolarity,Negative*%"))
        #expect(try file("L2.gbr").contains("%TA.AperFunction,Other,PlaneClearance*%"))
        #expect(try file("L2.gbr").contains("%ADD10C,0.228600*%"))
        #expect(try !file("BottomMask.gbr").contains("D03*")) // Tented via on both faces.
        #expect(try file("Profile.gbr").contains("%TF.FileFunction,Profile,NP*%"))
        let job = try JSONSerialization.jsonObject(with: #require(result.files.last).data) as? [String: Any]
        #expect((job?["FilesAttributes"] as? [[String: String]])?.count == result.files.count-1)
        let header = try #require(job?["Header"] as? [String: Any])
        #expect(header["CreationDate"] as? String == "1970-01-01T00:00:00Z")
        #expect((job?["FilesAttributes"] as? [[String: String]])?.allSatisfy { ["NC", "Gerber"].contains($0["FileFormat"] ?? "") } == true)
        let specs = try #require(job?["GeneralSpecs"] as? [String: Any])
        #expect(specs["LayerNumber"] as? Int == 3)
        #expect((specs["Size"] as? [String: Double])?["X"] == 5.08)
        board.maskRules = [.init(paste: false, scope: "UnsupportedQuery", expansion: 100)]
        #expect(try !(PCBFabrication(board: board, outline: outline, origin: .init(x: 0, y: 0), name: "Board")).warnings.isEmpty) // exports with a warning
    }

    @Test func negativePlanesStrokePullbackBorderAndKeepSplitLines() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010001), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, plane, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 50_000)) }
        let net = board.nets.append(.init(name: "GND")), boundary = board.shapeOutlines.append(Self.outline)
        _ = board.polygons.append(.init(layer: plane, net: net, name: "Plane", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: boundary))
        _ = board.tracks.append(.init(header: .init(layer: plane), startX: 1_000_000, startY: 0, endX: 1_000_000, endY: 2_000_000, width: 25_000))
        let result = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Border")
        let text = String(decoding: try #require(result.files.first { $0.name == "Border-L2.gbr" }).data, as: UTF8.self)
        #expect(text.contains("%ADD10C,0.254000*%"))
        #expect(text.contains("X0Y0D02*") && text.contains("X5080000Y5080000D01*"))
        #expect(text.contains("0.063500*%") && text.contains("X2540000Y5080000D01*"))
        let id = try #require(board.layers.ids.first { board.layers[$0]?.layer == plane })
        // The pullback also borders each cutout ring.
        let cut: [ContourPoint] = [.init(x: 1_200_000, y: 1_200_000), .init(x: 1_600_000, y: 1_200_000), .init(x: 1_600_000, y: 1_600_000), .init(x: 1_200_000, y: 1_600_000)]
        let cutResult = try PCBFabrication(board: board, outline: Self.outline, cutouts: [[cut]], origin: .init(x: 0, y: 0), name: "Cut")
        let cutText = String(decoding: try #require(cutResult.files.first { $0.name == "Cut-L2.gbr" }).data, as: UTF8.self)
        #expect(cutText.contains("X3048000Y3048000D02*") && cutText.contains("X4064000Y3048000D01*") && cutText.contains("X3048000Y3048000D01*"))
        // An absent pullback is 0 (no border); a corrupt negative one is 0 with a warning.
        var row = board.layers[id]!; row.planePullback = nil; try board.layers.update(id, to: row)
        let absent = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Absent")
        #expect(!String(decoding: try #require(absent.files.first { $0.name == "Absent-L2.gbr" }).data, as: UTF8.self).contains("%ADD10C,0.254000*%"))
        #expect(!absent.warnings.contains { $0.hasPrefix("Plane pullback") })
        row.planePullback = -5; try board.layers.update(id, to: row)
        #expect(try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Corrupt").warnings.contains("Plane pullback on L1 is invalid (-5); 0 used"))
    }

    @Test func nonPlatedPadWithNegativeLandIsHoleOnly() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010001), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, plane, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 0, planeNetName: layer == plane ? "(No Net)" : nil)) }
        board.planeRules = [.init(isClearance: true, clearance: 20_000)]
        // Einsy J19 (Altium 26.1.1): a -0.2794 mm land on a non-plated hole plots only the drill and the plane clearance.
        let land = PadShape(shape: 1, sizeX: -110_000, sizeY: -110_000)
        let id = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "", x: 1_000_000, y: 1_000_000, top: land, middle: land, bottom: land, holeSize: 100_000, rotation: 0, plated: false, stackMode: 0))
        func export() throws -> PCBFabrication { try PCBFabrication(board: board.withMaskDefaults(solder: 40_000, paste: 0), outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board") }
        let result = try export()
        func file(_ suffix: String) throws -> String { String(decoding: try #require(result.files.first { $0.name.hasSuffix(suffix) }).data, as: UTF8.self) }
        for suffix in ["L1.gbr", "L3.gbr", "TopMask.gbr", "BottomMask.gbr", "TopPaste.gbr", "BottomPaste.gbr"] { #expect(try !file(suffix).contains("D03*")) }
        // No split plane and an explicit (No Net): one netless plane, the hole cleared by hole + 2 x clearance.
        #expect(try file("L2.gbr").contains("%ADD10C,0.355600*%"))
        #expect(result.drills.map(\.file) == ["Board-NPTH-L1-L3.drl"] && result.drills.first?.hits == 1)
        // Absent PLANE<n>NETNAME: the hole is cleared the same way.
        let layerID = try #require(board.layers.ids.first { board.layers[$0]?.layer == plane })
        var row = board.layers[layerID]!; row.planeNetName = nil; try board.layers.update(layerID, to: row)
        #expect(try String(decoding: #require(export().files.first { $0.name.hasSuffix("L2.gbr") }).data, as: UTF8.self).contains("%ADD10C,0.355600*%"))
        row.planeNetName = "(No Net)"; try board.layers.update(layerID, to: row)
        // A hole-based solder mask on such a pad is not in Einsy's evidence: refused, not opened.
        var masked = board.pads[id]!; masked.mask = .init(solder: 0, solderMode: 2, fromHole: true); try board.pads.update(id, to: masked)
        #expect(try !(export()).warnings.isEmpty) // exports with a warning
        masked.mask = nil; try board.pads.update(id, to: masked)
        var plated = board.pads[id]!; plated.plated = true; try board.pads.update(id, to: plated)
        #expect(try !(export()).warnings.isEmpty) // exports with a warning
    }

    @Test func negativePlaneHolesJoinOnlyTheSplitPlaneTheyLieIn() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010001), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, plane, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 0)) }
        let a = board.nets.append(.init(name: "A")), b = board.nets.append(.init(name: "B"))
        // Einsy GND: two saved split planes on one layer, the second non-convex (an L around the first's corner).
        let left = board.shapeOutlines.append([.init(x: 0, y: 0), .init(x: 1_000_000, y: 0), .init(x: 1_000_000, y: 1_000_000), .init(x: 0, y: 1_000_000)])
        let rest = board.shapeOutlines.append([.init(x: 1_000_000, y: 0), .init(x: 2_000_000, y: 0), .init(x: 2_000_000, y: 2_000_000), .init(x: 0, y: 2_000_000), .init(x: 0, y: 1_000_000), .init(x: 1_000_000, y: 1_000_000)])
        for (net, outline) in [(a, left), (b, rest)] {
            _ = board.polygons.append(.init(layer: plane, net: net, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
        }
        board.planeRules = [.init(isClearance: true, clearance: 20_000), .init(style: "Direct")]
        for (x, y) in [(500_000, 500_000), (1_500_000, 500_000), (500_000, 1_500_000)] as [(Int64, Int64)] {
            _ = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F), flags: 0x006C, net: a), x: x, y: y, diameter: 100_000, holeSize: 50_000, startLayer: top, endLayer: bottom))
        }
        func planeFile(_ board: Board) throws -> String {
            let result = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
            return String(decoding: try #require(result.files.first { $0.name == "Board-L2.gbr" }).data, as: UTF8.self)
        }
        // A's via in A connects directly (no flash); A's vias in B's plane are cleared.
        #expect(try planeFile(board).components(separatedBy: "D03*").count - 1 == 2)
        // A direct connection whose hole crosses its split boundary still connects (connections are not clipped).
        var crossing = board
        _ = crossing.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F), flags: 0x006C, net: a), x: 990_000, y: 500_000, diameter: 100_000, holeSize: 50_000, startLayer: top, endLayer: bottom))
        #expect(try planeFile(crossing).components(separatedBy: "D03*").count - 1 == 2)
        // Wide thermal spokes leave no clearance polygons, even across the split boundary.
        crossing.planeRules[1] = .init(style: "Relief", expansion: 0, airGap: 1_000, conductorWidth: 100_000, entries: 4)
        #expect(try planeFile(crossing).components(separatedBy: "D03*").count - 1 == 2)
        // FEDP: strictly nested splits give the hole to the innermost split, regardless of saved order.
        var nested = board
        let inner = nested.shapeOutlines.append([.init(x: 1_400_000, y: 400_000), .init(x: 1_600_000, y: 400_000), .init(x: 1_600_000, y: 600_000), .init(x: 1_400_000, y: 600_000)])
        _ = nested.polygons.append(.init(layer: plane, net: a, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: inner))
        #expect(try planeFile(nested).components(separatedBy: "D03*").count - 1 == 1)
        // An outer-net hole near a child's boundary connects directly to the outer split.
        _ = nested.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F), flags: 0x006C, net: b), x: 1_390_000, y: 500_000, diameter: 100_000, holeSize: 50_000, startLayer: top, endLayer: bottom))
        #expect(try planeFile(nested).components(separatedBy: "D03*").count - 1 == 1)
        // A plane layer saved with a net but no split plane: holes of another net get the plane clearance anti-pad;
        // holes of the layer's own net connect.
        var unsplit = board
        for id in unsplit.polygons.ids { try unsplit.polygons.remove(id) }
        let id = try #require(unsplit.layers.ids.first { unsplit.layers[$0]?.layer == plane })
        var row = unsplit.layers[id]!; row.planeNetName = "B"; try unsplit.layers.update(id, to: row)
        #expect(try planeFile(unsplit).components(separatedBy: "D03*").count - 1 == 3)
        row.planeNetName = "A"; try unsplit.layers.update(id, to: row)
        #expect(try planeFile(unsplit).components(separatedBy: "D03*").count - 1 == 0)
    }

    @Test(arguments: [("Direct", Int64(580_000)), ("Direct", 575_000), ("Relief", 550_000)])
    func negativePlaneConnectionsAcrossOverlappingSplitsAreDrawnUnclipped(style: String, x: Int64) throws {
        var board = Board()
        let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010001), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, plane, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 0)) }
        let a = board.nets.append(.init(name: "A")), b = board.nets.append(.init(name: "B"))
        for (net, left, right) in [(a, Int64(0), Int64(1_000_000)), (b, 600_000, 1_200_000)] {
            let outline = board.shapeOutlines.append([.init(x: left, y: 0), .init(x: right, y: 0), .init(x: right, y: 1_000_000), .init(x: left, y: 1_000_000)])
            _ = board.polygons.append(.init(layer: plane, net: net, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
        }
        board.planeRules = [.init(isClearance: true, clearance: 20_000), .init(style: style, expansion: 10_000, airGap: 40_000, conductorWidth: 10_000, entries: 4)]
        let via = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F), flags: 0x006C, net: a), x: 500_000, y: 500_000, diameter: 100_000, holeSize: 50_000, startLayer: top, endLayer: bottom))
        func export() throws -> PCBFabrication { try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board") }
        func planeFile() throws -> String { String(decoding: try #require(export().files.first { $0.name == "Board-L2.gbr" }).data, as: UTF8.self) }
        _ = try export() // The connection stays clear of B despite the overlapping splits.
        // Centers remain outside B: A owns the hole; the direct hole or the thermal crosses into B unclipped.
        var moved = board.vias[via]!; moved.x = x; try board.vias.update(via, to: moved)
        #expect(try planeFile().contains("G36*") == (style == "Relief"))
        #expect(try !planeFile().contains("D03*"))
        // Inside both overlapping splits the later saved split (B) wins: A's hole is cleared.
        moved.x = 800_000; try board.vias.update(via, to: moved)
        #expect(try planeFile().contains("D03*") && !planeFile().contains("G36*"))
    }

    @Test func roundThroughViaInInteriorSplitGapClearsWithoutAssigningANet() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010001), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, plane, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 50_000)) }
        let net = board.nets.append(.init(name: "GND"))
        for (left, right) in [(Int64(200_000), Int64(950_000)), (1_050_000, 1_800_000)] {
            let outline = board.shapeOutlines.append([.init(x: left, y: 200_000), .init(x: right, y: 200_000), .init(x: right, y: 1_800_000), .init(x: left, y: 1_800_000)])
            _ = board.polygons.append(.init(layer: plane, net: net, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
        }
        board.planeRules = [.init(isClearance: true, clearance: 78_740), .init(style: "Direct")]
        let via = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F), flags: 0x006C, net: net), x: 1_000_000, y: 1_000_000, diameter: 100_000, holeSize: 59_055, startLayer: top, endLayer: bottom))
        func export(_ b: Board) throws -> PCBFabrication { try PCBFabrication(board: b, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Gap") }
        let result = try export(board)
        let text = String(decoding: try #require(result.files.first { $0.name == "Gap-L2.gbr" }).data, as: UTF8.self)
        #expect(text.contains("C,0.549999")) // 0.15 mm hole + twice 0.20 mm, even beside the same net.
        func planeFile(_ b: Board) throws -> String { String(decoding: try #require(export(b).files.first { $0.name == "Gap-L2.gbr" }).data, as: UTF8.self) }
        // Gaps at the board edge, outside the board and blind vias ending on the plane clear the same way.
        for (x, y, end) in [(Int64(1_000_000), Int64(10_000), bottom), (3_000_000, 1_000_000, bottom), (1_000_000, 1_000_000, plane)] {
            var other = board, row = other.vias[via]!
            row.x = x; row.y = y; row.endLayer = end; try other.vias.update(via, to: row)
            #expect(try planeFile(other).contains("C,0.549999"))
        }
        // Another gap topology on the layer (overlapping or edge-sharing splits) does not change it.
        for left in [Int64(850_000), 950_000] {
            var other = board
            let outline = other.shapeOutlines.append([.init(x: left, y: 1_400_000), .init(x: 990_000, y: 1_400_000), .init(x: 990_000, y: 1_600_000), .init(x: left, y: 1_600_000)])
            _ = other.polygons.append(.init(layer: plane, net: net, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
            #expect(try planeFile(other).contains("C,0.549999"))
        }
        // A clearance rule with an unknown query is skipped: Altium's default 20 mil clearance applies.
        var unknown = board
        unknown.planeRules[0] = .init(scope: "UnqualifiedScope", isClearance: true, clearance: 78_740)
        let cleared = PCBScene(unknown, negativePlaneArtwork: true).objects.first { $0.layer == plane && $0.identity.pcb == PrimitiveRef(.vias, via.slot) }
        if case let .pad(_, size, _, _, _) = cleared?.geometry { #expect(size.x == 459_055) } else { Issue.record("missing default clearance") }
        // Holed pads in a gap clear like vias.
        try unknown.vias.remove(via); unknown.planeRules = board.planeRules
        let land = PadShape(shape: 1, sizeX: 100_000, sizeY: 100_000)
        _ = unknown.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "1", x: 1_000_000, y: 1_000_000, top: land, middle: land, bottom: land, holeSize: 59_055, rotation: 0, plated: true, stackMode: 0))
        #expect(try planeFile(unknown).contains("C,0.549999"))
    }

    @Test func splitGapViaInConcaveNotchWithNestedSplitIsCleared() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010001), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, plane, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 50_000)) }
        let net = board.nets.append(.init(name: "GND"))
        let outer: [ShapeVertex] = [
            .init(x: 200_000, y: 200_000), .init(x: 1_800_000, y: 200_000),
            .init(x: 1_800_000, y: 600_000), .init(x: 600_000, y: 600_000),
            .init(x: 600_000, y: 1_400_000), .init(x: 1_800_000, y: 1_400_000),
            .init(x: 1_800_000, y: 1_800_000), .init(x: 200_000, y: 1_800_000)
        ]
        let inner: [ShapeVertex] = [.init(x: 300_000, y: 800_000), .init(x: 500_000, y: 800_000), .init(x: 500_000, y: 1_200_000), .init(x: 300_000, y: 1_200_000)]
        for vertices in [outer, inner] {
            let outline = board.shapeOutlines.append(vertices)
            _ = board.polygons.append(.init(layer: plane, net: net, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
        }
        board.planeRules = [.init(isClearance: true, clearance: 78_740), .init(style: "Direct")]
        // Inside the combined convex hull, but in the outer split's open notch, outside both splits.
        let via = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F), flags: 0x006C, net: net), x: 1_000_000, y: 1_000_000, diameter: 100_000, holeSize: 59_055, startLayer: top, endLayer: bottom))
        var issues: [SceneIssue] = []
        let objects = PCBPlaneArtwork.replacingLands([], board: board, issues: &issues)
        #expect(objects.contains { $0.layer == plane && $0.identity.pcb == PrimitiveRef(.vias, via.slot) })
        #expect(issues.isEmpty)
        let notch = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Notch")
        #expect(String(decoding: try #require(notch.files.first { $0.name == "Notch-L2.gbr" }).data, as: UTF8.self).contains("C,0.549999"))
    }

    @Test func nativeFWRSSplitGapViasHaveFullClearanceArtwork() async throws {
        let path = Corpus.root.appending(path: "wr-switch-scb/design/SCB_SAM9G45/uTCA_MCH_PCB3.pcbdoc")
        guard FileManager.default.fileExists(atPath: path.path) else { try Test.cancel("FWRS split-gap evidence unavailable") }
        let document = try await PcbDocument(contentsOf: path)
        var issues: [SceneIssue] = []
        let objects = PCBPlaneArtwork.replacingLands([], board: document.board, issues: &issues)
        for (plane, slots) in [(UInt32(0x01010002), [1247,1973,2614,2631]), (0x01010006, [52,54,92,93,96,97,100,101,102,103,104,105,325,552,1463,1575,1788,2167])] {
            for slot in slots {
                let ref = PrimitiveRef(.vias, UInt32(slot))
                let object = try #require(objects.first { $0.layer.rawValue == plane && $0.identity.pcb == ref })
                guard case let .pad(_, size, _, shape, _) = object.geometry else { Issue.record("Gap must emit a circular clearance"); continue }
                let hole = document.board.vias.columns.holeSize[slot]
                #expect(shape == 1 && size.x == size.y)
                #expect(abs(size.x * 0.00000254 - (Double(hole) * 0.00000254 + 0.4)) < 0.00001)
            }
        }
        #expect(!issues.contains { $0.message.hasPrefix("Plane ") })
    }

    @Test func drillSlotsUsePhysicalHoleAndLayerSpans() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), mid = PcbLayer(0x01000002), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, mid, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 0)) }
        board.padStacks = [.init(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 2, slotLength: 200_000, slotRotation: 90,
            offsetX: [], offsetY: [], roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [], entries: [])]
        // The drill must use the physical hole, independently of this larger land.
        let shape = PadShape(shape: 1, sizeX: 300_000, sizeY: 300_000)
        _ = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "1", x: 1_000_000, y: -1_000_000, top: shape, middle: shape, bottom: shape, holeSize: 100_000, rotation: 0, plated: false, stackMode: 0, stack: 0))
        _ = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F)), x: 500_000, y: 500_000, diameter: 50_000, holeSize: 20_000, startLayer: top, endLayer: mid))
        let result = try PCBFabrication(board: board, outline: Self.outline, origin: origin, name: "Board")
        let slots = String(decoding: try #require(result.files.first { $0.name.contains("slots") }).data, as: UTF8.self)
        #expect(slots.contains(";TYPE=NON_PLATED") && slots.contains("T1C0.254000"))
        #expect(slots.contains("X0000000000Y-0000127000G85X0000000000Y0000127000"))
        #expect(result.files.contains { $0.name == "Board-PTH-L1-L2.drl" })
        #expect(result.files.first { $0.name == "Board-PTH-L1-L2.drl" }?.function == "Plated,1,2,Blind,Drill")
        #expect(result.drills.reduce(0) { $0 + $1.hits } == 2)
    }

    /// Coincident identical holes drill once (as 3D merges them); a via whose span is outside the stack drills through all of it.
    @Test func drillFilesMergeCoincidentHolesAndDrillUnknownViaSpansThroughTheStack() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 0)) }
        let shape = PadShape(shape: 1, sizeX: 300_000, sizeY: 300_000)
        for _ in 0..<2 {
            _ = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "1", x: 1_000_000, y: 1_000_000, top: shape, middle: shape, bottom: shape, holeSize: 100_000, rotation: 0, plated: true, stackMode: 0))
        }
        _ = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F)), x: 500_000, y: 500_000, diameter: 50_000, holeSize: 20_000, startLayer: PcbLayer(0x01000009), endLayer: bottom))
        let result = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
        #expect(result.drills.reduce(0) { $0 + $1.hits } == 2)
        #expect(result.files.filter { $0.name.hasSuffix(".drl") }.map(\.name) == ["Board-PTH-L1-L2.drl"])
        #expect(!result.warnings.contains { $0.hasPrefix("Holes not drilled") })
    }

    /// Round holes with different rotations or stored slot lengths, and a pad plus a via at one spot, drill once.
    @Test func drillDedupeUsesEffectiveGeometry() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 0)) }
        let shape = PadShape(shape: 1, sizeX: 300_000, sizeY: 300_000)
        for rotation in [0.0, 45] {
            _ = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "1", x: 1_000_000, y: 1_000_000, top: shape, middle: shape, bottom: shape, holeSize: 100_000, rotation: rotation, plated: true, stackMode: 0))
        }
        _ = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F)), x: 1_000_000, y: 1_000_000, diameter: 150_000, holeSize: 100_000, startLayer: top, endLayer: bottom))
        let result = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
        #expect(result.drills.reduce(0) { $0 + $1.hits } == 1)
    }

    /// B65 (TI, Altium 26.1.1): holed free pads on mechanical layers are flashed on their mechanical film, not drilled;
    /// a removed land saved for a copper slot does not drop them.
    @Test func holedMechanicalPadsAreFlashedButNotDrilled() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), mid = PcbLayer(0x01000003), bottom = PcbLayer(0x0100FFFF), mechanical = PcbLayer(0x01020003)
        for (i, layer) in [top, mid, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i, planePullback: 0)) }
        // TI's mechanical-3 pads save a removed land for Mid-Layer 2, the copper slot that mechanical 3's low word would index.
        board.padStacks = [.init(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 0, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [],
                                 roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [false, false, true], entries: [])]
        let shape = PadShape(shape: 1, sizeX: 260_004, sizeY: 260_004)
        _ = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "1", x: 500_000, y: 500_000, top: shape, middle: shape, bottom: shape, holeSize: 100_000, rotation: 0, plated: true, stackMode: 0))
        _ = board.pads.append(.init(header: .init(layer: mechanical), designator: "1", x: 1_000_000, y: 1_000_000, top: shape, middle: shape, bottom: shape, holeSize: 260_004, rotation: 0, plated: true, stackMode: 0, stack: 0))
        let result = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
        #expect(result.drills == [.init(file: "Board-PTH-L1-L3.drl", diameterMM: 0.254, hits: 1)])
        let film = String(decoding: try #require(result.files.first { $0.name == "Board-Mechanical3.gbr" }).data, as: UTF8.self)
        #expect(film.contains("X2540000Y2540000D03*"))
        // A holed pad on a single copper layer is drilled like a Multi-Layer one, through the stack, plated by its flag (3D alike).
        _ = board.pads.append(.init(header: .init(layer: top), designator: "2", x: 1_500_000, y: 500_000, top: shape, middle: shape, bottom: shape, holeSize: 100_000, rotation: 0, plated: true, stackMode: 0))
        _ = board.pads.append(.init(header: .init(layer: bottom), designator: "3", x: 2_000_000, y: 500_000, top: shape, middle: shape, bottom: shape, holeSize: 100_000, rotation: 0, plated: false, stackMode: 0))
        let single = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
        #expect(single.drills == [.init(file: "Board-PTH-L1-L3.drl", diameterMM: 0.254, hits: 2), .init(file: "Board-NPTH-L1-L3.drl", diameterMM: 0.254, hits: 1)])
        #expect(single.warnings.allSatisfy { !$0.contains("unevidenced") })
    }

    /// R1: a hole NC drill cannot express is drawn but not drilled, with a warning; a via outside the copper stack is left out of
    /// the scene but drilled through the stack; a per-layer via exports the scalar land the viewer draws, with the viewer's approximation issue.
    @Test func undrillableHolesAndPerLayerViasExportWithWarnings() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), bottom = PcbLayer(0x0100FFFF)
        for (i, layer) in [top, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i)) }
        board.padStacks = [.init(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 1, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [],
                                 roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [], entries: [])]
        let shape = PadShape(shape: 1, sizeX: 260_004, sizeY: 260_004)
        _ = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "1", x: 500_000, y: 500_000, top: shape, middle: shape, bottom: shape, holeSize: 100_000, rotation: 0, plated: true, stackMode: 0, stack: 0))
        _ = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F)), x: 1_000_000, y: 1_000_000, diameter: 200_000, holeSize: 100_000, startLayer: top, endLayer: PcbLayer(0x01000005)))
        _ = board.vias.append(.init(header: .init(layer: PcbLayer(0x0103000F)), x: 1_500_000, y: 1_000_000, diameter: 200_000, holeSize: 100_000, startLayer: top, endLayer: bottom,
                                    nativeStackMode: 2, layerDiameters: Array(repeating: 300_000, count: 32)))
        let result = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
        #expect(result.warnings.contains("Holes not drilled (square or invalid hole shape): Pad(0)"))
        #expect(result.warnings.contains("Via span absent from decoded stack"))
        #expect(result.warnings.contains { $0.contains("uniform diameter") })
        // The via outside the stack drills through the whole stack, as the 3D view draws it.
        #expect(result.drills == [.init(file: "Board-PTH-L1-L2.drl", diameterMM: 0.254, hits: 2)])
        let copper = String(decoding: try #require(result.files.first { $0.name == "Board-L1.gbr" }).data, as: UTF8.self)
        #expect(copper.contains("X3810000Y2540000D03*") && copper.contains("X1270000Y1270000D03*"))
    }

    @Test func inactiveCopperPadKeepsItsStackSlot() throws {
        var board = Board()
        let top = PcbLayer(0x01000001), bottom = PcbLayer(0x0100FFFF), inner = PcbLayer(0x01000003)
        for (i, layer) in [top, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i)", stackPosition: i)) }
        #expect(!board.copperLayers.contains(inner))
        board.padStacks = [.init(innerSizeX: [100_000, 200_000], innerSizeY: [110_000, 220_000], innerShape: [1, 2],
                                 holeShape: 0, slotLength: 0, slotRotation: 0, offsetX: [0, 0, 30_000], offsetY: [0, 0, 40_000],
                                 roundedRectangle: true, alternativeShape: [1, 1, 9], cornerRadius: [0, 0, 50], removed: [false, false, false], entries: [])]
        let shape = PadShape(shape: 1, sizeX: 500_000, sizeY: 500_000)
        _ = board.pads.append(.init(header: .init(layer: inner), designator: "", x: 1_000_000, y: 1_000_000,
                                   top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 2, stack: 0))
        let object = try #require(PCBScene(board).objects.first { $0.identity.kind == .pads })
        #expect(object.layer == inner)
        guard case let .pad(center, size, rotation, resolvedShape, radius) = object.geometry else { Issue.record("Expected pad geometry"); return }
        #expect(center == .init(x: 1_030_000, y: 1_040_000) && size == .init(x: 200_000, y: 220_000))
        #expect(rotation == 0 && resolvedShape == 9 && radius == 50_000)
        board.padStacks[0].removed[2] = true
        #expect(!PCBScene(board).objects.contains { $0.identity.kind == .pads })
    }

    @Test func textExportsMirroredRotatedRendererOutlinesWithGlyphCounters() throws {
        let text = SceneText(anchor: .init(x: 100_000, y: 100_000), height: 100_000, strokeWidth: 10_000,
                             rotation: 90, mirrored: true, kind: 0, font: "", text: "O")
        var writer = GerberWriter(function: "Legend,Bot", origin: .init(x: 0, y: 0))
        try writer.draw(.text(text), function: "Material")
        let paths = try regionPaths(String(decoding: writer.data, as: UTF8.self))
        let expected = CGMutablePath()
        for ring in text.outlinePolygons(flatness: 2000).flatMap({ $0 }) {
            expected.addLines(between: ring.map { .init(x: $0.x*0.00000254, y: $0.y*0.00000254) }); expected.closeSubpath()
        }
        #expect(!paths.isEmpty)
        for x in stride(from: 0.01, through: 0.5, by: 0.023) { for y in stride(from: 0.01, through: 0.5, by: 0.019) {
            let p = CGPoint(x: x, y: y)
            #expect(paths.contains { $0.contains(p) } == expected.contains(p, using: .evenOdd))
        } }
    }

    /// An installed TrueType face draws without a warning; only a missing font warns (substitution).
    @Test func installedTrueTypeTextHasNoWarningAndAMissingFontSubstitutes() throws {
        var board = Board()
        let overlay = PcbLayer(0x01030006)
        for slot in 0..<9 {
            _ = board.texts.append(PcbText(header: .init(layer: overlay, flags: slot == 8 ? 0x0200 : 0),
                                           x: Int64(slot) * 200_000, y: 200_000, height: 100_000, strokeWidth: 10_000,
                                           rotation: 0, mirrored: false, kind: slot == 0 ? 0 : 1,
                                           font: slot == 1 ? "NoSuchFontSwiftium" : (slot == 2 ? "" : "Arial"), text: "A"))
        }
        let result = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
        #expect(result.warnings == ["Font substitution: PcbText(0) uses unknown stroke font ID unspecified; drawn with Default",
                                    "Font substitution: PcbText(1) uses font NoSuchFontSwiftium, which is not installed"])
    }

    @Test func framedTextLinesExportInsideTheirJustifiedRotatedFrame() throws {
        let overlay = PcbLayer(0x01030006), mm = 0.00000254
        // (rotation, justification, the frame's world rectangle in ticks)
        for (rotation, justification, box) in [(0.0, UInt8(6), CGRect(x: 200_000, y: 200_000, width: 1_000_000, height: 400_000)),
                                                (90.0, UInt8(3), CGRect(x: -200_000, y: 200_000, width: 400_000, height: 1_000_000))] {
            var board = Board()
            _ = board.layers.append(.init(layer: PcbLayer(0x01000001), name: "Top", stackPosition: 0))
            _ = board.layers.append(.init(layer: PcbLayer(0x0100FFFF), name: "Bottom", stackPosition: 1))
            _ = board.texts.append(PcbText(header: .init(layer: overlay), x: 200_000, y: 200_000, height: 100_000, strokeWidth: 10_000, rotation: rotation,
                                           mirrored: false, kind: 1, font: "Arial", text: rotation == 0 ? "AB\r\nC" : "AB", frame: .init(width: 1_000_000, height: 400_000, justification: justification)))
            let result = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
            #expect(result.warnings.isEmpty)
            let legend = String(decoding: try #require(result.files.first { $0.name == "Board-TopLegend.gbr" }).data, as: UTF8.self)
            let ink = try regionPaths(legend).reduce(CGRect.null) { $0.union($1.boundingBox) }
            let frame = CGRect(x: box.minX*mm, y: box.minY*mm, width: box.width*mm, height: box.height*mm)
            #expect(frame.insetBy(dx: -0.001, dy: -0.001).contains(ink), "ink \(ink) outside frame \(frame)")
            // Use evidenced placements: centre-bottom multiline at 0 degrees, left-bottom single line at 90 degrees.
            if rotation == 0 {
                #expect(abs(ink.midX - frame.midX) < 0.005 && ink.minY < frame.minY + 0.1 && ink.height > 0.3, "\(ink)")
            } else {
                #expect(ink.maxX > frame.maxX - 0.1 && ink.minY < frame.minY + 0.05, "\(ink)")
            }
        }
        var board = Board()
        _ = board.texts.append(PcbText(header: .init(layer: overlay), x: 0, y: 0, height: 100_000, strokeWidth: 10_000, rotation: 0,
                                       mirrored: false, kind: 1, font: "Arial", text: "Too long for this frame", frame: .init(width: 100_000, height: 400_000, justification: 3)))
        // An overflowing frame exports what the viewer draws, without a warning.
        let overflow = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
        #expect(try !regionPaths(String(decoding: #require(overflow.files.first { $0.name == "Board-TopLegend.gbr" }).data, as: UTF8.self)).isEmpty)
        #expect(!PCBScene(board).issues.contains { $0.message.contains("framed text") })
    }

    /// Native Altium 26.1.1: FURU 10 wraps at the space; FAZURE 7 stacks ink boxes; FLIME 980 wraps seven stroke rows.
    @Test func framedTextWrapsWordsAndStacksInkWithoutScalingOrTrailingBlankRows() throws {
        let mm = 0.00000254, overlay = PcbLayer(0x01030006)
        func ticks(_ mm: Double) -> Int64 { Int64((mm / 0.00000254).rounded()) }
        for (string, height, width, frameHeight, expected) in [
            ("CPCIS CLK\r\n", 1.778, 4.70198196, 2.58475226, ["CPCIS", "CLK"]),
            ("3V3\r\nRTC", 1.0, 1.73170088, 1.443609, ["3V3", "RTC"]),
            ("STM32 - \r\nLEDs", 1.25000004, 7.2279383, 1.80356256, ["STM32 -", "LEDs"]),
            ("11V\r\n", 1.10000034, 2.0784312, 0.726948, ["11V"]),
            ("STATUS\r\n", 1.10000034, 3.7889688, 0.72927464, ["STATUS"]),
            ("Rae (Little robot) \r\n", 2.0, 14.66305932, 1.68130728, ["Rae (Little robot)"])
        ] {
            var board = Board()
            // Exercise export at FAZURE's board-scale coordinates, not only close to zero.
            let x = ticks(281.73414824), y = ticks(281.30000128)
            var text = PcbText(header: .init(layer: overlay), x: x, y: y, height: ticks(height), strokeWidth: 100_000,
                               rotation: 0, mirrored: false, kind: 1, font: "Arial", text: string,
                               frame: .init(width: ticks(width), height: ticks(frameHeight), justification: 6))
            text.bold = string.hasPrefix("Rae")
            _ = board.texts.append(text)
            let scene = PCBScene(board)
            let lines = scene.objects.compactMap { if case let .text(t) = $0.geometry { return t }; return nil }
            #expect(lines.map(\.text) == expected)
            #expect(lines.allSatisfy { $0.height == Double(text.height) && $0.clipBounds == nil })
            let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
            let film = String(decoding: try #require(output.files.first { $0.name == "Board-TopLegend.gbr" }).data, as: UTF8.self)
            let ink = try regionPaths(film).reduce(CGRect.null) { $0.union($1.boundingBox) }
            #expect(abs(ink.minY - Double(y) * mm) < 0.005)
            #expect(ink.maxY <= Double(y) * mm + frameHeight + 0.005)
            if expected.count == 2 { #expect(ink.height > frameHeight - 0.005) }
            // Native widths 1.6322 / 3.7773 mm follow unkerned advances, not Core Text's 1.5639 / 3.6423 mm.
            if string.hasPrefix("11V") { #expect(ink.width > 1.63 && ink.width < 1.65) }
            if string.hasPrefix("STATUS") { #expect(ink.width > 3.77 && ink.width < 3.80) }
        }
        let stroke = SceneText(anchor: .init(x: 0, y: 0), height: 0.5499989 / mm, strokeWidth: 0.1499997 / mm,
                               rotation: 0, mirrored: false, kind: 0, font: "", text: "ASSEMBLY NOTE:\r\nLEDS1 and LEDS2 - for both parts mount throughole LEDs (LED1, LED2, LED7, LED8) in plastic LED holder (LEDS1 and LEDS2). Two LEDs in one holder")
        let wrapped = stroke.framedLines(width: 15.2750012 / mm, height: 7.33503994 / mm, justification: 3, strokeFont: 1)
        #expect(wrapped.exact)
        #expect(wrapped.texts.map(\.text) == ["ASSEMBLY NOTE:", "LEDS1 and LEDS2 - for both", "parts mount throughole LEDs",
                                               "(LED1, LED2, LED7, LED8) in", "plastic LED holder (LEDS1", "and LEDS2). Two LEDs in one", "holder"])
        // Native centreline baselines relative to the frame, measured from the 0.15 mm Gerber aperture paths.
        for (line, nativeY) in zip(wrapped.texts, [6.63521, 5.61541, 4.59561, 3.39261, 2.37281, 1.16971, 0.15001]) {
            #expect(abs(line.anchor.y * mm - nativeY) < 0.003)
            #expect(abs(line.anchor.x * mm - 0.1499997) < 0.001)
        }
        var note = stroke
        note.text = "ASSEMBLY NOTE:\r\nJ15 mechanical mechanical holes must be soldered for mechanical durability."
        let other = note.framedLines(width: 17.02500024 / mm, height: 7.15000094 / mm, justification: 3, strokeFont: 1)
        #expect(other.exact)
        #expect(other.texts.map(\.text) == ["ASSEMBLY NOTE:", "J15 mechanical mechanical holes", "must be soldered for", "mechanical durability."])
        // FLIME 1587 already fits the substitute: unmeasured native I metrics must not introduce a new refusal.
        var fitting = stroke; fitting.text = "INT"; fitting.height = 0.75000104 / mm; fitting.strokeWidth = 0.1999996 / mm
        #expect(fitting.framedLines(width: 2.27439728 / mm, height: 1.20000014 / mm, justification: 5).exact)
        var unmeasured = stroke; unmeasured.text = "Q"; unmeasured.height = 100_000; unmeasured.strokeWidth = 0
        #expect(!unmeasured.framedLines(width: 60_000, height: 200_000, justification: 3).exact)
        #expect(!stroke.framedLines(width: 15.2750012 / mm, height: 7.33503994 / mm, justification: 0).exact)
        #expect(!stroke.framedLines(width: 15.2750012 / mm, height: 0.1 / mm, justification: 3).exact)
    }

    /// Frame layouts outside the measured frames draw and export like the others, without a warning.
    @Test func framedTextOutsideTheNativeEvidenceExportsWhatTheViewerDraws() throws {
        let overlay = PcbLayer(0x01030006)
        let base = PcbText(header: .init(layer: overlay), x: 0, y: 0, height: 100_000, strokeWidth: 0, rotation: 0,
                           mirrored: false, kind: 1, font: "Arial", text: "A\r\nB",
                           frame: .init(width: 1_000_000, height: 1_000_000, justification: 3))
        var cases: [(PcbText, String)] = []
        var text = base; text.font = "Courier"; cases.append((text, "unqualified TrueType face Courier"))
        text = base; text.italic = true; cases.append((text, "italic=true"))
        text = base; text.text = "A\r\n\r\nB"; cases.append((text, "interior blank rows"))
        text = base; text.text = "A\r\n \r\nB"; cases.append((text, "interior blank rows"))
        text = base; text.text = "A\tB"; cases.append((text, "contains tabs"))
        for separator in ["\u{0085}", "\u{2028}", "\u{2029}"] {
            text = base; text.text = "A" + separator + "B"
            cases.append((text, "line separator other than CR/LF"))
        }
        text = base; text.rotation = 45; cases.append((text, "unqualified TrueType rotation/mirror/justification"))
        text = base; text.rotation = 90; cases.append((text, "unqualified TrueType rotation/mirror/justification"))
        text = base; text.mirrored = true; cases.append((text, "unqualified TrueType rotation/mirror/justification"))
        for justification: UInt8 in [1, 4, 7, 8, 9] {
            text = base; text.frame?.justification = justification
            cases.append((text, "unqualified TrueType rotation/mirror/justification"))
        }
        for font: UInt16? in [nil, 0, 2, 3, 257] {
            text = base; text.kind = 0; text.strokeFont = font; text.text = "AB AB AB"; text.frame?.width = 250_000
            cases.append((text, "unqualified stroke font ID \(font.map(String.init) ?? "unspecified")"))
        }
        for (rotation, mirrored, justification) in [(90.0, false, UInt8(3)), (0, true, 3), (0, false, 6)] {
            text = base; text.kind = 0; text.strokeFont = 1; text.text = "AB AB AB"; text.frame?.width = 250_000
            text.rotation = rotation; text.mirrored = mirrored; text.frame?.justification = justification
            cases.append((text, "unqualified stroke overflow rotation/mirror/justification"))
        }
        for (text, reason) in cases {
            var board = Board(); _ = board.texts.append(text)
            #expect(!PCBScene(board).issues.contains { $0.message.contains("framed text") }, "\(reason)")
            let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
            let legend = String(decoding: try #require(output.files.first { $0.name == "Board-TopLegend.gbr" }).data, as: UTF8.self)
            // Zero-width stroke cases draw nothing (a zero-width line), TrueType cases draw their outlines.
            #expect(text.kind == 0 || legend.contains("G36*"), "\(reason)")
        }
        // Overflow accepts the measured Default selection; the unused TrueType name does not select the stroke font.
        text = base; text.kind = 0; text.strokeFont = 1; text.font = "Arial Black"; text.text = "AB AB AB"; text.frame?.width = 250_000
        var board = Board(); _ = board.texts.append(text)
        _ = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
        for (rotation, mirrored, justification) in [(0.0, false, 2), (360, false, 3), (0, false, 5), (0, false, 6), (90, false, 3), (360, true, 3)] {
            var line = SceneText(anchor: .init(x: 0, y: 0), height: 100_000, strokeWidth: 0, rotation: rotation,
                                 mirrored: mirrored, kind: 1, font: "Arial", text: "A\r\n", cellHeight: true)
            #expect(line.framedLines(width: 1_000_000, height: 1_000_000, justification: justification).exact)
            line.font = "Arial Bold"
            #expect(line.framedLines(width: 1_000_000, height: 1_000_000, justification: justification).exact)
        }
    }

    @Test func unresolvedProjectTextPlotsLiteralTwoRowFramesIncludingNativeMirror() throws {
        let date = Date(timeIntervalSince1970: 0)
        let source = ".project_title  .revision"
        // Native FOAK 611/1470; bounds in board mm after native drill-to-film alignment.
        for (mirrored, x, y, native) in [
            (false, Int64(46_119_611), Int64(93_449_846), [CGRect(x:119.6370758,y:238.540809,width:7.8279,height:1.2447), CGRect(x:120.8854758,y:237.371409,width:5.3311,height:0.9772)]),
            (true, 54_137_102, 89_315_988, [CGRect(x:127.1869758,y:228.040809,width:7.8280,height:1.2447), CGRect(x:128.4354758,y:226.871409,width:5.3311,height:0.9772)])
        ] {
            var board = Board()
            _ = board.texts.append(.init(header: .init(layer: PcbLayer(mirrored ? 0x01030007 : 0x01030006)),
                x:x, y:y, height:590_551, strokeWidth:100_000, rotation:360, mirrored:mirrored,
                kind:1, font:"Arial", text:source, frame:.init(width:5_045_050,height:957_334,justification:5), bold:true))
            for parameters in [[:], ["Unrelated":"supplied project"], ["revision":"R1"]] {
                let context = PCBTextContext(parameters:parameters), scene = PCBScene(board, text:context)
                let lines = scene.objects.compactMap { if case let .text(t) = $0.geometry { return t }; return nil }
                // Preserve the complete unresolved source, including its two spaces and second dot.
                #expect(lines.map(\.text) == [".project_title", ".revision"])
                #expect(!scene.issues.contains { $0.message.contains("framed text") })
                let output = try PCBFabrication(board:board, outline:Self.outline, origin:.init(x:0,y:0), name:"Literal", creationDate:date, text:context)
                #expect(output.warnings.contains { $0.hasPrefix("Special string unresolved: PcbText(0)") && $0.contains(source) })
                let literal = try PCBFabrication(board:board, outline:Self.outline, origin:.init(x:0,y:0), name:"Literal", creationDate:date,
                    text:.init(resolveSpecialStrings:false))
                #expect(output.files.map(\.data) == literal.files.map(\.data))
                for (line, expected) in zip(lines,native) {
                    var writer = GerberWriter(function:"Legend,Top", origin:.init(x:0,y:0))
                    try writer.draw(.text(line), function:"Material")
                    let ink = try regionPaths(String(decoding:writer.data,as:UTF8.self)).reduce(CGRect.null) { $0.union($1.boundingBox) }
                    // Installed macOS Arial is an accepted substitution; native ink and row placement stay within 20 um.
                    for delta in [ink.minX-expected.minX,ink.minY-expected.minY,ink.maxX-expected.maxX,ink.maxY-expected.maxY] {
                        #expect(abs(delta) < 0.02, "\(ink) vs native \(expected)")
                    }
                }
            }
        }
        var line = SceneText(anchor:.init(x:0,y:0),height:590_551,strokeWidth:0,rotation:0,mirrored:true,kind:1,font:"Arial",text:source,bold:true,cellHeight:true)
        func exact(_ line: SceneText, _ justification: Int = 5) -> Bool {
            line.framedLines(width:5_045_050,height:957_334,justification:justification).exact
        }
        #expect(exact(line))
        #expect(!exact(line,3))
        line.bold = false; #expect(!exact(line))
        line.bold = true; line.rotation = 90; #expect(!exact(line))
        line.rotation = 0; line.text = "A\r\nB\r\nC"
        #expect(!line.framedLines(width:5_045_050,height:3_000_000,justification:5).exact)
    }

    @Test func projectBoardNameParameterResolvesThroughFabricationWithoutBoardContext() throws {
        let date = Date(timeIntervalSince1970: 0)
        for (parameter, boardName, expected) in [("Revision A", nil, "Revision A"),
                                                  ("Revision A", "Actual board", "Actual board"),
                                                  ("", nil, "")] as [(String, String?, String)] {
            var board = Board()
            let id = board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006)), x: 0, y: 0,
                height: 100_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: ".Board_Name"))
            let context = PCBTextContext(parameters: ["BOARD_NAME": parameter], boardName: boardName, now: date)
            #expect(context.resolver.resolve(board.texts[id]!, in: board, boardName: boardName, requireKnownParameters: true) == expected)
            let scene = PCBScene(board, text: context)
            #expect(expected.isEmpty ? !scene.objects.contains { $0.identity.pcb?.kind == .texts } : plotsText(scene, board, expected))
            #expect(!scene.issues.contains { $0.message.hasPrefix("Special string unresolved:") })
            let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0),
                name: "Board", creationDate: date, text: context)
            #expect(!output.warnings.contains { $0.hasPrefix("Special string unresolved:") })
            var literal = board.texts[id]!
            literal.text = expected
            try board.texts.update(id, to: literal)
            let resolved = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0),
                name: "Board", creationDate: date, text: .init(now: date, resolveSpecialStrings: false))
            #expect(output.files.map(\.data) == resolved.files.map(\.data))
        }
    }

    @Test func mixedPCBTextLinesResolveIndependentlyInViewerAndFabrication() throws {
        let date = Date(timeIntervalSince1970: 0)
        for newline in ["\n", "\r", "\r\n"] {
            var board = Board()
            let layer = PcbLayer(0x01030006)
            let owner = board.components.append(.init(layer: layer, x: 0, y: 0, rotation: 0, designator: "R1", pattern: "R"))
            let source = [".Designator", ".Missing", ".Revision"].joined(separator: newline)
            let expected = "R1\n.Missing\nA"
            let id = board.texts.append(.init(header: .init(layer: layer, component: owner), x: 0, y: 0,
                height: 100_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: source))
            let context = PCBTextContext(parameters: ["Revision": "A"], now: date)
            let resolved = context.resolver.resolveLines(board.texts[id]!, in: board)
            #expect(resolved.text == expected && resolved.unresolved == [".Missing"])
            for artwork in [false, true] {
                let scene = PCBScene(board, artwork: artwork, text: context)
                #expect(plotsText(scene, board, expected))
                let issues = scene.issues.filter { $0.message.hasPrefix("Special string unresolved:") }
                #expect(issues.count == 1 && issues.first?.object?.pcb == PrimitiveRef(.texts, 0))
                #expect(issues.first?.message.contains(".Missing") == true)
            }
            let actual = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: date, text: context)
            #expect(actual.warnings.contains { $0.hasPrefix("Special string unresolved: PcbText(0)") && $0.contains(".Missing") })
            var literal = board.texts[id]!; literal.text = expected; try board.texts.update(id, to: literal)
            let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: date,
                text: .init(now: date, resolveSpecialStrings: false))
            #expect(actual.files.map(\.data) == output.files.map(\.data))
        }
    }

    /// DF-184: a malformed expression or cycle plots its source line with a warning, like a missing parameter.
    @Test func missingPCBParametersAndInvalidExpressionsPlotTheSourceLineWithAWarning() throws {
        for source in [".Project_Title", "=Project_Title+Revision", "Title\r\n.Project_Title", ".Alias", ".Loop", ".Revision\n.Loop", "=Project_Title+", "=Project_Title+'unterminated"] {
            var board = Board()
            _ = board.texts.append(.init(header:.init(layer:PcbLayer(0x01030006)),x:0,y:0,height:100_000,strokeWidth:10_000,
                rotation:0,mirrored:false,kind:0,font:"",text:source))
            let context = PCBTextContext(parameters:["Revision":"R1","Alias":".Project_Title","Loop":".Loop"])
            let invalid = source.hasSuffix(".Loop") || source.hasSuffix("+") || source.contains("unterminated")
            let output = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Literal",text:context)
            let unresolved = source.components(separatedBy: .newlines).last!
            let reason = invalid ? "malformed expression or cycle" : "missing parameter"
            #expect(output.warnings.contains { $0.hasPrefix("Special string unresolved: PcbText(0): \(reason)") && $0.contains(unresolved) })
            #expect(output.files.contains { $0.function == "Legend,Top" && String(decoding: $0.data, as: UTF8.self).contains("D01*") })
            #expect(plotsText(PCBScene(board,text:context), board, source == ".Revision\n.Loop" ? "R1\n.Loop" : source.replacingOccurrences(of: "\r\n", with: "\n")))
        }
    }

    @Test func fittingStrokeFramesDropTrailingCRLFBeforePlacement() {
        for justification in [2, 3, 5, 6, 8, 9] {
            for font: UInt16 in [1, 2, 3] {
                let base = SceneText(anchor: .init(x: 0, y: 0), height: 100_000, strokeWidth: 10_000, rotation: 0,
                                     mirrored: false, kind: 0, font: "", text: "A")
                let expected = base.framedLines(width: 1_000_000, height: 1_000_000, justification: justification, strokeFont: font)
                for suffix in ["\r", "\n", "\r\n", "\r\n\r\n"] {
                    var text = base; text.text += suffix
                    let actual = text.framedLines(width: 1_000_000, height: 1_000_000, justification: justification, strokeFont: font)
                    #expect(actual.exact && actual.texts == expected.texts)
                }
            }
        }
    }

    /// inverted text plots its rectangle (the frame, else (x - margin, y - margin) by the saved
    /// size), then clear glyphs/dark counters; a frame insets a single TrueType line's ink by the border margin.
    @Test func invertedAndMarginFramedTextPlotTheirRectangleAndInset() throws {
        let overlay = PcbLayer(0x01030006), mm = 0.00000254
        func legend(_ text: PcbText) throws -> String {
            var board = Board()
            _ = board.layers.append(.init(layer: PcbLayer(0x01000001), name: "Top", stackPosition: 0))
            _ = board.layers.append(.init(layer: PcbLayer(0x0100FFFF), name: "Bottom", stackPosition: 1))
            _ = board.texts.append(text)
            let result = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
            return String(decoding: try #require(result.files.first { $0.name == "Board-TopLegend.gbr" }).data, as: UTF8.self)
        }
        func text(_ s: String, x: Int64, frame: PcbText.Frame?, inverted: PcbText.Inversion?) -> PcbText {
            PcbText(header: .init(layer: overlay), x: x, y: x, height: 200_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 1,
                    font: "Arial", text: s, frame: frame, inverted: inverted)
        }
        // (text, the rectangle in ticks)
        for (t, box) in [(text("8", x: 200_000, frame: .init(width: 300_000, height: 260_000, justification: 5, margin: 20_000),
                               inverted: .init(margin: 20_000, width: 300_000, height: 260_000)), CGRect(x: 200_000, y: 200_000, width: 300_000, height: 260_000)),
                         (text("E", x: 1_200_000, frame: nil, inverted: .init(margin: 20_000, width: 200_000, height: 200_000)),
                          CGRect(x: 1_180_000, y: 1_180_000, width: 200_000, height: 200_000))] {
            let gerber = try legend(t)
            #expect(gerber.contains("%LPC*%") && gerber.contains("FilePolarity,Positive"))
            let paths = try regionPaths(gerber), rect = CGRect(x: box.minX*mm, y: box.minY*mm, width: box.width*mm, height: box.height*mm)
            let ink = paths.reduce(CGRect.null) { $0.union($1.boundingBox) }
            #expect(abs(ink.minX - rect.minX) < 1e-5 && abs(ink.maxX - rect.maxX) < 1e-5 && abs(ink.minY - rect.minY) < 1e-5 && abs(ink.maxY - rect.maxY) < 1e-5, "\(ink) vs \(rect)")
            // The glyph is knocked out: part of the rectangle, never all of it, stays clear.
            var covered = 0, total = 0
            for i in 0..<40 { for j in 0..<40 {
                let p = CGPoint(x: rect.minX + rect.width * (Double(i) + 0.5) / 40, y: rect.minY + rect.height * (Double(j) + 0.5) / 40)
                total += 1; if try regionInkContains(p,in:gerber) { covered += 1 }
            } }
            #expect(covered < total * 95 / 100 && covered > total / 2, "\(covered)/\(total)")
        }
        // Without a saved rectangle (@123 = 0) the rectangle is the ink box plus the margin: E's ink starts at the anchor, on the baseline.
        let auto = try regionPaths(legend(text("E", x: 1_200_000, frame: nil, inverted: .init(margin: 20_000, width: 1, height: 1, fixed: false))))
            .reduce(CGRect.null) { $0.union($1.boundingBox) }
        #expect(abs(auto.minX - 1_180_000*mm) < 1e-5 && abs(auto.minY - 1_180_000*mm) < 1e-5 && auto.width > 0.1 && auto.height > 0.1, "\(auto)")
        // A saved rectangle drops with ink below the baseline (STAT's S), keeping its saved height.
        let s = try regionPaths(legend(text("S", x: 1_200_000, frame: nil, inverted: .init(margin: 20_000, width: 200_000, height: 200_000))))
            .reduce(CGRect.null) { $0.union($1.boundingBox) }
        #expect(s.minY < 1_180_000*mm - 0.0001 && abs(s.height - 200_000*mm) < 1e-5, "\(s)")
        // Native FCW308 qualifies only a track meeting the rectangle edge, away from glyphs.
        // An embedded font Core Text lacks still refuses; an uninstalled font is substituted with a warning.
        var board = Board()
        _ = board.texts.append(text("8", x: 200_000, frame: nil, inverted: .init(margin: 20_000, width: 300_000, height: 260_000)))
        _ = board.tracks.append(.init(header: .init(layer: overlay), startX: 0, startY: 440_000, endX: 1_000_000, endY: 440_000, width: 10_000))
        let result = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Board")
        let film = String(decoding:try #require(result.files.first { $0.name == "Board-TopLegend.gbr" }).data,as:UTF8.self)
        #expect(film.contains("%LPC*%"))
        #expect(try #require(film.range(of:"%LPC*%")).lowerBound < #require(film.range(of:"D10*\nG01*\n")).lowerBound)
        board = Board()
        _ = board.texts.append(text("8", x: 200_000, frame: nil, inverted: .init(margin: 20_000, width: 300_000, height: 260_000)))
        var adjacent = text("E", x: 400_000, frame: nil, inverted: .init(margin: 20_000, width: 300_000, height: 260_000))
        adjacent.y = 200_000
        _ = board.texts.append(adjacent)
        let overlapping = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Board")
        #expect(String(decoding:try #require(overlapping.files.first { $0.name == "Board-TopLegend.gbr" }).data,as:UTF8.self).contains("%LPC*%"))
        board = Board()
        var missing = text("8", x: 200_000, frame: nil, inverted: nil); missing.font = "NoSuchFontSwiftium"
        _ = board.texts.append(missing)
        #expect(PCBScene(board).issues.contains { $0.message == "Font substitution: PcbText(0) uses font NoSuchFontSwiftium, which is not installed" })
        #expect(try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board").warnings.contains { $0.hasPrefix("Font substitution: PcbText(0)") })
        board.embeddedFonts = [.init(face: "NoSuchFontSwiftium", family: "NoSuchFontSwiftium", style: "Regular", bold: false, italic: false, data: Data())]
        let undecodable = "Font substitution: PcbText(0) embedded font NoSuchFontSwiftium data cannot be decoded; using installed/fallback"
        #expect(PCBScene(board).issues.contains { $0.message == undecodable })
        #expect(try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board").warnings.contains(undecodable))
        // A non-inverted frame places its left-bottom line's ink at the frame corner plus the margin.
        let ink = try regionPaths(legend(text("8", x: 200_000, frame: .init(width: 600_000, height: 300_000, justification: 3, margin: 20_000), inverted: nil)))
            .reduce(CGRect.null) { $0.union($1.boundingBox) }
        #expect(abs(ink.minX - 220_000*mm) < 0.002 && abs(ink.minY - 220_000*mm) < 0.002, "\(ink)")
    }

    @Test func knockoutRetainsClearInkWhenTheRectangleHasNoDarkRemainder() throws {
        var board = Board()
        _ = board.texts.append(.init(header:.init(layer:PcbLayer(0x01030006)),x:0,y:0,height:200_000,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"E",
            inverted:.init(margin:0,width:1,height:1)))
        let scene = PCBScene(board)
        #expect(scene.objects.isEmpty && scene.textKnockouts.count == 1)
        #expect(scene.issues.isEmpty || !scene.issues.contains { $0.object?.pcb?.kind == .texts })
        let output = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Board")
        #expect(String(decoding:try #require(output.files.first { $0.name == "Board-TopLegend.gbr" }).data,as:UTF8.self).contains("%LPC*%"))
    }

    /// Overflowing glyphs, other layers and overlapping artwork export what the scene draws, without a warning.
    @Test func invertedTextOverflowLayersAndOverlapsExportWithoutWarning() throws {
        let legend = PcbLayer(0x01030006)
        func board(_ layer:PcbLayer = PcbLayer(0x01030006)) -> Board {
            var board = Board()
            _ = board.texts.append(.init(header:.init(layer:layer),x:200_000,y:200_000,height:200_000,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"O",
                inverted:.init(margin:20_000,width:300_000,height:260_000)))
            return board
        }
        func refuses(_ board:Board,_ reason:String) throws {
            let output = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Board")
            #expect(output.warnings.isEmpty, "\(reason)")
            #expect(!PCBScene(board).textKnockouts.isEmpty, "\(reason)")
            #expect(output.files.contains { String(decoding:$0.data,as:UTF8.self).contains("%LPC*%") }, "\(reason)")
        }
        var overflow = board()
        let id = try #require(Array(overflow.texts.ids).first)
        let inverted = try #require(overflow.texts[id])
        var small = inverted; small.inverted = .init(margin:0,width:1,height:1)
        try overflow.texts.update(id,to:small)
        try refuses(overflow,"inverted glyph exceeds its rectangle")
        for layer in [PcbLayer(0x01000001),PcbLayer(0x01030008),PcbLayer(0x0103000A),PcbLayer(0x01020001)] {
            try refuses(board(layer),"unqualified fabrication polarity")
        }
        var crossing = board()
        _ = crossing.tracks.append(.init(header:.init(layer:legend),startX:0,startY:250_000,endX:1_000_000,endY:250_000,width:10_000))
        try refuses(crossing,"artwork overlap/order is unqualified")
        var arc = board()
        _ = arc.arcs.append(.init(header:.init(layer:legend),centerX:200_000,centerY:250_000,radius:50_000,startAngle:0,endAngle:360,width:10_000))
        try refuses(arc,"artwork overlap/order is unqualified")
        // Pads and regions are unqualified even when they meet only the rectangle, in either text order.
        var pad = board()
        let land = PadShape(shape:1,sizeX:10_000,sizeY:10_000)
        _ = pad.pads.append(.init(header:.init(layer:legend),designator:"",x:450_000,y:430_000,top:land,middle:land,bottom:land,holeSize:0,rotation:0,plated:false,stackMode:0))
        try refuses(pad,"artwork overlap/order is unqualified")
        var region = board()
        let contour = region.contours.append(outline:[.init(x:450_000,y:420_000),.init(x:460_000,y:420_000),.init(x:460_000,y:430_000),.init(x:450_000,y:430_000)])
        _ = region.regions.append(.init(header:.init(layer:legend),kind:0,contours:contour))
        try refuses(region,"artwork overlap/order is unqualified")
        for invertedFirst in [true,false] {
            var mixed = Board()
            let ordinary = PcbText(header:.init(layer:legend),x:210_000,y:210_000,height:100_000,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"E")
            for text in invertedFirst ? [inverted,ordinary] : [ordinary,inverted] { _ = mixed.texts.append(text) }
            try refuses(mixed,"artwork overlap/order is unqualified")
        }
        var overlappingGlyphs = board()
        _ = overlappingGlyphs.texts.append(inverted)
        try refuses(overlappingGlyphs,"overlapping inverted glyph envelopes")
    }

    @Test func ordinaryCounterMeetingInvertedRectangleExportsWithoutWarning() throws {
        var board = Board(); let layer = PcbLayer(0x01030006)
        _ = board.texts.append(.init(header:.init(layer:layer),x:0,y:0,height:100_000,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"E",
            inverted:.init(margin:0,width:1_000_000,height:1_000_000)))
        _ = board.texts.append(.init(header:.init(layer:layer),x:100_000,y:100_000,height:100_000,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"O"))
        #expect(!PCBScene(board).issues.contains { $0.object?.pcb?.kind == .texts })
        let output = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Board")
        #expect(output.warnings.isEmpty)
        #expect(String(decoding:try #require(output.files.first { $0.name == "Board-TopLegend.gbr" }).data,as:UTF8.self).contains("%LPC*%"))
    }

    @Test func automaticInvertedUARTUsesNativeUnkernedWidth() throws {
        var board = Board()
        _ = board.texts.append(.init(header:.init(layer:PcbLayer(0x01030006)),x:0,y:0,height:787_402,strokeWidth:100_000,rotation:0,mirrored:false,kind:1,font:"Arial Black",text:"UART",
            inverted:.init(margin:78_740,width:8_869_120,height:1_444_184,fixed:false)))
        let rectangle = try #require(PCBScene(board).textKnockouts.values.first).rectangle
        let width = (try #require(rectangle.map(\.x).max()) - #require(rectangle.map(\.x).min())) * 0.00000254
        // FWRS 856 native ink width 4.2688 mm + 0.2 mm margin each side; stale saved box is 22.527565 mm.
        #expect(abs(width - 4.6688) < 0.01)
    }

    @Test func invertedNativeRecordsOutsideTheEvidencePassTheSourcePreflight() async throws {
        func fixture(kind: UInt8 = 1, count: Int = 230, fixed: Bool = false, mirror: Bool = false, strokeFont: UInt8 = 1, offset: Bool = false) -> Data {
            var payload = [UInt8](repeating:0,count:count)
            payload[0] = 33; payload[25] = strokeFont; payload[35] = mirror ? 1 : 0
            payload[43] = kind; payload[110] = 1; payload[123] = fixed ? 1 : 0; payload[160] = kind
            TestCFB.put(UInt32.max,at:115,in:&payload)
            TestCFB.put(0x01030006,at:226,in:&payload)
            if count > 231 { payload[231] = offset ? 1 : 0 }
            var record: [UInt8] = [5,0,0,0,0]
            TestCFB.put(UInt32(count),at:1,in:&record)
            record += payload + [2,0,0,0,1,65]
            return Data(TestCFB([("Board6/Data",[]),("Texts6/Header",[1,0,0,0]),("Texts6/Data",record)]).bytes)
        }
        for data in [fixture(),fixture(mirror:true),fixture(kind:0,strokeFont:2),fixture(count:232,fixed:true)] {
            let document = try await PcbDocument(data:data)
            #expect(try document.validateFabrication().isEmpty)
        }
        // DF-181: other kinds, lengths, fixed mirrored and offset records export what the scene draws.
        for data in [fixture(kind:0),fixture(kind:2),fixture(count:232),fixture(count:232,fixed:true,mirror:true),fixture(count:232,fixed:true,offset:true)] {
            let document = try await PcbDocument(data:data)
            #expect(try document.validateFabrication().isEmpty)
        }
    }

    @Test func clearKnockoutErasesEarlierInkRestoresCountersAndResetsPolarity() throws {
        let outer: [ScenePoint] = [.init(x:0,y:0),.init(x:400_000,y:0),.init(x:400_000,y:400_000),.init(x:0,y:400_000)]
        let glyph: [ScenePoint] = [.init(x:100_000,y:100_000),.init(x:300_000,y:100_000),.init(x:300_000,y:300_000),.init(x:100_000,y:300_000)]
        let counter: [ScenePoint] = [.init(x:180_000,y:180_000),.init(x:220_000,y:180_000),.init(x:220_000,y:220_000),.init(x:180_000,y:220_000)]
        var writer = GerberWriter(function:"Legend,Top",origin:.init(x:0,y:0))
        try writer.region([outer],function:"Material")
        try writer.knockout([[glyph,counter]],function:"Material")
        let film = String(decoding:writer.data,as:UTF8.self)
        #expect(try regionInkContains(.init(x:0.1,y:0.1),in:film))
        #expect(try !regionInkContains(.init(x:0.3,y:0.3),in:film))
        #expect(try regionInkContains(.init(x:0.5,y:0.5),in:film))
        #expect(film.components(separatedBy:"%LPC*%").count == 2)
        #expect(try #require(film.range(of:"%LPD*%",options:.backwards)).lowerBound > #require(film.range(of:"%LPC*%")).lowerBound)
    }

    @Test func knockoutDisplayClearsEarlierPolygonsButKeepsLaterTracksAndStrokeTextDark() throws {
        var board = Board(); let overlay = PcbLayer(0x01030006)
        let contour = board.contours.append(outline:[ContourPoint(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)])
        _ = board.regions.append(.init(header:.init(layer:overlay),kind:0,contours:contour))
        _ = board.tracks.append(.init(header:.init(layer:overlay),startX:0,startY:300_000,endX:1_000_000,endY:300_000,width:10_000))
        _ = board.texts.append(.init(header:.init(layer:overlay),x:200_000,y:200_000,height:200_000,strokeWidth:10_000,rotation:0,mirrored:false,kind:1,font:"Arial",text:"8",
            inverted:.init(margin:20_000,width:1,height:1,fixed:false)))
        _ = board.texts.append(.init(header:.init(layer:overlay),x:500_000,y:500_000,height:100_000,strokeWidth:10_000,rotation:90,mirrored:false,kind:0,font:"Arial Black",text:"M0",
            inverted:.init(margin:20_000,width:1,height:1,fixed:false),strokeFont:2))
        let scene = PCBScene(board), inversion = try #require(scene.textKnockouts.values.first)
        #expect(scene.textKnockouts.count == 1)
        let fill = scene.objects.filter { $0.identity.kind == .regions }
        let glyphInk = inversion.glyphs.flatMap(PolygonBoolean.wound)
        for object in fill {
            guard case let .polygon(rings,_) = object.geometry else { Issue.record("Region must stay a polygon"); continue }
            #expect(PolygonBoolean.run(.intersection,PolygonBoolean.wound(rings),glyphInk)?.isEmpty == true)
        }
        let lastPolygon = try #require(scene.objects.lastIndex { if case .polygon = $0.geometry { true } else { false } })
        #expect(try #require(scene.objects.firstIndex { $0.identity.kind == .tracks }) > lastPolygon)
        #expect(plotsText(scene, board, "M0"))
        #expect(try #require(scene.objects.firstIndex { $0.identity.pcb == PrimitiveRef(.texts, 1) }) > lastPolygon)
        // The film keeps the same order: the region, the clear glyphs, then the track and stroke text dark.
        let film = String(decoding:try #require(PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Board").files.first { $0.name == "Board-TopLegend.gbr" }).data,as:UTF8.self)
        #expect(try #require(film.range(of:"%LPC*%")).lowerBound < #require(film.range(of:"D01*",options:.backwards)).lowerBound)
    }

    static let outline: [ShapeVertex] = [.init(x: 0, y: 0), .init(x: 2_000_000, y: 0), .init(x: 2_000_000, y: 2_000_000), .init(x: 0, y: 2_000_000)]

    @Test func embeddedFontIsDocumentLocalAndPreferredOverInstalledName() throws {
        // Read system-licensed bytes at runtime; no font fixture is redistributed.
        let data = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Courier New.ttf"))
        let face = PCBEmbeddedFont(face: "Arial", family: "Arial", style: "Regular", bold: false, italic: false, data: data)
        var board = Board()
        board.embeddedFonts = [face]
        let textID = board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006)), x: 100_000, y: 100_000,
            height: 100_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "WWii"))
        let scene = PCBScene(board)
        let line = try #require(scene.objects.compactMap { if case .text(let t) = $0.geometry { t } else { nil } }.first)
        #expect(line.embeddedFont === face)
        #expect(line.usesOnlyEmbeddedFace())
        #expect((CTFontCopyFamilyName(line.coreTextFont(pixelHeight: 100)) as String) == "Courier New")
        #expect(!scene.issues.contains { $0.message.hasPrefix("TrueType glyph substitution:") || $0.message.hasPrefix("Font substitution:") })
        let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: .distantPast)
        #expect(output.warnings.isEmpty)
        let embedded = output.files.map(\.data)
        board.embeddedFonts = []
        let installed = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: .distantPast).files.map(\.data)
        #expect(embedded != installed)
        // A different document can use the same family name with different bytes; picking/cache keys must differ.
        var other = line
        other.embeddedFont = .init(face: "Arial", family: "Arial", style: "Regular", bold: false, italic: false,
            data: try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")))
        #expect(line != other)
        #expect(line.hitBounds() != other.hitBounds())
        var missingGlyph = line; missingGlyph.text = "\u{4e00}"
        #expect(!missingGlyph.usesOnlyEmbeddedFace())
        board.embeddedFonts = [face]
        var text = board.texts[textID]!; text.bold = true
        try board.texts.update(textID, to: text)
        #expect(PCBScene(board).issues.contains { $0.message.hasPrefix("Font substitution: PcbText(0)") })
        #expect(try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board").warnings.contains { $0.hasPrefix("Font substitution: PcbText(0)") })
        let boldFace = PCBEmbeddedFont(face: "Arial Bold", family: "Arial", style: "Bold", bold: true, italic: false,
            data: try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Courier New Bold.ttf")))
        board.embeddedFonts.append(boldFace)
        let styled = try #require(PCBScene(board).objects.compactMap { if case .text(let t) = $0.geometry { t } else { nil } }.first)
        #expect(styled.embeddedFont === boldFace)
        #expect(CTFontGetSymbolicTraits(styled.coreTextFont(pixelHeight: 100)).contains(.boldTrait))
    }

    @Test func embeddedFontTextsExportWithoutWarning() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        var board = Board()
        board.embeddedFonts = ["Arial", "Press Start 2P", "Unused"].map {
            .init(face: $0, family: $0, style: "Regular", bold: false, italic: false, data: data)
        }
        for slot in 0..<9 {
            _ = board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006), flags: slot == 8 ? 0x0200 : 0),
                x: Int64(slot) * 200_000, y: 200_000, height: 100_000, strokeWidth: 0, rotation: 0, mirrored: false,
                kind: 1, font: slot == 0 ? "Arial" : "Press Start 2P", text: "A"))
        }
        #expect(try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board").warnings.isEmpty)
    }

    @Test func embeddedFrameWithRelabelledFaceDataExportsWhatTheViewerDraws() throws {
        for (name, bold, value, justification) in [("Arial", false, "A", UInt8(3)), ("Arial Bold", true, "A", 3),
            ("DejaVu Serif Condensed", true, "A", 5), ("Mooretronics", false, "W", 6)] {
            let data = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Courier New\(bold ? " Bold" : "").ttf"))
            var board = Board()
            board.embeddedFonts = [.init(face: name, family: name, style: bold ? "Bold" : "Regular", bold: bold, italic: false, data: data)]
            _ = board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006)), x: 100_000, y: 100_000,
                height: 100_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: name, text: value,
                frame: .init(width: 1_000_000, height: 1_000_000, justification: justification), bold: bold))
            #expect(!PCBScene(board).issues.contains { $0.message.contains("framed text") })
            let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board")
            #expect(output.warnings.isEmpty, "\(name)")
            #expect(String(decoding: try #require(output.files.first { $0.name == "Board-TopLegend.gbr" }).data, as: UTF8.self).contains("G36*"))
        }
    }

    @Test func zeroHeightTextIsOmittedWithoutWarningByOwnerDecision() throws {
        // FOAK GM5 plots ~29 um glyph residue; the owner accepts omission in viewer and fabrication, without a warning (B77).
        for (value, rotation) in [("CONNECTOR B", 360.0), ("CONNECTOR C", 270.0)] {
            var board = Board()
            let id = board.texts.append(.init(header: .init(layer: PcbLayer(0x01020005)), x: 100_000, y: 100_000,
                height: 0, strokeWidth: 100_000, rotation: rotation, mirrored: false, kind: 1, font: "Arial", text: value))
            for artwork in [false, true] {
                let scene = PCBScene(board, artwork: artwork)
                #expect(!scene.objects.contains { $0.identity.pcb == PrimitiveRef(.texts, id.slot) })
                #expect(!scene.issues.contains { $0.object?.pcb == PrimitiveRef(.texts, id.slot) })
            }
            let date = Date(timeIntervalSince1970: 0)
            let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: date)
            #expect(output.warnings.isEmpty)
            var emptyText = board.texts[id]!
            emptyText.text = ""; emptyText.height = 100_000
            try board.texts.update(id, to: emptyText)
            let empty = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Board", creationDate: date)
            #expect(output.files.map(\.data) == empty.files.map(\.data))
        }
    }

    @Test func nativeDrillNotesAndLegendDoNotBlockFabricationOrBecomeCopperText() throws {
        for value in ["= Calculated from tool start centre position to tool end centre position.", ".LEGEND"] {
            var board = Board()
            let id = board.texts.append(.init(header: .init(layer: PcbLayer(0x0103000E)), x: 100_000, y: 100_000,
                height: 100_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: value))
            let date = Date(timeIntervalSince1970: 0)
            let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Drill", creationDate: date)
            #expect(output.warnings.contains { $0.hasPrefix("Drill drawing artwork") })
            #expect(!output.files.contains { $0.layer == .pcb(0x0103000E) })
            let empty = try PCBFabrication(board: Board(), outline: Self.outline, origin: .init(x: 0, y: 0), name: "Drill", creationDate: date)
            #expect(output.files.map(\.data) == empty.files.map(\.data))
            var missing = board.texts[id]!; missing.text = ".Project_Title"; try board.texts.update(id, to: missing)
            let missingOutput = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Missing")
            #expect(missingOutput.warnings.contains { $0.hasPrefix("Special string unresolved: PcbText(0)") })
        }
        var drawing = Board()
        _ = drawing.tracks.append(.init(header: .init(layer: PcbLayer(0x0103000E)), startX: 0, startY: 0,
            endX: 100_000, endY: 0, width: 10_000))
        let output = try PCBFabrication(board: drawing, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Drawing")
        #expect(output.warnings.contains { $0.hasPrefix("Drill drawing artwork") })
    }

    @Test func urukulArialFrameHashRetainsExactFaceGateAndNativeWrapping() throws {
        // Test the evidence key without redistributing private embedded font bytes.
        let digest = "baa251526d6862712a58e613ef451d8a2b60482142ec6aab1d47fb8e23e21a7c"
        #expect(EmbeddedFrameFace(sha256: digest) == .arial)
        #expect(EmbeddedFrameFace(sha256: String(digest.dropLast()) + "d") == nil)
        var board = Board()
        let data = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        board.embeddedFonts = [.init(face: "Arial", family: "Arial", style: "Regular", bold: false, italic: false, data: data)]
        _ = board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006)), x: 75_265_750, y: 57_657_481,
            height: 700_000, strokeWidth: 100_000, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "CPCIS CLK\r\n",
            frame: .init(width: 1_851_174, height: 1_017_619, justification: 3)))
        let scene = PCBScene(board)
        #expect(!scene.issues.contains { $0.message.contains("framed text") })
        #expect(scene.objects.compactMap { if case let .text(text) = $0.geometry { text.text } else { nil } } == ["CPCIS", "CLK"])
        _ = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Urukul")
    }

    @Test func embeddedNativeFrameFacesRetainEvidencedEnvelopes() async throws {
        // Read only these two Altium font files, never enumerate the corpus or redistribute font bytes.
        for (path, name, bold, value, justification) in [
            ("cw308t-stm32f/design/altium_src/CW308T_STM32F415.PcbDoc", "DejaVu Serif Condensed", true, "A", 5),
            ("oak-dm3370-rae/design/PCB/DM3370.PcbDoc", "Mooretronics", false, "W", 6)] {
            let url = Corpus.root.appending(path: path)
            guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native embedded-frame evidence unavailable: \(path)") }
            let document = try await PcbDocument(contentsOf: url)
            let face = try #require(document.board.embeddedFonts.first { $0.matches(name) && $0.bold == bold })
            var line = SceneText(anchor: .init(x: 0, y: 0), height: 100_000, strokeWidth: 0, rotation: 0, mirrored: false,
                kind: 1, font: name, text: value, bold: bold, cellHeight: true)
            line.embeddedFont = face
            #expect(line.framedLines(width: 1_000_000, height: 1_000_000, justification: justification).exact)
            if bold {
                line.text = "B"
                #expect(line.framedLines(width: 1_000_000, height: 1_000_000, justification: justification).exact)
            }
            line.text = "e"
            #expect(!line.framedLines(width: 1_000_000, height: 1_000_000, justification: justification).exact)
            line.text = value; line.mirrored = true
            #expect(!line.framedLines(width: 1_000_000, height: 1_000_000, justification: justification).exact)
            line.mirrored = false; line.rotation = 90
            #expect(!line.framedLines(width: 1_000_000, height: 1_000_000, justification: justification).exact)
        }
    }

    @Test func bunnyArialBoldDeltaQualifiesOnlyItsExactFaceAndFrame() async throws {
        let digest = "3680a1bbffab914f36b27d5fd97b193de5bccfab882c41b41b5f8f99457b4820"
        #expect(EmbeddedFrameFace(sha256: digest) == .bunnyArialBold)
        #expect(EmbeddedFrameFace(sha256: String(digest.dropLast()) + "1") == nil)
        let path = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PCBdoc")
        guard FileManager.default.fileExists(atPath: path.path) else { try Test.cancel("FBUNNY exact face fixture unavailable") }
        let document = try await PcbDocument(contentsOf: path)
        let row = document.board.texts.columns.row(at: 2, document: document.board.document)
        var line = SceneText(anchor: .init(x: 0, y: 0), height: 2_050_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "Δ", bold: true, cellHeight: true)
        line.embeddedFont = try #require(document.board.embeddedFonts.first { $0.matches(row.font) && $0.bold && !$0.italic })
        func exact(_ t: SceneText, width: Double = 1_517_212) -> Bool { t.framedLines(width: width, height: 1_629_650, justification: 2, margin: 100_000).exact }
        #expect(exact(line))
        #expect(!exact(line, width: 1_517_213))
        for value in ["A", "ΔΔ"] { var other = line; other.text = value; #expect(!exact(other)) }
        var other = line; other.mirrored = true; #expect(!exact(other))
        other = line; other.rotation = 90; #expect(!exact(other))
    }

    @Test func fwrsAutomaticTopLegendPlotsFillAfterClearGlyphsAndDarkCounters() throws {
        let top = PcbLayer(0x01030006)
        let text = PcbText(header:.init(layer:top),x:200_000,y:200_000,height:200_000,strokeWidth:0,
            rotation:0,mirrored:false,kind:1,font:"Arial",text:"O",
            inverted:.init(margin:20_000,width:1,height:1,fixed:false))
        var board = Board(); let id = board.texts.append(text)
        let ink = try #require(PCBScene(board).textKnockouts.values.first)
        let exterior = try #require(ink.glyphs.first?.first)
        let minX = try #require(exterior.map(\.x).min()), maxX = try #require(exterior.map(\.x).max())
        let y = Int64((try #require(exterior.map(\.y).min()) + #require(exterior.map(\.y).max())) / 2)
        let x = Int64(minX + (maxX-minX)*0.05)
        let fill = Fill(header:.init(layer:top),x1:x-5_000,y1:y-5_000,x2:x+5_000,y2:y+5_000,rotation:0)
        let fillID = board.fills.append(fill)
        let scene = PCBScene(board)
        #expect(!scene.issues.contains { $0.message.contains("artwork overlap/order") })
        #expect(scene.objects.last?.identity.kind == .fills)
        let output = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"FWRS")
        let film = String(decoding:try #require(output.files.first { $0.name == "FWRS-TopLegend.gbr" }).data,as:UTF8.self)
        let clear = try #require(film.range(of:"%LPC*%")), dark = try #require(film.range(of:"%LPD*%",options:.backwards))
        let flash = try #require(film.range(of:"D03*"))
        #expect(clear.lowerBound < dark.lowerBound && dark.lowerBound < flash.lowerBound)
        // This point is clear glyph ink before the later, dark rectangular flash covers it.
        #expect(try !regionInkContains(.init(x:Double(x)*0.00000254,y:Double(y)*0.00000254),in:film))
        #expect(film.contains("21,1,0.025400,0.025400") || film.contains("R,0.025400X0.025400"))
        var rotatedFill = fill; rotatedFill.rotation = 45
        try board.fills.update(fillID,to:rotatedFill)
        #expect(try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"FWRS").warnings.isEmpty)
        try board.fills.update(fillID,to:fill)
        for variant in 0..<4 {
            var other = text
            switch variant {
            case 0: other.inverted = .init(margin:20_000,width:300_000,height:260_000)
            case 1: other.mirrored = true
            case 2: other.rotation = 90
            default: other.header.layer = PcbLayer(0x01030007)
            }
            try board.texts.update(id,to:other)
            let rectangle = try #require(PCBScene(board).textKnockouts.values.first).rectangle
            let cx = Int64((try #require(rectangle.map(\.x).min()) + #require(rectangle.map(\.x).max())) / 2)
            let cy = Int64((try #require(rectangle.map(\.y).min()) + #require(rectangle.map(\.y).max())) / 2)
            try board.fills.update(fillID,to:Fill(header:.init(layer:other.header.layer),x1:cx-5_000,y1:cy-5_000,x2:cx+5_000,y2:cy+5_000,rotation:0))
            #expect(try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"FWRS").warnings.isEmpty)
        }
    }

    /// A substituted face warns once as a substitution; its rectangle's contacts add no warning.
    @Test func substitutedInvertedRectangleContactsExportWithTheSubstitutionWarningOnly() throws {
        var board = Board(); let layer = PcbLayer(0x01030006)
        // Only a regular face exists; the requested bold-italic face is absent.
        board.embeddedFonts = [.init(face: "Arial", family: "Arial", style: "Regular", bold: false, italic: false,
            data: try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")))]
        let invertedID = board.texts.append(.init(header: .init(layer: layer), x: 0, y: 0, height: 1_000_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "WIDE", inverted: .init(margin: 78_740, width: 1, height: 1, fixed: false), bold: true, italic: true))
        let initial = PCBScene(board)
        #expect(initial.issues.contains { $0.message.hasPrefix("Font substitution: PcbText(0)") })
        #expect(initial.textKnockouts.count == 1)
        let ink = try #require(initial.textKnockouts.values.first), rect = ink.rectangle
        let glyphPoints = ink.glyphs.compactMap(\.first).flatMap { $0 }
        let x = Int64(rect.map(\.x).min()! + 100_000), y = Int64(rect.map(\.y).min()! + 100_000)
        let ordinary = PcbText(header:.init(layer:layer),x:x,y:y,height:100_000,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"O")
        let ordinaryID = board.texts.append(ordinary)
        let warning = "Font substitution: PcbText(0)"
        let output = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Substitute")
        #expect(output.warnings.contains { $0.hasPrefix(warning) } && !output.warnings.contains { $0.contains("contacts") })
        #expect(output.files.contains { $0.name == "Substitute-TopLegend.gbr" })
        // Owner accepts every substitute-rectangle contact, including directly over the label.
        var overLabel = board, overlap = ordinary
        overlap.x = Int64(try #require(glyphPoints.map(\.x).min()) + 100_000)
        overlap.y = Int64((try #require(glyphPoints.map(\.y).min()) + #require(glyphPoints.map(\.y).max())) / 2)
        try overLabel.texts.update(ordinaryID,to:overlap)
        let overlapOutput = try PCBFabrication(board:overLabel,outline:Self.outline,origin:.init(x:0,y:0),name:"Substitute")
        #expect(overlapOutput.warnings.contains { $0.hasPrefix(warning) })
        var nativeFace = board; nativeFace.embeddedFonts = []
        #expect(try PCBFabrication(board:nativeFace,outline:Self.outline,origin:.init(x:0,y:0),name:"Native").warnings.isEmpty)
        var reversed = Board(); reversed.embeddedFonts = board.embeddedFonts
        for id in Array(board.texts.ids).reversed() { _ = reversed.texts.append(try #require(board.texts[id])) }
        let reversedOutput = try PCBFabrication(board:reversed,outline:Self.outline,origin:.init(x:0,y:0),name:"Substitute")
        #expect(reversedOutput.warnings.contains { $0.hasPrefix("Font substitution: PcbText(1)") })
        var missingFont = board
        var missing = try #require(missingFont.texts[invertedID])
        missing.font = "SwiftiumMissingInvertedTestFace"
        try missingFont.texts.update(invertedID,to:missing)
        let missingOutput = try PCBFabrication(board:missingFont,outline:Self.outline,origin:.init(x:0,y:0),name:"Substitute")
        #expect(missingOutput.warnings.contains { $0.hasPrefix(warning) })
        // Another, non-substituted rectangle at the same counter exports too.
        _ = board.texts.append(.init(header:.init(layer:layer),x:x-10_000,y:y-10_000,height:100_000,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"E",inverted:.init(margin:0,width:1_000_000,height:1_000_000)))
        #expect(try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Substitute").warnings.allSatisfy { $0.hasPrefix(warning) })
    }

    @Test func substitutedInvertedFillAndDisjointGlyphRectanglesWarnOnlyTheSubstitution() throws {
        var board = Board(); let top = PcbLayer(0x01030006)
        board.embeddedFonts = [.init(face:"Arial",family:"Arial",style:"Regular",bold:false,italic:false,
            data:try Data(contentsOf:URL(fileURLWithPath:"/System/Library/Fonts/Supplemental/Arial.ttf")))]
        for x: Int64 in [0,250_000] {
            _ = board.texts.append(.init(header:.init(layer:top),x:x,y:0,height:100_000,strokeWidth:0,
                rotation:0,mirrored:false,kind:1,font:"Arial",text:"O",
                inverted:.init(margin:200_000,width:1,height:1,fixed:false),bold:true,italic:true))
        }
        _ = board.fills.append(.init(header:.init(layer:top),x1:-100_000,y1:0,x2:-90_000,y2:10_000,rotation:0))
        let scene = PCBScene(board)
        let a = try #require(scene.textKnockouts[.init(.texts,0)])
        let b = try #require(scene.textKnockouts[.init(.texts,1)])
        #expect(try #require(a.glyphs.flatMap { $0.flatMap { $0 } }.map(\.x).max()) < #require(b.glyphs.flatMap { $0.flatMap { $0 } }.map(\.x).min()))
        #expect(try #require(PolygonBoolean.run(.intersection,[a.rectangle],[b.rectangle])).isEmpty == false)
        let output = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Substitute")
        #expect(output.warnings.contains { $0.hasPrefix("Font substitution: PcbText(0)") } && output.warnings.contains { $0.hasPrefix("Font substitution: PcbText(1)") })
        #expect(!output.warnings.contains { $0.contains("contacts") })
        board.embeddedFonts = []
        let native = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Native")
        #expect(!native.warnings.contains { $0.contains("rectangle uses substitute face") })
    }

    @Test func substitutedInvertedRectangleWhollyInsideOrdinaryCounterWarnsOnlyTheSubstitution() throws {
        var board = Board(); let top = PcbLayer(0x01030006)
        board.embeddedFonts = [.init(face:"Arial",family:"Arial",style:"Regular",bold:false,italic:false,
            data:try Data(contentsOf:URL(fileURLWithPath:"/System/Library/Fonts/Supplemental/Arial.ttf")))]
        _ = board.texts.append(.init(header:.init(layer:top),x:0,y:0,height:1_000_000,strokeWidth:0,
            rotation:0,mirrored:false,kind:1,font:"Arial",text:"O"))
        let ordinary = try #require(PCBScene(board).objects.first { $0.identity.pcb == .init(.texts,0) })
        guard case let .text(line) = ordinary.geometry else { Issue.record("Expected ordinary text"); return }
        let counter = try #require(line.outlineGlyphs(offset:.zero,flatness:2000).polygons.first?.dropFirst().first)
        let x = Int64((try #require(counter.map(\.x).min()) + #require(counter.map(\.x).max())) / 2)
        let y = Int64((try #require(counter.map(\.y).min()) + #require(counter.map(\.y).max())) / 2)
        _ = board.texts.append(.init(header:.init(layer:top),x:x,y:y,height:1_000,strokeWidth:0,
            rotation:0,mirrored:false,kind:1,font:"Arial",text:"O",
            inverted:.init(margin:100,width:1,height:1,fixed:false),bold:true,italic:true))
        let rectangle = try #require(PCBScene(board).textKnockouts[.init(.texts,1)]).rectangle
        #expect(try #require(PolygonBoolean.run(.difference,[rectangle],[counter])).isEmpty)
        let box = SceneBounds(minX:try #require(rectangle.map(\.x).min()),minY:try #require(rectangle.map(\.y).min()),
            maxX:try #require(rectangle.map(\.x).max()),maxY:try #require(rectangle.map(\.y).max()))
        #expect(!SceneHit.intersects(ordinary,rectangle:box,enclosing:false))
        let output = try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Substitute")
        #expect(output.warnings.contains { $0.hasPrefix("Font substitution: PcbText(1)") } && !output.warnings.contains { $0.contains("contacts") })
        board.embeddedFonts = []
        #expect(try PCBFabrication(board:board,outline:Self.outline,origin:.init(x:0,y:0),name:"Native").warnings.isEmpty)
    }

    @Test func nativeFWRSSubstituteContactsExportWithTheSubstitutionWarning() async throws {
        let path = Corpus.root.appending(path:"wr-switch-scb/design/SCB_SAM9G45/uTCA_MCH_PCB3.pcbdoc")
        guard FileManager.default.fileExists(atPath:path.path) else { try Test.cancel("FWRS text evidence unavailable") }
        let document = try await PcbDocument(contentsOf:path), board = document.board
        let scene = PCBScene(board), ink = try #require(scene.textKnockouts[.init(.texts,859)])
        var envelope = SceneBounds.empty
        for point in ink.glyphs.compactMap(\.first).flatMap({ $0 }) { envelope.include(point) }
        for slot in [861,863] {
            let row = board.texts.columns.row(at:slot,document:board.document)
            var line = SceneText(anchor:.init(x:Double(row.x),y:Double(row.y)),height:Double(row.height),strokeWidth:Double(row.strokeWidth),rotation:row.rotation,mirrored:row.mirrored,kind:row.kind,font:row.font,text:row.text,bold:row.bold,italic:row.italic,cellHeight:true)
            line.embeddedFont = board.embeddedFonts.first { $0.matches(row.font) && $0.bold == row.bold && $0.italic == row.italic }
            line = line.inkLeftAligned()
            let ordinary = line.outlineGlyphs(offset:.zero,flatness:2000)
            var contact = SceneBounds.empty
            let intersections = try #require(PolygonBoolean.run(.intersection,ordinary.polygons.compactMap(\.first).flatMap { PolygonBoolean.wound([$0]) },[ink.rectangle]))
            for point in intersections.flatMap({ $0.flatMap { $0 } }) { contact.include(point) }
            #expect(!contact.isEmpty && contact.minX < envelope.maxX + 78_740)
            #expect(!scene.issues.contains { $0.message.contains("PcbText(859) meets PcbText(\(slot))") && $0.message.contains("artwork overlap/order") })
        }
        #expect(!scene.issues.contains { $0.message.contains("PcbText(863) has a non-inverted TrueType counter") })
        #expect(scene.issues.contains { $0.message.hasPrefix("Font substitution: PcbText(859)") } && !scene.issues.contains { $0.message.contains("contacts") })
    }

    @Test func framedAbcBoxUsesHeaderBearingAndRenderedWidth() throws {
        var bytes = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func u16(_ o: Int) -> Int { Int(bytes[o]) * 256 + Int(bytes[o+1]) }
        func u32(_ o: Int) -> Int { u16(o) * 65536 + u16(o+2) }
        var tables: [String: Int] = [:]
        for i in 0..<u16(4) {
            let o = 12 + 16*i
            tables[String(decoding: bytes[o..<o+4], as: UTF8.self)] = u32(o+8)
        }
        let font = CTFontCreateWithName("Arial" as CFString, 100, nil)
        var character: UniChar = 45, glyph: CGGlyph = 0
        #expect(CTFontGetGlyphsForCharacters(font, &character, &glyph, 1))
        let head = try #require(tables["head"]), loca = try #require(tables["loca"]), glyf = try #require(tables["glyf"])
        let glyphOffset = glyf + (u16(head+50) == 0 ? 2*u16(loca+2*Int(glyph)) : u32(loca+4*Int(glyph)))
        // Generated control: enlarge only the glyph header xMax, leaving its rendered rectangle untouched.
        let maxX = u16(glyphOffset+6) + 200
        bytes[glyphOffset+6] = UInt8(maxX >> 8); bytes[glyphOffset+7] = UInt8(truncatingIfNeeded: maxX)
        var text = SceneText(anchor: .init(x: 0, y: 0), height: 100_000, strokeWidth: 0, rotation: 0, mirrored: false,
            kind: 1, font: "Arial", text: "-", cellHeight: true)
        text.embeddedFont = .init(face: "Arial", family: "Arial", style: "Regular", bold: false, italic: false, data: bytes)
        let header = text.inkBox(), box = text.frameInkBox()
        #expect(box.minX == header.minX)
        #expect(box.width < header.width - 1000)
        let placed = text.framedLines(width: 200_000, height: 200_000, justification: 5)
        let line = try #require(placed.texts.first)
        #expect(abs(line.anchor.x + box.minX + box.width/2 - 100_000) < 1e-8)
        #expect(!placed.exact) // Modified font bytes cannot acquire the measured envelope.
    }

    @Test func embeddedPcbUsesWindowsCellAndRetainsPositiveFrameBearing() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let offset = try #require(data.withUnsafeBytes { raw -> Int? in
            for i in 0..<Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt16.self).bigEndian) {
                let o = 12 + 16 * i
                if raw.loadUnaligned(fromByteOffset: o, as: UInt32.self).bigEndian == 0x4f532f32 {
                    return Int(raw.loadUnaligned(fromByteOffset: o + 8, as: UInt32.self).bigEndian)
                }
            }
            return nil
        })
        var changed = data
        let ascent = Int(data[offset+74]) * 256 + Int(data[offset+75])
        let descent = Int(data[offset+76]) * 256 + Int(data[offset+77])
        changed[offset+74] = UInt8((ascent + 512) >> 8); changed[offset+75] = UInt8(truncatingIfNeeded: ascent + 512)
        var original = SceneText(anchor: .init(x: 0, y: 0), height: 100_000, strokeWidth: 0, rotation: 0, mirrored: false,
            kind: 1, font: "Test embedded face", text: "-", cellHeight: true)
        original.embeddedFont = .init(face: "Arial", family: "Arial", style: "Regular", bold: false, italic: false, data: data)
        var modified = original
        modified.embeddedFont = .init(face: "Arial", family: "Arial", style: "Regular", bold: false, italic: false, data: changed)
        let ratio = CTFontGetSize(modified.coreTextFont(pixelHeight: 100)) / CTFontGetSize(original.coreTextFont(pixelHeight: 100))
        #expect(abs(ratio - Double(ascent + descent) / Double(ascent + descent + 512)) < 1e-9)
        let sameSize = modified.coreTextFont(pixelHeight: 100 * Double(ascent + descent + 512) / Double(ascent + descent))
        #expect(abs(CTFontGetSize(sameSize) - CTFontGetSize(original.coreTextFont(pixelHeight: 100))) < 1e-9)
        #expect(!CFEqual(sameSize, original.coreTextFont(pixelHeight: 100))) // The Metal atlas keys by CTFont, not its name.
        // Altium stacks ink heights but leaves the glyph's bottom bearing above the frame baseline.
        let ink = original.inkBox()
        #expect(ink.minY > 0)
        let placed = original.framedLines(width: 200_000, height: 200_000, justification: 3).texts
        #expect(try #require(placed.first).anchor.y == 0)
        var label = original
        label.font = "DejaVu Serif Condensed"; label.text = "A"; label.bold = true
        #expect(!label.framedLines(width: 200_000, height: 200_000, justification: 5).exact)
        label.text = "C"
        #expect(!label.framedLines(width: 200_000, height: 200_000, justification: 5).exact)
        label.font = "Mooretronics"; label.bold = false; label.text = "W"
        #expect(!label.framedLines(width: 200_000, height: 200_000, justification: 6).exact)
        label.text = "e"
        #expect(!label.framedLines(width: 200_000, height: 200_000, justification: 5).exact)
        // Even the same PostScript name is unqualified when its face bytes/metrics change.
        original.font = "Arial"; original.text = "A"
        modified.font = "Arial"; modified.text = "A"
        #expect(original.framedLines(width: 200_000, height: 200_000, justification: 3).exact)
        #expect(!modified.framedLines(width: 200_000, height: 200_000, justification: 3).exact)
    }
}

/// Read back the emitted region commands independently of the writer and triangulator.
private func regionPaths(_ text: String) throws -> [CGPath] {
    var paths: [CGPath] = [], path: CGMutablePath?
    let pattern = try NSRegularExpression(pattern: #"X(-?\d+)Y(-?\d+)D0([12])\*"#)
    for line in text.components(separatedBy: "\n") {
        if line == "G36*" { path = CGMutablePath() }
        else if line == "G37*", let completed = path { completed.closeSubpath(); paths.append(completed); path = nil }
        else if let path, let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
            let values = (1...3).map { Double((line as NSString).substring(with: match.range(at: $0)))! }
            let point = CGPoint(x: values[0]/1_000_000, y: values[1]/1_000_000)
            if values[2] == 2 { path.move(to: point) } else { path.addLine(to: point) }
        }
    }
    return paths
}

/// Replay region polarity, including a clear outer followed by dark counters.
private func regionInkContains(_ point: CGPoint, in text: String) throws -> Bool {
    let paths = try regionPaths(text)
    var dark = true, ink = false, index = 0
    for line in text.components(separatedBy:"\n") {
        if line == "%LPC*%" { dark = false }
        if line == "%LPD*%" { dark = true }
        if line == "G37*" {
            if paths[index].contains(point) { ink = dark }
            index += 1
        }
    }
    return ink
}
