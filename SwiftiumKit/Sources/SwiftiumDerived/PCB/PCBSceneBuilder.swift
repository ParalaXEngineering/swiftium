import Foundation
import CoreText
import Synchronization
import SwiftiumModel

/// Saved copper plus supported rule-resolved mask openings; no invented repours.
enum PCBSceneBuilder {
    /// the arc ends at its vertex. Saved plain contours remain preferred.
    static func approximateShapeOutline(_ input: [ShapeVertex]) throws -> [ScenePoint] {
        guard let first = input.first else { throw SceneTriangulationError.invalidContour }
        var vertices = input
        if vertices.last?.x != first.x || vertices.last?.y != first.y { vertices.append(first) }
        var points = [ScenePoint(x:Double(first.x),y:Double(first.y))]
        for vertex in vertices.dropFirst() {
            let end = ScenePoint(x:Double(vertex.x),y:Double(vertex.y))
            if vertex.isArc {
                guard vertex.radius > 0,vertex.startAngle.isFinite,vertex.endAngle.isFinite else { throw SceneTriangulationError.invalidContour }
                let radius = Double(vertex.radius), start = vertex.startAngle * .pi/180
                var sweep = (vertex.endAngle-vertex.startAngle).truncatingRemainder(dividingBy:360)
                if sweep <= 0 { sweep += 360 }
                sweep *= .pi/180
                func point(_ angle:Double) -> ScenePoint { .init(x:Double(vertex.centerX)+radius*cos(angle),y:Double(vertex.centerY)+radius*sin(angle)) }
                func distance(_ a:ScenePoint,_ b:ScenePoint) -> Double { hypot(a.x-b.x,a.y-b.y) }
                let tolerance = 2.0
                guard distance(points.last!,point(start)) <= tolerance,distance(end,point(start+sweep)) <= tolerance else { throw SceneTriangulationError.invalidContour }
                // shortcut: fixed submicrometre tessellation; use viewport LOD if this becomes a memory bottleneck.
                let step = min(.pi/8,2*acos(max(-1,1-100/radius)))
                let segments = ceil(sweep/step)
                guard segments.isFinite,segments <= 4096 else { throw SceneTriangulationError.invalidContour }
                for i in 1..<max(1,Int(segments)) { points.append(point(start+sweep*Double(i)/segments)) }
            }
            points.append(end)
        }
        return points
    }
    /// `only`: emit just these slots of these kinds, nothing else and no board-wide issue (`patch`); objects, their mask
    /// openings and their issues are exactly the full build's.
    /// `triangulates` false (a scene built for the DRC alone, which reads contours, never meshes): a polygon that
    /// `coverageFallback` admits gets an empty mesh instead of earcut's (the full build keeps it too, meshed or as fallback);
    /// others take the full path, so objects, contours and issues are the full build's.
    static func build(_ board: Board, text: PCBTextContext, includeUnconnectedMidLayerPads: Bool = true, artwork: Bool = false, negativePlaneArtwork: Bool = false, stopsWhenCancelled: Bool = false, triangulates: Bool = true, parallelPours: Bool = true, parallelParts: Bool = true, only: [PrimitiveKind: [Int]]? = nil) -> PCBScene {
        if only == nil { WorkCount.record(.scene, board.document) }
        @Sendable func slots(_ kind: PrimitiveKind, _ count: Int) -> [Int] { only.map { $0[kind] ?? [] } ?? Array(0..<count) }
        let top = PcbLayer(0x01000001), bottom = PcbLayer(0x0100FFFF)
        let copper = board.copperLayers
        @Sendable func point(_ x:Int64,_ y:Int64) -> ScenePoint { .init(x:Double(x),y:Double(y)) }
        let zeroWidth = "Zero-width line not drawn (a reference Gerber plots a zero-size aperture on Top Paste; other layers unverified)"
        let kind2 = "Region kind 2 not drawn (no image in a reference solder mask Gerber; other layers unverified)"
        let stop = SceneBuildStop(), reads = TextReads()
        /// One part of the primitives with its own state, in emission order: 0 the tracks in `range`, then the arcs in `arcs` and
        /// (`fills`) the fills; 1 pads and vias; 2 regions; 4 shape regions and dimensions; 3 the texts in `range` (`build` adds the
        /// text summary issues after every part). The parts are built concurrently and concatenated in
        /// that order, which is the order one pass emits them in (objects, issues), so the scene is the same.
        /// Nil when cancelled. `board` is a parameter: a captured one is copied whole on each access in Debug.
        @Sendable func emit(_ part: Int, _ board: Board, range: Range<Int> = 0..<Int.max, arcs: Range<Int> = 0..<Int.max, fills: Bool = true) -> SceneBuildPart? {
        // No local function or closure here captures `board`: Debug copies the whole board on each call of one (most of a
        // track's cost); they capture these parts of it.
        let polygons = board.polygons, padStacks = board.padStacks, contourPool = board.contours
        func net(_ h:PrimitiveHeader) -> NetID? {
            guard h.flags & 0x0200 == 0 else { return nil }
            if let net = h.net { return net }
            guard let polygon = h.polygon else { return nil }
            return polygons[polygon]?.net
        }
        // The task's thread passes its cancellation on to the helpers' parts while it builds parts of its own.
        func cancelled() -> Bool {
            guard stopsWhenCancelled else { return false }
            if Task.isCancelled { stop.flag.store(true, ordering: .relaxed) }
            return stop.flag.load(ordering: .relaxed)
        }
        var objects: [PCBSceneObject] = [], issues: [SceneIssue] = [], drillOnly: [PCBSceneObject] = []
        var bounds = SceneBounds.empty
        var textKnockouts: [PrimitiveRef: PCBTextKnockout] = [:]
        var strokeLines: [PrimitiveRef: [SceneText]] = [:]
        // Identical saved pours across layers share immutable geometry, never object identities.
        var triangulations: [[[ScenePoint]]: (contours:[[ScenePoint]], mesh:SceneMesh)] = [:]
        var cachedPoints = 0
        func add(_ kind:PrimitiveKind,_ s:Int,_ h:PrimitiveHeader,_ geometry:SceneGeometry,_ holes:[SceneHole] = [],layer:PcbLayer? = nil) {
            // Artwork (Gerber, `render --artwork`) never plots keep-outs (flags 0x0200) or shelved pours; the viewer shows them.
            if artwork, h.flags & 0x0200 != 0 || h.polygon.flatMap({ polygons[$0]?.shelved }) == true { return }
            // A track (most of a large board's objects) without the generic path's corner array and closure: its four
            // `boundsCorners`, checked and included in that order, then appended as below.
            if case let .track(a, b, w) = geometry, holes.isEmpty {
                let r = w/2
                func inRange(_ v: Double) -> Bool { v.isFinite && abs(v) <= 0x1p50 }
                guard inRange(a.x-r), inRange(a.y-r), inRange(a.x+r), inRange(a.y+r), inRange(b.x-r), inRange(b.y-r), inRange(b.x+r), inRange(b.y+r) else {
                    issues.append(.init(message:"Geometry outside finite supported coordinate range (+/-2^50 ticks)",object:.init(kind,UInt32(s))))
                    return
                }
                bounds.include(.init(x:a.x-r,y:a.y-r)); bounds.include(.init(x:a.x+r,y:a.y+r))
                bounds.include(.init(x:b.x-r,y:b.y-r)); bounds.include(.init(x:b.x+r,y:b.y+r))
                objects.append(.init(identity:.init(kind,UInt32(s)),layer:layer ?? h.layer,net:net(h),geometry:geometry,holes:[]))
                if kind == .vias || (kind == .pads && h.layer.rawValue == 0x0103000F) { objects[objects.count-1].multiLayer = true }
                return
            }
            var geometry = geometry
            var holes = holes
            func badAngle() { issues.append(.init(message:"Unsupported display angle outside finite +/-360000 degrees",object:.init(kind,UInt32(s)))) }
            switch geometry {
            case let .arc(center,radius,start,end,width):
                guard let angles = SceneAngle.arc(start:start,end:end) else { badAngle(); return }
                geometry = .arc(center:center,radius:radius,startAngle:angles.start,endAngle:angles.end,width:width)
            case let .pad(center,size,angle,shape,radius):
                guard let angle = SceneAngle.rotation(angle) else { badAngle(); return }
                geometry = .pad(center:center,size:size,rotation:angle,shape:shape,cornerRadius:radius)
            case var .text(text):
                guard let angle = SceneAngle.rotation(text.rotation) else { badAngle(); return }
                text.rotation=angle
                if text.kind == 0, text.strokeFont != nil {
                    // Altium plots stroke text as centreline polylines drawn with a round pen of the stroke width (DF-84);
                    // a zero pen has no image, like a zero-width track.
                    guard text.strokeWidth > 0 else { issues.append(.init(message:zeroWidth,object:.init(kind,UInt32(s)))); return }
                    strokeLines[.init(kind,UInt32(s)),default:[]].append(text)
                    // Each pen segment exactly as `add(.track)` emits it (its four `boundsCorners`, checked and included), without
                    // that call's per-object generic work: stroke text makes most of a large board's objects.
                    let w = text.strokeWidth, r = w/2, on = layer ?? h.layer, id = net(h)
                    let multiLayer = kind == .vias || (kind == .pads && h.layer.rawValue == 0x0103000F)
                    func inRange(_ v: Double) -> Bool { v.isFinite && abs(v) <= 0x1p50 }
                    for line in text.strokePolylines() where !line.isEmpty {
                        for i in 0..<max(1,line.count-1) {
                            let a = line[i], b = line.count == 1 ? a : line[i+1]
                            guard inRange(a.x-r), inRange(a.y-r), inRange(a.x+r), inRange(a.y+r),
                                  inRange(b.x-r), inRange(b.y-r), inRange(b.x+r), inRange(b.y+r) else {
                                issues.append(.init(message:"Geometry outside finite supported coordinate range (+/-2^50 ticks)",object:.init(kind,UInt32(s))))
                                continue
                            }
                            bounds.include(.init(x:a.x-r,y:a.y-r)); bounds.include(.init(x:a.x+r,y:a.y+r))
                            bounds.include(.init(x:b.x-r,y:b.y-r)); bounds.include(.init(x:b.x+r,y:b.y+r))
                            objects.append(.init(identity:.init(kind,UInt32(s)),layer:on,net:id,geometry:.track(start:a,end:b,width:w),holes:[]))
                            if multiLayer { objects[objects.count-1].multiLayer = true }
                        }
                    }
                    return
                }
                geometry = .text(text)
            default: break
            }
            for i in holes.indices {
                guard let angle=SceneAngle.rotation(holes[i].rotation) else { badAngle(); return }
                holes[i].rotation=angle
            }
            let corners = geometry.boundsCorners
            guard corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) <= 0x1p50 && abs($0.y) <= 0x1p50 }) else {
                issues.append(.init(message:"Geometry outside finite supported coordinate range (+/-2^50 ticks)",object:.init(kind,UInt32(s))))
                return
            }
            for p in corners { bounds.include(p) }
            objects.append(.init(identity:.init(kind,UInt32(s)),layer:layer ?? h.layer,net:net(h),geometry:geometry,holes:holes))
            objects[objects.count-1].multiLayer = kind == .vias || (kind == .pads && h.layer.rawValue == 0x0103000F)
        }
        func issue(_ message:String,_ kind:PrimitiveKind,_ s:Int) { issues.append(.init(message:message,object:.init(kind,UInt32(s)))) }
        func polygon(_ contours:[[ScenePoint]],_ kind:PrimitiveKind,_ s:Int,_ header:PrimitiveHeader) {
            if !triangulates, (try? SceneTriangulation.coverageFallback(contours)) != nil {
                add(kind,s,header,.polygon(contours:contours,mesh:SceneMesh(vertices:[],indices:[])))
                return
            }
            if let cached = triangulations[contours] {
                add(kind,s,header,.polygon(contours:cached.contours,mesh:cached.mesh))
                return
            }
            do {
                let mesh = try SceneTriangulation.triangulate(contours)
                let points = contours.reduce(0) { $0 + $1.count }
                if points <= 1_000_000-cachedPoints {
                    triangulations[contours] = (contours,mesh)
                    cachedPoints += points
                }
                add(kind,s,header,.polygon(contours:contours,mesh:mesh))
            }
            catch {
                guard let coverage = try? SceneTriangulation.coverageFallback(contours) else { issue("Contour rejected: \(error)",kind,s); return }
                add(kind,s,header,.polygon(contours:contours,mesh:coverage))
            }
        }
        func contours(_ range:Range<UInt32>) -> [[ScenePoint]] {
            range.map { contourPool[$0].map { .init(x:$0.x.doubleValue,y:$0.y.doubleValue) } }
        }
        /// Only this part's slots of `kind` (`slots` filtered by a range would visit every slot in each part).
        func sliced(_ kind: PrimitiveKind, _ count: Int, _ range: Range<Int>) -> [Int] {
            only.map { ($0[kind] ?? []).filter { range.contains($0) } } ?? Array(range.clamped(to: 0..<count))
        }
        if part == 0 {
        // By `while`: Debug iterates `for in` through generic witnesses.
        let trackSlots = sliced(.tracks, board.tracks.slotCount, range)
        var k = -1
        while k + 1 < trackSlots.count {
            k += 1
            let s = trackSlots[k]
            guard board.tracks.isLive(s) else { continue }
            let r = board.tracks.columns.row(at:s,document:board.document)
            // Altium plots a zero-width track with a zero-size aperture, which has no image (TI Top Paste, %ADD25C,0.00000*%).
            if r.width == 0 { issue(zeroWidth,.tracks,s); continue }
            guard r.width > 0 else { issue("Non-positive track width",.tracks,s); continue }
            add(.tracks,s,r.header,.track(start:point(r.startX,r.startY),end:point(r.endX,r.endY),width:Double(r.width)))
        }
        if cancelled() { return nil }
        let arcSlots = sliced(.arcs, board.arcs.slotCount, arcs)
        if only == nil { WorkCount.record(.sceneSlots, board.document, count: trackSlots.count + arcSlots.count + (fills ? board.fills.slotCount : 0)) }
        for s in arcSlots where board.arcs.isLive(s) {
            let r = board.arcs.columns.row(at:s,document:board.document)
            guard r.width >= 0,r.radius > 0,r.startAngle.isFinite,r.endAngle.isFinite else { issue("Invalid arc",.arcs,s); continue }
            if r.width == 0 { issue(zeroWidth,.arcs,s); continue }
            add(.arcs,s,r.header,.arc(center:point(r.centerX,r.centerY),radius:Double(r.radius),startAngle:r.startAngle,endAngle:r.endAngle,width:Double(r.width)))
        }
        if fills { for s in slots(.fills, board.fills.slotCount) where board.fills.isLive(s) {
            let r = board.fills.columns.row(at:s,document:board.document)
            add(.fills,s,r.header,.pad(center:.init(x:(Double(r.x1)+Double(r.x2))/2,y:(Double(r.y1)+Double(r.y2))/2),size:.init(x:abs(Double(r.x2)-Double(r.x1)),y:abs(Double(r.y2)-Double(r.y1))),rotation:r.rotation,shape:2,cornerRadius:0))
        } }
        }
        if part == 1 {
        for s in slots(.pads, board.pads.slotCount) where board.pads.isLive(s) {
            let r = board.pads.columns.row(at:s,document:board.document)
            let stack = r.stack.flatMap { Int($0) < padStacks.count ? padStacks[Int($0)] : nil }
            let center = point(r.x,r.y)
            let hole = SceneHole(center:center,size:.init(x:Double(stack?.holeShape == 2 ? max(r.holeSize,stack!.slotLength) : r.holeSize),y:Double(r.holeSize)),rotation:r.rotation+(stack?.slotRotation ?? 0),shape:stack?.holeShape ?? 0)
            let layers = r.header.layer.rawValue == 0x0103000F ? copper : [r.header.layer], drawn = objects.count
            for layer in layers {
                // Non-copper top-slot fallback preserves TI's mechanical-3 flashes despite slot-2 removal (B65);
                // other non-copper slot-dependent properties remain unconfirmed.
                let isCopper = layer.rawValue >> 16 == 0x0100 || layer.rawValue >> 16 == 0x0101
                let slot = layer == bottom ? 31 : layer == top || !isCopper ? 0 : max(0,Int(layer.rawValue & 0xFFFF)-1)
                guard let (shape, radius) = resolvedPadShape(r, stack: stack, slot: slot, layer: layer, top: top, bottom: bottom) else { continue }
                var offset = ScenePoint(x:0,y:0)
                if let stack {
                    if slot < stack.offsetX.count,slot < stack.offsetY.count { offset = point(stack.offsetX[slot],stack.offsetY[slot]) }
                }
                // A hole-only pad has no copper aperture on this layer. A non-plated pad with a negative saved land is hole-only too:
                // Altium 26.1.1 plots no land, mask or paste for Einsy's J19 (-0.2794 mm, 1.28 mm hole), only the drill and the plane clearance.
                if r.holeSize > 0, shape.sizeX == 0 && shape.sizeY == 0 || !r.plated && shape.sizeX <= 0 && shape.sizeY <= 0 { continue }
                guard [1,2,3,9].contains(shape.shape),shape.sizeX > 0,shape.sizeY > 0,r.rotation.isFinite else { issue("Unsupported or invalid pad shape",.pads,s); continue }
                let a = r.rotation * .pi/180
                let shifted = ScenePoint(x:center.x+offset.x*cos(a)-offset.y*sin(a),y:center.y+offset.x*sin(a)+offset.y*cos(a))
                add(.pads,s,r.header,.pad(center:shifted,size:point(shape.sizeX,shape.sizeY),rotation:r.rotation,shape:shape.shape,cornerRadius:radius),r.holeSize > 0 ? [hole] : [],layer:layer)
            }
            // No copper on any layer (a mounting hole, all lands removed): the hole alone, which the renderers still draw.
            if objects.count == drawn, r.holeSize > 0, let angle = SceneAngle.rotation(hole.rotation) {
                var only = PCBSceneObject(identity:.init(.pads,UInt32(s)),layer:r.header.layer,geometry:.pad(center:center,size:.init(x:0,y:0),rotation:0,shape:1,cornerRadius:0),holes:[hole])
                only.holes[0].rotation = angle; only.multiLayer = r.header.layer.rawValue == 0x0103000F
                let d = max(hole.size.x,hole.size.y)/2
                bounds.include(.init(x:center.x-d,y:center.y-d)); bounds.include(.init(x:center.x+d,y:center.y+d))
                drillOnly.append(only)
            }
        }
        if cancelled() { return nil }
        for s in slots(.vias, board.vias.slotCount) where board.vias.isLive(s) {
            let r = board.vias.columns.row(at:s,document:board.document)
            if let approximation = r.diameterApproximation { issue(approximation, .vias, s) }
            guard let start = copper.firstIndex(of:r.startLayer),let end = copper.firstIndex(of:r.endLayer),r.diameter > 0 else { issue("Via span absent from decoded stack",.vias,s); continue }
            // Removal on Top or Bottom is never saved in the corpus (Likely): the land stays drawn, in viewer and exports alike.
            let drawn = objects.count
            for i in min(start,end)...max(start,end) {
                // A removed inner land (Vias6 @209): no copper there, the hole stays drawn from the other layers. Top and Bottom keep
                // theirs (never removed in the corpus; their objects also carry the mask openings).
                if copper[i] != top, copper[i] != bottom, r.landRemoved(on:copper[i]) == true { continue }
                add(.vias,s,r.header,.pad(center:point(r.x,r.y),size:point(r.diameter,r.diameter),rotation:0,shape:1,cornerRadius:0),r.holeSize > 0 ? [.init(center:point(r.x,r.y),size:point(r.holeSize,r.holeSize))] : [],layer:copper[i])
            }
            // A buried via whose every land is removed: the hole alone, as for a pad without copper.
            if objects.count == drawn, r.holeSize > 0 {
                var only = PCBSceneObject(identity:.init(.vias,UInt32(s)),layer:r.header.layer,net:net(r.header),geometry:.pad(center:point(r.x,r.y),size:.init(x:0,y:0),rotation:0,shape:1,cornerRadius:0),holes:[.init(center:point(r.x,r.y),size:point(r.holeSize,r.holeSize))])
                only.multiLayer = true
                let d = Double(r.holeSize)/2
                bounds.include(.init(x:Double(r.x)-d,y:Double(r.y)-d)); bounds.include(.init(x:Double(r.x)+d,y:Double(r.y)+d))
                drillOnly.append(only)
            }
        }
        }
        if part == 2 {
        // Triangulation dominates pour-heavy boards: unique region contour sets are triangulated concurrently in batches
        // capped by the serial cache's point limit (so peak memory stays near the serial path's); a batch is dropped before
        // the next. Failures are left out and retried serially so the fallback/issue path is unchanged.
        // Each region's contours are read and looked up once (Debug hashed a pour's points five times on its way to the scene):
        // `slotUnique` maps a region slot to its contour set in `unique`, `meshes` holds that set's batch result.
        var unique: [[[ScenePoint]]] = [], slotUnique: [Int] = [], meshes: [SceneMesh?] = [], batchEnd = 0
        if parallelPours {
            // Keyed by the stored points: equal stored points convert to equal scene points, and only unique sets convert.
            var uniqueIndex: [StoredContours: Int] = [:]
            slotUnique = Array(repeating: -1, count: board.regions.slotCount)
            for s in slots(.regions, board.regions.slotCount) where board.regions.isLive(s) {
                let r = board.regions.columns.row(at:s,document:board.document)
                guard r.kind == 0, !(r.header.polygon == nil && s < board.shapeBasedRegions.slotCount && board.shapeBasedRegions.isLive(s)) else { continue }
                let key = StoredContours(rings: r.contours.map { contourPool[$0] })
                if let i = uniqueIndex[key] { slotUnique[s] = i } else { slotUnique[s] = unique.count; uniqueIndex[key] = unique.count; unique.append(contours(r.contours)) }
            }
            meshes = Array(repeating: nil, count: unique.count)
        }
        func prepare(_ i: Int) {
            guard triangulates, i >= batchEnd else { return }
            var end = i, points = 0
            while end < unique.count, end == i || points + unique[end].reduce(0, { $0 + $1.count }) <= 1_000_000 {
                points += unique[end].reduce(0) { $0 + $1.count }; end += 1
            }
            batchEnd = end
            let batch = Array(unique[i..<end])
            let done = Mutex([SceneMesh?](repeating: nil, count: batch.count))
            // Largest first: one pour can take most of the batch (TI: 1 s of 1.4 s), so it must not start last.
            let size = batch.map { $0.reduce(0) { $0 + $1.count } }, order = batch.indices.sorted { size[$0] > size[$1] }
            DispatchQueue.concurrentPerform(iterations: batch.count) { k in
                let j = order[k]
                if let m = try? SceneTriangulation.triangulate(batch[j]) { done.withLock { $0[j] = m } }
            }
            meshes.replaceSubrange(i..<end, with: done.withLock { $0 })
        }
        for s in slots(.regions, board.regions.slotCount) where board.regions.isLive(s) {
            // A board cutout region cuts the board shape (profile, 3D); it is never artwork.
            // A ShapeBasedRegions6 twin flagged as a cutout cuts it too, when the two records are the same region (not just the same slot).
            if board.boardCutoutRegions.contains(UInt32(s)) || (board.boardCutoutShapeRegions.contains(UInt32(s)) && Self.maskRegionPairMatches(board, slot: s)) { continue }
            let r = board.regions.columns.row(at:s,document:board.document)
            // Kind 2 (S2: dashed outline) has no image in Altium 22.7's solder mask Gerbers (TI).
            if r.kind == 2 { issue(kind2,.regions,s); continue }
            guard r.kind == 0 else { issue("Region kind \(r.kind) requires scoped cutout/plane semantics",.regions,s); continue }
            if r.header.polygon == nil, s < board.shapeBasedRegions.slotCount,board.shapeBasedRegions.isLive(s) { continue }
            guard parallelPours else { polygon(contours(r.contours),.regions,s,r.header); continue }
            let i = slotUnique[s]
            if i >= batchEnd, cancelled() { return nil }
            prepare(i)
            // A failed batch triangulation is retried by `polygon`, so its fallback and issue are the serial path's.
            if let mesh = meshes[i] { add(.regions,s,r.header,.polygon(contours:unique[i],mesh:mesh)) } else { polygon(unique[i],.regions,s,r.header) }
        }
        }
        if part == 4 {
        if cancelled() { return nil }
        for s in slots(.shapeBasedRegions, board.shapeBasedRegions.slotCount) where board.shapeBasedRegions.isLive(s) {
            let r = board.shapeBasedRegions.columns.row(at:s,document:board.document)
            if r.header.polygon != nil || board.boardCutoutShapeRegions.contains(UInt32(s)) { continue }
            if board.boardCutoutRegions.contains(UInt32(s)), Self.maskRegionPairMatches(board, slot: s) { continue }
            guard r.kind == 0 else {
                // A paired Regions6 record already reported its kind-2 twin.
                if r.kind == 2, !(s < board.regions.slotCount && board.regions.isLive(s)) { issue(kind2,.shapeBasedRegions,s) }
                continue
            }
            let outline = board.shapeOutlines[r.outline]
            if outline.contains(where:{$0.isArc}) {
                // The saved plain contour when there is one, else the documented counter-clockwise end-vertex convention.
                if s < board.regions.slotCount,board.regions.isLive(s) {
                    polygon(contours(board.regions.columns.contours[s]),.shapeBasedRegions,s,r.header)
                } else {
                    do {
                        let approximated = try approximateShapeOutline(Array(outline))
                        polygon([approximated] + contours(r.holes),.shapeBasedRegions,s,r.header)
                    } catch {
                        polygon([outline.map { point($0.x,$0.y) }] + contours(r.holes),.shapeBasedRegions,s,r.header)
                        issue("Shape-region arcs with inconsistent parameters drawn as straight chords",.shapeBasedRegions,s)
                    }
                }
            } else { polygon([outline.map { point($0.x,$0.y) }] + contours(r.holes),.shapeBasedRegions,s,r.header) }
        }
        if cancelled() { return nil }
        if only == nil { issues += board.dimensionIssues.map { SceneIssue(message: $0) } }
        for dimension in board.dimensions where only == nil {
            let (drawn, issue) = dimensionObjects(dimension)
            if let issue { issues.append(.init(message:issue)); continue }
            for item in drawn {
                for p in item.geometry.boundsCorners { bounds.include(p) }
                objects.append(item)
            }
        }
        // pcb-copper C2a: a polygon without a live piece (moved, reshaped or stored unpoured) draws its outline; viewer only.
        if only == nil, !artwork {
            for item in unpouredPolygons(board).flatMap({ unpouredObjects($0, in: board) }) {
                for p in item.geometry.boundsCorners { bounds.include(p) }
                objects.append(item)
            }
        }
        }
        guard part == 3 else { return .init(objects: objects, issues: issues, bounds: bounds, drillOnly: drillOnly) }
        var resolver = text.resolver
        resolver.reads = reads
        if only == nil, range.lowerBound == 0 { issues += board.embeddedFontIssues.map { SceneIssue(message: $0) } }
        var installed: [String: Bool] = [:]
        let textSlots = sliced(.texts, board.texts.slotCount, range)
        if only == nil { WorkCount.record(.sceneSlots, board.document, count: textSlots.count) }
        for s in textSlots where board.texts.isLive(s) {
            let r = board.texts.columns.row(at:s,document:board.document)
            if artwork, r.header.flags & 0x0200 != 0 || r.header.polygon.flatMap({ board.polygons[$0]?.shelved }) == true { continue }
            // Componentless library text stays visible; unresolved imported owners already have import diagnostics.
            if let owner = r.header.component, let component = board.components[owner] {
                if (r.isDesignator && !component.nameVisible) || (r.isComment && !component.commentVisible) { continue }
            }
            guard r.kind != 2 else { issue("Barcode text not drawn: \(PrimitiveRef(.texts,UInt32(s)))",.texts,s); continue }
            let resolved = text.resolveSpecialStrings ? resolver.resolveLines(r, in: board, boardName: text.boardName) : (text: r.text, unresolved: [String]())
            for source in resolved.unresolved {
                var line = r; line.text = source
                // Native FOAK plots missing parameters literally; a malformed expression or cycle plots its source line the same way.
                let reason = resolver.resolve(line, in: board, boardName: text.boardName) != nil ? "missing parameter" : "malformed expression or cycle"
                issue("Special string unresolved: \(PrimitiveRef(.texts,UInt32(s))): \(reason); plotting literal source line: \(source)",.texts,s)
            }
            var base = SceneText(anchor:point(r.x,r.y),height:Double(r.height),strokeWidth:Double(r.strokeWidth),rotation:r.rotation,mirrored:r.mirrored,kind:r.kind,font:r.font,text:resolved.text,
                                 bold:r.kind == 1 && r.bold,italic:r.kind == 1 && r.italic,cellHeight:r.kind == 1)
            // Only known-empty ordinary text has no artwork; failed resolution retains its source and diagnostic.
            if base.text.isEmpty, r.inverted == nil { continue }
            // Owner decision: omit Altium's microscopic residue in both viewer and fabrication, without a warning.
            if r.height == 0 { continue }
            if r.kind == 0 {
                guard StrokeFont.isLoaded else { issue("Stroke text not drawn: \(PrimitiveRef(.texts,UInt32(s))): stroke font glyph tables could not be loaded",.texts,s); continue }
                base.strokeFont = r.strokeFont ?? 0
                if !StrokeFont.isKnown(r.strokeFont) {
                    issue("Font substitution: \(PrimitiveRef(.texts,UInt32(s))) uses unknown stroke font ID \(r.strokeFont.map(String.init) ?? "unspecified"); drawn with Default",.texts,s)
                }
                if base.strokeSubstituted() {
                    issue("Font substitution: \(PrimitiveRef(.texts,UInt32(s))) has characters without a stroke-font glyph; drawn as ?",.texts,s)
                }
            }
            if r.kind == 1 {
                let font = r.font.isEmpty ? "Helvetica" : r.font
                let found = installed[font] ?? SceneText.isInstalled(font:font)
                installed[font] = found
                let faces = board.embeddedFonts.filter { $0.matches(r.font) }
                if !faces.isEmpty {
                    let matching = faces.filter { $0.bold == r.bold && $0.italic == r.italic }
                    if matching.isEmpty {
                        issue("Font substitution: \(PrimitiveRef(.texts,UInt32(s))) requested \(r.font) (bold=\(r.bold), italic=\(r.italic)) is not embedded; using installed/fallback \(CTFontCopyPostScriptName(base.coreTextFont(pixelHeight: base.height)))",.texts,s)
                    } else if matching.count != 1 {
                        issue("Font substitution: \(PrimitiveRef(.texts,UInt32(s))) embedded font \(r.font) (bold=\(r.bold), italic=\(r.italic)) has \(matching.count) matching faces; using installed/fallback",.texts,s)
                    } else if !SceneText.canRender(matching[0]) {
                        issue("Font substitution: \(PrimitiveRef(.texts,UInt32(s))) embedded font \(r.font) data cannot be decoded; using installed/fallback",.texts,s)
                    } else {
                        base.embeddedFont = matching[0]
                        if !base.hasEmbeddedCellMetrics() {
                            issue("\(PrimitiveRef(.texts,UInt32(s))) uses embedded font \(r.font); missing or invalid OS/2 Windows cell metrics",.texts,s)
                        } else if !base.usesOnlyEmbeddedFace() {
                            issue("\(PrimitiveRef(.texts,UInt32(s))) uses embedded font \(r.font); text requires glyph fallback outside the embedded face",.texts,s)
                        }
                    }
                } else if !found {
                    issue("Font substitution: \(PrimitiveRef(.texts,UInt32(s))) uses font \(r.font), which is not installed",.texts,s)
                }
            }
            // FWRS automatic UART/mirrored labels use unkerned advances, like the framed text.
            if r.kind == 1, r.inverted?.fixed == false { base.kerning = false }
            // Unframed stroke text ignores inversion and plots ordinary dark strokes: FWRS 847-850 (Sans Serif),
            // (Default with a fixed rectangle, top unmirrored and bottom mirrored).
            if r.kind == 0, r.inverted != nil, r.frame == nil {
                add(.texts,s,r.header,.text(base)); continue
            }
            func knockout(_ box:SceneBounds,_ lines:[SceneText]) {
                guard SceneAngle.rotation(r.rotation) != nil, let ink = base.knockoutArtwork(box:box,lines:lines),
                      let parts = PolygonBoolean.run(.difference,[ink.rectangle],ink.glyphs.flatMap(PolygonBoolean.wound)) else {
                    issue("Inverted text not drawn: \(PrimitiveRef(.texts,UInt32(s))): its knock-out could not be computed",.texts,s); return
                }
                textKnockouts[.init(.texts,UInt32(s))] = ink
                for part in parts { polygon(part,.texts,s,r.header) }
            }
            guard let frame = r.frame else {
                if let inverted = r.inverted {
                    // The aligned TrueType line's ink starts at the anchor; stroke ink keeps its offset.
                    let m = Double(inverted.margin), line = base.inkLeftAligned(), ink = line.inkBox(), left = r.kind == 1 ? 0 : ink.minX
                    // Altium's saved rectangle drops with ink below the baseline (STAT: the S overshoot, 0.0118 mm).
                    let bottom = min(0,ink.minY)-m
                    knockout(inverted.fixed ? .init(minX:-m,minY:bottom,maxX:Double(inverted.width)-m,maxY:bottom+Double(inverted.height))
                                            : .init(minX:left-m,minY:ink.minY-m,maxX:left+ink.width+m,maxY:ink.maxY+m),[line])
                } else { add(.texts,s,r.header,.text(base.inkLeftAligned())) }
                continue
            }
            let lines = base.framedLines(width:Double(frame.width),height:Double(frame.height),justification:Int(frame.justification),margin:Double(frame.margin),strokeFont:r.strokeFont)
            if r.inverted != nil { knockout(.init(minX:0,minY:0,maxX:Double(frame.width),maxY:Double(frame.height)),lines.texts) }
            else { for line in lines.texts { add(.texts,s,r.header,.text(line)) } }
        }
        return .init(objects: objects, issues: issues, bounds: bounds, drillOnly: drillOnly, textKnockouts: textKnockouts, strokeLines: strokeLines)
        }
        // A full build splits the tracks (the most objects after stroke text) into four parts, the arcs and the texts into two
        // each (TI in Debug: about a second each, the longest parts). They run on this thread and helpers (`ClaimedJobs`); a
        // task's cancellation reaches the helpers' parts through `stop`. A patch's few primitives are one pass on this thread.
        typealias Job = (part: Int, range: Range<Int>, arcs: Range<Int>, fills: Bool)
        func split(_ count: Int, _ pieces: Int) -> [Range<Int>] { (0..<pieces).map { count * $0 / pieces..<count * ($0 + 1) / pieces } }
        let all = 0..<Int.max, none = 0..<0
        let jobs: [Job] = only != nil ? [(0, all, all, true), (1, all, all, true), (2, all, all, true), (4, all, all, true), (3, all, all, true)]
            : split(board.tracks.slotCount, 4).map { (0, $0, none, false) } + split(board.arcs.slotCount, 2).enumerated().map { (0, none, $1, $0 == 1) }
            + [(1, all, all, true), (2, all, all, true), (4, all, all, true)] + split(board.texts.slotCount, board.texts.slotCount < 2 ? 1 : 2).map { (3, $0, all, true) }
        let built = SceneBuildParts(jobs.count)
        /// A part, and for the pads and vias of a full build without primitive masks their mask openings: those read only the
        /// pad and via objects (the outer-layer candidates), so they are built with that part instead of after every part.
        @Sendable func run(_ job: Job, _ board: Board) -> SceneBuildPart? {
            guard var built = emit(job.part, board, range: job.range, arcs: job.arcs, fills: job.fills) else { return nil }
            if only == nil, job.part == 1, board.primitiveMasks.isEmpty {
                var issues: [SceneIssue] = []
                built.openings = maskObjects(board, copper: built.objects, issues: &issues)
                built.maskIssues = issues
            }
            return built
        }
        if only != nil || !parallelParts { for (i, job) in jobs.enumerated() { built.store(i, run(job, board)) } }
        else {
            ClaimedJobs(jobs.count, helpers: jobs.count - 1) { i in built.store(i, run(jobs[i], board)) }.finish {
                if stopsWhenCancelled, Task.isCancelled { stop.flag.store(true, ordering: .relaxed) }
            }
        }
        guard let parts = built.all, !(stopsWhenCancelled && Task.isCancelled) else { return PCBScene(objects: [], layers: [], bounds: .empty, document: board.document) }
        var objects: [PCBSceneObject] = [], issues = parts.flatMap(\.issues), bounds = SceneBounds.empty
        objects.reserveCapacity(parts.reduce(0) { $0 + $1.objects.count })
        for part in parts { objects += part.objects } // whole arrays: `flatMap` copies element by element in Debug
        let drillOnly = parts.flatMap(\.drillOnly)
        for part in parts { bounds.include(part.bounds) }
        var textKnockouts: [PrimitiveRef: PCBTextKnockout] = [:], strokeLines: [PrimitiveRef: [SceneText]] = [:]
        for part in parts { textKnockouts.merge(part.textKnockouts) { a, _ in a }; strokeLines.merge(part.strokeLines) { a, _ in a } }
        if !includeUnconnectedMidLayerPads { objects = PCBManufacturingConnectivity.excludingUnusedLands(objects,issues:&issues) }
        if stopsWhenCancelled, Task.isCancelled { return PCBScene(objects: [], layers: [], bounds: .empty, document: board.document) }
        // A patch of tracks, arcs, fills or texts (`patch` refuses changed primitive masks) gets no opening or mask issue of
        // its primitives: the board-wide pad checks are skipped.
        let early = parts.first { $0.openings != nil }
        if let early { issues += early.maskIssues }
        let openings = early?.openings ?? (only.map { ($0[.vias] ?? []).isEmpty && ($0[.pads] ?? []).isEmpty } == true ? [] : maskObjects(board,copper:objects,pads:only.map { $0[.pads] ?? [] },issues:&issues))
        for object in openings { for point in object.geometry.boundsCorners { bounds.include(point) } }
        objects += openings
        if only == nil { issues.append(.init(message:"Prototype: negative planes, board cutouts, custom pad relations and 3D bodies are unsupported; polygon outlines are not repoured.")) }
        if negativePlaneArtwork {
            objects = PCBPlaneArtwork.replacingLands(objects,board:board,issues:&issues)
            bounds = .empty
            for object in objects { for point in object.geometry.boundsCorners { bounds.include(point) } }
        }
        var unclippedByKnockout = Set<PrimitiveRef>()
        let knockoutLayers = Set(textKnockouts.keys.map { board.texts.header.layer[Int($0.slot)] })
        if !textKnockouts.isEmpty {
            // Native FCW308/FWRS: polygon artwork/text precedes aperture strokes and flashes. Bake clear glyphs into
            // earlier display polygons; later tracks/pads remain dark. The writer retains the actual polarity commands.
            for layer in knockoutLayers {
                let clips = textKnockouts.filter { board.texts.header.layer[Int($0.key.slot)] == layer }.values.flatMap { $0.glyphs.flatMap(PolygonBoolean.wound) }
                var displayed: [PCBSceneObject] = []
                // A failed boolean keeps the object whole in the display; the writer draws it after the clear glyphs, so the film agrees.
                func unclipped(_ object: PCBSceneObject) {
                    if let ref = object.identity.pcb { unclippedByKnockout.insert(ref) }
                    displayed.append(object)
                }
                for object in objects {
                    guard object.layer == layer else { displayed.append(object); continue }
                    let rings: [[ScenePoint]]
                    switch object.geometry {
                    case let .polygon(contours,mesh):
                        // An untriangulated polygon (`triangulates` false) is the full build's fallback when earcut fails.
                        if mesh.isCoverageFallback || !triangulates && mesh.indices.isEmpty && (try? SceneTriangulation.triangulate(contours)) == nil {
                            guard let parts = PolygonBoolean.run(.union,contours,evenOdd:true) else {
                                unclipped(object); continue
                            }
                            rings = parts.flatMap(PolygonBoolean.wound)
                        } else { rings = PolygonBoolean.wound(contours) }
                    case let .text(line) where line.kind == 1:
                        let glyphs = line.outlineGlyphs(offset:.zero,flatness:2000)
                        guard glyphs.complete else {
                            unclipped(object); continue
                        }
                        rings = glyphs.polygons.flatMap(PolygonBoolean.wound)
                    default: displayed.append(object); continue
                    }
                    guard let parts = PolygonBoolean.run(.difference,rings,clips) else {
                        unclipped(object); continue
                    }
                    for part in parts {
                        do {
                            var copy = object; copy.geometry = .polygon(contours:part,mesh:try SceneTriangulation.triangulate(part)); displayed.append(copy)
                        } catch {
                            if let mesh = try? SceneTriangulation.coverageFallback(part) {
                                var copy = object; copy.geometry = .polygon(contours:part,mesh:mesh); displayed.append(copy)
                            } else {
                                unclipped(object); break
                            }
                        }
                    }
                }
                objects = displayed
            }
        }
        func apertureArtwork(_ object: PCBSceneObject) -> Bool {
            switch object.geometry { case .track, .arc, .pad: true; case let .text(line): line.kind == 0; default: false }
        }
        // A stable sort by layer id, aperture artwork last on a knockout layer, as buckets keeping the emission order (a
        // comparison sort of a large board's objects took most of a second in Debug).
        var buckets: [UInt64: [Int]] = [:], layerSet = Set<SceneLayer>()
        // Through the buffer (an element read from the array copies the whole object in Debug), one bucket lookup per run.
        objects.withUnsafeBufferPointer { objects in
            var key = UInt64.max, run: [Int] = [], i = -1
            while i + 1 < objects.count { // `while`: Debug iterates a range through generic witnesses
                i += 1
                let last = !knockoutLayers.isEmpty && objects[i].layer.pcb.map { knockoutLayers.contains($0) } == true && apertureArtwork(objects[i])
                let k = UInt64(objects[i].layer.rawValue) << 1 | (last ? 1 : 0)
                if k != key {
                    if !run.isEmpty { buckets[key, default: []] += run; run.removeAll(keepingCapacity: true) }
                    key = k; layerSet.insert(objects[i].layer)
                }
                run.append(i)
            }
            if !run.isEmpty { buckets[key, default: []] += run }
        }
        var sorted: [PCBSceneObject] = []
        sorted.reserveCapacity(objects.count)
        var dimensionIndices: [Int] = [] // the dimensions' objects, for the patch (`PCBSceneLineage.dimensionIndices`)
        objects.withUnsafeBufferPointer { objects in
            for key in buckets.keys.sorted() {
                let run = buckets[key]!
                var j = 0
                while j < run.count {
                    if case .dimension = objects[run[j]].identity { dimensionIndices.append(sorted.count) }
                    sorted.append(objects[run[j]]); j += 1
                }
            }
        }
        objects = sorted
        let layers = layerSet.sorted { $0.rawValue < $1.rawValue }
        var scene = PCBScene(objects:objects,semanticLayers:layers,bounds:bounds,document:board.document,issues:issues)
        scene.drillOnly = drillOnly; scene.textContext = text; scene.textReads = reads.all; scene.textKnockouts = textKnockouts; scene.unclippedByKnockout = unclippedByKnockout; scene.strokeLines = strokeLines
        if only == nil { scene.lineage = PCBSceneLineage(scene.objects, dimensionIndices: dimensionIndices) }
        return scene
    }

    /// Where `build` emits an object of `identity` on `layer` among that layer's objects (`patch` inserts a new run by it): the
    /// parts in order (tracks, arcs, fills; pads, vias; regions; shape regions, dimensions, unpoured polygons; texts), each by slot,
    /// then the mask openings (`maskObjects`): a pad's custom shapes, the outer-copper candidates (pads, then vias), the hole-only
    /// pads, the primitive-mask openings of tracks, arcs, fills and regions (an object off its header layer, in copper order).
    static func emissionRank(_ identity: SceneIdentity, on layer: PcbLayer, of board: Board, copper: Set<PcbLayer>) -> (UInt8, UInt32) {
        guard case let .pcb(ref) = identity else {
            switch identity {
            case let .dimension(slot): return (7, UInt32(slot))
            case let .polygon(slot): return (7, 1 << 31 | slot) // after every dimension (dimension slots stay below 2^31)
            default: return (30, 0)
            }
        }
        let byKind: [UInt8] = [0, 1, 3, 4, 2, 5, 6, 8, 29] // `PrimitiveKind` order: tracks, arcs, pads, vias, fills, regions, shape regions, texts, bodies
        let s = Int(ref.slot), top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
        let header = board.table(ref.kind).header.layer[s]
        guard ref.kind == .pads || ref.kind == .vias else { return (layer == header ? byKind[Int(ref.kind.rawValue)] : 13 + byKind[Int(ref.kind.rawValue)], ref.slot) }
        if ref.kind == .vias { return (copper.contains(layer) ? 4 : 11, ref.slot) }
        if layer == header || header == multi && copper.contains(layer) { return (3, ref.slot) }
        // An opening: the paste layers are 0x01030008 (top) and 0x01030009 (bottom), the solder ones 0x0103000A and 0x0103000B.
        let pad = board.pads.columns.row(at: s, document: board.document), paste = layer.rawValue <= 0x0103_0009
        if board.customMaskShapes[ref.slot] != nil, pad.mask?.customActive(paste: paste) == true { return (9, ref.slot) }
        let side = layer.rawValue & 1 == 0 ? top : bottom, stack = pad.stack.flatMap { Int($0) < board.padStacks.count ? board.padStacks[Int($0)] : nil }
        let drawn = (header == side || header == multi) && SpatialIndex.padDrawn(pad, stack: stack, on: side)
        return (drawn ? 10 : 12, ref.slot)
    }

    /// The live, not split-plane polygons of `board` that own no live row (pcb-copper C2a: a canvas polygon edit removes the pieces;
    /// a corpus polygon may be stored unpoured), by slot. One pass over every table's polygon column per call (once per build).
    public static func unpouredPolygons(_ board: Board) -> [UInt32] {
        guard board.polygons.count > 0 else { return [] }
        var poured = Set<UInt32>()
        for kind in PrimitiveKind.allCases {
            let table = board.table(kind), polygon = table.header.polygon
            for s in 0..<table.slotCount where polygon[s] != .max && table.isLive(s) { poured.insert(polygon[s]) }
        }
        return board.polygons.ids.compactMap { id in board.polygons[id].flatMap { $0.isSplitPlane || poured.contains(id.slot) ? nil : id.slot } }
    }

    /// Which of `polygons` own a live row of `board` (`patch`): one pass over every table's polygon column through its pages,
    /// stopped once all are found.
    static func pouredPolygons(_ polygons: Set<UInt32>, in board: Board) -> Set<UInt32> {
        var found = Set<UInt32>()
        for kind in PrimitiveKind.allCases where found.count < polygons.count {
            let table = board.table(kind), polygon = table.header.polygon, live = table.live
            for p in 0..<min(polygon.pages.count, live.pages.count) where found.count < polygons.count {
                polygon.pages[p].withUnsafeBufferPointer { owner in live.pages[p].withUnsafeBufferPointer { live in
                    var i = -1 // `while`: Debug iterates a range through generic witnesses
                    while i + 1 < min(owner.count, live.count) {
                        i += 1
                        if owner[i] != .max, live[i], polygons.contains(owner[i]) { found.insert(owner[i]) }
                    }
                } }
            }
        }
        return found
    }

    /// Polygon `slot`'s ring (an arc edge flattened by `PcbPour.outlineRing`, as the pour engine flattens it) and its row.
    private static func polygonRing(_ slot: UInt32, in board: Board) -> (ring: [ScenePoint], row: PolygonColumns.Row)? {
        guard let id = PolygonID(board.document, slot), let polygon = board.polygons[id], Int(polygon.outline) < board.shapeOutlines.count else { return nil }
        let vertices = Array(board.shapeOutlines[polygon.outline])
        // Polygon arcs follow the FLIME convention (`PcbPour.outlineRing`), not the shape-region one of `approximateShapeOutline`.
        let ring = PcbPour.outlineRing(vertices, tol: 100).map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
        return ring.count >= 2 ? (ring, polygon) : nil
    }

    /// Polygon `slot`'s outline as tracks of its track width (at least 1 mil) on its layer, identity `.polygon(slot)`, its net set;
    /// an arc edge flattened as `polygonRing` does. Drawn for an unpoured polygon and as a polygon edit's preview.
    public static func polygonOutline(_ slot: UInt32, in board: Board) -> [PCBSceneObject] {
        guard let (ring, polygon) = polygonRing(slot, in: board) else { return [] }
        let width = Double(max(polygon.trackWidth, 10_000)) // 1 mil
        return ring.indices.compactMap { i in
            let a = ring[i], b = ring[(i + 1) % ring.count]
            guard a != b else { return nil }
            var object = PCBSceneObject(identity: .polygon(slot), layer: .pcb(polygon.layer), geometry: .track(start: a, end: b, width: width))
            object.net = polygon.net
            return object
        }
    }

    /// The light translucent fill of an unpoured polygon (DF-1250): its ring filled in the layer's colour at `PCBSceneObject.tintAlpha`
    /// (`blendMode == .tint`), identity `.polygon(slot)`, drawn before `polygonOutline`. Viewer and drag preview only, never artwork.
    public static func polygonFill(_ slot: UInt32, in board: Board) -> [PCBSceneObject] {
        guard let (ring, polygon) = polygonRing(slot, in: board), ring.count >= 3, let mesh = try? SceneTriangulation.triangulate([ring]) else { return [] }
        var object = PCBSceneObject(identity: .polygon(slot), layer: .pcb(polygon.layer), geometry: .polygon(contours: [ring], mesh: mesh))
        object.net = polygon.net
        object.blendMode = .tint
        return [object]
    }

    /// An unpoured polygon's fill, then its outline.
    static func unpouredObjects(_ slot: UInt32, in board: Board) -> [PCBSceneObject] { polygonFill(slot, in: board) + polygonOutline(slot, in: board) }

    // ponytail: `PCBScene.polygonOutline` forwards here for the editor targets.

    /// The scene objects of one dimension (none and the reason when its geometry is not drawable).
    static func dimensionObjects(_ dimension: PCBDimension) -> (objects: [PCBSceneObject], issue: String?) {
        let (geometry, issue) = dimension.sceneGeometry
        return (issue != nil ? [] : geometry.map { .init(identity: .dimension(Int(dimension.slot)), layer: .pcb(dimension.layer), geometry: $0) }, issue)
    }

    /// Q-P1: `board`'s scene from `previous`, `old`'s scene built with the default options, when the boards differ only in rows of
    /// tracks, arcs, fills, pads, vias, regions, shape regions and texts and in polygon outlines and liveness (DF-1460: a canvas
    /// polygon edit or delete, its pieces removed, its undo and redo, a repour's pieces appended): those primitives are built again (`build(only:)`) and
    /// spliced in at their objects' places, and each polygon whose drawn outline may change (`unpouredObjects`) gets its objects again.
    /// Nil when that is not exactly what a full build gives.
    static func patch(_ previous: PCBScene, from old: Board, to board: Board) -> PCBScene? {
        // A polygon's name, pour order and ignore-violations flag draw nothing (pcb-editing `#polygon-fields`); its outline draws
        // only while it is unpoured (handled below). The slots whose outline changed, or that are live in one version only (a
        // deleted polygon, its undo: the table keeps the slot dead, no other slot moves); nil when another field changed.
        func changedOutlines() -> Set<UInt32>? {
            if sameRows(old.polygons, board.polygons) { return [] }
            var changed = Set<UInt32>()
            for id in old.polygons.ids where board.polygons[id] == nil { changed.insert(id.slot) }
            for id in board.polygons.ids {
                guard var a = old.polygons[id] else { changed.insert(id.slot); continue }
                let b = board.polygons[id]!
                (a.name, a.pourIndex, a.ignoreViolations, a.pourStale) = (b.name, b.pourIndex, b.ignoreViolations, b.pourStale)
                if a.outline != b.outline { changed.insert(id.slot); a.outline = b.outline }
                guard a == b else { return nil }
            }
            return changed
        }
        // Everything else the build reads is unchanged. Pools are append-only: an edit appends contours and outlines, and the rows
        // both versions share read the same points (`sharesPrefix`).
        guard previous.document == board.document, old.document == board.document,
              sameRows(old.components, board.components), sameRows(old.nets, board.nets),
              sameRows(old.layers, board.layers), let outlines = changedOutlines(), board.contours.sharesPrefix(with: old.contours),
              board.shapeOutlines.sharesPrefix(with: old.shapeOutlines), old.boardCutoutRegions == board.boardCutoutRegions,
              old.boardCutoutShapeRegions == board.boardCutoutShapeRegions, old.dimensions.count == board.dimensions.count,
              old.dimensionIssues == board.dimensionIssues, old.embeddedFonts == board.embeddedFonts, old.embeddedFontIssues == board.embeddedFontIssues,
              old.maskRules == board.maskRules, old.maskIssues == board.maskIssues, old.primitiveMasks == board.primitiveMasks,
              old.customMaskShapes == board.customMaskShapes, old.componentParameters == board.componentParameters,
              // Rows changed in place, added (an append, an undone delete) or removed (a delete, an undone append). A changed pad's
              // own stack is built with it.
              var changes = board.changedSlots(from: old), board.samePadStacks(as: old, apartFrom: changes[.pads]?.live ?? []) else { return nil }
        // A region and its shape twin (the same slot) read each other (the twin is drawn in the region's place, an arc twin takes the
        // region's contours, a cutout pair matches both): a change to either builds both again.
        let twins = Set([PrimitiveKind.regions, .shapeBasedRegions].flatMap { changes[$0].map { $0.live + $0.removed } ?? [] })
        for kind in [PrimitiveKind.regions, .shapeBasedRegions] where !twins.isEmpty {
            var slots = changes[kind] ?? .init()
            let touched = Set(slots.live + slots.removed), table = board.table(kind)
            slots.changed = (slots.changed + twins.filter { !touched.contains($0) && $0 < table.slotCount && table.isLive($0) }).sorted()
            if !slots.isEmpty { changes[kind] = slots }
        }
        let kinds: [PrimitiveKind] = [.tracks, .arcs, .fills, .pads, .vias, .regions, .shapeBasedRegions, .texts]
        let tracks = changes[.tracks] ?? .init(), arcs = changes[.arcs] ?? .init(), fills = changes[.fills] ?? .init(), vias = changes[.vias] ?? .init()
        let texts = changes[.texts] ?? .init(), pads = changes[.pads] ?? .init()
        let regions = changes[.regions] ?? .init(), shapeRegions = changes[.shapeBasedRegions] ?? .init()
        // The polygons whose drawing may change: an outline changed, or a row it owns was added, removed or changed (its pour state).
        var polygons = outlines
        for (kind, slots) in changes {
            let before = old.table(kind).header.polygon, after = board.table(kind).header.polygon
            for s in slots.changed + slots.removed where before[s] != .max { polygons.insert(before[s]) }
            for s in slots.live where after[s] != .max { polygons.insert(after[s]) }
        }
        polygons = polygons.filter { PolygonID(board.document, $0).map { board.polygons[$0] != nil || old.polygons[$0] != nil } == true }
        // Edited dimensions (same slots; one whose layer changes or that cannot be drawn falls back): their objects are replaced
        // like a primitive's, and only when no primitive changed with them.
        var dimensions: [PCBDimension] = []
        for (a, b) in zip(old.dimensions, board.dimensions) where a != b {
            guard a.slot == b.slot, a.layer == b.layer, dimensionObjects(a).issue == nil, dimensionObjects(b).issue == nil else { return nil }
            dimensions.append(b)
        }
        let primitiveChanged = kinds.contains { !(changes[$0]?.isEmpty ?? true) }
        if !primitiveChanged, dimensions.isEmpty, polygons.isEmpty { return previous }
        if !dimensions.isEmpty, primitiveChanged || !polygons.isEmpty { return nil }
        WorkCount.record(.scenePatch, board.document)
        // A pad read beyond its own objects and issues: its layer, component or hole presence (the .Pad_Count and .Hole_Count
        // special strings), a 0 x 0 land (the B93 summary issue lists those pads by slot) or a custom mask shape entry (custom
        // openings, and the B84 summary issue). An added or removed row changes the board's counts: a full build when a text of
        // the scene read them (`textReads`: .Track_Count, .Pad_Count, .Hole_Count).
        func zeroLand(_ p: Pad) -> Bool { [p.top, p.middle, p.bottom].allSatisfy { $0.sizeX == 0 && $0.sizeY == 0 } }
        func structural(_ slots: SlotChanges) -> Bool { !(slots.added.isEmpty && slots.removed.isEmpty) }
        if structural(tracks), previous.textReads.contains("TRACK_COUNT") { return nil }
        if structural(pads), !previous.textReads.isDisjoint(with: ["PAD_COUNT", "HOLE_COUNT"]) { return nil }
        if structural(vias), previous.textReads.contains("HOLE_COUNT") { return nil }
        for s in pads.changed {
            let a = old.pads.columns.row(at: s, document: old.document), b = board.pads.columns.row(at: s, document: board.document)
            guard a.header.layer == b.header.layer, a.header.component == b.header.component, (a.holeSize > 0) == (b.holeSize > 0),
                  !zeroLand(a), !zeroLand(b), board.customMaskShapes[UInt32(s)] == nil else { return nil }
        }
        for s in pads.added { guard !zeroLand(board.pads.columns.row(at: s, document: board.document)), board.customMaskShapes[UInt32(s)] == nil else { return nil } }
        for s in pads.removed { guard !zeroLand(old.pads.columns.row(at: s, document: old.document)), old.customMaskShapes[UInt32(s)] == nil else { return nil } }
        // A primitive mask (its board-wide issues read the row), or a via's hole or span (the .Hole_Count special string).
        func masked(_ name: String, _ slots: SlotChanges) -> Bool { (slots.live + slots.removed).contains { board.primitiveMasks[name]?[UInt32($0)] != nil } }
        // A shape twin's opening is its region's record (`primitiveMaskObjects`).
        if masked("Track", tracks) || masked("Arc", arcs) || masked("Fill", fills) || masked("Region", regions) || masked("Region", shapeRegions) { return nil }
        for s in vias.changed {
            let a = old.vias.columns.row(at: s, document: old.document), b = board.vias.columns.row(at: s, document: board.document)
            guard (a.holeSize > 0) == (b.holeSize > 0), a.startLayer == b.startLayer, a.endLayer == b.endLayer else { return nil }
        }
        // A text other texts read (a comment, for `.Comment`), an inverted one (it composes its layer), or one whose kind or
        // TrueType face changes (the board-wide TrueType and embedded-font issues list texts by face).
        for s in texts.changed {
            let a = old.texts.columns.row(at: s, document: old.document), b = board.texts.columns.row(at: s, document: board.document)
            guard !a.isComment, !b.isComment, a.inverted == nil, b.inverted == nil, a.kind == b.kind,
                  a.kind != 1 || (a.font == b.font && a.bold == b.bold && a.italic == b.italic) else { return nil }
        }
        for s in texts.added { let b = board.texts.columns.row(at: s, document: board.document); guard !b.isComment, b.inverted == nil else { return nil } }
        for s in texts.removed { let a = old.texts.columns.row(at: s, document: old.document); guard !a.isComment, a.inverted == nil else { return nil } }
        // Every touched primitive, and those with objects in the previous scene (changed or removed: an added one has none there).
        let refs = Set(kinds.flatMap { kind in ((changes[kind]?.live ?? []) + (changes[kind]?.removed ?? [])).map { SceneIdentity.pcb(.init(kind, UInt32($0))) } }
            + dimensions.map { SceneIdentity.dimension(Int($0.slot)) } + polygons.map { SceneIdentity.polygon($0) })
        let oldRefs = Set(kinds.flatMap { kind in ((changes[kind]?.changed ?? []) + (changes[kind]?.removed ?? [])).map { SceneIdentity.pcb(.init(kind, UInt32($0))) } }
            + dimensions.map { SceneIdentity.dimension(Int($0.slot)) })
        // An issue or a drill-only object of a changed primitive, or one on a layer whose inverted text composes with it.
        guard !previous.issues.contains(where: { $0.object.map(refs.contains) == true }), !previous.drillOnly.contains(where: { refs.contains($0.identity) }) else { return nil }
        let knockouts = Set(previous.textKnockouts.keys.map { SceneLayer.pcb(board.texts.header.layer[Int($0.slot)]) })
        let b = previous.bounds
        var shrinks = false
        // The changed primitives' objects, by index: one pass through the buffer, a slot range test before the set (an element
        // read from the array copies the whole object in Debug; the TI board has 805k).
        var low = [UInt32](repeating: .max, count: PrimitiveKind.allCases.count), high = [UInt32](repeating: 0, count: PrimitiveKind.allCases.count)
        for case let .pcb(ref) in oldRefs { low[Int(ref.kind.rawValue)] = min(low[Int(ref.kind.rawValue)], ref.slot); high[Int(ref.kind.rawValue)] = max(high[Int(ref.kind.rawValue)], ref.slot) }
        var matched: [Int] = []
        // A picker of the previous scene listed each primitive's objects: those of the changed ones, ascending as the scan finds them.
        let lists = previous.lineage.flatMap { $0.describes(previous.objects) ? $0.objectLists.withLock { $0 } : nil }
        // The dimensions' objects, from the list the lineage keeps: only those are read.
        let known = previous.lineage.flatMap { $0.describes(previous.objects) ? $0 : nil }
        if !dimensions.isEmpty, let list = known?.dimensionIndices {
            matched = list.filter { oldRefs.contains(previous.objects[$0].identity) }
        } else if oldRefs.isEmpty {
        } else if let lists, oldRefs.allSatisfy({ $0.pcb.map { Int($0.slot) + 1 < lists.starts[Int($0.kind.rawValue)].count } ?? false }) {
            for case let .pcb(ref) in oldRefs {
                let k = Int(ref.kind.rawValue), s = Int(ref.slot)
                matched += lists.order[(lists.bases[k] + Int(lists.starts[k][s]))..<(lists.bases[k] + Int(lists.starts[k][s + 1]))].map(Int.init)
            }
            matched.sort()
        } else { WorkCount.record(.patchScan, board.document); previous.objects.withUnsafeBufferPointer { objects in
            var i = -1 // `while`: Debug iterates a range through generic witnesses
            while i + 1 < objects.count {
                i += 1
                if case let .pcb(ref) = objects[i].identity {
                    guard ref.slot >= low[Int(ref.kind.rawValue)], ref.slot <= high[Int(ref.kind.rawValue)], oldRefs.contains(objects[i].identity) else { continue }
                } else {
                    // ponytail: the dimensions' objects are found by this scan; index them in the lineage lists if boards need it.
                    guard !dimensions.isEmpty, oldRefs.contains(objects[i].identity) else { continue }
                }
                matched.append(i)
            }
        } }
        // Each such polygon's drawn objects before (one run on its layer, where its emission rank puts it: a binary search) and
        // after (none while it owns a live row, none once deleted); a polygon on a layer an inverted text composes is a full build.
        // A deleted or restored polygon owns no live row where it is dead (the delete takes its pieces): else a row live in both
        // versions would read its net.
        let copperSet = Set(board.copperLayers), poured = polygons.isEmpty ? [] : pouredPolygons(polygons, in: board)
        let restored = polygons.filter { old.polygons[PolygonID(board.document, $0)!] == nil }
        if !restored.isEmpty, !pouredPolygons(restored, in: old).isEmpty { return nil }
        var drawnPolygons: [PCBSceneObject] = []
        for slot in polygons.sorted() {
            let id = PolygonID(board.document, slot)!, live = board.polygons[id], row = live ?? old.polygons[id]!, layer = row.layer
            guard !knockouts.contains(.pcb(layer)), live != nil || !poured.contains(slot) else { return nil }
            let key = emissionRank(.polygon(slot), on: layer, of: old, copper: copperSet)
            previous.objects.withUnsafeBufferPointer { objects in
                var lo = 0, hi = objects.count
                while lo < hi { // the first object at or after the polygon's place
                    let mid = (lo + hi) / 2, raw = objects[mid].layer.rawValue
                    let before = raw != layer.rawValue ? raw < layer.rawValue : emissionRank(objects[mid].identity, on: layer, of: old, copper: copperSet) < key
                    if before { lo = mid + 1 } else { hi = mid }
                }
                while lo < objects.count, objects[lo].identity == .polygon(slot) { matched.append(lo); lo += 1 }
            }
            if live != nil, !row.isSplitPlane, !poured.contains(slot) { drawnPolygons += unpouredObjects(slot, in: board) }
        }
        if !polygons.isEmpty { matched.sort() }
        for object in matched.map({ previous.objects[$0] }) {
            guard !knockouts.contains(object.layer) else { return nil }
            shrinks = shrinks || object.geometry.boundsCorners.contains { $0.x <= b.minX || $0.x >= b.maxX || $0.y <= b.minY || $0.y >= b.maxY }
        }
        // Bounds before inverted text composition are not the objects' bounds.
        if shrinks, !previous.textKnockouts.isEmpty { return nil }
        var fresh = primitiveChanged ? build(board, text: previous.textContext, only: [.tracks: tracks.live, .arcs: arcs.live, .fills: fills.live, .pads: pads.live,
                                                                                     .vias: vias.live, .regions: regions.live, .shapeBasedRegions: shapeRegions.live, .texts: texts.live])
            : PCBScene(objects: [], semanticLayers: [], bounds: .empty, document: board.document)
        for dimension in dimensions { fresh.objects += dimensionObjects(dimension).objects }
        fresh.objects += drawnPolygons
        guard fresh.drillOnly.isEmpty, fresh.textKnockouts.isEmpty, !fresh.issues.contains(where: { $0.object.map(refs.contains) == true }) else { return nil }
        // Openings not drawn are one board-wide summary per layer kind, without an object: it may list a changed pad or via.
        // ponytail: any such summary refuses a pad or via patch; match the listed refs if those boards need the patch.
        let notDrawn = { (issue: SceneIssue) in issue.object == nil && issue.message.contains(" opening not drawn: ") }
        if !(pads.isEmpty && vias.isEmpty), previous.issues.contains(where: notDrawn) || fresh.issues.contains(where: notDrawn) { return nil }
        // The full build orders objects by layer, then as emitted, so a primitive's objects on one layer are one run: each run is
        // replaced by the primitive's new objects on that layer (a text's stroke count may change; none when it is removed), and a
        // primitive without objects on a layer before (an added one, a stroke text that gained its first line) gets a new run at the
        // place the full build gives it: found by a binary search over the emission order (`rank`), never a scan.
        struct Run: Hashable { let identity: SceneIdentity, layer: SceneLayer }
        let next = Dictionary(grouping: fresh.objects.filter { refs.contains($0.identity) }, by: { Run(identity: $0.identity, layer: $0.layer) })
        var runs: [(run: Run, range: Range<Int>)] = []
        for i in matched {
            let run = Run(identity: previous.objects[i].identity, layer: previous.objects[i].layer)
            if let last = runs.last, last.run == run, last.range.upperBound == i { runs[runs.count - 1].range = last.range.lowerBound..<i + 1 }
            else { runs.append((run, i..<i + 1)) }
        }
        // Each edit: the range it replaces in the previous scene (empty for a new run), the new objects and the run's emission rank.
        var edits = runs.map { (range: $0.range, objects: next[$0.run] ?? [], run: $0.run, rank: (UInt8(0), UInt32(0))) }
        let replaced = Set(runs.map(\.run))
        for (run, objects) in next where !replaced.contains(run) {
            guard let layer = run.layer.pcb, !knockouts.contains(run.layer) else { return nil }
            let key = emissionRank(run.identity, on: layer, of: board, copper: copperSet)
            var lo = 0, hi = previous.objects.count
            previous.objects.withUnsafeBufferPointer { objects in
                while lo < hi { // the first object after the new run: by layer id, then by emission rank within the layer
                    let mid = (lo + hi) / 2, raw = objects[mid].layer.rawValue
                    let after = raw != layer.rawValue ? raw > layer.rawValue : emissionRank(objects[mid].identity, on: layer, of: old, copper: copperSet) > key
                    if after { hi = mid } else { lo = mid + 1 }
                }
            }
            edits.append((lo..<lo, objects, run, key))
        }
        // Ascending as the renderer and the picker read runs: a new run at a replaced run's start goes before it, two new runs at
        // one place by layer, then rank (runs of one primitive on several layers share a place and a rank).
        edits.sort { ($0.range.lowerBound, $0.range.isEmpty ? 0 : 1, $0.run.layer.rawValue, $0.rank.0, $0.rank.1) < ($1.range.lowerBound, $1.range.isEmpty ? 0 : 1, $1.run.layer.rawValue, $1.rank.0, $1.rank.1) }
        var scene = previous
        // Never drop a read: a parameter a removed text read only rebuilds once more.
        scene.textReads.formUnion(fresh.textReads)
        // One pass instead of a replaceSubrange per edit (each shifted the whole tail): the ranges are sorted and disjoint, and an
        // empty range at a run's start sorts first, so appending in order gives what the reversed replaces gave.
        var spliced: [PCBSceneObject] = []
        spliced.reserveCapacity(previous.objects.count + edits.reduce(0) { $0 + $1.objects.count - $1.range.count })
        var at = 0
        for edit in edits {
            spliced.append(contentsOf: previous.objects[at..<edit.range.lowerBound]); spliced.append(contentsOf: edit.objects); at = edit.range.upperBound
            for object in edit.objects { for p in object.geometry.boundsCorners { scene.bounds.include(p) } }
        }
        spliced.append(contentsOf: previous.objects[at...])
        scene.objects = spliced
        // A layer's objects are one block: a new run on a layer without objects adds the layer, a removal emptying one drops it.
        func holdsObjects(_ layer: SceneLayer) -> Bool {
            var lo = 0, hi = scene.objects.count
            return scene.objects.withUnsafeBufferPointer { objects in
                while lo < hi { let mid = (lo + hi) / 2; if objects[mid].layer.rawValue < layer.rawValue { lo = mid + 1 } else { hi = mid } }
                return lo < objects.count && objects[lo].layer == layer
            }
        }
        for layer in Set(edits.map(\.run.layer)) where scene.layers.contains(layer) != holdsObjects(layer) {
            if scene.layers.contains(layer) { scene.layers.removeAll { $0 == layer } }
            else { scene.layers.insert(layer, at: scene.layers.firstIndex { $0.rawValue > layer.rawValue } ?? scene.layers.count) }
        }
        for s in texts.live + texts.removed { scene.strokeLines[PrimitiveRef(.texts, UInt32(s))] = fresh.strokeLines[PrimitiveRef(.texts, UInt32(s))] }
        if shrinks {
            // A removed extent on the edge: the bounds of every object and drill-only hole again, as `build` adds them.
            scene.bounds = .empty
            for object in scene.objects { for p in object.geometry.boundsCorners { scene.bounds.include(p) } }
            for object in scene.drillOnly {
                let c = object.holes[0].center, d = max(object.holes[0].size.x, object.holes[0].size.y) / 2
                scene.bounds.include(.init(x: c.x - d, y: c.y - d)); scene.bounds.include(.init(x: c.x + d, y: c.y + d))
            }
        }
        // Only a base whose lineage still describes its objects (the renderer checks the same of the scene it drew).
        let base = known
        let patchRuns = edits.map { (range: $0.range, count: $0.objects.count, layer: $0.run.layer, identity: $0.run.identity) }
        // The base's dimension list moved by the runs' size changes; a dimension run's indices are its new ones.
        var shifted: [Int]?
        if let list = base?.dimensionIndices {
            var out: [Int] = [], shift = 0, r = 0
            func flush(_ run: (range: Range<Int>, count: Int, layer: SceneLayer, identity: SceneIdentity)) {
                if case .dimension = run.identity { out += (run.range.lowerBound + shift)..<(run.range.lowerBound + shift + run.count) }
                shift += run.count - run.range.count
            }
            for i in list {
                while r < patchRuns.count, patchRuns[r].range.upperBound <= i { flush(patchRuns[r]); r += 1 }
                if r < patchRuns.count, patchRuns[r].range.contains(i) { continue }
                out.append(i + shift)
            }
            while r < patchRuns.count { flush(patchRuns[r]); r += 1 }
            shifted = out
        }
        scene.lineage = PCBSceneLineage(scene.objects, base: base, runs: patchRuns, changed: refs, dimensionIndices: shifted)
        return scene
    }
}

