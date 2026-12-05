import Foundation
import Synchronization
import SwiftiumModel

public struct ScenePoint: Hashable, Codable, Sendable {
    public var x, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}
public struct SceneBounds: Hashable, Codable, Sendable {
    public var minX, minY, maxX, maxY: Double
    public init(minX: Double, minY: Double, maxX: Double, maxY: Double) {
        self.minX = minX; self.minY = minY; self.maxX = maxX; self.maxY = maxY
    }
    public static let empty = Self(minX: .infinity, minY: .infinity, maxX: -.infinity, maxY: -.infinity)
    public var isEmpty: Bool { minX > maxX || minY > maxY }
    public var width: Double { isEmpty ? 0 : maxX - minX }
    public var height: Double { isEmpty ? 0 : maxY - minY }
    public var center: ScenePoint { isEmpty ? .init(x: 0,y: 0) : .init(x: (minX + maxX)/2,y: (minY + maxY)/2) }
    /// `min`/`max` spelled out (the same picks, NaN ignored): Debug calls the generic ones through witnesses (DF-971: the
    /// bounds of a whole-board selection's 283k shapes).
    public mutating func include(_ p: ScenePoint) {
        if p.x < minX { minX = p.x }; if p.y < minY { minY = p.y }; if p.x >= maxX { maxX = p.x }; if p.y >= maxY { maxY = p.y }
    }
    public mutating func include(_ b: SceneBounds) { if !b.isEmpty { include(.init(x: b.minX, y: b.minY)); include(.init(x: b.maxX, y: b.maxY)) } }
}
public struct SceneMesh: Equatable, Sendable {
    public var vertices: [ScenePoint]
    public var indices: [UInt32]
    public var isCoverageFallback: Bool
    public init(vertices: [ScenePoint], indices: [UInt32], isCoverageFallback: Bool = false) { self.vertices = vertices; self.indices = indices; self.isCoverageFallback = isCoverageFallback }
}
public struct SceneHole: Equatable, Sendable {
    public var center, size: ScenePoint
    public var rotation: Double
    public var shape: UInt8
    public init(center: ScenePoint, size: ScenePoint, rotation: Double = 0, shape: UInt8 = 0) {
        self.center = center; self.size = size; self.rotation = rotation; self.shape = shape
    }
}
public struct SceneText: Hashable, Sendable {
    public var anchor: ScenePoint
    public var height, strokeWidth, rotation: Double
    public var mirrored: Bool
    public var kind: UInt8
    public var font, text: String
    public var embeddedFont: PCBEmbeddedFont?
    public var justification: Int?
    public var bold, italic, underline: Bool
    /// Native Arial frame advances omit pair kerning (FOAK 11V / STATUS).
    public var kerning = true
    /// PCB stroke text's saved font ID (@25: 1 Default, 2 Sans Serif, 3 Serif); nil for other text, which keeps Core Text.
    public var strokeFont: UInt16?
    /// Optional clipping rectangle in text-local coordinates, before rotation/mirroring.
    public var clipBounds: SceneBounds?
    /// `height` is the font cell (ascent + descent), not the em: PCB TrueType text; schematic text always is.
    public var cellHeight: Bool
    public init(anchor: ScenePoint, height: Double, strokeWidth: Double, rotation: Double, mirrored: Bool, kind: UInt8, font: String, text: String, justification: Int? = nil, bold: Bool = false, italic: Bool = false, underline: Bool = false, clipBounds: SceneBounds? = nil, cellHeight: Bool = false) {
        self.anchor = anchor; self.height = height; self.strokeWidth = strokeWidth; self.rotation = rotation
        self.mirrored = mirrored; self.kind = kind; self.font = font; self.text = text; self.justification = justification; self.bold = bold; self.italic = italic; self.underline = underline; self.clipBounds = clipBounds; self.cellHeight = cellHeight
    }
}
public enum SceneGeometry: Equatable, Sendable {
    case track(start: ScenePoint, end: ScenePoint, width: Double)
    case arc(center: ScenePoint, radius: Double, startAngle: Double, endAngle: Double, width: Double)
    case pad(center: ScenePoint, size: ScenePoint, rotation: Double, shape: UInt8, cornerRadius: Double)
    case polygon(contours: [[ScenePoint]], mesh: SceneMesh)
    case image(SceneImage)
    case text(SceneText)
}
public enum SceneIdentity: Hashable, Codable, Sendable, CustomStringConvertible {
    case pcb(PrimitiveRef)
    case dimension(Int)
    case schematic(SchematicNodeID)
    /// An unpoured polygon's outline (pcb-copper C2a), by `Polygons6` slot.
    case polygon(UInt32)
    public var pcb: PrimitiveRef? { if case .pcb(let p) = self { p } else { nil } }
    public var schematic: SchematicNodeID? { if case .schematic(let id) = self { id } else { nil } }
    public var kind: PrimitiveKind? { pcb?.kind }
    public var description: String { switch self { case .pcb(let p): p.description; case .schematic(let id): id.description; case .dimension(let slot): "dimension:\(slot)"; case .polygon(let slot): "polygon:\(slot)" } }
}
public enum SceneLayer: Hashable, Codable, Sendable {
    case pcb(PcbLayer)
    case schematic
    public var pcb: PcbLayer? { if case .pcb(let l) = self { l } else { nil } }
    public var rawValue: UInt32 { pcb?.rawValue ?? 0 }
    public static func == (lhs: SceneLayer, rhs: PcbLayer) -> Bool { lhs.pcb == rhs }
    public static func == (lhs: PcbLayer, rhs: SceneLayer) -> Bool { rhs == lhs }
}
public struct SceneColor: Hashable, Codable, Sendable {
    public var red, green, blue, alpha: Float
    public init(red:Float, green:Float, blue:Float, alpha:Float = 1) { self.red = red; self.green = green; self.blue = blue; self.alpha = alpha }
    public var rgba: SIMD4<Float> { .init(red,green,blue,alpha) }
}
public struct PCBSceneObject: Equatable, Sendable {
    /// `tint`: drawn in the layer's style colour with its alpha scaled by `tintAlpha` (an unpoured polygon's fill, DF-1250).
    public enum BlendMode: Sendable { case normal, darken, tint }
    public static let tintAlpha: Float = 0.3
    public var identity: SceneIdentity
    public var layer: SceneLayer
    public var net: NetID?
    public var geometry: SceneGeometry
    public var holes: [SceneHole]
    public var color: SceneColor?
    public var blendMode: BlendMode = .normal
    /// A Multi-Layer pad or via, which the builder puts once on each copper layer it spans: single layer mode keeps it and the
    /// Multi-Layer eye hides it (`PCBViewState.shows(_:)`).
    public var multiLayer = false
    /// Positions in world ticks, widths, radii and pad sizes in device pixels: handles, markers, dashes, grid and the rubber
    /// band never rebuild on zoom. Polygons and texts have no such sizes and ignore it.
    public var pixelSized = false
    public init(identity: PrimitiveRef, layer: PcbLayer, net: NetID? = nil, geometry: SceneGeometry, holes: [SceneHole] = []) {
        self.identity = .pcb(identity); self.layer = .pcb(layer); self.net = net; self.geometry = geometry; self.holes = holes; color = nil
    }
    public init(identity: SceneIdentity, layer: SceneLayer, geometry: SceneGeometry, color: SceneColor? = nil) {
        self.identity = identity; self.layer = layer; self.geometry = geometry; self.color = color; net = nil; holes = []
    }
}
/// Native dark rectangle and clear glyph ink, retained alongside the display polygons.
struct PCBTextKnockout: Sendable, Equatable {
    let rectangle: [ScenePoint]
    let glyphs: [[[ScenePoint]]]
}

