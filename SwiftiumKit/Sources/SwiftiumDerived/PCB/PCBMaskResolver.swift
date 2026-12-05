import Foundation
import SwiftiumModel

/// Deliberately bounded query subset; nil for unknown syntax (`maskRule` then skips the rule).
enum PCBMaskScope {
    static func matches(_ expression: String, kind: PrimitiveKind, header: PrimitiveHeader, board: Board, recursion: Int = 0) -> Bool? {
        guard recursion < 64, expression.utf8.count <= 4096 else { return nil }
        let s = expression.trimmingCharacters(in:.whitespacesAndNewlines)
        var depth = 0, quoted = false, split: (Range<String.Index>, Bool)?
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "'" { quoted.toggle() }
            if !quoted {
                if c == "(" { depth += 1 }; if c == ")" { depth -= 1 }
                if depth < 0 { return nil }
                if depth == 0 {
                    for (token, isOr) in [(" or ",true),(" and ",false)] where s[i...].prefix(token.count).lowercased() == token {
                        if split == nil || isOr { split = (i..<s.index(i,offsetBy:token.count),isOr) }
                    }
                }
            }
            i = s.index(after:i)
        }
        guard !quoted,depth == 0 else { return nil }
        if let (range,isOr) = split {
            let a = matches(String(s[..<range.lowerBound]),kind:kind,header:header,board:board,recursion:recursion+1)
            let b = matches(String(s[range.upperBound...]),kind:kind,header:header,board:board,recursion:recursion+1)
            if isOr, a == true || b == true { return true }
            if !isOr, a == false || b == false { return false }
            guard let a,let b else { return nil }; return isOr ? a || b : a && b
        }
        if s.hasPrefix("("),s.hasSuffix(")") { return matches(String(s.dropFirst().dropLast()),kind:kind,header:header,board:board,recursion:recursion+1) }
        let lower = s.lowercased()
        if lower.hasPrefix("not ") { return matches(String(s.dropFirst(4)),kind:kind,header:header,board:board,recursion:recursion+1).map { !$0 } }
        switch lower { case "all": return true; case "false": return false; case "ispad": return kind == .pads; case "isvia": return kind == .vias
        case "inpadclass('all pads')": return kind == .pads  // built-in pad superclass: all pads, no vias; other pad classes stay unknown
        default: break }
        for function in ["innet", "incomponent"] {
            let prefix = function + "('"
            if lower.hasPrefix(prefix),s.hasSuffix("')") {
                let name = String(s.dropFirst(prefix.count).dropLast(2))
                guard !name.contains("'") else { return nil }
                let actual = function == "innet" ? header.net.flatMap { board.nets[$0]?.name } : header.component.flatMap { board.components[$0]?.designator }
                return actual?.caseInsensitiveCompare(name) == .orderedSame
            }
        }
        return nil
    }
}

extension Board {
    /// Enabled mask rules, highest priority (1) first, ties in file order.
    var orderedMaskRules: [PCBMaskRule] {
        maskRules.enumerated().filter { $0.element.enabled }.sorted {
            $0.element.priority == $1.element.priority ? $0.offset < $1.offset : $0.element.priority < $1.element.priority
        }.map(\.element)
    }
    /// The rule a pad, via or primitive in Rule mode takes (editor-ux G2): the first of `rules` (`orderedMaskRules`) whose
    /// scope matches, nil when none does. A rule whose priority, scope or parameters are outside the parsed subset is skipped,
    /// so the next matching one (last, the Settings default of `withMaskDefaults`) applies.
    public func maskRule(paste: Bool, kind: PrimitiveKind, header: PrimitiveHeader, rules: [PCBMaskRule]? = nil) -> PCBMaskRule? {
        (rules ?? orderedMaskRules).first { rule in
            rule.paste == paste && rule.priority > 0 && rule.expansion != nil && rule.secondScope.caseInsensitiveCompare("All") == .orderedSame &&
                PCBMaskScope.matches(rule.scope, kind: kind, header: header, board: self) == true
        }
    }
    /// The Settings defaults (editor-ux G2, G6) as the last rules, scope All: what a pad in Rule mode takes where no rule of the
    /// document applies (a footprint library has none). Their priority, `Int.max`, marks them.
    public func withMaskDefaults(solder: Int64, paste: Int64) -> Board {
        var board = self
        board.maskRules += [.init(paste: false, name: "Default", priority: .max, expansion: solder), .init(paste: true, name: "Default", priority: .max, expansion: paste)]
        return board
    }
}

