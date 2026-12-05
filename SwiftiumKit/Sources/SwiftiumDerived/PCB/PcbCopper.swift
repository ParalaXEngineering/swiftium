// Copper lands for rule checking (C7 `PcbCopper`, batch B2): each copper object the scene draws on a signal layer, with its
// layer, net, groups, matrix kind code, keep-out restrictions and kernel shapes, and why some copper is checked only partly.
// The scene decides what is drawn (which lands, on which layers, its issues); tracks, arcs, fills, vias and pads take their
// geometry from the row (`rowGeometry`) when the row gives exactly what the scene draws, regions, pours and text the scene's.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

public struct PcbCopper: Sendable {
    /// The matrix object kinds, as integer codes for `PcbRuleOracle`'s clearance table.
    public enum Kind: Int, Sendable, CaseIterable {
        case track, arc, smdPad, thPad, via, fill, poly, region, text
        /// The matrix object word: Track, Arc, SMDPad, THPad, Via, Fill, Poly (a pour's copper), Region, Text.
        public var word: String { ["Track", "Arc", "SMDPad", "THPad", "Via", "Fill", "Poly", "Region", "Text"][rawValue] }
        /// The keep-out restriction bit of this kind: Via 0x01, Track/Arc 0x02, SMD pad 0x08, TH pad 0x10, other copper (fill,
        /// region, a pour's copper, text) 0x04.
        public var bit: UInt8 {
            switch self {
            case .via: 0x01
            case .track, .arc: 0x02
            case .smdPad: 0x08
            case .thPad: 0x10
            default: 0x04
            }
        }
    }

    /// One copper object on one signal layer.
    public struct Land: Sendable {
        public var ref: PrimitiveRef, layer: PcbLayer
        /// The scene's net; nil for a keep-out (its saved net is ignored) and copper without one.
        public var net: NetID?
        /// Live polygon and component slots, `.max` for none.
        public var polygon: UInt32, component: UInt32
        public var kind: Kind
        /// The land in ticks for the kernel (`SwiftiumGeometry.relation`): one shape, or one per stroke or line of a text.
        public var shapes: [Shape]
        /// A keep-out's restriction bits, nil for copper. A keep-out has no net, is never tested against another
        /// keep-out, and only against the object kinds its bits bar.
        public var bars: UInt8?
        /// The edge outline the batch gap test and containment read (`PcbRuleCheck.Outline`), from the same geometry.
        var outline: PcbRuleCheck.Outline
        /// A plated barrel at a removed inner land (DF-34, `barrels`): Clearance copper, CPU only, never a graph node.
        public var barrel = false
        /// A cut through the board on this layer, not copper (B1806, B1807): an unplated pad's hole where its land does not cover it
        /// (kind THPad, word `Hole`) or a board cutout (kind Region, word `Region`). Also a `barrel` (no graph node, not dead copper,
        /// not edge copper), but it pairs with pour copper too, and touching copper of a net it is also a Short-Circuit (Altium
        /// 26.1.1: Hole of Pad J2-MH1 and Board Cutout against the Top polygon, Clearance and Short-Circuit).
        public var cut = false
        /// The land's word in a Clearance matrix cell: a barrel is a hole edge, the `Hole` object (Likely: TI's saved matrices and pours).
        var word: String { barrel ? (kind == .region ? "Region" : "Hole") : kind.word }
    }

    /// The Keep-Out Layer (B1442: its objects bar copper on every signal layer).
    static let keepOutLayer = PcbLayer(0x0103_000D)

    public var lands: [Land] = []
    /// Why some copper is checked only partly, worded for `PcbRuleCheck` results (unpoured polygons, glyphs without outlines,
    /// undrawable or approximate copper, keep-outs without restrictions, vias without removed-land maps, barrels without a hole).
    public var reasons: [String] = []
    /// The scene the lands were built from (nil for `init(_:refs:)`), whose solder openings and silk the mask and silk kinds read:
    /// the live check's full pass on the session's shared lands builds no second scene (DF-1426).
    /// ponytail: held with the session's cached lands until the next full build asks; drop it after the full passes if memory shows.
    var scene: PCBScene?

