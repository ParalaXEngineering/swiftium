import Foundation
import SwiftiumModel

/// Negative manufacturing apertures, not an inverted positive-copper preview.
enum PCBPlaneArtwork {
    enum Failure: Error { case unsupported(String) }

    /// Altium's default Power Plane Clearance (20 mil) and Power Plane Connect Style (relief, 4 entries, 20 mil
    /// expansion, 10 mil air gap and conductor width): used when no saved rule Swiftium can evaluate matches.
    static let defaultClearance = PCBPlaneRule(name:"PlaneClearance",isClearance:true,clearance:200_000)
    static let defaultConnection = PCBPlaneRule(name:"PlaneConnect",style:"Relief",expansion:200_000,airGap:100_000,conductorWidth:100_000,entries:4)

    /// The highest-priority enabled rule whose scope Swiftium evaluates and matches; rules with unknown queries or
    /// a second scope are skipped (an advanced PlaneConnect rule arrives as one `... and IsPad`/`IsVia` row per set).
    static func rule(_ board:Board, clearance:Bool, kind:PrimitiveKind, header:PrimitiveHeader) -> PCBPlaneRule {
        let rules = board.planeRules.enumerated().filter { $0.element.enabled && $0.element.isClearance == clearance }.sorted {
            $0.element.priority == $1.element.priority ? $0.offset < $1.offset : $0.element.priority < $1.element.priority
        }
        for (_,rule) in rules where rule.supported && rule.priority > 0 && rule.secondScope.caseInsensitiveCompare("All") == .orderedSame {
            if PCBMaskScope.matches(rule.scope,kind:kind,header:header,board:board) == true { return rule }
        }
        return clearance ? defaultClearance : defaultConnection
    }

    static func replacingLands(_ objects:[PCBSceneObject], board:Board, issues:inout [SceneIssue]) -> [PCBSceneObject] {
        var result = objects.filter { !($0.layer.rawValue & 0xFFFF0000 == 0x01010000 && ($0.identity.kind == .pads || $0.identity.kind == .vias)) }
        var reported = Set<String>()
        func issue(_ message:String) { if reported.insert(message).inserted { issues.append(.init(message:message)) } }
        // Manual per-object connection settings are not decoded (disputed ordinals): the plane rules decide.
        for text in board.planeIssues { issue(text) }
        var positions: [PcbLayer:Int] = [:]
        for id in board.layers.ids {
            let row = board.layers[id]!
            if let position = row.stackPosition { positions[row.layer] = position }
        }
        struct Hole { var id:PrimitiveRef; var header:PrimitiveHeader; var hole:SceneHole; var plated:Bool; var span:ClosedRange<Int>? }
        var holes: [Hole] = []
        for id in board.pads.ids {
            let p = board.pads[id]!
            guard p.holeSize > 0,!PCBPadDrill.isMechanical(p.header.layer) else { continue }
            let stack = p.stack.flatMap { Int($0) < board.padStacks.count ? board.padStacks[Int($0)] : nil }
            holes.append(.init(id:.init(.pads,id.slot),header:p.header,
                hole:.init(center:.init(x:Double(p.x),y:Double(p.y)),size:.init(x:Double(stack?.holeShape == 2 ? max(p.holeSize,stack!.slotLength) : p.holeSize),y:Double(p.holeSize)),rotation:p.rotation+(stack?.slotRotation ?? 0),shape:stack?.holeShape ?? 0),plated:p.plated))
        }
        for id in board.vias.ids {
            let p = board.vias[id]!
            guard p.holeSize > 0 else { continue }
            holes.append(.init(id:.init(.vias,id.slot),header:p.header,
                hole:.init(center:.init(x:Double(p.x),y:Double(p.y)),size:.init(x:Double(p.holeSize),y:Double(p.holeSize))),plated:true,span:PCBPadDrill.viaSpan(p){ positions[$0] }))
        }
        for layer in positions.keys.sorted(by: { $0.rawValue < $1.rawValue }) where layer.rawValue & 0xFFFF0000 == 0x01010000 {
            let plane = String(format:"0x%08X",layer.rawValue)
            // The same split boundaries (arcs as fine chords) as the 3D plane copper.
            let (regions,unresolved) = PCB3DStackBuilder.splitPlanes(board,layer)
            let layerNet: UInt32? = board.layers.ids.first { board.layers[$0]!.layer == layer }
                .flatMap { board.layers[$0]!.planeNetName }.flatMap { name in board.nets.ids.first { board.nets[$0]!.name == name }?.slot }
            if unresolved > 0 { issue("Split planes without a valid boundary ignored on plane \(plane): \(unresolved); their holes are cleared") }
            let nested = PCB3DStackBuilder.splitNesting(regions.map(\.0))
            for item in holes {
                // An unknown via span is through-stack (PCBPadDrill.viaSpan), so it reaches every plane.
                if let span = item.span {
                    guard let p = positions[layer],span.contains(p) else { continue }
                }
                let hole = item.hole
                // Owner: the innermost strictly nested split (FEDP), else the last saved split holding the center. A hole
                // outside every split (FWRS gaps), on a layer without splits and another or no layer net (`(No Net)`) is cleared like another net's.
                let containing = regions.indices.filter { SceneTriangulation.contains(hole.center,in:regions[$0].0) }
                let owner = PCB3DStackBuilder.splitOwner(containing,nested:nested)
                // An unsplit plane belongs to its saved layer net.
                let ownerNet = regions.isEmpty ? layerNet : owner.map { regions[$0].1 }
                // Connections are not clipped at split boundaries (Einsy/ clearances cross them unclipped).
                if item.plated, let net = item.header.net?.slot, ownerNet == net {
                    let connection = rule(board,clearance:false,kind:item.id.kind,header:item.header)
                    switch connection.style?.lowercased() {
                    case "direct": continue
                    case "noconnect": break
                    default:
                        let fallback = defaultConnection
                        let expansion = connection.expansion.flatMap { $0 >= 0 ? $0 : nil } ?? fallback.expansion!
                        let gap = connection.airGap.flatMap { $0 > 0 ? $0 : nil } ?? fallback.airGap!
                        let width = connection.conductorWidth.flatMap { $0 > 0 ? $0 : nil } ?? fallback.conductorWidth!
                        // The dialog offers 2 or 4 conductors; other saved counts draw 4.
                        if let entries = connection.entries, entries != 4, entries != 2 { issue("Plane thermals drawn with 4 entries: rule \(connection.name) sets \(entries)") }
                        if let geometries = try? thermal(hole:hole,expansion:Double(expansion),gap:Double(gap),width:Double(width),entries:connection.entries == 2 ? 2 : 4) {
                            result += geometries.map { .init(identity:item.id,layer:layer,net:item.header.net,geometry:$0) }
                        } else {
                            issue("Plane thermal not drawn: \(item.id) on plane \(plane) connects directly")
                        }
                        continue
                    }
                }
                let e = Double(rule(board,clearance:true,kind:item.id.kind,header:item.header).clearance.flatMap { $0 >= 0 ? $0 : nil } ?? defaultClearance.clearance!)
                // The clearance offsets the hole edge: a square hole clears a square with corners rounded to the clearance.
                result.append(.init(identity:item.id,layer:layer,net:item.header.net,
                    geometry:.pad(center:hole.center,size:.init(x:hole.size.x+2*e,y:hole.size.y+2*e),rotation:hole.rotation,shape:hole.shape == 1 ? 9 : 1,cornerRadius:hole.shape == 1 ? e : 0)))
            }
        }
        return result
    }

