import CoreGraphics
import Foundation
import Metal
import simd
import Synchronization
import SwiftiumDerived
import SwiftiumModel

/// What one 3D frame shows besides the scene: camera, explode and layer visibility, plus net emphasis (highlight and colours).
public struct PCB3DFrame: Equatable, Sendable {
    public var view: PCB3DViewState
    /// 0 assembled, 1 rows `explodeGapMillimetres` apart.
    public var explode: Double
    public var hiddenLayers: Set<PcbLayer>
    /// Net highlight: everything without a `netColors` entry (other nets, dielectrics, mask, silk, STEP bodies) is multiplied by `dim`.
    /// Several PCB nets can stand for one highlighted net, so emphasis is per slot rather than one slot.
    public var dimmed = false
    public var dim: Float = 0.3
    /// Per-net slot colour (alpha 0 keeps the layer colour): the highlighted net's and overridden nets'; empty by default.
    public var netColors: [SIMD4<Float>] = []
    /// Component bodies (`Board.bodies` slots) not drawn: a variant's Not Fitted parts. Their envelopes and STEP instances
    /// disappear without a rebuild (only the instance list is rewritten).
    public var hiddenBodies: Set<UInt32> = []
    public init(view: PCB3DViewState, explode: Double = 0, hiddenLayers: Set<PcbLayer> = []) {
        self.view = view; self.explode = explode; self.hiddenLayers = hiddenLayers
    }
}

private struct Uniforms {
    var viewProjection: simd_float4x4
    var light: SIMD4<Float>
    var explode: Float
    var center: Float
    var dimmed: UInt32
    var dim: Float
    var netColorCount: UInt32
}
private struct Instance {
    var transform: simd_float4x4
    var color: SIMD4<Float>
    var layer: SIMD4<Float>
}
struct Draw: @unchecked Sendable { // immutable after upload; Metal buffers are safe to read from any thread
    let vertices: MTLBuffer
    let indices: MTLBuffer
    let count: Int
    let color: SceneColor
    /// Bounds centre (assembled) and explode index, for back-to-front sorting of translucent surfaces.
    let center: SIMD3<Double>
    let index: Int
    let layer: PcbLayer?
    /// An envelope's component body slot.
    let body: UInt32?
    init(_ mesh: PCB3DLayerMesh, device: MTLDevice, color: SceneColor, center: SIMD3<Double>, index: Int, layer: PcbLayer?, body: UInt32? = nil) throws {
        vertices = try gpuBuffer(mesh.vertices, device); indices = try gpuBuffer(mesh.indices, device)
        count = mesh.indices.count; self.color = color; self.center = center; self.index = index; self.layer = layer; self.body = body
    }
}
private func gpuBuffer<T>(_ values: [T], _ device: MTLDevice) throws -> MTLBuffer {
    let allocated = values.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: max(4, $0.count), options: .storageModeShared) }
    guard let allocated else { throw PCBRenderError("GPU geometry allocation failed.") }
    return allocated
}

/// The stack rows and barrels on the GPU, uploaded once off the main actor and shared by every view of the board.
public struct PCB3DStackBuffers: Sendable {
    let rows: [Draw]
    let barrels: Draw?
    /// Uploads row by row and empties each uploaded mesh, so a uniquely held scene never keeps both copies at once.
    /// `cancelled` is checked between rows (throws `CancellationError`).
    public init(releasing scene: inout PCB3DScene, device: MTLDevice, cancelled: () -> Bool = { false }) throws {
        var rows: [Draw] = []
        for i in scene.stack.indices {
            if cancelled() { throw CancellationError() }
            let row = scene.stack[i]
            scene.stack[i].mesh = PCB3DLayerMesh()
            if !row.mesh.indices.isEmpty { rows.append(try Draw(row.mesh, device: device, color: row.color, center: SIMD3(0, 0, (row.low + row.high) / 2), index: row.index, layer: row.layer)) }
        }
        let barrels = scene.barrels
        scene.barrels = PCB3DLayerMesh()
        self.barrels = barrels.indices.isEmpty ? nil
            : try Draw(barrels, device: device, color: PCBMaterialColor.copper, center: SIMD3(0, 0, scene.thicknessMillimetres / 2), index: (scene.stack.count - 1) / 2, layer: nil)
        self.rows = rows
    }
}
private struct ModelGeometry: @unchecked Sendable { let positions, normals, indices: MTLBuffer } // immutable after upload
/// Translucent placements draw one instance per group, so they sort individually by `center` (pre-explode, with explode `index`).
private struct InstanceGroup: @unchecked Sendable { let geometry: ModelGeometry; let indices: Range<Int>; let offset, count: Int; let translucent: Bool; let center: SIMD3<Double>; let index: Int }