    /// The reason classes of one copper object (`reasons` counts objects per class) and its lands' largest arc-chord error in
    /// ticks (0 at or below `PcbRuleCheck.flatness`). Both inits give them per ref, so a live state's report follows an advance.
    public struct Flags: Sendable, Equatable {
        public struct Classes: OptionSet, Sendable, Equatable {
            public let rawValue: UInt8
            public init(rawValue: UInt8) { self.rawValue = rawValue }
            public static let partialText = Classes(rawValue: 1), unsupported = Classes(rawValue: 2), approximate = Classes(rawValue: 4)
            public static let unknownKeepout = Classes(rawValue: 8), fullLands = Classes(rawValue: 16), unshaped = Classes(rawValue: 32)
        }
        public var classes: Classes = [], chord = 0.0
    }
    /// The refs with any reason class.
    public var flags: [PrimitiveRef: Flags] = [:]
    /// Full init only: live poured pieces (tracks, arcs, regions, shape-based regions naming a polygon) per polygon slot, and the
    /// polygons on signal layers, not shelved, marked stale, with none (`pourable`).
    public var pieces: [UInt32: Int] = [:], unpoured = 0

    /// Whether polygon `slot` counts in the unpoured reason when it has no piece: live, on a signal layer, not shelved, and its record
    /// marks the pour not current (`Polygon.pourStale`). Without that mark a polygon with no piece is an empty pour: it has no copper
    /// to check (Altium 26.1.1 on TI: 4 such polygons, Modified Polygon 0, the copper kinds equal).
    static func pourable(_ board: Board, _ slot: UInt32) -> Bool {
        let p = board.polygons, s = Int(slot)
        return s < p.slotCount && p.isLive(s) && PcbRuleCheck.signal(p.columns.layer[s]) && !p.columns.shelved[s] && p.columns.pourStale[s]
    }

    /// The copper reasons worded from per-ref flags and the unpoured polygon count (the full init's `reasons`, a live state's).
    /// ponytail: O(flagged refs) per call; running tallies if a board flags hundreds of thousands of objects.
    static func reasons(_ flags: some Sequence<Flags>, unpoured: Int) -> [String] {
        var n = [Int](repeating: 0, count: 6), worst = 0.0
        for f in flags {
            for b in 0..<6 where f.classes.rawValue & 1 << b != 0 { n[b] += 1 }
            worst = max(worst, f.chord)
        }
        let (partialTexts, unsupported, approximate, unknownKeepouts, fullLands, unshaped) = (n[0], n[1], n[2], n[3], n[4], n[5])
        var reasons: [String] = []
        if unpoured > 0 { reasons.append("\(unpoured) polygons on signal layers have no saved poured copper (outline only)") }
        if partialTexts > 0 { reasons.append("\(partialTexts) texts have glyphs without outlines and are not fully checked") }
        if unsupported > 0 { reasons.append("\(unsupported) copper objects the scene cannot draw are not checked") }
        if approximate > 0 {
            reasons.append("\(approximate) copper objects are drawn approximately or on only some of their layers" + (worst > PcbRuleCheck.flatness ? " (arc chords up to \(Int(worst.rounded(.up))) ticks)" : ""))
        }
        // Keep-outs clear copper of every net, their own footprint's included, and not each other (Altium 26.1.1, LimeSDR
        // and Urukul reports, 2026-11-04), only the object kinds their saved restrictions bar.
        if unknownKeepouts > 0 { reasons.append("\(unknownKeepouts) keep-out objects on signal layers save no restrictions and are checked against all copper") }
        if fullLands > 0 { reasons.append("\(fullLands) vias save no removed-land map and are checked with full lands on inner layers") }
        if unshaped > 0 { reasons.append("\(unshaped) plated holes at removed inner lands have no readable hole or drill span: they are not checked on those layers") }
        return reasons
    }