    /// `entries` 2 keeps the 45 and 225 degree spokes of the four (hole frame).
    static func thermal(hole:SceneHole,expansion:Double,gap:Double,width:Double,entries:Int = 4) throws -> [SceneGeometry] {
        guard [hole.center.x,hole.center.y,hole.size.x,hole.size.y,hole.rotation,expansion,gap,width].allSatisfy(\.isFinite),
              hole.size.y > 0,hole.size.x >= hole.size.y,expansion >= 0,gap > 0,width > 0,
              (hole.shape < 2 && hole.size.x == hole.size.y) || hole.shape == 2 else {
            throw Failure.unsupported("invalid thermal hole or dimensions")
        }
        if hole.size.x == hole.size.y && hole.shape != 1 {
            return try thermal(center:hole.center,holeRadius:hole.size.y/2,expansion:expansion,gap:gap,width:width,entries:entries)
        }
        let square = hole.shape == 1
        let inner = hole.size.y/2+expansion, outer = inner+gap, offset = (hole.size.x-hole.size.y)/2
        // A square hole: a square gap ring with spokes from the centre through its corners. Its spokes reach past the ring's
        // corners (outer*sqrt(2)), so no rounding sliver is left at a corner.
        let reach = square ? 2*outer : outer
        guard outer+offset <= 0x1p50,width <= 0x1p50 else { throw Failure.unsupported("thermal dimensions exceed precision envelope") }
        let count = ceil(.pi/(2*acos(max(-1,1-min(100,outer)/outer))))
        guard count.isFinite,count <= 4096 else { throw Failure.unsupported("thermal subdivision limit") }
        let steps = max(2,Int(count))
        var pieces: [[ScenePoint]] = [
            [.init(x:-offset,y:inner),.init(x:offset,y:inner),.init(x:offset,y:outer),.init(x:-offset,y:outer)],
            [.init(x:-offset,y:-outer),.init(x:offset,y:-outer),.init(x:offset,y:-inner),.init(x:-offset,y:-inner)]
        ]
        if square {
            pieces = [(1.0,0.0),(0,1),(-1,0),(0,-1)].map { c,s in
                [ScenePoint(x:-inner,y:inner),.init(x:inner,y:inner),.init(x:outer,y:outer),.init(x:-outer,y:outer)].map { .init(x:$0.x*c-$0.y*s,y:$0.x*s+$0.y*c) }
            }
        } else {
            for sign in [-1.0,1.0] {
                for i in 0..<steps {
                    let a = -.pi/2 + .pi*Double(i)/Double(steps), b = -.pi/2 + .pi*Double(i+1)/Double(steps)
                    pieces.append([(inner,a),(outer,a),(outer,b),(inner,b)].map { radius,angle in
                        .init(x:sign*(offset+radius*cos(angle)),y:radius*sin(angle))
                    })
                }
            }
        }
        // Finite spokes start at each cap centre; wide spokes can leave the middle side clearances.
        func clip(_ ring:[ScenePoint],_ distance:(ScenePoint)->Double) -> [ScenePoint] {
            guard let last = ring.last else { return [] }
            var result: [ScenePoint] = [], a = last, da = distance(last)
            for b in ring {
                let db = distance(b)
                if (da < 0) != (db < 0) {
                    let t = da/(da-db)
                    result.append(.init(x:a.x+(b.x-a.x)*t,y:a.y+(b.y-a.y)*t))
                }
                if db >= 0 { result.append(b) }
                a = b; da = db
            }
            return result
        }
        for sx in [-1.0,1.0] { for sy in [-1.0,1.0] where entries != 2 || sx == sy {
            let ux = sx/sqrt(2), uy = sy/sqrt(2)
            func along(_ p:ScenePoint) -> Double { (p.x-sx*offset)*ux+p.y*uy }
            func across(_ p:ScenePoint) -> Double { -(p.x-sx*offset)*uy+p.y*ux }
            let edges: [(ScenePoint)->Double] = [along,{ reach-along($0) },{ width/2-across($0) },{ width/2+across($0) }]
            pieces = pieces.flatMap { ring -> [[ScenePoint]] in
                var remaining = ring, outside: [[ScenePoint]] = []
                for edge in edges {
                    let part = clip(remaining,{ -edge($0) })
                    // Rounding slivers along a spoke edge (under one square tick) are not gaps.
                    if part.count >= 3,abs(SceneTriangulation.area(part)) > 1 { outside.append(part) }
                    remaining = clip(remaining,edge)
                    if remaining.count < 3 { break }
                }
                return outside
            }
        } }
        let angle = hole.rotation * .pi/180
        return try pieces.map { piece in
            let ring = piece.map { ScenePoint(x:hole.center.x+$0.x*cos(angle)-$0.y*sin(angle),y:hole.center.y+$0.x*sin(angle)+$0.y*cos(angle)) }
            return .polygon(contours:[ring],mesh:try SceneTriangulation.triangulate([ring]))
        }
    }

