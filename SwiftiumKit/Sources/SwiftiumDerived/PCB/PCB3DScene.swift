import Foundation
import SwiftiumModel

public struct PCB3DMesh: Sendable {
    public var vertices: [SIMD3<Double>]
    public var indices: [UInt32]
    public var color: SceneColor
    public var name: String
    /// The component body this mesh stands for; nil for the substrate.
    public var bodySlot: UInt32?
    public init(vertices: [SIMD3<Double>], indices: [UInt32], color: SceneColor, name: String, bodySlot: UInt32? = nil) {
        self.vertices = vertices; self.indices = indices; self.color = color; self.name = name; self.bodySlot = bodySlot
    }
}
/// Derived millimetres relative to a local origin; no coordinate changes enter the board model.
public struct PCB3DScene: Sendable {
    /// Component body envelopes; the board itself is `stack` plus `barrels`.
    public var meshes: [PCB3DMesh]
    /// Physical stack rows, top to bottom.
    public var stack: [PCB3DStackLayer] = []
    /// Plated hole walls, stretching between their start and end rows when exploded.
    public var barrels = PCB3DLayerMesh()
    public var originTicks: ScenePoint
    /// Z of the top surface; the bottom surface is Z 0.
    public var thicknessMillimetres: Double
    public var radiusMillimetres: Double
    /// `radiusMillimetres` widened by the stack artwork and barrels (copper and silk can lie outside the outline): the orthographic
    /// depth range. Computed in `bare`, before the GPU stack empties the row meshes; `place` grows it with the models.
    public var depthRadiusMillimetres = 0.0
    public var issues: [String]
    public var bodyCount: Int
    public var drillHoleCount: Int
    public var models: [PCB3DModelInstance] = []
    /// Z distance between neighbouring stack rows at full explode.
    public var explodeGapMillimetres = 0.0

    /// `bare`, then `place` per model, then `finish`: the same scene the progressive loader assembles.
    public static func build(board: Board, parameters: PCB3DParameters = .init(), models: [String: PCB3DModelGeometry] = [:]) -> Self {
        var scene = bare(board:board,parameters:parameters)
        for id in models.keys.sorted() { scene.place(modelID:id,geometry:models[id]!,board:board,parameters:parameters) }
        scene.finish(parameters:parameters)
        return scene
    }