    /// Internal planes are negative artwork with their own rule kinds (Power Plane Clearance): Altium's Clearance rule does not run
    /// there (Likely, 2026-11-06: a different-net via and TH pad inside a split-plane region gave none), so no land is on one.
    /// `barrels`: also the plated barrels at removed inner lands (the rule check; the pour engine leaves them out).
    public init(_ board: Board, scene: PCBScene, barrels: Bool = false) {
        var building = Building(board, drawn: Set(scene.drillOnly.compactMap(\.identity.pcb)))
        building.add(scene.objects)
        if barrels {
            let pads = (0..<board.pads.slotCount).map { PrimitiveRef(.pads, UInt32($0)) }
            building.barrels(pads + (0..<board.vias.slotCount).map { PrimitiveRef(.vias, UInt32($0)) })
            building.cuts(pads + board.boardCutoutRegions.sorted().map { PrimitiveRef(.regions, $0) })
            WorkCount.record(.drcBarrels, board.document, count: building.barrelCount)
        }
        lands = building.lands; self.scene = scene
        WorkCount.record(.drcLands, board.document, count: lands.count - building.barrelCount - building.cutCount)
        flags = building.flags(scene.issues)
        for kind in PcbDrc.pieceKinds {
            let t = board.table(kind), column = t.header.polygon
            for s in 0..<t.slotCount where column[s] != .max && t.isLive(s) { pieces[column[s], default: 0] += 1 }
        }
        unpoured = (0..<UInt32(board.polygons.slotCount)).count(where: { pieces[$0] == nil && Self.pourable(board, $0) })
        reasons = Self.reasons(flags.values, unpoured: unpoured)
    }

    /// The lands of `refs` alone (the live check's changed and added copper, `PcbDrc.advanced` and `preview`): their scene
    /// objects are built from the rows (`PCBSceneBuilder.build(only:)`, as a scene patch rebuilds them: the same objects, drill-only
    /// objects and issues as the full build's), no full scene. Their `flags` as the full init's; no board-wide `reasons`,
    /// `pieces` or `unpoured` (the live state words its reasons from its flags and piece counts).
    public init(_ board: Board, refs: Set<PrimitiveRef>, text: PCBTextContext = .init(), barrels: Bool = false) {
        guard !refs.isEmpty else { return }
        let built = PCBSceneBuilder.build(board, text: text, only: Dictionary(grouping: refs, by: \.kind).mapValues { $0.map { Int($0.slot) }.sorted() })
        var building = Building(board, drawn: Set(built.drillOnly.compactMap(\.identity.pcb)))
        building.add(built.objects)
        if barrels {
            building.barrels(refs.sorted())
            building.cuts(refs.sorted().filter { $0.kind == .pads || $0.kind == .regions && board.boardCutoutRegions.contains($0.slot) })
            WorkCount.record(.drcBarrels, board.document, count: building.barrelCount)
        }
        lands = building.lands
        WorkCount.record(.drcLands, board.document, count: lands.count - building.barrelCount - building.cutCount)
        flags = building.flags(built.issues)
    }

    /// The lands of scene objects, one per copper object and signal layer (a text's objects merged), and what could not be made
    /// a land: the loop of the full pass, shared with the lands of given refs.
    private struct Building {
        let board: Board, copper: [PcbLayer]
        var lands: [Land] = []
        var partialTexts = Set<PrimitiveRef>(), unknownKeepouts = Set<PrimitiveRef>(), unsupported = Set<PrimitiveRef>(), drawn: Set<PrimitiveRef>
        /// The scene leaves out a via's removed inner lands (`Via.landRemoved`) and draws the rest full size, also when no map is saved.
        var fullLands = Set<PrimitiveRef>()
        var textCopper: [PrimitiveRef: Int] = [:]
        /// The barrel lands added (`barrels`) and the plated holes at removed inner lands no barrel could be made for.
        var barrelCount = 0, unshaped = Set<PrimitiveRef>()
        /// The cut lands added (`cuts`): counted in neither `drcLands` nor `drcBarrels`.
        var cutCount = 0
        /// A via's or Multi-Layer pad's lands come one after another: its copper mask once for them.
        var reach: (ref: PrimitiveRef, mask: UInt64?)?

        /// The signal layers a Keep-Out Layer object bars.
        let signal: [PcbLayer]

        init(_ board: Board, drawn: Set<PrimitiveRef>) {
            self.board = board; copper = board.copperLayers; self.drawn = drawn
            signal = copper.filter(PcbRuleCheck.signal)
        }