public struct SceneIssue: Codable, Sendable {
    public var message: String
    public var object: SceneIdentity?
    public init(message: String, object: PrimitiveRef? = nil) { self.message = message; self.object = object.map(SceneIdentity.pcb) }
    public init(message: String, schematic: SchematicNodeID) { self.message = message; object = .schematic(schematic) }
}
/// Shared semantic container. PCB spelling is retained for source compatibility.
public struct PCBScene: Sendable {
    public var document: DocumentID
    public var objects: [PCBSceneObject]
    public var layers: [SceneLayer]
    public var bounds: SceneBounds
    public var issues: [SceneIssue]
    /// Pads with a hole but no copper on any layer (a mounting hole, all lands removed): zero-size objects that carry only their
    /// hole, kept out of `objects` (nothing to pick or pour around) so the renderers still draw the hole (editor-ux F4).
    public var drillOnly: [PCBSceneObject] = []
    var textKnockouts: [PrimitiveRef: PCBTextKnockout] = [:]
    /// Primitives whose display clip against inverted-text glyphs failed: shown whole, so the film draws them after the clear glyphs.
    var unclippedByKnockout: Set<PrimitiveRef> = []
    /// Stroke text lines (resolved and laid out) that the builder plots as round-pen tracks under the text's identity.
    public internal(set) var strokeLines: [PrimitiveRef: [SceneText]] = [:]
    /// Every text line the scene plots, in object order: `.text` objects, and stroke lines at their text's first track.
    public var textLines: [SceneText] {
        var seen = Set<PrimitiveRef>()
        return objects.flatMap { object -> [SceneText] in
            if case let .text(line) = object.geometry { return [line] }
            guard let ref = object.identity.pcb, let lines = strokeLines[ref], seen.insert(ref).inserted else { return [] }
            return lines
        }
    }
    public var textContext = PCBTextContext()
    /// The upper-cased names its texts looked up (`TextReads`; a patch keeps the previous ones too): a context that agrees with
    /// `textContext` over them shows the same text (`PCBTextContext.agrees`, DF-354).
    public internal(set) var textReads: Set<String> = []
    /// Set by the board scene builder and `PCBScene(patching:)`: which scene this one was patched from, while `objects` is
    /// still the array they made (`PCBSceneLineage.describes`).
    public internal(set) var lineage: PCBSceneLineage?
    public init(objects: [PCBSceneObject], layers: [PcbLayer], bounds: SceneBounds, document: DocumentID, issues: [SceneIssue] = []) {
        self.objects = objects; self.layers = layers.map(SceneLayer.pcb); self.bounds = bounds; self.document = document; self.issues = issues
    }
    public init(objects: [PCBSceneObject], semanticLayers: [SceneLayer], bounds: SceneBounds, document: DocumentID, issues: [SceneIssue] = []) {
        self.objects = objects; self.layers = semanticLayers; self.bounds = bounds; self.document = document; self.issues = issues
    }
}
public typealias SemanticScene = PCBScene
extension PCBScene {
    /// The primitives whose objects differ between `previous`, a scene of the same board shown earlier, and this one: empty when
    /// both are the same build, else every changed primitive of each patch along the lineage back to `previous` (rows of tracks, arcs,
    /// fills, pads, vias, texts), drawn or not, so also one with no objects before and after. Nil when
    /// that lineage does not join them (a full build, a scene whose objects were changed after it was built, or an intermediate
    /// patched scene no longer alive: `base` is weak): any object may have changed.
    public func changedIdentities(since previous: PCBScene) -> Set<SceneIdentity>? {
        guard let target = previous.lineage, target.describes(previous.objects), var lineage, lineage.describes(objects) else { return nil }
        var changed = Set<SceneIdentity>()
        while lineage !== target {
            guard let base = lineage.base else { return nil }
            changed.formUnion(lineage.changed)
            lineage = base
        }
        return changed
    }
}
/// A board scene's objects as built and, for a patched scene, the scene it was patched from and the runs replaced, so a renderer
/// of that scene rebuilds only the replaced runs' layers (`MetalPCBRenderer(patching:)`). It holds the objects array, so a later
/// change to the scene's objects copies them and the lineage no longer describes them.
public final class PCBSceneLineage: Sendable {
    let objects: [PCBSceneObject]
    /// The lineage of the scene this one was patched from, while that scene lives.
    public weak let base: PCBSceneLineage?
    /// The replaced runs in ascending order: each one's range in the base scene's objects, its new object count, its layer and
    /// its primitive.
    public let runs: [(range: Range<Int>, count: Int, layer: SceneLayer, identity: SceneIdentity)]
    /// Every changed primitive of the patch, drawn or not (`runs` has only those with objects before or after).
    public let changed: Set<SceneIdentity>
    /// The scene objects of each primitive in `objects`, as a picker of the scene listed them (`PCBPicker`, its `starts`, `bases`
    /// and `order`): a scene patched from this one takes its changed primitives' objects there instead of scanning every object.
    let objectLists = Mutex<(starts: [[Int32]], bases: [Int], order: [Int32])?>(nil)
    /// The indices of the dimensions' objects in `objects`, ascending (a dimension patch reads only those), when known.
    let dimensionIndices: [Int]?
    init(_ objects: [PCBSceneObject], base: PCBSceneLineage? = nil, runs: [(range: Range<Int>, count: Int, layer: SceneLayer, identity: SceneIdentity)] = [], changed: Set<SceneIdentity> = [], dimensionIndices: [Int]? = nil) {
        self.objects = objects; self.base = base; self.runs = runs; self.changed = changed; self.dimensionIndices = dimensionIndices
    }
    /// Whether `objects` is the array this lineage was made with (the same storage, so the same objects).
    public func describes(_ objects: [PCBSceneObject]) -> Bool {
        objects.count == self.objects.count && objects.withUnsafeBufferPointer { a in self.objects.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress } }
    }
}
/// Altium's single layer mode (⇧S cycles it): the layers other than the current one hidden, in grey, or in one grey.
public enum SingleLayerMode: Int, CaseIterable, Sendable {
    case off, hideOthers, greyOthers, monochromeOthers
    public var next: Self { Self(rawValue: (rawValue + 1) % Self.allCases.count)! }
}
public struct PCBViewState: Sendable {
    public var center: ScenePoint
    public var ticksPerPixel: Double
    public var flipped: Bool
    public var hiddenLayers: Set<PcbLayer>
    public var showDrillHoles: Bool
    /// The current layer (editor-ux B5): painted above the others; single layer mode keeps it (and Multi-Layer) as is.
    public var currentLayer: PcbLayer?
    public var singleLayer = SingleLayerMode.off
    public init(center: ScenePoint = .init(x: 0,y: 0), ticksPerPixel: Double = 1, flipped: Bool = false, hiddenLayers: Set<PcbLayer> = [], showDrillHoles: Bool = true) {
        self.center = center; self.ticksPerPixel = ticksPerPixel; self.flipped = flipped; self.hiddenLayers = hiddenLayers; self.showDrillHoles = showDrillHoles
    }
    public mutating func fit(_ bounds: SceneBounds, width: Double, height: Double) {
        guard !bounds.isEmpty, width > 0, height > 0 else { return }
        center = bounds.center; ticksPerPixel = max(1, max(bounds.width/width,bounds.height/height)*1.1)
    }
}