    /// Stack geometry and every body's saved envelope. STEP bodies keep their envelope as a placeholder until `place` replaces it.
    public static func bare(board: Board, parameters: PCB3DParameters = .init()) -> Self {
        let scale = 0.00000254
        let flat = flatScene(board: board, parameters: parameters)
        var issues = parameters.issues
        for id in board.vias.ids {
            if let message = board.vias[id]?.diameterApproximation, !issues.contains(where: { $0.contains(message) }) { issues.append(message) }
        }
        var outline = outlineRings(parameters, issues: &issues).first ?? []
        if outline.count < 3 {
            let b = flat.bounds.isEmpty ? SceneBounds(minX:0,minY:0,maxX:1_000_000,maxY:1_000_000) : flat.bounds
            outline = [.init(x:b.minX,y:b.minY),.init(x:b.maxX,y:b.minY),.init(x:b.maxX,y:b.maxY),.init(x:b.minX,y:b.maxY)]
            issues.append("Board outline unavailable: the stack uses the rectangular bounds of decoded artwork.")
        }
        var bounds = SceneBounds.empty
        for p in outline { bounds.include(p) }
        let origin = bounds.center
        func local(_ p:ScenePoint) -> ScenePoint { .init(x:(p.x-origin.x)*scale,y:(p.y-origin.y)*scale) }
        let board3D = PCB3DStackBuilder.build(board:board,scene:flat,parameters:parameters,outline:outline,origin:origin)
        issues += board3D.issues
        let thickness = board3D.thickness
        var meshes: [PCB3DMesh] = []
        var bodyCount = 0
        for id in board.bodies.ids {
            guard let body = board.bodies[id] else { continue }
            let metadata = parameters.bodies[id.slot]
            let (side, sideIssue) = Self.side(body,metadata,board)
            if let sideIssue { issues.append("Body \(id.slot): \(sideIssue)") }
            guard let bottom = side else { continue }
            // STEP bodies report envelope problems in `finish`, only when no model replaced the placeholder.
            let step = isSTEP(metadata)
            let low = Double(body.standoffHeight)*scale, high = Double(body.overallHeight)*scale
            guard low.isFinite,high.isFinite,low >= 0,high > low else { if !step { issues.append("Body \(id.slot): missing or invalid height range; omitted.") }; continue }
            let contours = body.contours.map { board.contours[$0].map { local(.init(x:$0.x.doubleValue,y:$0.y.doubleValue)) } }
            let substitute = metadata?.modelType != 0
            do {
                meshes.append(try extrude(contours,low:bottom ? -high : thickness+low,high:bottom ? -low : thickness+high,
                    color:color(metadata),name:substitute ? envelopeName(id.slot) : "Body \(id.slot) extrusion",bodySlot:id.slot))
                bodyCount += 1
                if substitute && !step { issues.append(envelopeIssue(id.slot,metadata)) }
            } catch { if !step { issues.append("Body \(id.slot) contour rejected: \(error).") } }
        }
        let corners = outline.map(local)
        let radius = meshes.reduce(corners.reduce(1.0) { max($0,simdLength(SIMD3($1.x,$1.y,thickness))) }) { radius,mesh in mesh.vertices.reduce(radius) { max($0,simdLength($1)) } }
        var scene = Self(meshes:meshes,stack:board3D.layers,barrels:board3D.barrels,originTicks:origin,thicknessMillimetres:thickness,radiusMillimetres:radius,issues:issues,bodyCount:bodyCount,drillHoleCount:board3D.drillHoleCount)
        scene.depthRadiusMillimetres = (board3D.layers.map(\.mesh) + [board3D.barrels]).reduce(radius) { r,mesh in
            mesh.vertices.reduce(r) { max($0,simdLength(SIMD3(Double($1.x),Double($1.y),Double($1.z)))) }
        }
        scene.explodeGapMillimetres = max(bounds.width,bounds.height)*scale*0.5/Double(max(1,board3D.layers.count-1))
        return scene
    }

    /// The 2D scene the stack rows are built from (negative planes as artwork); the vector 3D export paints the board from it.
    public static func flatScene(board: Board, parameters: PCB3DParameters) -> PCBScene {
        PCBScene(board, negativePlaneArtwork: true, text: .init(parameters: parameters.textParameters, boardName: parameters.boardName))
    }
    /// The board's area in ticks: its outer ring, then its cutout rings (fill even-odd); nil without a valid outline.
    public static func boardRings(_ parameters: PCB3DParameters) -> [[ScenePoint]]? {
        var issues: [String] = []
        let rings = outlineRings(parameters, issues: &issues)
        return rings.isEmpty ? nil : rings
    }
    /// The outline and cutouts as `boardShape` makes them; a rejected shape gives the saved outline alone when it leaves any area,
    /// none without one (`bare` falls back to the artwork bounds).
    static func outlineRings(_ parameters: PCB3DParameters, issues: inout [String]) -> [[ScenePoint]] {
        do {
            let points = try outlinePoints(parameters.outline)
            guard !points.isEmpty else { return [] }
            let cuts = cutoutRings(parameters.cutouts, issues: &issues)
            do { return try boardShape(points, cutouts: cuts) }
            catch {
                // The fabrication profile writes the saved outline in this case; the stack's slabs fill it non-zero (a
                // self-crossing outline keeps every lobe) whenever that leaves any area.
                issues.append("Board outline rejected: \(error).")
                return PolygonBoolean.run(.union, [points])?.isEmpty == false ? [points] : []
            }
        }
        catch { issues.append("Board outline rejected: \(error).") }
        return []
    }

