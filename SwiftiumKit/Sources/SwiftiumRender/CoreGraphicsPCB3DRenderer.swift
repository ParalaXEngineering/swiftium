import CoreGraphics
import Foundation
import simd
import SwiftiumDerived
import SwiftiumModel

/// CPU depth-buffer projection for checking the same 3D geometry without a GPU, assembled (no explode), every surface opaque.
/// This is a geometry diagnostic, not a Metal screenshot or a fidelity benchmark.
public enum CoreGraphicsPCB3DRenderer {
    /// `hiddenBodies`: component bodies (`Board.bodies` slots) left out, as `PCB3DFrame.hiddenBodies`.
    public static func image(scene:PCB3DScene,view:PCB3DViewState,width:Int,height:Int,hiddenLayers:Set<PcbLayer> = [],hiddenBodies:Set<UInt32> = []) throws -> CGImage {
        try validate(view,width,height)
        guard let space = CGColorSpace(name:CGColorSpace.sRGB),
              let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,
                                      space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw PCBRenderError("Cannot allocate 3D projection context.") }
        guard let storage = context.data else { throw PCBRenderError("Cannot allocate 3D projection pixels.") }
        let pixels = storage.bindMemory(to:UInt8.self,capacity:width*height*4)
        // Larger is nearer: 1/z in perspective (always positive), -z orthographic (any sign, linear in screen space).
        var depth = [Float](repeating:-.infinity,count:width*height)
        for i in 0..<width*height { pixels[i*4] = 18; pixels[i*4+1] = 18; pixels[i*4+2] = 18; pixels[i*4+3] = 255 }
        try project(scene:scene,view:view,width:width,height:height,hiddenLayers:hiddenLayers,hiddenBodies:hiddenBodies) { _,p,q,r,area,color,light in
            let x0 = Int(max(0,min(Double(width),floor(min(p.x,q.x,r.x)))))
            let x1 = Int(max(0,min(Double(width),ceil(max(p.x,q.x,r.x)))))
            let y0 = Int(max(0,min(Double(height),floor(min(p.y,q.y,r.y)))))
            let y1 = Int(max(0,min(Double(height),ceil(max(p.y,q.y,r.y)))))
            func channel(_ value:Float) -> UInt8 { UInt8(max(0,min(255,Double(value)*light*255))) }
            let red = channel(color.red),green = channel(color.green),blue = channel(color.blue)
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let sample = SIMD3(Double(x)+0.5,Double(y)+0.5,0)
                    let wa = cross(q,r,sample)/area,wb = cross(r,p,sample)/area,wc = 1-wa-wb
                    guard wa >= -1e-12,wb >= -1e-12,wc >= -1e-12 else { continue }
                    let reciprocal = Float(wa*p.z+wb*q.z+wc*r.z),offset = y*width+x
                    if reciprocal > depth[offset] {
                        depth[offset] = reciprocal
                        pixels[offset*4] = red; pixels[offset*4+1] = green; pixels[offset*4+2] = blue
                    }
                }
            }
        }
        guard let image = context.makeImage() else { throw PCBRenderError("Cannot create 3D projection image.") }
        return image
    }
    private static func validate(_ view:PCB3DViewState,_ width:Int,_ height:Int) throws {
        guard (32...4096).contains(width),(32...4096).contains(height),
              [view.yaw,view.elevation,view.distance,view.targetX,view.targetY,view.targetZ].allSatisfy(\.isFinite),view.distance > 0 else { throw PCBRenderError("Invalid 3D projection dimensions or camera.") }
    }
    /// Each drawn triangle of the projection in mesh order, with its body item (an index into `meshes`, then `models`; negative for
    /// stack rows and barrels): screen points (x right, y down) with the depth key in z (larger is
    /// nearer: 1/z in perspective, -z orthographic), its signed screen area, colour and flat light factor.
    private static func project(scene:PCB3DScene,view:PCB3DViewState,width:Int,height:Int,hiddenLayers:Set<PcbLayer>,hiddenBodies:Set<UInt32>,
                                _ draw:(Int,SIMD3<Double>,SIMD3<Double>,SIMD3<Double>,Double,SceneColor,Double) throws -> Void) throws {
        let (right,up,forward) = view.basis,ortho = view.orthographic
        let focal = Double(min(width,height))/2/tan(Double.pi/8),orthoScale = focal/view.distance
        // Project one row or shared model at a time; do not retain expanded copies of all placements.
        // Barrels are hidden with all copper and plane rows, as the Metal renderer does.
        let copperHidden = !scene.stack.contains { ($0.kind == .copper || $0.kind == .plane) && !hiddenLayers.contains($0.layer) }
        let rows = scene.stack.filter { !hiddenLayers.contains($0.layer) }.map { ($0.mesh,$0.color) } + (copperHidden ? [] : [(scene.barrels,PCBMaterialColor.copper)])
        for item in 0..<(rows.count+scene.meshes.count+scene.models.count) {
            let mesh: PCB3DMesh
            let materials: [PCB3DModelMaterial]
            if item < rows.count {
                let (row,color) = rows[item]
                mesh = PCB3DMesh(vertices:row.vertices.map { SIMD3(Double($0.x),Double($0.y),Double($0.z)) },indices:row.indices,color:color,name:"Stack row")
                materials = []
            } else if item < rows.count+scene.meshes.count { mesh = scene.meshes[item-rows.count]; materials = []; if mesh.bodySlot.map(hiddenBodies.contains) == true { continue } }
            else {
                let instance = scene.models[item-rows.count-scene.meshes.count]
                if instance.bodySlot.map(hiddenBodies.contains) == true { continue }
                materials = instance.geometry.materials.map { .init(indices:$0.indices,color:instance.surfaceColor($0.color)) }
                mesh = PCB3DMesh(vertices:instance.geometry.vertices.map(instance.position),indices:instance.geometry.indices,
                                 color:instance.color,name:instance.name)
            }
            guard mesh.indices.count % 3 == 0, mesh.indices.allSatisfy({ Int($0)<mesh.vertices.count }),mesh.vertices.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { throw PCBRenderError("Invalid 3D mesh.") }
            try validateModelMaterials(materials,indexCount:mesh.indices.count)
            var materialIndex = 0
            for i in stride(from:0,to:mesh.indices.count,by:3) {
                while materialIndex < materials.count && i >= materials[materialIndex].indices.upperBound { materialIndex += 1 }
                let color = materialIndex < materials.count ? materials[materialIndex].color ?? mesh.color : mesh.color
                let a = mesh.vertices[Int(mesh.indices[i])],b = mesh.vertices[Int(mesh.indices[i+1])],c = mesh.vertices[Int(mesh.indices[i+2])]
                let u = b-a,v = c-a,n = SIMD3(u.y*v.z-u.z*v.y,u.z*v.x-u.x*v.z,u.x*v.y-u.y*v.x)
                guard dot(n,n) > 0 else { continue }
                var points:[SIMD3<Double>] = []
                for p in [a,b,c] {
                    let relative = p-view.position,z = dot(relative,forward)
                    // shortcut: triangles crossing the near plane are omitted; add clipping if close-up diagnostics need them.
                    guard z.isFinite,ortho || z > 0.001 else { continue }
                    let scale = ortho ? orthoScale : focal/z
                    let x = Double(width)/2+dot(relative,right)*scale,y = Double(height)/2-dot(relative,up)*scale
                    guard x.isFinite,y.isFinite else { throw PCBRenderError("3D projection overflow.") }
                    points.append(.init(x,y,ortho ? -z : 1/z))
                }
                guard points.count == 3 else { continue }
                let p = points[0],q = points[1],r = points[2]
                let area = cross(p,q,r)
                guard area.isFinite,area != 0 else { continue }
                let length = sqrt(dot(n,n)), light = 0.45+0.55*abs(dot(n/length,SIMD3(0.3,-0.4,0.8660254)))
                try draw(item-rows.count,p,q,r,area,color,light)
            }
        }
    }
    public static func png(scene:PCB3DScene,view:PCB3DViewState,width:Int=1024,height:Int=768,hiddenLayers:Set<PcbLayer> = [],hiddenBodies:Set<UInt32> = []) throws -> Data {
        try pngData(image(scene:scene,view:view,width:width,height:height,hiddenLayers:hiddenLayers,hiddenBodies:hiddenBodies))
    }
    /// The straight orthographic top or bottom view (`view.isStraightOrthographic` required; no explode) as a `width` x `height`
    /// point vector page of `scene`, built from `board` and `parameters`. The board is the 2D realistic composition
    /// (`CoreGraphicsPCBRenderer.vector`'s steps of `PCB3DScene.flatScene` over `boardRings`, drill holes shown, `hiddenLayers`
    /// hidden, the near mask tint with its row) where and as large as the camera shows it; the stack rows are not used. Only component
    /// bodies are triangles, projected, coloured and lit as in `image`: back faces culled, faces clipped to the part in front of the board mid-plane
    /// (the opaque substrate hides the rest; a body seen through a cutout or past the board edge is left out too), and each body's faces
    /// of one lit colour and plane (1 um) merged into one nonzero path. Painter's order: the board, then all groups far to near by
    /// mean centroid depth (exact for faces parallel to the screen); a camera yaw off the preset turns the 2D board to match. Dielectric
    /// rows hidden throw. Opaque groups also stroke
    /// 0.25 pt in their colour to hide anti-aliasing seams; translucent ones keep their alpha, once per group. Off-page triangles are
    /// left out; more than `vectorTriangleLimit` kept body triangles throws.
    public static func vector(_ format:PCBVectorFormat,scene:PCB3DScene,board:Board,parameters:PCB3DParameters,view:PCB3DViewState,width:Int,height:Int,
                              hiddenLayers:Set<PcbLayer> = [],hiddenBodies:Set<UInt32> = []) throws -> Data {
        try vector(format,scene:scene,board:board,parameters:parameters,view:view,width:width,height:height,hiddenLayers:hiddenLayers,hiddenBodies:hiddenBodies,limit:vectorTriangleLimit)
    }
    static func vector(_ format:PCBVectorFormat,scene:PCB3DScene,board:Board,parameters:PCB3DParameters,view:PCB3DViewState,width:Int,height:Int,
                       hiddenLayers:Set<PcbLayer>,hiddenBodies:Set<UInt32>,limit:Int) throws -> Data {
        guard view.isStraightOrthographic else { throw PCBRenderError("Vector 3D export needs a straight orthographic top or bottom view without tilting (--ortho top|bottom).") }
        try validate(view,width,height)
        // The 2D steps are the 3D rows' composition; hiding a dielectric row cannot reveal what the 3D view shows through it.
        guard !scene.stack.contains(where:{ ($0.kind == .dielectric || $0.kind == .prepreg) && hiddenLayers.contains($0.layer) }) else {
            throw PCBRenderError("Vector 3D export composes the board as the 2D realistic view; show the dielectric rows, or export a PNG.")
        }
        let w = Double(width),h = Double(height),position = view.position,mm = 0.00000254
        // The 2D page where `project` puts the board: focal/distance points per millimetre about the camera, the bottom mirrored in X.
        let flat = PCBViewState(center:.init(x:scene.originTicks.x+position.x/mm,y:scene.originTicks.y+position.y/mm),
                                ticksPerPixel:view.distance/(min(w,h)/2/tan(Double.pi/8))/mm,flipped:view.showsBottom,hiddenLayers:hiddenLayers)
        let flatScene = PCB3DScene.flatScene(board:board,parameters:parameters)
        // Without a valid outline the board is the rectangle of the artwork's bounds, as `PCB3DScene.bare` does.
        let b = flatScene.bounds.isEmpty ? SceneBounds(minX:0,minY:0,maxX:1_000_000,maxY:1_000_000) : flatScene.bounds
        var style = PCBRenderStyle(palette:.realistic)
        style.board = PCB3DScene.boardRings(parameters) ?? [[.init(x:b.minX,y:b.minY),.init(x:b.maxX,y:b.minY),.init(x:b.maxX,y:b.maxY),.init(x:b.minX,y:b.maxY)]]
        let (flatPCB,painted) = CoreGraphicsPCBRenderer.paintSteps(scene:flatScene,view:flat,style:style)
        let maskHidden = hiddenLayers.contains(PcbLayer(view.showsBottom ? 0x0103_000B : 0x0103_000A))
        let steps = painted.filter { if maskHidden, case .board(PCBPalette.maskTint) = $0 { false } else { true } }
        var bodies = scene; bodies.stack = []; bodies.barrels = .init()
        // The camera's turn about the view axis from the preset the 2D page is placed for (clockwise on screen when positive; the
        // bottom view is mirrored, so its yaw turns the board the other way).
        let spin = remainder(view.yaw-(view.showsBottom ? .pi/2 : -.pi/2),2 * .pi)*(view.showsBottom ? -1 : 1)
        // Depth key of the board mid-plane; a mirroring placement turns its faces' winding.
        let middle = -dot(SIMD3(0,0,scene.thicknessMillimetres/2)-position,view.basis.forward)
        let mirrored = scene.models.map { simd_determinant($0.transform) < 0 }
        struct Key: Hashable { var item:Int; var color:SIMD4<Float>; var plane:SIMD4<Int64> }
        var index:[Key:Int] = [:],keys:[Key] = [],members:[[Triangle]] = [],depth:[[Double]] = [],kept = 0
        try project(scene:bodies,view:view,width:width,height:height,hiddenLayers:hiddenLayers,hiddenBodies:hiddenBodies) { item,p,q,r,area,color,light in
            guard max(p.x,q.x,r.x) >= 0,min(p.x,q.x,r.x) <= w,max(p.y,q.y,r.y) >= 0,min(p.y,q.y,r.y) <= h,max(p.z,q.z,r.z) >= middle else { return }
            // Front faces turn clockwise on the y-down screen.
            guard (area < 0) != (item >= scene.meshes.count && mirrored[item-scene.meshes.count]) else { return }
            // The plane in screen points and depth key; faces edge-on to the camera (side walls, up to rounding) are invisible.
            let u = q-p,v = r-p,n = SIMD3(u.y*v.z-u.z*v.y,u.z*v.x-u.x*v.z,u.x*v.y-u.y*v.x),unit = n/sqrt(dot(n,n))
            guard abs(unit.z) > 1e-9 else { return }
            // Only the part in front of the mid-plane (depth is linear on the page): clip the polygon, fan it into triangles.
            var poly:[SIMD3<Double>] = []
            for (a,b) in [(p,q),(q,r),(r,p)] {
                if a.z >= middle { poly.append(a) }
                if (a.z >= middle) != (b.z >= middle) { poly.append(a+(b-a)*((middle-a.z)/(b.z-a.z))) }
            }
            guard poly.count >= 3 else { return }
            kept += poly.count-2
            guard kept <= limit else {
                throw PCBRenderError("Too many body triangles for vector export (over \(limit) facing the camera); hide bodies or export a PNG.")
            }
            // 8-bit colours (the SVG's), so coplanar faces of one colour share a key.
            func lit(_ v:Float) -> Float { Float((max(0,min(1,Double(v)*light))*255).rounded()/255) }
            let plane = SIMD4(unit.x*1e5,unit.y*1e5,unit.z*1e5,dot(unit,p)*1e3).clamped(lowerBound:.init(repeating:-1e15),upperBound:.init(repeating:1e15))
            let key = Key(item:item,color:SIMD4(lit(color.red),lit(color.green),lit(color.blue),color.alpha),plane:SIMD4<Int64>(plane,rounding:.toNearestOrEven))
            let g: Int
            if let found = index[key] { g = found } else { g = keys.count; index[key] = g; keys.append(key); members.append([]); depth.append([]) }
            // Points on a 0.001 pt grid (the SVG's precision), so shared edges match exactly.
            func grid(_ v:SIMD3<Double>) -> SIMD2<Int64> { SIMD2(Int64(max(-1e12,min(1e12,v.x*1000)).rounded()),Int64(max(-1e12,min(1e12,v.y*1000)).rounded())) }
            for i in 1..<poly.count-1 { members[g].append((grid(poly[0]),grid(poly[i]),grid(poly[i+1]))); depth[g].append((poly[0].z+poly[i].z+poly[i+1].z)/3) }
        }
        // Each group's connected pieces (a sloped plane can hold far-apart faces), all far to near by mean centroid depth (ties: body, then first appearance).
        var parts:[(color:SIMD4<Float>,item:Int,triangles:[Triangle],depth:Double)] = []
        for g in keys.indices {
            let all = members[g].indices.map { (members[g][$0],depth[g][$0]) }
            // A translucent group stays one path (overlaps must not darken).
            for piece in keys[g].color.w < 1 ? [all] : components(all) {
                parts.append((keys[g].color,keys[g].item,piece.map(\.0),piece.reduce(0) { $0+$1.1 }/Double(piece.count)))
            }
        }
        let order = parts.indices.sorted { (parts[$0].depth,parts[$0].item,$0) < (parts[$1].depth,parts[$1].item,$1) }
        WorkCount.record(.vectorTriangles,board.document,count:kept); WorkCount.record(.vectorPaths,board.document,count:order.count)
        let background = SIMD4<Float>(18/255,18/255,18/255,1)
        if format == .svg {
            var svg = SVGWriter(width:w,height:h,background:background)
            if spin != 0 { svg.append("<g transform=\"rotate(\(SVGWriter.number(spin*180/Double.pi)) \(SVGWriter.number(w/2)) \(SVGWriter.number(h/2)))\">\n") }
            try CoreGraphicsPCBRenderer.svgSteps(steps,scene:flatPCB,board:style.board ?? [],view:flat,width:w,height:h,into:&svg)
            if spin != 0 { svg.append("</g>\n") }
            svg.append("<g stroke-width=\"0.25\" stroke-linejoin=\"round\">\n")
            for g in order {
                let c = parts[g].color,hex = SVGWriter.color(c)
                let d = outline(parts[g].triangles).map { loop in loop.enumerated().map { ($0.offset == 0 ? "M" : "L")+SVGWriter.number(Double($0.element.x)/1000)+" "+SVGWriter.number(Double($0.element.y)/1000) }.joined()+"Z" }.joined()
                svg.append("<path fill=\"\(hex)\"" + (c.w < 1 ? SVGWriter.opacity("fill-opacity",c.w) : " stroke=\"\(hex)\"") + " d=\"\(d)\"/>\n")
            }
            svg.append("</g>\n")
            return svg.data
        }
        return try CoreGraphicsPCBRenderer.pdfDocument(width:w,height:h,background:background) { context in
            // PDF space is y up: a clockwise turn is negative.
            context.saveGState(); context.translateBy(x:w/2,y:h/2); context.rotate(by:-spin); context.translateBy(x:-w/2,y:-h/2)
            try CoreGraphicsPCBRenderer.pdfSteps(steps,scene:flatPCB,board:style.board ?? [],view:flat,width:w,height:h,on:context)
            context.restoreGState()
            // PDF space is y up.
            context.translateBy(x:0,y:h); context.scaleBy(x:1,y:-1)
            context.setLineWidth(0.25); context.setLineJoin(.round)
            for g in order {
                let c = parts[g].color,cg = CGColor(srgbRed:CGFloat(c.x),green:CGFloat(c.y),blue:CGFloat(c.z),alpha:CGFloat(c.w))
                for loop in outline(parts[g].triangles) { context.addLines(between:loop.map { CGPoint(x:Double($0.x)/1000,y:Double($0.y)/1000) }); context.closePath() }
                context.setFillColor(cg)
                if c.w < 1 { context.fillPath() } else { context.setStrokeColor(cg); context.drawPath(using:.fillStroke) }
            }
        }
    }
    /// Body triangles `vector` keeps at most (on the page, facing the camera, in front of the board; about 200 MB of SVG if none
    /// merged); past it, the export refuses instead of writing a huge file.
    public static let vectorTriangleLimit = 2_000_000
    typealias Triangle = (SIMD2<Int64>,SIMD2<Int64>,SIMD2<Int64>)
    /// `triangles` split into pieces whose triangles share a grid vertex (union-find), in first-appearance order.
    static func components(_ triangles:[(Triangle,Double)]) -> [[(Triangle,Double)]] {
        var parent = Array(triangles.indices),first:[SIMD2<Int64>:Int] = [:]
        func root(_ i:Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
        for (i,t) in triangles.enumerated() {
            for v in [t.0.0,t.0.1,t.0.2] { if let j = first[v] { parent[root(i)] = root(j) } else { first[v] = i } }
        }
        var slot:[Int:Int] = [:],pieces:[[(Triangle,Double)]] = []
        for (i,t) in triangles.enumerated() {
            let r = root(i)
            if let k = slot[r] { pieces[k].append(t) } else { slot[r] = pieces.count; pieces.append([t]) }
        }
        return pieces
    }
    /// The union of same-oriented triangles as closed loops for a nonzero fill: shared edges (one each way) cancel and the rest
    /// chain into loops; the winding numbers, so the filled area, stay those of the triangles. If chaining does not close, the
    /// triangles themselves.
    static func outline(_ triangles:[Triangle]) -> [[SIMD2<Int64>]] {
        var count:[SIMD4<Int64>:Int] = [:],edges:[SIMD4<Int64>] = []
        for t in triangles {
            for (a,b) in [(t.0,t.1),(t.1,t.2),(t.2,t.0)] where a != b {
                if let n = count[SIMD4(b.x,b.y,a.x,a.y)],n > 0 { count[SIMD4(b.x,b.y,a.x,a.y)] = n-1 }
                else { let e = SIMD4(a.x,a.y,b.x,b.y); count[e,default:0] += 1; edges.append(e) }
            }
        }
        // First-appearance order keeps the output deterministic.
        var next:[SIMD2<Int64>:[SIMD2<Int64>]] = [:],starts:[SIMD2<Int64>] = []
        for e in edges where count[e]! > 0 { count[e]! -= 1; next[SIMD2(e.x,e.y),default:[]].append(SIMD2(e.z,e.w)); starts.append(SIMD2(e.x,e.y)) }
        var loops:[[SIMD2<Int64>]] = []
        for start in starts {
            while next[start]?.isEmpty == false {
                var loop = [start],at = start
                while true {
                    guard let to = next[at]?.popLast() else { return triangles.map { [$0.0,$0.1,$0.2] } }
                    if to == start { break }
                    loop.append(to); at = to
                }
                loops.append(loop)
            }
        }
        return loops
    }
    private static func dot(_ a:SIMD3<Double>,_ b:SIMD3<Double>) -> Double { a.x*b.x+a.y*b.y+a.z*b.z }
    private static func cross(_ a:SIMD3<Double>,_ b:SIMD3<Double>,_ c:SIMD3<Double>) -> Double { (b.x-a.x)*(c.y-a.y)-(b.y-a.y)*(c.x-a.x) }
}