/// The pad's shape and corner radius on one layer slot (0 top, 31 bottom), resolved the way the scene draws it;
/// nil when the pad stack removes the layer. The `pads` dump reuses it for the top layer.
public func resolvedPadShape(_ r: Pad, stack: PadStack?, slot: Int, layer: PcbLayer, top: PcbLayer, bottom: PcbLayer) -> (shape: PadShape, radius: Double)? {
    var shape = r.stackMode == 0 ? r.top : layer == top ? r.top : layer == bottom ? r.bottom : r.middle
    var radius = 0.0
    if let stack {
        if slot < stack.removed.count,stack.removed[slot] { return nil }
        if r.stackMode == 2,slot > 0,slot <= stack.innerShape.count,slot <= stack.innerSizeX.count,slot <= stack.innerSizeY.count {
            shape = PadShape(shape:stack.innerShape[slot-1],sizeX:stack.innerSizeX[slot-1],sizeY:stack.innerSizeY[slot-1])
        }
        // Sub-block 6 @531 (ASCII OVERRIDEWITHV6_6SHAPES) gates the per-layer shape and radius; unset blocks hold defaults (N14:
        // TI's Altium Gerbers flash the main shape on all 4,397 such pads that differ).
        if stack.roundedRectangle {
            if slot < stack.alternativeShape.count,stack.alternativeShape[slot] != 0 { shape.shape = stack.alternativeShape[slot] }
            if slot < stack.cornerRadius.count { radius = Double(stack.cornerRadius[slot])/100*Double(min(shape.sizeX,shape.sizeY))/2 }
        }
        if let entry = stack.entries.last(where: { $0.layer == layer }) { shape = .init(shape:entry.shape,sizeX:entry.sizeX,sizeY:entry.sizeY); radius = Double(entry.cornerRadius)/100*Double(min(shape.sizeX,shape.sizeY))/2 }
        if shape.shape == 2 { radius = 0 } // Fastino's overridden shape-2/radius-50 pads have sharp native solder apertures (B67).
        else if stack.roundedRectangle && radius > 0 { shape.shape = 9 }
    }
    return (shape, radius)
}