        mutating func add(_ objects: [PCBSceneObject]) {
            for object in objects {
                guard let ref = object.identity.pcb else { continue }
                drawn.insert(ref)
                guard let own = object.layer.pcb else { continue }
                // B1442 (Altium 26.1.1 2026-11-21: Pad L3-1 on Bottom against a Keep-Out Layer track, Collision): a track,
                // arc, fill or region on the Keep-Out Layer is a keep-out on every signal layer, barring all kinds unless it saves
                // restrictions.
                let onKeepOutLayer = own == PcbCopper.keepOutLayer && ref.kind != .texts
                for layer in onKeepOutLayer ? signal : PcbRuleCheck.signal(own) ? [own] : [] {
                    // A keep-out on a signal layer is checked as copper without a net, against the kinds its saved restrictions bar.
                    // Unknown restrictions (a keep-out drawn here) bar all. A saved 0 bars nothing (Altium 26.1.1 2026-11-26: a
                    // keep-out fill saving 0 gave no Clearance violation), except on the Keep-Out Layer, which bars all (B1442).
                    var bars: UInt8? = onKeepOutLayer ? 0x1F : nil
                    if PcbRuleCheck.isKeepout(board, ref) {
                        let kind = switch ref.kind {
                        case .tracks: "Track"
                        case .arcs: "Arc"
                        case .fills: "Fill"
                        case .regions: "Region"
                        case .shapeBasedRegions: "ShapeBasedRegion"
                        default: "" // keep-out pads and vias are not observed and save no restrictions
                        }
                        let saved = board.keepoutRestrictions[kind]?[ref.slot]
                        if saved == nil, !onKeepOutLayer { unknownKeepouts.insert(ref) }
                        bars = saved.map { $0 == 0 && onKeepOutLayer ? 0x1F : $0 } ?? 0x1F
                    }
                    let h = board.table(ref.kind).header, s = Int(ref.slot)
                    if ref.kind == .vias, layer != PcbLayer(0x0100_0001), layer != PcbLayer(0x0100_FFFF), board.vias.columns.removedLands[s] == nil { fullLands.insert(ref) }
                    // The row's geometry when it is exactly the scene's (always, unless the scene builder changes); else the scene's.
                    if ref.kind == .vias || ref.kind == .pads, reach?.ref != ref { reach = (ref, SpatialIndex.copperMask(ref.kind, s, of: board, copper: copper)) }
                    let geometry = PcbCopper.rowGeometry(ref, on: onKeepOutLayer ? own : layer, of: board, copper: copper, mask: reach?.mask).flatMap { $0 == object.geometry ? $0 : nil } ?? object.geometry
                    guard let outline = PcbRuleCheck.Outline(geometry) else {
                        // A text line without ink (spaces) draws nothing; one whose glyphs lack outlines (emoji, bitmaps) is checked partly.
                        if case let .text(line) = geometry { if !line.text.allSatisfy(\.isWhitespace) { partialTexts.insert(ref) } }
                        else if case .image = geometry {} else { unsupported.insert(ref) }
                        continue
                    }
                    let polygon = board.polygons.isLive(Int(h.polygon[s])) ? h.polygon[s] : .max
                    let kind: Kind = switch ref.kind {
                    case .texts: .text
                    case _ where polygon != .max: .poly
                    case .tracks: .track
                    case .arcs: .arc
                    case .pads: board.pads.columns.holeSize[s] > 0 ? .thPad : .smdPad
                    case .vias: .via
                    case .fills: .fill
                    default: .region
                    }
                    let shapes = PcbCopper.shapes(geometry, outline)
                    // A text is several scene objects (one round-pen track per stroke, glyph parts, lines): one land, so a pair reports once.
                    if ref.kind == .texts, let i = textCopper[ref] {
                        lands[i].outline.merge(outline)
                        lands[i].shapes += shapes
                        continue
                    }
                    if ref.kind == .texts { textCopper[ref] = lands.count }
                    lands.append(Land(ref: ref, layer: layer, net: bars == nil ? object.net : nil, polygon: polygon, component: h.component[s], kind: kind,
                                      shapes: shapes, bars: bars, outline: outline))
                }
            }
        }

