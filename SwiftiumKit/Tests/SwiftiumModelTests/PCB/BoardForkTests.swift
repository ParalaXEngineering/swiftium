import Testing
@testable import SwiftiumModel

/// `Board.forked()` (PCB editor contracts C2): a preview copy whose appends, in all 13 tables, take private slots, so the
/// document's next slots stay unused while the fork still compares as a version.
@Test func aForkedBoardAppendsIntoPrivateSlotsInEveryTable() throws {
    var board = Board()
    let top = PcbLayer(0x0100_0001), h = PrimitiveHeader(layer: top)
    _ = board.tracks.append(Track(header: h, startX: 0, startY: 0, endX: 10, endY: 0, width: 1))
    _ = board.nets.append(Net(name: "GND"))
    let fork = board.forked()
    var preview = fork
    let shape = PadShape(shape: 1, sizeX: 10, sizeY: 10)
    // One append per table in the fork, then one in the document: each table hands the document the slot the fork took.
    let forked: [UInt32] = [
        preview.tracks.append(Track(header: h, startX: 0, startY: 0, endX: 1, endY: 1, width: 1)).slot,
        preview.arcs.append(Arc(header: h, centerX: 0, centerY: 0, radius: 5, startAngle: 0, endAngle: 90, width: 1)).slot,
        preview.pads.append(Pad(header: h, designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0)).slot,
        preview.vias.append(Via.altiumDefault()).slot,
        preview.fills.append(Fill(header: h, x1: 0, y1: 0, x2: 1, y2: 1, rotation: 0)).slot,
        preview.regions.append(Region(header: h, kind: 0, contours: 0..<0)).slot,
        preview.shapeBasedRegions.append(ShapeBasedRegion(header: h, kind: 0, outline: 0, holes: 0..<0)).slot,
        preview.texts.append(PcbText(header: h, x: 0, y: 0, height: 10, strokeWidth: 1, rotation: 0, mirrored: false, kind: 0, font: "", text: "A")).slot,
        preview.bodies.append(ComponentBody(header: h, contours: 0..<0, standoffHeight: 0, overallHeight: 0)).slot,
        preview.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P")).slot,
        preview.nets.append(Net(name: "VCC")).slot,
        preview.layers.append(BoardLayer(layer: top, name: "Top")).slot,
        preview.polygons.append(Polygon(layer: top, net: nil, name: "", isSplitPlane: false, hatchStyle: "", trackWidth: 0, shelved: false, outline: 0)).slot,
    ]
    var document = board
    let taken: [UInt32] = [
        document.tracks.append(Track(header: h, startX: 0, startY: 0, endX: 2, endY: 2, width: 1)).slot,
        document.arcs.append(Arc(header: h, centerX: 0, centerY: 0, radius: 5, startAngle: 0, endAngle: 90, width: 1)).slot,
        document.pads.append(Pad(header: h, designator: "2", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0)).slot,
        document.vias.append(Via.altiumDefault()).slot,
        document.fills.append(Fill(header: h, x1: 0, y1: 0, x2: 1, y2: 1, rotation: 0)).slot,
        document.regions.append(Region(header: h, kind: 0, contours: 0..<0)).slot,
        document.shapeBasedRegions.append(ShapeBasedRegion(header: h, kind: 0, outline: 0, holes: 0..<0)).slot,
        document.texts.append(PcbText(header: h, x: 0, y: 0, height: 10, strokeWidth: 1, rotation: 0, mirrored: false, kind: 0, font: "", text: "B")).slot,
        document.bodies.append(ComponentBody(header: h, contours: 0..<0, standoffHeight: 0, overallHeight: 0)).slot,
        document.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U2", pattern: "P")).slot,
        document.nets.append(Net(name: "VCC")).slot,
        document.layers.append(BoardLayer(layer: top, name: "Top")).slot,
        document.polygons.append(Polygon(layer: top, net: nil, name: "", isSplitPlane: false, hatchStyle: "", trackWidth: 0, shelved: false, outline: 0)).slot,
    ]
    #expect(forked == taken, "the document's next slot is the one the fork took")
    #expect(forked == [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0])
    #expect(preview.isVersion(of: board) && document.isVersion(of: board), "forks and later versions compare as versions")
    // A fork starts at the document's next slot, which every version shares (the document took slot 1 above); its rows are its own.
    var again = board.forked()
    #expect(again.tracks.append(Track(header: h, startX: 0, startY: 0, endX: 3, endY: 3, width: 1)).slot == 2)
    #expect(preview.tracks.count == 2 && board.tracks.count == 1 && document.tracks[TrackID(board.document, 1)!]?.endX == 2)
    #expect(preview.tracks.slotsThatMayDiffer(from: document.tracks) == [1], "the slot both took is a candidate")
}