    /// Four annular quadrants cut by diagonal spokes; source output confirms a 45-degree spoke orientation. Two entries keep
    /// the 45 and 225 degree spokes (two half rings).
    static func thermal(center:ScenePoint,holeRadius:Double,expansion:Double,gap:Double,width:Double,entries:Int = 4) throws -> [SceneGeometry] {
        let inner = holeRadius+expansion, outer = inner+gap, half = width/2
        guard inner > 0,outer.isFinite,outer <= 0x1p50,half > 0 else { throw Failure.unsupported("invalid thermal dimensions") }
        // Spoke edges meet at (half,half) with four entries; two opposite spokes leave a chord at height half.
        let two = entries == 2, span = two ? Double.pi : .pi/2, corner = two ? half : half*sqrt(2)
        if corner >= outer { return [] }
        func arc(_ radius:Double,reverse:Bool) throws -> [ScenePoint] {
            let start = asin(half/radius),end = span-start
            let steps = max(1,Int(ceil((end-start)/(2*acos(max(-1,1-min(100,radius)/radius))))))
            guard steps <= 4096 else { throw Failure.unsupported("thermal subdivision limit") }
            return (0...steps).map { i in
                let t = start+(end-start)*Double(reverse ? steps-i : i)/Double(steps)
                return .init(x:radius*cos(t),y:radius*sin(t))
            }
        }
        let quadrant = try arc(outer,reverse:false) + (corner < inner ? arc(inner,reverse:true) : two ? [] : [.init(x:half,y:half)])
        return try (0..<(two ? 2 : 4)).map { index in
            let angle = 45 * .pi/180 + Double(index)*span
            let ring = quadrant.map { ScenePoint(x:center.x+$0.x*cos(angle)-$0.y*sin(angle),y:center.y+$0.x*sin(angle)+$0.y*cos(angle)) }
            return .polygon(contours:[ring],mesh:try SceneTriangulation.triangulate([ring]))
        }
    }
}
