import CoreGraphics
import CoreText
import Foundation
import Metal
import SwiftiumDerived
import SwiftiumModel

/// A long-lived GPU buffer in three slots rotated per write, each grown by doubling when its content does not fit: a frame in
/// flight may still read the two slots written before (the canvas keeps at most three frames in flight and sets a batch at most
/// once per frame).
private struct RingBuffer {
    private var slots: [MTLBuffer?] = [nil, nil, nil]
    private var current = 0
    private(set) var count = 0
    var buffer: MTLBuffer? { count > 0 ? slots[current] : nil }
    mutating func write<T: BitwiseCopyable>(_ values: [T], device: MTLDevice) throws {
        current = (current + 1) % slots.count; count = values.count
        guard !values.isEmpty else { return }
        let bytes = values.count * MemoryLayout<T>.stride
        if (slots[current]?.length ?? 0) < bytes {
            guard let grown = device.makeBuffer(length: max(bytes, 2 * (slots[current]?.length ?? 0)), options: .storageModeShared) else { throw PCBRenderError("GPU overlay allocation failed.") }
            slots[current] = grown
        }
        values.withUnsafeBytes { slots[current]!.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
    }
}

/// An overlay drawn above the board (the selection's tint and decorations, the edit overlay, guides, grid, net labels, the
/// rubber band): `set` re-encodes its objects' instances only (`encodePlain`, the device's shared glyph atlas) into long-lived
/// buffers that grow by doubling; no pipeline lookup, no scene, no renderer build (contracts C6). `MetalPCBRenderer.draw(overlays:)`
/// paints it in source order, consecutive objects of one layer, colour, blend mode and Multi-Layer part as one run: a run of
/// opaque schematic objects paints directly, every other through the shared coverage mask and a composite in its colour, as an
/// overlay renderer (`objectColors`) paints its layer groups. The current layer's runs move above the others and drill holes
/// above all (`paintOrder`); a PCB run follows the view's layer visibility and the Multi-Layer eye, an uncoloured one takes the
/// layer's colour (the Multi-Layer colour for its through-hole part). A coverage-fallback polygon (pathological contours) fills
/// its run's mask from a contour coverage raster (`MetalPCBRenderer.coverageRaster`), kept per run until the next `set`.
/// ponytail: texts are atlas glyphs only (`SharedGlyphAtlas`'s 256 px tier, so soft above about 192 px on screen, and its cap);
/// an object that fails to encode is left out (`lastError`), as the overlay renderers it replaces were dropped whole.
@MainActor public final class MetalOverlayBatch {
    public let device: MTLDevice
    private let pipelines: MetalPipelines?
    private let queue: MTLCommandQueue?
    /// Consecutive objects drawn alike: their ranges in the three buffers, or one image.
    private struct Run {
        let layer: SceneLayer, color: SceneColor?, blend: PCBSceneObject.BlendMode, multiLayer: Bool, direct: Bool
        var shapes: Range<Int>, mesh: Range<Int>, glyphs: Range<Int>
        var image: (texture: MTLTexture, shape: ShapeInstance)? = nil
        /// Its objects' bounds, a pixel-sized object by its positions, and the largest half extent in pixels those leave out.
        var bounds = SceneBounds.empty, padding = 0.0
        /// Its coverage-fallback polygons' contours.
        var contours: [[[ScenePoint]]] = []
    }
    private var runs: [Run] = []
    /// The coverage rasters of the runs with contours, by run index (`MetalPCBRenderer.coverageRaster`), until the next `set`.
    private var coverageRasters: [Int: CoverageRaster] = [:]
    private var shapes = RingBuffer(), mesh = RingBuffer(), glyphs = RingBuffer()
    /// The textures of the last `set`'s images, by their pixels: an image moved frame after frame uploads once.
    private var imageTextures: [ObjectIdentifier: MTLTexture] = [:]
    /// The objects' bounds (a pixel-sized object by its positions), for the frame's precision check.
    public private(set) var bounds = SceneBounds.empty
    /// The last `set`'s first object that could not be encoded (left out), for tests.
    public private(set) var lastError: String?
    public var isEmpty: Bool { runs.isEmpty }
    /// The glyph atlas every batch on a device shares.
    private static var atlases: [ObjectIdentifier: SharedGlyphAtlas] = [:]
    var atlas: SharedGlyphAtlas {
        if let atlas = Self.atlases[ObjectIdentifier(device)] { return atlas }
        let atlas = SharedGlyphAtlas(); Self.atlases[ObjectIdentifier(device)] = atlas; return atlas
    }

