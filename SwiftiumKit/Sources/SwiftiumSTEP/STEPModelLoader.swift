import Foundation
import CryptoKit
import simd
import SwiftiumDerived
import SwiftiumModel
import SwiftiumOCCT

public struct STEPError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// OCCT owns the atomic flag; the token outlives every native call using it.
public final class STEPCancellation: @unchecked Sendable {
    let pointer: OpaquePointer
    public init() throws {
        guard let value = swiftium_occt_cancellation_create() else { throw STEPError("Cannot allocate STEP cancellation token") }
        pointer = value
    }
    public var isCancelled: Bool { swiftium_occt_is_cancelled(pointer) != 0 }
    public func cancel() { swiftium_occt_cancel(pointer) }
    deinit { swiftium_occt_cancellation_free(pointer) }
}

public enum STEPModelLoader {
    /// Native STEP units and assembly placements are resolved into millimetres by OCCT.
    public static func read(_ bytes: Data, deflectionMillimetres: Double = 0.025,
                            maximumTriangles: Int = 1_000_000, cancellation: STEPCancellation? = nil) throws -> PCB3DModelGeometry {
        guard (1...2_000_000).contains(maximumTriangles), bytes.count <= 16*1024*1024,
              (0.001...1).contains(deflectionMillimetres), deflectionMillimetres.isFinite else { throw STEPError("Invalid STEP limits") }
        var error = [CChar](repeating:0,count:1024)
        let mesh = bytes.withUnsafeBytes { buffer in
            swiftium_occt_read_step(buffer.bindMemory(to:UInt8.self).baseAddress,buffer.count,
                deflectionMillimetres,maximumTriangles,cancellation?.pointer,&error,error.count)
        }
        guard let mesh else { throw STEPError(String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)) }
        defer { swiftium_occt_mesh_free(mesh) }
        let count = swiftium_occt_vertex_count(mesh), indexCount = swiftium_occt_index_count(mesh)
        guard let positions = swiftium_occt_positions(mesh), let normals = swiftium_occt_normals(mesh),
              let indices = swiftium_occt_indices(mesh), count > 0, indexCount > 0 else { throw STEPError("OCCT returned no geometry") }
        let materialCount = swiftium_occt_material_count(mesh)
        guard let nativeMaterials = swiftium_occt_materials(mesh), materialCount > 0 else { throw STEPError("OCCT returned no material ranges") }
        let materials = (0..<materialCount).map { i in
            let range = nativeMaterials[i], start = Int(range.firstIndex)
            return PCB3DModelMaterial(indices:start..<start+Int(range.indexCount),
                color:range.red < 0 ? nil : .init(red:range.red,green:range.green,blue:range.blue,alpha:range.alpha))
        }
        return PCB3DModelGeometry(vertices:(0..<count).map { SIMD3(positions[$0*3],positions[$0*3+1],positions[$0*3+2]) },
            normals:(0..<count).map { SIMD3(normals[$0*3],normals[$0*3+1],normals[$0*3+2]) },
            indices:Array(UnsafeBufferPointer(start:indices,count:indexCount)),materials:materials,
            unsupportedStyleCount:swiftium_occt_unsupported_style_count(mesh),missingFaceCount:swiftium_occt_missing_face_count(mesh),
            degenerateFaceCount:swiftium_occt_degenerate_face_count(mesh),invalidFaceCount:swiftium_occt_invalid_face_count(mesh),
            repairedFaceCount:swiftium_occt_repaired_face_count(mesh),missingFaceArea:swiftium_occt_missing_face_area(mesh))
    }
}