/// A scene snapshot's envelopes and STEP instances on the GPU (`MetalPCB3DRenderer.prepare`, any thread), installed by `apply`
/// on the main actor. Immutable; its buffers are only read once uploaded.
public struct PCB3DUpload: @unchecked Sendable {
    fileprivate let scene: PCB3DScene
    fileprivate let envelopes: [Draw]
    /// Uploaded STEP geometries (kept for later snapshots), instanced draws, their instance buffer and the hidden bodies left out.
    fileprivate let geometries: [ObjectIdentifier: ModelGeometry]
    fileprivate let groups: [InstanceGroup]
    fileprivate let instances: MTLBuffer?
    fileprivate let hidden: Set<UInt32>
}

/// Retained Metal view of a `PCB3DScene`: one buffer per stack row, shared STEP geometry drawn instanced.
/// Opaque surfaces first, then translucent ones back to front with depth writes off. Reversed-Z float depth with an
/// infinite far plane keeps 18 um copper apart at close zoom.
/// Built on any thread (the app builds it and prepares snapshot uploads off the main actor), drawn on the main actor.
@MainActor public final class MetalPCB3DRenderer {
    public let device: MTLDevice
    public nonisolated static var isAvailable: Bool { MTLCreateSystemDefaultDevice() != nil }
    public nonisolated static let depthFormat = MTLPixelFormat.depth32Float
    private let queue: MTLCommandQueue
    private let stackOpaque, stackBlended, modelOpaque, modelBlended: MTLRenderPipelineState
    private let depthWrite, depthRead: MTLDepthStencilState
    private let stack: PCB3DStackBuffers
    /// The installed snapshot (envelopes, STEP instances).
    public private(set) var upload: PCB3DUpload
    /// Stack rows, barrels, then envelopes; rebuilt when an upload is applied.
    private var draws: [Draw]
    /// Translucent items of the current frame (index into `draws`, then into `groups`), reused across frames.
    private var blended: [(depth: Double, item: Int)] = []
    /// `PCB3DFrame.netColors` on the GPU, replaced (never rewritten under a frame in flight) when they change.
    private var netColorBuffer: MTLBuffer?
    private var uploadedNetColors: [SIMD4<Float>]?
    private var scene: PCB3DScene { upload.scene }
    private var groups: [InstanceGroup] { upload.groups }
    /// Uploaded STEP geometries and instanced draws (range, instances, translucent), for tests.
    var uniqueGeometryCount: Int { upload.geometries.count }
    var instanceGroups: [(indices: Range<Int>, count: Int, translucent: Bool)] { groups.map { ($0.indices, $0.count, $0.translucent) } }
    /// Whether the initializer ran on the main thread, for tests.
    public nonisolated let builtOnMainThread: Bool
    /// Shaders per device and pipelines per device, pixel format and sample count, shared by every 3D renderer and thread.
    private nonisolated static let shared = Mutex<(libraries: [ObjectIdentifier: MTLLibrary], pipelines: [String: MTLRenderPipelineState])>(([:], [:]))
    /// Triangles drawn by the last frame and draw calls encoded, for diagnostics.
    public private(set) var lastTriangles = 0, lastDrawCalls = 0

