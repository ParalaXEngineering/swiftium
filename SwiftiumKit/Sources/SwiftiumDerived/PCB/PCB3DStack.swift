import CoreText
import Foundation
import Synchronization
import SwiftiumModel

/// One GPU-ready stack vertex in local millimetres.
public struct PCB3DVertex: Sendable, Equatable {
    public var x, y, z: Float
    /// Stack row index (bottom = 0) whose explode offset moves this vertex.
    public var layer: UInt32
    /// Board net slot; `.max` for none.
    public var net: UInt32
    public init(x: Float, y: Float, z: Float, layer: UInt32, net: UInt32) { self.x = x; self.y = y; self.z = z; self.layer = layer; self.net = net }
}

/// The merged solids of one stack row. Faces carry no normals: renderers shade them flat from screen-space derivatives.
public struct PCB3DLayerMesh: Sendable {
    public var vertices: [PCB3DVertex] = []
    public var indices: [UInt32] = []
    /// Contiguous `indices` range of each primitive, for picking later.
    public var primitives: [(ref: PrimitiveRef, indices: Range<Int>)] = []
    public init() {}
    public var triangleCount: Int { indices.count / 3 }
}

/// One physical stack row with its assembled Z range (mm).
public struct PCB3DStackLayer: Sendable {
    public enum Kind: Sendable { case copper, plane, dielectric, prepreg, solderMask, overlay }
    public var name: String
    public var layer: PcbLayer
    public var kind: Kind
    public var low, high: Double
    /// Explode index, bottom row = 0.
    public var index: Int
    public var color: SceneColor
    public var mesh: PCB3DLayerMesh
}

/// Physical board material colours, shared by the Layer Stack view and the 3D board.
public enum PCBMaterialColor {
    public static let copper = SceneColor(red: 0.78, green: 0.47, blue: 0.20)
    public static let core = SceneColor(red: 0.80, green: 0.68, blue: 0.36)
    public static let prepreg = SceneColor(red: 0.90, green: 0.82, blue: 0.58, alpha: 0.8)
    public static let dielectric = SceneColor(red: 0.85, green: 0.75, blue: 0.47)
    public static let solderMask = SceneColor(red: 0.05, green: 0.40, blue: 0.18)
    public static let overlay = SceneColor(red: 0.96, green: 0.96, blue: 0.94)
    public static let paste = SceneColor(red: 0.72, green: 0.73, blue: 0.75)
    /// The solder mask is translucent so the copper under it shows, as on a real board (3D mask, 2D realistic mask tint).
    public static let maskAlpha: Float = 0.72
}

/// Vector board model from the layer stack: every copper primitive extruded to its row's copper thickness, dielectric slabs
/// with their drill holes, plated barrels spanning exactly their via span, mask with resolved openings, and silkscreen.
public enum PCB3DStackBuilder {
    public struct Result: Sendable {
        public var layers: [PCB3DStackLayer]
        public var barrels: PCB3DLayerMesh
        public var drillHoleCount: Int
        /// Z of the top surface (top solder mask, else outer copper); the bottom surface is Z 0.
        public var thickness: Double
        public var issues: [String]
    }
    static let scale = 0.00000254
    /// Plating between a finished plated hole and its drilled dielectric wall.
    static let platingTicks = 10_000.0
    static let silkMillimetres = 0.012

    struct Row { var name: String; var layer: PcbLayer; var kind: PCB3DParameters.StackLayer.Kind; var thickness: Double }
    struct Drill { var hole: SceneHole; var plated: Bool; var top, bottom: Int; var ref: PrimitiveRef; var net: UInt32 }

