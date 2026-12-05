import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

/// `BoardDelta.applied` (PCB editor contracts C1): removals, then changes, then appends in order, with the refs the appends got;
/// each refusal leaves the board as it was (the delta is applied to a value).
@Suite struct BoardDeltaTests {
    static let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
    static func track(_ x: Int64, layer: PcbLayer = top, net: NetID? = nil) -> Track {
        Track(header: PrimitiveHeader(layer: layer, net: net), startX: x, startY: 0, endX: x + 100, endY: 0, width: 10)
    }

    static func pad(stack: UInt32? = nil) -> Pad {
        let shape = PadShape(shape: 1, sizeX: 50, sizeY: 50)
        return Pad(header: PrimitiveHeader(layer: multi), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 20, rotation: 0, plated: true, stackMode: 0, stack: stack)
    }

    /// Three tracks, a via, a text, a region with its shape twin and a net.
    static func board() -> (Board, NetID) {
        var board = Board()
        let gnd = board.nets.append(Net(name: "GND"))
        for x: Int64 in [0, 1000, 2000] { board.tracks.append(track(x, net: gnd)) }
        board.vias.append(Via.altiumDefault(x: 500, y: 500))
        board.texts.append(PcbText(header: PrimitiveHeader(layer: top), x: 0, y: 0, height: 100, strokeWidth: 10, rotation: 0, mirrored: false, kind: 0, font: "", text: "A", shortRecord: true))
        let contours = board.contours.append(outline: [ContourPoint(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 10, y: 10)])
        board.regions.append(Region(header: PrimitiveHeader(layer: top), kind: 0, contours: contours, layerByte: 1))
        let outline = board.shapeOutlines.append([ShapeVertex(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 10, y: 10), .init(x: 0, y: 0)])
        board.shapeBasedRegions.append(ShapeBasedRegion(header: PrimitiveHeader(layer: top), kind: 0, outline: outline, holes: contours.upperBound..<contours.upperBound, layerByte: 1))
        return (board, gnd)
    }

