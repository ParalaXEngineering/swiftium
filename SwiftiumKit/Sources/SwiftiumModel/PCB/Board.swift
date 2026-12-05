import Foundation
// The PCB tables of one board version (Architecture 3.3, 3.4). Fields not listed here stay
// in each row's source record bytes; decoders add columns as the model learns them.

/// A layer by its V7 saved id, e.g. `0x01000001` Top Layer.
public struct PcbLayer: Hashable, Codable, Sendable {
    public var rawValue: UInt32
    public init(_ rawValue: UInt32) { self.rawValue = rawValue }
}

public typealias TrackID = ID<Track>
public typealias ArcID = ID<Arc>
public typealias PadID = ID<Pad>
public typealias ViaID = ID<Via>
public typealias FillID = ID<Fill>
public typealias RegionID = ID<Region>
public typealias ShapeBasedRegionID = ID<ShapeBasedRegion>
public typealias TextID = ID<PcbText>
public typealias ComponentBodyID = ID<ComponentBody>
public typealias ComponentID = ID<Component>
public typealias NetID = ID<Net>
public typealias LayerID = ID<BoardLayer>
public typealias PolygonID = ID<Polygon>

/// One version of a board: a value. Copies share every page; editing a row copies only
/// the pages it changes.
public struct Board: Sendable {
    public let document: DocumentID
    public var tracks: Table<TrackColumns>
    public var arcs: Table<ArcColumns>
    public var pads: Table<PadColumns>
    public var vias: Table<ViaColumns>
    public var fills: Table<FillColumns>
    /// `Regions6`: plain-vertex regions, exact fractional outlines (pour pieces).
    public var regions: Table<RegionColumns>
    /// `ShapeBasedRegions6`: the same regions in the same order, outlines with arcs.
    public var shapeBasedRegions: Table<ShapeBasedRegionColumns>
    public var texts: Table<TextColumns>
    public var bodies: Table<ComponentBodyColumns>
    public var components: Table<ComponentColumns>
    public var nets: Table<NetColumns>
    public var layers: Table<LayerColumns>
    public var polygons: Table<PolygonColumns>
    /// Outlines of regions, region holes and bodies.
    public var contours = ContourPool()
    /// Outlines of shape-based regions and polygons.
    public var shapeOutlines = ShapeOutlinePool()
    /// Per-layer pad data; pads with equal data share one (Architecture 3.3).
    public var padStacks: [PadStack] = []
    /// Base component parameters from PrimitiveParameters, keyed by the Components6 slot.
    public var componentParameters: [UInt32: [String: String]] = [:]
    /// eco-place E3 P4: the bodies placed with a footprint, by `bodies` slot (the writer appends their records); empty when read.
    public var placedBodies: [UInt32: PlacedBody] = [:]
    /// pcb-paste C1: the polygons pasted on the canvas, by `polygons` slot (the writer clones their records); empty when read.
    public var placedPolygons: [UInt32: PlacedPolygon] = [:]
    /// pcb-paste C2: the Components6 record (length-prefixed) each component pasted on the canvas clones, by `components` slot
    /// (the writer patches it instead of an ECO placement's template); empty when read.
    public var placedComponentRecords: [UInt32: Data] = [:]
    /// t21-ecofirst: pad records by `pads` slot: on a PcbLib footprint board (`PcbLibrary.footprint`) each pad's own record, on a
    /// board each pad placed from one (`BoardDelta.applied`), which the writer clones when the board has no pad of its form; empty when read.
    public var padRecords: [UInt32: PadRecord] = [:]
    /// B1929: text records by `texts` slot, as `padRecords`: a placed framed or inverted text clones its own (its box bytes).
    public var textRecords: [UInt32: TextRecord] = [:]
    /// The decoded geometry of the supported dimension kinds, in record order (`PCBDimension.slot` names each one's record).
    public var dimensions: [PCBDimension] = []
    /// The decoded geometry of the dimension at record `slot` (`dimensions` ascend by slot: binary search), nil when not decoded.
    public func dimension(slot: UInt32) -> PCBDimension? { dimensionIndex(slot: slot).map { dimensions[$0] } }
    /// The index in `dimensions` of the dimension at record `slot` (binary search), nil when not decoded.
    public func dimensionIndex(slot: UInt32) -> Int? {
        var low = 0, high = dimensions.count
        while low < high {
            let mid = (low + high) / 2
            if dimensions[mid].slot < slot { low = mid + 1 } else { high = mid }
        }
        return low < dimensions.count && dimensions[low].slot == slot ? low : nil
    }
    /// Every `Dimensions6` record, decoded or not, at its slot.
    public var dimensionRecords: [PCBDimensionRecord] = []
    /// DF-1232: the record slots an edit removed (`BoardDelta.removedDimensions`): dead slots, their record kept so no other slot
    /// shifts; their geometry is gone from `dimensions`. The writer drops their records (gate `savesDimensionRemovals`).
    public var removedDimensions: Set<UInt32> = []
    /// Whether a record is at `slot` and not removed.
    public func isDimensionLive(_ slot: UInt32) -> Bool { dimensionRecords.indices.contains(Int(slot)) && !removedDimensions.contains(slot) }
    /// Document-local font files from `EmbeddedFonts6`, never registered system-wide.
    public var embeddedFonts: [PCBEmbeddedFont] = []
    public var embeddedFontIssues: [String] = []
    public var dimensionIssues: [String] = []
    public var planeRules: [PCBPlaneRule] = []
    public var planeIssues: [String] = []
    /// Regions6 / ShapeBasedRegions6 slots saved with `ISBOARDCUTOUT=TRUE`: they cut the board shape and are never artwork.
    public var boardCutoutRegions: Set<UInt32> = [], boardCutoutShapeRegions: Set<UInt32> = []
    /// Restriction bits of the saved keep-outs, read only: by kind ("Track", "Arc", "Fill", "Region",
    /// "ShapeBasedRegion"), then slot. A keep-out without a row (drawn here, or an unreadable value) has unknown restrictions.
    public var keepoutRestrictions: [String: [UInt32: UInt8]] = [:]
    /// `WaivedViolations` records in file order: violations Altium's DRC does not report. Edited only through
    /// `PcbConstraintEdit.waive` and `.unwaive` (drc-final W2), which write the records.
    public var waivedViolations: [PCBWaivedViolation] = []
    /// drc-view U4: the `Design Rule Checker Options6` Rules To Check lists, read only.
    public var rulesToCheck = PcbRulesToCheck()
    public var maskRules: [PCBMaskRule] = []
    public var maskIssues: [String] = []
    public var primitiveMasks: [String: [UInt32: PCBPrimitiveMask]] = [:]
    /// CustomMaskShapes entries, by Pads6 slot. Sizes are absolute, independent of pad expansion.
    public var customMaskShapes: [UInt32: [PadStackEntry]] = [:]
    /// The layer the file was last edited on (Board6 `CFG2D.CURRENTLAYER`, view state): a viewer's initial current layer.
    public var currentLayer: PcbLayer?
    /// The file's last 2D view (Board6 `VP.LX/LY/HX/HY` in ticks, `TOGGLELAYERS` as the legacy layers 1...82 it hid; view
    /// state): a viewer's first camera and hidden layers.
    public var viewport: ChangeSet.Bounds?
    public var hiddenLayers: Set<PcbLayer>?
    /// Board6 `DISPLAYUNIT`: true metric (0), false imperial (1), nil absent or another value. The
    /// unit a plain number compared with a length keyword is read in (AsMM / AsMils row).
    public var displayMetric: Bool?
    /// Board6 `SNAPGRIDSIZE` (else `SNAPGRIDSIZEX`, plain 1/10000 mil reals = ticks): the file's snap grid,
    /// the grid a board tab opens with; nil absent or invalid. Read only: the writer never touches it.
    public var snapGridSize: Double?
    /// Board6 layer stack and Rules6 design rules of a binary PcbDoc (raw keys kept), decoded once, on first read
    /// (`decodeLater`). Other boards (ASCII, PcbLib, synthetic) have neither record, as these defaults say.
    public var layerStack: PcbLayerStack {
        get { deferredLayerStack.value }
        set { deferredLayerStack = Deferred(value: newValue) }
    }
    public var rules: PcbRules {
        get {
            var rules = deferredRules.value
            for i in rules.rules.indices {
                guard let id = rules.rules[i].impedanceProfileID else { continue }
                rules.rules[i].impedanceProfileDisplayName = layerStack.impedanceProfiles.first {
                    $0.id?.trimmingCharacters(in: CharacterSet(charactersIn: "{} ")).lowercased()
                        == id.trimmingCharacters(in: CharacterSet(charactersIn: "{} ")).lowercased()
                }?.displayName
            }
            return rules
        }
        set { deferredRules = Deferred(value: newValue) }
    }
    private var deferredLayerStack = Deferred(value: PcbLayerStack(source: nil, layers: [], drillPairs: [], raw: [], issues: ["No Board6 record."]))
    private var deferredRules = Deferred(value: PcbRules(rules: [], issues: ["No Rules6 stream."]))

