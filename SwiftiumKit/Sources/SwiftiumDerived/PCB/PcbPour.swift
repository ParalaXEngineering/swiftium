// Copper pour engine (DF-1410 R2a): rebuilds one solid pour's copper from its outline, the board's other copper and the rules.
// Ported from the pour spike (plans/copper-pour-plan.md, "Spike: what was built", steps 1-5) with its default behaviour.
// Pure: no session or editor state, `Sendable`, safe in a detached task; checks cancellation between stages.
import Foundation
import SwiftiumGeometry
import SwiftiumModel
import Synchronization

/// The board-wide inputs of the pour engine, prepared once per board version; `rebuild(_:arcTolerance:)` then runs per pour.
public struct PcbPour: Sendable {
    /// One island of rebuilt copper in ticks: its outer ring (counter-clockwise) and its holes (clockwise). A hatched pour's piece
    /// is one track (R3b): `width` > 0, `outer` its two ends, no holes.
    public struct Piece: Sendable, Equatable {
        public var outer: [P64]
        public var holes: [[P64]]
        /// The track width in ticks; 0 for a region piece.
        public var width: Int64 = 0
    }

    /// Why a pour is not rebuilt; it keeps its stored copper.
    public enum Reason: Sendable, Equatable {
        case notLive, notSignalLayer, splitPlane, shelved
        /// A `HATCHSTYLE` the engine does not model (as stored), or a hatched pour with no positive track width or grid size (R3b).
        case hatched(String)
        /// The outline flattens to fewer than three points.
        case outline
        /// A PolygonConnect rule (its name) with a `CONNECTSTYLE` the engine does not model.
        case unmodelledRule(String)
        /// Clipper refused the geometry (a coordinate outside its range), or a seam hole found no merged island.
        case geometry

        /// One plain sentence for the status bar.
        public var sentence: String {
            switch self {
            case .notLive: "the pour no longer exists"
            case .notSignalLayer: "only signal layers are repoured"
            case .splitPlane: "split planes are not repoured"
            case .shelved: "the pour is shelved"
            case let .hatched(style): "hatch style \"\(style)\" or its track width or grid size is not modelled"
            case .outline: "the outline has fewer than three points"
            case let .unmodelledRule(name): "the connect style of rule \"\(name)\" is not modelled"
            case .geometry: "the geometry is outside the range the pour engine handles"
            }
        }
    }

    public enum Result: Sendable, Equatable {
        case pieces([Piece]), refused(Reason), cancelled
    }

    /// `rebuilt` against the stored copper: area(rebuilt XOR stored) / area(stored) (infinity when nothing is stored but something
    /// is rebuilt) and the island counts.
    public struct Match: Sendable, Equatable {
        public var xorRatio: Double
        public var islands: Int, storedIslands: Int
    }

    struct ConnectRule: Sendable {
        struct Style: Sendable {
            /// `CONNECTSTYLE`, nil when the rule stores none.
            var style: String?
            var width, gap: Double
            var entries: Int
            var angle45: Bool
        }
        var name: String
        /// By same-net land kind (`.smdPad`, `.thPad`, `.via`): an advanced-mode rule's `SMDPAD.`, `THPAD.` and `VIA.` keys, else the
        /// plain keys.
        var styles: [PcbCopper.Kind: Style]
        var scope1, scope2: PcbQueryEvaluator.Scope

        /// The advanced-mode key prefix of each land kind.
        static let prefixes: [PcbCopper.Kind: String] = [.smdPad: "SMDPAD.", .thPad: "THPAD.", .via: "VIA."]
        /// `key` of rule `r` for land `kind`: the prefixed key, else the plain one.
        static func value(_ r: PcbRules.Rule, _ kind: PcbCopper.Kind, _ key: String) -> String? {
            PcbRuleCheck.value(r, prefixes[kind, default: ""] + key) ?? PcbRuleCheck.value(r, key)
        }

        /// Rule `r` as the pour engine and the PolygonConnect check (`PcbPolygonConnectCheck.swift`) read it.
        init(_ r: PcbRules.Rule, scope: (String) -> PcbQueryEvaluator.Scope) {
            styles = Dictionary(uniqueKeysWithValues: Self.prefixes.keys.map { kind in
                func value(_ key: String) -> String? { Self.value(r, kind, key) }
                return (kind, Style(style: value("CONNECTSTYLE"), width: PcbRuleCheck.ticks(value("RELIEFCONDUCTORWIDTH")) ?? 0,
                             gap: PcbRuleCheck.ticks(value("AIRGAPWIDTH")) ?? 0, entries: Int(value("RELIEFENTRIES") ?? "4") ?? 4,
                             angle45: (value("POLYGONRELIEFANGLE") ?? "").contains("45")))
            })
            (name, scope1, scope2) = (r.name, scope(r.scope1), scope(r.scope2))
        }

        /// Whether this rule's scopes take land object `o` and pour `pour`, in either order.
        func takes(_ o: PcbQueryEvaluator.Object, pour: UInt32) -> Bool {
            (scope1.matches(o) == true && scope2.matches(polygon: pour)) || (scope2.matches(o) == true && scope1.matches(polygon: pour))
        }
    }

    private(set) var board: Board
    let lands: [PcbCopper.Land]
    /// Each land's box (its shapes' bounds, sweep radius included), for the per-pour box filter.
    let landBounds: [(P64, P64)]
    /// Land indices of each pour's stored pieces, by polygon slot.
    let pieces: [UInt32: [Int]]
    let oracle: PcbRuleOracle
    /// The current rows of the refs changed or added since the oracle's board (empty after a full build): the oracle reads rows by
    /// slot on its own board, so these lands are judged on their rows (as `PcbDrc.advanced`, DF-802).
    private(set) var rows: [PrimitiveRef: LibraryPrimitive] = [:]
    /// PolygonConnect rules, highest priority first.
    let connect: [ConnectRule]
    /// The Board6 outline and the pull-back from it in ticks: the first BoardOutlineClearance rule's gap, at least `edgeFloor`.
    let boardOutline: [ShapeVertex], boardGap: Double
    /// Region cutouts (`KIND=1`) by layer, and board cutouts, as raw rings.
    let cutouts: [PcbLayer: [[[P64]]]], boardCutouts: [[[P64]]]
    /// How far a land's box may be from a pour's outline box and still matter: the largest clearance or air gap plus 1 mil.
    let reach: Int64
    /// Tiles per side (tests; 1 is the plain whole-copper path); nil picks it from the obstacle count (R3a, `tiled`).
    var grid: Int?

    static let mil = 10_000.0
    /// The pull-back from the board edge without a BoardOutlineClearance rule, or under a smaller one (Altium keeps it with
    /// the rule at 0 and moves with it at 50 mil). Measured on the stored copper of bunny_brain_D and SB0041B, which have no rule.
    // ponytail: a constant; its source in Altium is unknown (not the Clearance rule: 8 mil on one board, 6 on the other).
    static let edgeFloor = 86_700.0