extension PCBViewState {
    public static let multiLayer = PcbLayer(0x0103_000F)
    /// Altium's Pad Holes and Via Holes display layers: the renderers paint drill holes last in their colours (editor-ux F4).
    public static let padHoles = PcbLayer(0x0103_0016), viaHoles = PcbLayer(0x0103_0017)
    /// Single layer mode leaves this layer as it is: the current one, and Multi-Layer (through-hole objects are on every layer).
    public func isCurrent(_ layer: PcbLayer) -> Bool { currentLayer == nil || layer == currentLayer || layer == Self.multiLayer }
    /// Whether a layer is drawn and picked: not hidden, and in Hide Others mode one `isCurrent` keeps.
    public func shows(_ layer: PcbLayer) -> Bool { !hiddenLayers.contains(layer) && (singleLayer != .hideOthers || isCurrent(layer)) }
    /// Whether the Multi-Layer objects on a copper layer are drawn and picked: neither layer hidden, in any single layer mode.
    public func showsMultiLayer(on layer: PcbLayer) -> Bool { !hiddenLayers.contains(layer) && !hiddenLayers.contains(Self.multiLayer) }
    public func shows(_ object: PCBSceneObject) -> Bool { object.layer.pcb.map { object.multiLayer ? showsMultiLayer(on: $0) : shows($0) } ?? true }
    /// The `hiddenLayers` that show only `shown` of `layers`, with Multi-Layer when one of them is in `copper` and without it
    /// otherwise: Altium plots Multi-Layer objects (through-hole pads, vias, Multi-Layer regions and tracks) on every copper layer
    /// and on no other, and `showsMultiLayer` needs Multi-Layer shown (CLI `--layer`, a probe tile's layer).
    public static func hiddenLayers(showingOnly shown: [PcbLayer], of layers: some Sequence<PcbLayer>, copper: [PcbLayer]) -> Set<PcbLayer> {
        // The copper stack and Multi-Layer are hidden explicitly: a layer with nothing but a drill-only via, and Multi-Layer (whose
        // through-hole pads and vias sit on copper layers), may not be in `layers`.
        let all = Set(layers).union(copper)
        return shown.contains { copper.contains($0) || $0 == multiLayer } ? all.subtracting(shown + [multiLayer]) : all.union([multiLayer]).subtracting(shown)
    }
    /// Pixel coordinates have their origin at the viewport's upper left.
    public func worldPoint(at pixel: ScenePoint, width: Double, height: Double) -> ScenePoint {
        .init(x:center.x+(pixel.x-width/2)*ticksPerPixel*(flipped ? -1:1),y:center.y-(pixel.y-height/2)*ticksPerPixel)
    }
    public func screenPoint(at world: ScenePoint, width: Double, height: Double) -> ScenePoint {
        .init(x:width/2+(world.x-center.x)/ticksPerPixel*(flipped ? -1:1),y:height/2-(world.y-center.y)/ticksPerPixel)
    }
    public mutating func pan(pixels: ScenePoint) {
        guard pixels.x.isFinite,pixels.y.isFinite,ticksPerPixel.isFinite,ticksPerPixel > 0 else { return }
        center.x -= pixels.x*ticksPerPixel*(flipped ? -1:1); center.y += pixels.y*ticksPerPixel
    }
    public mutating func zoom(factor: Double, at pixel: ScenePoint, width: Double, height: Double) {
        guard factor.isFinite,factor > 0,ticksPerPixel.isFinite,ticksPerPixel > 0 else { return }
        let anchor = worldPoint(at:pixel,width:width,height:height)
        ticksPerPixel = min(1e12,max(0.001,ticksPerPixel/factor))
        let after = worldPoint(at:pixel,width:width,height:height)
        center.x += anchor.x-after.x; center.y += anchor.y-after.y
    }
}