    /// Saved net/component/pair classes and differential pairs, decoded once on first read.
    public var classes: PcbClasses {
        get { deferredClasses.value }
        set { deferredClasses = Deferred(value: newValue) }
    }
    private var deferredClasses = Deferred(value: PcbClasses())

    /// The importer's decoders of `layerStack`, `rules` and `classes`, run on their first read.
    public mutating func decodeLater(layerStack: @escaping @Sendable () -> PcbLayerStack, rules: @escaping @Sendable () -> PcbRules,
                                     classes: @escaping @Sendable () -> PcbClasses = { PcbClasses() }) {
        deferredLayerStack = Deferred(layerStack)
        deferredRules = Deferred(rules)
        deferredClasses = Deferred(classes)
    }

    public init(document: DocumentID = DocumentID()) {
        self.document = document
        tracks = Table(document: document)
        arcs = Table(document: document)
        pads = Table(document: document)
        vias = Table(document: document)
        fills = Table(document: document)
        regions = Table(document: document)
        shapeBasedRegions = Table(document: document)
        texts = Table(document: document)
        bodies = Table(document: document)
        components = Table(document: document)
        nets = Table(document: document)
        layers = Table(document: document)
        polygons = Table(document: document)
    }
}

/// One `WaivedViolations` record: a violation of one rule by these objects that Altium's DRC does not report.
public struct PCBWaivedViolation: Hashable, Sendable {
    /// `RULEINDEX`, the Rules6 record position (`PcbRules.Rule.index`); nil when unreadable.
    public var rule: Int?
    /// `PRIM<i>KIND` and `PRIM<i>INDEX` from 1 on, in saved order; nil when a pair is unreadable or there is none.
    public var objects: [Object]?
    public struct Object: Hashable, Sendable {
        /// The saved kind word (`Pad`, `Via`, `Track`, `Arc`, `PolyRegion`, `Poly`, `Net`, `Board`, ...).
        public var kind: String
        /// The record slot in that kind's stream (`PolyRegion`: ShapeBasedRegions6).
        public var index: UInt32
        public init(kind: String, index: UInt32) { self.kind = kind; self.index = index }
    }
    /// `CREATEDAT` (ISO 8601 UTC, `2023-07-17T10:20:26.853Z`), `AUTHORTITLE` (the user's name) and `COMMENT` as saved; nil when absent.
    public var createdAt: String?, author: String?, comment: String?
    public init(rule: Int?, objects: [Object]?, createdAt: String? = nil, author: String? = nil, comment: String? = nil) {
        self.rule = rule; self.objects = objects; self.createdAt = createdAt; self.author = author; self.comment = comment
    }
    /// `date` as Altium saves `CREATEDAT`: UTC with milliseconds.
    public static func createdAt(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt))
    }
}

// MARK: Common primitive header

/// The fields every binary primitive starts with.
public struct PrimitiveHeader: Hashable, Codable, Sendable {
    public var layer: PcbLayer
    /// Flags word; bit `0x0004` set means unlocked.
    public var flags: UInt16
    public var net: NetID?
    public var polygon: PolygonID?
    public var component: ComponentID?

    public init(
        layer: PcbLayer, flags: UInt16 = 0x000C, net: NetID? = nil, polygon: PolygonID? = nil,
        component: ComponentID? = nil
    ) {
        self.layer = layer
        self.flags = flags
        self.net = net
        self.polygon = polygon
        self.component = component
    }
}

public struct HeaderColumns: Sendable, Equatable {
    public private(set) var layer = Column<PcbLayer>()
    public private(set) var flags = Column<UInt16>()
    /// Reference slots; `UInt32.max` is none.
    public private(set) var net = Column<UInt32>()
    public private(set) var polygon = Column<UInt32>()
    public private(set) var component = Column<UInt32>()

    func row(at s: Int, document d: DocumentID) -> PrimitiveHeader {
        PrimitiveHeader(
            layer: layer[s], flags: flags[s], net: ID(d, net[s]), polygon: ID(d, polygon[s]),
            component: ID(d, component[s]))
    }

    mutating func store(_ h: PrimitiveHeader, at s: Int, document d: DocumentID) {
        layer.store(h.layer, at: s)
        flags.store(h.flags, at: s)
        net.store(slot(h.net, in: d), at: s)
        polygon.store(slot(h.polygon, in: d), at: s)
        component.store(slot(h.component, in: d), at: s)
    }
}

// MARK: Tracks

public struct Track: Hashable, Codable, Sendable {
    public var header: PrimitiveHeader
    public var startX, startY, endX, endY, width: Int64

    public init(header: PrimitiveHeader, startX: Int64, startY: Int64, endX: Int64, endY: Int64, width: Int64) {
        self.header = header
        self.startX = startX
        self.startY = startY
        self.endX = endX
        self.endY = endY
        self.width = width
    }
}

public struct TrackColumns: RowStorage, Equatable {
    public private(set) var header = HeaderColumns()
    public private(set) var startX = Column<Int64>(), startY = Column<Int64>()
    public private(set) var endX = Column<Int64>(), endY = Column<Int64>()
    public private(set) var width = Column<Int64>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> Track {
        Track(
            header: header.row(at: s, document: d), startX: startX[s], startY: startY[s], endX: endX[s],
            endY: endY[s], width: width[s])
    }

    public mutating func store(_ r: Track, at s: Int, document d: DocumentID) {
        header.store(r.header, at: s, document: d)
        startX.store(r.startX, at: s)
        startY.store(r.startY, at: s)
        endX.store(r.endX, at: s)
        endY.store(r.endY, at: s)
        width.store(r.width, at: s)
    }
}

// MARK: Arcs

public struct Arc: Hashable, Codable, Sendable {
    public var header: PrimitiveHeader
    public var centerX, centerY, radius, width: Int64
    /// Degrees counter-clockwise from +X, as stored.
    public var startAngle, endAngle: Double

    public init(
        header: PrimitiveHeader, centerX: Int64, centerY: Int64, radius: Int64, startAngle: Double,
        endAngle: Double, width: Int64
    ) {
        self.header = header
        self.centerX = centerX
        self.centerY = centerY
        self.radius = radius
        self.startAngle = startAngle
        self.endAngle = endAngle
        self.width = width
    }
}

public struct ArcColumns: RowStorage, Equatable {
    public private(set) var header = HeaderColumns()
    public private(set) var centerX = Column<Int64>(), centerY = Column<Int64>()
    public private(set) var radius = Column<Int64>(), width = Column<Int64>()
    public private(set) var startAngle = Column<Double>(), endAngle = Column<Double>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> Arc {
        Arc(
            header: header.row(at: s, document: d), centerX: centerX[s], centerY: centerY[s], radius: radius[s],
            startAngle: startAngle[s], endAngle: endAngle[s], width: width[s])
    }

    public mutating func store(_ r: Arc, at s: Int, document d: DocumentID) {
        header.store(r.header, at: s, document: d)
        centerX.store(r.centerX, at: s)
        centerY.store(r.centerY, at: s)
        radius.store(r.radius, at: s)
        width.store(r.width, at: s)
        startAngle.store(r.startAngle, at: s)
        endAngle.store(r.endAngle, at: s)
    }
}

// MARK: Pads

/// Size and shape of a pad on one part of its stack (shape codes:).
public struct PadShape: Hashable, Codable, Sendable {
    public var shape: UInt8
    public var sizeX, sizeY: Int64

    public init(shape: UInt8, sizeX: Int64, sizeY: Int64) {
        self.shape = shape
        self.sizeX = sizeX
        self.sizeY = sizeY
    }
}

/// t21-ecofirst (`Board.padRecords`, `Board.textRecords`): a PcbLib primitive's record (length-prefixed sub-blocks, as stored) and
/// the row read from it.
public struct PrimitiveRecord<Row: Sendable & Equatable>: Sendable, Equatable {
    public var bytes: Data
    public var row: Row
    public init(bytes: Data, row: Row) { self.bytes = bytes; self.row = row }
}
public typealias PadRecord = PrimitiveRecord<Pad>
public typealias TextRecord = PrimitiveRecord<PcbText>

public struct Pad: Hashable, Codable, Sendable {
    public var header: PrimitiveHeader
    public var designator: String
    public var x, y: Int64
    public var top, middle, bottom: PadShape
    /// 0 for SMD pads.
    public var holeSize: Int64
    /// Degrees counter-clockwise, as stored.
    public var rotation: Double
    public var plated: Bool
    /// 0 simple, 1 top-middle-bottom, 2 full stack.
    public var stackMode: UInt8
    /// Index into `Board.padStacks`; nil when the pad has no per-layer data (round hole).
    public var stack: UInt32?
    public var mask: PCBMaskSettings?