    /// `boardOutline`: the Board6 outline (`PcbDocument.preview3DParameters().outline`); empty leaves the pour unclipped.
    /// `oracle` must be built on `board` with its enabled rules. The lands are taken in canonical order (ref, then layer; I3), so
    /// a full build and an advanced one (`advanced(to:boardOutline:)`) see them alike. A ref and layer with several lands (none
    /// on the corpus) keep the builder's order for that ref, which both paths share (one ref's objects are built together).
    public init(_ board: Board, copper: PcbCopper, oracle: PcbRuleOracle, boardOutline: [ShapeVertex]) {
        self.board = board
        // A barrel land (the rule check's whole copper, DF-34) is no obstacle: the pour clears the barrel's pad stack already. An
        // unplated hole its land does not cover is (B1806: cleared by the Clearance rule's Hole gap, as Altium pours DM3370).
        let holes = PcbCopper.cuts((0..<board.pads.slotCount).map { PrimitiveRef(.pads, UInt32($0)) }, of: board, copper: board.copperLayers)
        lands = (copper.lands.filter { !$0.barrel } + holes).enumerated().sorted { a, b in
            a.element.ref != b.element.ref ? a.element.ref < b.element.ref
                : a.element.layer.rawValue != b.element.layer.rawValue ? a.element.layer.rawValue < b.element.layer.rawValue : a.offset < b.offset
        }.map(\.element)
        landBounds = lands.map { l in
            l.shapes.reduce((P64(repeating: .max), P64(repeating: .min))) { (pointwiseMin($0.0, $1.bounds.min), pointwiseMax($0.1, $1.bounds.max)) }
        }
        var pieces: [UInt32: [Int]] = [:]
        for (i, l) in lands.enumerated() where l.kind == .poly { pieces[l.polygon, default: []].append(i) }
        self.pieces = pieces
        self.oracle = oracle
        let rules = board.rules.rules.filter(\.enabled), evaluator = oracle.evaluator
        connect = PcbRuleOracle.ordered(rules, "PolygonConnect").map { ConnectRule(rules[$0], scope: evaluator.scope) }
        self.boardOutline = boardOutline
        boardGap = max(Self.edgeFloor, PcbRuleOracle.ordered(rules, "BoardOutlineClearance").first
            .flatMap { PcbRuleCheck.ticks(PcbRuleCheck.value(rules[$0], "GAP") ?? PcbRuleCheck.value(rules[$0], "GENERICCLEARANCE")) } ?? 0)
        func rings(_ range: Range<UInt32>) -> [[P64]] {
            range.map { i in board.contours[i].map { P64(Int64($0.x.doubleValue.rounded()), Int64($0.y.doubleValue.rounded())) } }
        }
        var cut: [PcbLayer: [[[P64]]]] = [:], boardCut: [[[P64]]] = []
        let r = board.regions
        for s in 0..<r.slotCount where r.isLive(s) {
            if board.boardCutoutRegions.contains(UInt32(s)) { boardCut.append(rings(r.columns.contours[s])); continue }
            if r.columns.kind[s] == 1 { cut[r.header.layer[s], default: []].append(rings(r.columns.contours[s])) }
        }
        cutouts = cut
        boardCutouts = boardCut
        reach = Int64(max(oracle.clearance.map(\.reach).max() ?? 0, connect.flatMap { $0.styles.values.map(\.gap) }.max() ?? 0) + Self.mil)
    }

    /// This engine on `board` (pour-fields P4a, the Polygon modal's draft repour): `board` must be the board it was prepared on with
    /// only polygon rows changed (pour settings, name), so the lands, rules, cutouts and outline it keeps still describe it.
    public func on(_ board: Board) -> PcbPour { var engine = self; engine.board = board; return engine }

    /// Whether the session builder advances its engine with `advanced(to:boardOutline:)` (on since DF-1540: a free shape-based
    /// region is judged on its Regions6 row only when that row is its twin, else a full build).
    public static let advances = true

    /// This engine advanced to `board`, a later (or undone) version of its board (I3): the lands of changed and removed rows are
    /// dropped, those of changed and added rows built alone (`PcbCopper(board, refs:)`; a region and its shape twin both, as the
    /// scene draws one in the other's place), and `init` runs again on them with the kept oracle (R6). Nil when a full build is
    /// needed: another document or a reparse, rules, classes, nets, components or their parameters (texts read them), layers,
    /// copper layers, keep-out restrictions, board cutouts, pad stacks (apart from changed pads') or the outline that differ, or polygons that differ beyond `on(_:)`'s
    /// pour settings (the same slots, names, nets, layers and outlines).
    public func advanced(to board: Board, boardOutline: [ShapeVertex]) -> PcbPour? {
        let old = self.board
        guard !Self.refusesAdvance(from: old, to: board), boardOutline == self.boardOutline, PcbDrc.same(board.components, old.components),
              board.componentParameters == old.componentParameters, Self.samePours(board, old), let slots = board.changedSlots(from: old),
              board.samePadStacks(as: old, apartFrom: slots[.pads]?.live ?? []) else { return nil }
        var stale = Set<PrimitiveRef>(), fresh = Set<PrimitiveRef>()
        for (kind, c) in slots where kind != .bodies {
            for s in c.removed + c.changed { stale.insert(PrimitiveRef(kind, UInt32(s))) }
            for s in c.live { fresh.insert(PrimitiveRef(kind, UInt32(s))) }
        }
        let twins: [PrimitiveKind] = [.regions, .shapeBasedRegions]
        for s in twins.flatMap({ slots[$0].map { $0.live + $0.removed } ?? [] }) {
            for kind in twins {
                let ref = PrimitiveRef(kind, UInt32(s)), table = board.table(kind)
                stale.insert(ref)
                if s < table.slotCount, table.isLive(s) { fresh.insert(ref) }
            }
            // A live shape row is judged on the Regions6 row of its slot: only when that row is its live twin (same header and
            // kind), else a full build (the tables can have different slot counts).
            if fresh.contains(PrimitiveRef(.shapeBasedRegions, UInt32(s))) {
                guard s < board.regions.slotCount, board.regions.isLive(s) else { return nil }
                let region = board.regions.columns.row(at: s, document: board.document)
                let shape = board.shapeBasedRegions.columns.row(at: s, document: board.document)
                guard region.header == shape.header, region.kind == shape.kind else { return nil }
            }
        }
        guard !stale.isEmpty || !fresh.isEmpty else { return on(board) }
        var copper = PcbCopper(board, refs: fresh)
        copper.lands += lands.filter { !stale.contains($0.ref) }
        // ponytail: `init` runs again over every land (bounds, pieces, cutouts, rules; about 30 ms Release on TI); patching
        // `landBounds` and `pieces` in place is the next step if it shows.
        var advanced = PcbPour(board, copper: copper, oracle: oracle, boardOutline: boardOutline)
        advanced.rows = rows.filter { !stale.contains($0.key) }
        for ref in fresh {
            // A free region is judged on its Regions6 row (its twin, checked above); no row: full build, never the oracle board's slot.
            guard let row = BoardDelta.row(ref.kind == .shapeBasedRegions ? .regions : ref.kind, Int(ref.slot), in: board) else { return nil }
            advanced.rows[ref] = row
        }
        return advanced
    }

    /// Whether `advanced(to:boardOutline:)` from an engine on `old` refuses `board` for a board-wide change no primitive row
    /// carries (DF-1546: the editor warms the engine after such a version, as no repour follows it): another document or a
    /// reparse (`Board.isVersion`), rules, classes, nets, layers, copper layers, keep-out restrictions or board cutouts that
    /// differ. `advanced` refuses more (the outline, which is the document's: `PcbDocument.boardOutlineEdit`; components and
    /// their parameters, pours beyond `on(_:)`'s settings, pad stacks): row edits whose own repour asks the engine at once.
    public static func refusesAdvance(from old: Board, to board: Board) -> Bool {
        !(board.document == old.document && board.isVersion(of: old) && board.rules == old.rules && board.classes == old.classes
            && board.copperLayers == old.copperLayers && board.keepoutRestrictions == old.keepoutRestrictions
            && board.boardCutoutRegions == old.boardCutoutRegions && board.boardCutoutShapeRegions == old.boardCutoutShapeRegions
            && PcbDrc.same(board.nets, old.nets) && PcbDrc.same(board.layers, old.layers))
    }