    public init(device: MTLDevice) {
        self.device = device
        let shared = try? MetalPCBRenderer.pipelines(for: device)
        pipelines = shared?.pipelines; queue = shared?.queue
    }

    /// Rule: call from the draw path only, after the canvas's in-flight guard, at most once per frame (the 3-slot ring above is
    /// safe only then); other paths store the objects and let the next draw set them (ponytail: no check enforces it).
    public func set(_ objects: [PCBSceneObject]) {
        lastError = nil
        var runs: [Run] = [], shapes: [ShapeInstance] = [], vertices: [SIMD4<Float>] = [], glyphs: [ShapeInstance] = []
        var all = SceneBounds.empty, textures: [ObjectIdentifier: MTLTexture] = [:]
        func fail(_ error: Error) { if lastError == nil { lastError = String(describing: error) } }
        // The drill holes of pads and vias after the others, on their own layers (as `PCBScene.withDrillHoles` gives a renderer).
        var seen = Set<SceneIdentity>(), holes: [PCBSceneObject] = []
        for object in objects where !object.holes.isEmpty && seen.insert(object.identity).inserted { holes += drillHoles(of: object) }
        for object in objects + holes {
            do {
                try validateMetalObject(object)
                let direct = metalUsesDirectPainting(object)
                /// The run this object joins: the last one when it is drawn alike, else a new one.
                func run() -> Int {
                    if let last = runs.last, last.image == nil, last.layer == object.layer, last.color == object.color, last.blend == object.blendMode,
                       last.multiLayer == object.multiLayer, last.direct == direct { return runs.count - 1 }
                    runs.append(Run(layer: object.layer, color: object.color, blend: object.blendMode, multiLayer: object.multiLayer, direct: direct,
                                    shapes: shapes.count..<shapes.count, mesh: vertices.count..<vertices.count, glyphs: glyphs.count..<glyphs.count))
                    return runs.count - 1
                }
                switch object.geometry {
                case let .image(value):
                    guard object.layer == .schematic else { throw PCBRenderError("Images require schematic painter order") }
                    let key = ObjectIdentifier(value.pixels), texture: MTLTexture
                    if let kept = textures[key] ?? imageTextures[key] { texture = kept } else {
                        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: value.pixels.width, height: value.pixels.height, mipmapped: false)
                        descriptor.usage = .shaderRead
                        guard let allocated = device.makeTexture(descriptor: descriptor) else { throw PCBRenderError("Cannot allocate image texture") }
                        value.pixels.rgba.withUnsafeBytes { bytes in
                            allocated.replace(region: MTLRegionMake2D(0, 0, value.pixels.width, value.pixels.height), mipmapLevel: 0, withBytes: bytes.baseAddress!, bytesPerRow: value.pixels.width * 4)
                        }
                        texture = allocated
                    }
                    textures[key] = texture
                    var s = ShapeInstance(start: split(value.center), end: .zero, metrics: .zero, pad: .zero, hole: .zero, holeSize: .zero)
                    s.pad = .init(Float(value.size.x) * (value.mirrored ? -1 : 1), Float(value.size.y), Float(try renderRotation(value.rotation)), 2)
                    let box = metalObjectBounds(object)
                    runs.append(Run(layer: object.layer, color: object.color, blend: object.blendMode, multiLayer: object.multiLayer, direct: true,
                                    shapes: shapes.count..<shapes.count, mesh: vertices.count..<vertices.count, glyphs: glyphs.count..<glyphs.count, image: (texture, s), bounds: box))
                    all.include(box)
                case let .text(value):
                    let height = atlas.pixelHeight, line = textLine(value, pixelHeight: height), laid = atlas.layout(line)
                    let encoded = try glyphInstances(value, line, laid: laid, vector: false, pixelHeight: height)
                    let r = run()
                    for (g, box) in encoded.glyphs { glyphs.append(g); runs[r].bounds.include(box); all.include(box) }
                    if !encoded.underline.isEmpty {
                        let triangles = try SceneTriangulation.triangulate([encoded.underline])
                        for index in triangles.indices { vertices.append(split(triangles.vertices[Int(index)])) }
                        for point in encoded.underline { runs[r].bounds.include(point); all.include(point) }
                    }
                    runs[r].glyphs = runs[r].glyphs.lowerBound..<glyphs.count; runs[r].mesh = runs[r].mesh.lowerBound..<vertices.count
                default:
                    let box = metalObjectBounds(object)
                    switch try encodePlain(object, &vertices) {
                    case let .shape(s)?:
                        let r = run()
                        shapes.append(s); runs[r].shapes = runs[r].shapes.lowerBound..<shapes.count
                        runs[r].bounds.include(box); all.include(box)
                        if object.pixelSized { runs[r].padding = max(runs[r].padding, Self.pixelExtent(object)) }
                    case let .mesh(range)?:
                        // encodePlain appended the triangles already: a run opened by this polygon starts at them.
                        let r = run()
                        runs[r].mesh = min(runs[r].mesh.lowerBound, range.lowerBound)..<vertices.count
                        runs[r].bounds.include(box); all.include(box)
                    case nil:
                        guard case let .polygon(contours, _) = object.geometry else { continue }
                        _ = try SceneTriangulation.coverageFallback(contours) // as the layer group build: refuses invalid contours
                        let r = run()
                        runs[r].contours.append(contours); runs[r].bounds.include(box); all.include(box)
                    }
                }
            } catch { fail(error) }
        }
        do {
            try self.shapes.write(shapes, device: device); try self.mesh.write(vertices, device: device); try self.glyphs.write(glyphs, device: device)
            if let queue { try atlas.flush(device: device, queue: queue) }
        } catch { fail(error); runs = []; all = .empty }
        self.runs = runs; bounds = all; imageTextures = textures; coverageRasters = [:]
    }