    /// ECO E2: nets added (slot `slotCount + i`, nameable by rows of the same delta), renamed, removed (refused while a row still
    /// names it), component fields, parameters and classes; `isEmpty` and Equatable see each field.
    @Test func ecoFields() throws {
        var (board, gnd) = Self.board()
        let vcc = board.nets.append(Net(name: "VCC"))
        let cid = board.components.append(Component(layer: Self.top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "SOIC", uniqueID: "A", sourceUniqueID: "\\A"))
        #expect(!BoardDelta(addedNets: ["X"]).isEmpty && !BoardDelta(classes: PcbClasses()).isEmpty && BoardDelta().isEmpty)
        #expect(BoardDelta(renamedNets: [0: "A"]) != BoardDelta(renamedNets: [0: "B"]))
        // Added net named by a changed row of the same delta; VCC renamed.
        let newNet = NetID(board.document, UInt32(board.nets.slotCount))!
        let moved = BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(Self.track(0, net: newNet))], addedNets: ["NEW"], renamedNets: [vcc.slot: "VDD"])
        let a = try moved.applied(to: board).board
        #expect(a.nets.ids.map { a.nets[$0]!.name } == ["GND", "VDD", "NEW"] && a.tracks[TrackID(board.document, 0)!]?.header.net == newNet)
        // GND removed while tracks still name it: refused; with every GND track no-net: applied.
        #expect(throws: CommandError.self) { try BoardDelta(removedNets: [gnd.slot]).applied(to: board) }
        let cleared = Dictionary(uniqueKeysWithValues: (0..<3).map { (PrimitiveRef(.tracks, UInt32($0)), LibraryPrimitive.track(Self.track(Int64($0) * 1000))) })
        let removed = try BoardDelta(changed: cleared, removedNets: [gnd.slot]).applied(to: board).board
        #expect(removed.nets.ids.map { removed.nets[$0]!.name } == ["VCC"])
        // A polygon still on GND refuses its removal even with the tracks cleared.
        var withPolygon = board
        withPolygon.polygons.append(Polygon(layer: Self.top, net: gnd, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: 0))
        #expect(throws: CommandError.self) { try BoardDelta(changed: cleared, removedNets: [gnd.slot]).applied(to: withPolygon) }
        // Component fields, parameters, classes.
        var c = board.components[cid]!
        c.sourceUniqueID = "\\B"; c.designator = "U2"
        var classes = PcbClasses()
        classes.netClasses = [.init(name: "PWR", members: ["VCC"])]
        let edited = try BoardDelta(changedComponents: [cid.slot: c], componentParameters: [cid.slot: ["Value": "1k"]], classes: classes).applied(to: board).board
        #expect(edited.components[cid] == c && edited.componentParameters[cid.slot] == ["Value": "1k"] && edited.classes == classes)
        #expect(try BoardDelta(componentParameters: [cid.slot: [:]]).applied(to: edited).board.componentParameters[cid.slot] == nil)
        #expect(throws: CommandError.self) { try BoardDelta(renamedNets: [99: "X"]).applied(to: board) }
    }

    /// The twin rule (DF-754): an added region appends its shape twin at the same slot (straight edges plus the closing copy,
    /// the region's holes); removing either twin removes both. A pad with its own stack (DF-751) appends the stack first.
    @Test func regionTwinsAndPadStacks() throws {
        let (board, _) = Self.board()
        let square = [SchematicPoint(x: 0, y: 20), .init(x: 10, y: 20), .init(x: 10, y: 30)], hole = [SchematicPoint(x: 2, y: 22), .init(x: 4, y: 22), .init(x: 4, y: 24)]
        let (added, refs) = try BoardDelta(added: [.init(.region(header: PrimitiveHeader(layer: Self.top), kind: 0, outline: square, holes: [hole]), like: PrimitiveRef(.regions, 0))]).applied(to: board)
        let region = try #require(added.regions[RegionID(board.document, 1)!]), shape = try #require(added.shapeBasedRegions[ShapeBasedRegionID(board.document, 1)!])
        #expect(refs == [PrimitiveRef(.regions, 1)] && region.layerByte == nil && shape.holes == region.contours.lowerBound + 1..<region.contours.upperBound && shape.holes.count == 1)
        #expect(added.shapeOutlines[shape.outline].map { [$0.x, $0.y] } == (square + [square[0]]).map { [$0.x, $0.y] })
        #expect(added.regions.source(of: RegionID(board.document, 1)!) == board.regions.source(of: RegionID(board.document, 0)!))
        for ref in [PrimitiveRef(.regions, 0), PrimitiveRef(.shapeBasedRegions, 0)] {
            let removed = try BoardDelta(removed: [ref]).applied(to: board).board
            #expect(removed.regions.count == 0 && removed.shapeBasedRegions.count == 0, "\(ref)")
        }
        let stack = PadStack(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 1, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [], roundedRectangle: false,
                             alternativeShape: [], cornerRadius: [], removed: [], entries: [])
        let (padded, padRefs) = try BoardDelta(added: [.init(.pad(Self.pad(stack: 7)), stack: stack), .init(.pad(Self.pad()))]).applied(to: board)
        #expect(padRefs == [PrimitiveRef(.pads, 0), PrimitiveRef(.pads, 1)] && padded.padStacks == [stack] && padded.pads[PadID(board.document, 0)!]?.stack == 0)
        #expect(board.padStacks.isEmpty, "the input version is untouched")
    }

    /// DF-833: the delta read off two versions carries the stack of a pad added with its own stack, so it applies on the old one.
    @Test func diffedDeltaCarriesAnAppendedPadStack() throws {
        let (board, _) = Self.board()
        let stack = PadStack(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 1, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [], roundedRectangle: false,
                             alternativeShape: [], cornerRadius: [], removed: [], entries: [])
        let new = try BoardDelta(added: [.init(.pad(Self.pad(stack: 0)), stack: stack), .init(.pad(Self.pad()))]).applied(to: board).board
        let delta = try #require(BoardDelta(from: board, to: new))
        #expect(delta.added.map(\.stack) == [stack, nil])
        // Applied on a fork of the old version, as an undo or redo applies it (the tables share their append storage).
        let (redone, refs) = try delta.applied(to: board.forked())
        #expect(redone.padStacks == [stack] && refs.count == 2)
        #expect(refs.map { redone.pads[PadID(board.document, $0.slot)!]?.stack } == [0, nil], "\(refs)")
    }

    /// The same on a board that already holds one stack: the added pad names stack index 1, the `Int(stack) >= old.padStacks.count` case.
    @Test func diffedDeltaCarriesASecondAppendedPadStack() throws {
        let (board, _) = Self.board()
        func stack(_ hole: UInt8) -> PadStack {
            PadStack(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: hole, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [], roundedRectangle: false,
                     alternativeShape: [], cornerRadius: [], removed: [], entries: [])
        }
        let (first, second) = (stack(1), stack(2))
        let old = try BoardDelta(added: [.init(.pad(Self.pad(stack: 0)), stack: first)]).applied(to: board).board
        let new = try BoardDelta(added: [.init(.pad(Self.pad(stack: 1)), stack: second)]).applied(to: old).board
        let delta = try #require(BoardDelta(from: old, to: new))
        #expect(delta.added.map(\.stack) == [second])
        let (redone, refs) = try delta.applied(to: old.forked())
        #expect(redone.padStacks == [first, second] && refs.count == 1)
        #expect(refs.map { redone.pads[PadID(board.document, $0.slot)!]?.stack } == [1], "\(refs)")
    }

    @Test func appliesRemovalsChangesAndAppendsInOrder() throws {
        let (board, _) = Self.board()
        let moved = Self.track(5000, layer: Self.bottom)
        let delta = BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(moved), PrimitiveRef(.texts, 0): .text(PcbText(header: PrimitiveHeader(layer: Self.top), x: 1, y: 1, height: 50, strokeWidth: 5, rotation: 0, mirrored: false, kind: 0, font: "", text: "B"))],
                               added: [.init(.track(Self.track(7000)), like: PrimitiveRef(.tracks, 2)), .init(.via(Via.altiumDefault(x: 9, y: 9))), .init(.text(PcbText(header: PrimitiveHeader(layer: Self.top), x: 2, y: 2, height: 50, strokeWidth: 5, rotation: 0, mirrored: false, kind: 0, font: "", text: "C", shortRecord: true)))],
                               removed: [PrimitiveRef(.tracks, 0), PrimitiveRef(.vias, 0)])
        #expect(!delta.isEmpty && delta.touched == [PrimitiveRef(.tracks, 0), PrimitiveRef(.vias, 0), PrimitiveRef(.tracks, 1), PrimitiveRef(.texts, 0), PrimitiveRef(.tracks, 2)])
        let (next, refs) = try delta.applied(to: board)
        #expect(refs == [PrimitiveRef(.tracks, 3), PrimitiveRef(.vias, 1), PrimitiveRef(.texts, 1)], "appends take the next slots in `added` order")
        #expect(next.tracks[TrackID(board.document, 0)!] == nil && next.vias[ViaID(board.document, 0)!] == nil, "removed")
        #expect(next.tracks[TrackID(board.document, 1)!] == moved && next.tracks[TrackID(board.document, 2)!] == board.tracks[TrackID(board.document, 2)!], "changed in place")
        #expect(next.tracks[TrackID(board.document, 3)!]?.startX == 7000 && next.vias[ViaID(board.document, 1)!]?.x == 9)
        // A text keeps the saved record's `shortRecord` on a change and gets a full record on an append.
        #expect(next.texts[TextID(board.document, 0)!]?.text == "B" && next.texts[TextID(board.document, 0)!]?.shortRecord == true)
        #expect(next.texts[TextID(board.document, 1)!]?.text == "C" && next.texts[TextID(board.document, 1)!]?.shortRecord == false)
        #expect(board.tracks.count == 3 && board.vias.count == 1, "the input version is untouched")
        #expect(next.isVersion(of: board) && next.changedSlots(from: board)?[.tracks] == SlotChanges(changed: [1], added: [3], removed: [0]))
        // On a fork the appends take private slots: the document's next slot stays free (the apply above took the document's).
        var (fresh, _) = Self.board()
        let (fork, previewRefs) = try delta.applied(to: fresh.forked())
        #expect(previewRefs == refs && fresh.tracks.append(Self.track(1)).slot == 3 && fork.tracks.count == 3)
        #expect(try BoardDelta().applied(to: board).refs.isEmpty && BoardDelta().isEmpty)
    }

    @Test func refusals() throws {
        let (board, _) = Self.board()
        func refuses(_ delta: BoardDelta, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(throws: CommandError.self, "\(label)", sourceLocation: sourceLocation) { try delta.applied(to: board) }
        }
        refuses(BoardDelta(removed: [PrimitiveRef(.tracks, 9)]), "a dead ref removed")
        refuses(BoardDelta(changed: [PrimitiveRef(.tracks, 9): .track(Self.track(1))]), "a dead ref changed")
        refuses(BoardDelta(added: [.init(.track(Self.track(1)), like: PrimitiveRef(.tracks, 9))]), "a dead `like`")
        refuses(BoardDelta(changed: [PrimitiveRef(.tracks, 1): .via(Via.altiumDefault())]), "a kind mismatch")
        refuses(BoardDelta(added: [.init(.track(Self.track(1)), like: PrimitiveRef(.vias, 0))]), "a `like` of another kind")
        refuses(BoardDelta(added: [.init(.node(SchematicNode(recordKind: 1, content: .container)))]), "a node row added")
        refuses(BoardDelta(changed: [PrimitiveRef(.tracks, 1): .node(SchematicNode(recordKind: 1, content: .container))]), "a node row changed")
        let foreign = Board()
        let other = NetID(foreign.document, 0)!
        refuses(BoardDelta(added: [.init(.track(Self.track(1, net: other)))]), "a header naming another document, added")
        refuses(BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(Self.track(1, net: other))]), "a header naming another document, changed")
        let square = [SchematicPoint(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 10, y: 10)]
        var twinless = Board()
        twinless.regions.append(Region(header: PrimitiveHeader(layer: Self.top), kind: 0, contours: twinless.contours.append(outline: [ContourPoint(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 10, y: 10)])))
        for delta in [BoardDelta(added: [.init(.region(header: PrimitiveHeader(layer: Self.top), kind: 0, outline: square, holes: []))]), BoardDelta(removed: [PrimitiveRef(.regions, 0)])] {
            #expect(throws: CommandError.self, "a region added or removed beside a table without its twins") { try delta.applied(to: twinless) }
        }
        refuses(BoardDelta(added: [.init(.pad(Self.pad(stack: 0)))]), "a pad naming no stack")
        // A region change is allowed: new contours in the pool, the saved layer byte kept.
        let changed = try BoardDelta(changed: [PrimitiveRef(.regions, 0): .region(header: PrimitiveHeader(layer: Self.bottom), kind: 0, outline: square, holes: [])]).applied(to: board).board
        let region = try #require(changed.regions[RegionID(board.document, 0)!])
        #expect(region.header.layer == Self.bottom && region.layerByte == 1 && region.contours.lowerBound == 1 && changed.contours.count == 2)
        // Nothing is applied on a refusal: the delta is a value transform of the input version.
        #expect(board.tracks.count == 3 && board.regions.count == 1 && board.contours.count == 1)
    }

    /// DF-1232: `componentsRemoved` takes the component with every row it owns (one delta, slot dead, nothing shifts); undo (the
    /// input version) restores it; a removal that leaves an owned row, a dead or foreign id refuses; the diff names the component.
    @Test func aRemovedComponentTakesItsRows() throws {
        var (board, _) = Self.board()
        let u1 = board.components.append(Component(layer: Self.top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
        let u2 = board.components.append(Component(layer: Self.top, x: 0, y: 0, rotation: 0, designator: "U2", pattern: "P"))
        board.tracks.append(Track(header: PrimitiveHeader(layer: Self.top, component: u1), startX: 0, startY: 0, endX: 10, endY: 0, width: 10))
        board.tracks.append(Track(header: PrimitiveHeader(layer: Self.top, component: u2), startX: 0, startY: 0, endX: 10, endY: 0, width: 10))
        board.pads.append({ var p = Self.pad(); p.header.component = u1; return p }())
        let delta = try BoardDelta.componentsRemoved([u1], in: board)
        #expect(delta.removed == [PrimitiveRef(.tracks, 3), PrimitiveRef(.pads, 0)] && delta.removedComponents == [u1.slot])
        let removed = try delta.applied(to: board).board
        #expect(!removed.components.isLive(Int(u1.slot)) && removed.components[u2]?.designator == "U2" && removed.components.slotCount == 2)
        #expect(removed.tracks.count == 4 && removed.pads.count == 0 && removed.tracks.isLive(4) && board.components[u1] != nil && board.pads.count == 1, "undo keeps the input")
        #expect(BoardDelta(from: board, to: removed)?.removedComponents == [u1.slot] && ChangeSet(from: board, to: removed)?.removed.map(\.kind).contains("Component") == true)
        #expect(ChangeSet(from: removed, to: board)?.added.map(\.kind).contains("Component") == true)
        #expect(throws: CommandError.self) { try BoardDelta(removedComponents: [u1.slot]).applied(to: board) }
        #expect(throws: CommandError.self) { try delta.applied(to: removed) }
        #expect(throws: CommandError.self) { try BoardDelta.componentsRemoved([u1], in: removed) }
        #expect(throws: CommandError.self) { try BoardDelta.componentsRemoved([ComponentID(Board().document, 0)!], in: board) }
    }

    /// DF-1391: removing an arc removes the radial diameter dimensions (kind 10) naming it, in the same delta: another kind on
    /// the arc and a kind 10 on another arc stay; undo (the input version) keeps all; the saved file has the record gone.
    @Test func removingAnArcRemovesItsKind10Dimensions() async throws {
        let text = "|SELECTION=FALSE|OBJECTID=13|DIMENSIONKIND=10|DIMENSIONLAYER=MECHANICAL1|REFERENCES_COUNT=2|TEXTFORMAT=10|TEXTPRECISION=2|ARROWPOSITION=Inside"
            + "|X1=400mil|Y1=0mil|REFERENCE0POINTX=200mil|REFERENCE0POINTY=0mil|REFERENCE0OBJECTID=1|REFERENCE0PRIM=0|REFERENCE0ANCHOR=0|REFERENCE0OBJECTSTRING=Arc"
            + "|REFERENCE1POINTX=400mil|REFERENCE1POINTY=0mil|LINEWIDTH=10mil|EXTENSIONLINEWIDTH=3mil|EXTENSIONPICKGAP=10mil|EXTENSIONOFFSET=10mil"
            + "|ARROWLENGTH=100mil|ARROWSIZE=60mil|ARROWLINEWIDTH=3mil|TEXTHEIGHT=60mil|TEXTWIDTH=6mil|TEXTLINEWIDTH=6mil|TEXTGAP=10mil|TEXTPOSITION=Auto"
            + "|TEXTDIMENSIONUNIT=Mils|TEXT1X=300mil|TEXT1Y=100mil|TEXT1ANGLE=0|TEXT1MIRROR=FALSE|TEXTPREFIX=|TEXTSUFFIX=|FONT=DEFAULT|USETTFONTS=FALSE|BOLD=FALSE|ITALIC=FALSE|STYLE=None"
        func le(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } }
        func record(_ kind: Int, prim: Int) -> [UInt8] {
            let bytes = Array(text.replacingOccurrences(of: "DIMENSIONKIND=10", with: "DIMENSIONKIND=\(kind)").replacingOccurrences(of: "PRIM=0", with: "PRIM=\(prim)").utf8)
            return [UInt8(kind), 0] + le(bytes.count + 1) + bytes + [0]
        }
        // Slot 0: kind 10 on Arc(0); slot 1: another kind naming Arc(0); slot 2 (memory only, the writer refuses an arc nobody has): kind 10 on Arc(7).
        let data = PcbPrimitiveFixture.board(streams: [("Dimensions6/Header", le(2)), ("Dimensions6/Data", record(10, prim: 0) + record(1, prim: 0))], headers: true)
        let opened = try await PcbDocument(data: data)
        var board = opened.board
        var other = board.dimensionRecords[0]
        other = PCBDimensionRecord(slot: 2, prefix: other.prefix, properties: other.properties.map { $0.key == "REFERENCE0PRIM" ? .init(key: $0.key, value: Array("7".utf8)) : $0 }, values: other.values)
        let saveBoard = board
        board.dimensionRecords.append(other)
        let arc = PrimitiveRef(.arcs, 0)
        let (removed, _) = try BoardDelta(removed: [arc]).applied(to: board)
        #expect(removed.removedDimensions == [0] && removed.isDimensionLive(1) && removed.isDimensionLive(2) && removed.dimension(slot: 0) == nil)
        #expect(board.removedDimensions.isEmpty && board.dimension(slot: 0) != nil)
        #expect(BoardDelta(from: board, to: removed)?.removedDimensions == [0])
        #expect(ChangeSet(from: board, to: removed)?.removed.map(\.kind).contains("Dimension") == true)
        var d = opened
        d.board = try BoardDelta(removed: [arc]).applied(to: saveBoard).board
        let saved = try await PcbDocument(data: d.verifiedPreservingData(), document: board.document).board
        #expect(saved.dimensionRecords.count == 1 && saved.arcs.ids.map { $0 }.isEmpty)
    }

    /// DF-1232: a removed dimension's slot goes dead (no record shifts, its geometry leaves `dimensions`), the input version (undo)
    /// keeps it, a second removal refuses, and the diff of the two versions carries it (`ChangeSet`: removed, then added on undo).
    @Test func aRemovedDimensionSlotGoesDeadWithoutShifting() throws {
        var board = Board()
        board.dimensionRecords = (0..<3).map { PCBDimensionRecord(slot: $0, prefix: 1, properties: [], values: .init()) }
        board.dimensions = [0, 1, 2].map { PCBDimension(layer: Self.top, lines: [], text: "\($0)", textPosition: .init(x: 0, y: 0), textHeight: 1, textWidth: 1, textAngle: 0, mirrored: false, slot: $0) }
        let removed = try BoardDelta(removedDimensions: [1]).applied(to: board).board
        #expect(removed.removedDimensions == [1] && !removed.isDimensionLive(1) && removed.isDimensionLive(2) && removed.dimensionRecords == board.dimensionRecords)
        #expect(removed.dimensions.map(\.slot) == [0, 2] && removed.dimension(slot: 2)?.text == "2" && removed.dimension(slot: 1) == nil)
        #expect(board.isDimensionLive(1) && board.dimensions.count == 3)
        #expect(throws: CommandError.self) { try BoardDelta(removedDimensions: [1]).applied(to: removed) }
        #expect(throws: CommandError.self) { try BoardDelta(removedDimensions: [3]).applied(to: board) }
        #expect(BoardDelta(from: board, to: removed)?.removedDimensions == [1] && !BoardDelta(removedDimensions: [1]).isEmpty)
        #expect(ChangeSet(from: board, to: removed)?.removed.map(\.kind) == ["Dimension"] && ChangeSet(from: removed, to: board)?.added.map(\.slot) == [1])
    }

    /// pcb-paste C1: an added polygon lands at the next slot with its outline and clone source (`Board.placedPolygons`); the
    /// version before it does not hold it (undo); `init(from:to:)` carries it (a redo's live check); under three vertices or a net
    /// of no live slot refuses.
    @Test func addedPolygons() throws {
        var (board, gnd) = Self.board()
        let outline = [ShapeVertex(x: 0, y: 0), .init(x: 100, y: 0), .init(x: 100, y: 100), .init(x: 0, y: 0)]
        let source = Polygon(layer: Self.top, net: gnd, name: "GND", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 10, shelved: false,
                             outline: board.shapeOutlines.append(outline), pourIndex: 1)
        board.polygons.append(source)
        var row = source; row.name = "GND_1"; row.pourIndex = 2
        let moved = BoardDelta.translated(outline, by: 50, 0)
        let placed = PlacedPolygon(record: Data([1, 2, 3]), row: source, outline: outline)
        var delta = BoardDelta()
        #expect(delta.isEmpty)
        delta.addedPolygons = [BoardDelta.AddedPolygon(row, outline: moved, placed: placed)]
        #expect(!delta.isEmpty)
        let after = try delta.applied(to: board).board
        let id = PolygonID(after.document, 1)!
        let pasted = try #require(after.polygons[id])
        #expect(pasted.name == "GND_1" && pasted.pourIndex == 2 && pasted.net == gnd && Array(after.shapeOutlines[pasted.outline]) == moved)
        #expect(moved.map(\.x) == [50, 150, 150, 50] && after.placedPolygons[1] == placed && board.polygons[id] == nil)
        let carried = try #require(BoardDelta(from: board, to: after))
        #expect(carried.addedPolygons.count == 1 && carried.addedPolygons[0].outline == moved && carried.addedPolygons[0].placed == placed)
        let redone = try carried.applied(to: board).board   // the document's slot counter has run on: the next slot
        #expect(redone.polygons.ids.compactMap { redone.polygons[$0]?.name } == ["GND", "GND_1"])
        delta.addedPolygons[0].outline = Array(moved.prefix(2))
        #expect(throws: CommandError.self) { try delta.applied(to: board) }
        delta.addedPolygons[0].outline = moved; delta.addedPolygons[0].row.net = NetID(board.document, 9)
        #expect(throws: CommandError.self) { try delta.applied(to: board) }
    }

    /// DF-1500: `mirrored(_:about:)` on an outline with a counter-clockwise corner arc, a clockwise half circle and its closing copy,
    /// and on a full circle: centres reflected, sweeps mapped, each arc vertex at one end of its arc and the next corner at the
    /// other, turning the other way (`arcSweep` negated); the flattened ring (`PcbPour.outlineRing`, which takes an arc only when
    /// its ends match) is the original's reflected; mirrored twice it is the original.
    @Test func mirroringAPolygonOutlineWithArcs() {
        let pivot = SchematicPoint(x: 300_000, y: 0)
        let v0 = ShapeVertex(x: 0, y: 0)
        let shape = [v0, .init(x: 800_000, y: 0, isArc: true, centerX: 800_000, centerY: 200_000, radius: 200_000, startAngle: 270, endAngle: 360),
                     .init(x: 1_000_000, y: 200_000), .init(x: 1_000_000, y: 1_000_000, isArc: true, centerX: 500_000, centerY: 1_000_000, radius: 500_000, startAngle: 180, endAngle: 360),
                     .init(x: 0, y: 1_000_000), v0]
        let start = ShapeVertex(x: 1_000_000, y: 0, isArc: true, centerX: 500_000, centerY: 0, radius: 500_000, startAngle: 0, endAngle: 360)
        for outline in [shape, [start, start]] {
            let m = BoardDelta.mirrored(outline, about: pivot)
            #expect(BoardDelta.mirrored(m, about: pivot) == outline && m.first == m.last)
            let corners = outline.count - 1
            for k in 0..<corners where outline[k].isArc {
                let a = m[k], next = m[(k + 1) % corners], r = Double(a.radius)
                #expect(a.centerX == 2 * pivot.x - outline[k].centerX && a.centerY == outline[k].centerY && a.radius == outline[k].radius)
                func at(_ degrees: Double) -> (Double, Double) { (Double(a.centerX) + r * cos(degrees * .pi / 180), Double(a.centerY) + r * sin(degrees * .pi / 180)) }
                func on(_ v: ShapeVertex, _ degrees: Double) -> Bool { let (x, y) = at(degrees); return hypot(x - Double(v.x), y - Double(v.y)) < 1 }
                let full = a.endAngle - a.startAngle >= 360
                #expect((on(a, a.startAngle) && on(next, a.endAngle)) || (on(a, a.endAngle) && on(next, a.startAngle)), "\(a) \(next)")
                #expect(BoardDelta.arcSweep(a) == (full ? BoardDelta.arcSweep(outline[k]) : BoardDelta.arcSweep(outline[k]).map { -$0 }), "\(a)")
            }
            let ring = PcbPour.outlineRing(outline, tol: 1_000), mirroredRing = PcbPour.outlineRing(m, tol: 1_000)
            #expect(ring.count > corners + 4 && mirroredRing.count == ring.count, "\(ring.count) \(mirroredRing.count)")
            #expect(mirroredRing.allSatisfy { p in ring.contains { abs($0.x - (2 * pivot.x - p.x)) <= 1 && abs($0.y - p.y) <= 1 } })
        }
    }
}