    /// `b`'s polygons differ from `a`'s at most as `on(_:)` allows: the same slots, and per live pour the same name, net, layer and
    /// outline points.
    static func samePours(_ a: Board, _ b: Board) -> Bool {
        if PcbDrc.same(a.polygons, b.polygons) { return true }
        guard a.polygons.slotCount == b.polygons.slotCount else { return false }
        return (0..<a.polygons.slotCount).allSatisfy { s in
            guard a.polygons.isLive(s) == b.polygons.isLive(s) else { return false }
            guard let id = PolygonID(a.document, UInt32(s)), let p = a.polygons[id], let q = b.polygons[id] else { return true }
            return p.name == q.name && p.net == q.net && p.layer == q.layer
                && (p.outline == q.outline || a.shapeOutlines[p.outline].elementsEqual(b.shapeOutlines[q.outline]))
        }
    }

    private enum Stop: Error { case cancelled, refused(Reason) }

    /// Why `polygon`'s row alone keeps it from being rebuilt (the checks that need no engine), nil when none does.
    public static func refusal(of polygon: Polygon) -> Reason? {
        guard polygon.layer.rawValue >> 16 == 0x0100 else { return .notSignalLayer }
        if polygon.isSplitPlane { return .splitPlane }
        if polygon.shelved { return .shelved }
        guard let hatch = hatchAngles[polygon.hatchStyle.lowercased()] else { return .hatched(polygon.hatchStyle) }
        if let hatch, polygon.trackWidth <= 0 || (!hatch.isEmpty && (polygon.pour.gridSize ?? 0) <= 0) { return .hatched(polygon.hatchStyle) }
        return nil
    }

    /// Rebuilds pour `id` with arcs cut to `arcTolerance` ticks of sagitta (default 0.1 mil, the spike's measured setting).
    public func rebuild(_ id: PolygonID, arcTolerance: Double = 1_000) -> Result {
        guard let polygon = board.polygons[id] else { return .refused(.notLive) }
        if let reason = Self.refusal(of: polygon) { return .refused(reason) }
        // `hatch`: nil for Solid (a style missing from `hatchAngles` is refused above).
        let hatch = Self.hatchAngles[polygon.hatchStyle.lowercased()]!
        let stored = pieces[id.slot] ?? []
        WorkCount.record(.pourRebuilds, board.document)
        do throws(Stop) {
            let (copper, lines) = try pour(id.slot, polygon, stored, hatchWidth: hatch == nil ? nil : Double(polygon.trackWidth), tol: arcTolerance)
            return .pieces(try hatch.map { angles throws(Stop) in try tracks(copper, lines, polygon, angles, tol: arcTolerance) } ?? copper)
        } catch {
            switch error {
            case .cancelled: return .cancelled
            case let .refused(reason): return .refused(reason)
            }
        }
    }

    private func checkCancel() throws(Stop) { if Task.isCancelled { throw .cancelled } }

    /// `SWIFTIUM_POUR_STAGES=1` prints one `POUR-STAGES` line per pour over 50 ms with its stage times (R3a).
    static let printsStages = ProcessInfo.processInfo.environment["SWIFTIUM_POUR_STAGES"] == "1"

    /// Stage timer behind `printsStages`.
    struct Stages {
        var lap = ContinuousClock.now, start = ContinuousClock.now, laps: [String] = []
        mutating func mark(_ stage: String) {
            guard PcbPour.printsStages else { return }
            let now = ContinuousClock.now
            laps.append("\(stage)=\(Self.ms(now - lap))")
            lap = now
        }
        func print(_ name: String) {
            guard PcbPour.printsStages, Self.ms(ContinuousClock.now - start) > 50 else { return }
            Swift.print("POUR-STAGES '\(name)' total=\(Self.ms(ContinuousClock.now - start)) " + laps.joined(separator: " "))
        }
        static func ms(_ d: Duration) -> Int { Int(Double(d.components.seconds) * 1e3 + Double(d.components.attoseconds) / 1e15) }
    }

    /// A kept relief spoke's track for a hatched pour (DF-1686): its two ends, its width and the rings it may cover besides the
    /// copper: its pad's and its air gap's (cut to the pour area, less other copper's clearance).
    typealias SpokeLine = (from: P64, to: P64, width: Double, own: [[P64]])