    public init(
        header: PrimitiveHeader, designator: String, x: Int64, y: Int64, top: PadShape, middle: PadShape,
        bottom: PadShape, holeSize: Int64, rotation: Double, plated: Bool, stackMode: UInt8, stack: UInt32? = nil, mask: PCBMaskSettings? = nil
    ) {
        self.header = header
        self.designator = designator
        self.x = x
        self.y = y
        self.top = top
        self.middle = middle
        self.bottom = bottom
        self.holeSize = holeSize
        self.rotation = rotation
        self.plated = plated
        self.stackMode = stackMode
        self.stack = stack
        self.mask = mask
    }
}

/// Per-layer pad data, sub-block 6 of a pad record, as stored.
/// Copper slot arrays have 32 entries: 0 Top, 1-30 Mid 1-30, 31 Bottom.
public struct PadStack: Hashable, Codable, Sendable {
    /// Mid 1-29 size and shape (29 entries).
    public var innerSizeX, innerSizeY: [Int64]
    public var innerShape: [UInt8]
    /// 0 round, 1 square, 2 slot.
    public var holeShape: UInt8
    public var slotLength: Int64
    /// Degrees, as stored.
    public var slotRotation: Double
    /// Pad centre offset from the hole centre per copper slot.
    public var offsetX, offsetY: [Int64]
    public var roundedRectangle: Bool
    /// Shape per copper slot (9 = rounded rectangle) and corner radius in percent.
    public var alternativeShape, cornerRadius: [UInt8]
    /// Pad removed per copper slot; empty when the block predates the map.
    public var removed: [Bool]
    /// Full-stack entries; the first usually has layer `0x01800004` (whole stack).
    public var entries: [PadStackEntry]

    public init(
        innerSizeX: [Int64], innerSizeY: [Int64], innerShape: [UInt8], holeShape: UInt8, slotLength: Int64,
        slotRotation: Double, offsetX: [Int64], offsetY: [Int64], roundedRectangle: Bool, alternativeShape: [UInt8],
        cornerRadius: [UInt8], removed: [Bool], entries: [PadStackEntry]
    ) {
        self.innerSizeX = innerSizeX
        self.innerSizeY = innerSizeY
        self.innerShape = innerShape
        self.holeShape = holeShape
        self.slotLength = slotLength
        self.slotRotation = slotRotation
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.roundedRectangle = roundedRectangle
        self.alternativeShape = alternativeShape
        self.cornerRadius = cornerRadius
        self.removed = removed
        self.entries = entries
    }
}

/// One full-stack entry: size and shape of the pad on `layer`.
public struct PadStackEntry: Hashable, Codable, Sendable {
    public var layer: PcbLayer
    public var shape: UInt8
    public var sizeX, sizeY: Int64
    /// Percent of half the smaller side.
    public var cornerRadius: UInt8

    public init(layer: PcbLayer, shape: UInt8, sizeX: Int64, sizeY: Int64, cornerRadius: UInt8) {
        self.layer = layer
        self.shape = shape
        self.sizeX = sizeX
        self.sizeY = sizeY
        self.cornerRadius = cornerRadius
    }
}

// ponytail: per-row Strings; intern them in a string pool (Architecture 3.3) if import time
// or memory shows them.
public struct PadColumns: RowStorage, Equatable {
    public private(set) var header = HeaderColumns()
    public private(set) var designator = Column<String>()
    public private(set) var x = Column<Int64>(), y = Column<Int64>()
    public private(set) var top = Column<PadShape>(), middle = Column<PadShape>(), bottom = Column<PadShape>()
    public private(set) var holeSize = Column<Int64>()
    public private(set) var rotation = Column<Double>()
    public private(set) var plated = Column<Bool>()
    public private(set) var stackMode = Column<UInt8>()
    public private(set) var stack = Column<UInt32?>()
    public private(set) var mask = Column<PCBMaskSettings?>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> Pad {
        Pad(
            header: header.row(at: s, document: d), designator: designator[s], x: x[s], y: y[s], top: top[s],
            middle: middle[s], bottom: bottom[s], holeSize: holeSize[s], rotation: rotation[s], plated: plated[s],
            stackMode: stackMode[s], stack: stack[s], mask: mask[s])
    }

    public mutating func store(_ r: Pad, at s: Int, document d: DocumentID) {
        header.store(r.header, at: s, document: d)
        designator.store(r.designator, at: s)
        x.store(r.x, at: s)
        y.store(r.y, at: s)
        top.store(r.top, at: s)
        middle.store(r.middle, at: s)
        bottom.store(r.bottom, at: s)
        holeSize.store(r.holeSize, at: s)
        rotation.store(r.rotation, at: s)
        plated.store(r.plated, at: s)
        stackMode.store(r.stackMode, at: s)
        stack.store(r.stack, at: s)
        mask.store(r.mask, at: s)
    }
}

// MARK: Vias

public struct Via: Hashable, Codable, Sendable {
    public var header: PrimitiveHeader
    public var x, y, diameter, holeSize: Int64
    public var startLayer, endLayer: PcbLayer
    public var mask: PCBMaskSettings?
    /// Non-simple native diameter stack mode; nil is simple, including older records without the field.
    public var nativeStackMode: UInt8?
    /// Lands removed per copper slot, bit 0 Top, 1-30 Mid-Layer 1-30, 31 Bottom (Vias6 @209, ASCII `REMOVEDPADS`); nil when the
    /// record saves no map (Vias6 records shorter than 241 bytes, an unreadable ASCII value).
    public var removedLands: UInt32?
    /// Diameter per copper slot as saved (Vias6 @75, 32 coords: 0 Top, 1-30 Mid-Layer 1-30, 31 Bottom), read when `nativeStackMode` is
    /// set; nil for a simple via. Read-only: the 2D scene and the writers keep using `diameter`.
    public var layerDiameters: [Int64]?
    public var diameterApproximation: String? {
        nativeStackMode.map { "Via diameter stack mode \($0) is displayed using one uniform diameter; per-layer lands are not represented" }
    }

    /// Whether the land on copper `layer` is removed, nil when no map is saved. Layers without a slot (planes) have no removed land.
    public func landRemoved(on layer: PcbLayer) -> Bool? {
        guard let removedLands else { return nil }
        return Self.slot(layer).map { removedLands & 1 << $0 != 0 } ?? false
    }

    /// The `removedLands` bit of a signal layer: Top 0, Mid-Layer n n, Bottom 31.
    public static func slot(_ layer: PcbLayer) -> UInt32? {
        switch layer.rawValue {
        case 0x0100_0001...0x0100_001F: layer.rawValue - 0x0100_0001
        case 0x0100_FFFF: 31
        default: nil
        }
    }

    public init(
        header: PrimitiveHeader, x: Int64, y: Int64, diameter: Int64, holeSize: Int64, startLayer: PcbLayer,
        endLayer: PcbLayer, mask: PCBMaskSettings? = nil, nativeStackMode: UInt8? = nil, removedLands: UInt32? = 0, layerDiameters: [Int64]? = nil
    ) {
        self.header = header
        self.x = x
        self.y = y
        self.diameter = diameter
        self.holeSize = holeSize
        self.startLayer = startLayer
        self.endLayer = endLayer
        self.mask = mask
        self.nativeStackMode = nativeStackMode
        self.removedLands = removedLands
        self.layerDiameters = layerDiameters
    }

    private enum CodingKeys: String, CodingKey { case header, x, y, diameter, holeSize, startLayer, endLayer, mask, nativeStackMode, removedLands, layerDiameters }

    /// A missing `removedLands` key (JSON from before the field, a script's new via) is no land removed, as a new Altium via
    /// saves; an explicit null is a record without the map.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(header: try c.decode(PrimitiveHeader.self, forKey: .header), x: try c.decode(Int64.self, forKey: .x), y: try c.decode(Int64.self, forKey: .y),
                  diameter: try c.decode(Int64.self, forKey: .diameter), holeSize: try c.decode(Int64.self, forKey: .holeSize),
                  startLayer: try c.decode(PcbLayer.self, forKey: .startLayer), endLayer: try c.decode(PcbLayer.self, forKey: .endLayer),
                  mask: try c.decodeIfPresent(PCBMaskSettings.self, forKey: .mask), nativeStackMode: try c.decodeIfPresent(UInt8.self, forKey: .nativeStackMode),
                  removedLands: c.contains(.removedLands) ? try c.decodeIfPresent(UInt32.self, forKey: .removedLands) : 0,
                  layerDiameters: try c.decodeIfPresent([Int64].self, forKey: .layerDiameters))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(header, forKey: .header); try c.encode(x, forKey: .x); try c.encode(y, forKey: .y)
        try c.encode(diameter, forKey: .diameter); try c.encode(holeSize, forKey: .holeSize)
        try c.encode(startLayer, forKey: .startLayer); try c.encode(endLayer, forKey: .endLayer)
        try c.encodeIfPresent(mask, forKey: .mask); try c.encodeIfPresent(nativeStackMode, forKey: .nativeStackMode)
        try c.encode(removedLands, forKey: .removedLands); try c.encodeIfPresent(layerDiameters, forKey: .layerDiameters)
    }
}