        /// Per ref, the reason classes of the objects added and of the scene's `issues` on them: a scene issue on copper means it is
        /// missing (not clear) when not drawn, else drawn approximately or on only some of its layers (a Multi-Layer pad's unsupported
        /// shape, saved-contour or chord arcs, a uniform via diameter stack). Region kinds other than copper are not copper.
        func flags(_ issues: [SceneIssue]) -> [PrimitiveRef: Flags] {
            var out: [PrimitiveRef: Flags] = [:]
            for (refs, c) in [(partialTexts, Flags.Classes.partialText), (unsupported, .unsupported), (unknownKeepouts, .unknownKeepout), (fullLands, .fullLands), (unshaped, .unshaped)] {
                for ref in refs { out[ref, default: Flags()].classes.insert(c) }
            }
            for land in lands where land.outline.error > PcbRuleCheck.flatness {
                out[land.ref, default: Flags()].classes.insert(.approximate)
                out[land.ref]!.chord = max(out[land.ref]!.chord, land.outline.error)
            }
            let copperKinds: Set<PrimitiveKind> = [.texts, .tracks, .arcs, .pads, .vias, .fills, .regions, .shapeBasedRegions]
            for issue in issues {
                guard let ref = issue.object?.pcb, copperKinds.contains(ref.kind), !issue.message.hasPrefix("Region kind") else { continue }
                let layer = board.table(ref.kind).header.layer[Int(ref.slot)]
                guard PcbRuleCheck.signal(layer) || layer.rawValue == 0x0103_000F else { continue }
                out[ref, default: Flags()].classes.insert(drawn.contains(ref) ? .approximate : .unsupported)
            }
            return out
        }

        mutating func cuts(_ refs: [PrimitiveRef]) {
            let new = PcbCopper.cuts(refs, of: board, copper: copper)
            lands += new; cutCount += new.count
        }

        /// DF-34 (Likely): on each inner signal layer of its drill span where a via's or a plated Multi-Layer pad's land is
        /// removed, its plated barrel is copper: the hole as `PcbDrc.Hole` reads it (round, slot, square; finished size, plating
        /// thickness ignored: Guess), the object's net and component, matrix kind Via or THPad. Keep-out pads and vias have none.
        mutating func barrels(_ refs: [PrimitiveRef]) {
            let inner: UInt32 = 0x7FFF_FFFE, pads = board.pads.columns
            for ref in refs {
                let s = Int(ref.slot)
                var removed: UInt32 = 0
                switch ref.kind {
                case .vias:
                    guard board.vias.isLive(s) else { continue }
                    removed = (board.vias.columns.removedLands[s] ?? 0) & inner
                case .pads:
                    guard board.pads.isLive(s), pads.plated[s], pads.holeSize[s] > 0, board.pads.header.layer[s] == PcbLayer(0x0103_000F),
                          let i = pads.stack[s].map(Int.init), i < board.padStacks.count else { continue }
                    for (k, gone) in board.padStacks[i].removed.prefix(32).enumerated() where gone { removed |= 1 << UInt32(k) }
                    removed &= inner
                default: continue
                }
                guard removed != 0, !PcbRuleCheck.isKeepout(board, ref) else { continue }
                guard let hole = PcbDrc.Hole(ref, in: board, copper: copper), let span = hole.span,
                      case let geometry = SceneGeometry.pad(center: hole.center, size: ScenePoint(x: hole.length, y: hole.width), rotation: hole.rotation,
                                                            shape: hole.shape == 1 ? 2 : 1, cornerRadius: 0),
                      let outline = PcbRuleCheck.Outline(geometry) else { unshaped.insert(ref); continue }
                let h = board.table(ref.kind).header, shapes = PcbCopper.shapes(geometry, outline)
                for i in span where PcbRuleCheck.signal(copper[i]) {
                    guard let bit = Via.slot(copper[i]), removed & 1 << bit != 0 else { continue }
                    lands.append(Land(ref: ref, layer: copper[i], net: NetID(board.document, h.net[s]), polygon: .max, component: h.component[s],
                                      kind: ref.kind == .vias ? .via : .thPad, shapes: shapes, bars: nil, outline: outline, barrel: true))
                    barrelCount += 1
                }
            }
        }
    }