    /// Places every body that uses `modelID`, replacing its envelope placeholder. Returns the number of new instances.
    @discardableResult
    public mutating func place(modelID: String, geometry mesh: PCB3DModelGeometry, board: Board, parameters: PCB3DParameters) -> Int {
        let origin = originTicks, before = models.count
        var replaced: Set<UInt32> = []
        for id in board.bodies.ids {
            guard let metadata = parameters.bodies[id.slot], Self.isSTEP(metadata), metadata.modelID == modelID,
                  let placement = metadata.placement, let body = board.bodies[id], let bottom = Self.side(body,metadata,board).bottom,
                  [placement.rotation,placement.rotationX,placement.rotationY,placement.rotationZ].allSatisfy({ $0.isFinite && abs($0) <= 360_000 }) else { continue }
            let instance = PCB3DModelInstance(geometry:mesh,transform:PCB3DModelInstance.placement(placement,bottom:bottom,origin:origin,thickness:thicknessMillimetres),
                color:Self.color(metadata),name:"Body \(id.slot) STEP",overrideColor:metadata.overrideColor,bodySlot:id.slot,bottom:bottom)
            models.append(instance)
            replaced.insert(id.slot)
            for point in mesh.boundsCorners { let length = simdLength(instance.position(point)); radiusMillimetres = max(radiusMillimetres,length); depthRadiusMillimetres = max(depthRadiusMillimetres,length) }
            if mesh.missingFaceCount > 0 { issues.append("Body \(id.slot): STEP has \(mesh.missingFaceCount) untessellated faces (\(mesh.invalidFaceCount) invalid boundaries; \(mesh.missingFaceArea) mm² surface area).") }
        }
        let envelopes = meshes.count
        meshes.removeAll { $0.bodySlot.map(replaced.contains) ?? false }
        bodyCount += replaced.count - (envelopes - meshes.count)
        return models.count - before
    }

    /// Reports STEP bodies left on their envelope and translucency.
    public mutating func finish(parameters: PCB3DParameters) {
        let placed = Set(models.compactMap(\.bodySlot)), enveloped = Set(meshes.compactMap(\.bodySlot))
        for slot in parameters.bodies.keys.sorted() where Self.isSTEP(parameters.bodies[slot]) && !placed.contains(slot) {
            issues.append(enveloped.contains(slot) ? Self.envelopeIssue(slot,parameters.bodies[slot]) : "Body \(slot): STEP model and saved envelope unavailable; omitted.")
        }
        if meshes.contains(where: { $0.color.alpha < 1 }) || models.contains(where: { instance in
            instance.color.alpha < 1 || (!instance.overrideColor && instance.geometry.materials.contains { ($0.color?.alpha ?? 1) < 1 })
        }) { issues.append("Surface opacity is preserved in the native 3D view; CPU diagnostic projections approximate translucent surfaces as opaque.") }
    }

    /// Name of a body's saved-envelope mesh; renderers remove it when `place` replaces the body.
    public static func envelopeName(_ slot: UInt32) -> String { "Body \(slot) envelope substitution" }
    static func isSTEP(_ metadata: PCB3DParameters.Body?) -> Bool { metadata?.modelType == 1 && metadata?.modelID != nil }
    private static func envelopeIssue(_ slot: UInt32, _ metadata: PCB3DParameters.Body?) -> String {
        "Body \(slot): model type \(metadata?.modelType.map(String.init) ?? "unknown") shown as saved contour envelope; STEP/cylinder/sphere geometry is not parsed for this body."
    }
    static func color(_ metadata: PCB3DParameters.Body?) -> SceneColor {
        let bgr = metadata?.colorBGR ?? 0x808080, raw = metadata?.opacity ?? 1
        return SceneColor(red:Float(bgr & 255)/255,green:Float((bgr>>8)&255)/255,blue:Float((bgr>>16)&255)/255,
            alpha:Float(raw.isFinite && (0...1).contains(raw) ? raw : 1))
    }
    /// Board side from the saved projection, else the owning component; nil omits the body.
    static func side(_ body: ComponentBody, _ metadata: PCB3DParameters.Body?, _ board: Board) -> (bottom: Bool?, issue: String?) {
        if let projection = metadata?.projection {
            guard projection == 0 || projection == 1 else { return (nil,"unsupported projection \(projection); omitted.") }
            return (projection == 1,nil)
        }
        if let component = body.header.component, let owner = board.components[component] {
            return (owner.layer == PcbLayer(0x0100FFFF),"side inferred from owning component.")
        }
        return (nil,"placement side unavailable; omitted.")
    }