extension SceneGeometry {
    public var boundsCorners: [ScenePoint] { boundsCorners(textAdvance: 1) }
    /// A non-octagonal pad's half extents along x and y (`a`: its rotation in radians).
    private static func padHalf(_ size: ScenePoint, _ a: Double, _ shape: UInt8, _ radius: Double) -> ScenePoint {
        let co = abs(cos(a)), si = abs(sin(a)), r = shape == 1 ? min(size.x,size.y)/2 : shape == 9 ? min(radius,min(size.x,size.y)/2) : 0
        return .init(x: (size.x/2-r)*co+(size.y/2-r)*si+r, y: (size.x/2-r)*si+(size.y/2-r)*co+r)
    }
    /// `boundsCorners` included into `bounds`, without building the list for tracks, arcs, plain pads and polygons (DF-971: the
    /// 283k shapes of a whole-board selection took 0.32 s in Debug; also `SceneHit.bounds`, for each object a rectangle tests).
    public func include(into bounds: inout SceneBounds) {
        func box(_ c: ScenePoint, _ x: Double, _ y: Double) { bounds.include(.init(x: c.x-x, y: c.y-y)); bounds.include(.init(x: c.x+x, y: c.y+y)) }
        switch self {
        case let .track(a, b, w): box(a, w/2, w/2); box(b, w/2, w/2)
        case let .arc(c, r, start, end, w):
            // `boundsCorners`' points: both ends and each quarter point the sweep passes.
            var sweep = (end-start).truncatingRemainder(dividingBy:360); if sweep <= 0 { sweep += 360 }
            func at(_ a: Double) { box(.init(x:c.x+r*cos(a * .pi/180),y:c.y+r*sin(a * .pi/180)), w/2, w/2) }
            at(start); at(end)
            var a = 0.0
            while a < 360 { var delta = (a-start).truncatingRemainder(dividingBy:360); if delta < 0 { delta += 360 }; if delta <= sweep { at(a) }; a += 90 }
        case let .pad(c, size, rotation, shape, radius) where shape != 3:
            let half = Self.padHalf(size, rotation * .pi/180, shape, radius)
            box(c, half.x, half.y)
        case let .polygon(contours, _):
            // `while` over buffers: Debug iterates arrays through generic witnesses.
            for contour in contours { contour.withUnsafeBufferPointer { points in var k = 0; while k < points.count { bounds.include(points[k]); k += 1 } } }
        default: for p in boundsCorners { bounds.include(p) }
        }
    }
    /// `textAdvance` is the assumed character width as a fraction of text height: 1 is the conservative scene estimate,
    /// about 0.62 fits proportional fonts for a tight selection highlight.
    public func boundsCorners(textAdvance: Double) -> [ScenePoint] {
        func box(_ c:ScenePoint,_ x:Double,_ y:Double) -> [ScenePoint] { [.init(x:c.x-x,y:c.y-y),.init(x:c.x+x,y:c.y+y)] }
        switch self {
        case let .track(a,b,w): return box(a,w/2,w/2)+box(b,w/2,w/2)
        case let .arc(c,r,start,end,w):
            var sweep = (end-start).truncatingRemainder(dividingBy:360); if sweep <= 0 { sweep += 360 }
            var angles = [start,end]
            for a in [0.0,90,180,270] { var delta = (a-start).truncatingRemainder(dividingBy:360); if delta < 0 { delta += 360 }; if delta <= sweep { angles.append(a) } }
            return angles.flatMap { a in box(.init(x:c.x+r*cos(a * .pi/180),y:c.y+r*sin(a * .pi/180)),w/2,w/2) }
        case let .pad(c,size,rotation,shape,radius):
            let a = rotation * .pi/180
            if shape == 3 {
                let cut = min(size.x,size.y)/4, x = size.x/2, y = size.y/2
                return [ScenePoint(x:-x+cut,y:-y),.init(x:x-cut,y:-y),.init(x:x,y:-y+cut),.init(x:x,y:y-cut),.init(x:x-cut,y:y),.init(x:-x+cut,y:y),.init(x:-x,y:y-cut),.init(x:-x,y:-y+cut)].map { .init(x:c.x+$0.x*cos(a)-$0.y*sin(a),y:c.y+$0.x*sin(a)+$0.y*cos(a)) }
            }
            let half = Self.padHalf(size, a, shape, radius)
            return box(c,half.x,half.y)
        case let .polygon(contours,_): return contours.flatMap { $0 }
        case let .image(image): return image.corners
        case let .text(t):
            let w = t.height * Double(t.text.count) * textAdvance, a = t.rotation * .pi/180
            let j = t.justification ?? 0, x = -w*Double(j % 3)/2, y = -t.height*Double(j / 3)/2
            return [ScenePoint(x:x,y:y),.init(x:x+w,y:y),.init(x:x,y:y+t.height),.init(x:x+w,y:y+t.height)].map { p in let x = t.mirrored ? -p.x : p.x; return .init(x:t.anchor.x+x*cos(a)-p.y*sin(a),y:t.anchor.y+x*sin(a)+p.y*cos(a)) }
        }
    }
}

