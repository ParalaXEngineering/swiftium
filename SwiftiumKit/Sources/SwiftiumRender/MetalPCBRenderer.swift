import CoreGraphics
import CoreText
import Foundation
import Metal
import QuartzCore
import Synchronization
import SwiftiumDerived
import SwiftiumModel

struct ShapeInstance: BitwiseCopyable {
    var start: SIMD4<Float>
    var end: SIMD4<Float>
    var metrics: SIMD4<Float> // width/radius/start radians/end radians
    var pad: SIMD4<Float> // size/rotation/shape; track=0 arc=-1 hidden=-2; `pixelSized` adds `pixelSizedKind` (sizes in pixels)
    var hole: SIMD4<Float>
    var holeSize: SIMD4<Float>
    /// Added to the shape kind of a pixel-sized object (`PCBSceneObject.pixelSized`): the shader divides no size by the zoom.
    static let pixelSizedKind: Float = 1000
}
struct CameraUniform {
    var center: SIMD4<Float>
    var screen: SIMD4<Float> // width,height,ticksPerPixel,flip
    var options: SIMD4<Float> // drill holes enabled, minimum track/arc width in pixels, vector text height in pixels
    init(view: PCBViewState, width: Int, height: Int, style: PCBRenderStyle) {
        center = split(view.center); screen = .init(Float(width), Float(height), Float(view.ticksPerPixel), view.flipped ? -1 : 1)
        options = .init(view.showDrillHoles ? 1 : 0, Float(style.minimumLineWidth), Float(MetalPCBRenderer.vectorTextHeight), 0)
    }
}
/// The per-device render pipelines every renderer and overlay batch shares (`MetalPCBRenderer.pipelines(for:)`).
struct MetalPipelines {
    let analytic, mesh, glyph, composite, coverage, solid: MTLRenderPipelineState
    let directAnalytic, directMesh, directGlyph, directImage: MTLRenderPipelineState
    let darkenAnalytic, darkenMesh, darkenGlyph, darkenImage, darkenComposite: MTLRenderPipelineState
}
private struct MetalLayerGeometry {
    let layer: SceneLayer
    /// The group's objects, as indices of the drawn scene (`withDrillHoles`): a patched renderer reuses the group when its objects
    /// are equal (at its own indices: a text edit may change the object count before it).
    var objects: [Int]
    var color: SceneColor?
    let blendMode: PCBSceneObject.BlendMode
    let direct: Bool
    var bounds: SceneBounds
    var shapes: MTLBuffer?
    var shapeCount: Int
    var mesh: MTLBuffer?
    var vertexCount: Int
    /// One instance per glyph of every text, sampling the renderer's glyph atlas.
    let glyphs: MTLBuffer?
    let glyphCount: Int
    /// Grid cells of the shape instances, mesh vertices and glyph instances (`chunked`), for culling to the viewport. The shape
    /// cells from `multiLayerChunk` on hold the Multi-Layer pads and vias.
    var shapeChunks, meshChunks, glyphChunks: [Chunk]
    var multiLayerChunk = 0
    var multiLayerText = false
    var texts: [MetalText]
    var images: [MetalImage]
    var coverageContours: [[[ScenePoint]]]
    /// The identity of each of `coverageContours` (`MetalPCBRenderer.hidden`).
    var coverageIdentities: [SceneIdentity] = []
    /// Set by `only`: drawn by its chunks, never whole.
    var partial = false
    /// A group left for a later stage (the initializer's `only`): no geometry, draws nothing. `pendingText`: whether its objects
    /// hold a text or an image, nil when not read yet.
    var pending = false, pendingText: Bool? = nil
    /// Per object of `objects` (`patch`): its shape instance (>= 0), its mesh `-2 - n` (vertices `meshRanges[n]`) or -1 (a text,
    /// an image or a coverage polygon, which a patch keeps only unchanged).
    var slots: [Int] = []
    /// Each object identity's positions in `objects` (`MetalPCBRenderer.hidden`), set with `slots`: built with the group (off the
    /// main actor), carried by a reused group (the same objects in the same order) and by a patch that adds and removes nothing
    /// (an encoded object keeps its identity: equal identities when comparing objects, a lineage run's or drill hole's own).
    var positions: [SceneIdentity: [Int32]] = [:]
    var meshRanges: [Range<Int>] = []
    /// Patches since the group was built (`patch` builds it again past `maximumPatches`).
    var patches = 0
    /// Its Multi-Layer pads and vias alone, or everything else: single layer mode and the Multi-Layer eye show one part only.
    func only(multiLayer: Bool) -> Self {
        var out = self; out.partial = true
        guard multiLayer else {
            out.shapeChunks = Array(shapeChunks[..<multiLayerChunk])
            if multiLayerText { out.glyphChunks = []; out.texts = [] }
            return out
        }
        out.shapeChunks = Array(shapeChunks[multiLayerChunk...]); out.meshChunks = []; out.images = []; out.coverageContours = []; out.coverageIdentities = []
        if !multiLayerText { out.glyphChunks = []; out.texts = [] }
        out.bounds = .empty; for chunk in out.shapeChunks + out.glyphChunks { out.bounds.include(chunk.bounds) }
        return out
    }
}
/// A text of a layer group: its glyphs are atlas instances; once taller on screen than `vectorTextHeight` (and when every
/// inked glyph has an outline) it is drawn from its glyph outlines instead, and the atlas quads skip themselves.
private struct MetalText {
    let source: SceneText
    let identity: SceneIdentity
    let id: Int
    let bounds: SceneBounds
    let outlined: Bool
    /// Its underline's entry in the group's `meshRanges`.
    let underlineMesh: Int?
    var atlasRanges: [Range<Int>] = []
}
private struct MetalImage {
    let identity: SceneIdentity
    let texture: MTLTexture
    let shape: ShapeInstance
    let bounds: SceneBounds
}
/// A group's objects `MetalPCBRenderer.hidden` leaves out: its shape instances and mesh vertex ranges (sorted), its glyph
/// instance ranges (sorted), text ids, image indices and indices in `coverageContours`.
private struct HiddenParts {
    var shapes: [Int] = [], mesh: [Range<Int>] = [], glyphs: [Range<Int>] = []
    var texts: Set<Int> = [], images: Set<Int> = [], coverage: Set<Int> = []
}
/// `range` without the sorted instance indices `holes` (`lower`: the first hole at or past the start, by binary search).
private func without(_ range: Range<Int>, _ holes: [Int], _ body: (Range<Int>) -> Void) {
    var low = 0, high = holes.count
    while low < high { let mid = (low + high) / 2; if holes[mid] < range.lowerBound { low = mid + 1 } else { high = mid } }
    var start = range.lowerBound
    while low < holes.count, holes[low] < range.upperBound {
        if holes[low] > start { body(start..<holes[low]) }
        start = holes[low] + 1; low += 1
    }
    if start < range.upperBound { body(start..<range.upperBound) }
}
/// `range` without the sorted, disjoint `holes`.
private func without(_ range: Range<Int>, _ holes: [Range<Int>], _ body: (Range<Int>) -> Void) {
    var start = range.lowerBound
    for hole in holes where hole.upperBound > range.lowerBound && hole.lowerBound < range.upperBound {
        if hole.lowerBound > start { body(start..<hole.lowerBound) }
        start = max(start, hole.upperBound)
    }
    if start < range.upperBound { body(start..<range.upperBound) }
}
/// A grid cell of a layer group: a contiguous range of its sorted instances (or vertices) and the bounds they cover.
private struct Chunk {
    let range: Range<Int>
    let bounds: SceneBounds
}
/// Items in row-major grid cells over their union (up to 16 x 16, about 64 items a cell; one cell for small groups), so each
/// cell is a contiguous range: `order` lists the item indices cell by cell. A layer group's items composite alike in any order
/// (one colour; masks blend by maximum).
private func chunked(_ boxes: [SceneBounds]) -> (order: [Int], chunks: [Chunk]) {
    var all = SceneBounds.empty
    for b in boxes { all.include(b) }
    let side = max(1, min(16, Int((Double(boxes.count) / 64).squareRoot())))
    guard side > 1 else { return (Array(boxes.indices), boxes.isEmpty ? [] : [Chunk(range: 0..<boxes.count, bounds: all)]) }
    var members = [[Int]](repeating: [], count: side * side)
    for (i, b) in boxes.enumerated() {
        let c = b.center
        let x = all.width > 0 ? min(side - 1, max(0, Int((c.x - all.minX) / all.width * Double(side)))) : 0
        let y = all.height > 0 ? min(side - 1, max(0, Int((c.y - all.minY) / all.height * Double(side)))) : 0
        members[y * side + x].append(i)
    }
    var order: [Int] = [], chunks: [Chunk] = []
    order.reserveCapacity(boxes.count)
    for cell in members where !cell.isEmpty {
        var bounds = SceneBounds.empty
        for i in cell { bounds.include(boxes[i]) }
        chunks.append(Chunk(range: order.count..<(order.count + cell.count), bounds: bounds))
        order += cell
    }
    return (order, chunks)
}
extension SceneBounds {
    func intersects(_ other: SceneBounds) -> Bool { maxX >= other.minX && minX <= other.maxX && maxY >= other.minY && minY <= other.maxY }
    /// The viewport of `view` on a `width` x `height` target, grown by `margin` pixels: what a frame culls against.
    static func viewport(_ view: PCBViewState, width: Int, height: Int, margin: Double) -> SceneBounds {
        let halfW = view.ticksPerPixel * (Double(width) / 2 + margin), halfH = view.ticksPerPixel * (Double(height) / 2 + margin)
        return SceneBounds(minX: view.center.x - halfW, minY: view.center.y - halfH, maxX: view.center.x + halfW, maxY: view.center.y + halfH)
    }
}
/// A text's glyph triangles (split world points) and its outline as hairline tracks that antialias the mesh edges.
private struct GlyphMesh: @unchecked Sendable {
    let triangles: MTLBuffer?, vertexCount: Int
    let edges: MTLBuffer?, edgeCount: Int
    var bytes: Int {
        let filled = triangles.map { max($0.length, $0.allocatedSize) } ?? 0
        let outlined = edges.map { max($0.length, $0.allocatedSize) } ?? 0
        return filled + outlined + 128
    }
}
@MainActor private final class GlyphObserver {
    weak var owner: AnyObject?
    let redraw: @MainActor @Sendable () -> Void
    init(owner: AnyObject, redraw: @escaping @MainActor @Sendable () -> Void) { self.owner = owner; self.redraw = redraw }
}
/// A single bounded batch stages immutable GPU buffers; only the render owner installs them.
private final class GlyphCompletions: Sendable {
    struct Result: Sendable { let id: Int; let mesh: GlyphMesh? }
    struct State: Sendable { var generation = 0; var results: [Result]? }
    let state = Mutex(State())
}
func split(_ p: ScenePoint) -> SIMD4<Float> {
    let x = Float(p.x), y = Float(p.y)
    return .init(x,y,Float(p.x-Double(x)),Float(p.y-Double(y)))
}
enum PlainGeometry { case shape(ShapeInstance), mesh(Range<Int>) }
/// A contour coverage raster (`MetalPCBRenderer.coverageRaster`): nil texture when nothing lies in `region`.
typealias CoverageRaster = (texture: MTLTexture?, band: Int, region: SceneBounds)
/// Fills a coverage mask pass with `coverage` (`MetalPCBRenderer.coverageUse`): the layer groups' and the overlay batches'.
func drawCoverage(_ encoder: MTLRenderCommandEncoder, _ pipeline: MTLRenderPipelineState, _ coverage: (texture: MTLTexture, map: SIMD4<Float>)) {
    var map = coverage.map
    encoder.setRenderPipelineState(pipeline)
    encoder.setFragmentTexture(coverage.texture, index: 0)
    encoder.setFragmentBytes(&map, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
}
/// A track's, arc's or pad's analytic instance, or a triangulated polygon's triangles appended to `vertices`; nil for the other
/// objects (texts, images, coverage polygons), which only a layer group build encodes. Shared by the build, `patch` and the
/// overlay batches.
func encodePlain(_ object: PCBSceneObject, _ vertices: inout [SIMD4<Float>]) throws -> PlainGeometry? {
    guard object.holes.count <= 1 else { throw PCBRenderError("Metal prototype supports at most one intrinsic drill hole per analytic object.") }
    var s = ShapeInstance(start: .zero, end: .zero, metrics: .zero, pad: .zero, hole: .zero, holeSize: .zero)
    switch object.geometry {
    case let .track(a,b,width): s.start = split(a); s.end = split(b); s.metrics.x = Float(width)
    case let .arc(center,radius,start,end,width):
        let angles = try renderArc(start,end)
        s.start = split(center); s.metrics = .init(Float(width),Float(radius),Float(angles.start),Float(angles.end)); s.pad.w = -1
    case let .pad(center,size,rotation,shape,corner):
        s.start = split(center); s.pad = .init(Float(size.x),Float(size.y),Float(try renderRotation(rotation)),Float(shape)); s.metrics.y = Float(corner)
        if let h = object.holes.first {
            s.hole = split(h.center); s.holeSize = .init(Float(h.size.x),Float(h.size.y),Float(try renderRotation(h.rotation)),Float(h.shape == 1 ? 2 : (h.shape == 2 ? 10 : 1)))
        }
    case let .polygon(_, polygon):
        guard !polygon.isCoverageFallback else { return nil }
        guard polygon.indices.count.isMultiple(of: 3), polygon.indices.allSatisfy({ Int($0) < polygon.vertices.count }) else { throw PCBRenderError("Invalid polygon triangle indices.") }
        let first = vertices.count
        for index in polygon.indices { vertices.append(split(polygon.vertices[Int(index)])) }
        return .mesh(first..<vertices.count)
    case .image, .text: return nil
    }
    if object.pixelSized { s.pad.w += ShapeInstance.pixelSizedKind }
    return .shape(s)
}
/// A text's atlas glyph instances (`laid` from the atlas it samples) with the bounds of each, and the underline polygon to mesh
/// (empty without one); `pixelHeight` is the one `line` was laid out at. Shared by the layer group build and the overlay batches.
func glyphInstances(_ value: SceneText, _ line: CTLine, laid: (glyphs: [(cell: AtlasGlyph, position: CGPoint)], outlined: Bool), vector: Bool,
                    pixelHeight: Double = GlyphAtlasBuilder.pixelHeight) throws -> (glyphs: [(instance: ShapeInstance, box: SceneBounds)], underline: [ScenePoint]) {
    let underline = value.underlinePolygon()
    guard !laid.glyphs.isEmpty || !underline.isEmpty else { return ([], []) }
    let scale = value.height / pixelHeight, angle = try renderRotation(value.rotation)
    let offset = textAnchorOffset(value,line), mirror: Double = value.mirrored ? -1 : 1, page = Double(GlyphAtlasBuilder.page)
    var out: [(instance: ShapeInstance, box: SceneBounds)] = []
    for (cell, position) in laid.glyphs {
        // The cell in text-local ticks (line origin at the justification offset), like the Core Graphics renderer.
        let minX = (offset.x + position.x + cell.origin.x) * scale, minY = (offset.y + position.y + cell.origin.y) * scale
        let width = Double(cell.width) * scale, height = Double(cell.height) * scale
        var q = SIMD4<Float>(-1, -1, 2, 2)
        if let clip = value.clipBounds {
            // Text frames clip in the same frame; the quad's q runs left to right and top to bottom.
            guard clip.maxX > minX, clip.minX < minX + width, clip.maxY > minY, clip.minY < minY + height else { continue }
            q = .init(Float((clip.minX - minX) / width), Float((minY + height - clip.maxY) / height),
                      Float((clip.maxX - minX) / width), Float((minY + height - clip.minY) / height))
        }
        let x = (minX + width / 2) * mirror, y = minY + height / 2
        let center = ScenePoint(x: value.anchor.x + x*cos(angle)-y*sin(angle), y: value.anchor.y+x*sin(angle)+y*cos(angle))
        // `metrics.x`: the height a vector-drawn text's quads collapse above (0: never, atlas only).
        let g = ShapeInstance(start: split(center), end: .zero, metrics: .init(vector && laid.outlined ? Float(value.height) : 0, Float(cell.slice), 0, 0),
                              pad: .init(Float(width * mirror), Float(height), Float(angle), 2),
                              hole: .init(Float(Double(cell.x) / page), Float(Double(cell.y) / page), Float(Double(cell.x + cell.width) / page), Float(Double(cell.y + cell.height) / page)),
                              holeSize: q)
        let radiusX = abs(cos(angle))*width/2+abs(sin(angle))*height/2, radiusY = abs(sin(angle))*width/2+abs(cos(angle))*height/2
        out.append((g, SceneBounds(minX:center.x-radiusX,minY:center.y-radiusY,maxX:center.x+radiusX,maxY:center.y+radiusY)))
    }
    return (out, underline)
}
/// A removed object's instance: its quad collapses in `shapeVertex`.
private let hiddenShape = ShapeInstance(start: .zero, end: .zero, metrics: .zero, pad: .init(0, 0, 0, -2), hole: .zero, holeSize: .zero)
/// What changed in a layer group since the drawn renderer: its objects (drawn scene indices, in scene order), for each the
/// position of the same object in the drawn group's `objects` (-1: added), the positions in `objects` to encode again (changed
/// and added) and the drawn group's positions removed.
private struct GroupChange {
    var objects: [Int] = [], source: [Int] = [], encode: [Int] = [], removed: [Int] = []
    var unchanged: Bool { encode.isEmpty && removed.isEmpty }
}
/// DF-225/DF-46: `kept` (the drawn renderer's group) with only `change`'s objects encoded again, in new buffers (the drawn ones
/// may be in flight): a changed object in its own instance or vertex range when it still fits (same kind, Multi-Layer part and
/// triangle count), a removed one hidden (a collapsed quad, zeroed triangles), an added one (or a changed one that no longer fits)
/// in a trailing cell of its part. Cell and group bounds only grow to take a moved object's new box (conservative culling: a cell
/// may be drawn while nothing of it is on screen). Nil, so the group is built, for a schematic or one-object group, a changed
/// text, image or coverage polygon, a change of more than a quarter of the group or past `maximumPatches`.
/// ponytail: hidden instances and trailing cells stay until the group is built again (a quarter of the group, 64 patches).
private func patch(_ kept: MetalLayerGeometry, _ change: GroupChange, color: SceneColor?, _ objects: UnsafeBufferPointer<PCBSceneObject>, device: MTLDevice) throws -> MetalLayerGeometry? {
    guard kept.layer.pcb != nil, kept.objects.count > 1, change.objects.count > 1, kept.slots.count == kept.objects.count, kept.patches < 64,
          change.encode.count + change.removed.count <= max(64, change.objects.count / 4) else { return nil }
    var out = kept
    out.objects = change.objects; out.color = color; out.patches += 1
    guard !change.unchanged else { out.slots = change.source.map { kept.slots[$0] }; return out }
    let plainEnd = kept.multiLayerChunk < kept.shapeChunks.count ? kept.shapeChunks[kept.multiLayerChunk].range.lowerBound : kept.shapeCount
    var slots = [Int](repeating: -1, count: change.objects.count), k = 0
    while k < slots.count { if change.source[k] >= 0 { slots[k] = kept.slots[change.source[k]] }; k += 1 } // `while`: Debug
    var vertices: [SIMD4<Float>] = [], shapeWrites: [(slot: Int, shape: ShapeInstance, box: SceneBounds)] = []
    var meshWrites: [(at: Int, from: Range<Int>, box: SceneBounds)] = [], hidden: [Int] = [], zeroed: [Range<Int>] = []
    var plainAdded: [(position: Int, shape: ShapeInstance)] = [], throughAdded: [(position: Int, shape: ShapeInstance)] = []
    var meshAdded: [(position: Int, from: Range<Int>)] = [], plainBox = SceneBounds.empty, throughBox = SceneBounds.empty, meshBox = SceneBounds.empty
    func remove(_ slot: Int) -> Bool {
        if slot >= 0 { hidden.append(slot) } else if slot <= -2 { zeroed.append(kept.meshRanges[-2 - slot]) } else { return false }
        return true
    }
    for position in change.removed { guard remove(kept.slots[position]) else { return nil } }
    for position in change.encode {
        let object = objects[change.objects[position]], old = change.source[position] >= 0 ? kept.slots[change.source[position]] : nil
        guard old != -1 else { return nil }
        // A group's unchanged non-Multi-Layer text keeps `multiLayerText` false; a true one holds for every object.
        if kept.multiLayerText, !object.multiLayer { return nil }
        try validateMetalObject(object)
        let box = metalObjectBounds(object)
        out.bounds.include(box)
        switch try encodePlain(object, &vertices) {
        case nil: return nil
        case let .shape(s)?:
            if let old, old >= 0, (old >= plainEnd) == object.multiLayer { shapeWrites.append((old, s, box)); continue }
            if let old { _ = remove(old) }
            if object.multiLayer { throughAdded.append((position, s)); throughBox.include(box) } else { plainAdded.append((position, s)); plainBox.include(box) }
        case let .mesh(range)?:
            if let old, old <= -2, kept.meshRanges[-2 - old].count == range.count { meshWrites.append((kept.meshRanges[-2 - old].lowerBound, range, box)); continue }
            if let old { _ = remove(old) }
            meshAdded.append((position, range)); meshBox.include(box)
        }
    }
    /// The cell of `chunks` holding item `at`, its bounds grown by `box`.
    func grow(_ chunks: inout [Chunk], _ at: Int, _ box: SceneBounds) {
        var low = 0, high = chunks.count - 1
        while low < high { let mid = (low + high + 1) / 2; if chunks[mid].range.lowerBound <= at { low = mid } else { high = mid - 1 } }
        var bounds = chunks[low].bounds; bounds.include(box); chunks[low] = Chunk(range: chunks[low].range, bounds: bounds)
    }
    func allocate(_ count: Int, _ stride: Int) throws -> MTLBuffer {
        guard let buffer = device.makeBuffer(length: max(1, count) * stride, options: .storageModeShared) else { throw PCBRenderError("GPU geometry allocation failed.") }
        return buffer
    }
    if !shapeWrites.isEmpty || !hidden.isEmpty || !plainAdded.isEmpty || !throughAdded.isEmpty {
        // Added plain instances go after the plain cells, before the Multi-Layer ones, which move up.
        let added = plainAdded.count, count = kept.shapeCount + added + throughAdded.count, stride = MemoryLayout<ShapeInstance>.stride
        let buffer = try allocate(count, stride), base = buffer.contents().bindMemory(to: ShapeInstance.self, capacity: count)
        if let old = kept.shapes {
            buffer.contents().copyMemory(from: old.contents(), byteCount: plainEnd * stride)
            (buffer.contents() + (plainEnd + added) * stride).copyMemory(from: old.contents() + plainEnd * stride, byteCount: (kept.shapeCount - plainEnd) * stride)
        }
        func moved(_ slot: Int) -> Int { slot >= plainEnd ? slot + added : slot }
        for w in shapeWrites { base[moved(w.slot)] = w.shape; grow(&out.shapeChunks, w.slot, w.box) }
        for slot in hidden { base[moved(slot)] = hiddenShape }
        if added > 0 { for k in slots.indices where slots[k] >= plainEnd { slots[k] += added } }
        for (n, a) in plainAdded.enumerated() { base[plainEnd + n] = a.shape; slots[a.position] = plainEnd + n }
        for (n, a) in throughAdded.enumerated() { base[kept.shapeCount + added + n] = a.shape; slots[a.position] = kept.shapeCount + added + n }
        var chunks = Array(out.shapeChunks[..<kept.multiLayerChunk])
        if added > 0 { chunks.append(Chunk(range: plainEnd..<plainEnd + added, bounds: plainBox)); out.multiLayerChunk += 1 }
        chunks += out.shapeChunks[kept.multiLayerChunk...].map { Chunk(range: $0.range.lowerBound + added..<$0.range.upperBound + added, bounds: $0.bounds) }
        if !throughAdded.isEmpty { chunks.append(Chunk(range: kept.shapeCount + added..<count, bounds: throughBox)) }
        out.shapeChunks = chunks; out.shapes = buffer; out.shapeCount = count
    }
    if !meshWrites.isEmpty || !zeroed.isEmpty || !meshAdded.isEmpty {
        let added = meshAdded.reduce(0) { $0 + $1.from.count }, count = kept.vertexCount + added, stride = MemoryLayout<SIMD4<Float>>.stride
        let buffer = try allocate(count, stride), base = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        if let old = kept.mesh { buffer.contents().copyMemory(from: old.contents(), byteCount: kept.vertexCount * stride) }
        for w in meshWrites { for n in w.from.indices { base[w.at + n - w.from.lowerBound] = vertices[n] }; if !w.from.isEmpty { grow(&out.meshChunks, w.at, w.box) } } // an empty mesh has no chunk
        for range in zeroed { for n in range { base[n] = .zero } }
        var at = kept.vertexCount
        for a in meshAdded {
            for n in a.from { base[at + n - a.from.lowerBound] = vertices[n] }
            slots[a.position] = -2 - out.meshRanges.count; out.meshRanges.append(at..<at + a.from.count); at += a.from.count
        }
        if added > 0 { out.meshChunks.append(Chunk(range: kept.vertexCount..<count, bounds: meshBox)) }
        out.mesh = buffer; out.vertexCount = count
    }
    out.slots = slots
    // ponytail: an added or removed object moves the positions after it, so the group's map is built again (O(group)); remap
    // positions if add/remove edits on large layers show it.
    if !change.removed.isEmpty || change.source.contains(-1) { out.positions = identityPositions(change.objects, objects) }
    return out
}
/// `MetalLayerGeometry.positions` of a group's `indices` into the drawn scene's `objects`.
private func identityPositions(_ indices: [Int], _ objects: UnsafeBufferPointer<PCBSceneObject>) -> [SceneIdentity: [Int32]] {
    var positions: [SceneIdentity: [Int32]] = [:]
    var k = 0 // `while`: Debug iterates through generic witnesses
    while k < indices.count { positions[objects[indices[k]].identity, default: []].append(Int32(k)); k += 1 }
    return positions
}

/// Serial owner; immutable geometry buffers and command-buffer retained references protect in-flight scenes. Built on any
/// thread (the app builds a tab's renderer off the main actor), drawn on the main actor.
@MainActor public final class MetalPCBRenderer {
    public enum TextPreparation: Sendable { case synchronous, interactive }
    public nonisolated let textPreparation: TextPreparation
    public let device: MTLDevice
    public let scene: PCBScene
    private let queue: MTLCommandQueue
    private let analytic: MTLRenderPipelineState
    private let mesh: MTLRenderPipelineState
    private let glyph: MTLRenderPipelineState
    private let composite: MTLRenderPipelineState
    private let coverage: MTLRenderPipelineState
    private let solid: MTLRenderPipelineState
    private let directAnalytic, directMesh, directGlyph, directImage: MTLRenderPipelineState
    private let darkenAnalytic, darkenMesh, darkenGlyph, darkenImage, darkenComposite: MTLRenderPipelineState
    private let paintingPasses: [MetalPaintingPass]
    // The GPU geometry and atlas are written once by the initializer (on any thread), then only read by `draw`.
    private nonisolated(unsafe) let layers: [MetalLayerGeometry]
    /// The drill hole objects `withDrillHoles` appended to the scene's, for a later renderer's `patching` comparison.
    private nonisolated let holeObjects: [PCBSceneObject]
    /// The drawn scene (`withDrillHoles`) while groups are pending: the next stage of the same scene takes it instead of copying
    /// every object again.
    private nonisolated let stagedScene: PCBScene?
    private nonisolated let objectColors: Bool
    /// Layer groups this initializer built and those it reused from `patching`'s renderer (0 reused: a full build), for tests.
    public nonisolated let builtGroups: Int, reusedGroups: Int, patchedGroups: Int
    /// Groups left pending (`only`) and the objects this initializer encoded (built groups' and patched ones), for tests.
    public nonisolated let pendingGroups: Int, builtObjects: Int
    /// Whether `patching` went through the scenes' lineage (`patchedGroups`) rather than comparing objects, for tests.
    nonisolated let patchedByLineage: Bool
    /// Every glyph of the scene's texts, mipmapped (`GlyphAtlasBuilder`); nil without text.
    nonisolated(unsafe) let atlas: MTLTexture?
    /// The builder `atlas` was made from: a patched renderer lays out the texts of the groups it builds in it.
    private nonisolated(unsafe) let glyphAtlasBuilder: GlyphAtlasBuilder
    private var mask: MTLTexture?
    /// `boardMesh`'s last rings and their triangles.
    private var boardCache: (rings: [[ScenePoint]], buffer: MTLBuffer?, count: Int)?
    /// Draw calls encoded by the last `draw`, for the frame-rate overlay.
    public private(set) var lastDrawCalls = 0
    /// On-screen texts the last `draw` painted from the glyph atlas and as vector glyph meshes.
    public private(set) var lastTextureTexts = 0, lastVectorTexts = 0
    /// Taller on screen than this, text is drawn from its glyph outlines instead of the atlas (rasterized at 64 px).
    nonisolated static let vectorTextHeight = 48.0
    /// Whether the initializer ran on the main thread, for tests.
    public nonisolated let builtOnMainThread: Bool
    struct GlyphLimits: Sendable {
        var cacheBytes = 32 << 20, textBytes = 2 << 20, batchBytes = 8 << 20
        var glyphs = 128, points = 4096, work = 1 << 20, candidates = 256, failures = 256
    }
    // shortcut: conservative interactive caps; qualify native device memory and typography before increasing them.
    var glyphLimits = GlyphLimits() {
        didSet {
            glyphMeshes = ByteLRU(limit: max(0, glyphLimits.cacheBytes)); glyphAttempts = []
            glyphFailures = ByteLRU(limit: max(0, min(256, glyphLimits.failures)))
            if var active = glyphWork { active.cancelled = true; active.task.cancel(); glyphWork = active }
        }
    }
    private var glyphMeshes = ByteLRU<Int, GlyphMesh>(limit: 32 << 20)
    private var glyphFailures = ByteLRU<Int, Bool>(limit: 256)
    private var glyphAttempts: Set<Int> = []
    private var glyphWanted: [Int] = []
    private var glyphWork: (generation: Int, ids: Set<Int>, cancelled: Bool, task: Task<Void, Never>)?
    private var glyphGeneration = 0
    private let glyphCompletions = GlyphCompletions()
    private var synchronousText = false
    private var glyphObservers: [UUID: GlyphObserver] = [:]
    var glyphPreparationCheckpoint: (@Sendable () async -> Void)?
    private(set) var glyphWorkerStartCount = 0, glyphCompletionCount = 0, lastAtlasFallbackTexts = 0
    var glyphCacheBytes: Int { glyphMeshes.bytes }
    var glyphCacheIDs: [Int] { glyphMeshes.keys }
    var glyphFailureCount: Int { glyphFailures.count }
    var pendingGlyphCount: Int { glyphWork?.ids.count ?? 0 }
    var textObserverCount: Int { glyphObservers.values.count { $0.owner != nil } }

    public func observeTextPreparation(id: UUID, owner: AnyObject, redraw: @escaping @MainActor @Sendable () -> Void) {
        glyphObservers = glyphObservers.filter { $0.value.owner != nil && $0.value.owner !== owner }
        glyphObservers[id] = GlyphObserver(owner: owner, redraw: redraw)
    }
    public func removeTextPreparationObserver(id: UUID) { glyphObservers[id] = nil }
    /// Contour coverage rasters per layer group (`coverage`): nil texture when nothing of the group lies in the region; `used`
    /// is the last frame (`coverageFrame`) that drew it. At most `coverageCacheLimit` bytes are kept, least recently used
    /// first out (never one the current frame uses, which stays within the frame budget).
    private(set) var coverageCache: [Int: (texture: MTLTexture?, band: Int, region: SceneBounds, used: Int)] = [:]
    private var coverageFrame = 0
    static let coverageCacheLimit = 128 * 1024 * 1024
    /// Bytes of the kept coverage rasters, for tests.
    var coverageCacheBytes: Int { coverageCache.values.reduce(0) { $0 + ($1.texture.map { $0.width * $0.height * 4 } ?? 0) } }
    /// Shape and glyph instances and mesh triangles the last `draw` encoded (culling drops those off screen), for tests.
    private(set) var lastEncodedItems = 0
    public nonisolated static var isAvailable: Bool { MTLCreateSystemDefaultDevice() != nil }
    /// A board's open in stages (`only`), so it shows early: its visible copper layers (with Multi-Layer and the drill hole
    /// layers), visible overlays, other visible layers, hidden layers; empty stages left out. Together they hold every layer
    /// drawn (the scene's and the drill hole layers). One stage: build it whole.
    public nonisolated static func openStages(of scene: PCBScene, view: PCBViewState) -> [Set<SceneLayer>] {
        let stages = Dictionary(grouping: scene.layers + [.pcb(PCBViewState.padHoles), .pcb(PCBViewState.viaHoles)]) { layer -> Int in
            guard let pcb = layer.pcb else { return 2 }
            guard view.shows(pcb) || view.showsMultiLayer(on: pcb), !isDrill(pcb) || view.showDrillHoles else { return 3 }
            if [0x0100, 0x0101].contains(pcb.rawValue >> 16) || pcb == PCBViewState.multiLayer || isDrill(pcb) { return 0 } // signal, plane
            return pcb.rawValue == 0x0103_0006 || pcb.rawValue == 0x0103_0007 ? 1 : 2 // top, bottom overlay
        }
        return stages.keys.sorted().map { Set(stages[$0]!) }
    }
    /// Per device, shared by every renderer and builder thread: the compiled shaders, the pipelines (net highlight overlays are
    /// rebuilt often) and one command queue (overlays only encode into the caller's command buffer).
    private nonisolated static let shared = Mutex<(libraries: [ObjectIdentifier: MTLLibrary], pipelines: [String: MTLRenderPipelineState],
                                                    queues: [ObjectIdentifier: MTLCommandQueue])>(([:], [:], [:]))
    private static var masks: [ObjectIdentifier: MTLTexture] = [:]
    /// One coverage mask per device and size, shared by the canvas and its overlays (cleared before each use), so an overlay
    /// batch or a rebuilt renderer does not allocate its own.
    static func sharedMask(device: MTLDevice, width: Int, height: Int) throws -> MTLTexture {
        if let shared = masks[ObjectIdentifier(device)], shared.width == width, shared.height == height { return shared }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.r8Unorm,width:width,height:height,mipmapped:false)
        d.usage = [.renderTarget,.shaderRead]; d.storageMode = .private
        guard let mask = device.makeTexture(descriptor:d) else { throw PCBRenderError("Cannot allocate GPU coverage mask.") }
        masks[ObjectIdentifier(device)] = mask
        return mask
    }
    /// The device's command queue and pipelines, compiled once (`shared`) and reused by every renderer and overlay batch.
    nonisolated static func pipelines(for device: MTLDevice) throws -> (queue: MTLCommandQueue, pipelines: MetalPipelines) {
        let id = ObjectIdentifier(device)
        let (queue, library) = try Self.shared.withLock { shared -> (MTLCommandQueue, MTLLibrary) in
            guard let queue = shared.queues[id] ?? device.makeCommandQueue() else { throw PCBRenderError("Metal GPU unavailable in this process/environment.") }
            let library = try shared.libraries[id] ?? device.makeLibrary(source: Self.shader, options: nil)
            shared.queues[id] = queue; shared.libraries[id] = library
            return (queue, library)
        }
        func pipeline(_ vertex: String, _ fragment: String, mask: Bool) throws -> MTLRenderPipelineState {
            let key = "\(id.hashValue)|\(vertex)|\(fragment)|\(mask)"
            if let cached = Self.shared.withLock({ $0.pipelines[key] }) { return cached }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex); d.fragmentFunction = library.makeFunction(name: fragment)
            let c = d.colorAttachments[0]!
            c.pixelFormat = mask ? .r8Unorm : .bgra8Unorm
            c.isBlendingEnabled = true
            if mask { c.rgbBlendOperation = .max; c.alphaBlendOperation = .max; c.sourceRGBBlendFactor = .one; c.destinationRGBBlendFactor = .one }
            else { c.sourceRGBBlendFactor = .sourceAlpha; c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.sourceAlphaBlendFactor = .one; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha }
            let state = try device.makeRenderPipelineState(descriptor: d)
            Self.shared.withLock { $0.pipelines[key] = state }
            return state
        }
        precondition(MemoryLayout<ShapeInstance>.stride == 96 && MemoryLayout<CameraUniform>.stride == 48)
        return (queue, MetalPipelines(
            analytic: try pipeline("shapeVertex", "shapeFragment", mask: true), mesh: try pipeline("meshVertex", "whiteFragment", mask: true),
            glyph: try pipeline("glyphVertex", "glyphFragment", mask: true), composite: try pipeline("fullVertex", "compositeFragment", mask: false),
            coverage: try pipeline("fullVertex", "coverageFragment", mask: true), solid: try pipeline("fullVertex", "coloredMeshFragment", mask: false),
            directAnalytic: try pipeline("shapeVertex", "coloredShapeFragment", mask: false), directMesh: try pipeline("meshVertex", "coloredMeshFragment", mask: false),
            directGlyph: try pipeline("glyphVertex", "coloredGlyphFragment", mask: false), directImage: try pipeline("shapeVertex", "imageFragment", mask: false),
            darkenAnalytic: try pipeline("shapeVertex", "darkenShapeFragment", mask: false), darkenMesh: try pipeline("meshVertex", "darkenMeshFragment", mask: false),
            darkenGlyph: try pipeline("glyphVertex", "darkenGlyphFragment", mask: false), darkenImage: try pipeline("shapeVertex", "darkenImageFragment", mask: false),
            darkenComposite: try pipeline("fullVertex", "darkenCompositeFragment", mask: false)))
    }
    /// Drawn as absent (editor-ux G4: what the edit overlay shows instead): costs O(sum over groups of min(group identities, hidden objects)) through each group's
    /// identity `positions` and per-object `slots`, never a group rebuild. Covers shapes, meshes, texts (glyphs, vector outlines,
    /// underlines), images, drill holes (drill-only pads too), both parts of the Multi-Layer split and coverage-fallback polygons
    /// (DF-771: their group's coverage raster, and only that group's, is dropped when its hidden ones change, so it is rasterized
    /// again without them).
    public var hidden: Set<SceneIdentity> = [] { didSet { if hidden != oldValue { hiddenChanged() } } }
    private var hiddenParts: [Int: HiddenParts] = [:]
    private func hiddenChanged() {
        let old = hiddenParts
        hiddenParts = [:]
        defer {
            for (g, parts) in old where parts.coverage != hiddenParts[g]?.coverage ?? [] { coverageCache[g] = nil }
            for (g, parts) in hiddenParts where parts.coverage != old[g]?.coverage ?? [] { coverageCache[g] = nil }
        }
        guard !hidden.isEmpty else { return }
        for (g, layer) in layers.enumerated() where layer.slots.count == layer.objects.count {
            var positions: [Int32] = []
            if layer.positions.count < hidden.count {
                for (identity, found) in layer.positions where hidden.contains(identity) { positions += found }
            } else {
                for identity in hidden { if let found = layer.positions[identity] { positions += found } }
            }
            guard !positions.isEmpty else { continue }
            var parts = HiddenParts(), other = false
            for p in positions.lazy.map(Int.init) {
                let slot = layer.slots[p]
                if slot >= 0 { parts.shapes.append(slot) } else if slot <= -2 { parts.mesh.append(layer.meshRanges[-2 - slot]) } else { other = true }
            }
            if other {
                for text in layer.texts where hidden.contains(text.identity) {
                    parts.texts.insert(text.id); parts.glyphs += text.atlasRanges
                    if let m = text.underlineMesh { parts.mesh.append(layer.meshRanges[m]) }
                }
                for (i, image) in layer.images.enumerated() where hidden.contains(image.identity) { parts.images.insert(i) }
                for (i, identity) in layer.coverageIdentities.enumerated() where hidden.contains(identity) { parts.coverage.insert(i) }
            }
            parts.shapes.sort(); parts.mesh.sort { $0.lowerBound < $1.lowerBound }; parts.glyphs.sort { $0.lowerBound < $1.lowerBound }
            hiddenParts[g] = parts
        }
    }
    /// `objectColors`: a PCB layer paints each object colour separately (net highlight overlays), else in its first object's colour.
    /// Cancellable: throws `CancellationError` when its task is cancelled. `patching`: a renderer of an earlier version (the one
    /// drawn), whose geometry of unchanged layer groups is reused (DF-225); the result equals a full build either way. Its pending
    /// groups are built. `only` (a staged open, `openStages`): the groups of other layers stay pending (draw nothing) for a
    /// later stage's renderer patching this one; the groups holding a text or an image (glyph atlas, text ids) are all built in
    /// the first stage that has one of them. Staged builds are not work-counted (an open, timed instead).
    public nonisolated init(scene: PCBScene, device: MTLDevice? = MTLCreateSystemDefaultDevice(), objectColors: Bool = false, textPreparation: TextPreparation = .synchronous,
                            patching previous: MetalPCBRenderer? = nil, only stage: Set<SceneLayer>? = nil) throws {
        self.textPreparation = textPreparation; self.objectColors = objectColors
        builtOnMainThread = pthread_main_np() != 0
        guard let device else { throw PCBRenderError("Metal GPU unavailable in this process/environment.") }
        let (queue, p) = try Self.pipelines(for: device)
        self.device = device; self.queue = queue; self.scene = scene
        analytic = p.analytic; mesh = p.mesh; glyph = p.glyph; composite = p.composite; coverage = p.coverage; solid = p.solid
        directAnalytic = p.directAnalytic; directMesh = p.directMesh; directImage = p.directImage; directGlyph = p.directGlyph
        darkenAnalytic = p.darkenAnalytic; darkenMesh = p.darkenMesh; darkenGlyph = p.darkenGlyph; darkenImage = p.darkenImage; darkenComposite = p.darkenComposite
        var geometry: [MetalLayerGeometry] = []
        let drawn: PCBScene, textGroups: [(SceneLayer, [Int], SceneColor?)], holes: [PCBSceneObject]
        /// Per group, the drawn renderer's geometry reused or patched (`patch`), or nil: built below. Nil: a full build.
        var reuse: [MetalLayerGeometry?]?
        var patchedCount = 0, patchedObjects = 0
        /// Patch work done and then dropped by a fallback to a full build, still counted.
        var discarded = (groups: 0, objects: 0)
        if let previous, let patched = try Self.patchedGroups(scene, previous, device: device, objectColors: objectColors, discarded: &discarded) {
            drawn = patched.drawn; textGroups = patched.groups; reuse = patched.reuse; holes = patched.holes
            patchedCount = patched.patched; patchedObjects = patched.objects; patchedByLineage = true
        } else {
            patchedByLineage = false
            // Drill holes are objects of their own layers, painted when the view shows them (editor-ux F4).
            drawn = scene.withDrillHoles()
            // As `Dictionary(grouping:by:)` on the layer, hashing once per run of one layer (a PCB scene is sorted by layer) and
            // reading objects through the buffer (an element read from the array copies the whole object in Debug).
            var grouped: [SceneLayer: [Int]] = [:]
            drawn.objects.withUnsafeBufferPointer { objects in
                var start = 0, i = -1
                while i + 1 < objects.count { // `while`: Debug iterates a range through generic witnesses
                    i += 1
                    guard i + 1 == objects.count || objects[i + 1].layer != objects[i].layer else { continue }
                    grouped[objects[i].layer, default: []] += [Int](unsafeUninitializedCapacity: i + 1 - start) { run, count in
                        while count < run.count { run[count] = start + count; count += 1 }
                    }
                    start = i + 1
                }
            }
            // Read in place: a copy of every object is what the pad-edit target (200 ms) cannot afford on a large board.
            let hasTint = drawn.objects.withUnsafeBufferPointer { o in o.indices.contains { o[$0].blendMode == .tint } }
            let groups: [(SceneLayer, [Int], SceneColor?)] = drawn.layers.flatMap { layer -> [(SceneLayer, [Int], SceneColor?)] in
                let indices = grouped[layer] ?? []
                // A PCB layer paints in its first object's colour (as Core Graphics), else the style's layer colour.
                if layer.pcb != nil {
                    // An unpoured polygon's tint fill (DF-1250) is its own group, drawn first: the style colour at `tintAlpha`.
                    let tint = objectColors || !hasTint ? [] : indices.filter { drawn.objects[$0].blendMode == .tint }
                    if !tint.isEmpty { let rest = indices.filter { drawn.objects[$0].blendMode != .tint }; return [(layer,tint,nil), (layer,rest,rest.first.flatMap { drawn.objects[$0].color })] }
                    return objectColors && !indices.isEmpty ? colorGroups(indices, in: drawn).map { (layer,$0.indices,$0.color) }
                        : [(layer,indices,indices.first.flatMap { drawn.objects[$0].color })]
                }
                // A run of directly painted, same-color, same-blend schematic objects shares one group (one instanced draw per
                // geometry kind): same-color opaque coverage composites identically in any order. Other objects stay single, in source order.
                func mergeable(_ a: PCBSceneObject, _ b: PCBSceneObject) -> Bool {
                    func image(_ o: PCBSceneObject) -> Bool { if case .image = o.geometry { true } else { false } }
                    return a.color == b.color && a.blendMode == b.blendMode && !image(a) && !image(b)
                        && metalUsesDirectPainting(a) && metalUsesDirectPainting(b)
                }
                var runs: [(SceneLayer, [Int], SceneColor?)] = []
                for index in indices {
                    if let last = runs.last?.1.last, mergeable(drawn.objects[last], drawn.objects[index]) { runs[runs.count-1].1.append(index) }
                    else { runs.append((layer,[index],drawn.objects[index].color)) }
                }
                return runs
            }
            // Net-name text on through-hole pads follows the Multi-Layer eye, just like their copper.
            textGroups = drawn.objects.withUnsafeBufferPointer { objects in groups.flatMap { layer, indices, color -> [(SceneLayer, [Int], SceneColor?)] in
                func hasMultiLayerText() -> Bool { // `while`: Debug iterates through generic witnesses
                    var k = 0
                    while k < indices.count { if case .text = objects[indices[k]].geometry, objects[indices[k]].multiLayer { return true }; k += 1 }
                    return false
                }
                guard hasMultiLayerText() else { return [(layer, indices, color)] }
                return [false, true].map { multi in (layer, indices.filter { objects[$0].multiLayer == multi }, color) }.filter { !$0.1.isEmpty }
            } }
            holes = Array(drawn.objects[scene.objects.count...])
            // DF-225: a scene changed from the drawn one (an edit, its undo, a library object hidden in edit mode) keeps the drawn
            // renderer's geometry of each group equal to one of its groups starting with the same object on the same layer, or at
            // the same position (immutable buffers, shared with its frames in flight), and patches such a group where only plain
            // objects (no text or image) changed, were added or removed (`patch`); the others are built below. Only when no group
            // to build has an image (they share the image budget) and both scenes have the same texts in the same order, moved at
            // most, each kept or patched group's at the same place in that order (texts share the glyph atlas and text ids: laid
            // out again in the drawn atlas, those built find their glyphs and get their ids); else a full build. Stroke text is
            // tracks, so its edit rebuilds only its layer group.
            if let previous, previous.device === device, previous.objectColors == objectColors {
                // The old drawn scene's objects through its buffers (an element read from an array copies the whole object in Debug).
                let oldObjects = previous.scene.objects, oldHoles = previous.holeObjects, count = oldObjects.count
                func plain(_ o: borrowing PCBSceneObject) -> Bool { switch o.geometry { case .text, .image: false; default: true } }
                struct Key: Hashable { let layer: SceneLayer, first: SceneIdentity? }
                reuse = try oldObjects.withUnsafeBufferPointer { olds in try oldHoles.withUnsafeBufferPointer { holes in try drawn.objects.withUnsafeBufferPointer { news -> [MetalLayerGeometry?]? in
                    func old(_ i: Int) -> UnsafePointer<PCBSceneObject> { i < count ? olds.baseAddress! + i : holes.baseAddress! + (i - count) }
                    /// The drawn group's objects matched in order with `indices`: equal, the same primitive changed, removed or
                    /// added; nil when a text or an image is not equal. `while`: Debug iterates through generic witnesses.
                    func match(_ kept: MetalLayerGeometry, _ indices: [Int]) -> GroupChange? {
                        var change = GroupChange(objects: indices), k = 0, j = 0
                        change.source.reserveCapacity(indices.count)
                        while j < indices.count {
                            let new = news.baseAddress! + indices[j]
                            if k < kept.objects.count {
                                let old = old(kept.objects[k])
                                if old.pointee == new.pointee { change.source.append(k); k += 1; j += 1; continue }
                                guard plain(old.pointee) else { return nil }
                                if old.pointee.identity == new.pointee.identity, plain(new.pointee) {
                                    change.encode.append(j); change.source.append(k); k += 1; j += 1; continue
                                }
                                change.removed.append(k); k += 1; continue
                            }
                            guard plain(new.pointee) else { return nil }
                            change.encode.append(j); change.source.append(-1); j += 1
                        }
                        while k < kept.objects.count { guard plain(old(kept.objects[k]).pointee) else { return nil }; change.removed.append(k); k += 1 }
                        return change
                    }
                    // Every old text in group order, where each group's start in it, the groups by their first object.
                    var oldTexts: [SceneText] = [], starts: [Int] = [], groups: [Key: [Int]] = [:]
                    for (g, kept) in previous.layers.enumerated() {
                        starts.append(oldTexts.count)
                        groups[Key(layer: kept.layer, first: kept.objects.first.map { old($0).pointee.identity }), default: []].append(g)
                        var k = 0
                        while k < kept.objects.count { if case let .text(t) = old(kept.objects[k]).pointee.geometry { oldTexts.append(t) }; k += 1 }
                    }
                    let samePositions = previous.layers.count == textGroups.count
                    var paired: [MetalLayerGeometry?] = [], texts = 0
                    pairing: for (n, (layer, indices, color)) in textGroups.enumerated() {
                        let start = texts
                        var k = 0, image = false
                        while k < indices.count {
                            switch news[indices[k]].geometry {
                            case let .text(b):
                                guard texts < oldTexts.count else { return nil }
                                var placed = b; placed.anchor = oldTexts[texts].anchor; placed.clipBounds = oldTexts[texts].clipBounds
                                guard placed == oldTexts[texts] else { return nil }
                                texts += 1
                            case .image: image = true
                            default: break
                            }
                            k += 1
                        }
                        var candidates = groups[Key(layer: layer, first: indices.first.map { news[$0].identity })] ?? []
                        if samePositions, previous.layers[n].layer == layer, !candidates.contains(n) { candidates.append(n) }
                        // The group colour comes from the first object of the whole layer, so an unchanged group can still need a new one.
                        var changes: [(Int, GroupChange)] = []
                        for g in candidates where starts[g] == start {
                            guard let change = match(previous.layers[g], indices) else { continue }
                            if change.unchanged, previous.layers[g].color == color {
                                var moved = previous.layers[g]; moved.objects = indices; paired.append(moved); continue pairing
                            }
                            changes.append((g, change))
                        }
                        for (g, change) in changes {
                            guard let patched = try patch(previous.layers[g], change, color: color, news, device: device) else { continue }
                            paired.append(patched); patchedCount += 1; patchedObjects += change.encode.count + change.removed.count; continue pairing
                        }
                        if image { return nil }
                        paired.append(nil)
                    }
                    return texts == oldTexts.count ? paired : nil
                } } }
                if reuse == nil { discarded.groups += patchedCount; discarded.objects += patchedObjects; patchedCount = 0; patchedObjects = 0 }
            }
        }
        // The drawn renderer's pending groups are built (no patch takes one: it has no slots); kept, their objects are unchanged,
        // so whether they hold a text or an image is known. Its text groups were all built or are all pending (`only`), so a
        // text group to build never meets a kept one with texts.
        var pendingText: [Int: Bool] = [:]
        if let kept = reuse { for g in kept.indices where kept[g]?.pending == true { pendingText[g] = kept[g]!.pendingText; reuse![g] = nil } }
        holeObjects = holes
        /// What the groups built in order share: the glyph atlas, text ids, the image budget and textures (only a group with a
        /// text or an image changes them).
        struct Shared { var imageByteBudget: Int, imageTextures: [ObjectIdentifier: MTLTexture], textCount: Int, glyphAtlas: GlyphAtlasBuilder }
        var shared = Shared(imageByteBudget: 128*1024*1024, imageTextures: [:], textCount: 0,
                            glyphAtlas: reuse != nil ? previous?.glyphAtlasBuilder ?? GlyphAtlasBuilder() : GlyphAtlasBuilder())
        /// One layer group's geometry.
        @Sendable func build(_ layer: SceneLayer, _ indices: [Int], _ color: SceneColor?, _ shared: inout Shared) throws -> MetalLayerGeometry {
            var bounds = SceneBounds.empty
            var coverageContours: [[[ScenePoint]]] = [], coverageIdentities: [SceneIdentity] = []
            var shapes: [ShapeInstance] = [], vertices: [SIMD4<Float>] = [], glyphs: [ShapeInstance] = []
            var shapeBoxes: [SceneBounds] = [], multiLayer: [Bool] = [], glyphBoxes: [SceneBounds] = [], glyphOwners: [Int] = [], meshes: [(range: Range<Int>, box: SceneBounds)] = []
            var texts: [MetalText] = [], images: [MetalImage] = []
            var slots: [Int] = []
            slots.reserveCapacity(indices.count)
            for index in indices {
                let object = drawn.objects[index]
                try validateMetalObject(object)
                let box = metalObjectBounds(object)
                bounds.include(box)
                switch try encodePlain(object, &vertices) {
                case let .shape(s)?: slots.append(shapes.count); shapes.append(s); shapeBoxes.append(box); multiLayer.append(object.multiLayer); continue
                case let .mesh(range)?: slots.append(-2 - meshes.count); meshes.append((range, box)); continue
                case nil: slots.append(-1)
                }
                var s = ShapeInstance(start: .zero, end: .zero, metrics: .zero, pad: .zero, hole: .zero, holeSize: .zero)
                switch object.geometry {
                case let .polygon(contours, _):
                    _ = try SceneTriangulation.coverageFallback(contours)
                    coverageContours.append(contours); coverageIdentities.append(object.identity); continue
                case let .image(value):
                    guard layer == .schematic else { throw PCBRenderError("Images require schematic painter order") }
                    let key = ObjectIdentifier(value.pixels), texture: MTLTexture
                    if let cached = shared.imageTextures[key] { texture = cached }
                    else {
                        guard value.pixels.rgba.count <= shared.imageByteBudget else { throw PCBRenderError("Scene images exceed 128 MiB texture budget") }
                        shared.imageByteBudget -= value.pixels.rgba.count
                        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba8Unorm,width:value.pixels.width,height:value.pixels.height,mipmapped:false)
                        descriptor.usage = .shaderRead
                        guard let allocated = device.makeTexture(descriptor:descriptor) else { throw PCBRenderError("Cannot allocate image texture") }
                        value.pixels.rgba.withUnsafeBytes { bytes in
                            allocated.replace(region:MTLRegionMake2D(0,0,value.pixels.width,value.pixels.height),mipmapLevel:0,withBytes:bytes.baseAddress!,bytesPerRow:value.pixels.width*4)
                        }
                        texture = allocated; shared.imageTextures[key] = texture
                    }
                    s.start = split(value.center)
                    s.pad = .init(Float(value.size.x)*(value.mirrored ? -1 : 1),Float(value.size.y),Float(try renderRotation(value.rotation)),2)
                    images.append(.init(identity:object.identity,texture:texture,shape:s,bounds:box)); continue
                case let .text(value):
                    let line = textLine(value, pixelHeight: GlyphAtlasBuilder.pixelHeight), laid = shared.glyphAtlas.layout(line)
                    let encoded = try glyphInstances(value, line, laid: laid, vector: true)
                    guard !laid.glyphs.isEmpty || !encoded.underline.isEmpty else { continue }
                    var textBounds = SceneBounds.empty, underlineMesh: Int?
                    for (g, glyphBox) in encoded.glyphs {
                        textBounds.include(glyphBox)
                        glyphs.append(g); glyphBoxes.append(glyphBox); glyphOwners.append(shared.textCount + 1)
                    }
                    if !encoded.underline.isEmpty {
                        let mesh = try SceneTriangulation.triangulate([encoded.underline]), first = vertices.count
                        for index in mesh.indices { vertices.append(split(mesh.vertices[Int(index)])) }
                        var box = SceneBounds.empty
                        for point in encoded.underline { box.include(point) }
                        underlineMesh = meshes.count
                        meshes.append((first..<vertices.count, box)); textBounds.include(box)
                    }
                    bounds.include(textBounds)
                    shared.textCount += 1
                    texts.append(.init(source: value, identity: object.identity, id: shared.textCount, bounds: textBounds, outlined: laid.outlined, underlineMesh: underlineMesh)); continue
                default: continue // encoded above
                }
            }
            // Multi-Layer pads and vias in cells of their own, after the others (`only`).
            let plain = shapes.indices.filter { !multiLayer[$0] }, through = shapes.indices.filter { multiLayer[$0] }
            let plainCells = chunked(plain.map { shapeBoxes[$0] }), throughCells = chunked(through.map { shapeBoxes[$0] }), glyphCells = chunked(glyphBoxes)
            shapes = plainCells.order.map { shapes[plain[$0]] } + throughCells.order.map { shapes[through[$0]] }
            // Each object's shape instance in that order.
            var sorted = [Int](repeating: 0, count: shapes.count), n = 0
            for o in plainCells.order { sorted[plain[o]] = n; n += 1 }
            for o in throughCells.order { sorted[through[o]] = n; n += 1 }
            for k in slots.indices where slots[k] >= 0 { slots[k] = sorted[slots[k]] }
            let shapeChunks = plainCells.chunks + throughCells.chunks.map { Chunk(range: $0.range.lowerBound + plain.count..<$0.range.upperBound + plain.count, bounds: $0.bounds) }
            if glyphCells.chunks.count > 1 { glyphs = glyphCells.order.map { glyphs[$0] }; glyphOwners = glyphCells.order.map { glyphOwners[$0] } }
            var ranges: [Int: [Range<Int>]] = [:]
            for (index, id) in glyphOwners.enumerated() {
                if let last = ranges[id]?.last, last.upperBound == index {
                    let position = ranges[id]!.count - 1
                    ranges[id]![position] = last.lowerBound..<(index + 1)
                }
                else { ranges[id, default: []].append(index..<index + 1) }
            }
            for index in texts.indices { texts[index].atlasRanges = ranges[texts[index].id] ?? [] }
            // Meshes are chunked by polygon (a pour spanning the board stays one piece, always on screen with it).
            let meshCells = chunked(meshes.map(\.box))
            var meshChunks: [Chunk] = [], meshRanges = meshes.map(\.range)
            if meshCells.chunks.count > 1 {
                var sorted: [SIMD4<Float>] = [], starts: [Int] = []
                sorted.reserveCapacity(vertices.count)
                for m in meshCells.order { meshRanges[m] = sorted.count..<sorted.count + meshes[m].range.count; starts.append(sorted.count); sorted += vertices[meshes[m].range] }
                starts.append(sorted.count)
                meshChunks = meshCells.chunks.map { Chunk(range: starts[$0.range.lowerBound]..<starts[$0.range.upperBound], bounds: $0.bounds) }
                vertices = sorted
            } else if !vertices.isEmpty { meshChunks = [Chunk(range: 0..<vertices.count, bounds: meshCells.chunks.first?.bounds ?? bounds)] }
            func buffer<T: BitwiseCopyable>(_ values: [T]) throws -> MTLBuffer? {
                if values.isEmpty { return nil }
                let allocated = values.withUnsafeBufferPointer { pointer in
                    device.makeBuffer(bytes: pointer.baseAddress!,length: values.count * MemoryLayout<T>.stride,options: .storageModeShared)
                }
                guard let b = allocated else { throw PCBRenderError("GPU geometry allocation failed.") }
                return b
            }
            let single = layer.pcb == nil || indices.count == 1 // schematic groups are one object or a mergeable run
            return .init(layer:layer,objects:indices,color:color,blendMode:single || indices.first.map({ drawn.objects[$0].blendMode == .tint }) == true ? drawn.objects[indices[0]].blendMode : .normal,direct:single && metalUsesDirectPainting(drawn.objects[indices[0]]),bounds:bounds,shapes:try buffer(shapes),shapeCount:shapes.count,mesh:try buffer(vertices),vertexCount:vertices.count,glyphs:try buffer(glyphs),glyphCount:glyphs.count,shapeChunks:shapeChunks,meshChunks:meshChunks,glyphChunks:glyphCells.chunks,multiLayerChunk:plainCells.chunks.count,multiLayerText:!texts.isEmpty && indices.allSatisfy { drawn.objects[$0].multiLayer },texts:texts,images:images,coverageContours:coverageContours,coverageIdentities:coverageIdentities,slots:slots,positions:drawn.objects.withUnsafeBufferPointer { identityPositions(indices, $0) },meshRanges:meshRanges)
        }
        // Groups to build without a text or an image share nothing: several are built concurrently first (a large board's
        // layers hold up to hundreds of thousands of objects each), the others in order, as before.
        /// Per group read, whether it holds no text or image (known for the drawn renderer's pending groups).
        var plain = pendingText.mapValues { !$0 }
        func isPlain(_ g: Int) -> Bool {
            if let known = plain[g] { return known }
            let known = drawn.objects.withUnsafeBufferPointer { objects in
                let indices = textGroups[g].1
                var k = 0 // `while`: Debug iterates through generic witnesses
                while k < indices.count { switch objects[indices[k]].geometry { case .text, .image: return false; default: k += 1 } }
                return true
            }
            plain[g] = known; return known
        }
        let builds = textGroups.indices.filter { reuse?[$0] == nil }
        // `only`: the groups to build of other layers stay pending (unread when this stage builds no text), those with a text
        // or an image all together.
        var deferred = Set<Int>()
        if let stage {
            let textNow = builds.contains { stage.contains(textGroups[$0].0) && !isPlain($0) }
            deferred = Set(builds.filter { !stage.contains(textGroups[$0].0) && (!textNow || isPlain($0)) })
        }
        let concurrent = builds.filter { !deferred.contains($0) && isPlain($0) }
        var prebuilt = [Result<MetalLayerGeometry, any Error>?](repeating: nil, count: concurrent.count)
        if concurrent.count > 1 {
            prebuilt.withUnsafeMutableBufferPointer { results in
                nonisolated(unsafe) let results = results // each iteration writes its own element
                DispatchQueue.concurrentPerform(iterations: concurrent.count) { k in
                    let (layer, indices, color) = textGroups[concurrent[k]]
                    var unused = Shared(imageByteBudget: 0, imageTextures: [:], textCount: 0, glyphAtlas: GlyphAtlasBuilder())
                    results[k] = Result { try build(layer, indices, color, &unused) }
                }
            }
        }
        let prebuiltGroups = Dictionary(uniqueKeysWithValues: zip(concurrent, prebuilt))
        for (group, (layer,indices,color)) in textGroups.enumerated() {
            try Task.checkCancellation()
            // Text ids count on across the groups, reused and patched ones included.
            if let kept = reuse?[group] { geometry.append(kept); shared.textCount += kept.texts.count; continue }
            if let built = prebuiltGroups[group] ?? nil { geometry.append(try built.get()); continue }
            if deferred.contains(group) {
                let single = layer.pcb == nil || indices.count == 1 // as `build`
                geometry.append(.init(layer: layer, objects: indices, color: color, blendMode: single || indices.first.map({ drawn.objects[$0].blendMode == .tint }) == true ? drawn.objects[indices[0]].blendMode : .normal,
                                      direct: single && metalUsesDirectPainting(drawn.objects[indices[0]]), bounds: .empty, shapes: nil, shapeCount: 0,
                                      mesh: nil, vertexCount: 0, glyphs: nil, glyphCount: 0, shapeChunks: [], meshChunks: [], glyphChunks: [],
                                      texts: [], images: [], coverageContours: [], pending: true, pendingText: plain[group].map { !$0 }))
                continue
            }
            geometry.append(try build(layer, indices, color, &shared))
        }
        layers = geometry
        pendingGroups = deferred.count; stagedScene = deferred.isEmpty ? nil : drawn
        patchedGroups = patchedCount; reusedGroups = (reuse?.count { $0 != nil } ?? 0) - patchedCount; builtGroups = geometry.count - reusedGroups - patchedGroups - pendingGroups
        builtObjects = geometry.indices.reduce(patchedObjects) { reuse?[$1] == nil && !deferred.contains($1) ? $0 + geometry[$1].objects.count : $0 }
        // Overlay renderers (`objectColors`), first builds and staged ones (the open, timed instead) are not counted.
        if previous != nil, !objectColors, stage == nil {
            WorkCount.record(.renderGroups, scene.document, count: builtGroups + patchedGroups + discarded.groups)
            WorkCount.record(.renderObjects, scene.document, count: builtObjects + discarded.objects)
        }
        // The same texts laid out in the same order (moved at most) found every glyph in the drawn atlas: the same atlas.
        glyphAtlasBuilder = shared.glyphAtlas
        atlas = if let previous, reuse != nil, shared.glyphAtlas.glyphCount == previous.glyphAtlasBuilder.glyphCount { previous.atlas }
            else { try shared.glyphAtlas.makeTexture(device: device, queue: queue) }
        paintingPasses = metalPaintingPlan(direct:geometry.map(\.direct))
    }
    deinit { glyphWork?.task.cancel() }
    /// DF-225 for a scene patched from the drawn one (`PCBScene.lineage`, both lineages still describing their scenes): the
    /// drawn scene with the drawn renderer's drill holes, those of the replaced pads and vias replaced in place (removed when they
    /// have none now, after the others when they had none: a full build orders them otherwise, which only reorders their group's
    /// instances), its layer groups, and the drawn renderer's geometry of each: reused for a layer without a replaced run (its
    /// object indices moved by the runs before it: each layer's objects are one block of the scene, sorted by layer), else
    /// patched with only the runs' objects (and replaced holes) that differ from the drawn ones (`patch`) or nil (built). The same
    /// groups as comparing every object, without reading the others. A changed layer's tint group (unpoured polygons' fills) is
    /// patched the same way from its polygon runs' fills, added (built) when they bring the layer's first fill, dropped when they
    /// take its last (DF-1460). Nil (compare them) when the lineage does not join the two scenes, the layers differ, a run holds a
    /// text or an image (they share the glyph atlas and text ids) or a tint fill outside a polygon run, a changed layer has two
    /// other groups (Multi-Layer text) or a group holding a text or an image cannot be patched.
    private nonisolated static func patchedGroups(_ scene: PCBScene, _ previous: MetalPCBRenderer, device: MTLDevice, objectColors: Bool, discarded: inout (groups: Int, objects: Int)) throws
        -> (drawn: PCBScene, groups: [(SceneLayer, [Int], SceneColor?)], reuse: [MetalLayerGeometry?], holes: [PCBSceneObject], patched: Int, objects: Int)? {
        guard previous.device === device, !objectColors, !previous.objectColors, let lineage = scene.lineage, lineage.describes(scene.objects),
              let base = previous.scene.lineage, base.describes(previous.scene.objects) else { return nil }
        guard let runs = lineage === base ? [] : lineage.base === base ? lineage.runs : nil else { return nil }
        let oldCount = previous.scene.objects.count, newCount = scene.objects.count, total = newCount - oldCount
        /// Each run's first index in the new scene.
        var starts: [Int] = [], shift = 0
        for run in runs { starts.append(run.range.lowerBound + shift); shift += run.count - run.range.count }
        /// How far an old object index moves: by the runs ending at or before it (all of them for a drill hole).
        func delta(_ i: Int) -> Int { i >= oldCount ? total : runs.reduce(0) { $1.range.upperBound <= i ? $0 + $1.count - $1.range.count : $0 } }
        /// Whether `range` of `objects` holds no text or image, nor a tint fill outside a polygon run (`while`: Debug iterates
        /// through generic witnesses).
        func plain(_ objects: [PCBSceneObject], _ range: Range<Int>, polygon: Bool) -> Bool {
            objects.withUnsafeBufferPointer { objects in
                var i = range.lowerBound
                while i < range.upperBound {
                    switch objects[i].geometry { case .text, .image: return false; default: if !polygon, objects[i].blendMode == .tint { return false }; i += 1 }
                }
                return true
            }
        }
        func isPolygon(_ n: Int) -> Bool { if case .polygon = runs[n].identity { true } else { false } }
        guard runs.indices.allSatisfy({ plain(previous.scene.objects, runs[$0].range, polygon: isPolygon($0)) && plain(scene.objects, starts[$0]..<starts[$0] + runs[$0].count, polygon: isPolygon($0)) }) else { return nil }
        // A polygon run (an unpoured polygon's drawing, DF-1460) splits into its tint fill, in its layer's tint group (which the run may
        // add or drop), and the rest, in the layer's other group: its old and new objects (scene indices) in each.
        var split: [Int: (old: (tint: [Int], rest: [Int]), new: (tint: [Int], rest: [Int]))] = [:]
        for n in runs.indices where isPolygon(n) {
            func parts(_ objects: [PCBSceneObject], _ range: Range<Int>) -> (tint: [Int], rest: [Int]) {
                objects.withUnsafeBufferPointer { o in (range.filter { o[$0].blendMode == .tint }, range.filter { o[$0].blendMode != .tint }) }
            }
            split[n] = (parts(previous.scene.objects, runs[n].range), parts(scene.objects, starts[n]..<starts[n] + runs[n].count))
        }
        /// Run n's old and new object counts in a layer's tint group (`tint`) or its other group, its p-th new object there and
        /// where old object i sits among its old ones there. Any other run is all in the other group.
        func partOld(_ n: Int, _ tint: Bool) -> Int { split[n].map { tint ? $0.old.tint.count : $0.old.rest.count } ?? (tint ? 0 : runs[n].range.count) }
        func partNew(_ n: Int, _ tint: Bool) -> Int { split[n].map { tint ? $0.new.tint.count : $0.new.rest.count } ?? (tint ? 0 : runs[n].count) }
        func partAt(_ n: Int, _ p: Int, _ tint: Bool) -> Int { split[n].map { tint ? $0.new.tint[p] : $0.new.rest[p] } ?? starts[n] + p }
        func partPosition(_ n: Int, _ i: Int, _ tint: Bool) -> Int { split[n].map { (tint ? $0.old.tint : $0.old.rest).firstIndex(of: i) ?? .max } ?? i - runs[n].range.lowerBound }
        // The replaced pads' and vias' drill holes (`drillHoleObjects`: the first of their objects with one, else a drill-only one).
        var fresh: [SceneIdentity: [PCBSceneObject]] = [:], order: [SceneIdentity] = []
        for (n, run) in runs.enumerated() where run.identity.kind == .pads || run.identity.kind == .vias {
            if fresh[run.identity] == nil { fresh[run.identity] = []; order.append(run.identity) }
            guard fresh[run.identity]!.isEmpty else { continue }
            for i in starts[n]..<starts[n] + run.count where !scene.objects[i].holes.isEmpty { fresh[run.identity] = drillHoles(of: scene.objects[i]); break }
        }
        if !fresh.isEmpty { for object in scene.drillOnly where fresh[object.identity]?.isEmpty == true { fresh[object.identity] = drillHoles(of: object) } }
        guard fresh.values.allSatisfy({ $0.count <= 1 }) else { return nil }
        // A drill-only object outside the replaced runs must be unchanged (its holes are reused as they are).
        guard scene.drillOnly.filter({ fresh[$0.identity] == nil }) == previous.scene.drillOnly.filter({ fresh[$0.identity] == nil }) else { return nil }
        var holes = previous.holeObjects, removedHoles: [Int] = [], encodedHoles = Set<Int>(), placed = Set<SceneIdentity>()
        if !fresh.isEmpty {
            for p in holes.indices {
                guard let hole = fresh[holes[p].identity] else { continue }
                if placed.insert(holes[p].identity).inserted, let hole = hole.first { if hole != holes[p] { encodedHoles.insert(p) }; holes[p] = hole } else { removedHoles.append(p) }
            }
            for p in removedHoles.reversed() { holes.remove(at: p) }
            encodedHoles = Set(encodedHoles.map { p in p - removedHoles.count { $0 < p } })
            for id in order where !placed.contains(id) { if let hole = fresh[id]!.first { encodedHoles.insert(holes.count); holes.append(hole) } }
        }
        let addedHoles = previous.holeObjects.count - removedHoles.count..<holes.count
        let drawn = runs.isEmpty && fresh.isEmpty ? previous.stagedScene ?? scene.appending(drillHoles: holes) : scene.appending(drillHoles: holes)
        var layers: [SceneLayer] = [], groupsOf: [SceneLayer: Int] = [:]
        for kept in previous.layers { if layers.last != kept.layer { layers.append(kept.layer) }; if kept.blendMode != .tint { groupsOf[kept.layer, default: 0] += 1 } }
        guard layers == drawn.layers else { return nil }
        let holesChanged = !encodedHoles.isEmpty || !removedHoles.isEmpty
        let changed = Set(runs.map(\.layer)).union(holesChanged ? [.pcb(PCBViewState.padHoles), .pcb(PCBViewState.viaHoles)] : [])
        var groups: [(SceneLayer, [Int], SceneColor?)] = [], reuse: [MetalLayerGeometry?] = [], patched = 0, encoded = 0, tinted = Set<SceneLayer>()
        return try drawn.objects.withUnsafeBufferPointer { objects in
            /// A changed layer's group (`tint`: its tint group) from its drawn objects `kept` (old indices, ascending; none for a tint
            /// group the runs add): the layer's runs in order, a run's objects in this group take the places of those it replaced,
            /// extra ones are removed or added after them; the other objects move by the runs before them.
            func groupChange(_ kept: [Int], on layer: SceneLayer, tint: Bool) -> GroupChange {
                var change = GroupChange(), k = 0 // `while`: Debug iterates through generic witnesses
                func append(_ index: Int, _ source: Int, encode: Bool) {
                    if encode { change.encode.append(change.objects.count) }
                    change.objects.append(index); change.source.append(source)
                }
                let layerRuns = runs.indices.filter { runs[$0].layer == layer }
                var shift = kept.first.map { first in runs.indices.reduce(0) { runs[$1].layer != layer && runs[$1].range.upperBound <= first ? $0 + runs[$1].count - runs[$1].range.count : $0 } } ?? 0
                var r = 0
                func pass() {
                    let n = layerRuns[r], old = partOld(n, tint)
                    for p in old..<max(old, partNew(n, tint)) { append(partAt(n, p, tint), -1, encode: true) }
                    shift += runs[n].count - runs[n].range.count; r += 1
                }
                while k < kept.count {
                    let i = kept[k]
                    while r < layerRuns.count, runs[layerRuns[r]].range.upperBound <= i { pass() }
                    if r < layerRuns.count, runs[layerRuns[r]].range.contains(i) {
                        let n = layerRuns[r], p = partPosition(n, i, tint)
                        if p < partNew(n, tint) { let j = partAt(n, p, tint); append(j, k, encode: objects[j] != previous.scene.objects[i]) } else { change.removed.append(k) }
                    } else { append(i + shift, k, encode: false) }
                    k += 1
                }
                while r < layerRuns.count { pass() }
                return change
            }
            for kept in previous.layers {
                guard changed.contains(kept.layer) else {
                    var moved = kept
                    if let first = kept.objects.first, case let d = delta(first), d != 0 {
                        moved.objects = kept.objects.withUnsafeBufferPointer { old in
                            [Int](unsafeUninitializedCapacity: old.count) { out, count in while count < out.count { out[count] = old[count] + d; count += 1 } }
                        }
                    }
                    groups.append((kept.layer, moved.objects, kept.color)); reuse.append(moved)
                    continue
                }
                // An unpoured polygon's tint fills (DF-1250) are their layer's first group, patched like the other one.
                let tint = kept.blendMode == .tint
                if tint { tinted.insert(kept.layer) }
                guard tint || groupsOf[kept.layer] == 1, let first = kept.objects.first else { discarded = (patched, encoded); return false }
                var change = GroupChange(), k = 0 // `while`: Debug iterates through generic witnesses
                func append(_ index: Int, _ source: Int, encode: Bool) {
                    if encode { change.encode.append(change.objects.count) }
                    change.objects.append(index); change.source.append(source)
                }
                if first < oldCount, !tint, !tinted.contains(kept.layer) {
                    // A tint group the runs add (a polygon left unpoured or restored): built, before the layer's other group.
                    let added = groupChange([], on: kept.layer, tint: true).objects
                    if !added.isEmpty { groups.append((kept.layer, added, nil)); reuse.append(nil) }
                }
                if first >= oldCount { // a drill hole layer
                    while k < kept.objects.count {
                        let p = kept.objects[k] - oldCount
                        if removedHoles.contains(p) { change.removed.append(k) } else {
                            let q = p - removedHoles.count { $0 < p }
                            append(newCount + q, k, encode: encodedHoles.contains(q))
                        }
                        k += 1
                    }
                    for q in addedHoles where holes[q].layer == kept.layer { append(newCount + q, -1, encode: true) }
                } else { change = groupChange(kept.objects, on: kept.layer, tint: tint) }
                if tint, change.objects.isEmpty { continue } // the fills went (the polygon poured or deleted): no tint group
                let color = tint ? nil : change.objects.first.flatMap { objects[$0].color }
                groups.append((kept.layer, change.objects, color))
                if change.unchanged, kept.color == color { var moved = kept; moved.objects = change.objects; reuse.append(moved) }
                else if let geometry = try patch(kept, change, color: color, objects, device: device) {
                    reuse.append(geometry); patched += 1; encoded += change.encode.count + change.removed.count
                } else if kept.texts.isEmpty, kept.images.isEmpty { reuse.append(nil) }
                else { discarded = (patched, encoded); return false }
            }
            return true
        } ? (drawn, groups, reuse, holes, patched, encoded) : nil
    }
    /// Each layer group's geometry, its buffers byte for byte, for tests comparing a patched renderer with a full build.
    var geometryDigest: [Data] {
        layers.map { g in
            func bytes(_ buffer: MTLBuffer?, _ stride: Int, _ count: Int) -> Data { buffer.map { Data(bytes: $0.contents(), count: stride * count) } ?? Data() }
            let chunks = [g.shapeChunks, g.meshChunks, g.glyphChunks].map { $0.map { "\($0.range) \($0.bounds)" } }
            let texts = g.texts.map { "\($0.id) \($0.bounds) \($0.outlined) \($0.atlasRanges) \($0.source)" }
            return Data("\(g.layer) \(g.objects) \(String(describing: g.color)) \(g.blendMode) \(g.direct) \(g.bounds) \(chunks) \(g.multiLayerChunk) \(g.multiLayerText) \(texts) \(g.images.count) \(g.coverageContours)".utf8)
                + bytes(g.shapes, MemoryLayout<ShapeInstance>.stride, g.shapeCount) + bytes(g.mesh, MemoryLayout<SIMD4<Float>>.stride, g.vertexCount)
                + bytes(g.glyphs, MemoryLayout<ShapeInstance>.stride, g.glyphCount)
        }
    }

    /// Each layer group's drawn geometry as a patched renderer and a full build share it whatever its instance order and cells:
    /// its layer, colour, painting, texts, images and object count, then its shape instances (hidden ones left out), mesh
    /// triangles (zeroed ones left out) and glyph instances, each sorted, for tests.
    var geometryInstances: [[String]] {
        layers.map { g in
            func items(_ buffer: MTLBuffer?, _ stride: Int, _ count: Int, skip: (Data) -> Bool) -> [String] {
                guard let buffer else { return [] }
                return (0..<count).map { Data(bytes: buffer.contents() + $0 * stride, count: stride) }.filter { !skip($0) }.map { $0.base64EncodedString() }.sorted()
            }
            let hidden = withUnsafeBytes(of: hiddenShape) { Data($0) }
            let texts = g.texts.map { "\($0.bounds) \($0.outlined) \($0.source)" }
            return ["\(g.layer) \(g.objects.count) \(String(describing: g.color)) \(g.blendMode) \(g.direct) \(g.multiLayerText) \(texts) \(g.images.count) \(g.coverageContours)"]
                + items(g.shapes, MemoryLayout<ShapeInstance>.stride, g.shapeCount) { $0 == hidden }
                + items(g.mesh, 3 * MemoryLayout<SIMD4<Float>>.stride, g.vertexCount / 3) { $0.allSatisfy { $0 == 0 } }
                + items(g.glyphs, MemoryLayout<ShapeInstance>.stride, g.glyphCount) { _ in false }
        }
    }

    /// Synchronous callers retain deterministic exports, including PNG from an interactive renderer with a suspended worker.
    private func glyphMesh(_ id: Int, _ text: SceneText) -> GlyphMesh? {
        if let cached = glyphMeshes[id] { return cached.vertexCount + cached.edgeCount > 0 ? cached : nil }
        guard textPreparation == .synchronous || synchronousText else { return nil }
        let mesh = Self.buildGlyphMesh(text, device: device, limits: nil)
        glyphMeshes.insert(mesh ?? .init(triangles: nil, vertexCount: 0, edges: nil, edgeCount: 0), for: id, bytes: mesh?.bytes ?? 128)
        return mesh
    }
    private nonisolated static func buildGlyphMesh(_ text: SceneText, device: MTLDevice, limits: GlyphLimits?) -> GlyphMesh? {
        var glyphText = text; glyphText.underline = false // The underline mesh draws at every zoom, beside the glyph atlas.
        let outline = if let limits { glyphText.limitedOutlineMesh(glyphs: limits.glyphs, points: limits.points, work: limits.work) } else { glyphText.outlineMesh() }
        guard let outline, !Task.isCancelled else { return nil }
        let edgeCount = outline.rings.reduce(0) { $0 + ($1.count > 1 ? $1.count : 0) }
        let bytes = outline.mesh.indices.count * MemoryLayout<SIMD4<Float>>.stride + edgeCount * MemoryLayout<ShapeInstance>.stride + 128
        if let limits, bytes > limits.textBytes { return nil }
        let triangles = outline.mesh.indices.map { split(outline.mesh.vertices[Int($0)]) }
        var edges: [ShapeInstance] = []
        for ring in outline.rings where ring.count > 1 {
            guard !Task.isCancelled else { return nil }
            for (a, b) in zip(ring, ring.dropFirst() + [ring[0]]) {
                // Zero width: the shader's half-pixel minimum, an antialiased one-pixel line along the edge.
                edges.append(ShapeInstance(start: split(a), end: split(b), metrics: .zero, pad: .zero, hole: .zero, holeSize: .zero))
            }
        }
        func buffer<T: BitwiseCopyable>(_ values: [T]) -> MTLBuffer? {
            values.isEmpty ? nil : values.withUnsafeBufferPointer { device.makeBuffer(bytes: $0.baseAddress!, length: values.count * MemoryLayout<T>.stride, options: .storageModeShared) }
        }
        let glyphs = GlyphMesh(triangles: buffer(triangles), vertexCount: triangles.count, edges: buffer(edges), edgeCount: edges.count)
        // A failed allocation is not cached: nothing draws this frame and a later one retries.
        guard (glyphs.triangles != nil) == (glyphs.vertexCount > 0), (glyphs.edges != nil) == (glyphs.edgeCount > 0) else { return nil }
        if let limits, glyphs.bytes > limits.textBytes { return nil }
        return glyphs.vertexCount + glyphs.edgeCount > 0 ? glyphs : nil
    }

    private func installGlyphResults() {
        guard let active = glyphWork else { return }
        let completed = glyphCompletions.state.withLock { state -> [GlyphCompletions.Result]? in
            guard state.generation == active.generation, let results = state.results else { return nil }
            state.results = nil; return results
        }
        guard let completed else { return }
        glyphWork = nil
        guard !active.cancelled, !active.task.isCancelled else { return }
        for result in completed {
            if let mesh = result.mesh, mesh.bytes <= glyphLimits.textBytes, mesh.bytes <= glyphLimits.cacheBytes {
                glyphMeshes.insert(mesh, for: result.id, bytes: mesh.bytes)
            } else { glyphFailures.insert(true, for: result.id, bytes: 1) }
        }
    }

    private func prepareGlyphs(_ wanted: [MetalText]) {
        guard textPreparation == .interactive, !synchronousText, !Task.isCancelled else { return }
        let ids = wanted.map(\.id), visible = Set(ids)
        if glyphWanted != ids {
            glyphWanted = ids; glyphAttempts = []
            if var active = glyphWork, !active.ids.isSubset(of: visible) {
                active.cancelled = true; active.task.cancel(); glyphWork = active
            }
        }
        guard glyphWork == nil, glyphLimits.textBytes > 0, glyphLimits.cacheBytes > 0,
              glyphLimits.batchBytes >= glyphLimits.textBytes else { return }
        let count = min(8, glyphLimits.batchBytes / glyphLimits.textBytes)
        let batch = Array(wanted.filter { !glyphAttempts.contains($0.id) && glyphFailures[$0.id] != true && glyphMeshes[$0.id] == nil }.prefix(count))
        guard !batch.isEmpty else { return }
        let texts = batch.map { ($0.id, $0.source) }, limits = glyphLimits, device = device, box = glyphCompletions, checkpoint = glyphPreparationCheckpoint
        glyphAttempts.formUnion(batch.map(\.id)); glyphGeneration += 1; glyphWorkerStartCount += 1
        let generation = glyphGeneration
        box.state.withLock { $0.generation = generation; $0.results = nil }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            await checkpoint?()
            var results: [GlyphCompletions.Result] = []
            for (id, text) in texts {
                guard !Task.isCancelled else { break }
                let mesh = Self.buildGlyphMesh(text, device: device, limits: limits)
                guard !Task.isCancelled else { break }
                results.append(.init(id: id, mesh: mesh))
            }
            let staged = box.state.withLock { state -> Bool in
                guard state.generation == generation else { return false }
                state.results = Task.isCancelled ? [] : results; return true
            }
            if staged {
                await MainActor.run { [weak self] in
                    guard let self, glyphWork?.generation == generation else { return }
                    glyphCompletionCount += 1
                    glyphObservers = glyphObservers.filter { $0.value.owner != nil }
                    for observer in glyphObservers.values where observer.owner != nil { observer.redraw() }
                }
            }
        }
        glyphWork = (generation, Set(batch.map(\.id)), false, task)
    }
    /// The coverage raster of a layer group's rejected contours for `view` and how screen pixels map onto it, nil when none is
    /// on screen (`coverageRaster`), kept per group.
    private func coverage(_ index: Int, _ polygons: [[[ScenePoint]]], view: PCBViewState, width: Int, height: Int, budget: inout Int, later: Int) throws -> (texture: MTLTexture, map: SIMD4<Float>)? {
        guard !polygons.isEmpty else { return nil }
        let kept: CoverageRaster? = coverageCache[index].map { ($0.texture, $0.band, $0.region) }
        if let fresh = try Self.coverageRaster(polygons, kept: kept, view: view, width: width, height: height, budget: budget, later: later, device: device) {
            // Command buffers retain the texture they sample, so replacing it never disturbs a frame in flight.
            coverageCache[index] = (fresh.texture, fresh.band, fresh.region, coverageFrame)
            while coverageCacheBytes > Self.coverageCacheLimit,
                  let stale = coverageCache.filter({ $0.value.used != coverageFrame }).min(by: { $0.value.used < $1.value.used })?.key {
                coverageCache[stale] = nil
            }
        }
        coverageCache[index]?.used = coverageFrame
        guard let raster = coverageCache[index] else { return nil }
        return try Self.coverageUse((raster.texture, raster.band, raster.region), view: view, width: width, height: height, budget: &budget)
    }
    /// A coverage raster of rejected contours for `view`, nil while `kept` still serves it (the view inside it at the same zoom
    /// band): rasterized at a quarter-octave scale at or finer than the view, over the viewport plus a quarter on each side (the
    /// viewport alone, at the view's scale, when that would exceed 8192 pixels or leave too little of the frame's 128 MiB
    /// `budget` for a viewport-sized raster of each of the `later` coverage layers still to draw this frame). Shared by the
    /// layer groups (`coverage`) and the overlay batches.
    /// shortcut: pathological contours use Core Graphics coverage; measure cost before claiming 120 Hz.
    nonisolated static func coverageRaster(_ polygons: [[[ScenePoint]]], kept: CoverageRaster?, view: PCBViewState, width: Int, height: Int,
                                           budget: Int, later: Int, device: MTLDevice) throws -> CoverageRaster? {
        let room = budget - later * width * height * 4
        let halfX = Double(width) * view.ticksPerPixel / 2, halfY = Double(height) * view.ticksPerPixel / 2
        let shown = SceneBounds(minX: view.center.x - halfX, minY: view.center.y - halfY, maxX: view.center.x + halfX, maxY: view.center.y + halfY)
        let band = Int(floor(log2(view.ticksPerPixel) * 4))
        if let kept, kept.band == band, kept.region.minX <= shown.minX, kept.region.maxX >= shown.maxX,
           kept.region.minY <= shown.minY, kept.region.maxY >= shown.maxY, (kept.texture.map { $0.width * $0.height * 4 } ?? 0) <= max(room, width * height * 4) { return nil }
        // Sized from the integer frame size (never from world-coordinate differences, which round up a pixel far from
        // the origin): the viewport plus a quarter each side at the band scale, else exactly the frame at the view's scale.
        var scale = exp2(Double(band) / 4)
        var w = Int(ceil(Double(width) * 1.5 * view.ticksPerPixel / scale)), h = Int(ceil(Double(height) * 1.5 * view.ticksPerPixel / scale))
        if w > 8192 || h > 8192 || w * h * 4 > room { scale = view.ticksPerPixel; w = width; h = height }
        let region = SceneBounds(minX: view.center.x - Double(w) * scale / 2, minY: view.center.y - Double(h) * scale / 2,
                                 maxX: view.center.x + Double(w) * scale / 2, maxY: view.center.y + Double(h) * scale / 2)
        var texture: MTLTexture?
        if let image = try contourCoverageImage(polygons,view:PCBViewState(center:region.center,ticksPerPixel:scale),width:w,height:h,byteBudget:budget) {
            guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { throw PCBRenderError("Cannot read retained contour coverage.") }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba8Unorm,width:w,height:h,mipmapped:false)
            descriptor.usage = .shaderRead
            texture = device.makeTexture(descriptor:descriptor)
            guard let texture else { throw PCBRenderError("Cannot allocate retained contour coverage texture.") }
            texture.replace(region:MTLRegionMake2D(0,0,w,h),mipmapLevel:0,withBytes:bytes,bytesPerRow:image.bytesPerRow)
        }
        return (texture, band, region)
    }
    /// `raster`'s texture, taken from the frame's `budget`, and how screen pixels map onto it (u, v = pixel * xy + zw); nil
    /// without a texture (nothing in its region).
    nonisolated static func coverageUse(_ raster: CoverageRaster, view: PCBViewState, width: Int, height: Int, budget: inout Int) throws -> (texture: MTLTexture, map: SIMD4<Float>)? {
        guard let texture = raster.texture else { return nil }
        guard texture.width * texture.height * 4 <= budget else { throw PCBRenderError("Retained contour coverage exceeds the bounded 128 MiB frame texture budget; reduce viewport size or use Core Graphics.") }
        budget -= texture.width * texture.height * 4
        // Screen pixel (y down) -> world -> raster (row 0 at the region's top), with the view's flip.
        let f = view.flipped ? -1.0 : 1.0, t = view.ticksPerPixel, r = raster.region
        return (texture, SIMD4(Float(t * f / r.width), Float(t / r.height),
                               Float((view.center.x - Double(width) / 2 * t * f - r.minX) / r.width), Float((r.maxY - view.center.y - Double(height) / 2 * t) / r.height)))
    }
    public func makeTarget(width: Int, height: Int) throws -> MTLTexture {
        guard width > 0, height > 0, width <= 8192, height <= 8192 else { throw PCBRenderError("GPU target must be 1...8192 pixels.") }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,width: width,height: height,mipmapped: false)
        descriptor.usage = [.renderTarget,.shaderRead]; descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw PCBRenderError("GPU render target allocation failed.") }
        return texture
    }
    /// Returns an uncommitted frame. Register completion handlers, then commit; read GPU timestamps after completion.
    /// `dim` (straight RGBA) fades the scene, then `overlay` (net highlight and colours, same device, built with `objectColors`)
    /// is painted on top unfaded, its lines at least `overlayMinimumLineWidth` pixels, then the `overlays` batches (same device)
    /// above all, in order.
    public func draw(to target: MTLTexture, view: PCBViewState, style: PCBRenderStyle = .init(), drawable: CAMetalDrawable? = nil,
                     dim: SIMD4<Float>? = nil, overlay: MetalPCBRenderer? = nil,
                     overlayMinimumLineWidth: Double = 0, overlays: [MetalOverlayBatch] = [],
                     labels: MetalPCBRenderer? = nil, labelsAfter: Int = 0) throws -> (commandBuffer: MTLCommandBuffer, cpuEncodeMilliseconds: Double) {
        try Task.checkCancellation()
        try validateMetalStyle(style)
        try validateRenderSize(target.width,target.height,view)
        try validateMetalPrecision(scene.bounds, view)
        guard Float(view.center.x).isFinite, Float(view.center.y).isFinite else { throw PCBRenderError("GPU camera coordinates exceed finite Float storage.") }
        guard target.pixelFormat == .bgra8Unorm, target.sampleCount == 1, target.textureType == .type2D,
              target.device === device, target.usage.contains(.renderTarget) else {
            throw PCBRenderError("Canvas target must be a single-sample bgra8Unorm 2D render target on this GPU.")
        }
        let start = ContinuousClock.now
        guard let command = queue.makeCommandBuffer() else { throw PCBRenderError("Cannot create GPU frame.") }
        var draws = try encode(command, to: target, view: view, style: style, clear: true)
        if var dim {
            let descriptor = MTLRenderPassDescriptor(); let attachment = descriptor.colorAttachments[0]!
            attachment.texture = target; attachment.loadAction = .load; attachment.storeAction = .store
            guard let encoder = command.makeRenderCommandEncoder(descriptor:descriptor) else { throw PCBRenderError("GPU encoder unavailable.") }
            encoder.setRenderPipelineState(solid); encoder.setFragmentBytes(&dim,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
            encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3); encoder.endEncoding(); draws += 1
        }
        if let overlay {
            guard overlay.device === device else { throw PCBRenderError("Overlay renderer must use the canvas GPU.") }
            try validateMetalPrecision(overlay.scene.bounds, view)
            var top = style; top.board = nil; top.minimumLineWidth = overlayMinimumLineWidth
            draws += try overlay.encode(command, to: target, view: view, style: top, clear: false)
        }
        // `labels` (the net labels, vector text, same device) paint after the first `labelsAfter` batches (the grid), below the rest.
        func encodeLabels() throws {
            guard let labels else { return }
            guard labels.device === device else { throw PCBRenderError("Label renderer must use the canvas GPU.") }
            try validateMetalPrecision(labels.scene.bounds, view)
            var top = style; top.board = nil; top.minimumLineWidth = 0
            draws += try labels.encode(command, to: target, view: view, style: top, clear: false)
        }
        if labelsAfter <= 0 { try encodeLabels() }
        for (index, batch) in overlays.enumerated() {
            if index == labelsAfter && labelsAfter > 0 { try encodeLabels() }
            guard !batch.isEmpty else { continue }
            guard batch.device === device else { throw PCBRenderError("Overlay batch must use the canvas GPU.") }
            try validateMetalPrecision(batch.bounds, view)
            var top = style; top.board = nil; top.minimumLineWidth = 0
            draws += try batch.encode(command, to: target, view: view, style: top)
        }
        if labelsAfter >= overlays.count && labelsAfter > 0 { try encodeLabels() }
        lastDrawCalls = draws
        if let drawable { command.present(drawable) }
        let milliseconds = (ContinuousClock.now-start) / .milliseconds(1)
        return (command,milliseconds)
    }
    /// Encodes the scene's passes into `command`; returns the draw calls.
    private func encode(_ command: MTLCommandBuffer, to target: MTLTexture, view: PCBViewState, style: PCBRenderStyle, clear: Bool) throws -> Int {
        installGlyphResults()
        var wanted: [MetalText] = [], wantedIDs: Set<Int> = []
        lastAtlasFallbackTexts = 0
        defer { prepareGlyphs(wanted) }
        if layers.contains(where: { !$0.direct }) && (mask?.width != target.width || mask?.height != target.height) {
            mask = try Self.sharedMask(device: device, width: target.width, height: target.height)
        }
        var camera = CameraUniform(view: view, width: target.width, height: target.height, style: style)
        func pass(_ texture: MTLTexture, clear: MTLClearColor?, _ body: (MTLRenderCommandEncoder) -> Void) throws {
            let descriptor = MTLRenderPassDescriptor(); let attachment = descriptor.colorAttachments[0]!
            attachment.texture = texture; attachment.loadAction = clear == nil ? .load : .clear; attachment.storeAction = .store
            if let clear { attachment.clearColor = clear }
            guard let encoder = command.makeRenderCommandEncoder(descriptor:descriptor) else { throw PCBRenderError("GPU encoder unavailable.") }
            body(encoder); encoder.endEncoding()
        }
        let bg = style.background
        if clear { try pass(target,clear:MTLClearColorMake(Double(bg.x*bg.w),Double(bg.y*bg.w),Double(bg.z*bg.w),Double(bg.w))) { _ in } }
        var coverageByteBudget = 128 * 1024 * 1024
        coverageFrame += 1
        // Shown layers with contour coverage: each keeps room for at least a viewport-sized raster.
        var coverageLayers = paintingPasses.filter { step in
            let layer = layers[step.indices.lowerBound]
            return !step.direct && !layer.coverageContours.isEmpty && layer.layer.pcb.map(view.shows) != false
        }.count
        var draws = 0, items = 0, textureTexts = 0, vectorTexts = 0
        // Culled against the viewport grown by the widest minimum line and the antialiasing fringe.
        let halfW = view.ticksPerPixel * (Double(target.width) / 2 + max(1, style.minimumLineWidth) / 2 + 2)
        let halfH = view.ticksPerPixel * (Double(target.height) / 2 + max(1, style.minimumLineWidth) / 2 + 2)
        let visible = SceneBounds(minX: view.center.x - halfW, minY: view.center.y - halfH, maxX: view.center.x + halfW, maxY: view.center.y + halfH)
        defer { lastTextureTexts = textureTexts; lastVectorTexts = vectorTexts; lastEncodedItems = items }
        /// The chunks on screen, adjacent ones merged into one range, and the bounds they cover.
        func onScreen(_ chunks: [Chunk], _ bounds: inout SceneBounds) -> [Range<Int>] {
            var out: [Range<Int>] = []
            for chunk in chunks where chunk.bounds.intersects(visible) {
                bounds.include(chunk.bounds)
                if let last = out.last, last.upperBound == chunk.range.lowerBound { out[out.count - 1] = last.lowerBound..<chunk.range.upperBound }
                else { out.append(chunk.range) }
            }
            return out
        }
        /// What of a group is on screen: everything (`all`, no per-chunk ranges allocated), else these ranges; and their bounds.
        typealias Visible = (all: Bool, shapes: [Range<Int>], mesh: [Range<Int>], glyphs: [Range<Int>], bounds: SceneBounds)
        let nothing: Visible = (false, [], [], [], .empty)
        func cull(_ layer: MetalLayerGeometry) -> Visible {
            // Most groups are wholly on or off screen: no per-chunk work.
            guard layer.bounds.intersects(visible) else { return nothing }
            if !layer.partial, layer.bounds.minX >= visible.minX, layer.bounds.maxX <= visible.maxX, layer.bounds.minY >= visible.minY, layer.bounds.maxY <= visible.maxY {
                return (true, [], [], [], layer.bounds)
            }
            var bounds = SceneBounds.empty
            for image in layer.images where image.bounds.intersects(visible) { bounds.include(image.bounds) }
            return (false, onScreen(layer.shapeChunks, &bounds), onScreen(layer.meshChunks, &bounds), onScreen(layer.glyphChunks, &bounds), bounds)
        }
        func each(_ parts: Visible, _ count: Int, _ ranges: [Range<Int>], _ body: (Range<Int>) -> Void) {
            if parts.all { body(0..<count) } else { for range in ranges { body(range) } }
        }
        func paint(_ layer: MetalLayerGeometry, _ parts: Visible, _ encoder: MTLRenderCommandEncoder, direct: Bool, hidden: HiddenParts?) {
            let darken = layer.blendMode == .darken
            var color = layer.color?.rgba ?? layer.layer.pcb.map { style.color(for:$0,in:view) } ?? SIMD4<Float>(0,0,0,1)
            if layer.blendMode == .tint { color.w *= PCBSceneObject.tintAlpha }
            encoder.setFragmentBytes(&color,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
            encoder.setVertexBytes(&camera,length:MemoryLayout<CameraUniform>.stride,index:1)
            // Each on-screen range less the hidden instances or vertices (`hidden`), an absent object's quads never encoded.
            if let shapes = layer.shapes, parts.all || !parts.shapes.isEmpty {
                encoder.setRenderPipelineState(direct ? (darken ? darkenAnalytic : directAnalytic) : analytic)
                func draw(_ range: Range<Int>) {
                    encoder.setVertexBuffer(shapes,offset:range.lowerBound*MemoryLayout<ShapeInstance>.stride,index:0)
                    encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:6,instanceCount:range.count); draws += 1; items += range.count
                }
                each(parts, layer.shapeCount, parts.shapes) { range in if let h = hidden, !h.shapes.isEmpty { without(range, h.shapes, draw) } else { draw(range) } }
            }
            if let vertices = layer.mesh, parts.all || !parts.mesh.isEmpty {
                encoder.setRenderPipelineState(direct ? (darken ? darkenMesh : directMesh) : mesh); encoder.setVertexBuffer(vertices,offset:0,index:0)
                func draw(_ range: Range<Int>) { encoder.drawPrimitives(type:.triangle,vertexStart:range.lowerBound,vertexCount:range.count); draws += 1; items += range.count / 3 }
                each(parts, layer.vertexCount, parts.mesh) { range in if let h = hidden, !h.mesh.isEmpty { without(range, h.mesh, draw) } else { draw(range) } }
            }
            if let glyphs = layer.glyphs, let atlas, parts.all || !parts.glyphs.isEmpty {
                // The glyphs on screen in instanced draws; those of texts drawn as vector glyphs below skip themselves in the shader.
                encoder.setRenderPipelineState(direct ? (darken ? darkenGlyph : directGlyph) : glyph); encoder.setFragmentTexture(atlas,index:0)
                func draw(_ range: Range<Int>) {
                    encoder.setVertexBuffer(glyphs,offset:range.lowerBound*MemoryLayout<ShapeInstance>.stride,index:0)
                    encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:6,instanceCount:range.count); draws += 1; items += range.count
                }
                each(parts, layer.glyphCount, parts.glyphs) { range in if let h = hidden, !h.glyphs.isEmpty { without(range, h.glyphs, draw) } else { draw(range) } }
            }
            var state: MTLRenderPipelineState?
            func use(_ pipeline: MTLRenderPipelineState) { if state !== pipeline { encoder.setRenderPipelineState(pipeline); state = pipeline } }
            for value in layer.texts where (parts.all || value.bounds.intersects(visible)) && hidden?.texts.contains(value.id) != true {
                guard value.outlined, Float(value.source.height) / Float(view.ticksPerPixel) > Float(Self.vectorTextHeight) else { textureTexts += 1; continue }
                if !value.atlasRanges.isEmpty, wanted.count < max(0, min(256, glyphLimits.candidates)), wantedIDs.insert(value.id).inserted { wanted.append(value) }
                guard let glyphs = glyphMesh(value.id, value.source) else {
                    textureTexts += 1; lastAtlasFallbackTexts += 1
                    guard let glyphs = layer.glyphs, let atlas else { continue }
                    use(direct ? (darken ? darkenGlyph : directGlyph) : glyph)
                    encoder.setFragmentTexture(atlas, index: 0)
                    var fallback = camera; fallback.options.z = .infinity
                    encoder.setVertexBytes(&fallback, length: MemoryLayout<CameraUniform>.stride, index: 1)
                    func draw(_ range: Range<Int>) {
                        guard !range.isEmpty else { return }
                        encoder.setVertexBuffer(glyphs, offset: range.lowerBound * MemoryLayout<ShapeInstance>.stride, index: 0)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: range.count)
                        draws += 1; items += range.count
                    }
                    for range in value.atlasRanges {
                        if parts.all { draw(range) }
                        else {
                            for visible in parts.glyphs {
                                let lower = max(range.lowerBound, visible.lowerBound), upper = min(range.upperBound, visible.upperBound)
                                if lower < upper { draw(lower..<upper) }
                            }
                        }
                    }
                    encoder.setVertexBytes(&camera, length: MemoryLayout<CameraUniform>.stride, index: 1)
                    continue
                }
                // Zoomed in: the glyph outlines, filled, with hairline edges for antialiasing (no texture sampling).
                if let triangles = glyphs.triangles {
                    use(direct ? (darken ? darkenMesh : directMesh) : mesh); encoder.setVertexBuffer(triangles,offset:0,index:0)
                    encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:glyphs.vertexCount); draws += 1
                }
                if let edges = glyphs.edges {
                    use(direct ? (darken ? darkenAnalytic : directAnalytic) : analytic); encoder.setVertexBuffer(edges,offset:0,index:0)
                    encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:6,instanceCount:glyphs.edgeCount); draws += 1
                }
                vectorTexts += 1
            }
            for (i, value) in layer.images.enumerated() where (parts.all || value.bounds.intersects(visible)) && hidden?.images.contains(i) != true {
                var shape = value.shape
                use(darken ? darkenImage : directImage)
                encoder.setVertexBytes(&shape,length:MemoryLayout<ShapeInstance>.stride,index:0)
                encoder.setFragmentTexture(value.texture,index:0)
                encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:6); draws += 1
            }
        }
        func paintSteps(_ steps: [MetalPaintingPass]) throws { for step in steps {
            try Task.checkCancellation()
            if step.direct {
                // Keep each draw in source order, including changes of color and geometry pipeline.
                guard step.indices.contains(where: { layers[$0].bounds.intersects(visible) }) else { continue }
                try pass(target,clear:nil) { encoder in
                    for index in step.indices {
                        let parts = cull(layers[index])
                        if !parts.bounds.isEmpty { paint(layers[index],parts,encoder,direct:true,hidden:hiddenParts[index]) }
                    }
                }
                continue
            }
            let index = step.indices.lowerBound
            let whole = layers[index]
            // The group's parts and the layer whose colour each takes (nil: its own).
            var pieces: [(layer: MetalLayerGeometry, color: PcbLayer?)] = [(whole, nil)]
            if let pcb = whole.layer.pcb {
                let plain = view.shows(pcb), through = view.showsMultiLayer(on: pcb)
                if !plain && !through || isDrill(pcb) && (!view.showDrillHoles || style.monochrome) { continue }
                // Through-hole pads and vias in the Multi-Layer colour, apart from the layer's other objects.
                if whole.color == nil, !isDrill(pcb), whole.multiLayerChunk < whole.shapeChunks.count {
                    pieces = (plain ? [(whole.only(multiLayer: false), nil)] : []) + (through ? [(whole.only(multiLayer: true), PCBViewState.multiLayer)] : [])
                } else if plain != through { pieces = [(whole.only(multiLayer: through), nil)] }
            }
            for (layer, colorLayer) in pieces {
                guard let mask else { throw PCBRenderError("GPU coverage mask unavailable.") }
                let parts = cull(layer)
                coverageLayers -= layer.coverageContours.isEmpty ? 0 : 1
                // Its hidden coverage polygons left out (`hidden`: the raster is dropped when they change).
                let gone = hiddenParts[index]?.coverage ?? []
                let polygons = gone.isEmpty ? layer.coverageContours : layer.coverageContours.indices.filter { !gone.contains($0) }.map { layer.coverageContours[$0] }
                let coverageTexture = try coverage(index, polygons, view: view, width: target.width, height: target.height, budget: &coverageByteBudget, later: coverageLayers)
                // Only the on-screen chunks' bounds are cleared, painted and composited (all of the layer under contour coverage).
                let rect = metalScissor(coverageTexture == nil ? parts.bounds : layer.bounds,view:view,width:target.width,height:target.height)
                guard let rect else { continue }
                let scissor = MTLScissorRect(x:rect.x,y:rect.y,width:rect.width,height:rect.height)
                try pass(mask,clear:MTLClearColorMake(0,0,0,0)) { encoder in
                    encoder.setScissorRect(scissor)
                    if let coverageTexture { drawCoverage(encoder, coverage, coverageTexture); draws += 1 }
                    paint(layer,parts,encoder,direct:false,hidden:hiddenParts[index])
                }
                try pass(target,clear:nil) { encoder in
                    encoder.setScissorRect(scissor)
                    var color = layer.color?.rgba ?? (colorLayer ?? layer.layer.pcb).map { style.color(for:$0,in:view) } ?? SIMD4<Float>(0,0,0,1)
                    if layer.blendMode == .tint { color.w *= PCBSceneObject.tintAlpha }
                    encoder.setRenderPipelineState(layer.blendMode == .darken ? darkenComposite : composite); encoder.setFragmentTexture(mask,index:0)
                    encoder.setFragmentBytes(&color,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
                    encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3); draws += 1
                }
            }
        } }
        let steps = paintOrder(paintingPasses, layer: { $0.direct ? nil : layers[$0.indices.lowerBound].layer }, in: view)
        let fillMesh = (style.composesBoard || style.fillsBoard) ? style.board.flatMap(boardMesh) : nil
        func paintBoard(_ color: SIMD4<Float>) throws {
            guard let fill = fillMesh else { return }
            var color = color
            try pass(target,clear:nil) { encoder in
                encoder.setRenderPipelineState(directMesh); encoder.setVertexBuffer(fill.buffer,offset:0,index:0)
                encoder.setVertexBytes(&camera,length:MemoryLayout<CameraUniform>.stride,index:1)
                encoder.setFragmentBytes(&color,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
                encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:fill.count); draws += 1
            }
        }
        if style.composesBoard, fillMesh != nil {
            let order = realisticOrder(steps, layer: { $0.direct ? nil : layers[$0.indices.lowerBound].layer }, in: view)
            try paintBoard(PCBPalette.substrate); try paintSteps(order.copper); try paintBoard(PCBPalette.maskTint); try paintSteps(order.surface)
        } else {
            if style.fillsBoard, let fill = style.boardFill { try paintBoard(fill) }
            try paintSteps(steps)
        }
        return draws
    }
    /// The board's triangles (`PCBRenderStyle.board`) as split mesh vertices, kept per rings so a frame never retriangulates;
    /// nil when they do not triangulate (a rejected outline), which leaves the realistic palette's colours without composition.
    /// ponytail: CG fills such an outline even-odd; a union fallback would make Metal agree.
    private func boardMesh(_ rings: [[ScenePoint]]) -> (buffer: MTLBuffer, count: Int)? {
        if boardCache?.rings != rings {
            let mesh = try? SceneTriangulation.triangulate(rings)
            let vertices = mesh.map { m in m.indices.map { split(m.vertices[Int($0)]) } } ?? []
            boardCache = (rings, vertices.isEmpty ? nil : device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<SIMD4<Float>>.stride), vertices.count)
        }
        return boardCache.flatMap { c in c.buffer.map { ($0, c.count) } }
    }
    public func png(view: PCBViewState,width: Int,height: Int,style: PCBRenderStyle = .init()) throws -> Data {
        let previous = synchronousText; synchronousText = true; defer { synchronousText = previous }
        try validateRenderSize(width,height,view)
        let target = try makeTarget(width:width,height:height)
        let frame = try draw(to:target,view:view,style:style)
        frame.commandBuffer.commit()
        frame.commandBuffer.waitUntilCompleted()
        guard frame.commandBuffer.status == .completed else { throw PCBRenderError(frame.commandBuffer.error?.localizedDescription ?? "GPU rendering failed.") }
        var bytes = [UInt8](repeating:0,count:width*height*4)
        target.getBytes(&bytes,bytesPerRow:width*4,from:MTLRegionMake2D(0,0,width,height),mipmapLevel:0)
        guard let provider = CGDataProvider(data:Data(bytes) as CFData), let image = CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:width*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent) else { throw PCBRenderError("GPU readback image failed.") }
        return try pngData(image)
    }
}
private extension MetalPCBRenderer {
    nonisolated static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Shape { float4 a,b,m,p,h,hs; };
    struct Camera { float4 center,screen,options; };
    struct Out { float4 position [[position]]; float2 pixel; float2 uv; float2 a,b; float4 m,p; float2 h; float4 hs; };
    float2 pixel(float4 point, constant Camera &c) { return ((point.xy-c.center.xy)+(point.zw-c.center.zw))/c.screen.z*float2(c.screen.w,-1)+c.screen.xy/2; }
    float2 rotate(float2 p,float a) { return float2(cos(a)*p.x-sin(a)*p.y,sin(a)*p.x+cos(a)*p.y); }
    // A kind of 1000 or more is a pixel-sized object (sizes in pixels, not divided by the zoom) of kind - 1000.
    Out shapeOut(uint v, Shape s, constant Camera &c) {
        float kind=s.p.w, unit=c.screen.z; if(kind>=500) { kind-=1000; unit=1; }
        Out o; o.a=pixel(s.a,c); o.b=pixel(s.b,c); o.m=s.m/unit; o.m.zw=s.m.zw; if((kind==0||kind==-1)&&s.m.x>0) o.m.x=max(o.m.x,c.options.y); o.p=s.p; o.p.w=kind; o.p.xy=s.p.xy/unit; o.p.x*=c.screen.w; o.p.z=-s.p.z*c.screen.w; if(kind==-1) o.p.z=c.screen.w;
        o.h=pixel(s.h,c); o.hs=s.hs; o.hs.xy=s.hs.xy/unit*c.options.x; o.hs.z=-s.hs.z*c.screen.w;
        float2 low,high;
        if(kind==0) { float r=max(o.m.x/2,0.5)+1; low=min(o.a,o.b)-r; high=max(o.a,o.b)+r; }
        else if(kind==-1) { float r=o.m.y+max(o.m.x/2,0.5)+1;low=o.a-r;high=o.a+r; }
        else { float2 halfSize=abs(o.p.xy)/2; float2 box=float2(abs(cos(o.p.z))*halfSize.x+abs(sin(o.p.z))*halfSize.y,abs(sin(o.p.z))*halfSize.x+abs(cos(o.p.z))*halfSize.y)+1;low=o.a-box;high=o.a+box; }
        const float2 corners[6]={float2(0,0),float2(1,0),float2(0,1),float2(0,1),float2(1,0),float2(1,1)};
        o.pixel=mix(low,high,corners[v]);o.uv=corners[v];o.position=float4(o.pixel/c.screen.xy*float2(2,-2)+float2(-1,1),0,1); return o;
    }
    // A removed object of a patched group (p.w -2): its quad collapses, nothing is rasterized.
    vertex Out shapeVertex(uint v [[vertex_id]], uint i [[instance_id]], constant Shape *shapes [[buffer(0)]], constant Camera &c [[buffer(1)]]) {
        Out o=shapeOut(v,shapes[i],c); if(shapes[i].p.w==-2) o.position=float4(0,0,0,1); return o;
    }
    // Atlas glyph: m = height (0: never vector), slice; h = atlas texel rectangle (uv); hs = text clip in quad q. A glyph of a
    // text taller on screen than options.z is drawn from its outlines instead: its quad collapses.
    vertex Out glyphVertex(uint v [[vertex_id]], uint i [[instance_id]], constant Shape *shapes [[buffer(0)]], constant Camera &c [[buffer(1)]]) {
        Shape s=shapes[i]; Out o=shapeOut(v,s,c); o.m=s.h; o.hs=s.hs; o.b=float2(s.m.y,0);
        if(s.m.x/c.screen.z>c.options.z) o.position=float4(0,0,0,1);
        return o;
    }
    float padDistance(float2 q,float4 p,float corner) {
        q=abs(rotate(q,-p.z)); float2 h=abs(p.xy)/2;
        if(p.w==1) { float r=min(h.x,h.y);float2 d=q-h+r;return length(max(d,float2(0)))+min(max(d.x,d.y),0.0)-r; }
        if(p.w==3) { float cut=min(h.x,h.y)/2; return max(max(q.x-h.x,q.y-h.y),(q.x+q.y-h.x-h.y+cut)*0.70710678); }
        float r=p.w==10 ? min(h.x,h.y) : (p.w==9 ? min(corner,min(h.x,h.y)) : 0);float2 d=q-h+r;return length(max(d,float2(0)))+min(max(d.x,d.y),0.0)-r;
    }
    float shapeCoverage(Out o) {
        float d;
        if(o.p.w==0) { float2 ab=o.b-o.a;float t=clamp(dot(o.pixel-o.a,ab)/max(dot(ab,ab),0.00001),0.0,1.0);d=length(o.pixel-o.a-t*ab)-max(o.m.x/2,0.5); }
        else if(o.p.w==-1) {
            float2 q=(o.pixel-o.a)*float2(o.p.z,-1);float angle=atan2(q.y,q.x); float sweep=fmod(o.m.w-o.m.z+6.28318530718,6.28318530718);float rel=fmod(angle-o.m.z+12.56637061436,6.28318530718);
            d=abs(length(q)-o.m.y)-max(o.m.x/2,0.5);
            if(rel>sweep && abs(o.m.w-o.m.z)<6.2831) {float2 a=o.m.y*float2(cos(o.m.z),sin(o.m.z));float2 b=o.m.y*float2(cos(o.m.w),sin(o.m.w));d=min(length(q-a),length(q-b))-max(o.m.x/2,0.5);}
        } else d=padDistance(o.pixel-o.a,o.p,o.m.y);
        if(o.hs.x>0) d=max(d,-padDistance(o.pixel-o.h,o.hs,0));
        return clamp(0.5-d,0.0,1.0);
    }
    vertex Out meshVertex(uint v [[vertex_id]],constant float4 *points [[buffer(0)]],constant Camera &c [[buffer(1)]]) { Out o;o.pixel=pixel(points[v],c);o.position=float4(o.pixel/c.screen.xy*float2(2,-2)+float2(-1,1),0,1);return o; }
    struct DarkenOut { float4 color [[color(0), raster_order_group(0)]]; };
    // Framebuffer RGB is premultiplied; preserve source color where the backdrop is transparent.
    float3 darkenSource(float3 source,float4 destination) {
        float3 backdrop=destination.a>0 ? destination.rgb/destination.a : float3(0);
        return mix(source,min(backdrop,source),destination.a);
    }
    fragment float shapeFragment(Out o [[stage_in]]) { return shapeCoverage(o); }
    fragment float4 coloredShapeFragment(Out o [[stage_in]],constant float4 &color [[buffer(0)]]) { return float4(color.rgb,color.a*shapeCoverage(o)); }
    fragment float4 coloredMeshFragment(constant float4 &color [[buffer(0)]]) { return color; }
    fragment DarkenOut darkenShapeFragment(Out o [[stage_in]],float4 destination [[color(0), raster_order_group(0)]],constant float4 &color [[buffer(0)]]) { return {float4(darkenSource(color.rgb,destination),color.a*shapeCoverage(o))}; }
    fragment DarkenOut darkenMeshFragment(float4 destination [[color(0), raster_order_group(0)]],constant float4 &color [[buffer(0)]]) { return {float4(darkenSource(color.rgb,destination),color.a)}; }
    fragment float whiteFragment() { return 1; }
    float glyphCoverage(Out o,texture2d_array<float> atlas) {
        constexpr sampler s(filter::linear,mip_filter::linear,address::clamp_to_zero);
        // Atlas rows run top down and q.y grows downward on screen, like images: no V flip. Sampled before the clip test so
        // mip selection sees every pixel of the quad.
        float2 q=rotate(o.pixel-o.a,-o.p.z)/o.p.xy+0.5;
        float coverage=atlas.sample(s,mix(o.m.xy,o.m.zw,q),uint(o.b.x+0.5),bias(-0.75)).r; // a little sharper, close to Core Graphics
        return all(q>=o.hs.xy)&&all(q<=o.hs.zw) ? coverage : 0.0;
    }
    fragment float glyphFragment(Out o [[stage_in]],texture2d_array<float> atlas [[texture(0)]]) { return glyphCoverage(o,atlas); }
    fragment float4 coloredGlyphFragment(Out o [[stage_in]],texture2d_array<float> atlas [[texture(0)]],constant float4 &color [[buffer(0)]]) { return float4(color.rgb,color.a*glyphCoverage(o,atlas)); }
    fragment DarkenOut darkenGlyphFragment(Out o [[stage_in]],float4 destination [[color(0), raster_order_group(0)]],texture2d_array<float> atlas [[texture(0)]],constant float4 &color [[buffer(0)]]) { return {float4(darkenSource(color.rgb,destination),color.a*glyphCoverage(o,atlas))}; }
    fragment float4 imageFragment(Out o [[stage_in]],texture2d<float> image [[texture(0)]],constant float4 &color [[buffer(0)]]) {
        constexpr sampler s(filter::linear,address::clamp_to_edge);
        float2 q=rotate(o.pixel-o.a,-o.p.z)/o.p.xy+0.5;
        if(any(q<0.0)||any(q>1.0)) return float4(0);
        float4 rgba=image.sample(s,q);
        return float4(rgba.a>0 ? rgba.rgb/rgba.a : float3(0),rgba.a*color.a);
    }
    vertex Out fullVertex(uint v [[vertex_id]]) { Out o; const float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};o.position=float4(p[v],0,1);o.uv=p[v]*float2(0.5,-0.5)+0.5;return o; }
    fragment DarkenOut darkenImageFragment(Out o [[stage_in]],float4 destination [[color(0), raster_order_group(0)]],texture2d<float> image [[texture(0)]],constant float4 &color [[buffer(0)]]) {
        constexpr sampler s(filter::linear,address::clamp_to_edge);
        float2 q=rotate(o.pixel-o.a,-o.p.z)/o.p.xy+0.5;
        if(any(q<0.0)||any(q>1.0)) return {float4(0)};
        float4 rgba=image.sample(s,q);
        return {float4(darkenSource(rgba.a>0 ? rgba.rgb/rgba.a : float3(0),destination),rgba.a*color.a)};
    }
    fragment float coverageFragment(Out o [[stage_in]],texture2d<float> image [[texture(0)]],constant float4 &map [[buffer(0)]]) { constexpr sampler s(filter::linear,address::clamp_to_zero); return image.sample(s,o.position.xy*map.xy+map.zw).a; }
    fragment float4 compositeFragment(Out o [[stage_in]],texture2d<float> mask [[texture(0)]],constant float4 &color [[buffer(0)]]) {constexpr sampler s(filter::nearest);return float4(color.rgb,color.a*mask.sample(s,o.uv).r);}
    fragment DarkenOut darkenCompositeFragment(Out o [[stage_in]],float4 destination [[color(0), raster_order_group(0)]],texture2d<float> mask [[texture(0)]],constant float4 &color [[buffer(0)]]) {constexpr sampler s(filter::nearest);return {float4(darkenSource(color.rgb,destination),color.a*mask.sample(s,o.uv).r)};}
    """
}