public struct ViaColumns: RowStorage, Equatable {
    public private(set) var header = HeaderColumns()
    public private(set) var x = Column<Int64>(), y = Column<Int64>()
    public private(set) var diameter = Column<Int64>(), holeSize = Column<Int64>()
    public private(set) var startLayer = Column<PcbLayer>(), endLayer = Column<PcbLayer>()
    public private(set) var mask = Column<PCBMaskSettings?>()
    public private(set) var nativeStackMode = Column<UInt8?>()
    public private(set) var removedLands = Column<UInt32?>()
    public private(set) var layerDiameters = Column<[Int64]?>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> Via {
        Via(
            header: header.row(at: s, document: d), x: x[s], y: y[s], diameter: diameter[s], holeSize: holeSize[s],
            startLayer: startLayer[s], endLayer: endLayer[s], mask: mask[s], nativeStackMode: nativeStackMode[s],
            removedLands: removedLands[s], layerDiameters: layerDiameters[s])
    }

    public mutating func store(_ r: Via, at s: Int, document d: DocumentID) {
        header.store(r.header, at: s, document: d)
        x.store(r.x, at: s)
        y.store(r.y, at: s)
        diameter.store(r.diameter, at: s)
        holeSize.store(r.holeSize, at: s)
        startLayer.store(r.startLayer, at: s)
        endLayer.store(r.endLayer, at: s)
        mask.store(r.mask, at: s)
        nativeStackMode.store(r.nativeStackMode, at: s)
        removedLands.store(r.removedLands, at: s)
        layerDiameters.store(r.layerDiameters, at: s)
    }
}

// MARK: Fills

public struct Fill: Hashable, Codable, Sendable {
    public var header: PrimitiveHeader
    public var x1, y1, x2, y2: Int64
    /// Degrees about the centre, as stored.
    public var rotation: Double

    public init(header: PrimitiveHeader, x1: Int64, y1: Int64, x2: Int64, y2: Int64, rotation: Double) {
        self.header = header
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
        self.rotation = rotation
    }
}

public struct FillColumns: RowStorage, Equatable {
    public private(set) var header = HeaderColumns()
    public private(set) var x1 = Column<Int64>(), y1 = Column<Int64>()
    public private(set) var x2 = Column<Int64>(), y2 = Column<Int64>()
    public private(set) var rotation = Column<Double>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> Fill {
        Fill(header: header.row(at: s, document: d), x1: x1[s], y1: y1[s], x2: x2[s], y2: y2[s], rotation: rotation[s])
    }

    public mutating func store(_ r: Fill, at s: Int, document d: DocumentID) {
        header.store(r.header, at: s, document: d)
        x1.store(r.x1, at: s)
        y1.store(r.y1, at: s)
        x2.store(r.x2, at: s)
        y2.store(r.y2, at: s)
        rotation.store(r.rotation, at: s)
    }
}

// MARK: Regions

public struct Region: Hashable, Sendable {
    public var header: PrimitiveHeader
    /// `KIND` property.
    public var kind: UInt8
    /// Contours in `Board.contours`: the outline first, then the holes.
    public var contours: Range<UInt32>
    /// The record's layer byte as stored, nil for rows not read from a file (or a footprint region moved to another
    /// layer). The header layer comes from the `V7_LAYER` token when there is one.
    public var layerByte: UInt8?

    public init(header: PrimitiveHeader, kind: UInt8, contours: Range<UInt32>, layerByte: UInt8? = nil) {
        self.header = header
        self.kind = kind
        self.contours = contours
        self.layerByte = layerByte
    }
}

public struct RegionColumns: RowStorage, Equatable {
    public private(set) var header = HeaderColumns()
    public private(set) var kind = Column<UInt8>()
    public private(set) var contours = Column<Range<UInt32>>()
    public private(set) var layerByte = Column<UInt8?>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> Region {
        Region(header: header.row(at: s, document: d), kind: kind[s], contours: contours[s], layerByte: layerByte[s])
    }

    public mutating func store(_ r: Region, at s: Int, document d: DocumentID) {
        header.store(r.header, at: s, document: d)
        kind.store(r.kind, at: s)
        contours.store(r.contours, at: s)
        layerByte.store(r.layerByte, at: s)
    }
}

/// A region of `ShapeBasedRegions6`.
public struct ShapeBasedRegion: Hashable, Sendable {
    public var header: PrimitiveHeader
    public var kind: UInt8
    /// Outline in `Board.shapeOutlines`, as stored: N + 1 vertices, the last repeating the
    /// first; an arc vertex bends the edge that ends at it.
    public var outline: UInt32
    /// Hole contours in `Board.contours`.
    public var holes: Range<UInt32>
    /// The record's layer byte as stored, nil for rows not read from a file. The
    /// header layer comes from the `V7_LAYER` token when there is one.
    public var layerByte: UInt8?

    public init(header: PrimitiveHeader, kind: UInt8, outline: UInt32, holes: Range<UInt32>, layerByte: UInt8? = nil) {
        self.header = header
        self.kind = kind
        self.outline = outline
        self.holes = holes
        self.layerByte = layerByte
    }
}

public struct ShapeBasedRegionColumns: RowStorage, Equatable {
    public private(set) var header = HeaderColumns()
    public private(set) var kind = Column<UInt8>()
    public private(set) var outline = Column<UInt32>()
    public private(set) var holes = Column<Range<UInt32>>()
    public private(set) var layerByte = Column<UInt8?>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> ShapeBasedRegion {
        ShapeBasedRegion(
            header: header.row(at: s, document: d), kind: kind[s], outline: outline[s], holes: holes[s],
            layerByte: layerByte[s])
    }

    public mutating func store(_ r: ShapeBasedRegion, at s: Int, document d: DocumentID) {
        header.store(r.header, at: s, document: d)
        kind.store(r.kind, at: s)
        outline.store(r.outline, at: s)
        holes.store(r.holes, at: s)
        layerByte.store(r.layerByte, at: s)
    }
}

// MARK: Polygons

/// A polygon pour or split plane definition: the recipe, not the copper (Architecture 3.4).
public struct Polygon: Hashable, Sendable {
    public var layer: PcbLayer
    public var net: NetID?
    public var name: String
    /// `POLYGONTYPE=Split Plane`.
    public var isSplitPlane: Bool
    /// `HATCHSTYLE` as stored (`Solid`, `45Degree`, `None`, ...); empty when absent. Editable (pour-fields P1, `#polygon-fields` Fill).
    public var hatchStyle: String
    /// `TRACKWIDTH`, the hatch and outline track width (0 when absent); editable where `trackWidthStored`.
    public var trackWidth: Int64
    /// Whether the record stores `TRACKWIDTH`: only then is the width written (a key is never inserted).
    public var trackWidthStored: Bool
    public var shelved: Bool
    /// The record marks its pour not current: `POURED=FALSE`, `COPPERINVALID=TRUE` or `COPPERINVALIDATE=TRUE`; the
    /// UnpouredPolygon kind's "modified" polygon. A polygon with no piece and none of these keys is an empty pour (Altium 26.1.1, TI).
    /// In the session a move, reshape or fill-setting edit sets it (`BoardDelta.applied`) and a landed repour clears it.
    public var pourStale: Bool
    /// Outline in `Board.shapeOutlines`, as stored; an arc vertex bends the edge from it to
    /// the next vertex.
    public var outline: UInt32
    /// `POURINDEX` (Altium pours lower first) and `IGNOREVIOLATIONS`; nil when the record stores none (split planes).
    public var pourIndex: Int?
    public var ignoreViolations: Bool?
    /// `LOCKED` (the common header's lock; `PRIMITIVELOCK`, set on most polygons, locks the pour's primitives together).
    public var locked: Bool
    /// Whether the record stores `NAME` at all (a split plane's may not): only then is the name editable.
    public var nameStored: Bool
    /// The pour settings the pour engine reads (`PcbPour`, DF-1410); pour-fields P1: the removals, pour-over and grid size are
    /// editable and written where the record stores their key (`#polygon-fields`), the others read-only.
    public var pour: PolygonPour