    /// `stack` is the scene's rows uploaded beforehand (the scene may then carry empty row meshes); nil uploads them here.
    /// Cancellable (throws `CancellationError`) at entry and between stack rows, envelopes and STEP instances.
    public nonisolated init(scene: PCB3DScene, stack: PCB3DStackBuffers? = nil, device: MTLDevice? = MTLCreateSystemDefaultDevice(), pixelFormat: MTLPixelFormat = .bgra8Unorm, sampleCount: Int = 1) throws {
        try Task.checkCancellation()
        builtOnMainThread = pthread_main_np() != 0
        guard let device, let queue = device.makeCommandQueue() else { throw PCBRenderError("Metal GPU unavailable in this process/environment.") }
        self.device = device; self.queue = queue
        var copy = scene
        let stack = try stack ?? PCB3DStackBuffers(releasing: &copy, device: device, cancelled: { Task.isCancelled })
        self.stack = stack
        let id = ObjectIdentifier(device)
        let library = try Self.shared.withLock { shared in
            let library = try shared.libraries[id] ?? device.makeLibrary(source: Self.shader, options: nil)
            shared.libraries[id] = library
            return library
        }
        func pipeline(_ vertex: String, _ fragment: String, blended: Bool) throws -> MTLRenderPipelineState {
            let key = "\(id.hashValue)|\(vertex)|\(fragment)|\(blended)|\(pixelFormat.rawValue)|\(sampleCount)"
            if let cached = Self.shared.withLock({ $0.pipelines[key] }) { return cached }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex); d.fragmentFunction = library.makeFunction(name: fragment)
            d.rasterSampleCount = sampleCount; d.depthAttachmentPixelFormat = Self.depthFormat
            let c = d.colorAttachments[0]!
            c.pixelFormat = pixelFormat
            if blended {
                c.isBlendingEnabled = true
                c.sourceRGBBlendFactor = .sourceAlpha; c.destinationRGBBlendFactor = .oneMinusSourceAlpha
                c.sourceAlphaBlendFactor = .one; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            let state = try device.makeRenderPipelineState(descriptor: d)
            Self.shared.withLock { $0.pipelines[key] = state }
            return state
        }
        stackOpaque = try pipeline("stackVertex", "flatFragment", blended: false)
        stackBlended = try pipeline("stackVertex", "flatFragment", blended: true)
        modelOpaque = try pipeline("modelVertex", "smoothFragment", blended: false)
        modelBlended = try pipeline("modelVertex", "smoothFragment", blended: true)
        func depth(_ write: Bool) throws -> MTLDepthStencilState {
            let d = MTLDepthStencilDescriptor(); d.depthCompareFunction = .greater; d.isDepthWriteEnabled = write
            guard let state = device.makeDepthStencilState(descriptor: d) else { throw PCBRenderError("Cannot create depth state.") }
            return state
        }
        depthWrite = try depth(true); depthRead = try depth(false)
        precondition(MemoryLayout<PCB3DVertex>.stride == 20 && MemoryLayout<Uniforms>.stride == 112 && MemoryLayout<Instance>.stride == 96)
        let upload = try Self.prepare(scene, after: nil, device: device)
        self.upload = upload
        draws = Self.draws(stack, upload)
    }

    /// Stack rows, barrels, then envelopes.
    private nonisolated static func draws(_ stack: PCB3DStackBuffers, _ upload: PCB3DUpload) -> [Draw] {
        stack.rows + (stack.barrels.map { [$0] } ?? []) + upload.envelopes
    }

    /// Components ride with the outer row on their placement side.
    private nonisolated static func outerIndex(_ scene: PCB3DScene, bottom: Bool) -> Int { bottom ? 0 : max(0, scene.stack.count - 1) }

    /// Applies a newer snapshot of the same board: only envelopes and STEP instances change while models load
    /// (`prepare` then `apply`, here on the main actor).
    public func update(_ scene: PCB3DScene) throws { apply(try Self.prepare(scene, after: upload, device: device)) }

    /// Installs an upload `prepare`d for this renderer's board; the next frame shows it.
    public func apply(_ upload: PCB3DUpload) {
        self.upload = upload
        draws = Self.draws(stack, upload)
    }