    /// Each cutout's outer ring, as the 3D board and the fabrication profile cut it. Board material inside a cutout (a cutout
    /// region's hole) and rings of fewer than 3 vertices are left out of both, with one issue each.
    static func cutoutRings(_ cutouts: [[[ContourPoint]]], issues: inout [String]) -> [[ScenePoint]] {
        let islands = cutouts.reduce(0) { $0 + max(0, $1.count - 1) }, rings = cutouts.compactMap(\.first).filter { $0.count >= 3 }
        if islands > 0 { issues.append("Board material inside cutouts not drawn (\(islands))") }
        if rings.count < cutouts.count { issues.append("Board cutouts with fewer than 3 vertices not drawn (\(cutouts.count - rings.count))") }
        return rings.map { $0.map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) } }
    }

    /// Effective Board6 area: non-zero union, then cutouts, in integer ticks.
    static func boardShape(_ outline: [ScenePoint], cutouts: [[ScenePoint]]) throws -> [[ScenePoint]] {
        for ring in cutouts {
            for i in ring.indices {
                let a = ring[i], b = ring[(i+1)%ring.count], c = ring[(i+2)%ring.count]
                let dx = b.x-a.x, dy = b.y-a.y, nextDX = c.x-b.x, nextDY = c.y-b.y
                if a == b || (dx*nextDY == dy*nextDX && dx*nextDX + dy*nextDY < 0) {
                    throw CommandError.invalidArgument("PCB board cutout has a retraced or zero-length edge; the routed profile would not match its validated outline")
                }
            }
            _ = try SceneTriangulation.triangulate([ring])
        }
        // Only FAZURE's measured fillet excursions qualify for point-contact splicing.
        func connected(_ polygons: [[[ScenePoint]]]) -> [[ScenePoint]]? {
            // Clipper may retain the same lobes inside one contour; split exact repeats before checking their size.
            var simple = polygons, p = 0
            while p < simple.count {
                let ring = simple[p][0]
                var seen: [ScenePoint: Int] = [:], contact: (Int, Int)?
                for i in ring.indices {
                    if let j = seen.updateValue(i, forKey: ring[i]) { contact = (j,i); break }
                }
                guard let (i,j) = contact else { p += 1; continue }
                guard simple[p].count == 1, j-i >= 3, ring.count-(j-i) >= 3, simple.count < 5 else { return nil }
                simple[p] = [Array(ring[..<i]) + ring[j...]]
                simple.append([Array(ring[i..<j])])
            }
            let ordered = simple.sorted { abs(SceneTriangulation.area($0[0])) > abs(SceneTriangulation.area($1[0])) }
            guard var rings = ordered.first else { return nil }
            let mainArea = abs(SceneTriangulation.area(rings[0]))
            var pending = Array(ordered.dropFirst())
            guard pending.count <= 4, pending.allSatisfy({ polygon in
                guard polygon.count == 1 else { return false }
                var bounds = SceneBounds.empty
                for point in polygon[0] { bounds.include(point) }
                let width = bounds.maxX-bounds.minX, height = bounds.maxY-bounds.minY
                let area = abs(SceneTriangulation.area(polygon[0]))
                return max(width,height) <= 19_686 && min(width,height) <= 1_091
                    && area <= 3_300_000 && area <= mainArea * 1e-8
            }) else { return nil }
            while !pending.isEmpty {
                let vertices = Set(rings[0])
                guard let p = pending.firstIndex(where: { $0[0].contains(where: vertices.contains) }),
                      let j = pending[p][0].firstIndex(where: vertices.contains),
                      let i = rings[0].firstIndex(of: pending[p][0][j]) else { return nil }
                let next = pending.remove(at: p)
                rings[0].insert(contentsOf: Array(next[0][j...]) + next[0][..<j], at: i)
                rings += next.dropFirst()
            }
            return rings
        }
        guard let polygons = PolygonBoolean.run(.union, [outline]), let united = connected(polygons) else {
            throw CommandError.invalidArgument("Saved Board6 outline splits, empties or has point-connected sections outside the supported fillet envelope")
        }
        let rounded = outline.map { ScenePoint(x: $0.x.rounded(), y: $0.y.rounded()) }
        if (try? SceneTriangulation.triangulate([rounded])) == nil {
            let area = polygons.reduce(0.0) { $0 + abs(SceneTriangulation.area($1[0])) - $1.dropFirst().reduce(0) { $0 + abs(SceneTriangulation.area($1)) } }
            guard polygons.count > 1, abs(abs(SceneTriangulation.area(rounded))-area) <= 3_300_000 else {
                throw CommandError.invalidArgument("Saved Board6 outline has crossings outside the supported fillet envelope")
            }
        }
        // Cutout winding must not cancel overlapping cutouts in the non-zero union.
        let cuts = cutouts.flatMap { PolygonBoolean.wound([$0]) }
        let shape: [[ScenePoint]]
        if cuts.isEmpty { shape = united }
        else {
            guard let difference = PolygonBoolean.run(.difference, PolygonBoolean.wound(united), cuts).flatMap(connected) else {
                throw CommandError.invalidArgument("Board cutouts split or empty the board")
            }
            shape = difference
        }
        _ = try SceneTriangulation.triangulate(shape)
        return shape
    }

    static func outlinePoints(_ vertices:[ShapeVertex]) throws -> [ScenePoint] {
        guard vertices.count >= 3 else { return [] }
        var result: [ScenePoint] = []
        for (i,v) in vertices.enumerated() {
            let a = ScenePoint(x:Double(v.x),y:Double(v.y)), next = vertices[(i+1)%vertices.count]
            result.append(a)
            guard v.isArc else { continue }
            guard v.radius > 0,v.startAngle.isFinite,v.endAngle.isFinite,
                  abs(v.startAngle) <= 360_000,abs(v.endAngle) <= 360_000 else { throw SceneTriangulationError.invalidContour }
            let radius = Double(v.radius), start = v.startAngle * .pi/180
            let difference = v.endAngle-v.startAngle
            guard difference.isFinite else { throw SceneTriangulationError.invalidContour }
            var sweep = difference.truncatingRemainder(dividingBy:360)
            if sweep <= 0 { sweep += 360 }; sweep *= .pi/180
            func p(_ angle:Double) -> ScenePoint { .init(x:Double(v.centerX)+radius*cos(angle),y:Double(v.centerY)+radius*sin(angle)) }
            let end = ScenePoint(x:Double(next.x),y:Double(next.y))
            let forward = hypot(a.x-p(start).x,a.y-p(start).y) <= 2
            let first = forward ? p(start) : p(start+sweep), last = forward ? p(start+sweep) : p(start)
            guard hypot(a.x-first.x,a.y-first.y) <= 2,hypot(end.x-last.x,end.y-last.y) <= 2 else { throw SceneTriangulationError.invalidContour }
            let segments = max(1,Int(ceil(sweep / (.pi/96))))
            for n in 1..<segments { result.append(p(start + sweep*(forward ? Double(n)/Double(segments) : 1-Double(n)/Double(segments)))) }
        }
        return result
    }
    static func extrude(_ rings:[[ScenePoint]], low:Double, high:Double, color:SceneColor, name:String, bodySlot:UInt32? = nil) throws -> PCB3DMesh {
        guard low.isFinite,high.isFinite, high > low else { throw SceneTriangulationError.invalidContour }
        let face = try SceneTriangulation.triangulate(rings)
        var vertices = face.vertices.map { SIMD3($0.x,$0.y,low) } + face.vertices.map { SIMD3($0.x,$0.y,high) }
        let count = UInt32(face.vertices.count)
        var indices:[UInt32] = []
        for i in stride(from:0,to:face.indices.count,by:3) {
            let a = face.indices[i],b = face.indices[i+1],c = face.indices[i+2]
            let positive = SceneTriangulation.cross(face.vertices[Int(a)],face.vertices[Int(b)],face.vertices[Int(c)]) > 0
            indices += positive ? [a,c,b,a+count,b+count,c+count] : [a,b,c,a+count,c+count,b+count]
        }
        for (r,original) in rings.enumerated() {
            var ring = original
            if ring.first == ring.last { ring.removeLast() }
            if (SceneTriangulation.area(ring) > 0) != (r == 0) { ring.reverse() }
            for i in ring.indices {
                let a = ring[i], b = ring[(i+1)%ring.count], base = UInt32(vertices.count)
                vertices += [SIMD3(a.x,a.y,low),SIMD3(b.x,b.y,low),SIMD3(b.x,b.y,high),SIMD3(a.x,a.y,high)]
                indices += [base,base+1,base+2,base,base+2,base+3]
            }
        }
        return .init(vertices:vertices,indices:indices,color:color,name:name,bodySlot:bodySlot)
    }
}
private func simdLength(_ v:SIMD3<Double>) -> Double { sqrt(v.x*v.x+v.y*v.y+v.z*v.z) }