    public init(
        layer: PcbLayer, net: NetID?, name: String, isSplitPlane: Bool, hatchStyle: String, trackWidth: Int64,
        shelved: Bool, outline: UInt32, pourIndex: Int? = nil, ignoreViolations: Bool? = nil, locked: Bool = false, nameStored: Bool = true,
        pour: PolygonPour = PolygonPour(), trackWidthStored: Bool = true, pourStale: Bool = false
    ) {
        self.pourStale = pourStale
        self.pour = pour
        self.trackWidthStored = trackWidthStored
        self.nameStored = nameStored
        self.pourIndex = pourIndex
        self.ignoreViolations = ignoreViolations
        self.locked = locked
        self.layer = layer
        self.net = net
        self.name = name
        self.isSplitPlane = isSplitPlane
        self.hatchStyle = hatchStyle
        self.trackWidth = trackWidth
        self.shelved = shelved
        self.outline = outline
    }
}

/// A polygon record's pour settings, each nil when the record does not store its key. Lengths in ticks.
public struct PolygonPour: Hashable, Sendable {
    /// `REMOVENECKS`, `NECKWIDTHTHRESHOLD`, `NECKWIDTHFROMRULE`.
    public var removeNecks: Bool?, neckWidthThreshold: Int64?, neckWidthFromRule: Bool?
    /// `REMOVEISLANDSBYAREA`; `AREATHRESHOLD` in ticks² (2.5e11 = 2500 mil²).
    public var removeIslandsByArea: Bool?, areaThreshold: Double?
    /// `REMOVEDEAD`: drop islands with no same-net object.
    public var removeDead: Bool?
    /// `ARCRESOLUTION`.
    public var arcResolution: Int64?
    /// `POUROVER`, `POUROVERSTYLE` (0 don't pour over same-net objects, 1 and 2 pour over), `OBEYPOLYGONCUTOUT`.
    public var pourOver: Bool?, pourOverStyle: Int?, obeyPolygonCutout: Bool?
    /// Hatched pours (R3): `GRIDSIZE`, `MINPRIMLENGTH`, `USEOCTAGONS`.
    public var gridSize: Int64?, minPrimLength: Int64?, useOctagons: Bool?

    public init() {}
}

public struct PolygonColumns: RowStorage, Equatable {
    public private(set) var layer = Column<PcbLayer>()
    public private(set) var net = Column<UInt32>()
    public private(set) var name = Column<String>(), hatchStyle = Column<String>()
    public private(set) var isSplitPlane = Column<Bool>(), shelved = Column<Bool>()
    public private(set) var trackWidth = Column<Int64>()
    public private(set) var outline = Column<UInt32>()
    public private(set) var pourIndex = Column<Int?>()
    public private(set) var ignoreViolations = Column<Bool?>()
    public private(set) var locked = Column<Bool>()
    public private(set) var nameStored = Column<Bool>()
    public private(set) var pour = Column<PolygonPour>()
    public private(set) var trackWidthStored = Column<Bool>()
    public private(set) var pourStale = Column<Bool>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> Polygon {
        Polygon(
            layer: layer[s], net: ID(d, net[s]), name: name[s], isSplitPlane: isSplitPlane[s],
            hatchStyle: hatchStyle[s], trackWidth: trackWidth[s], shelved: shelved[s], outline: outline[s],
            pourIndex: pourIndex[s], ignoreViolations: ignoreViolations[s], locked: locked[s], nameStored: nameStored[s], pour: pour[s],
            trackWidthStored: trackWidthStored[s], pourStale: pourStale[s])
    }

    public mutating func store(_ r: Polygon, at s: Int, document d: DocumentID) {
        layer.store(r.layer, at: s)
        net.store(slot(r.net, in: d), at: s)
        name.store(r.name, at: s)
        isSplitPlane.store(r.isSplitPlane, at: s)
        hatchStyle.store(r.hatchStyle, at: s)
        trackWidth.store(r.trackWidth, at: s)
        shelved.store(r.shelved, at: s)
        outline.store(r.outline, at: s)
        pourIndex.store(r.pourIndex, at: s)
        ignoreViolations.store(r.ignoreViolations, at: s)
        locked.store(r.locked, at: s)
        nameStored.store(r.nameStored, at: s)
        pour.store(r.pour, at: s)
        trackWidthStored.store(r.trackWidthStored, at: s)
        pourStale.store(r.pourStale, at: s)
    }
}

// MARK: Texts

public struct PcbText: Hashable, Codable, Sendable {
    /// Independent source flags: ordinary strings must not be classified by their contents.
    public var isDesignator, isComment: Bool
    public var header: PrimitiveHeader
    public var x, y, height, strokeWidth: Int64
    public var rotation: Double
    public var mirrored: Bool
    /// 0 stroke, 1 TrueType, 2 barcode.
    public var kind: UInt8
    /// TrueType font name.
    public var font: String
    /// Saved stroke selection (@25): 1 Default, 2 Sans Serif, 3 Serif; nil when unspecified.
    public var strokeFont: UInt16?
    /// TrueType bold (@44) and italic (@45). Not coded: scripted texts keep the regular style.
    public var bold = false, italic = false
    /// The wide string when present, else the 8-bit copy; special strings unresolved.
    public var text: String
    /// Read from a record under 226 bytes, which its writer cannot move to Mechanical 17+ (no room for the V7 layer). Not
    /// coded: a scripted or new text has a full record.
    public var shortRecord = false
    /// Text frame (@230): a box of `width` x `height` whose bottom-left is (x, y) before rotation and mirroring,
    /// the text placed in it by `justification` (5.1.5, 1...9; left-bottom when @240 is present and zero), inset by the border `margin`
    /// (@111; 0 in offset mode @231 = 1, which the scene does not lay out).
    public struct Frame: Hashable, Codable, Sendable {
        public var width, height: Int64
        public var justification: UInt8
        public var margin: Int64
        public init(width: Int64, height: Int64, justification: UInt8, margin: Int64 = 0) {
            self.width = width; self.height = height; self.justification = justification; self.margin = margin
        }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(width: try c.decode(Int64.self, forKey: .width), height: try c.decode(Int64.self, forKey: .height),
                      justification: try c.decode(UInt8.self, forKey: .justification), margin: try c.decodeIfPresent(Int64.self, forKey: .margin) ?? 0)
        }
    }
    public var frame: Frame?
    /// Inverted text (@110): knocked out of a filled rectangle, the frame when there is one, else `width` x `height`
    /// (@124/@128, when `fixed` @123) whose bottom-left is (x - margin, y - margin) before rotation and mirroring (`margin` @111);
    /// an auto-sized rectangle is the ink box plus the margin.
    public struct Inversion: Hashable, Codable, Sendable {
        public var margin, width, height: Int64
        public var fixed: Bool
        public init(margin: Int64, width: Int64, height: Int64, fixed: Bool = true) { self.margin = margin; self.width = width; self.height = height; self.fixed = fixed }
    }
    public var inverted: Inversion?
    private enum CodingKeys: String, CodingKey { case isDesignator, isComment, header, x, y, height, strokeWidth, rotation, mirrored, kind, font, strokeFont, text, frame, inverted }

    public init(
        header: PrimitiveHeader, x: Int64, y: Int64, height: Int64, strokeWidth: Int64, rotation: Double,
        mirrored: Bool, kind: UInt8, font: String, text: String, isDesignator: Bool = false, isComment: Bool = false, shortRecord: Bool = false,
        frame: Frame? = nil, inverted: Inversion? = nil, bold: Bool = false, italic: Bool = false, strokeFont: UInt16? = nil
    ) {
        self.header = header
        self.x = x
        self.y = y
        self.height = height
        self.strokeWidth = strokeWidth
        self.rotation = rotation
        self.mirrored = mirrored
        self.kind = kind
        self.font = font
        self.strokeFont = strokeFont
        self.text = text
        self.isDesignator = isDesignator
        self.isComment = isComment
        self.shortRecord = shortRecord
        self.frame = frame
        self.inverted = inverted
        self.bold = bold
        self.italic = italic
    }
}