    /// `outline` in ticks (at least three points); local millimetres are relative to `origin`.
    /// `scene` is the board's shared scene with negative plane artwork (built when nil).
    public static func build(board: Board, scene: PCBScene? = nil, parameters: PCB3DParameters, outline: [ScenePoint], origin: ScenePoint) -> Result {
        var issues: [String] = []
        let rows = stackRows(board: board, parameters: parameters, issues: &issues)
        // Z from the bottom; overlays sit outside the masks, so the bottom surface is the lowest non-overlay row.
        var stacked = Array(repeating: 0.0, count: rows.count), z = 0.0
        for i in rows.indices.reversed() { stacked[i] = z; z += rows[i].thickness }
        let surface = rows.lastIndex { $0.kind != .overlay }.map { stacked[$0] } ?? 0
        let lows = stacked.map { $0 - surface }
        let top = rows.firstIndex { $0.kind != .overlay }.map { lows[$0] + rows[$0].thickness } ?? 0
        let scene = scene ?? PCBScene(board, negativePlaneArtwork: true)
        issues += scene.issues.map(\.message).filter { $0.localizedCaseInsensitiveContains("mask") || $0.hasPrefix("Plane ") }
        let copperRows = rows.indices.filter { rows[$0].kind == .signal || rows[$0].kind == .plane }
        var rowOf: [PcbLayer: Int] = [:]
        for i in copperRows { rowOf[rows[i].layer] = i }
        let drills = collectDrills(board: board, rowOf: rowOf, first: copperRows.first ?? 0, last: copperRows.last ?? 0, issues: &issues)
        let cutoutPolygons = parameters.cutouts.filter { $0.first?.count ?? 0 >= 3 }.map { $0.map { $0.map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) } } }
        let boardCuts = cutoutPolygons.flatMap(PolygonBoolean.wound)
        let cutBounds = cutoutPolygons.map { SceneTriangulation.ringBounds($0[0]) }
        let objects = Dictionary(grouping: scene.objects.indices) { scene.objects[$0].layer.pcb }
        let index = { @Sendable (row: Int) in UInt32(rows.count - 1 - row) }
        @Sendable func local(_ p: ScenePoint) -> (Float, Float) { (Float((p.x - origin.x) * scale), Float((p.y - origin.y) * scale)) }

        // Rows sharing a hole set (all through-hole boards) share one cap triangulation.
        @Sendable func holes(_ row: Int, plane: Bool) -> [Int] {
            drills.indices.filter { plane ? (drills[$0].top...drills[$0].bottom).contains(row) : drills[$0].top < row && row < drills[$0].bottom }
        }
        // Finished rings (copper, mask, planes) and drilled ones (dielectric: plating included); plated walls are the barrels.
        let finished = drills.map { ring($0.hole) }
        let drilled = drills.map { d -> [ScenePoint] in
            var hole = d.hole
            if d.plated { hole.size.x += 2 * platingTicks; hole.size.y += 2 * platingTicks }
            return ring(hole)
        }
        let barrelWalls = Set(drills.indices.filter { drills[$0].plated }.flatMap { [key(finished[$0]), key(drilled[$0])] })
        // Drills per 2.54 mm cell, for the copper primitives each one crosses.
        var grid: [SIMD2<Int>: [Int]] = [:]
        let boxes = finished.map(SceneTriangulation.ringBounds)
        for (i, b) in boxes.enumerated() { for cell in cells(b) { grid[cell, default: []].append(i) } }
        let drillGrid = grid
        @Sendable func crossing(_ b: SceneBounds, row: Int) -> [Int] {
            Set(cells(b).flatMap { drillGrid[$0] ?? [] }).sorted().filter { i in
                (drills[i].top...drills[i].bottom).contains(row) && boxes[i].minX <= b.maxX && b.minX <= boxes[i].maxX && boxes[i].minY <= b.maxY && b.minY <= boxes[i].maxY
            }
        }
        let dielectricRows = rows.indices.filter { [.core, .prepreg, .dielectric].contains(rows[$0].kind) }
        let holeSets = Dictionary(grouping: dielectricRows) { holes($0, plane: false) }
        let caps = Mutex<[[Int]: (mesh: SceneMesh, rings: [[ScenePoint]], issues: [String])]>([:])
        let keys = Array(holeSets.keys)
        DispatchQueue.concurrentPerform(iterations: keys.count) { i in
            let slab = slab([outline], boardCuts + keys[i].flatMap { PolygonBoolean.wound([drilled[$0]]) }, what: "dielectric")
            caps.withLock { $0[keys[i]] = slab }
        }
        let built = Mutex<[Int: (mesh: PCB3DLayerMesh, issues: [String])]>([:])
        DispatchQueue.concurrentPerform(iterations: rows.count) { r in
            let row = rows[r]
            var mesh = Mesh(low: lows[r], high: lows[r] + row.thickness, index: index(r), local: local)
            var notes: [String] = []
            // Openings and apertures with their islands and glyph counters, wound for a non-zero union (mask and plane rows only).
            func cutouts() -> [[ScenePoint]] { (objects[row.layer] ?? []).flatMap { cutout(scene.objects[$0].geometry).flatMap(PolygonBoolean.wound) } }
            switch row.kind {
            case .core, .prepreg, .dielectric:
                if let cap = caps.withLock({ $0[holes(r, plane: false)] }) {
                    mesh.solid(cap.mesh, walls: cap.rings.filter { !barrelWalls.contains(key($0)) }, oriented: true); notes += cap.issues
                }
            case .solderMask:
                // Only vias can be tented: component drills always open the mask.
                let cap = slab([outline], boardCuts + cutouts() + drills.indices.filter { drills[$0].ref.kind == .pads }.flatMap { PolygonBoolean.wound([finished[$0]]) }, what: row.name)
                mesh.solid(cap.mesh, walls: cap.rings, oriented: true); notes += cap.issues
            case .plane:
                // Each saved split plane is its own copper region with its own net; without any, the board outline (net unknown).
                let cut = boardCuts + cutouts() + holes(r, plane: true).flatMap { PolygonBoolean.wound([finished[$0]]) }
                let (planes, unresolved) = splitPlanes(board, row.layer)
                if unresolved > 0 { notes.append("\(row.name): \(unresolved) saved split planes without a valid boundary omitted.") }
                for (boundary, net) in planes.isEmpty && unresolved == 0 ? [(outline, UInt32.max)] : planes {
                    let cap = slab([boundary], cut, what: row.name)
                    mesh.net = net
                    mesh.solid(cap.mesh, walls: cap.rings.filter { !barrelWalls.contains(key($0)) }, oriented: true); notes += cap.issues
                }
                notes.append("\(row.name): plane copper is each saved split plane (else the board outline) minus negative apertures and drills.")
            case .signal, .overlay:
                var failed = 0
                for i in objects[row.layer] ?? [] {
                    let object = scene.objects[i]
                    // A polygon's selection outline (an unpoured polygon, pcb-copper C2a) is not copper.
                    if case .polygon = object.identity { continue }
                    let start = mesh.indexCount
                    mesh.net = object.net.map(\.slot) ?? .max
                    // Copper loses every drill of its span it overlaps (its own hole and foreign ones); silk is printed whole.
                    var b = SceneBounds.empty; for p in object.geometry.boundsCorners { b.include(p) }
                    let cuts = row.kind == .signal ? crossing(b, row: r) : []
                    let round = cuts.count == 1 && drills[cuts[0]].hole.shape == 0 && drills[cuts[0]].hole.size.x == drills[cuts[0]].hole.size.y
                    let throughCuts = cutoutPolygons.indices.filter { i in
                        let box = cutBounds[i]
                        return box.minX <= b.maxX && b.minX <= box.maxX && box.minY <= b.maxY && b.minY <= box.maxY
                    }.flatMap { PolygonBoolean.wound(cutoutPolygons[$0]) }
                    if throughCuts.isEmpty {
                        if !mesh.primitive(object.geometry, cuts: cuts.map { finished[$0] }, roundHole: round, bare: barrelWalls) { failed += 1 }
                    } else if !mesh.cut(cutout(object.geometry), cuts.flatMap { PolygonBoolean.wound([finished[$0]]) } + throughCuts, bare: barrelWalls, woundCuts: true) { failed += 1 }
                    if let ref = object.identity.pcb, mesh.indexCount > start { mesh.mesh.primitives.append((ref, start..<mesh.indexCount)) }
                }
                if failed > 0 { notes.append("\(row.name): \(failed) primitives without a valid 3D outline omitted (degenerate outlines, empty glyphs).") }
            case .paste: break
            }
            built.withLock { $0[r] = (mesh.mesh, notes) }
        }
        var layers: [PCB3DStackLayer] = []
        let results = built.withLock { $0 }
        for (r, row) in rows.enumerated() {
            guard let result = results[r] else { continue }
            issues += result.issues
            let kind: PCB3DStackLayer.Kind, color: SceneColor
            switch row.kind {
            case .signal: (kind, color) = (.copper, PCBMaterialColor.copper)
            case .plane: (kind, color) = (.plane, PCBMaterialColor.copper)
            case .prepreg: (kind, color) = (.prepreg, PCBMaterialColor.prepreg)
            case .solderMask: var mask = PCBMaterialColor.solderMask; mask.alpha = PCBMaterialColor.maskAlpha; (kind, color) = (.solderMask, mask)
            case .overlay: (kind, color) = (.overlay, PCBMaterialColor.overlay)
            case .core: (kind, color) = (.dielectric, PCBMaterialColor.core)
            default: (kind, color) = (.dielectric, PCBMaterialColor.dielectric)
            }
            layers.append(.init(name: row.name, layer: row.layer, kind: kind, low: lows[r], high: lows[r] + row.thickness, index: Int(index(r)), color: color, mesh: result.mesh))
        }
        // Barrels stretch with explode: the top ring follows the start row, the bottom ring the end row.
        var barrels = Mesh(low: 0, high: 0, index: 0, local: local)
        for drill in drills where drill.plated {
            let start = barrels.indexCount
            barrels.net = drill.net
            barrels.prism(ring(drill.hole), triangles: [], low: lows[drill.bottom], high: lows[drill.top] + rows[drill.top].thickness,
                          bottomIndex: index(drill.bottom), topIndex: index(drill.top))
            barrels.mesh.primitives.append((drill.ref, start..<barrels.indexCount))
        }
        if parameters.stack.contains(where: { $0.kind == .paste }) { issues.append("Paste layers are not modelled in 3D.") }
        issues.append("3D copper and silk are vector solids from the layer stack (arcs within 5 um chords, booleans in whole ticks). Stroke text uses stroke-font centrelines, TrueType text platform or embedded outlines; board cutouts use saved contours.")
        return Result(layers: layers, barrels: barrels.mesh, drillHoleCount: drills.count, thickness: top, issues: issues)
    }

    // MARK: Stack rows

    static func stackRows(board: Board, parameters: PCB3DParameters, issues: inout [String]) -> [Row] {
        func mm(_ ticks: Int64?) -> Double? { ticks.flatMap { $0 > 0 ? Double($0) * scale : nil } }
        var rows: [Row] = []
        var defaulted: [String] = []
        for layer in parameters.stack where layer.kind != .paste {
            let fallback: Double
            switch layer.kind {
            case .signal, .plane: fallback = 0.035
            case .solderMask: fallback = 0.02
            case .overlay: fallback = silkMillimetres
            default: fallback = 0.2
            }
            let thickness = layer.kind == .overlay ? silkMillimetres : mm(layer.thicknessTicks)
            if thickness == nil { defaulted.append(layer.name) }
            rows.append(.init(name: layer.name, layer: layer.layer, kind: layer.kind, thickness: thickness ?? fallback))
        }
        if !defaulted.isEmpty { issues.append("Stack rows without thickness use 35 um copper, 20 um mask and 0.2 mm dielectric: \(defaulted.joined(separator: ", ")).") }
        if rows.contains(where: { $0.kind == .signal || $0.kind == .plane }) { return rows }
        // No decoded stack: the board's copper order with assumed thicknesses filling the saved board thickness.
        var copper: [(PcbLayer, Int, String)] = []
        for id in board.layers.ids { let row = board.layers[id]!; if let position = row.stackPosition { copper.append((row.layer, position, row.name)) } }
        copper.sort { $0.1 < $1.1 }
        if copper.count < 2 { copper = [(PcbLayer(0x01000001), 0, "Top Layer"), (PcbLayer(0x0100FFFF), 1, "Bottom Layer")] }
        let total = mm(parameters.thicknessTicks) ?? 1.6
        let dielectric = max(0.01, (total - 0.035 * Double(copper.count) - 0.04) / Double(copper.count - 1))
        rows = [.init(name: "Top Overlay", layer: PcbLayer(0x01030006), kind: .overlay, thickness: silkMillimetres),
                .init(name: "Top Solder", layer: PcbLayer(0x0103000A), kind: .solderMask, thickness: 0.02)]
        for (i, layer) in copper.enumerated() {
            if i > 0 { rows.append(.init(name: "Dielectric \(i)", layer: PcbLayer(0x01040000 | UInt32(i)), kind: .core, thickness: dielectric)) }
            rows.append(.init(name: layer.2.isEmpty ? "Copper \(i + 1)" : layer.2, layer: layer.0, kind: .signal, thickness: 0.035))
        }
        rows += [.init(name: "Bottom Solder", layer: PcbLayer(0x0103000B), kind: .solderMask, thickness: 0.02),
                 .init(name: "Bottom Overlay", layer: PcbLayer(0x01030007), kind: .overlay, thickness: silkMillimetres)]
        issues.append("Layer stack unavailable: \(copper.count) copper layers of 35 um, 20 um masks and even dielectric for \(total.formatted()) mm assumed.")
        return rows
    }

    /// Physical holes; Multi-Layer pads span the whole copper stack, vias their saved start and end rows.
    static func collectDrills(board: Board, rowOf: [PcbLayer: Int], first: Int, last: Int, issues: inout [String]) -> [Drill] {
        var drills: [Drill] = [], seen: Set<String> = [], unsupported = 0, unknownSpan = 0, outOfRange = 0
        func add(_ hole: SceneHole, plated: Bool, span: (Int, Int), ref: PrimitiveRef, net: NetID?) {
            guard hole.size.x > 0, hole.size.y > 0 else { return }
            // Same envelope as the scene (2^50 ticks), checked before any integer conversion.
            guard [hole.center.x, hole.center.y].allSatisfy({ abs($0) <= 0x1p50 }), hole.size.x <= 0x1p40, hole.size.y <= 0x1p40 else { outOfRange += 1; return }
            guard let rotation = SceneAngle.rotation(hole.rotation), hole.shape <= 2 else { unsupported += 1; return }
            var hole = hole; hole.rotation = rotation
            // Stacked blind and buried vias share a position but not a span.
            let key = "\(hole.center.x),\(hole.center.y),\(hole.size.x),\(hole.size.y),\(hole.rotation),\(hole.shape),\(min(span.0, span.1)),\(max(span.0, span.1)),\(plated)"
            guard seen.insert(key).inserted else { return }
            drills.append(.init(hole: hole, plated: plated, top: min(span.0, span.1), bottom: max(span.0, span.1), ref: ref, net: net?.slot ?? .max))
        }
        for id in board.pads.ids {
            guard let pad = board.pads[id], pad.holeSize > 0 else { continue }
            if PCBPadDrill.isMechanical(pad.header.layer) { continue }
            let stack = pad.stack.flatMap { Int($0) < board.padStacks.count ? board.padStacks[Int($0)] : nil }
            add(.init(center: .init(x: Double(pad.x), y: Double(pad.y)),
                      size: .init(x: Double(stack?.holeShape == 2 ? max(pad.holeSize, stack!.slotLength) : pad.holeSize), y: Double(pad.holeSize)),
                      rotation: pad.rotation + (stack?.slotRotation ?? 0), shape: stack?.holeShape ?? 0),
                plated: pad.plated, span: (first, last), ref: .init(.pads, id.slot), net: pad.header.net)
        }
        for id in board.vias.ids {
            guard let via = board.vias[id], via.holeSize > 0 else { continue }
            var span = (first, last)
            if let r = PCBPadDrill.viaSpan(via, position: { rowOf[$0] }) { span = (r.lowerBound, r.upperBound) } else { unknownSpan += 1 }
            add(.init(center: .init(x: Double(via.x), y: Double(via.y)), size: .init(x: Double(via.holeSize), y: Double(via.holeSize))),
                plated: true, span: span, ref: .init(.vias, id.slot), net: via.header.net)
        }
        if unsupported > 0 { issues.append("\(unsupported) drills with unsupported shape or rotation omitted.") }
        if outOfRange > 0 { issues.append("\(outOfRange) drills outside the supported coordinate range omitted.") }
        if unknownSpan > 0 { issues.append("\(unknownSpan) vias reference layers outside the decoded stack; drawn through the whole board.") }
        return drills
    }

    /// Saved split planes on `layer` with their net slots, and how many have no usable boundary.
    static func splitPlanes(_ board: Board, _ layer: PcbLayer) -> (planes: [([ScenePoint], UInt32)], unresolved: Int) {
        var planes: [([ScenePoint], UInt32)] = [], unresolved = 0
        for plane in board.polygons.ids.compactMap({ board.polygons[$0] }) where plane.layer == layer && plane.isSplitPlane && !plane.shelved {
            let vertices = Array(board.shapeOutlines[plane.outline])
            var points = vertices.count < 3 ? [] : vertices.contains(where: \.isArc)
                ? PcbPour.outlineRing(vertices, tol: 100).map { ScenePoint(x: Double($0.x), y: Double($0.y)) } : vertices.map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
            if points.count > 1, points.first == points.last { points.removeLast() }
            if points.count >= 3, abs(SceneTriangulation.area(points)) > 0 { planes.append((points, plane.net?.slot ?? .max)) } else { unresolved += 1 }
        }
        return (planes, unresolved)
    }

    /// `nested[inner][outer]`: split `inner` lies inside split `outer`, complete boundaries checked (a concave split can cross
    /// another between vertices), over the rings of `splitPlanes` in its order.
    static func splitNesting(_ rings: [[ScenePoint]]) -> [[Bool]] {
        var nested = Array(repeating: Array(repeating: false, count: rings.count), count: rings.count)
        for inner in rings.indices {
            for outer in rings.indices where inner != outer && SceneTriangulation.contains(rings[inner][0], in: rings[outer]) {
                let a = rings[inner], b = rings[outer]
                let crosses = a.indices.contains { i in b.indices.contains { j in
                    let p = a[i], q = a[(i + 1) % a.count], r = b[j], s = b[(j + 1) % b.count]
                    return max(p.x, q.x) >= min(r.x, s.x) && max(r.x, s.x) >= min(p.x, q.x)
                        && max(p.y, q.y) >= min(r.y, s.y) && max(r.y, s.y) >= min(p.y, q.y)
                        && SceneTriangulation.intersects(p, q, r, s)
                } }
                if !crosses { nested[inner][outer] = true }
            }
        }
        return nested
    }

    /// The split owning a point, among the splits `containing` it (indices of `splitPlanes`, ascending): the innermost strictly
    /// nested one (FEDP), else the last saved one; nil outside every split. Matches native Gerbers. The plane artwork clears a hole by it; the DRC joins a barrel to the owner only.
    static func splitOwner(_ containing: [Int], nested: [[Bool]]) -> Int? {
        containing.first { a in containing.allSatisfy { b in a == b || nested[a][b] } } ?? containing.last
    }

    // MARK: Outlines

    /// Arcs are sampled to a 5 um chord error, at least two segments per quarter turn.
    static func segments(_ radius: Double, sweep: Double) -> Int {
        guard radius > 1_969 else { return 1 }
        return max(Int(ceil(sweep / (.pi / 4))), min(64, Int(ceil(sweep / (2 * acos(1 - 1_969 / radius))))))
    }

    /// Counter-clockwise rounded rectangle; a circle, track or obround slot when the radius is half the short side.
    static func roundedRect(_ c: ScenePoint, _ size: ScenePoint, _ degrees: Double, _ radius: Double) -> [ScenePoint] {
        let hx = size.x / 2, hy = size.y / 2, r = max(0, min(radius, min(hx, hy)))
        let n = r > 0 ? segments(r, sweep: .pi / 2) : 0
        var points: [ScenePoint] = []
        for (corner, (sx, sy)) in [(1.0, 1.0), (-1.0, 1.0), (-1.0, -1.0), (1.0, -1.0)].enumerated() {
            let cx = sx * (hx - r), cy = sy * (hy - r)
            if n == 0 { points.append(.init(x: sx * hx, y: sy * hy)); continue }
            for i in 0...n {
                let a = (Double(corner) + Double(i) / Double(n)) * .pi / 2
                let p = ScenePoint(x: cx + r * cos(a), y: cy + r * sin(a))
                if points.last != p { points.append(p) }
            }
        }
        if points.count > 1, points.first == points.last { points.removeLast() }
        let a = degrees * .pi / 180
        return points.map { .init(x: c.x + $0.x * cos(a) - $0.y * sin(a), y: c.y + $0.x * sin(a) + $0.y * cos(a)) }
    }

    static func ring(_ hole: SceneHole) -> [ScenePoint] {
        roundedRect(hole.center, hole.size, hole.rotation, hole.shape == 1 ? 0 : min(hole.size.x, hole.size.y) / 2)
    }

    static func padRing(_ c: ScenePoint, _ size: ScenePoint, _ rotation: Double, _ shape: UInt8, _ corner: Double) -> [ScenePoint] {
        if shape == 3 {
            let cut = min(size.x, size.y) / 4, x = size.x / 2, y = size.y / 2, a = rotation * .pi / 180
            return [ScenePoint(x: x, y: -y + cut), .init(x: x, y: y - cut), .init(x: x - cut, y: y), .init(x: -x + cut, y: y),
                    .init(x: -x, y: y - cut), .init(x: -x, y: -y + cut), .init(x: -x + cut, y: -y), .init(x: x - cut, y: -y)]
                .map { .init(x: c.x + $0.x * cos(a) - $0.y * sin(a), y: c.y + $0.x * sin(a) + $0.y * cos(a)) }
        }
        return roundedRect(c, size, rotation, shape == 1 ? min(size.x, size.y) / 2 : shape == 9 ? corner : 0)
    }

    static func trackRing(_ a: ScenePoint, _ b: ScenePoint, _ width: Double) -> [ScenePoint] {
        let length = hypot(b.x - a.x, b.y - a.y)
        return roundedRect(.init(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), .init(x: length + width, y: width),
                           atan2(b.y - a.y, b.x - a.x) * 180 / .pi, width / 2)
    }

    /// Arc band with round caps: outer arc, end cap, inner arc back, start cap; triangulated as a strip plus two cap fans.
    static func arcBand(_ c: ScenePoint, _ radius: Double, _ start: Double, _ end: Double, _ width: Double) -> (ring: [ScenePoint], triangles: [UInt32]) {
        let a0 = start * .pi / 180, sweep = (end - start) * .pi / 180, w = width / 2
        let k = segments(radius + w, sweep: sweep), m = max(2, segments(w, sweep: .pi))
        func at(_ r: Double, _ a: Double, _ o: ScenePoint = .init(x: 0, y: 0)) -> ScenePoint { .init(x: o.x + r * cos(a), y: o.y + r * sin(a)) }
        let angles = (0...k).map { a0 + sweep * Double($0) / Double(k) }
        let e0 = at(radius, a0, c), e1 = at(radius, angles[k], c)
        var ring = angles.map { at(radius + w, $0, c) }
        ring += (1..<m).map { at(w, angles[k] + .pi * Double($0) / Double(m), e1) }
        ring += angles.reversed().map { at(max(0, radius - w), $0, c) }
        ring += (1..<m).map { at(w, a0 + .pi + .pi * Double($0) / Double(m), e0) }
        let K = UInt32(k), M = UInt32(m)
        let inner = { (i: UInt32) in K + 1 + (M - 1) + (K - i) }
        var triangles: [UInt32] = []
        for i in 0..<K { triangles += [i, i + 1, inner(i + 1), i, inner(i + 1), inner(i)] }
        // End cap: outer end, cap points, inner end. Start cap: inner start, cap points, outer start.
        let end = [K] + (1..<M).map { K + $0 } + [inner(K)]
        let begin = [inner(0)] + (1..<M).map { inner(0) + $0 } + [0]
        for fan in [end, begin] { for j in 1..<fan.count - 1 { triangles += [fan[0], fan[j], fan[j + 1]] } }
        return (ring, triangles)
    }

    /// The polygons (`[outer] + holes`) a mask opening or plane aperture removes: polygon islands and glyph counters stay.
    static func cutout(_ geometry: SceneGeometry) -> [[[ScenePoint]]] {
        switch geometry {
        case let .pad(c, size, rotation, shape, corner): [[padRing(c, size, rotation, shape, corner)]]
        case let .track(a, b, width): [[trackRing(a, b, width)]]
        case let .arc(c, radius, start, end, width): [[arcBand(c, radius, start, end, width).ring]]
        // A coverage-fallback contour set (self-touching or nested) means even-odd fill.
        case let .polygon(contours, mesh): mesh.isCoverageFallback ? PolygonBoolean.run(.union, contours, evenOdd: true) ?? [] : [contours]
        case let .text(text): textPolygons(text)
        case .image: []
        }
    }

    /// Glyph outlines in ticks, grouped as `[outer] + holes`. PCB text has no justification or clip.
    static func textPolygons(_ text: SceneText) -> [[[ScenePoint]]] { text.outlinePolygons() }

    // MARK: Slabs

    /// A ring's whole-tick bounding box, the identity of a drill ring through a boolean.
    static func key(_ ring: [ScenePoint]) -> [Int] { let b = SceneTriangulation.ringBounds(ring); return [b.minX, b.minY, b.maxX, b.maxY].map { Int($0.rounded()) } }
    static func cells(_ b: SceneBounds) -> [SIMD2<Int>] {
        let size = 1_000_000.0
        guard !b.isEmpty, b.width / size < 4096, b.height / size < 4096 else { return [] }
        let x0 = Int((b.minX / size).rounded(.down)), x1 = Int((b.maxX / size).rounded(.down))
        let y0 = Int((b.minY / size).rounded(.down)), y1 = Int((b.maxY / size).rounded(.down))
        return (x0...x1).flatMap { x in (y0...y1).map { SIMD2(x, $0) } }
    }

    /// `region` (one polygon) minus the union of `cut` (rings wound for non-zero fill), triangulated, with every boundary ring wound outward.
    static func slab(_ region: [[ScenePoint]], _ cut: [[ScenePoint]], what: String) -> (mesh: SceneMesh, rings: [[ScenePoint]], issues: [String]) {
        var issues: [String] = [], failed = 0
        let polygons = PolygonBoolean.run(.difference, PolygonBoolean.wound(region), cut) ?? {
            issues.append("\(what): polygon boolean failed; drawn without its holes.")
            return [region]
        }()
        let mesh = SceneTriangulation.fill(polygons, failed: &failed)
        if failed > 0 { issues.append("\(what): \(failed) pieces could not be triangulated and are omitted.") }
        return (mesh, polygons.flatMap(PolygonBoolean.wound), issues)
    }

    // MARK: Mesh assembly

    struct Mesh {
        var mesh = PCB3DLayerMesh()
        let low, high: Double
        let index: UInt32
        let local: @Sendable (ScenePoint) -> (Float, Float)
        var net = UInt32.max
        var indexCount: Int { mesh.indices.count }
        init(low: Double, high: Double, index: UInt32, local: @escaping @Sendable (ScenePoint) -> (Float, Float)) {
            self.low = low; self.high = high; self.index = index; self.local = local
        }

        /// Shared-vertex prism: `triangles` index `ring`; walls join consecutive points of each closed range in `rings` (default: all).
        mutating func prism(_ ring: [ScenePoint], triangles: [UInt32], rings: [Range<UInt32>]? = nil, low: Double? = nil, high: Double? = nil, bottomIndex: UInt32? = nil, topIndex: UInt32? = nil) {
            guard ring.count >= 3 else { return }
            let base = UInt32(mesh.vertices.count), n = UInt32(ring.count)
            let z0 = Float(low ?? self.low), z1 = Float(high ?? self.high)
            for p in ring { let (x, y) = local(p); mesh.vertices.append(.init(x: x, y: y, z: z0, layer: bottomIndex ?? index, net: net)) }
            for p in ring { let (x, y) = local(p); mesh.vertices.append(.init(x: x, y: y, z: z1, layer: topIndex ?? index, net: net)) }
            for i in stride(from: 0, to: triangles.count, by: 3) {
                mesh.indices += [base + triangles[i], base + triangles[i + 2], base + triangles[i + 1]]
                mesh.indices += [base + n + triangles[i], base + n + triangles[i + 1], base + n + triangles[i + 2]]
            }
            for r in rings ?? [0..<n] {
                for i in r { let j = i + 1 == r.upperBound ? r.lowerBound : i + 1; mesh.indices += [base + i, base + j, base + n + j, base + i, base + n + j, base + n + i] }
            }
        }

        /// Separate cap and wall vertices, for triangulations whose vertices are not the wall rings.
        /// `walls` is the outer ring then holes, or (`oriented`) rings already wound outer counter-clockwise, holes clockwise; faces are wound outward.
        mutating func solid(_ cap: SceneMesh, walls: [[ScenePoint]], oriented: Bool = false) {
            let base = UInt32(mesh.vertices.count), n = UInt32(cap.vertices.count)
            for z in [low, high] { for p in cap.vertices { let (x, y) = local(p); mesh.vertices.append(.init(x: x, y: y, z: Float(z), layer: index, net: net)) } }
            for i in stride(from: 0, to: cap.indices.count, by: 3) {
                var (a, b, c) = (cap.indices[i], cap.indices[i + 1], cap.indices[i + 2])
                if SceneTriangulation.cross(cap.vertices[Int(a)], cap.vertices[Int(b)], cap.vertices[Int(c)]) < 0 { swap(&b, &c) }
                mesh.indices += [base + a, base + c, base + b, base + n + a, base + n + b, base + n + c]
            }
            for (i, ring) in walls.enumerated() { prism(oriented || (SceneTriangulation.area(ring) > 0) == (i == 0) ? ring : ring.reversed(), triangles: []) }
        }

        static func fan(_ count: Int) -> [UInt32] { count < 3 ? [] : (1..<UInt32(count - 1)).flatMap { [0, $0, $0 + 1] } }

        /// Extrudes one scene primitive minus `cuts` (drill rings it overlaps); false when nothing valid remains of a non-empty outline.
        /// Boundary rings whose key is in `bare` get no wall (a barrel stands there).
        /// `roundHole`: the single cut is a round drill (ring sampled from a circle).
        mutating func primitive(_ geometry: SceneGeometry, cuts: [[ScenePoint]], roundHole: Bool = false, bare: Set<[Int]>) -> Bool {
            switch geometry {
            case let .track(a, b, width):
                let ring = trackRing(a, b, width)
                guard cuts.isEmpty else { return cut([[ring]], cuts, bare: bare) }
                prism(ring, triangles: Self.fan(ring.count))
            case let .arc(c, radius, start, end, width):
                let band = arcBand(c, radius, start, end, width)
                guard cuts.isEmpty else { return cut([[band.ring]], cuts, bare: bare) }
                prism(band.ring, triangles: band.triangles)
            case let .pad(c, size, rotation, shape, corner):
                let ring = padRing(c, size, rotation, shape, corner)
                if cuts.isEmpty { prism(ring, triangles: Self.fan(ring.count)); return true }
                // Round pad around its own concentric round hole: a strip between two equally sampled circles; the barrel is the hole wall.
                let hole = SceneTriangulation.ringBounds(cuts[0])
                if roundHole, shape == 1, size.x == size.y, hole.center == c, hole.width < size.x {
                    let n = max(ring.count, cuts[0].count), outer = roundedRectSamples(c, size.x / 2, n), inner = roundedRectSamples(c, hole.width / 2, n)
                    let k = UInt32(n)
                    prism(outer + inner, triangles: (0..<k).flatMap { i in [i, (i + 1) % k, k + (i + 1) % k, i, k + (i + 1) % k, k + i] }, rings: [0..<k])
                    return true
                }
                return cut([[ring]], cuts, bare: bare)
            case let .polygon(contours, polygon):
                if !polygon.isCoverageFallback, !polygon.indices.isEmpty, cuts.isEmpty { solid(polygon, walls: contours); return true }
                // Self-touching contours resolve under even-odd fill.
                let rings = polygon.isCoverageFallback ? (PolygonBoolean.run(.union, contours, evenOdd: true) ?? []) : [contours]
                // No drill reaches the pour when the boolean keeps its rings and adds no vertex: keep its cached triangulation.
                if !polygon.isCoverageFallback, !polygon.indices.isEmpty, let result = PolygonBoolean.run(.difference, rings.flatMap(PolygonBoolean.wound), cuts.flatMap { PolygonBoolean.wound([$0]) }),
                   result.reduce(0, { $0 + $1.count }) == contours.count {
                    let original = Set(contours.joined().map { SIMD2(Int64($0.x.rounded()), Int64($0.y.rounded())) })
                    if result.joined().joined().allSatisfy({ original.contains(SIMD2(Int64($0.x), Int64($0.y))) }) { solid(polygon, walls: contours); return true }
                }
                return cut(rings, cuts, bare: bare)
            case let .text(text):
                let polygons = textPolygons(text)
                if polygons.isEmpty { return text.text.allSatisfy(\.isWhitespace) }
                if cuts.isEmpty, polygons.allSatisfy({ (try? SceneTriangulation.triangulate($0)) != nil }) {
                    for rings in polygons { solid(try! SceneTriangulation.triangulate(rings), walls: rings) }
                    return true
                }
                return cut(polygons, cuts, bare: bare)
            case .image: return false
            }
            return true
        }

        /// Union of `polygons` minus the union of `cuts`, triangulated with its boundary walls.
        mutating func cut(_ polygons: [[[ScenePoint]]], _ cuts: [[ScenePoint]], bare: Set<[Int]>, woundCuts: Bool = false) -> Bool {
            let subject = polygons.flatMap(PolygonBoolean.wound)
            guard let result = cuts.isEmpty ? PolygonBoolean.run(.union, subject) : PolygonBoolean.run(.difference, subject, woundCuts ? cuts : cuts.flatMap { PolygonBoolean.wound([$0]) }) else { return false }
            guard !result.isEmpty else { return true } // drilled away entirely
            var failed = 0
            let mesh = SceneTriangulation.fill(result, failed: &failed)
            solid(mesh, walls: result.flatMap(PolygonBoolean.wound).filter { !bare.contains(key($0)) }, oriented: true)
            return !mesh.indices.isEmpty
        }

        /// `n` points on a circle, so concentric rings pair up for a strip.
        private func roundedRectSamples(_ c: ScenePoint, _ r: Double, _ n: Int) -> [ScenePoint] {
            (0..<n).map { i in let a = 2 * Double.pi * Double(i) / Double(n); return .init(x: c.x + r * cos(a), y: c.y + r * sin(a)) }
        }
    }
}