extension PCBMaskSettings {
    /// Altium custom mode is Manual plus the saved sentinel, not side-table presence.
    func customActive(paste: Bool) -> Bool {
        (paste ? pasteMode : solderMode) == 2 && (paste ? self.paste : solder) <= -999_989_999
    }
}

extension PCBSceneBuilder {
    /// `pads`: only these pad slots' custom and hole-based openings (a patch's `build(only:)`; the others' are dropped). That only
    /// leaves out other pads' issues, so a patched pad's own issues, which make `patch` fall back, are never hidden by them.
    static func maskObjects(_ board: Board, copper: [PCBSceneObject], pads only: [Int]? = nil, issues: inout [SceneIssue]) -> [PCBSceneObject] {
        var result: [PCBSceneObject] = []
        let padIDs = only.map { $0.filter(board.pads.isLive).compactMap { PadID(board.document, UInt32($0)) } } ?? Array(board.pads.ids)
        var reported = Set<String>()
        // Openings with no sensible geometry (invalid rotation, outside the coordinate range, no rule): one warning per layer kind.
        var notDrawn: [Bool: Set<PrimitiveRef>] = [:]
        func skip(_ ref: PrimitiveRef, _ paste: Bool) { notDrawn[paste, default: []].insert(ref) }
        func issue(_ text:String,_ object:PrimitiveRef? = nil) {
            if reported.insert(text).inserted { issues.append(.init(message:text,object:object)) }
        }
        for text in board.maskIssues { issue(text) }
        let rules = board.orderedMaskRules
        // Through the buffer: an element read from the array copies the whole object in Debug (a large board has 805k).
        var candidates: [(object: PCBSceneObject, holeOnly: Bool)] = []
        copper.withUnsafeBufferPointer { objects in
            var i = -1 // `while`: Debug iterates a range through generic witnesses
            while i + 1 < objects.count {
                i += 1
                guard objects[i].identity.kind == .pads || objects[i].identity.kind == .vias, [0x01000001,0x0100FFFF].contains(objects[i].layer.rawValue) else { continue }
                candidates.append((objects[i], false))
            }
        }
        let present = Dictionary(grouping:candidates,by: { $0.object.layer }).mapValues { Set($0.map { $0.object.identity }) }
        // Altium custom mode (Manual plus the sentinel) replaces the expansion with the saved shape on its layer, on the sides the
        // pad occupies. Without an entry the sentinel is a huge negative expansion: no opening (TI paste); an empty entry also opens
        // nothing (FBUNNY's opposite-side paste).
        for id in padIDs {
            guard let custom = board.customMaskShapes[id.slot] else { continue }
            let pad = board.pads[id]!, identity = PrimitiveRef(.pads, id.slot)
            for entry in custom {
                let paste = entry.layer.rawValue <= 0x01030009
                guard pad.mask?.customActive(paste: paste) == true, entry.sizeX > 0, entry.sizeY > 0 else { continue }
                let side = PcbLayer([0x01030008, 0x0103000A].contains(entry.layer.rawValue) ? 0x01000001 : 0x0100FFFF)
                guard pad.header.layer == side || pad.header.layer.rawValue == 0x0103000F else { continue }
                if !paste, pad.header.flags & (side.rawValue == 0x0100FFFF ? 0x40 : 0x20) != 0 { continue } // tented on this side
                // Artwork filtering (keep-outs/shelved pours) is already applied to the source scene.
                if present[.pcb(side)]?.contains(.pcb(identity)) != true,
                   pad.header.flags & 0x0200 != 0 || pad.header.polygon.flatMap({ board.polygons[$0]?.shelved }) == true { continue }
                guard let angle = SceneAngle.rotation(pad.rotation) else { skip(identity, paste); continue }
                let size = ScenePoint(x: Double(entry.sizeX), y: Double(entry.sizeY))
                let geometry = SceneGeometry.pad(center: .init(x: Double(pad.x), y: Double(pad.y)), size: size,
                    rotation: angle, shape: entry.shape, cornerRadius: min(size.x, size.y) * Double(entry.cornerRadius) / 200)
                guard inMaskRange(geometry) else { skip(identity, paste); continue }
                result.append(.init(identity: identity, layer: entry.layer, net: pad.header.net, geometry: geometry))
            }
        }
        let holeRule = rules.contains { !$0.paste && $0.fromHole }
        // Hole-based openings belong to the physical pad, even when its outer copper is absent.
        for id in padIDs {
            let row = board.pads[id]!
            let identity = PrimitiveRef(.pads,id.slot)
            let zeroLand = [row.top,row.middle,row.bottom].allSatisfy { $0.sizeX == 0 && $0.sizeY == 0 }
            guard row.holeSize > 0, row.mask?.fromHole == true || holeRule || zeroLand else { continue }
            guard row.header.flags & 0x0200 == 0, row.header.polygon.flatMap({ board.polygons[$0]?.shelved }) != true else { continue }
            let layers = [PcbLayer(0x01000001),PcbLayer(0x0100FFFF)].filter {
                (row.header.layer == $0 || row.header.layer.rawValue == 0x0103000F) && present[.pcb($0)]?.contains(.pcb(identity)) != true
            }
            guard !layers.isEmpty else { continue }
            let stack = row.stack.flatMap { Int($0) < board.padStacks.count ? board.padStacks[Int($0)] : nil }
            let shape = stack?.holeShape ?? 0
            guard shape <= 2, let angle = SceneAngle.rotation(row.rotation + (stack?.slotRotation ?? 0)) else { skip(identity, false); continue }
            let center = ScenePoint(x:Double(row.x),y:Double(row.y))
            let hole = SceneHole(center:center,size:.init(x:Double(shape == 2 ? max(row.holeSize,stack!.slotLength) : row.holeSize),y:Double(row.holeSize)),rotation:angle,shape:shape)
            for layer in layers {
                candidates.append((.init(identity:identity,layer:layer,net:row.header.net,
                    geometry:.pad(center:center,size:.init(x:0,y:0),rotation:0,shape:1,cornerRadius:0),holes:[hole]),true))
            }
        }
        for (object,holeOnly) in candidates {
            let via = object.identity.kind == .vias, bottom = object.layer.rawValue == 0x0100FFFF
            guard let identity = object.identity.pcb else { continue }
            let slot = Int(identity.slot)
            let header: PrimitiveHeader, settings: PCBMaskSettings?, through: Bool
            var zeroLand = false
            if via {
                let row = board.vias.columns.row(at:slot,document:board.document)
                header = row.header; settings = row.mask; through = true
            } else {
                let row = board.pads.columns.row(at:slot,document:board.document)
                header = row.header; settings = row.mask; through = header.layer.rawValue == 0x0103000F || row.holeSize > 0 // paste: pads without a hole
                zeroLand = [row.top,row.middle,row.bottom].allSatisfy { $0.sizeX == 0 && $0.sizeY == 0 }
            }
            guard settings != nil || !rules.isEmpty else { continue }
            for paste in [false,true] {
                if paste && through { continue }
                let layer = PcbLayer(paste ? (bottom ? 0x01030009 : 0x01030008) : (bottom ? 0x0103000B : 0x0103000A))
                if !via, settings?.customActive(paste: paste) == true { continue } // its custom shapes, above
                if !paste, header.flags & (bottom ? 0x40 : 0x20) != 0 { continue }
                var expansion: Int64?, fromHole = !paste && settings?.fromHole == true
                // Mode 2 is Manual; 0, 1 and unknown modes take the rule.
                if (paste ? settings?.pasteMode : settings?.solderMode) == 2, let settings {
                    // Vias6 @241 set: the bottom opening uses @242 (Einsy, Altium 26.1.1: 106 vias, top 10 mil from hole, bottom 0);
                    // clear: the top value (@242 equals @54 in every corpus via).
                    expansion = paste ? settings.paste : (bottom && settings.linked == true ? settings.bottomSolder ?? settings.solder : settings.solder)
                } else if let rule = board.maskRule(paste:paste,kind:identity.kind,header:header,rules:rules) {
                    if !paste,via,(bottom ? rule.tentBottom : rule.tentTop) { continue }
                    expansion = rule.expansion; fromHole = fromHole || (!paste && rule.fromHole)
                }
                if holeOnly && !fromHole && !zeroLand { continue }
                guard let expansion else { skip(identity, paste); continue }
                var square: Double?
                // A 0 x 0 land opens land 0 + 2 x expansion, not the hole or cached value: FURUP, OpenRex J6/J15/J16 (B68, B93);
                // a rounded-rectangle stack (alternative shape 9 everywhere) opens a pad-rotated square, OpenRex's ROUNDEDRECT.
                if zeroLand && !fromHole {
                    let row = board.pads.columns.row(at:slot,document:board.document)
                    if let index = row.stack, Int(index) < board.padStacks.count, board.padStacks[Int(index)].roundedRectangle,
                       board.padStacks[Int(index)].alternativeShape.allSatisfy({ $0 == 9 }) {
                        guard let angle = SceneAngle.rotation(row.rotation) else { skip(identity, paste); continue }
                        square = angle
                    }
                }
                guard case let .pad(center,size,rotation,shape,radius) = object.geometry else { continue }
                var c = center, base = size, angle = rotation, form = shape, corner = radius
                if fromHole, let hole = object.holes.first { // a pad without a hole opens from its land
                    c = hole.center; base = hole.size; angle = hole.rotation; form = hole.shape == 1 ? 2 : 1; corner = 0
                }
                if let square { angle = square; form = 2 } // a 0 x 0 rounded rectangle keeps radius 0: native ROUNDEDRECT, corner circles 0
                let e = Double(expansion), expanded = ScenePoint(x:base.x+2*e,y:base.y+2*e)
                if expanded.x <= 0 || expanded.y <= 0 { continue } // a negative expansion closes the opening
                if form == 9 { corner = max(0,min(min(expanded.x,expanded.y)/2,corner+e)) }
                let geometry = SceneGeometry.pad(center:c,size:expanded,rotation:angle,shape:form,cornerRadius:corner)
                guard inMaskRange(geometry) else { skip(identity, paste); continue }
                result.append(.init(identity:identity,layer:layer,net:object.net,geometry:geometry))
            }
        }
        result += primitiveMaskObjects(board, copper: copper, skip: skip)
        for paste in [false, true] {
            guard let refs = notDrawn[paste]?.sorted() else { continue }
            let more = refs.count > 20 ? " and \(refs.count - 20) more" : ""
            issue("\(paste ? "Paste" : "Solder") opening not drawn: \(refs.prefix(20).map(\.description).joined(separator: ", "))\(more)")
        }
        return result
    }