    /// Steps 1-4 of the plan's rebuild. `hatchWidth` (a hatched pour's track width): the kept spokes the hatch inset would lose,
    /// as `SpokeLine`s (none for a solid pour).
    private func pour(_ slot: UInt32, _ polygon: Polygon, _ stored: [Int], hatchWidth: Double?, tol: Double) throws(Stop) -> (copper: [Piece], lines: [SpokeLine]) {
        var stages = Stages()
        defer { stages.print(polygon.name) }
        // 1. Outline.
        let ring = Self.outlineRing(Array(board.shapeOutlines[polygon.outline]), tol: tol)
        guard ring.count >= 3 else { throw .refused(.outline) }
        var area = [ring]
        if boardOutline.count >= 3 {
            // Clipped to the board outline shrunk by `boardGap` + tol (the round joins at reflex corners cut up to tol toward the
            // edge), + tol more when the outline has an arc (a concave arc's chords lie up to tol outside the board).
            let edge = try tree(.union, [Self.outlineRing(boardOutline, tol: tol)], evenOdd: true).rings
            let slack = tol * (boardOutline.contains(where: \.isArc) ? 2 : 1)
            area = try tree(.intersection, area, try grow(edge, -(boardGap + slack), tol)).rings
        }
        try checkCancel()
        stages.mark("outline")
        // 2. Other-net copper and 3. same-net pads and vias.
        let net = polygon.net, pourIndex = polygon.pourIndex ?? -1
        let me = stored.first.map { lands[$0] } ?? lands.first.map { template in
            // An unpoured pour has no land of its own: the rules see one with its net and polygon.
            var l = template
            (l.ref, l.layer, l.net, l.polygon, l.component, l.kind, l.bars, l.shapes) = (PrimitiveRef(.regions, .max), polygon.layer, net, slot, .max, .poly, nil, [])
            return l
        }
        var lo = P64(repeating: .max), hi = P64(repeating: .min)
        for p in ring { lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p) }
        var obstacles: [[P64]] = [], voids: [[P64]] = [], spokes: [[P64]] = [], sameNet: [P64] = []
        // Relief spoke candidates: the stroke, its pad's own air gap, the band one spoke width past that gap, the spoke width, and
        // for a hatched pour's thin spoke its centre line (pad centre, far end) and its pad's rings.
        var candidates: [(spoke: [[P64]], own: [[P64]], band: [[P64]], width: Double, line: (from: P64, toward: P64, pad: [[P64]])?)] = []
        var lines: [SpokeLine] = []
        let meAdmission = me.map { oracle.admission($0, row: rows[$0.ref]) }
        // ponytail: linear box test over all lands (~30k compares per pour); SpatialIndex keys PrimitiveRefs, not lands.
        for (i, l) in lands.enumerated() {
            if i & 1023 == 0 { try checkCancel() }
            guard l.layer == polygon.layer, l.polygon != slot else { continue }
            let b = landBounds[i]
            guard b.0.x <= hi.x + reach, b.1.x >= lo.x - reach, b.0.y <= hi.y + reach, b.1.y >= lo.y - reach else { continue }
            let same = l.bars == nil && net != nil && l.net == net
            if l.kind == .poly {
                // Another pour's stored copper: an obstacle only when it pours first (lower POURINDEX) and has another net.
                let other = Int(l.polygon) < board.polygons.slotCount ? board.polygons.columns.pourIndex[Int(l.polygon)] ?? -1 : -1
                if same || other >= pourIndex { if same { sameNet += l.shapes.flatMap(Self.anchors) }; continue }
            }
            // A keep-out counts only when it bars other copper (a pour's).
            if let bars = l.bars, bars & PcbCopper.Kind.poly.bit == 0 { continue }
            // POUROVERSTYLE 0 (don't pour over same-net objects) and 2 (pour over same-net polygons only) clear same-net tracks
            // and arcs by the Clearance rule, as other-net copper (asked without the net, so a Different Nets rule admits the pair);
            // they are no dead-copper anchor. Same-net polygons stay poured over for 2 (the `.poly` path above); a record without
            // the key pours over, as style 1 (the default).
            let cleared = same && [0, 2].contains(polygon.pour.pourOverStyle) && (l.kind == .track || l.kind == .arc)
            if same && !cleared {
                sameNet += l.shapes.flatMap(Self.anchors)
                guard let found = connectRule(for: l, pour: slot), let rule = found.styles[l.kind] else { continue }
                switch rule.style?.lowercased() {
                case "direct": break
                case "noconnect": for s in l.shapes { obstacles += try grown(s, by: rule.gap, tol) }
                // ponytail: a rule without CONNECTSTYLE (plain or per kind) is read as Relief; no corpus rule lacks it any more.
                case "relief", nil:
                    var own: [[P64]] = []
                    for s in l.shapes { own += try grown(s, by: rule.gap, tol) }
                    voids += own
                    let band = try tree(.difference, try grow(own, rule.width, tol), own).rings
                    let a = Self.anchors(l.shapes[0])
                    guard let first = a.first else { continue }
                    let c = a.count == 2 ? (a[0] &+ a[1]) / P64(2, 2) : first
                    let ext = Double(max(b.1.x - b.0.x, b.1.y - b.0.y)) + 2 * rule.gap + rule.width
                    let rotation = l.ref.kind == .pads ? board.pads.columns.rotation[Int(l.ref.slot)] : 0
                    let n = max(1, rule.entries)
                    // DF-1686: a spoke not wider than the hatch inset (w + 2 tol, + 2 tol of rounding) loses; it gets its own track.
                    let thin = hatchWidth.map { rule.width <= $0 + 4 * tol } ?? false
                    var pad: [[P64]] = []
                    if thin { for s in l.shapes { pad += try grown(s, by: 0, tol) } }
                    for k in 0..<n {
                        let angle = (rotation + (rule.angle45 ? 45 : 0) + Double(k) * 360 / Double(n == 2 ? 2 : 4)) * .pi / 180
                        let e = P64(c.x + Int64(ext * cos(angle)), c.y + Int64(ext * sin(angle)))
                        candidates.append((try stroke([[c, e]], rule.width / 2, .butt, tol), own, band, rule.width, thin ? (c, e, pad) : nil))
                    }
                default: throw .refused(.unmodelledRule(found.name))
                }
                continue
            }
            var gap = 0.0, other = l
            if cleared { other.net = nil }
            if let me, let meAdmission, case let .gap(_, ticks) = oracle.required(me, meAdmission[...], other, oracle.admission(other, row: rows[other.ref])[...]) { gap = ticks }
            for s in l.shapes { obstacles += try grown(s, by: gap, tol, clip: (lo, hi)) }
        }
        for c in cutouts[polygon.layer] ?? [] { obstacles += try tree(.union, c, evenOdd: true).rings }
        // B1807: a board cutout is pulled back from as the outline is (`boardGap`), not poured up to its edge (Altium's DM3370 pour).
        for c in boardCutouts { obstacles += try grow(try tree(.union, c, evenOdd: true).rings, boardGap, tol) }
        try checkCancel()
        stages.mark("scan(\(obstacles.count)obs,\(voids.count)voids,\(sameNet.count)anchors)")
        // Relief spokes as Altium makes them: a spoke stays inside its own pad's air gap and is kept
        // only when, within one spoke width past that gap, it reaches pour copper (not another pad's air gap, not other copper's
        // clearance, not outside the outline). A spoke that would end on nothing, or run into a neighbour's gap, is not made.
        // ponytail: "reaches" = at least a quarter of a width-square of copper in the band; no minimum-entries rule.
        let vb = voids.map(Self.bounds), ob = obstacles.map(Self.bounds)
        // Uniform bucket grid over the pour box, one per ring set; a query lists the rings whose box meets `b`, in ring order.
        // ponytail: sqrt(count) cells per axis (max 64), a box is stored in every cell it covers; a quadtree only if a board shows clumping.
        let cells = min(64, max(1, Int(Double(max(voids.count, obstacles.count)).squareRoot())))
        let cw = max(1, (hi.x - lo.x) / Int64(cells) + 1), ch = max(1, (hi.y - lo.y) / Int64(cells) + 1)
        func cellRange(_ b: (P64, P64)) -> (ClosedRange<Int>, ClosedRange<Int>) {
            func c(_ v: Int64, _ o: Int64, _ s: Int64) -> Int { Int(min(Int64(cells - 1), max(0, (v - o) / s))) }
            return (c(b.0.x, lo.x, cw)...c(b.1.x, lo.x, cw), c(b.0.y, lo.y, ch)...c(b.1.y, lo.y, ch))
        }
        func grid(_ boxes: [(P64, P64)]) -> [[Int]] {
            var g = [[Int]](repeating: [], count: cells * cells)
            for (i, b) in boxes.enumerated() { let (xs, ys) = cellRange(b); for y in ys { for x in xs { g[y * cells + x].append(i) } } }
            return g
        }
        let vg = grid(vb), og = grid(ob)
        func near(_ rings: [[P64]], _ boxes: [(P64, P64)], _ g: [[Int]], _ b: (P64, P64)) -> [[P64]] {
            let (xs, ys) = cellRange(b)
            var hit = Set<Int>()
            for y in ys { for x in xs { hit.formUnion(g[y * cells + x]) } }
            return hit.sorted().compactMap { i in
                let x = boxes[i]
                return x.0.x <= b.1.x && x.1.x >= b.0.x && x.0.y <= b.1.y && x.1.y >= b.0.y ? rings[i] : nil
            }
        }
        // Edge boxes of the pour area: a probe box that meets none, with a corner inside, lies wholly inside, so `∩ area` is a no-op.
        let areaEdges: [(P64, P64)] = area.flatMap { r in r.indices.map { i in
            let a = r[i], b = r[(i + 1) % r.count]
            return (pointwiseMin(a, b), pointwiseMax(a, b))
        } }
        for (i, c) in candidates.enumerated() {
            if i & 255 == 0 { try checkCancel() }
            let inside = try tree(.intersection, c.spoke, c.own).rings
            var probe = try tree(.intersection, c.spoke, c.band).rings
            guard !inside.isEmpty, !probe.isEmpty else { continue }
            var b = Self.bounds(probe.flatMap { $0 })
            let wholly = !areaEdges.contains { $0.0.x <= b.1.x && $0.1.x >= b.0.x && $0.0.y <= b.1.y && $0.1.y >= b.0.y } && Self.contains(area, b.0)
            if !wholly {
                probe = try tree(.intersection, probe, area).rings
                guard !probe.isEmpty else { continue }
                b = Self.bounds(probe.flatMap { $0 })
            }
            let reach = try tree(.difference, probe, near(voids, vb, vg, b) + near(obstacles, ob, og, b)).rings
            guard reach.reduce(0, { $0 + abs(PolygonBoolean.area($1)) }) > c.width * c.width / 4 else { continue }
            spokes += inside
            if let line = c.line, let w = hatchWidth {
                // Swiftium's choice: from the pad centre to w/2 + tol past the air gap (the far end of `inside`), where the inset's
                // ring track around the relief crosses the spoke's centre line.
                let d = (x: Double(line.toward.x - line.from.x), y: Double(line.toward.y - line.from.y)), length = hypot(d.x, d.y)
                guard length > 0, let edge = inside.joined().map({ (Double($0.x - line.from.x) * d.x + Double($0.y - line.from.y) * d.y) / length }).max() else { continue }
                let t = (edge + w / 2 + tol) / length
                let gap = try tree(.difference, try tree(.intersection, c.own, area).rings, near(obstacles, ob, og, Self.bounds(c.own.flatMap { $0 }))).rings
                lines.append((line.from, P64(line.from.x + Int64((t * d.x).rounded()), line.from.y + Int64((t * d.y).rounded())), c.width, line.pad + gap))
            }
        }
        stages.mark("spokes(\(spokes.count)/\(candidates.count))")
        // 4. Removals, as the record says: the neck opening runs with the difference and relief, per tile.
        let settings = polygon.pour
        let neck = settings.removeNecks == true ? settings.neckWidthThreshold.map(Double.init).flatMap { $0 > 0 ? $0 : nil } : nil
        let islands = try tiled(area, obstacles, voids: voids, spokes: spokes, neck: neck, lo: lo, hi: hi, tol: tol, stages: &stages)
        try checkCancel()
        let areaLimit = settings.removeIslandsByArea == true ? settings.areaThreshold ?? 0 : 0
        let removeDead = settings.removeDead == true && net != nil
        var out: [Piece] = []
        for island in islands {
            let filled = abs(PolygonBoolean.area(island.outer)) - island.holes.reduce(0) { $0 + abs(PolygonBoolean.area($1)) }
            if filled < areaLimit { continue }
            // ponytail: dead copper is an island with no same-net anchor point inside; Altium may follow connectivity through other copper.
            if removeDead {
                let (a, b) = Self.bounds(island.outer)
                if !sameNet.contains(where: { a.x <= $0.x && $0.x <= b.x && a.y <= $0.y && $0.y <= b.y && Self.contains([island.outer] + island.holes, $0) }) { continue }
            }
            out.append(island)
        }
        try checkCancel()
        stages.mark("islands")
        return (out, lines)
    }

    /// The first PolygonConnect rule whose scopes take `land` and the pour, in either order.
    func connectRule(for land: PcbCopper.Land, pour: UInt32) -> ConnectRule? {
        let o = rows[land.ref].map { oracle.evaluator.object($0, as: land.ref) } ?? oracle.evaluator.object(land.ref)
        return connect.first { $0.takes(o, pour: pour) }
    }

    // MARK: - Tiles (R3a)

    /// `SWIFTIUM_POUR_GRID=n` forces an n by n grid (1: the plain whole-copper path), for measurements.
    static let gridOverride = ProcessInfo.processInfo.environment["SWIFTIUM_POUR_GRID"].flatMap { Int($0) }
    /// Obstacles per tile the automatic grid aims at.
    static let obstaclesPerTile = 200.0

    /// The copper of steps 2-4a on `area` (bounds `lo`...`hi`): the difference with `obstacles`, the reliefs and the neck
    /// opening at `neck`. Each stage only looks as far as the neck width, so a pour with many obstacles is cut into a k by k
    /// grid: each tile runs on its window (the tile grown by the neck width, twice the arc tolerance and 1 mil, with the
    /// obstacles, voids and spokes whose box meets it) and is clipped back to the tile. An island that does not reach a seam is
    /// final; the outers of those that do are unioned (no holes: a union with thousands of relief and clearance holes cost as
    /// much as the tiles) and their holes go back into the merged island that holds them. The same copper up to Clipper's
    /// rounding along the seams, without whole-copper offsets or booleans. `grid` (tests) or `gridOverride` force k.
    private func tiled(_ area: [[P64]], _ obstacles: [[P64]], voids: [[P64]], spokes: [[P64]], neck: Double?, lo: P64, hi: P64, tol: Double,
                       stages: inout Stages) throws(Stop) -> [Piece] {
        let margin = Int64((neck ?? 0) + 2 * tol + Self.mil), side = max(hi.x - lo.x, hi.y - lo.y)
        let auto = min(Int((Double(obstacles.count) / Self.obstaclesPerTile).squareRoot().rounded(.up)), Int(side / (4 * margin)))
        let k = max(1, grid ?? Self.gridOverride ?? auto)
        if k == 1 { return Self.islands(try local(area, obstacles, voids, spokes, neck: neck, tol: tol, stages: &stages)) }
        let ob = obstacles.map(Self.bounds), vb = voids.map(Self.bounds), sb = spokes.map(Self.bounds), m = P64(repeating: margin)
        // Cut lines; the outer tiles reach past the area so the outline's own edges are never cut.
        func cuts(_ a: Int64, _ b: Int64) -> [Int64] { [a - margin] + (1..<k).map { a + (b - a) * Int64($0) / Int64(k) } + [b + margin] }
        let xs = cuts(lo.x, hi.x), ys = cuts(lo.y, hi.y)
        /// Tile `t`'s islands, each flagged when it reaches a seam.
        @Sendable func tile(_ t: Int) throws(Stop) -> [(Piece, Bool)] {
            let (i, j) = (t / k, t % k)
            let core = (P64(xs[i], ys[j]), P64(xs[i + 1], ys[j + 1])), window = (core.0 &- m, core.1 &+ m)
            let a = try tree(.intersection, area, [Self.rect(window)]).rings
            guard !a.isEmpty else { return [] }
            func pick(_ rings: [[P64]], _ boxes: [(P64, P64)]) -> [[P64]] {
                zip(rings, boxes).compactMap { r, b in b.0.x <= window.1.x && b.1.x >= window.0.x && b.0.y <= window.1.y && b.1.y >= window.0.y ? r : nil }
            }
            var none = Stages()
            let c = try local(a, pick(obstacles, ob), pick(voids, vb), pick(spokes, sb), neck: neck, tol: tol, stages: &none)
            return Self.islands(try tree(.intersection, c.rings, [Self.rect(core)])).map { island in
                let (a, b) = Self.bounds(island.outer)
                return (island, (i > 0 && a.x <= core.0.x) || (i < k - 1 && b.x >= core.1.x) || (j > 0 && a.y <= core.0.y) || (j < k - 1 && b.y >= core.1.y))
            }
        }
        // Tiles run on at most `activeProcessorCount - 1` threads (the scheduler also runs pours side by side). Only the caller's
        // thread sees the task, so its `checkCancel` between tiles (and between a tile's stages) stops the others' next tile.
        // ponytail: no limit shared with the scheduler's parallel pours (DF-1421); a process-wide tile limiter if cores oversubscribe.
        let count = k * k, workers = max(1, min(count, ProcessInfo.processInfo.activeProcessorCount - 1))
        let next = Atomic(0), stop = Atomic(false), failure = Mutex<Stop?>(nil)
        let results = Mutex([[(Piece, Bool)]](repeating: [], count: count))
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while !stop.load(ordering: .relaxed) {
                let t = next.add(1, ordering: .relaxed).oldValue
                guard t < count else { return }
                do throws(Stop) {
                    try checkCancel()
                    let r = try tile(t)
                    results.withLock { $0[t] = r }
                } catch {
                    failure.withLock { $0 = $0 ?? error }
                    stop.store(true, ordering: .relaxed)
                }
            }
        }
        if let error = failure.withLock({ $0 }) { throw error }
        // Final islands, the outers of seam islands, and each seam island's holes with the first point of its first hole.
        var out: [Piece] = [], seam: [[P64]] = [], held: [(P64, [[P64]])] = []
        for (island, reaches) in results.withLock({ $0 }).joined() {
            guard reaches else { out.append(island); continue }
            seam.append(island.outer)
            if let p = island.holes.first?.first { held.append((p, island.holes)) }
        }
        stages.mark("tiles(\(k)x\(k),\(workers)threads)")
        try checkCancel()
        // G4: the flat union and the holes placed here; Clipper's PolyTree cost a third of the union on TI.
        // A hole that more than one outer could own (an island inside another's hole) takes the PolyTree path.
        var merged: [Piece]
        if let flat = PolygonBoolean.tree(.union, seam, nested: false).flatMap(Self.islands(flat:)) { merged = flat }
        else { merged = Self.islands(try tree(.union, seam)) }
        stages.mark("union(\(seam.count)seam)")
        let boxes = merged.map { Self.bounds($0.outer) }
        for (p, holes) in held {
            // A hole lies inside its island's filled area, so inside exactly one merged island's.
            // ponytail: a hole is placed by its first vertex; a hole touching its outer there can land on a touching neighbour or refuse .geometry (not in the corpus); test a second vertex when near.count > 1 if it shows.
            let near = merged.indices.filter { boxes[$0].0.x <= p.x && p.x <= boxes[$0].1.x && boxes[$0].0.y <= p.y && p.y <= boxes[$0].1.y }
            guard let m = near.count == 1 ? near[0] : near.first(where: { Self.contains([merged[$0].outer] + merged[$0].holes, p) }) else { throw .refused(.geometry) }
            merged[m].holes += holes
        }
        stages.mark("holes")
        return out + merged
    }

    /// Steps 2-4a on one window: the difference, the reliefs, the neck opening.
    private func local(_ area: [[P64]], _ obstacles: [[P64]], _ voids: [[P64]], _ spokes: [[P64]], neck: Double?, tol: Double,
                       stages: inout Stages) throws(Stop) -> PolygonBoolean.Tree {
        var copper = try tree(.difference, area, obstacles)
        try checkCancel()
        stages.mark("difference")
        if !voids.isEmpty {
            // Relief: the void around the pad, minus the spokes inside it.
            let a = copper.rings
            let kept = try tree(.intersection, try tree(.intersection, spokes, voids).rings, a)
            copper = try tree(.union, try tree(.difference, a, voids).rings + kept.rings)
        }
        try checkCancel()
        stages.mark("relief")
        if let w = neck {
            // An opening at the neck width.
            copper = try tree(.union, try grow(try grow(copper.rings, -w / 2, tol), w / 2, tol))
        }
        stages.mark("neck")
        return copper
    }

    // MARK: - Hatch (R3b)

    /// Hatch directions in degrees by lowercased `HATCHSTYLE`: nil for Solid, none for None (outline tracks only).
    static let hatchAngles: [String: [Double]?] = ["solid": nil, "45degree": [45, -45], "90degree": [0, 90], "horizontal": [0], "vertical": [90], "none": []]

    /// A hatched pour's tracks over its solid copper `copper`: R' = `copper` inset by half the track width, one track per edge of
    /// every R' ring (outers and holes), and lines `GRIDSIZE` apart in each of `angles` clipped to R' (even-odd crossings), each
    /// `TRACKWIDTH` wide; tracks shorter than `MINPRIMLENGTH` dropped. Then one track per `lines` entry (a kept relief spoke the
    /// inset loses, DF-1686) at the spoke's own width, never dropped by `MINPRIMLENGTH` (its pad would lose its connection), kept
    /// only when its stroke, grown by `tol`, lies inside `copper`, its pad or its air gap (up to a 20-tick opening). Stroked, they
    /// stay inside `copper` (the spoke tracks: or their pad and air gap).
    // ponytail: a Guess until native specimen Pour-7: line phase from the board origin, ring edges as Clipper cuts
    // them (no USEOCTAGONS surrounds, no arc records), spoke track ends, track order; Pour-7 corrects it.
    private func tracks(_ copper: [Piece], _ lines: [SpokeLine], _ polygon: Polygon, _ angles: [Double], tol: Double) throws(Stop) -> [Piece] {
        let w = Double(polygon.trackWidth), pitch = Double(polygon.pour.gridSize ?? 0)
        // + tol: the inset's round joins cut up to tol toward the copper's edge (as `grown`).
        let inset = try tree(.union, try grow(copper.flatMap { [$0.outer] + $0.holes }, -(w / 2 + tol), tol)).rings
        try checkCancel()
        var ends: [(P64, P64)] = inset.flatMap { r in r.indices.map { (r[$0], r[($0 + 1) % r.count]) } }
        for degrees in angles {
            // Lines n.p = k * pitch (n the line's normal), each cut where the rings cross it, the crossings paired in order along d.
            let a = degrees * .pi / 180, d = (x: cos(a), y: sin(a)), n = (x: -sin(a), y: cos(a))
            func s(_ p: P64) -> Double { n.x * Double(p.x) + n.y * Double(p.y) }
            let all = inset.joined().map(s)
            guard let lo = all.min(), let hi = all.max() else { continue }
            for k in Int((lo / pitch).rounded(.up))...max(Int((lo / pitch).rounded(.up)), Int((hi / pitch).rounded(.down))) {
                let c = Double(k) * pitch
                var t: [Double] = []
                for r in inset {
                    for i in r.indices {
                        let p = r[i], q = r[(i + 1) % r.count], sp = s(p), sq = s(q)
                        guard (sp > c) != (sq > c) else { continue }
                        let f = (c - sp) / (sq - sp)
                        t.append(d.x * (Double(p.x) + f * Double(q.x - p.x)) + d.y * (Double(p.y) + f * Double(q.y - p.y)))
                    }
                }
                t.sort()
                func point(_ u: Double) -> P64 { P64(Int64((c * n.x + u * d.x).rounded()), Int64((c * n.y + u * d.y).rounded())) }
                for j in stride(from: 0, to: t.count - 1, by: 2) { ends.append((point(t[j]), point(t[j + 1]))) }
            }
            try checkCancel()
        }
        let shortest = Double(polygon.pour.minPrimLength ?? 0)
        var out = ends.compactMap { a, b in
            let length = hypot(Double(b.x - a.x), Double(b.y - a.y))
            return length > 0 && length >= shortest ? Piece(outer: [a, b], holes: [], width: polygon.trackWidth) : nil
        }
        let boxes = lines.isEmpty ? [] : copper.map { (Self.bounds($0.outer), $0.holes.map(Self.bounds)) }
        for line in lines {
            let hull = try stroke([[line.from, line.to]], line.width / 2 + tol, .round, tol), b = Self.bounds(hull.flatMap { $0 })
            func meets(_ x: (P64, P64)) -> Bool { x.0.x <= b.1.x && x.1.x >= b.0.x && x.0.y <= b.1.y && x.1.y >= b.0.y }
            let near = copper.indices.filter { meets(boxes[$0].0) }.flatMap { i in
                [copper[i].outer] + zip(copper[i].holes, boxes[i].1).compactMap { meets($1) ? $0 : nil }
            }
            let solid = try tree(.union, near, evenOdd: true).rings
            // The stroke grown by tol (it holds the exact stroke: the round caps' chords cut up to tol inside) must lie in R, its pad
            // or its air gap; what is left must vanish in an opening of 20 ticks (Clipper's rounding slivers), so the end cap never
            // reaches past R into another net's clearance.
            let rest = try tree(.difference, hull, solid + line.own).rings
            if !rest.isEmpty, try !grow(rest, -20, tol).isEmpty { continue }
            out.append(Piece(outer: [line.from, line.to], holes: [], width: Int64(line.width.rounded())))
        }
        return out
    }

    static func bounds(_ ring: [P64]) -> (P64, P64) {
        ring.reduce((P64(repeating: .max), P64(repeating: .min))) { (pointwiseMin($0.0, $1), pointwiseMax($0.1, $1)) }
    }

    /// The box `b` as a counter-clockwise ring.
    static func rect(_ b: (P64, P64)) -> [P64] { [b.0, P64(b.1.x, b.0.y), b.1, P64(b.0.x, b.1.y)] }

    // MARK: - Comparison

    /// The pour's stored pieces unioned, nil when Clipper fails.
    func storedCopper(_ id: PolygonID) -> PolygonBoolean.Tree? {
        var rings: [[P64]] = []
        for i in pieces[id.slot] ?? [] {
            for s in lands[i].shapes {
                guard case let .polygon(r, nonZero) = s.core, let t = PolygonBoolean.tree(.union, r, evenOdd: !nonZero) else { continue }
                rings += t.rings
            }
        }
        return PolygonBoolean.tree(.union, rings)
    }

    /// `rebuilt` against pour `id`'s stored copper (the spike's and the corpus tests' comparison); nil when Clipper fails.
    /// Region pieces only (stored tracks and arcs are not read).
    public func compare(_ rebuilt: [Piece], with id: PolygonID) -> Match? {
        guard let stored = storedCopper(id), let xor = PolygonBoolean.tree(.xor, rebuilt.flatMap { [$0.outer] + $0.holes }, stored.rings) else { return nil }
        let ratio = stored.area > 0 ? xor.area / stored.area : xor.area > 0 ? .infinity : 0
        return Match(xorRatio: ratio, islands: rebuilt.count, storedIslands: stored.islandCount)
    }

    /// Delta B (R2b): pour `id`'s stored region pieces removed (`BoardDelta.applied` removes their shape twins with them) and one
    /// region row per rebuilt piece appended: header polygon `id`, the pour's layer and net, kind 0, the flags of a stored piece
    /// (the pour's own, else another pour's on its layer, else any pour's, else the header default) with that piece as `like`, so
    /// the writer clones its record. Pure; nil when the pour is not live.
    /// R3b: the pour's owned tracks, arcs and fills go too (a hatched pour's pieces, or a hatched pour poured solid again), and a
    /// track piece (`width` > 0) is one track row: same header polygon, layer and net, the flags of the pour's first owned track
    /// (else the header default) with that track as `like`.
    public static func delta(_ id: PolygonID, pieces: [Piece], on board: Board) -> BoardDelta? {
        guard let polygon = board.polygons[id] else { return nil }
        let r = board.regions, h = r.header
        let owned = (0..<r.slotCount).filter { r.isLive($0) && h.polygon[$0] == id.slot }
        func piece(_ s: Int) -> Bool { r.isLive(s) && board.polygons.isLive(Int(h.polygon[s])) }
        let like = owned.first ?? (0..<r.slotCount).first { piece($0) && h.layer[$0] == polygon.layer } ?? (0..<r.slotCount).first(where: piece)
        let header = PrimitiveHeader(layer: polygon.layer, flags: like.map { h.flags[$0] } ?? PrimitiveHeader(layer: polygon.layer).flags, net: polygon.net, polygon: id)
        let others = [PrimitiveKind.tracks, .arcs, .fills].flatMap { kind in
            let t = board.table(kind)
            return (0..<t.slotCount).filter { t.isLive($0) && t.header.polygon[$0] == id.slot }.map { PrimitiveRef(kind, UInt32($0)) }
        }
        let track = board.tracks.header, trackLike = others.first { $0.kind == .tracks }
        let trackHeader = PrimitiveHeader(layer: polygon.layer, flags: trackLike.map { track.flags[Int($0.slot)] } ?? PrimitiveHeader(layer: polygon.layer).flags, net: polygon.net, polygon: id)
        func points(_ ring: [P64]) -> [SchematicPoint] { ring.map { SchematicPoint(x: $0.x, y: $0.y) } }
        return BoardDelta(added: pieces.map { p in
            guard p.width > 0, p.outer.count == 2 else {
                return .init(.region(header: header, kind: 0, outline: points(p.outer), holes: p.holes.map(points)), like: like.map { .init(.regions, UInt32($0)) })
            }
            let (a, b) = (p.outer[0], p.outer[1])
            return .init(.track(Track(header: trackHeader, startX: a.x, startY: a.y, endX: b.x, endY: b.y, width: p.width)), like: trackLike)
        }, removed: Set(owned.map { .init(.regions, UInt32($0)) } + others))
    }

    /// Whether delta B `b` (`delta`'s) adds exactly what it removes (I2): the pour's owned rows are region rows and track rows only, and
    /// its regions (slot order) and tracks (slot order) equal the added ones in piece order, header (layer, net, flags), kind, contours
    /// and ends included. The engine is deterministic, so an identical rebuild of a landed repour compares equal.
    public static func stores(_ b: BoardDelta, on board: Board) -> Bool {
        let stored = b.removed.sorted()
        guard stored.allSatisfy({ $0.kind == .regions || $0.kind == .tracks }) else { return false }
        func rows(_ kind: PrimitiveKind) -> [LibraryPrimitive?] { stored.filter { $0.kind == kind }.map { BoardDelta.row(kind, Int($0.slot), in: board) } }
        func isTrack(_ a: BoardDelta.Added) -> Bool { if case .track = a.row { true } else { false } }
        return b.added.filter { !isTrack($0) }.map { Optional($0.row) } == rows(.regions) && b.added.filter(isTrack).map { Optional($0.row) } == rows(.tracks)
    }

    /// `pieces` drawn as pour `id` on `board` (pour-fields P4a, the Polygon modal's draft preview, never landed): a region piece as
    /// its rings (the CPU thumbnail fills contours, no mesh), a track piece as a track, identity `.polygon(slot)` as no row holds
    /// them; no piece draws the pour's outline.
    public static func sceneObjects(_ id: PolygonID, pieces: [Piece], on board: Board) -> [PCBSceneObject] {
        guard let polygon = board.polygons[id] else { return [] }
        func point(_ p: P64) -> ScenePoint { ScenePoint(x: Double(p.x), y: Double(p.y)) }
        let objects = pieces.map { p in
            let geometry: SceneGeometry = p.width > 0 && p.outer.count == 2
                ? .track(start: point(p.outer[0]), end: point(p.outer[1]), width: Double(p.width))
                : .polygon(contours: [p.outer.map(point)] + p.holes.map { $0.map(point) }, mesh: SceneMesh(vertices: [], indices: []))
            var object = PCBSceneObject(identity: .polygon(id.slot), layer: .pcb(polygon.layer), geometry: geometry)
            object.net = polygon.net
            return object
        }
        return objects.isEmpty ? PCBSceneBuilder.polygonOutline(id.slot, in: board) : objects
    }

    // MARK: - Geometry

    private func tree(_ op: PolygonBoolean.Operation, _ a: [[P64]], _ b: [[P64]] = [], evenOdd: Bool = false) throws(Stop) -> PolygonBoolean.Tree {
        guard let t = PolygonBoolean.tree(op, a, b, evenOdd: evenOdd) else { throw .refused(.geometry) }
        return t
    }

    private func grow(_ rings: [[P64]], _ delta: Double, _ tol: Double) throws(Stop) -> [[P64]] {
        guard let r = PolygonBoolean.offset(rings, by: delta, arcTolerance: tol) else { throw .refused(.geometry) }
        return r
    }

    private func stroke(_ paths: [[P64]], _ delta: Double, _ end: PolygonBoolean.End, _ tol: Double) throws(Stop) -> [[P64]] {
        guard let r = PolygonBoolean.offset(openPaths: paths, by: delta, end: end, arcTolerance: tol) else { throw .refused(.geometry) }
        return r
    }

    /// A kernel shape grown by `extra` ticks beyond its own sweep radius, round joins and ends, as a ring set that CONTAINS the
    /// exact grown shape (R3c fix, verifier High 2): the round joins and ends put their vertices on the radius-d circle and the
    /// chords cut up to `tol` inside it, so a positive growth runs at d + tol (+ the core's own `error`); a flattened arc centreline
    /// adds its chords' sagitta (`tol`) on top. Clipper's rounding to whole ticks stays within the DRC's 40-tick tolerance.
    /// A polygon above 256 vertices is first cut to `clip` (the pour's box) grown by d: exact inside that box (G2, lane C).
    private func grown(_ s: Shape, by extra: Double, _ tol: Double, clip: (P64, P64)? = nil) throws(Stop) -> [[P64]] {
        let exact = Double(s.radius) + extra, d = exact > 0 ? exact + tol + Double(s.error) : exact
        switch s.core {
        case let .segment(a, b): return d > 0 ? try stroke([a == b ? [a] : [a, b]], d, .round, tol) : []
        case let .convex(points): return try grow([points], d, tol)
        case let .arc(c, r, s0, s1):
            var sweep = (s1 - s0).truncatingRemainder(dividingBy: 360)
            if sweep <= 0 { sweep += 360 }
            let start = s0 * .pi / 180, rr = Double(r)
            let first = P64(Int64((Double(c.x) + rr * cos(start)).rounded()), Int64((Double(c.y) + rr * sin(start)).rounded()))
            let path = [first] + Self.arcPoints(cx: Double(c.x), cy: Double(c.y), r: rr, start: start, sweep: sweep * .pi / 180, tol: tol)
            return d > 0 ? try stroke([path], d + tol, .round, tol) : []
        case let .polygon(rings, nonZero):
            var normal = try tree(.union, rings, evenOdd: !nonZero).rings
            if let clip, normal.reduce(0, { $0 + $1.count }) > 256 {
                let m = P64(repeating: Int64(max(0, d) + 2 * tol + Self.mil))
                normal = try tree(.intersection, normal, [Self.rect((clip.0 &- m, clip.1 &+ m))]).rings
            }
            return d > 0 ? try grow(normal, d, tol) : normal
        }
    }

    /// Points of a land a same-net island must contain to be live (dead-copper removal).
    static func anchors(_ s: Shape) -> [P64] {
        switch s.core {
        case let .segment(a, b): return [a, b]
        case let .convex(p): return [p.reduce(P64(0, 0), &+) / P64(repeating: Int64(max(1, p.count)))]
        case let .arc(c, r, s0, _):
            let a = s0 * .pi / 180
            return [P64(c.x + Int64(Double(r) * cos(a)), c.y + Int64(Double(r) * sin(a)))]
        case let .polygon(rings, _): return rings.first?.first.map { [$0] } ?? []
        }
    }

    /// The tree's islands: each outer with the holes that follow it.
    static func islands(_ t: PolygonBoolean.Tree) -> [Piece] {
        var out: [Piece] = []
        for (r, hole) in zip(t.rings, t.holes) {
            if hole, !out.isEmpty { out[out.count - 1].holes.append(r) } else { out.append(Piece(outer: r, holes: [])) }
        }
        return out
    }

    /// `islands` of a `nested: false` result (G4): each hole goes to the one outer whose box holds the hole's box. Outers in
    /// Clipper's order. nil when no outer or several outers hold it (an island inside another's hole): the caller then uses the
    /// PolyTree, so no hole is ever placed by a point test.
    static func islands(flat t: PolygonBoolean.Tree) -> [Piece]? {
        var out: [Piece] = [], boxes: [(P64, P64)] = []
        for (r, hole) in zip(t.rings, t.holes) where !hole { out.append(Piece(outer: r, holes: [])); boxes.append(bounds(r)) }
        for (r, hole) in zip(t.rings, t.holes) where hole {
            let (a, b) = bounds(r)
            let near = out.indices.filter { boxes[$0].0.x <= a.x && b.x <= boxes[$0].1.x && boxes[$0].0.y <= a.y && b.y <= boxes[$0].1.y }
            guard near.count == 1 else { return nil }
            out[near[0]].holes.append(r)
        }
        return out
    }

    /// Even-odd point test over an island's rings.
    static func contains(_ rings: [[P64]], _ p: P64) -> Bool {
        var inside = false
        let px = Double(p.x), py = Double(p.y)
        for r in rings {
            var j = r.count - 1
            for i in r.indices {
                let a = r[i], b = r[j]
                if (Double(a.y) > py) != (Double(b.y) > py),
                   px < (Double(b.x) - Double(a.x)) * (py - Double(a.y)) / (Double(b.y) - Double(a.y)) + Double(a.x) { inside.toggle() }
                j = i
            }
        }
        return inside
    }

    /// A polygon outline as one ring, arcs cut to `tol` ticks of sagitta. An arc vertex bends either the edge to the next vertex
    /// (polygon) or from the previous one (shape region): whichever endpoints match within 0.1 mil is used.
    // ponytail: an arc whose ends match neither edge is kept as its straight edge (the spike's behaviour; `simple` has one).
    static func outlineRing(_ input: [ShapeVertex], tol: Double) -> [P64] {
        var v = input
        if v.count > 1, v[0].x == v[v.count - 1].x, v[0].y == v[v.count - 1].y { v.removeLast() }
        var ring: [P64] = []
        func arc(_ a: ShapeVertex, from p: ShapeVertex, to q: ShapeVertex) -> [P64]? {
            let r = Double(a.radius), cx = Double(a.centerX), cy = Double(a.centerY)
            guard r > 0 else { return nil }
            let s = a.startAngle * .pi / 180
            var sweep = (a.endAngle - a.startAngle).truncatingRemainder(dividingBy: 360)
            if sweep <= 0 { sweep += 360 }
            sweep *= .pi / 180
            func near(_ t: Double, _ q: ShapeVertex) -> Bool { hypot(cx + r * cos(t) - Double(q.x), cy + r * sin(t) - Double(q.y)) <= 1_000 }
            if near(s, p), near(s + sweep, q) { return arcPoints(cx: cx, cy: cy, r: r, start: s, sweep: sweep, tol: tol) }
            if near(s + sweep, p), near(s, q) { return arcPoints(cx: cx, cy: cy, r: r, start: s + sweep, sweep: -sweep, tol: tol) }
            return nil
        }
        for i in v.indices {
            let a = v[i], b = v[(i + 1) % v.count]
            ring.append(P64(a.x, a.y))
            if a.isArc || b.isArc, let points = (a.isArc ? arc(a, from: a, to: b) : nil) ?? (b.isArc ? arc(b, from: a, to: b) : nil) {
                ring += points.dropLast()
            }
        }
        return ring
    }

    /// Points of an arc (radians), the first excluded, chord sagitta at most `tol` ticks.
    static func arcPoints(cx: Double, cy: Double, r: Double, start: Double, sweep: Double, tol: Double) -> [P64] {
        let step = r > tol ? 2 * acos(max(-1, 1 - tol / r)) : .pi / 2
        let n = max(1, Int((abs(sweep) / step).rounded(.up)))
        return (1...n).map { i in
            let a = start + sweep * Double(i) / Double(n)
            return P64(Int64((cx + r * cos(a)).rounded()), Int64((cy + r * sin(a)).rounded()))
        }
    }
}
