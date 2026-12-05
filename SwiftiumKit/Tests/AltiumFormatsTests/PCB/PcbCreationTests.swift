import AltiumContainer
import Foundation
import SwiftiumModel
import Testing
@testable import AltiumFormats

@Suite struct PcbCreationTests {
    /// Top, one core, Bottom: the smallest stack `newBoard` takes.
    let stack: PcbLayerStack = {
        func layer(_ row: Int, _ name: String, _ id: UInt32, _ kind: PcbLayerStack.Kind, _ ticks: Int64) -> PcbLayerStack.Layer {
            .init(row: row, name: name, layerID: id, kind: kind, material: kind.isCopper ? nil : "FR-4", thicknessTicks: ticks,
                  dielectricConstant: kind.isCopper ? nil : 4.5, componentPlacement: nil, copperOrientation: nil, raw: [])
        }
        return PcbLayerStack(source: "LAYER_V8_", layers: [layer(0, "Top Layer", 0x0100_0001, .signal, 14_000), layer(1, "Core", 0x0104_0001, .core, 600_000),
                                                           layer(2, "Bottom Layer", 0x0100_FFFF, .signal, 14_000)], drillPairs: [], raw: [], issues: [])
    }()

    @Test func squareBoardWithOneHoleReopens() async throws {
        let data = try PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, stack: stack,
                                            holes: [.init(x: 100_000, y: 100_000, diameter: 50_000)], edgeClearance: 20_000)
        let doc = try await PcbDocument(data: data)
        #expect(doc.problems.isEmpty, "\(doc.problems)")
        #expect(doc.preview3DParameters().outline.map { [$0.x, $0.y] } == [[0, 0], [1_000_000, 0], [1_000_000, 500_000], [0, 500_000], [0, 0]])
        #expect(doc.board.layerStack.layers.map(\.name) == ["Top Layer", "Core", "Bottom Layer"])
        #expect(doc.board.layerStack.layers[1].thicknessTicks == 600_000 && doc.board.layerStack.layers[1].kind == .core)
        let outline = try #require(doc.board.rules.rules.first { $0.kind == "BoardOutlineClearance" })
        #expect(outline.summary.hasPrefix("Gap 2 mil (0.0508 mm)"), "\(outline.summary)")
        let rules = Array(try #require(doc.source.stream("Rules6/Data")).bytes)
        var prefixes: [UInt16] = [], at = 0
        while at + 6 <= rules.count {
            prefixes.append(UInt16(rules[at]) | UInt16(rules[at + 1]) << 8)
            at += 6 + (Int(rules[at + 2]) | Int(rules[at + 3]) << 8 | Int(rules[at + 4]) << 16 | Int(rules[at + 5]) << 24)
        }
        #expect(prefixes == [0, 2, 42, 63, 15, 16, 9, 6, 12, 13, 14])
        // DF-370: the generic and kind-extra keys Altium 26.1.1 adds on save are written up front.
        let text = String(decoding: rules, as: UTF8.self)
        for key in ["DEFINEDBYLOGICALDOCUMENT=FALSE", "KEEPOUT=FALSE", "LAYER=UNKNOWN", "LOCKED=FALSE", "POLYGONOUTLINE=FALSE", "UNIONINDEX=0", "USERROUTED=TRUE"] {
            #expect(text.components(separatedBy: "|" + key).count == 12, "\(key)")
        }
        // The stock rules as -altium.PcbDoc holds them: kind keys after the common keys, UnRoutedNet without any.
        let stock = ["ALLOWED=FALSE", "PLANECONNECTSTYLE=Relief|RELIEFEXPANSION=20mil|RELIEFENTRIES=4|RELIEFCONDUCTORWIDTH=10mil|RELIEFAIRGAP=10mil",
                     "CLEARANCE=20mil", "EXPANSION=4mil|ISTENTINGTOP=FALSE", "EXPANSION=0mil", "TOP LAYER_V5=TRUE|MID LAYER 1_V5=TRUE", "MID LAYER 30_V5=TRUE|BOTTOM LAYER_V5=TRUE"]
        for keys in stock { #expect(text.contains(keys), "\(keys)") }
        #expect(text.components(separatedBy: "_V5=TRUE").count == 33)
        #expect(text.contains("|NAME=UnRoutedNet|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=SWGENRAF|DEFINEDBYLOGICALDOCUMENT=FALSE\0"))
        #expect(doc.board.rules.issues.isEmpty && doc.board.rules.rules.map(\.kind) == ["Clearance", "Width", "HoleSize", "BoardOutlineClearance"]
                + PcbDocument.altiumStockRules.map(\.kind))
        #expect(text.components(separatedBy: "|IGNOREPADTOPADCLEARANCEINFOOTPRINT=FALSE|OBJECTCLEARANCES=").count == 3)
        #expect(text.contains("|MAXPERCENT=80.000|MINPERCENT=20.000"))
        #expect(try PcbDocument.holeRecord(.init(x: 0, y: 0, diameter: 1)).count == 147)
    }