    /// Half of what a pixel-sized shape reaches past its positions, in pixels.
    private static func pixelExtent(_ object: PCBSceneObject) -> Double {
        switch object.geometry {
        case let .track(_, _, width): width / 2
        case let .arc(_, radius, _, _, width): radius + width / 2
        case let .pad(_, size, _, _, _): (size.x * size.x + size.y * size.y).squareRoot() / 2
        default: 0
        }
    }

    /// Encodes the batch into `command` over `target` for `view`; returns the draw calls.
    func encode(_ command: MTLCommandBuffer, to target: MTLTexture, view: PCBViewState, style: PCBRenderStyle) throws -> Int {
        guard let pipelines else { throw PCBRenderError(lastError ?? "Metal GPU unavailable in this process/environment.") }
        var camera = CameraUniform(view: view, width: target.width, height: target.height, style: style)
        let visible = SceneBounds.viewport(view, width: target.width, height: target.height, margin: 2)
        var draws = 0
        /// The run's bounds with its pixel-sized extents at this zoom, nil off screen.
        func shown(_ run: Run) -> SceneBounds? {
            let pad = (run.padding + 1) * view.ticksPerPixel
            let b = SceneBounds(minX: run.bounds.minX - pad, minY: run.bounds.minY - pad, maxX: run.bounds.maxX + pad, maxY: run.bounds.maxY + pad)
            return b.intersects(visible) ? b : nil
        }
        /// The run's colour in `view`, nil when its layer is not shown (`MetalPCBRenderer` paints an overlay renderer so).
        func color(_ run: Run) -> SIMD4<Float>? {
            guard let pcb = run.layer.pcb else { return run.color?.rgba ?? SIMD4<Float>(0, 0, 0, 1) }
            if isDrill(pcb) && (!view.showDrillHoles || style.monochrome) { return nil }
            guard run.multiLayer ? view.showsMultiLayer(on: pcb) : view.shows(pcb) else { return nil }
            return run.color?.rgba ?? style.color(for: run.multiLayer && !isDrill(pcb) ? PCBViewState.multiLayer : pcb, in: view)
        }
        func pass(_ texture: MTLTexture, clear: Bool, scissor: MTLScissorRect?, _ body: (MTLRenderCommandEncoder) -> Void) throws {
            let descriptor = MTLRenderPassDescriptor(); let attachment = descriptor.colorAttachments[0]!
            attachment.texture = texture; attachment.loadAction = clear ? .clear : .load; attachment.storeAction = .store
            if clear { attachment.clearColor = MTLClearColorMake(0, 0, 0, 0) }
            guard let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { throw PCBRenderError("GPU encoder unavailable.") }
            if let scissor { encoder.setScissorRect(scissor) }
            body(encoder); encoder.endEncoding()
        }
        func paint(_ run: Run, _ encoder: MTLRenderCommandEncoder, direct: Bool, color: SIMD4<Float>) {
            var color = color
            let darken = run.blend == .darken
            encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.setVertexBytes(&camera, length: MemoryLayout<CameraUniform>.stride, index: 1)
            if var image = run.image {
                encoder.setRenderPipelineState(darken ? pipelines.darkenImage : pipelines.directImage)
                encoder.setVertexBytes(&image.shape, length: MemoryLayout<ShapeInstance>.stride, index: 0)
                encoder.setFragmentTexture(image.texture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6); draws += 1
            }
            if !run.shapes.isEmpty, let buffer = shapes.buffer {
                encoder.setRenderPipelineState(direct ? (darken ? pipelines.darkenAnalytic : pipelines.directAnalytic) : pipelines.analytic)
                encoder.setVertexBuffer(buffer, offset: run.shapes.lowerBound * MemoryLayout<ShapeInstance>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: run.shapes.count); draws += 1
            }
            if !run.mesh.isEmpty, let buffer = mesh.buffer {
                encoder.setRenderPipelineState(direct ? (darken ? pipelines.darkenMesh : pipelines.directMesh) : pipelines.mesh)
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: run.mesh.lowerBound, vertexCount: run.mesh.count); draws += 1
            }
            if !run.glyphs.isEmpty, let buffer = glyphs.buffer, let atlas = atlas.texture {
                encoder.setRenderPipelineState(direct ? (darken ? pipelines.darkenGlyph : pipelines.directGlyph) : pipelines.glyph)
                encoder.setFragmentTexture(atlas, index: 0)
                encoder.setVertexBuffer(buffer, offset: run.glyphs.lowerBound * MemoryLayout<ShapeInstance>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: run.glyphs.count); draws += 1
            }
        }
        // Consecutive direct runs share one pass, in order (colour and pipeline changes included).
        var pending: [(run: Run, color: SIMD4<Float>)] = []
        func flush() throws {
            guard !pending.isEmpty else { return }
            let batch = pending; pending = []
            try pass(target, clear: false, scissor: nil) { encoder in for (run, color) in batch { paint(run, encoder, direct: true, color: color) } }
        }
        var coverageBudget = 128 * 1024 * 1024
        for index in paintOrder(Array(runs.indices), layer: { runs[$0].layer }, in: view) {
            let run = runs[index]
            guard let color = color(run), let box = shown(run) else { continue }
            if run.direct { pending.append((run, color)); continue }
            try flush()
            // Through the shared mask (cleared and composited within the run's screen rectangle), the run's objects a union.
            let mask = try MetalPCBRenderer.sharedMask(device: device, width: target.width, height: target.height)
            guard let rect = metalScissor(box, view: view, width: target.width, height: target.height) else { continue }
            let scissor = MTLScissorRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            var coverage: (texture: MTLTexture, map: SIMD4<Float>)?
            if !run.contours.isEmpty {
                if let fresh = try MetalPCBRenderer.coverageRaster(run.contours, kept: coverageRasters[index], view: view, width: target.width, height: target.height,
                                                                   budget: coverageBudget, later: 0, device: device) { coverageRasters[index] = fresh }
                coverage = try coverageRasters[index].flatMap { try MetalPCBRenderer.coverageUse($0, view: view, width: target.width, height: target.height, budget: &coverageBudget) }
            }
            try pass(mask, clear: true, scissor: scissor) { encoder in
                if let coverage { drawCoverage(encoder, pipelines.coverage, coverage); draws += 1 }
                paint(run, encoder, direct: false, color: color)
            }
            try pass(target, clear: false, scissor: scissor) { encoder in
                var color = color
                encoder.setRenderPipelineState(run.blend == .darken ? pipelines.darkenComposite : pipelines.composite)
                encoder.setFragmentTexture(mask, index: 0)
                encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); draws += 1
            }
        }
        try flush()
        return draws
    }
}