public struct TextColumns: RowStorage, Equatable {
    public private(set) var isDesignator = Column<Bool>(), isComment = Column<Bool>()
    public private(set) var header = HeaderColumns()
    public private(set) var x = Column<Int64>(), y = Column<Int64>()
    public private(set) var height = Column<Int64>(), strokeWidth = Column<Int64>()
    public private(set) var rotation = Column<Double>()
    public private(set) var mirrored = Column<Bool>()
    public private(set) var kind = Column<UInt8>()
    public private(set) var font = Column<String>(), text = Column<String>()
    public private(set) var strokeFont = Column<UInt16?>()
    public private(set) var shortRecord = Column<Bool>()
    public private(set) var frame = Column<PcbText.Frame?>()
    public private(set) var inverted = Column<PcbText.Inversion?>()
    public private(set) var bold = Column<Bool>(), italic = Column<Bool>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> PcbText {
        PcbText(
            header: header.row(at: s, document: d), x: x[s], y: y[s], height: height[s], strokeWidth: strokeWidth[s],
            rotation: rotation[s], mirrored: mirrored[s], kind: kind[s], font: font[s], text: text[s], isDesignator: isDesignator[s], isComment: isComment[s],
            shortRecord: shortRecord[s], frame: frame[s], inverted: inverted[s], bold: bold[s], italic: italic[s], strokeFont: strokeFont[s])
    }

    public mutating func store(_ r: PcbText, at s: Int, document d: DocumentID) {
        header.store(r.header, at: s, document: d)
        x.store(r.x, at: s)
        y.store(r.y, at: s)
        height.store(r.height, at: s)
        strokeWidth.store(r.strokeWidth, at: s)
        rotation.store(r.rotation, at: s)
        mirrored.store(r.mirrored, at: s)
        kind.store(r.kind, at: s)
        font.store(r.font, at: s)
        strokeFont.store(r.strokeFont, at: s)
        text.store(r.text, at: s)
        isDesignator.store(r.isDesignator, at: s)
        isComment.store(r.isComment, at: s)
        shortRecord.store(r.shortRecord, at: s)
        frame.store(r.frame, at: s)
        inverted.store(r.inverted, at: s)
        bold.store(r.bold, at: s)
        italic.store(r.italic, at: s)
    }
}

// MARK: Component bodies

public struct ComponentBody: Hashable, Sendable {
    public var header: PrimitiveHeader
    /// Outline contour in `Board.contours` (bodies have no holes).
    public var contours: Range<UInt32>
    public var standoffHeight, overallHeight: Int64
    /// The record's layer byte as stored, nil for rows not read from a file. The
    /// header layer comes from the `V7_LAYER` token when there is one.
    public var layerByte: UInt8?

    public init(
        header: PrimitiveHeader, contours: Range<UInt32>, standoffHeight: Int64, overallHeight: Int64,
        layerByte: UInt8? = nil
    ) {
        self.header = header
        self.contours = contours
        self.standoffHeight = standoffHeight
        self.overallHeight = overallHeight
        self.layerByte = layerByte
    }
}

/// eco-place E3 P4: a footprint's 3D body as a placement carries it (`Board.placedBodies`): the row (its `contours` ignored), its
/// outline, its ComponentBodies6 record as placed (the component index is the writer's) and the embedded model it names.
public struct PlacedBody: Sendable, Equatable {
    public var row: ComponentBody
    public var outline: [ContourPoint]
    public var record: Data
    /// The embedded model it names: the library's Models/Data block (its ROTZ the placed body's) and stored (compressed) payload.
    public struct Model: Sendable, Equatable {
        public var id: String, block: Data, payload: Data
        public init(id: String, block: Data, payload: Data) { self.id = id; self.block = block; self.payload = payload }
    }
    /// Nil when the library embeds none.
    public var model: Model?
    public init(row: ComponentBody, outline: [ContourPoint], record: Data, model: Model?) {
        self.row = row; self.outline = outline; self.record = record; self.model = model
    }
}

/// pcb-paste C1: the Polygons6 record a pasted polygon's record is cloned from, with the row and outline that record encodes (the
/// writer patches what differs: outline, net, name, pour order, `POURED`). The row's `outline` index is ignored.
public struct PlacedPolygon: Sendable, Equatable {
    public var record: Data
    public var row: Polygon
    public var outline: [ShapeVertex]
    public init(record: Data, row: Polygon, outline: [ShapeVertex]) { self.record = record; self.row = row; self.outline = outline }
}

public struct ComponentBodyColumns: RowStorage {
    public private(set) var header = HeaderColumns()
    public private(set) var contours = Column<Range<UInt32>>()
    public private(set) var standoffHeight = Column<Int64>(), overallHeight = Column<Int64>()
    public private(set) var layerByte = Column<UInt8?>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> ComponentBody {
        ComponentBody(
            header: header.row(at: s, document: d), contours: contours[s], standoffHeight: standoffHeight[s],
            overallHeight: overallHeight[s], layerByte: layerByte[s])
    }

    public mutating func store(_ r: ComponentBody, at s: Int, document d: DocumentID) {
        header.store(r.header, at: s, document: d)
        contours.store(r.contours, at: s)
        standoffHeight.store(r.standoffHeight, at: s)
        overallHeight.store(r.overallHeight, at: s)
        layerByte.store(r.layerByte, at: s)
    }
}

// MARK: Components

/// A PCB component's Type (Altium 26), from Components6 `COMPONENTKIND` (0-4) and, for a kind of 5 or more, `COMPONENTKIND=0`
/// plus `COMPONENTKINDVERSION2=5` (Standard (No BOM)) or `COMPONENTKINDVERSION3=6` (Jumper).
public enum PcbComponentKind: Hashable, Sendable {
    case standard, mechanical, graphical, netTieInBOM, netTieNoBOM, standardNoBOM, jumper
    /// A stored combination that maps to none of the seven: `COMPONENTKIND`, `COMPONENTKINDVERSION2`, `COMPONENTKINDVERSION3` as
    /// stored ("" when absent); shown raw, not editable, kept as stored.
    case unmapped(String, String, String)

    /// The seven types, in Altium's Type list order.
    public static let types: [PcbComponentKind] = [.standard, .mechanical, .graphical, .netTieInBOM, .netTieNoBOM, .standardNoBOM, .jumper]

    /// The decode of the stored tokens ("" when absent). A VERSION2/3 value of 0 (corpus, Guess) is no extended kind; corpus
    /// (0, 5, 5) reads Standard (No BOM).
    public init(kind: String, version2: String, version3: String) {
        func int(_ s: String) -> Int? { s.isEmpty ? 0 : Int(s.trimmingCharacters(in: .whitespaces)) }
        switch (int(kind), int(version2), int(version3)) {
        case (let k?, 0, 0) where (0...4).contains(k): self = Self.types[k]
        case (0, 5, 0), (0, 5, 5): self = .standardNoBOM
        case (0, 0, 6): self = .jumper
        default: self = .unmapped(kind, version2, version3)
        }
    }

    public var name: String {
        switch self {
        case .standard: "Standard"
        case .mechanical: "Mechanical"
        case .graphical: "Graphical"
        case .netTieInBOM: "Net Tie (In BOM)"
        case .netTieNoBOM: "Net Tie (No BOM)"
        case .standardNoBOM: "Standard (No BOM)"
        case .jumper: "Jumper"
        case let .unmapped(k, v2, v3): "COMPONENTKIND=\(k) VERSION2=\(v2) VERSION3=\(v3)"
        }
    }

    /// Altium documentation: Graphical, Net Tie (No BOM) and Standard (No BOM) stay out of the BOM; an unmapped record keeps the
    /// token rule (`COMPONENTKIND` 4 or a VERSION2/3 of 5 out).
    public var includedInBOM: Bool {
        switch self {
        case .graphical, .netTieNoBOM, .standardNoBOM: false
        case let .unmapped(k, v2, v3): k != "4" && v2 != "5" && v3 != "5"
        default: true
        }
    }

    /// Net Tie (In or No BOM): DRC lets its pads short their nets.
    public var netTie: Bool {
        switch self {
        case .netTieInBOM, .netTieNoBOM: true
        case let .unmapped(k, _, _): ["3", "4"].contains(k)
        default: false
        }
    }

    /// Mechanical, Graphical, Net Tie (No BOM): Altium 26.1.1 leaves these out of the Pick Place whatever
    /// `IncludeStandardNoBOM` says.
    public var pickPlaceExcluded: Bool {
        switch self {
        case .mechanical, .graphical, .netTieNoBOM: true
        case let .unmapped(k, _, _): ["1", "2", "4"].contains(k)
        default: false
        }
    }

    /// The kind keys to set for this type as Altium 26 writes it, in PCB and schematic records alike,
    /// given the stored `COMPONENTKINDVERSION2`/`3` text: `COMPONENTKIND` 0-4 (0 for the two kinds below),
    /// `COMPONENTKINDVERSION2=5` for Standard (No BOM), `COMPONENTKINDVERSION3=6` for Jumper, and a stored VERSION2/3 of 5 or
    /// more the type does not need set to `0` (the corpus spelling of no extended kind); any other key stays as stored. Nil for
    /// an unmapped type.
    public func tokens(version2: String, version3: String) -> [(key: String, value: String)]? {
        // `types` is in token order: its index is Altium's kind number.
        guard let n = Self.types.firstIndex(of: self) else { return nil }
        var set = [(key: "COMPONENTKIND", value: String(n < 5 ? n : 0))]
        for (key, value, needed) in [("COMPONENTKINDVERSION2", version2, 5), ("COMPONENTKINDVERSION3", version3, 6)] {
            if n == needed { set.append((key, String(needed))) } else if (Int(value.trimmingCharacters(in: .whitespaces)) ?? 0) >= 5 { set.append((key, "0")) }
        }
        return set
    }
}