    /// The GPU side of a snapshot, on any thread: envelopes uploaded again only when their count changed, STEP instances placed
    /// again (without `previous`'s hidden bodies) only when the model count changed, each geometry uploaded once.
    /// Cancellable at entry and between envelopes and STEP instances.
    public nonisolated static func prepare(_ scene: PCB3DScene, after previous: PCB3DUpload?, device: MTLDevice) throws -> PCB3DUpload {
        try Task.checkCancellation()
        let envelopes = try previous.flatMap { $0.scene.meshes.count == scene.meshes.count ? $0.envelopes : nil } ?? scene.meshes.map { mesh in
            try Task.checkCancellation()
            guard mesh.indices.count % 3 == 0, mesh.indices.allSatisfy({ Int($0) < mesh.vertices.count }),
                  mesh.vertices.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { throw PCBRenderError("Invalid 3D mesh.") }
            // Envelopes span -height...-standoff below the board or above its top surface.
            let index = outerIndex(scene, bottom: (mesh.vertices.first?.z ?? 0) < 0)
            var layerMesh = PCB3DLayerMesh(), low = SIMD3<Double>(repeating: .infinity), high = -low
            layerMesh.vertices = mesh.vertices.map { .init(x: Float($0.x), y: Float($0.y), z: Float($0.z), layer: UInt32(index), net: .max) }
            for v in mesh.vertices { low = simd_min(low, v); high = simd_max(high, v) }
            layerMesh.indices = mesh.indices
            return try Draw(layerMesh, device: device, color: mesh.color, center: mesh.vertices.isEmpty ? .zero : (low + high) / 2, index: index, layer: nil,
                            body: mesh.bodySlot)
        }
        if let previous, previous.scene.models.count == scene.models.count {
            return PCB3DUpload(scene: scene, envelopes: envelopes, geometries: previous.geometries, groups: previous.groups, instances: previous.instances, hidden: previous.hidden)
        }
        return try place(scene, envelopes: envelopes, hidden: previous?.hidden ?? [], geometries: previous?.geometries ?? [:], device: device)
    }