    /// The cut lands of `refs` (`Land.cut`) on `board`'s signal layers: pads give their unplated hole on each signal layer of the
    /// drill span where no land covers it (no land, or a land narrower than the hole's length); board cutout regions their contours
    /// on every signal layer. Keep-outs have none. The pour engine clears them (`PcbPour`), the rule check measures them.
    /// ponytail: a land's offset is ignored when judging whether it covers the hole (an offset land on an unplated hole is unseen).
    static func cuts(_ refs: [PrimitiveRef], of board: Board, copper: [PcbLayer]) -> [Land] {
        var out: [Land] = []
        for ref in refs where !PcbRuleCheck.isKeepout(board, ref) {
            let s = Int(ref.slot), h = board.table(ref.kind).header
            guard board.table(ref.kind).isLive(s) else { continue }
            let geometry: SceneGeometry, layers: [PcbLayer]
            switch ref.kind {
            case .pads:
                guard !board.pads.columns.plated[s], board.pads.columns.holeSize[s] > 0, let hole = PcbDrc.Hole(ref, in: board, copper: copper),
                      let span = hole.span else { continue }
                geometry = .pad(center: hole.center, size: ScenePoint(x: hole.length, y: hole.width), rotation: hole.rotation, shape: hole.shape == 1 ? 2 : 1, cornerRadius: 0)
                layers = span.map { copper[$0] }.filter { layer in
                    PcbRuleCheck.signal(layer) && !hole.lands.contains { $0.layer == layer && min($0.size.x, $0.size.y) >= hole.length }
                }
            case .regions:
                let contours = board.regions.columns.contours[s].map { board.contours[$0].map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) } }
                geometry = .polygon(contours: contours, mesh: SceneMesh(vertices: [], indices: []))
                layers = copper.filter(PcbRuleCheck.signal)
            default: continue
            }
            guard !layers.isEmpty, let outline = PcbRuleCheck.Outline(geometry) else { continue }
            let shapes = shapes(geometry, outline)
            // A cutout Region with a live ShapeBasedRegions6 twin is that object for the scopes (`PcbQueryEvaluator.candidate`
            // has none for the Region): cutout, Region(78) and ShapeBasedRegion(78).
            let own = ref.kind == .regions && board.shapeBasedRegions.isLive(s) ? PrimitiveRef(.shapeBasedRegions, ref.slot) : ref
            for layer in layers {
                out.append(Land(ref: own, layer: layer, net: nil, polygon: .max, component: h.component[s], kind: ref.kind == .pads ? .thPad : .region,
                                shapes: shapes, bars: nil, outline: outline, barrel: true, cut: true))
            }
        }
        return out
    }

    /// The geometry the scene builder (`PCBSceneBuilder.build`, parts 0 and 1) draws for a track, arc, fill, via or pad on copper
    /// `layer`, from its row alone; Multi-Layer reach follows `SpatialIndex.copperMask`. Nil for other kinds and where the row does
    /// not give exactly the scene's land: a via with per-layer diameters (drawn at one diameter), a layer the object does not
    /// reach, a zero or invalid size, angle or shape (the scene reports those as issues).
    /// `copper`: `board.copperLayers`; `mask`: the object's `SpatialIndex.copperMask` when the caller has it (one per object, not
    /// per land). No local function here captures `board`: Debug would copy it on each call.
    public static func rowGeometry(_ ref: PrimitiveRef, on layer: PcbLayer, of board: Board, copper: [PcbLayer]? = nil, mask: UInt64? = nil) -> SceneGeometry? {
        let s = Int(ref.slot), top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)
        guard board.table(ref.kind).isLive(s) else { return nil }
        func point(_ x: Int64, _ y: Int64) -> ScenePoint { ScenePoint(x: Double(x), y: Double(y)) }
        var reaches = false
        if ref.kind == .vias || ref.kind == .pads && board.pads.header.layer[s].rawValue == 0x0103_000F {
            let copper = copper ?? board.copperLayers
            if let i = copper.firstIndex(of: layer), i < 64, let mask = mask ?? SpatialIndex.copperMask(ref.kind, s, of: board, copper: copper) {
                reaches = mask & 1 << UInt64(i) != 0
            }
        }
        switch ref.kind {
        case .tracks:
            let r = board.tracks.columns.row(at: s, document: board.document)
            guard r.header.layer == layer, r.width > 0 else { return nil }
            return .track(start: point(r.startX, r.startY), end: point(r.endX, r.endY), width: Double(r.width))
        case .arcs:
            let r = board.arcs.columns.row(at: s, document: board.document)
            guard r.header.layer == layer, r.width > 0, r.radius > 0, let a = SceneAngle.arc(start: r.startAngle, end: r.endAngle) else { return nil }
            return .arc(center: point(r.centerX, r.centerY), radius: Double(r.radius), startAngle: a.start, endAngle: a.end, width: Double(r.width))
        case .fills:
            let r = board.fills.columns.row(at: s, document: board.document)
            guard r.header.layer == layer, let angle = SceneAngle.rotation(r.rotation) else { return nil }
            return .pad(center: ScenePoint(x: (Double(r.x1) + Double(r.x2)) / 2, y: (Double(r.y1) + Double(r.y2)) / 2),
                        size: ScenePoint(x: abs(Double(r.x2) - Double(r.x1)), y: abs(Double(r.y2) - Double(r.y1))), rotation: angle, shape: 2, cornerRadius: 0)
        case .vias:
            let r = board.vias.columns.row(at: s, document: board.document)
            guard r.diameterApproximation == nil, reaches else { return nil }
            return .pad(center: point(r.x, r.y), size: point(r.diameter, r.diameter), rotation: 0, shape: 1, cornerRadius: 0)
        case .pads:
            let r = board.pads.columns.row(at: s, document: board.document)
            let stack = r.stack.flatMap { Int($0) < board.padStacks.count ? board.padStacks[Int($0)] : nil }
            guard r.header.layer.rawValue == 0x0103_000F ? reaches : r.header.layer == layer && SpatialIndex.padDrawn(r, stack: stack, on: layer),
                  let angle = SceneAngle.rotation(r.rotation) else { return nil }
            let isCopper = layer.rawValue >> 16 == 0x0100 || layer.rawValue >> 16 == 0x0101
            let slot = layer == bottom ? 31 : layer == top || !isCopper ? 0 : max(0, Int(layer.rawValue & 0xFFFF) - 1)
            guard let (shape, radius) = resolvedPadShape(r, stack: stack, slot: slot, layer: layer, top: top, bottom: bottom) else { return nil }
            var offset = ScenePoint(x: 0, y: 0)
            if let stack, slot < stack.offsetX.count, slot < stack.offsetY.count { offset = point(stack.offsetX[slot], stack.offsetY[slot]) }
            let a = r.rotation * .pi / 180, center = point(r.x, r.y)
            let shifted = ScenePoint(x: center.x + offset.x * cos(a) - offset.y * sin(a), y: center.y + offset.x * sin(a) + offset.y * cos(a))
            return .pad(center: shifted, size: point(shape.sizeX, shape.sizeY), rotation: angle, shape: shape.shape, cornerRadius: radius)
        default: return nil
        }
    }

    /// The kernel shapes of one scene geometry, from its outline: an arc keeps its arc core; a stroke (track, round or oval pad,
    /// stroke text) is one segment per edge; a filled area (rectangle, octagon, rounded rectangle core, polygon, glyphs) its
    /// rings, convex for a pad. Radius and error as the gap test reads them (`tickRadius`, `tickError`: rounding and glyph error).
    static func shapes(_ geometry: SceneGeometry, _ o: PcbRuleCheck.Outline) -> [Shape] {
        var rounded = false
        func tick(_ p: ScenePoint) -> P64 {
            func t(_ v: Double) -> Int64 { let r = v.rounded(); if r != v { rounded = true }; return Int64(exactly: r) ?? (v > 0 ? 1 << 62 : -(1 << 62)) }
            return P64(t(p.x), t(p.y))
        }
        if case let .arc(c, r, start, end, _) = geometry {
            let core = Shape.Core.arc(center: tick(c), radius: Int64(r.rounded()), startDegrees: start, endDegrees: end)
            return [Shape(core, radius: o.tickRadius, error: (rounded || r != r.rounded() ? 1 : 0) + (o.radius != o.radius.rounded() ? 1 : 0))]
        }
        guard !o.rings.isEmpty else { return o.ticks.map { Shape(.segment($0.0, $0.1), radius: o.tickRadius, error: o.tickError) } }
        let rings = o.rings.map { $0.map(tick) }
        if case .pad = geometry, rings.count == 1 { return [Shape(.convex(rings[0]), radius: o.tickRadius, error: o.tickError)] }
        return [Shape(.polygon(rings: rings, nonZero: o.nonzero), radius: o.tickRadius, error: o.tickError)]
    }
}