public struct Component: Hashable, Sendable {
    /// Components6 NAMEON / COMMENTON; absent properties use the format defaults.
    public var nameVisible, commentVisible: Bool
    /// Components6 `LOCKED` (position locked) and `PRIMITIVELOCK` (primitives cannot be edited separately); absent is false.
    public var locked, primitivesLocked: Bool
    /// The component Type (`PcbComponentKind`); the BOM, net-tie and Pick Place flags derive from it.
    public var kind: PcbComponentKind
    public var includedInBOM: Bool { kind.includedInBOM }
    public var netTie: Bool { kind.netTie }
    public var pickPlaceExcluded: Bool { kind.pickPlaceExcluded }
    public var sourceDescription: String
    /// Placement side.
    public var layer: PcbLayer
    public var x, y: Int64
    public var rotation: Double
    /// Physical designator: the owned designator text when there is one (`adoptDesignatorTexts`), else `sourceDesignator`.
    public var designator: String
    /// Components6 `SOURCEDESIGNATOR`, the logical (schematic) designator; channel copies and pasted parts share it.
    public var sourceDesignator: String
    /// Footprint name in the source library.
    public var pattern: String
    /// Altium `UNIQUEID`, kept as found (Architecture 3.1).
    public var uniqueID: String
    /// Schematic unique-id path (`SOURCEUNIQUEID`).
    public var sourceUniqueID: String
    /// Components6 `NAMEAUTOPOSITION` and `COMMENTAUTOPOSITION` (0 Manual, 1-9 the auto positions; absent reads 0). A
    /// designator or comment dragged alone sets its own to 0, as Altium (DF-1231).
    public var nameAutoPosition, commentAutoPosition: Int
    /// Components6 `HEIGHT` in ticks (absent or unreadable: 0); read-only, the writer keeps the saved token (Height rule, drc-placement).
    public var height: Int64

    public init(
        layer: PcbLayer, x: Int64, y: Int64, rotation: Double, designator: String, pattern: String,
        uniqueID: String = "", sourceUniqueID: String = "", nameVisible: Bool = true, commentVisible: Bool = false,
        kind: PcbComponentKind = .standard, sourceDescription: String = "", sourceDesignator: String? = nil,
        locked: Bool = false, primitivesLocked: Bool = false, nameAutoPosition: Int = 0, commentAutoPosition: Int = 0, height: Int64 = 0
    ) {
        self.height = height
        self.locked = locked; self.primitivesLocked = primitivesLocked
        self.nameAutoPosition = nameAutoPosition; self.commentAutoPosition = commentAutoPosition
        self.kind = kind; self.sourceDescription = sourceDescription
        self.sourceDesignator = sourceDesignator ?? designator
        self.layer = layer
        self.x = x
        self.y = y
        self.rotation = rotation
        self.designator = designator
        self.pattern = pattern
        self.uniqueID = uniqueID
        self.sourceUniqueID = sourceUniqueID
        self.nameVisible = nameVisible
        self.commentVisible = commentVisible
    }
}

public struct ComponentColumns: RowStorage, Equatable {
    public private(set) var nameVisible = Column<Bool>(), commentVisible = Column<Bool>()
    public private(set) var locked = Column<Bool>(), primitivesLocked = Column<Bool>()
    public private(set) var kind = Column<PcbComponentKind>(), sourceDescription = Column<String>()
    public private(set) var layer = Column<PcbLayer>()
    public private(set) var x = Column<Int64>(), y = Column<Int64>()
    public private(set) var rotation = Column<Double>()
    public private(set) var designator = Column<String>(), pattern = Column<String>(), sourceDesignator = Column<String>()
    public private(set) var uniqueID = Column<String>(), sourceUniqueID = Column<String>()
    public private(set) var nameAutoPosition = Column<Int>(), commentAutoPosition = Column<Int>()
    public private(set) var height = Column<Int64>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> Component {
        Component(
            layer: layer[s], x: x[s], y: y[s], rotation: rotation[s], designator: designator[s], pattern: pattern[s],
            uniqueID: uniqueID[s], sourceUniqueID: sourceUniqueID[s], nameVisible: nameVisible[s], commentVisible: commentVisible[s],
            kind: kind[s], sourceDescription: sourceDescription[s], sourceDesignator: sourceDesignator[s],
            locked: locked[s], primitivesLocked: primitivesLocked[s], nameAutoPosition: nameAutoPosition[s], commentAutoPosition: commentAutoPosition[s],
            height: height[s])
    }

    public mutating func store(_ r: Component, at s: Int, document d: DocumentID) {
        height.store(r.height, at: s)
        kind.store(r.kind, at: s); sourceDescription.store(r.sourceDescription, at: s)
        locked.store(r.locked, at: s); primitivesLocked.store(r.primitivesLocked, at: s)
        layer.store(r.layer, at: s)
        x.store(r.x, at: s)
        y.store(r.y, at: s)
        rotation.store(r.rotation, at: s)
        designator.store(r.designator, at: s)
        sourceDesignator.store(r.sourceDesignator, at: s)
        pattern.store(r.pattern, at: s)
        uniqueID.store(r.uniqueID, at: s)
        sourceUniqueID.store(r.sourceUniqueID, at: s)
        nameVisible.store(r.nameVisible, at: s)
        commentVisible.store(r.commentVisible, at: s)
        nameAutoPosition.store(r.nameAutoPosition, at: s); commentAutoPosition.store(r.commentAutoPosition, at: s)
    }
}

// MARK: Nets

public struct Net: Hashable, Sendable {
    public var name: String
    public init(name: String) { self.name = name }
}

public struct NetColumns: RowStorage {
    public private(set) var name = Column<String>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> Net { Net(name: name[s]) }

    public mutating func store(_ r: Net, at s: Int, document d: DocumentID) { name.store(r.name, at: s) }
}

// MARK: Layers

/// One layer of the board's layer list, keyed by its V7 id.
public struct BoardLayer: Hashable, Sendable {
    public var layer: PcbLayer
    public var name: String
    /// Position in the copper stack from the top (planes included), nil when not in it.
    public var stackPosition: Int?
    /// `MECHENABLED` as stored; meaningful for mechanical layers.
    public var mechanicalEnabled: Bool
    public var planePullback: Int64?
    /// Board6 `PLANE<n>NETNAME` of an internal plane as saved (`(No Net)`, a net name, `(Multiple Nets)`), nil when absent.
    public var planeNetName: String?

    public init(layer: PcbLayer, name: String, stackPosition: Int? = nil, mechanicalEnabled: Bool = false, planePullback: Int64? = nil, planeNetName: String? = nil) {
        self.layer = layer
        self.name = name
        self.stackPosition = stackPosition
        self.mechanicalEnabled = mechanicalEnabled
        self.planePullback = planePullback
        self.planeNetName = planeNetName
    }
}