public struct PCB3DViewState: Codable, Equatable, Sendable {
    public var yaw: Double = -0.7
    public var elevation: Double = 0.65
    public var distance: Double = 100
    public var targetX: Double = 0
    public var targetY: Double = 0
    public var targetZ: Double = 0
    /// Parallel projection: the shorter view side spans what perspective shows at the target plane (`2 * distance * tan(pi/8)`
    /// millimetres) at every depth, so toggling keeps the board size and `distance` still zooms. Absent in older JSON: false.
    public var orthographic = false
    public init() {}
    private enum CodingKeys: String, CodingKey { case yaw,elevation,distance,targetX,targetY,targetZ,orthographic }
    public init(from decoder:any Decoder) throws {
        let c = try decoder.container(keyedBy:CodingKeys.self)
        yaw = try c.decode(Double.self,forKey:.yaw); elevation = try c.decode(Double.self,forKey:.elevation); distance = try c.decode(Double.self,forKey:.distance)
        targetX = try c.decode(Double.self,forKey:.targetX); targetY = try c.decode(Double.self,forKey:.targetY); targetZ = try c.decode(Double.self,forKey:.targetZ)
        orthographic = try c.decodeIfPresent(Bool.self,forKey:.orthographic) ?? false
    }
    /// Screen right, screen up and view direction, from yaw so a straight top or bottom view (elevation +-pi/2) is defined; both
    /// renderers and pointer zoom use it.
    public var basis: (right: SIMD3<Double>, up: SIMD3<Double>, forward: SIMD3<Double>) {
        (.init(-sin(yaw),cos(yaw),0),.init(-sin(elevation)*cos(yaw),-sin(elevation)*sin(yaw),cos(elevation)),
         .init(-cos(elevation)*cos(yaw),-cos(elevation)*sin(yaw),-sin(elevation)))
    }
    /// Orthographic Top View (or bottom): straight down (up) at the board, oriented as 2D (top: +X right, +Y up; bottom: mirrored
    /// in X as Flip Board); distance and target kept. Orbiting tilts away from it (the orbit clamp), staying orthographic.
    public mutating func topView(bottom:Bool) { orthographic = true; elevation = bottom ? -.pi/2 : .pi/2; yaw = bottom ? .pi/2 : -.pi/2 }
    /// The Orthographic Top View command: on, the preset of the side shown; off, perspective at the default angles of that side.
    public mutating func setOrthographic(_ on:Bool) {
        let bottom = showsBottom
        if on { topView(bottom:bottom); return }
        let angles = bottom ? Self().flipped : Self()
        orthographic = false; yaw = angles.yaw; elevation = angles.elevation
    }
    public mutating func reset(radius:Double) { self = Self(); distance = max(1,radius*3) }
    public mutating func orbit(dx:Double,dy:Double) {
        guard dx.isFinite,dy.isFinite else { return }
        yaw = (yaw+dx).truncatingRemainder(dividingBy:2 * .pi)
        elevation = min(.pi/2-0.01,max(-.pi/2+0.01,elevation+dy))
    }
    public mutating func zoom(factor:Double) { guard factor.isFinite,factor > 0 else { return }; distance = min(1_000_000,max(0.01,distance/factor)) }
    /// Zooms keeping the point of the target's plane (the board) under view point x, y (top-left origin) of a width by height view
    /// where it is: the pointer or pinch centre (editor-ux I6). Eye and target scale about that point; the projection is the
    /// renderers' (45 degrees across the shorter side). A pointer above the horizon zooms about the centre.
    public mutating func zoom(factor:Double,x:Double,y:Double,width:Double,height:Double) {
        let target = SIMD3(targetX,targetY,targetZ),before = distance,anchor = boardPoint(x:x,y:y,width:width,height:height)
        zoom(factor:factor)
        guard let anchor else { return }
        let moved = anchor+(target-anchor)*(distance/before)
        guard moved.x.isFinite,moved.y.isFinite else { return }
        targetX = moved.x; targetY = moved.y
    }
    /// The point of the target's plane under view point x, y (top-left origin) of a width by height view; nil when none
    /// (above the horizon, or not finite).
    private func boardPoint(x:Double,y:Double,width:Double,height:Double) -> SIMD3<Double>? {
        let k = tan(Double.pi/8)/min(width,height),(s,u,f) = basis
        let offset = s*((2*x-width)*k)+u*((height-2*y)*k)
        // Orthographic rays are parallel: they start offset in the view plane instead of fanning out from the eye.
        let eye = orthographic ? position+offset*distance : position,ray = orthographic ? f : f+offset,t = (targetZ-eye.z)/ray.z
        // A parallel ray offset in the view plane may meet the board plane behind the eye point; only a perspective ray must not.
        guard t.isFinite,orthographic || t > 0 else { return nil }
        let point = eye+ray*t
        return point.x.isFinite && point.y.isFinite ? point : nil
    }
    /// One step of a pinch: zooms by `factor` about the previous centre `from`, then moves the board point under it to the new
    /// centre `to` (view points, top-left origin), so the board follows the fingers. Anything not finite changes nothing.
    public mutating func pinch(factor:Double,from:(x:Double,y:Double),to:(x:Double,y:Double),width:Double,height:Double) {
        guard factor.isFinite,factor > 0,from.x.isFinite,from.y.isFinite,to.x.isFinite,to.y.isFinite,width > 0,height > 0 else { return }
        zoom(factor:factor,x:from.x,y:from.y,width:width,height:height)
        guard let a = boardPoint(x:from.x,y:from.y,width:width,height:height),let b = boardPoint(x:to.x,y:to.y,width:width,height:height) else { return }
        let x = targetX+a.x-b.x,y = targetY+a.y-b.y
        guard x.isFinite,y.isFinite else { return }
        targetX = x; targetY = y
    }
    public mutating func pan(dx:Double,dy:Double) {
        let x = targetX+dx,y = targetY+dy
        guard dx.isFinite,dy.isFinite,x.isFinite,y.isFinite else { return }
        targetX = x; targetY = y
    }
    /// The other side of the board (Flip Board): a half turn about the board's Y axis through the target, so X and the eye's
    /// height change sign as in the 2D flip; distance and target kept. A straight orthographic top or bottom view gives the other
    /// side's `topView` (mirrored in X, as 2D).
    public var flipped: Self {
        if orthographic, abs(elevation) == .pi/2 { var v = self; v.topView(bottom:!showsBottom); return v }
        var v = self; v.yaw = (.pi-yaw).truncatingRemainder(dividingBy:2 * .pi); v.elevation = -elevation; return v
    }
    /// The camera is below the board (its bottom side shows).
    public var showsBottom: Bool { elevation < 0 }
    /// The `topView` presets: orthographic, looking straight down or up (what the vector export accepts).
    public var isStraightOrthographic: Bool { orthographic && abs(elevation) == .pi/2 }
    public var position: SIMD3<Double> { .init(targetX+distance*cos(elevation)*cos(yaw),targetY+distance*cos(elevation)*sin(yaw),targetZ+distance*sin(elevation)) }
}