    /// Plan B1: a generated board (no Tracks6 or Vias6 storage) with one track and one via saves the new storages (minimal forms:
    /// no sibling, no GUID stream), reopens with both rows and keeps its Board6 text unchanged.
    @Test func generatedBoardSavesItsFirstTrackAndVia() async throws {
        let base = try PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, stack: stack, holes: [], edgeClearance: 20_000)
        var document = try await PcbDocument(data: base)
        #expect(document.source.stream("Tracks6/Data") == nil && document.source.stream("Vias6/Data") == nil)
        let track = Track(header: PrimitiveHeader(layer: PcbLayer(0x0100_0001)), startX: 100_000, startY: 100_000, endX: 400_000, endY: 100_000, width: 10_000)
        let via = Via.altiumDefault(x: 400_000, y: 300_000)
        _ = document.board.tracks.append(track); _ = document.board.vias.append(via)
        let bytes = try document.verifiedPreservingData()
        let saved = try CompoundFile(data: bytes), original = try CompoundFile(data: base)
        #expect(try saved.bytes(of: #require(saved.stream("Tracks6/Header"))) == Data([1, 0, 0, 0]) && saved.bytes(of: #require(saved.stream("Vias6/Header"))) == Data([1, 0, 0, 0]))
        #expect(try saved.bytes(of: #require(saved.stream("Board6/Data"))) == original.bytes(of: #require(original.stream("Board6/Data"))))
        let reopened = try await PcbDocument(data: bytes, document: document.board.document)
        #expect(reopened.problems.isEmpty, "\(reopened.problems)")
        #expect(reopened.board.tracks.count == 1 && reopened.board.tracks[TrackID(document.board.document, 0)!] == track)
        let readVia = try #require(reopened.board.vias[ViaID(document.board.document, 0)!])
        #expect((readVia.x, readVia.y, readVia.diameter, readVia.holeSize, readVia.startLayer, readVia.endLayer) == (via.x, via.y, via.diameter, via.holeSize, via.startLayer, via.endLayer))
        #expect(PcbDocument.samePrimitives(reopened.board, document.board))
    }

    /// Batch C: a pad, a text and a region (with its shape twin) on a generated board take the minimal forms and get `Pads6`,
    /// `Texts6`, `Regions6` and `ShapeBasedRegions6` at the first structural save; no WideStrings6 entry is needed.
    @Test func generatedBoardSavesItsFirstPadTextAndRegion() async throws {
        let base = try PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, stack: stack, holes: [], edgeClearance: 20_000)
        var document = try await PcbDocument(data: base)
        let top = PcbLayer(0x0100_0001)
        let pad = Pad(header: PrimitiveHeader(layer: top), designator: "1", x: 200_000, y: 200_000, top: PadShape(shape: 1, sizeX: 50_000, sizeY: 50_000),
                      middle: PadShape(shape: 1, sizeX: 50_000, sizeY: 50_000), bottom: PadShape(shape: 1, sizeX: 50_000, sizeY: 50_000), holeSize: 0, rotation: 0, plated: false, stackMode: 0)
        // A new row names its stroke font (the record stores one; nil would reopen as 0 and fail the save's check).
        var text = PcbText(header: PrimitiveHeader(layer: top), x: 300_000, y: 300_000, height: 60_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: "NEW")
        text.strokeFont = 0
        let corners: [(Int64, Int64)] = [(400_000, 100_000), (600_000, 100_000), (600_000, 300_000)]
        let contours = document.board.contours.append(outline: corners.map { ContourPoint(x: $0.0, y: $0.1) })
        let outline = document.board.shapeOutlines.append((corners + [corners[0]]).map { ShapeVertex(x: $0.0, y: $0.1) })
        _ = document.board.pads.append(pad); _ = document.board.texts.append(text)
        _ = document.board.regions.append(Region(header: PrimitiveHeader(layer: top), kind: 0, contours: contours))
        _ = document.board.shapeBasedRegions.append(ShapeBasedRegion(header: PrimitiveHeader(layer: top), kind: 0, outline: outline, holes: contours.upperBound..<contours.upperBound))
        let bytes = try document.verifiedPreservingData()
        let saved = try CompoundFile(data: bytes)
        for storage in ["Pads6", "Texts6", "Regions6", "ShapeBasedRegions6"] {
            #expect(try saved.bytes(of: #require(saved.stream(storage + "/Header"), "\(storage)")) == Data([1, 0, 0, 0]), "\(storage)")
        }
        #expect(saved.stream("WideStrings6/Data") == nil)
        let reopened = try await PcbDocument(data: bytes, document: document.board.document)
        #expect(reopened.problems.isEmpty, "\(reopened.problems)")
        #expect(reopened.board.pads.count == 1 && reopened.board.texts.count == 1 && reopened.board.texts[TextID(document.board.document, 0)!]?.text == "NEW")
        #expect(reopened.board.regionOutline(0)?.map { [$0.x, $0.y] } == corners.map { [$0.0, $0.1] })
        let id = document.board.document
        #expect(reopened.board.pads[PadID(id, 0)!] == pad)
        #expect(reopened.board.texts[TextID(id, 0)!] == document.board.texts[TextID(id, 0)!])
        // The rows had no layer byte (not read from a file): the reopen reads the saved one, which `samePrimitives` accepts.
        #expect(reopened.board.regions[RegionID(id, 0)!]?.layerByte == 1 && reopened.board.shapeBasedRegions[ShapeBasedRegionID(id, 0)!]?.layerByte == 1)
        #expect(PcbDocument.samePrimitives(reopened.board, document.board) && PcbDocument.samePrimitives(document.board, reopened.board))
    }

    /// The Templates layer: Mechanical 7 renamed and enabled in every layer table, its guides as Tracks6 and Texts6 records with
    /// WideStrings6 entries; nil leaves Mechanical 7 as before.
    @Test func templatesLayerNamesMechanical7AndStoresItsGuides() async throws {
        let guides: [PcbDocument.NewBoardGuide] = [.line(x1: 10_000, y1: 10_000, x2: 900_000, y2: 10_000), .label(x: 20_000, y: 20_000, rotation: 90, text: "Connectors")]
        let data = try PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, stack: stack, templates: guides)
        let doc = try await PcbDocument(data: data)
        #expect(doc.problems.isEmpty, "\(doc.problems)")
        let board6 = String(decoding: try #require(doc.source.stream("Board6/Data")).bytes, as: UTF8.self)
        #expect(board6.contains("|LAYER63NAME=Templates|") && board6.contains("|LAYER63MECHENABLED=TRUE|") && !board6.contains("Mechanical 7"))
        #expect(board6.components(separatedBy: "NAME=Templates|").count == 4)  // V9 cache, V8, legacy
        let layer = PcbLayer(0x0102_0007)
        #expect(doc.board.tracks.ids.compactMap { doc.board.tracks[$0] }.map { [$0.startX, $0.endX, $0.width] } == [[10_000, 900_000, 78_740]])
        let text = try #require(doc.board.texts.ids.compactMap { doc.board.texts[$0] }.first)
        #expect(text.header.layer == layer && text.text == "Connectors" && text.rotation == 90 && text.height == 393_701)
        let plainDoc = try await PcbDocument(data: PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, stack: stack))
        let plain = String(decoding: try #require(plainDoc.source.stream("Board6/Data")).bytes, as: UTF8.self)
        #expect(plain.contains("|LAYER63NAME=Mechanical 7|LAYER63PREV=0|LAYER63NEXT=0|LAYER63MECHENABLED=FALSE|"))
    }

    /// The outline: Mechanical 4 named `Board` (kind Board, enabled) holds 10 mil tracks and corner arcs closing the Board6 shape,
    /// before the Templates guides; a square board has no Arcs6; off by default.
    @Test func outlineTracesTheBoardShapeOnMechanical4() async throws {
        let guides: [PcbDocument.NewBoardGuide] = [.line(x1: 10_000, y1: 10_000, x2: 900_000, y2: 10_000)]
        let data = try PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, cornerRadius: 100_000, stack: stack, outline: true, templates: guides)
        #expect(try PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, cornerRadius: 100_000, stack: stack, outline: true, templates: guides) == data)
        let doc = try await PcbDocument(data: data), layer = PcbLayer(0x0102_0004)
        #expect(doc.problems.isEmpty, "\(doc.problems)")
        let board6 = String(decoding: try #require(doc.source.stream("Board6/Data")).bytes, as: UTF8.self)
        #expect(board6.contains("|LAYER60NAME=Board|") && board6.contains("|LAYER60MECHENABLED=TRUE|LAYER60MECHKIND=Board|") && !board6.contains("Mechanical 4"))
        #expect(board6.components(separatedBy: "NAME=Board|").count == 4 && !board6.contains("|LAYER57MECHKIND="))  // V9 cache, V8, legacy
        let tracks = doc.board.tracks.ids.compactMap { doc.board.tracks[$0] }, arcs = doc.board.arcs.ids.compactMap { doc.board.arcs[$0] }
        #expect(tracks.map(\.header.layer) == Array(repeating: layer, count: 4) + [PcbLayer(0x0102_0007)])
        #expect(arcs.allSatisfy { $0.header.layer == layer && $0.radius == 100_000 && $0.width == 100_000 } && tracks.prefix(4).allSatisfy { $0.width == 100_000 })
        #expect(arcs.map { [$0.startAngle, $0.endAngle] } == [[270, 360], [0, 90], [90, 180], [180, 270]])
        // Closed: every end point (arc ends from the centre, radius and angle) is shared by exactly two primitives.
        func end(_ a: Arc, _ angle: Double) -> [Int64] {
            [a.centerX + Int64((Double(a.radius) * cos(angle * .pi / 180)).rounded()), a.centerY + Int64((Double(a.radius) * sin(angle * .pi / 180)).rounded())]
        }
        let ends = tracks.prefix(4).flatMap { [[$0.startX, $0.startY], [$0.endX, $0.endY]] } + arcs.flatMap { [end($0, $0.startAngle), end($0, $0.endAngle)] }
        #expect(ends.count == 16 && Dictionary(grouping: ends, by: { $0 }).values.allSatisfy { $0.count == 2 })
        #expect(Set(ends) == Set(doc.preview3DParameters().outline.map { [$0.x, $0.y] }))
        // A square board: four tracks, no Arcs6; without `outline` no Tracks6 either.
        let square = try await PcbDocument(data: PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, stack: stack, outline: true))
        #expect(square.board.tracks.ids.compactMap { square.board.tracks[$0] }.map { [$0.startX, $0.startY, $0.endX, $0.endY] }
                == [[0, 0, 1_000_000, 0], [1_000_000, 0, 1_000_000, 500_000], [1_000_000, 500_000, 0, 500_000], [0, 500_000, 0, 0]])
        #expect(square.source.stream("Arcs6/Data") == nil)
        #expect(try CompoundFile(data: PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, stack: stack)).stream("Tracks6/Data") == nil)
    }

    @Test func displayUnitIsMetricUnlessMils() async throws {
        // Board6 DISPLAYUNIT 0 = mm (the default, as a real board), 1 = mil.
        func board6(_ mils: Bool) async throws -> String {
            let doc = try await PcbDocument(data: PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, stack: stack, mils: mils))
            return String(decoding: try #require(doc.source.stream("Board6/Data")).bytes, as: UTF8.self)
        }
        #expect(try await board6(false).contains("|DISPLAYUNIT=0|"))
        #expect(try await board6(true).contains("|DISPLAYUNIT=1|"))
    }

    /// Layer sets as Altium 26.1.1 saves a created board: copper in stack order, an empty Plane set active on UNKNOWN.
    @Test func layerSetsListCopperInStackOrder() async throws {
        var layers = stack.layers
        layers.insert(.init(row: 1, name: "GND", layerID: 0x0101_0001, kind: .plane, material: nil, thicknessTicks: 14_000, dielectricConstant: nil,
                            componentPlacement: nil, copperOrientation: nil, raw: []), at: 1)
        layers.insert(.init(row: 3, name: "Mid", layerID: 0x0100_0002, kind: .signal, material: nil, thicknessTicks: 14_000, dielectricConstant: nil,
                            componentPlacement: nil, copperOrientation: nil, raw: []), at: 3)
        func board6(_ stack: PcbLayerStack) async throws -> String {
            let doc = try await PcbDocument(data: PcbDocument.newBoard(width: 1_000_000, height: 500_000, stack: stack))
            return String(decoding: try #require(doc.source.stream("Board6/Data")).bytes, as: UTF8.self)
        }
        let four = try await board6(PcbLayerStack(source: "LAYER_V8_", layers: layers, drillPairs: [], raw: [], issues: []))
        #expect(four.contains("|LAYERSET1LAYERS=MultiLayer,TopLayer,InternalPlane1,MidLayer1,BottomLayer|"))
        #expect(four.contains("|LAYERSET2LAYERS=MultiLayer,TopLayer,MidLayer1,BottomLayer|") && four.contains("|LAYERSET3LAYERS=InternalPlane1|LAYERSET3ACTIVELAYER.7=TOP|"))
        #expect(try await board6(stack).contains("|LAYERSET3LAYERS=|LAYERSET3ACTIVELAYER.7=UNKNOWN|"))
    }

    @Test func refusesBadInput() {
        #expect(throws: LibraryError.self) { try PcbDocument.newBoard(width: 0, height: 10, stack: stack) }
        #expect(throws: LibraryError.self) { try PcbDocument.newBoard(width: 10, height: 10, cornerRadius: 6, stack: stack) }
        #expect(throws: LibraryError.self) { try PcbDocument.newBoard(width: 10, height: 10, cornerRadius: Int64.max, stack: stack) }
        // Inside the bounding rectangle but outside the rounded corner arc; a hole at the arc's inner side is accepted.
        #expect(throws: LibraryError.self) { try PcbDocument.newBoard(x: 0, y: 0, width: 10_000, height: 10_000, cornerRadius: 2_000, stack: stack, holes: [.init(x: 500, y: 500, diameter: 200)]) }
        _ = try! PcbDocument.newBoard(x: 0, y: 0, width: 10_000, height: 10_000, cornerRadius: 2_000, stack: stack, holes: [.init(x: 1_500, y: 1_500, diameter: 200)])
        #expect(throws: LibraryError.self) { try PcbDocument.newBoard(width: 10, height: 10, stack: PcbLayerStack(properties: [:])) }
        #expect(throws: LibraryError.self) { try PcbDocument.newBoard(width: 10, height: 10, stack: stack, holes: [.init(x: 1, y: 1, diameter: 0)]) }
        #expect(throws: LibraryError.self) { try PcbDocument.newBoard(x: 0, y: 0, width: 1000, height: 1000, stack: stack, holes: [.init(x: 5000, y: 500, diameter: 100)]) }
        #expect(throws: LibraryError.self) { try PcbDocument.newBoard(x: 0, y: 0, width: 1000, height: 1000, stack: stack, holes: [.init(x: 10, y: 500, diameter: 100)]) }
        #expect(throws: LibraryError.self) { try PcbDocument.newBoard(width: 1000, height: 1000, stack: stack, edgeClearance: -1) }
        #expect(throws: LibraryError.self) { try PcbDocument.newBoard(width: Int64.max, height: 1000, stack: stack) }
    }
}