extension Board {
    /// The copper stack from the top (Top and Bottom when no layer has a stack position): the layers a via can span and the
    /// scene draws vias and Multi-Layer pads on.
    public var copperLayers: [PcbLayer] {
        let stack = (0..<layers.slotCount).filter(layers.isLive).compactMap { s in layers.columns.stackPosition[s].map { (layers.columns.layer[s], $0) } }
        return stack.isEmpty ? [PcbLayer(0x0100_0001), PcbLayer(0x0100_FFFF)] : stack.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// Editor-ux G1, a layer menu's layers in id order: for a pad the copper stack's signal layers and Multi-Layer; for a track,
    /// arc, fill, region or text those, the enabled mechanical layers and the fixed non-copper layers (overlay, paste, solder,
    /// Drill Guide, Keep-Out, Drill Drawing), never a plane. Layers the objects already use are added (a footprint keeps the
    /// layers it draws on, enabled or not). Top and Bottom always (a stack cannot lose them; a library may list only Top).
    /// Vias have none: their span lists `copperLayers`.
    public func layerChoices(pad: Bool) -> [PcbLayer] {
        let multi = PcbLayer(0x0103_000F)
        func valid(_ l: PcbLayer) -> Bool { l.rawValue >> 16 == 0x0100 || l == multi || !pad && (l.rawValue >> 16 == 0x0102 || (0x0103_0006...0x0103_000E).contains(l.rawValue)) }
        var all = Set(copperLayers + [PcbLayer(0x0100_0001), PcbLayer(0x0100_FFFF), multi] + (6...14).map { PcbLayer(0x0103_0000 + UInt32($0)) })
        all.formUnion((0..<layers.slotCount).filter { layers.isLive($0) && layers.columns.mechanicalEnabled[$0] }.map { layers.columns.layer[$0] })
        // The header read once per table: through the existential it copies the columns on every access. Whole pages through
        // buffers, hashing only where the layer changes: Debug runs a per-slot closure unspecialized (~170 ms per call on the TI board).
        for (_, t) in primitiveTables {
            let layer = t.header.layer, live = t.live
            for p in 0..<min(layer.pages.count, live.pages.count) {
                layer.pages[p].withUnsafeBufferPointer { l in
                    live.pages[p].withUnsafeBufferPointer { v in
                        var i = 0, last = PcbLayer(0), any = false
                        let n = min(l.count, v.count)
                        while i < n {
                            if v[i], !any || l[i] != last { all.insert(l[i]); last = l[i]; any = true }
                            i += 1
                        }
                    }
                }
            }
        }
        return all.filter(valid).sorted { $0.rawValue < $1.rawValue }
    }
}

public struct LayerColumns: RowStorage {
    public private(set) var layer = Column<PcbLayer>()
    public private(set) var name = Column<String>()
    public private(set) var stackPosition = Column<Int?>()
    public private(set) var mechanicalEnabled = Column<Bool>()
    public private(set) var planePullback = Column<Int64?>()
    public private(set) var planeNetName = Column<String?>()

    public init() {}

    public func row(at s: Int, document d: DocumentID) -> BoardLayer {
        BoardLayer(
            layer: layer[s], name: name[s], stackPosition: stackPosition[s], mechanicalEnabled: mechanicalEnabled[s], planePullback: planePullback[s], planeNetName: planeNetName[s])
    }

    public mutating func store(_ r: BoardLayer, at s: Int, document d: DocumentID) {
        layer.store(r.layer, at: s)
        name.store(r.name, at: s)
        stackPosition.store(r.stackPosition, at: s)
        mechanicalEnabled.store(r.mechanicalEnabled, at: s)
        planePullback.store(r.planePullback, at: s)
        planeNetName.store(r.planeNetName, at: s)
    }
}

// MARK: Primitive tables

/// A row that starts with the common primitive header.
public protocol PrimitiveRow: Sendable {
    var header: PrimitiveHeader { get set }
}

/// The columns of a kind whose rows start with the common primitive header.
public protocol PrimitiveStorage: RowStorage where Row: PrimitiveRow {
    var header: HeaderColumns { get }
}

extension Track: PrimitiveRow {}
extension Arc: PrimitiveRow {}
extension Pad: PrimitiveRow {}
extension Via: PrimitiveRow {}
extension Fill: PrimitiveRow {}
extension Region: PrimitiveRow {}
extension ShapeBasedRegion: PrimitiveRow {}
extension PcbText: PrimitiveRow {}
extension ComponentBody: PrimitiveRow {}
extension TrackColumns: PrimitiveStorage {}
extension ArcColumns: PrimitiveStorage {}
extension PadColumns: PrimitiveStorage {}
extension ViaColumns: PrimitiveStorage {}
extension FillColumns: PrimitiveStorage {}
extension RegionColumns: PrimitiveStorage {}
extension ShapeBasedRegionColumns: PrimitiveStorage {}
extension TextColumns: PrimitiveStorage {}
extension ComponentBodyColumns: PrimitiveStorage {}

/// A primitive table seen through its header columns, for scans over every primitive kind.
public protocol PrimitiveTable: Sendable {
    var header: HeaderColumns { get }
    var slotCount: Int { get }
    var live: Column<Bool> { get }
    func isLive(_ slot: Int) -> Bool
}

extension Table: PrimitiveTable where Storage: PrimitiveStorage {
    public var header: HeaderColumns { columns.header }
}

extension Board {
    /// Every primitive table with its kind name, in a fixed order.
    public var primitiveTables: [(kind: String, table: any PrimitiveTable)] {
        [
            ("tracks", tracks), ("arcs", arcs), ("pads", pads), ("vias", vias), ("fills", fills), ("regions", regions),
            ("shapeBasedRegions", shapeBasedRegions), ("texts", texts), ("bodies", bodies),
        ]
    }
}

extension Board {
    /// A preview copy whose appends take private slots (`Table.forked`), for all 13 tables: the document's next slots stay
    /// unused, so a gesture's preview consumes no live ID. Pools are values; a fork's appends copy on write.
    public func forked() -> Board {
        var copy = self
        copy.tracks = tracks.forked(); copy.arcs = arcs.forked(); copy.pads = pads.forked(); copy.vias = vias.forked()
        copy.fills = fills.forked(); copy.regions = regions.forked(); copy.shapeBasedRegions = shapeBasedRegions.forked()
        copy.texts = texts.forked(); copy.bodies = bodies.forked(); copy.components = components.forked()
        copy.nets = nets.forked(); copy.layers = layers.forked(); copy.polygons = polygons.forked()
        return copy
    }

    /// Whether `other` is a version of this board: every table is a version of its own (`Table.isVersion`).
    public func isVersion(of other: Board) -> Bool {
        tracks.isVersion(of: other.tracks) && arcs.isVersion(of: other.arcs) && pads.isVersion(of: other.pads) && vias.isVersion(of: other.vias)
            && fills.isVersion(of: other.fills) && regions.isVersion(of: other.regions) && shapeBasedRegions.isVersion(of: other.shapeBasedRegions)
            && texts.isVersion(of: other.texts) && bodies.isVersion(of: other.bodies) && components.isVersion(of: other.components)
            && polygons.isVersion(of: other.polygons)
    }
}

extension Board {
    /// Importers call this once: each component's `designator` becomes its first owned non-empty designator text (the
    /// physical name Altium shows and exports), keeping `sourceDesignator` (TI: fourteen `FID5` parts named FID5..FID18).
    public mutating func adoptDesignatorTexts() {
        for (slot, name) in designatorTexts() {
            guard let id = ComponentID(document, slot), var c = components[id], c.designator != name else { continue }
            c.designator = name
            try? components.update(id, to: c)
        }
    }

    /// Each component slot's first owned non-empty designator text.
    public func designatorTexts() -> [UInt32: String] {
        let t = texts.columns, owner = t.header.component
        var names: [UInt32: String] = [:]
        for s in 0..<texts.slotCount where texts.isLive(s) && t.isDesignator[s] && owner[s] != .max && !t.text[s].isEmpty {
            if names[owner[s]] == nil { names[owner[s]] = t.text[s] }
        }
        return names
    }
}

extension ID where Kind == Polygon {
    /// The polygon index `0xFFFE` some plane-edge tracks and arcs carry: the board outline,
    /// not a `Polygons6` record.
    public static var boardOutlineSlot: UInt32 { 0xFFFE }
    public var isBoardOutline: Bool { slot == Self.boardOutlineSlot }
}


extension Board {
    /// The layer a query's layer name means, ignoring case, spaces and hyphens: the board's own name first,
    /// else the standard name (`MidLayer1`, `Top Layer`); nil when no single layer has it.
    public func layer(named name: String) -> PcbLayer? {
        func key(_ s: String) -> String { s.lowercased().filter { $0 != " " && $0 != "-" } }
        let wanted = key(name), l = layers
        let shown = Set((0..<l.slotCount).filter { l.isLive($0) && key(l.columns.name[$0]) == wanted }.map { l.columns.layer[$0] })
        if !shown.isEmpty { return shown.count == 1 ? shown.first : nil }
        let known = Board.syntheticLayers.map(\.layer) + (0..<l.slotCount).filter(l.isLive).map { l.columns.layer[$0] }
            + (12...15).map { PcbLayer(0x0103_0000 + UInt32($0)) } + (1...16).map { PcbLayer(0x0101_0000 + UInt32($0)) }
        let standard = Set(known.filter { key(Board.standardLayerName($0)) == wanted })
        return standard.count == 1 ? standard.first : nil
    }

    /// Altium layer names for footprint libraries, which keep no per-layer names.
    public static func standardLayerName(_ layer: PcbLayer) -> String {
        if let row = Board.syntheticLayers.first(where: { $0.layer == layer }) { return row.name }
        let n = layer.rawValue & 0xFFFF
        switch layer.rawValue >> 16 {
        case 0x0101: return "Internal Plane \(n)"
        case 0x0102: return "Mechanical \(n)"
        case 0x0103 where (12...15).contains(n): return ["Drill Guide", "Keep-Out Layer", "Drill Drawing", "Multi-Layer"][Int(n) - 12]
        default: return String(format: "Layer 0x%08X", layer.rawValue)
        }
    }
}