extension PCBScene {
    /// `stopsWhenCancelled`: a cancelled task gets an empty scene early (a superseded derived build, never shown).
    /// `triangulates` false: a scene for the DRC alone, never drawn (pours without earcut meshes; `PCBSceneBuilder.build`).
    public init(_ board: Board, includeUnconnectedMidLayerPads: Bool = true, artwork: Bool = false, negativePlaneArtwork: Bool = false, stopsWhenCancelled: Bool = false, triangulates: Bool = true, text: PCBTextContext = .init()) { self = PCBSceneBuilder.build(board, text: text, includeUnconnectedMidLayerPads:includeUnconnectedMidLayerPads, artwork:artwork, negativePlaneArtwork:negativePlaneArtwork, stopsWhenCancelled:stopsWhenCancelled, triangulates:triangulates) }
    public init(board: Board) { self.init(board) }
    /// `board`'s scene from `previous`, the scene of `old` built with the default options (any `text`): the full build's scene,
    /// only the changed tracks, arcs, fills, pads, vias and texts built again. Nil when the change needs a full build.
    public init?(patching previous: PCBScene, from old: Board, to board: Board) {
        guard let scene = PCBSceneBuilder.patch(previous, from: old, to: board) else { return nil }
        self = scene
    }
}

/// One `PCBSceneBuilder.build` part's output.
struct SceneBuildPart: Sendable {
    var objects: [PCBSceneObject], issues: [SceneIssue], bounds: SceneBounds, drillOnly: [PCBSceneObject]
    var textKnockouts: [PrimitiveRef: PCBTextKnockout] = [:], strokeLines: [PrimitiveRef: [SceneText]] = [:]
    /// Mask openings built with the pads and vias part (`build`'s `run`), and their issues.
    var openings: [PCBSceneObject]?, maskIssues: [SceneIssue] = []
}
/// A region's stored contours, hashed and compared by their bytes (Debug hashed each point's fields through generic calls):
/// `ContourPoint` has no padding, so equal bytes are equal points.
struct StoredContours: Hashable {
    let rings: [ArraySlice<ContourPoint>]
    func hash(into hasher: inout Hasher) {
        hasher.combine(rings.count)
        for ring in rings { ring.withUnsafeBytes { hasher.combine(bytes: $0) } }
    }
    static func == (a: Self, b: Self) -> Bool {
        a.rings.count == b.rings.count && zip(a.rings, b.rings).allSatisfy { x, y in
            x.count == y.count && x.withUnsafeBytes { p in y.withUnsafeBytes { q in p.isEmpty || memcmp(p.baseAddress!, q.baseAddress!, p.count) == 0 } }
        }
    }
}
/// The parts of one build, filled from their threads; `all` is nil when one was cancelled.
final class SceneBuildParts: Sendable {
    private let parts: Mutex<[SceneBuildPart?]>
    init(_ count: Int) { parts = Mutex(Array(repeating: nil, count: count)) }
    func store(_ i: Int, _ part: SceneBuildPart?) { parts.withLock { $0[i] = part } }
    var all: [SceneBuildPart]? { parts.withLock { $0.contains { $0 == nil } ? nil : $0.map { $0! } } }
}
/// Set when the building task is cancelled, for the parts on other threads (no task of their own).
final class SceneBuildStop: Sendable { let flag = Atomic(false) }
/// Jobs taken in turn by GCD helpers and, in `finish`, by the waiting thread, which then waits only for jobs a thread is
/// running. Waiting on queued GCD work from Swift's cooperative threads deadlocks once they all wait and the work gets no
/// thread (full test run, 2026-11-04). Not `concurrentPerform`: an apply nested in it (the pour batches) gets width 1.
final class ClaimedJobs: Sendable {
    private let next = Mutex(0), running = DispatchGroup(), count: Int, job: @Sendable (Int) -> Void
    init(_ count: Int, helpers: Int, _ job: @escaping @Sendable (Int) -> Void) {
        self.count = count; self.job = job
        for _ in 0..<min(helpers, count) { DispatchQueue.global(qos: .userInitiated).async { self.drain() } }
    }
    /// Entered under the lock, so `finish` never misses a job claimed before it waits.
    private func claim() -> Int? { next.withLock { guard $0 < count else { return nil }; running.enter(); $0 += 1; return $0 - 1 } }
    private func drain() { while let i = claim() { job(i); running.leave() } }
    /// Runs the jobs nobody took, then waits for the running ones, calling `poll` every 5 ms.
    func finish(poll: () -> Void = {}) { drain(); while running.wait(timeout: .now() + .milliseconds(5)) == .timedOut { poll() } }
}