extension PCBScene {
    /// Electrical geometry framing excludes drawing-sheet annotations; `bounds` still includes everything.
    public var electricalBounds: SceneBounds {
        if layers.contains(.schematic), let first = objects.first {
            var sheetBounds = SceneBounds.empty
            for p in first.geometry.boundsCorners { sheetBounds.include(p) }
            return sheetBounds
        }
        var result = SceneBounds.empty
        for object in objects {
            let family = object.layer.rawValue & 0xFFFF0000
            guard family == 0x01000000 || family == 0x01010000 else { continue }
            // Text, including inverted text plotted as polygons, is not electrical geometry.
            if object.identity.kind == .texts { continue }
            if case .text = object.geometry { continue }
            for point in object.geometry.boundsCorners { result.include(point) }
        }
        return result
    }
}

extension PCBScene {
    /// The decoded images the scene draws, each once, with their pixel bytes: shared between scenes, so a cache counts
    /// each once however many of its scenes hold it.
    public var images: [ObjectIdentifier: Int] {
        var found: [ObjectIdentifier: Int] = [:]
        for object in objects { if case let .image(image) = object.geometry { found[ObjectIdentifier(image.pixels)] = image.pixels.rgba.count } }
        return found
    }

    /// About the bytes the scene holds itself (objects, holes, polygon contours and meshes, texts), for byte-bounded
    /// caches; the decoded images it draws are in `images`.
    public var estimatedBytes: Int {
        let fonts = Set(objects.compactMap { object -> PCBEmbeddedFont? in
            if case let .text(text) = object.geometry { text.embeddedFont } else { nil }
        })
        return objects.reduce(fonts.reduce(0) { $0 + $1.data.count } + objects.count * MemoryLayout<PCBSceneObject>.stride) { total, object in
            let holes = object.holes.count * MemoryLayout<SceneHole>.stride
            switch object.geometry {
            case let .polygon(contours, mesh):
                return total + holes + (contours.reduce(0) { $0 + $1.count } + mesh.vertices.count) * MemoryLayout<ScenePoint>.stride + mesh.indices.count * 4
            case let .text(text): return total + holes + text.text.utf8.count + text.font.utf8.count
            default: return total + holes
            }
        }
    }
}