extension STEPModelLoader {
    /// Body-local footprint rectangle [minX, minY, maxX, maxY] in ticks of a mesh's bounds projected into the board plane with the
    /// 3D view's X/Y tilt (the Z turn is applied by the outline); nil when it has no area.
    public static func footprintOutline(_ mesh: PCB3DModelGeometry, rotationX: Double = 0, rotationY: Double = 0) -> [Int64]? {
        guard !mesh.vertices.isEmpty else { return nil }
        let tilt = PCB3DModelInstance.placement(.init(xTicks: 0, yTicks: 0, rotationX: rotationX, rotationY: rotationY), bottom: false, origin: ScenePoint(x: 0, y: 0), thickness: 0)
        // The mesh vertices, not the 8 bounds corners: a tilted box's corners can reach beyond the tilted mesh.
        let corners = mesh.vertices.map { (c: SIMD3<Double>) -> SIMD3<Double> in let v = tilt * SIMD4<Double>(c.x, c.y, c.z, 1); return SIMD3<Double>(v.x, v.y, v.z) }
        let ticksPerMillimetre = 10_000 / 0.0254
        func tick(_ v: Double) -> Int64? { abs(v) < 1_000 ? Int64((v * ticksPerMillimetre).rounded()) : nil }
        guard let x0 = tick(corners.map(\.x).min()!), let y0 = tick(corners.map(\.y).min()!),
              let x1 = tick(corners.map(\.x).max()!), let y1 = tick(corners.map(\.y).max()!), x1 > x0, y1 > y0 else { return nil }
        return [x0, y0, x1, y1]
    }
    /// A link edit with the model's measured outline; read off the main actor. Any STEP failure keeps the edit as it is.
    public static func outlining(_ edit: FootprintEdit) -> FootprintEdit {
        guard case var .linkSTEP(body) = edit, let bytes = body.step,
              let mesh = try? read(bytes, deflectionMillimetres: 0.2, maximumTriangles: 200_000) else { return edit }
        body.outlineRect = footprintOutline(mesh, rotationX: body.placement.rotationX, rotationY: body.placement.rotationY)
        return .linkSTEP(body)
    }
    /// A placement edit with the outline of its body's model `step` re-measured at the new X/Y tilt (a link edit: measured from its
    /// own bytes); read off the main actor. A STEP failure, or a model with no area, keeps the edit (the contour then only follows
    /// the move).
    public static func outlining(_ edit: FootprintEdit, step: Data) -> FootprintEdit {
        if case .linkSTEP = edit { return outlining(edit) }
        guard case let .placement(slot, p, _) = edit, let mesh = try? read(step, deflectionMillimetres: 0.2, maximumTriangles: 200_000),
              let rect = footprintOutline(mesh, rotationX: p.rotationX, rotationY: p.rotationY) else { return edit }
        return .placement(slot, p, outlineRect: rect)
    }
}

/// One progressive 3D build step: the scene so far and how many unique embedded models were read.
public struct PCB3DBuildProgress: Sendable {
    public let scene: PCB3DScene
    public let loadedModels, totalModels: Int
}