    /// Groups the scene's STEP instances by geometry, material range and translucency, without the hidden bodies', and
    /// uploads the instance list (geometry buffers are uploaded once per model and kept).
    private nonisolated static func place(_ scene: PCB3DScene, envelopes: [Draw], hidden: Set<UInt32>, geometries cached: [ObjectIdentifier: ModelGeometry], device: MTLDevice) throws -> PCB3DUpload {
        var geometries = cached
        var grouped: [[Int]: [Instance]] = [:], keys: [[Int]] = [], centers: [[Int]: (SIMD3<Double>, Int)] = [:]
        var shared: [ModelGeometry] = [], order: [ObjectIdentifier: Int] = [:]
        for (n, instance) in scene.models.enumerated() where !(instance.bodySlot.map(hidden.contains) ?? false) {
            try Task.checkCancellation()
            let key = ObjectIdentifier(instance.geometry)
            let geometry: ModelGeometry
            if let cached = geometries[key] { geometry = cached }
            else {
                let mesh = instance.geometry
                guard mesh.vertices.count == mesh.normals.count, mesh.indices.count % 3 == 0,
                      mesh.indices.allSatisfy({ Int($0) < mesh.vertices.count }),
                      mesh.vertices.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }),
                      mesh.normals.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { throw PCBRenderError("Invalid STEP mesh") }
                try validateModelMaterials(mesh.materials, indexCount: mesh.indices.count)
                geometry = .init(positions: try gpuBuffer(mesh.vertices.flatMap { [Float($0.x), Float($0.y), Float($0.z)] }, device),
                                 normals: try gpuBuffer(mesh.normals.flatMap { [Float($0.x), Float($0.y), Float($0.z)] }, device),
                                 indices: try gpuBuffer(mesh.indices, device))
                geometries[key] = geometry
            }
            let id = order[key] ?? shared.count
            if order[key] == nil { order[key] = id; shared.append(geometry) }
            let t = instance.transform, side = outerIndex(scene, bottom: instance.bottom)
            let transform = simd_float4x4(SIMD4<Float>(t.columns.0), SIMD4<Float>(t.columns.1), SIMD4<Float>(t.columns.2), SIMD4<Float>(t.columns.3))
            let corners = instance.geometry.boundsCorners
            let center = instance.position(corners.isEmpty ? .zero : corners.reduce(.zero, +) / Double(corners.count))
            let ranges: [(Range<Int>, SceneColor?)] = instance.overrideColor || instance.geometry.materials.isEmpty
                ? [(0..<instance.geometry.indices.count, nil)] : instance.geometry.materials.map { ($0.indices, $0.color) }
            for (range, imported) in ranges {
                let color = instance.surfaceColor(imported), translucent = color.alpha < 1
                let group = [id, range.lowerBound, range.upperBound, translucent ? 1 : 0, translucent ? n : -1]
                if grouped[group] == nil { keys.append(group); centers[group] = (center, side) }
                grouped[group, default: []].append(.init(transform: transform, color: color.rgba, layer: SIMD4(Float(side), 0, 0, 0)))
            }
        }
        var all: [Instance] = []
        let placed: [InstanceGroup] = keys.map { key in
            let list = grouped[key]!, (center, side) = centers[key]!
            defer { all += list }
            return .init(geometry: shared[key[0]], indices: key[1]..<key[2], offset: all.count, count: list.count, translucent: key[3] == 1, center: center, index: side)
        }
        return PCB3DUpload(scene: scene, envelopes: envelopes, geometries: geometries, groups: placed, instances: all.isEmpty ? nil : try gpuBuffer(all, device), hidden: hidden)
    }

    /// Right-handed view, Z up, screen basis from yaw (`PCB3DViewState.basis`); reversed-Z infinite perspective, 45 degrees across
    /// the shorter side (as the CPU projection). Orthographic: the same size at the target plane, reversed-Z linear depth over
    /// `depthRadius` (nil: the camera distance) about the scene origin, which the scene's radius and explode spread must cover.
    public static func viewProjection(_ view: PCB3DViewState, width: Double, height: Double, depthRadius: Double? = nil) -> simd_float4x4 {
        let eye = view.position, (s, u, f) = view.basis
        let look = simd_double4x4(SIMD4(s.x, u.x, -f.x, 0), SIMD4(s.y, u.y, -f.y, 0), SIMD4(s.z, u.z, -f.z, 0),
                                  SIMD4(-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1))
        let focal = 1 / tan(Double.pi / 8), short = min(width, height), near = max(1e-4, view.distance * 0.01)
        let span = 2 * max(1e-3, depthRadius ?? view.distance), scale = view.orthographic ? 1 / view.distance : 1
        // Orthographic depth: 0.5 at the origin's depth along the view (view z = dot(f, eye)), 1 nearest, 0 farthest.
        let projection = simd_double4x4(SIMD4(focal * short / width * scale, 0, 0, 0), SIMD4(0, focal * short / height * scale, 0, 0),
                                        view.orthographic ? SIMD4(0, 0, 1 / span, 0) : SIMD4(0, 0, 0, -1),
                                        view.orthographic ? SIMD4(0, 0, 0.5 - simd_dot(f, eye) / span, 1) : SIMD4(0, 0, near, 0))
        let m = projection * look
        return simd_float4x4(SIMD4<Float>(m.columns.0), SIMD4<Float>(m.columns.1), SIMD4<Float>(m.columns.2), SIMD4<Float>(m.columns.3))
    }

    /// Encodes one frame into a pass whose depth attachment clears to 0. Throws when the instance list for a changed
    /// `hiddenBodies` cannot be uploaded; the previous one stays and the next frame retries.
    public func encode(_ encoder: MTLRenderCommandEncoder, frame: PCB3DFrame, width: Double, height: Double) throws {
        // A variant change rewrites the instance list (geometries kept); the previous one stays when that fails.
        if upload.hidden != frame.hiddenBodies { upload = try Self.place(scene, envelopes: upload.envelopes, hidden: frame.hiddenBodies, geometries: upload.geometries, device: device) }
        let explode = Float(max(0, frame.explode) * scene.explodeGapMillimetres), center = Float(max(0, scene.stack.count - 1)) / 2
        let depthRadius = max(scene.depthRadiusMillimetres,scene.radiusMillimetres) + Double(explode * center)
        var uniforms = Uniforms(viewProjection: Self.viewProjection(frame.view, width: width, height: height, depthRadius: depthRadius),
                                light: SIMD4(simd_normalize(SIMD3<Float>(0.3, -0.4, 0.866)), 0), explode: explode, center: center,
                                dimmed: frame.dimmed ? 1 : 0, dim: frame.dim, netColorCount: UInt32(frame.netColors.count))
        if uploadedNetColors != frame.netColors {
            uploadedNetColors = frame.netColors
            netColorBuffer = try? gpuBuffer(frame.netColors.isEmpty ? [SIMD4<Float>.zero] : frame.netColors, device)
        }
        if netColorBuffer == nil { uniforms.netColorCount = 0 }
        let copperHidden = !scene.stack.contains { ($0.kind == .copper || $0.kind == .plane) && !frame.hiddenLayers.contains($0.layer) }
        let barrels = stack.barrels == nil ? -1 : stack.rows.count
        func visible(_ i: Int) -> Bool {
            i == barrels ? !copperHidden : draws[i].layer.map { !frame.hiddenLayers.contains($0) } ?? !(draws[i].body.map(frame.hiddenBodies.contains) ?? false)
        }
        lastTriangles = 0; lastDrawCalls = 0
        encoder.setCullMode(.none)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        func row(_ draw: Draw) {
            var color = draw.color.rgba
            encoder.setVertexBuffer(draw.vertices, offset: 0, index: 0)
            encoder.setVertexBytes(&color, length: 16, index: 2)
            encoder.setVertexBuffer(netColorBuffer, offset: 0, index: 3)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: draw.count, indexType: .uint32, indexBuffer: draw.indices, indexBufferOffset: 0)
            lastTriangles += draw.count / 3; lastDrawCalls += 1
        }
        let instances = upload.instances
        func model(_ group: InstanceGroup) {
            guard let instances else { return }
            encoder.setVertexBuffer(group.geometry.positions, offset: 0, index: 0)
            encoder.setVertexBuffer(instances, offset: group.offset * MemoryLayout<Instance>.stride, index: 2)
            encoder.setVertexBuffer(group.geometry.normals, offset: 0, index: 3)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: group.indices.count, indexType: .uint32, indexBuffer: group.geometry.indices,
                                          indexBufferOffset: group.indices.lowerBound * 4, instanceCount: group.count)
            lastTriangles += group.indices.count / 3 * group.count; lastDrawCalls += 1
        }
        encoder.setDepthStencilState(depthWrite)
        encoder.setRenderPipelineState(stackOpaque)
        for i in draws.indices where draws[i].color.alpha >= 1 && visible(i) { row(draws[i]) }
        encoder.setRenderPipelineState(modelOpaque)
        for group in groups where !group.translucent { model(group) }
        // Translucent rows and placements together, farthest first by view depth of their bounds centre.
        let eye = frame.view.position, forward = simd_normalize(SIMD3(frame.view.targetX, frame.view.targetY, frame.view.targetZ) - eye)
        func depth(_ point: SIMD3<Double>, _ index: Int) -> Double {
            var p = point; p.z += Double(explode) * (Double(index) - Double(center))
            return simd_dot(p - eye, forward)
        }
        blended.removeAll(keepingCapacity: true)
        for i in draws.indices where draws[i].color.alpha < 1 && visible(i) { blended.append((depth(draws[i].center, draws[i].index), i)) }
        for (g, group) in groups.enumerated() where group.translucent { blended.append((depth(group.center, group.index), draws.count + g)) }
        // Insertion sort in place: a handful of items, no allocation.
        for i in blended.indices.dropFirst() {
            let item = blended[i]; var j = i
            while j > 0, blended[j - 1].depth < item.depth { blended[j] = blended[j - 1]; j -= 1 }
            blended[j] = item
        }
        encoder.setDepthStencilState(depthRead)
        for (_, item) in blended {
            if item < draws.count {
                // A mask's lower face lies on the copper it covers; the bias keeps translucent faces in front of coplanar opaque ones.
                encoder.setRenderPipelineState(stackBlended); encoder.setDepthBias(4, slopeScale: 0.25, clamp: 0)
                row(draws[item])
            } else {
                encoder.setRenderPipelineState(modelBlended); encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
                model(groups[item - draws.count])
            }
        }
        encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
    }

    /// Encodes, presents (when given a drawable) and commits one frame.
    @discardableResult
    public func render(_ pass: MTLRenderPassDescriptor, drawable: MTLDrawable?, frame: PCB3DFrame, width: Double, height: Double) throws -> MTLCommandBuffer {
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { throw PCBRenderError("Cannot encode 3D frame.") }
        do { try encode(encoder, frame: frame, width: width, height: height) } catch { encoder.endEncoding(); throw error }
        encoder.endEncoding()
        if let drawable { commands.present(drawable) }
        commands.commit()
        return commands
    }

    /// Offscreen render for tests and diagnostics, sRGB-tagged RGBA.
    public func image(frame: PCB3DFrame, width: Int, height: Int) throws -> CGImage {
        guard (16...8192).contains(width), (16...8192).contains(height) else { throw PCBRenderError("Invalid 3D image size.") }
        func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            d.usage = usage; d.storageMode = format == Self.depthFormat ? .private : .shared
            guard let t = device.makeTexture(descriptor: d) else { throw PCBRenderError("Cannot allocate 3D render target.") }
            return t
        }
        let color = try texture(.bgra8Unorm, [.renderTarget, .shaderRead]), depth = try texture(Self.depthFormat, .renderTarget)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color; pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
        pass.depthAttachment.texture = depth; pass.depthAttachment.loadAction = .clear; pass.depthAttachment.clearDepth = 0
        let commands = try render(pass, drawable: nil, frame: frame, width: Double(width), height: Double(height))
        commands.waitUntilCompleted()
        if let error = commands.error { throw PCBRenderError("3D frame failed: \(error)") }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        color.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        for i in stride(from: 0, to: bytes.count, by: 4) { bytes.swapAt(i, i + 2) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else { throw PCBRenderError("Cannot create 3D image.") }
        return image
    }

    public func png(frame: PCB3DFrame, width: Int, height: Int) throws -> Data { try pngData(image(frame: frame, width: width, height: height)) }

    private nonisolated static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct StackVertex { packed_float3 position; uint layer; uint net; };
    struct Uniforms { float4x4 viewProjection; float4 light; float explode; float center; uint dimmed; float dim; uint netColorCount; };
    struct Instance { float4x4 transform; float4 color; float4 layer; };
    struct Out { float4 position [[position]]; float3 world; float3 normal; float4 color; };

    float4 emphasis(float4 c, uint net, constant Uniforms& u, const device float4* netColors) {
        bool emphasized = net < u.netColorCount && netColors[net].a > 0;
        if (emphasized) c.rgb = netColors[net].rgb;
        // Dimmed translucent rows (mask, prepreg) also fade, so highlighted copper under the mask stays visible.
        else if (u.dimmed != 0) { c.rgb *= u.dim; if (c.a < 1) c.a *= u.dim; }
        return c;
    }
    float4 shade(float4 c, float3 n, constant Uniforms& u) { return float4(c.rgb * (0.45 + 0.55 * abs(dot(n, u.light.xyz))), c.a); }

    vertex Out stackVertex(uint vid [[vertex_id]], const device StackVertex* vertices [[buffer(0)]], constant Uniforms& u [[buffer(1)]],
                           constant float4& color [[buffer(2)]], const device float4* netColors [[buffer(3)]]) {
        StackVertex v = vertices[vid];
        float3 p = float3(v.position);
        p.z += u.explode * (float(v.layer) - u.center);
        Out o; o.position = u.viewProjection * float4(p, 1); o.world = p; o.normal = float3(0, 0, 1);
        o.color = emphasis(color, v.net, u, netColors);
        return o;
    }
    // Stack faces carry no normals: flat shading from screen-space derivatives.
    fragment float4 flatFragment(Out in [[stage_in]], constant Uniforms& u [[buffer(1)]]) {
        return shade(in.color, normalize(cross(dfdx(in.world), dfdy(in.world))), u);
    }
    vertex Out modelVertex(uint vid [[vertex_id]], uint iid [[instance_id]], const device packed_float3* positions [[buffer(0)]],
                           constant Uniforms& u [[buffer(1)]], const device Instance* instances [[buffer(2)]], const device packed_float3* normals [[buffer(3)]]) {
        Instance i = instances[iid];
        float4 p = i.transform * float4(float3(positions[vid]), 1);
        p.z += u.explode * (i.layer.x - u.center);
        Out o; o.position = u.viewProjection * p; o.world = p.xyz; o.normal = (i.transform * float4(float3(normals[vid]), 0)).xyz;
        o.color = i.color;
        if (u.dimmed != 0) o.color.rgb *= u.dim;
        return o;
    }
    fragment float4 smoothFragment(Out in [[stage_in]], constant Uniforms& u [[buffer(1)]]) {
        float3 n = length(in.normal) > 0 ? normalize(in.normal) : float3(0, 0, 1);
        return shade(in.color, n, u);
    }
    """
}

func validateModelMaterials(_ materials: [PCB3DModelMaterial], indexCount: Int) throws {
    guard !materials.isEmpty else { return }
    var end = 0
    for material in materials {
        guard material.indices.lowerBound == end, !material.indices.isEmpty,
              material.indices.count % 3 == 0, material.indices.upperBound <= indexCount,
              material.color.map({ [$0.red,$0.green,$0.blue,$0.alpha].allSatisfy { $0.isFinite && (0...1).contains($0) } }) ?? true
        else { throw PCBRenderError("Invalid STEP material ranges") }
        end = material.indices.upperBound
    }
    guard end == indexCount else { throw PCBRenderError("Incomplete STEP material ranges") }
}