extension PCBDimension {
    /// What the board scene draws (identity `.dimension(slot)`): the lines as tracks, then the text; empty with the issue when the
    /// geometry cannot be drawn. The picker hit-tests the same shapes.
    var sceneGeometry: (geometry: [SceneGeometry], issue: String?) {
        guard SceneAngle.rotation(textAngle) != nil, textHeight > 0, textHeight.isFinite, textWidth > 0, textWidth.isFinite,
              lines.allSatisfy({ $0.width > 0 && $0.width.isFinite }) else { return ([], "Invalid PCB dimension geometry") }
        var geometry = lines.map { SceneGeometry.track(start: .init(x:$0.start.x,y:$0.start.y), end:.init(x:$0.end.x,y:$0.end.y), width:$0.width) }
        geometry.append(.text(.init(anchor:.init(x:textPosition.x,y:textPosition.y),height:textHeight,strokeWidth:textWidth,rotation:textAngle,mirrored:mirrored,kind:1,font:"Arial",text:text)))
        guard geometry.flatMap({ $0.boundsCorners }).allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) <= 0x1p50 && abs($0.y) <= 0x1p50 }) else {
            return ([], "Invalid PCB dimension coordinates")
        }
        return (geometry, nil)
    }
}

extension PCBScene {
    /// Polygon `slot`'s drawn outline (`PCBSceneBuilder.polygonOutline`, pcb-copper C2a): an unpoured polygon, a polygon edit's preview.
    public static func polygonOutline(_ slot: UInt32, in board: Board) -> [PCBSceneObject] { PCBSceneBuilder.polygonOutline(slot, in: board) }
    /// Polygon `slot`'s translucent fill then its outline (an unpoured polygon's drawing; a polygon edit's preview).
    public static func unpouredObjects(_ slot: UInt32, in board: Board) -> [PCBSceneObject] { PCBSceneBuilder.unpouredObjects(slot, in: board) }

    /// The scene objects of `refs` (tracks, arcs, fills, pads, vias, texts) on `board`, their mask openings and drill-only
    /// objects (a hole-only pad, a via with no land) included, as the full build draws them (`build(only:)`, as a patch rebuilds
    /// rows) except the rows `patch` itself refuses `build(only:)` for (a primitive mask, inverted texts): a move preview's rows
    /// on a fork, no full scene build.
    public static func objects(of refs: Set<PrimitiveRef>, in board: Board, text: PCBTextContext) -> [PCBSceneObject] {
        let built = PCBSceneBuilder.build(board, text: text, only: Dictionary(grouping: refs, by: \.kind).mapValues { $0.map { Int($0.slot) }.sorted() })
        return built.objects + built.drillOnly
    }
}