/// Lazy, document-local cache: opening a 2D board does no STEP work, and closing it releases its meshes.
public enum PCB3DLoader {
    /// `prepare` gets the bare scene once, off the main actor and before any snapshot, while the loader holds the only copy
    /// (a GPU upload can release the stack meshes there), with a check that turns true once the build is cancelled. `progress` first receives the bare board (stack, saved envelopes),
    /// then populated snapshots at most every 150 ms while STEP models are read; the returned scene is the finished one.
    public static func build(_ input: PCB3DInput, maximumMeshBytes: Int = 128*1024*1024,
                             prepare: (@Sendable (inout PCB3DScene, _ cancelled: @Sendable () -> Bool) throws -> Void)? = nil,
                             progress: (@Sendable (PCB3DBuildProgress) -> Void)? = nil) async throws -> PCB3DScene {
        guard maximumMeshBytes > 0 else { throw STEPError("Invalid STEP mesh memory limit") }
        let cancellation = try STEPCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let work = Task.detached(priority:.userInitiated) {
                let parameters = input.parameters
                let ids = Set(parameters.bodies.values.filter { $0.modelType == 1 }.compactMap(\.modelID)).sorted()
                let (parsed, sink) = AsyncStream.makeStream(of:ParsedModel.self)
                // STEP reading overlaps the substrate triangulation; meshes queue until the bare board exists.
                async let reading: Void = read(ids,from:input.stepPayload,maximumMeshBytes:maximumMeshBytes,cancellation:cancellation,into:sink)
                var scene = PCB3DScene.bare(board:input.board,parameters:parameters)
                try prepare?(&scene) { cancellation.isCancelled }
                if cancellation.isCancelled { throw CancellationError() }
                progress?(.init(scene:scene,loadedModels:0,totalModels:ids.count))
                var loaded = 0, anyMesh = false, published = ContinuousClock.now
                for await item in parsed {
                    if item.id != nil { loaded += 1 }
                    scene.issues += item.issues
                    if let id = item.id, let mesh = item.mesh {
                        anyMesh = true
                        scene.place(modelID:id,geometry:mesh,board:input.board,parameters:parameters)
                    }
                    if ContinuousClock.now - published > .milliseconds(150) {
                        progress?(.init(scene:scene,loadedModels:loaded,totalModels:ids.count)); published = .now
                    }
                }
                await reading
                if cancellation.isCancelled { throw CancellationError() }
                if anyMesh { scene.issues.append("STEP tessellation: 0.025 mm chord tolerance; STEP surface colours/opacity are imported, with saved body colour for unstyled faces or explicit override. Layer styles, textures, visibility and lighting materials are not reproduced. Compound rotation and bottom-side conventions require aligned reference validation.") }
                scene.finish(parameters:parameters)
                return scene
            }
            let scene = try await work.value
            try Task.checkCancellation()
            return scene
        } onCancel: { cancellation.cancel() }
    }

    private struct ParsedModel: Sendable {
        var id: String?
        var mesh: PCB3DModelGeometry?
        var issues: [String] = []
    }

    /// ponytail: sequential OCCT reads (~11 s for OpenRex's 50 models); parallel readers need an OCCT thread-safety check first.
    private static func read(_ ids: [String], from models: Result<@Sendable (String) throws -> Data, any Error>, maximumMeshBytes: Int,
                             cancellation: STEPCancellation, into sink: AsyncStream<ParsedModel>.Continuation) async {
        defer { sink.finish() }
        var cache: [SHA256.Digest:PCB3DModelGeometry] = [:]
        var failures: [SHA256.Digest:String] = [:]
        var usedBytes = 0
        let stepPayload: @Sendable (String) throws -> Data
        do { stepPayload = try models.get() }
        catch { sink.yield(.init(issues:["Embedded models: \(error); saved envelopes used when available."])); return }
        for id in ids {
            if cancellation.isCancelled { break }
            var item = ParsedModel(id:id)
            do {
                let bytes = try stepPayload(id)
                let key = SHA256.hash(data:bytes)
                if let mesh = cache[key] { item.mesh = mesh; sink.yield(item); continue }
                if let failure = failures[key] { throw STEPError(failure) }
                do {
                    let mesh = try STEPModelLoader.read(bytes,cancellation:cancellation)
                    guard mesh.byteCount <= maximumMeshBytes-usedBytes else { throw STEPError("Document STEP mesh budget exceeded") }
                    usedBytes += mesh.byteCount; cache[key] = mesh; item.mesh = mesh
                    if mesh.unsupportedStyleCount > 0 { item.issues.append("Model \(id): \(mesh.unsupportedStyleCount) STEP presentation styles include visibility or material properties beyond surface RGBA; surface colours are shown.") }
                    if mesh.degenerateFaceCount > 0 { item.issues.append("Model \(id): \(mesh.degenerateFaceCount) zero-area faces have no renderable surface.") }
                    if mesh.repairedFaceCount > 0 { item.issues.append("Model \(id): \(mesh.repairedFaceCount) faces tessellated after exact NURBS surface conversion.") }
                } catch {
                    failures[key] = String(describing:error)
                    throw error
                }
            } catch { item.issues.append("Model \(id): \(error); saved envelope used when available.") }
            sink.yield(item)
        }
    }
}