/// Nearest anchor inside a screen-space capture radius; ties keep the source order.
public enum ObjectSnap {
    public static func nearest(_ points: [ScenePoint], to query: ScenePoint, ticksPerPoint: Double, reach: Double = 5) -> ScenePoint? {
        guard ticksPerPoint.isFinite, ticksPerPoint > 0, reach.isFinite, reach >= 0 else { return nil }
        var nearest: ScenePoint?, distance = ticksPerPoint * reach
        for point in points {
            let d = hypot(point.x-query.x, point.y-query.y)
            if d <= distance, nearest == nil || d < distance { nearest = point; distance = d }
        }
        return nearest
    }
}

/// Plain project inputs of PCB text; the date is fixed for each cached scene.
public struct PCBTextContext: Sendable, Equatable {
    public var parameters: [String: String]
    public var boardName: String?
    public var resolveSpecialStrings: Bool
    public var now: Date
    public init(parameters: [String: String] = [:], boardName: String? = nil, now: Date = .now, resolveSpecialStrings: Bool = true) {
        self.parameters = parameters; self.boardName = boardName; self.resolveSpecialStrings = resolveSpecialStrings; self.now = Calendar.current.startOfDay(for: now)
    }
    public var key: String {
        ([boardName ?? "", String(now.timeIntervalSince1970), String(resolveSpecialStrings)] + parameters.keys.sorted().flatMap { [$0, parameters[$0]!] }).map { "\($0.utf8.count):\($0)" }.joined()
    }
    public var resolver: TextResolver { TextResolver(projectParameters: parameters, now: now) }
    /// Whether text resolved with `other` reads the same as with this context, for texts that look up only `reads` (DF-354): same
    /// board name, day and mode, and the same values of the parameters whose upper-cased names are read.
    public func agrees(with other: PCBTextContext, over reads: Set<String>) -> Bool {
        let read = { (context: PCBTextContext) in context.parameters.filter { reads.contains($0.key.uppercased()) } }
        return boardName == other.boardName && now == other.now && resolveSpecialStrings == other.resolveSpecialStrings && read(self) == read(other)
    }
}