    static func inMaskRange(_ geometry: SceneGeometry) -> Bool {
        geometry.boundsCorners.allSatisfy { $0.x.isFinite && $0.y.isFinite && abs($0.x) <= 0x1p50 && abs($0.y) <= 0x1p50 }
    }

    /// Track, arc, fill and region openings: the source outline grown (or shrunk) by the Manual or rule expansion. Pad and via
    /// records of the table are not drawn: the pad's or via's own mask fields govern its opening.
    static func primitiveMaskObjects(_ board: Board, copper: [PCBSceneObject], skip: (PrimitiveRef, Bool) -> Void) -> [PCBSceneObject] {
        var result: [PCBSceneObject] = []
        let rules = board.orderedMaskRules
        func notDrawn(_ mask: PCBPrimitiveMask, _ ref: PrimitiveRef) {
            if mask.solder != .none { skip(ref, false) }; if mask.paste != .none { skip(ref, true) }
        }
        // The scene does not draw zero-width lines, so it has no outline to grow.
        for (slot, mask) in board.primitiveMasks["Track"] ?? [:] where board.tracks.isLive(Int(slot)) && board.tracks.columns.width[Int(slot)] <= 0 {
            notDrawn(mask, .init(.tracks, slot))
        }
        for (slot, mask) in board.primitiveMasks["Arc"] ?? [:] where board.arcs.isLive(Int(slot)) && board.arcs.columns.width[Int(slot)] <= 0 {
            notDrawn(mask, .init(.arcs, slot))
        }
        // Without primitive masks no object has one.
        for var object in board.primitiveMasks.isEmpty ? [] : copper {
            guard let identity = object.identity.pcb else { continue }
            let ref = identity.kind == .shapeBasedRegions ? PrimitiveRef(.regions, identity.slot) : identity
            let kind: String, header: PrimitiveHeader
            switch ref.kind {
            case .tracks: kind = "Track"; header = board.tracks.columns.row(at: Int(ref.slot), document: board.document).header
            case .arcs: kind = "Arc"; header = board.arcs.columns.row(at: Int(ref.slot), document: board.document).header
            case .fills: kind = "Fill"; header = board.fills.columns.row(at: Int(ref.slot), document: board.document).header
            case .regions:
                guard board.regions.isLive(Int(ref.slot)) else { continue }
                kind = "Region"; header = board.regions.columns.row(at: Int(ref.slot), document: board.document).header
            default: continue
            }
            guard let mask = board.primitiveMasks[kind]?[ref.slot] else { continue }
            // The record names a Regions6 slot, whose ShapeBasedRegions6 twin is drawn in its place. A twin that does not match it
            // (different header or contour, unverified arc polygonisation) is not the source: the opening follows the Regions6 contour.
            if identity.kind == .shapeBasedRegions, !maskRegionPairMatches(board, slot: Int(ref.slot)) {
                let row = board.regions.columns.row(at: Int(ref.slot), document: board.document)
                guard row.kind == 0 else { continue } // a cutout or dashed-outline source is not drawn
                let rings = row.contours.map { board.contours[$0].map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) } }
                guard let mesh = (try? SceneTriangulation.triangulate(rings)) ?? (try? SceneTriangulation.coverageFallback(rings)) else {
                    notDrawn(mask, ref); continue
                }
                object.layer = .pcb(row.header.layer); object.geometry = .polygon(contours: rings, mesh: mesh)
            }
            // Mask layers pair with the outer copper layers only.
            guard [0x01000001, 0x0100FFFF].contains(object.layer.rawValue) else { continue }
            for paste in [false, true] {
                let expansion: Int64
                switch paste ? mask.paste : mask.solder {
                case .none: continue
                case .manual(let value): expansion = value
                case .rule:
                    // Tenting and from-hole apply to vias and pads only.
                    guard let value = board.maskRule(paste: paste, kind: ref.kind, header: header, rules: rules)?.expansion else { skip(ref, paste); continue }
                    expansion = value
                }
                let bottom = object.layer.rawValue == 0x0100FFFF
                let layer = PcbLayer(paste ? (bottom ? 0x01030009 : 0x01030008) : (bottom ? 0x0103000B : 0x0103000A))
                let e = Double(expansion)
                var geometry: [SceneGeometry] = []
                // A negative expansion shrinks; an opening that collapses is not drawn.
                switch object.geometry {
                case let .track(start, end, width):
                    if width+2*e > 0 { geometry = [.track(start: start, end: end, width: width+2*e)] }
                case let .arc(center, radius, start, end, width):
                    if width+2*e > 0 { geometry = [.arc(center: center, radius: radius, startAngle: start, endAngle: end, width: width+2*e)] }
                case let .pad(center, size, rotation, shape, corner): // a fill: its rectangle grows like a pad's land
                    if size.x+2*e > 0, size.y+2*e > 0 {
                        geometry = [.pad(center: center, size: .init(x: size.x+2*e, y: size.y+2*e), rotation: rotation, shape: shape, cornerRadius: corner)]
                    }
                case let .polygon(contours, _) where e >= 0:
                    // Growth is the union of the region and round edges of width 2e (holes shrink by the same band).
                    geometry = [object.geometry]
                    if e > 0 {
                        for ring in contours where !ring.isEmpty {
                            for i in ring.indices where ring[i] != ring[(i+1)%ring.count] {
                                geometry.append(.track(start: ring[i], end: ring[(i+1)%ring.count], width: 2*e))
                            }
                        }
                    }
                case let .polygon(contours, _):
                    guard let shrunk = erodedRegion(contours, by: -e) else { skip(ref, paste); continue }
                    geometry = shrunk
                default: skip(ref, paste); continue
                }
                for g in geometry {
                    guard inMaskRange(g) else { skip(ref, paste); continue }
                    result.append(.init(identity: identity, layer: layer, net: object.net, geometry: g))
                }
            }
        }
        return result
    }

    /// `contours` (outer ring, then holes) shrunk by `distance`: the region minus round-ended bands of width 2 x `distance`
    /// along every edge, as polygons; empty when nothing remains, nil when the boolean or triangulation fails.
    static func erodedRegion(_ contours: [[ScenePoint]], by distance: Double) -> [SceneGeometry]? {
        var band: [[ScenePoint]] = []
        // ponytail: 32-gon corner discs leave up to 0.5 % of `distance` uneroded at convex corners; use a true offset if that matters.
        let disc = (0..<32).map { ScenePoint(x: distance * cos(Double($0) * .pi / 16), y: distance * sin(Double($0) * .pi / 16)) }
        for ring in contours where ring.count >= 3 {
            for i in ring.indices {
                let a = ring[i], b = ring[(i+1) % ring.count], length = hypot(b.x-a.x, b.y-a.y)
                band += PolygonBoolean.wound([disc.map { ScenePoint(x: a.x+$0.x, y: a.y+$0.y) }])
                guard length > 0 else { continue }
                let nx = (a.y-b.y) / length * distance, ny = (b.x-a.x) / length * distance
                band += PolygonBoolean.wound([[.init(x: a.x+nx, y: a.y+ny), .init(x: a.x-nx, y: a.y-ny), .init(x: b.x-nx, y: b.y-ny), .init(x: b.x+nx, y: b.y+ny)]])
            }
        }
        guard let parts = PolygonBoolean.run(.difference, PolygonBoolean.wound(contours), band) else { return nil }
        return try? parts.map { .polygon(contours: $0, mesh: try SceneTriangulation.triangulate($0)) }
    }

    static func maskRegionPairMatches(_ board: Board, slot: Int) -> Bool {
        guard board.regions.isLive(slot), board.shapeBasedRegions.isLive(slot) else { return false }
        let plain = board.regions.columns.row(at: slot, document: board.document)
        let shape = board.shapeBasedRegions.columns.row(at: slot, document: board.document)
        guard plain.header == shape.header, plain.kind == shape.kind, plain.contours.count == 1, shape.holes.isEmpty,
              plain.contours.upperBound <= UInt32(board.contours.count), shape.outline < UInt32(board.shapeOutlines.count) else { return false }
        var outline = Array(board.shapeOutlines[shape.outline])
        if outline.contains(where: \.isArc) {
            guard outline.first == outline.last, outline.dropLast().filter(\.isArc).count == 1 else { return false }
            outline.removeLast()
        } else {
            // FOAK 143 saves both an explicit closing point and the format's closing vertex.
            while outline.count > 1, outline.first?.x == outline.last?.x, outline.first?.y == outline.last?.y { outline.removeLast() }
        }
        var ring: [ContourPoint] = []
        for p in board.contours[plain.contours.lowerBound] where ring.last != p { ring.append(p) }
        if ring.count > 1, ring.first == ring.last { ring.removeLast() }
        guard ring.count >= 3, outline.count >= 3 else { return false }
        let tick = Int128(1) << 64
        func matches(_ p: ContourPoint, _ v: ShapeVertex) -> Bool {
            let x = Int128(v.x) << 64, y = Int128(v.y) << 64
            return p.x.fixed >= x-tick && p.x.fixed <= x+tick && p.y.fixed >= y-tick && p.y.fixed <= y+tick
        }
        return ring.indices.contains { start in
            [1, -1].contains { direction in
                guard matches(ring[start], outline[0]) else { return false }
                var consumed = 0
                func point(_ offset: Int) -> ContourPoint { ring[(start + direction*offset % ring.count + ring.count) % ring.count] }
                for i in outline.indices {
                    let v = outline[i], end = outline[(i+1) % outline.count]
                    guard consumed < ring.count else { return false }
                    if !v.isArc {
                        consumed += 1
                        guard matches(point(consumed), end) else { return false }
                    } else {
                        let begin = consumed
                        repeat { consumed += 1 } while consumed < ring.count && !matches(point(consumed), end)
                        guard matches(point(consumed), end), maskArcPairMatches(v, end: end,
                            points: (begin...consumed).map { let p = point($0); return ScenePoint(x: p.x.doubleValue, y: p.y.doubleValue) }) else { return false }
                    }
                }
                return consumed == ring.count
            }
        }
    }

    /// FLIME: the flagged vertex starts a quarter circle; its Regions6 twin uses tangent edges.
    private static func maskArcPairMatches(_ arc: ShapeVertex, end: ShapeVertex, points: [ScenePoint]) -> Bool {
        // shortcut: only FLIME's measured radius and eight tangent intersections, until native variants qualify more.
        guard arc.radius == 403_543, arc.startAngle.isFinite, arc.endAngle.isFinite,
              abs(arc.startAngle) <= 360_000, abs(arc.endAngle) <= 360_000,
              arc.startAngle.truncatingRemainder(dividingBy: 90) == 0,
              arc.endAngle - arc.startAngle == 90, points.count == 10 else { return false }
        let radius = Double(arc.radius), cx = Double(arc.centerX), cy = Double(arc.centerY)
        let start = arc.startAngle * .pi/180, finish = arc.endAngle * .pi/180
        func at(_ angle: Double) -> ScenePoint { .init(x: cx+radius*cos(angle), y: cy+radius*sin(angle)) }
        func near(_ p: ScenePoint, _ q: ScenePoint) -> Bool { hypot(p.x-q.x, p.y-q.y) <= 2 }
        let a = ScenePoint(x: Double(arc.x), y: Double(arc.y)), b = ScenePoint(x: Double(end.x), y: Double(end.y))
        let forward = near(a, at(start)) && near(b, at(finish))
        guard forward || near(a, at(finish)) && near(b, at(start)) else { return false }
        var previous = 0.0
        // Four ticks cover the existing two-tick coordinate/tangent rounding allowance in either axis.
        let angularSlack = 4/radius
        for (i, p) in points.enumerated() {
            var angle = (atan2(p.y-cy, p.x-cx) - start).truncatingRemainder(dividingBy: 2 * .pi)
            if angle < -angularSlack { angle += 2 * .pi }
            let progress = forward ? angle : .pi/2-angle
            let expected = i == 0 ? 0 : (i == points.count-1 ? .pi/2 : (Double(i)-0.5) * .pi/16)
            guard abs(progress-expected) <= angularSlack, i == 0 || progress > previous else { return false }
            previous = progress
            if i == 0 { continue }
            let q = points[i-1], dx = p.x-q.x, dy = p.y-q.y, length = hypot(dx,dy)
            guard length > 0 else { return false }
            let distance = abs(dx*(cy-q.y)-dy*(cx-q.x))/length
            let foot = ((cx-q.x)*dx+(cy-q.y)*dy)/length
            guard abs(distance-radius) <= 2, foot >= -2, foot <= length+2 else { return false }
        }
        return true
    }
}
