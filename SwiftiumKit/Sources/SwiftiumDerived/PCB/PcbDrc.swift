// The design rule check as a value per board version (C7 `PcbDrc`, batch C 4b; drc-connectivity 2.5): the Clearance and Width
// passes of `PcbRuleCheck` (moved here, same decisions, same output through `report`), every violation keyed, the copper
// connectivity fed by the same neighbour pass, and `advanced(to:)`, which drops what named a changed or removed row, builds lands
// for the changed and added rows only and tests them against their committed neighbours through the session's `SpatialIndex`.
// `preview(_:)` is the same pass on a fork, pure. The batch `PcbRuleCheck.run` is `PcbDrc(...).report(cap:)`.
import Foundation
import Synchronization
import SwiftiumGeometry
import SwiftiumModel

public struct PcbDrc: Sendable {
    public typealias Violation = PcbRuleCheck.Violation

    // State layout (drc-stack 2026-11-25): a `PcbDrc` stays a few words wide. Debug frames keep a stack slot per copy and
    // temporary: inline, the state was 3,240 bytes (board 744, oracle 984, evaluator 792) and `advanced` took a 243 KB frame
    // of the 512 KB Swift Testing task stack. Only the lands and violations core stays inline; the board, the rules and
    // every kind's state sit behind one copy-on-write box (`State`, the `Table` pattern), the set-once ones as `let`.
    // A new kind puts its state in `State`, never inline here (`stateStaysAFewWords` bounds the size).
    private struct State: Sendable {
        var board: Board
        let rules: [PcbRules.Rule], oracle: PcbRuleOracle, reach: Double, wantsConnectivity: Bool
        let reasons: [[String]], waived: [Set<Set<PcbRuleCheck.WaiverObject>>], tied: [UInt32: Set<NetID>], pairNets: Set<UInt32>
        let planes: Planes, boardEdges: BoardEdges, boardRegion: BoardRegion, creepageObstacles: CreepageObstacles
        var connectivity: PcbConnectivity, index: SpatialIndex?, counts: Counts
        var overCap = Set<NetID>(), unroutedKeys: [NetID: [Violation.Key]] = [:]
        var polygonPieces: [UInt32: Int] = [:]
        var netRoutes: [UInt32: NetRoute] = [:], matchedGroups: [Set<UInt32>] = [], pairPartner: [UInt32: UInt32] = [:]
        var diffPairs = DiffPairs(), placed = PlacementCache(), roomRows = PlacementCache(), masks = MaskOpenings(), silk = MaskOpenings()
        var copperFlags: [PrimitiveRef: PcbCopper.Flags]?, copperUnpoured = 0
        var unreported: [Int: String] = [:]
    }
    private final class Box: @unchecked Sendable {  // Mutated only through `state`, once uniquely referenced.
        var state: State
        init(_ state: State) { self.state = state }
    }
    private var box: Box
    private var state: State {
        _read { yield box.state }
        _modify { if !isKnownUniquelyReferenced(&box) { box = Box(box.state) }; yield &box.state }
    }

    /// The board version this state describes.
    public internal(set) var board: Board { _read { yield state.board } _modify { yield &state.board } }
    /// The rules checked, in the order given (`PcbRuleCheck.Report.results`, `Violation.Key.rule`).
    public var rules: [PcbRules.Rule] { state.rules }
    /// Every violation, uncapped, keyed. `report` orders them as the batch run does.
    public internal(set) var violations: [Violation.Key: Violation] = [:]
    /// Insertion order of `violations` (the batch order within a rule; ties in `Worst` keep it).
    var order: [Violation.Key] = []
    /// Broken nets above the connectivity graph's `ratsnestCap` at their last `unrouted`: no line was drawn for them.
    var overCap: Set<NetID> { _read { yield state.overCap } _modify { yield &state.overCap } }
    /// The Un-Routed Net keys of each net, so an advance recomputes only the nets it touched (DF-841).
    var unroutedKeys: [NetID: [Violation.Key]] { _read { yield state.unroutedKeys } _modify { yield &state.unroutedKeys } }
    /// The copper's unpoured count (`advancePolygons`, `PcbPolygonCheck.swift`): live pieces per polygon slot.
    var polygonPieces: [UInt32: Int] { _read { yield state.polygonPieces } _modify { yield &state.polygonPieces } }
    /// The length kinds (`PcbLengthCheck.swift`): per net slot its live routed rows and length, only with a Length rule.
    public internal(set) var netRoutes: [UInt32: NetRoute] { _read { yield state.netRoutes } _modify { yield &state.netRoutes } }
    /// MatchedLengths: each rule's group (member nets, by position in `oracle.matchedLengths`) and the saved pairs' net slots both ways.
    public internal(set) var matchedGroups: [Set<UInt32>] { _read { yield state.matchedGroups } _modify { yield &state.matchedGroups } }
    public internal(set) var pairPartner: [UInt32: UInt32] { _read { yield state.pairPartner } _modify { yield &state.pairPartner } }
    /// DiffPairsRouting (`PcbDiffPairCheck.swift`): the resolved saved pairs, their governing rules and violation keys.
    public internal(set) var diffPairs: DiffPairs { _read { yield state.diffPairs } _modify { yield &state.diffPairs } }
    /// The copper graph of the same pass (empty when the state was built without connectivity).
    public internal(set) var connectivity: PcbConnectivity { _read { yield state.connectivity } _modify { yield &state.connectivity } }
    /// The spatial index of `board`, when the state is kept live (`advanced` stores the one it is given; `preview` reads it).
    public internal(set) var index: SpatialIndex? { _read { yield state.index } _modify { yield &state.index } }
    public var oracle: PcbRuleOracle { state.oracle }
    /// drc-view U4: rule positions checked but not reported, with the reason their `report` result gives (the board's Rules To
    /// Check, `PcbRulesToCheck.off`). The rules and the oracle stay whole (routing and pours read every enabled rule); only
    /// `report`, `reportedViolations` and `preview` leave these rules out. Kept by `advanced`.
    public var unreported: [Int: String] { _read { yield state.unreported } _modify { yield &state.unreported } }
    /// `violations` without the `unreported` rules' and the waived ones (`isWaived`): what the canvas marks and counts.
    public var reportedViolations: [Violation] {
        unreported.isEmpty && !waives ? Array(violations.values) : violations.values.filter { unreported[$0.key.rule] == nil && !isWaived($0) }
    }
    /// The waived violations of the reported rules (`waived` set): the Rule Violations sidebar lists them behind its Show filter.
    public var reportedWaived: [Violation] {
        guard waives else { return [] }
        return violations.values.compactMap { v in
            guard unreported[v.key.rule] == nil, isWaived(v) else { return nil }
            var w = v; w.waived = true; return w
        }
    }
    /// The oracle's evaluator (the one `init` was given or built).
    var evaluator: PcbQueryEvaluator { _read { yield state.oracle.evaluator } }
    /// The largest gap any Clearance rule asks for: the neighbour search radius.
    var reach: Double { state.reach }
    /// Whether the pass tests every overlapping copper pair for contact and keeps the graph (false: the batch without
    /// Short-Circuit or Un-Routed Net rules, as before).
    var wantsConnectivity: Bool { state.wantsConnectivity }

    // The lands and their scope bits (`stride` = Clearance rules); removed lands are tombstones until more than half the
    // array is (`compact`, DF-845).
    var lands: [PcbCopper.Land] = [], admitted: [UInt8] = [], live: [Bool] = []
    var landsOf: [PrimitiveRef: [Int]] = [:]
    var tombstones = 0
    /// The placement kinds' component rows and shapes (`PcbPlacementCheck.swift`), built by the full pass, patched by `advanced`.
    var placed: PlacementCache { _read { yield state.placed } _modify { yield &state.placed } }
    /// RoomDefinition (`PcbRoomCheck.swift`): the governed components' rows and shapes, built by the full pass, patched by `advanced`.
    var roomRows: PlacementCache { _read { yield state.roomRows } _modify { yield &state.roomRows } }
    /// The solder mask openings and the silk the mask and silk kinds read (`PcbMaskSilkCheck.swift`), empty without such a rule.
    var masks: MaskOpenings { _read { yield state.masks } _modify { yield &state.masks } }
    var silk: MaskOpenings { _read { yield state.silk } _modify { yield &state.silk } }
    var stride: Int { oracle.stride }
    /// Lands stored, tombstones included (a full pass stores every land; an advance adds the changed and added refs').
    public var landCount: Int { lands.count }

    /// Per rule position: pairs or objects tested and the 0 or invalid matrix cells met (by kind pair), over the live lands:
    /// an advance subtracts what its stale lands counted.
    struct Counts: Sendable {
        var pairsTested: [Int], objectsTested: [Int], zeroCount: [Int], zeroPairs: [[String: Int]], invalidCount: [Int], invalidPairs: [[String: Int]]
        var cancelled = false
        init(rules: Int) {
            pairsTested = [Int](repeating: 0, count: rules); objectsTested = pairsTested; zeroCount = pairsTested; invalidCount = pairsTested
            zeroPairs = [[String: Int]](repeating: [:], count: rules); invalidPairs = zeroPairs
        }
        mutating func add(_ other: Counts, sign: Int = 1) {
            for i in pairsTested.indices {
                pairsTested[i] += sign * other.pairsTested[i]; objectsTested[i] += sign * other.objectsTested[i]
                zeroCount[i] += sign * other.zeroCount[i]; invalidCount[i] += sign * other.invalidCount[i]
                for (k, n) in other.zeroPairs[i] { zeroPairs[i][k, default: 0] += sign * n; if zeroPairs[i][k] == 0 { zeroPairs[i][k] = nil } }
                for (k, n) in other.invalidPairs[i] { invalidPairs[i][k, default: 0] += sign * n; if invalidPairs[i][k] == 0 { invalidPairs[i][k] = nil } }
            }
            cancelled = cancelled || other.cancelled
        }
    }
    var counts: Counts { _read { yield state.counts } _modify { yield &state.counts } }
    /// Per rule position: the partial reasons of its full pass (rule, waivers; the Width mode and pair claims). `report` puts the
    /// copper's reasons (`copperReasons`) before a Clearance rule's.
    var reasons: [[String]] { state.reasons }
    /// The copper's reason classes per ref (`PcbCopper.flags`) and its unpoured polygons, moved by `advanced`, so the copper
    /// reasons of a live report equal a fresh full pass's (DF-840 closed). Nil: the state built no copper.
    var copperFlags: [PrimitiveRef: PcbCopper.Flags]? { _read { yield state.copperFlags } _modify { yield &state.copperFlags } }
    var copperUnpoured: Int { _read { yield state.copperUnpoured } _modify { yield &state.copperUnpoured } }
    /// Per rule position: the object sets of its saved waivers (`PcbRuleCheck.waivers`). The checks keep waived violations in
    /// `violations` (so `advanced` and a fresh pass hold the same entries); `isWaived` sorts them out where they are read.
    var waived: [Set<Set<PcbRuleCheck.WaiverObject>>] { state.waived }
    /// Whether any checked rule has a saved waiver.
    var waives: Bool { state.waived.contains { !$0.isEmpty } }

    /// Whether a saved waiver of `v`'s rule names exactly its objects, either order (Altium: same rule, same objects): its key's
    /// primitives (a pair's two, a unary kind's one), its net (net kinds) or polygon (UnpouredPolygon), or the objects it lists
    /// (a component of the placement kinds, a polygon of dead copper and Board Outline Clearance, a pad and its polygon of
    /// PolygonConnect); MatchedLengths also its net with its reference net (DM3370's `Net`-`Net` pairs).
    public func isWaived(_ v: Violation) -> Bool { waived.indices.contains(v.key.rule) && isWaived(v, by: waived[v.key.rule]) }
    /// The same against `sets`, some waivers' object sets of `v`'s rule (drc-final W2, `PcbWaiver.swift`).
    func isWaived(_ v: Violation, by sets: Set<Set<PcbRuleCheck.WaiverObject>>) -> Bool {
        guard !sets.isEmpty else { return false }
        typealias W = PcbRuleCheck.WaiverObject
        let k = v.key, listed = Set(v.objects.compactMap(W.init))
        if !listed.isEmpty, sets.contains(listed) { return true }
        // The key's primitives only when the violation lists them (a placement key's stand-in row is no object of it).
        let refs: Set<W> = Set([k.a] + (k.b.map { [$0] } ?? [])).reduce(into: []) { $0.insert(.primitive($1)) }
        let own: Set<W> = if let n = k.net { [.net(n)] } else if let p = k.polygon { [.polygon(p)] } else { refs.isSubset(of: listed) ? refs : [] }
        if !own.isEmpty, sets.contains(own) { return true }
        if let n = k.net, let name = v.reference?.lowercased(),
           let other = (0..<board.nets.slotCount).first(where: { board.nets.isLive($0) && board.nets.columns.name[$0].lowercased() == name }) {
            return sets.contains([.net(n), .net(UInt32(other))])
        }
        return false
    }
    /// Net ties: the nets of each tie component's pad records (drawn or not), keyed by its slot.
    var tied: [UInt32: Set<NetID>] { state.tied }
    var pairNets: Set<UInt32> { state.pairNets }
    var planes: Planes { _read { yield state.planes } }
    /// The board outline and cutout edges Board Outline Clearance measures against (`PcbOutlineCheck.swift`).
    var boardEdges: BoardEdges { _read { yield state.boardEdges } }
    /// The board region SilkToBoardRegionClearance reads (`PcbMaskSilkCheck.swift`), empty without such a rule or an outline.
    var boardRegion: BoardRegion { _read { yield state.boardRegion } }
    /// What a creepage path goes around (`PcbCreepageCheck.swift`), empty without a Creepage rule or an outline.
    var creepageObstacles: CreepageObstacles { _read { yield state.creepageObstacles } }

    /// The internal planes by net (`Board6 PLANE<n>NETNAME`) and their split-plane regions (DF-846, owner decision B, Likely),
    /// with the plane artwork's owner rule (`PCB3DStackBuilder.splitOwner`): a plated barrel through a
    /// plane is joined to the region owning its centre when that region has its net (`.splitPlane(layer, index)`), to the
    /// plane when the plane has no split and saves its net; outside every split of a split plane it is not joined (the artwork
    /// clears it). No anti-pad or clearance geometry.
    struct Planes: Sendable {
        struct Region: Sendable { let net: NetID?, ring: [ScenePoint], bounds: SceneBounds }
        var nets: [PcbLayer: NetID] = [:]
        var positions: [PcbLayer: Int] = [:]
        /// Per plane, every live split-plane polygon with a usable outline (no-net ones too: they own their area), in the order of
        /// `PCB3DStackBuilder.splitPlanes`, and their nesting (`splitNesting`).
        var regions: [PcbLayer: [Region]] = [:]
        var nested: [PcbLayer: [[Bool]]] = [:]
        var reasons: [String] = []
        /// Split-plane polygons without a usable outline, every plane (PlaneClearance's partial reason).
        var unresolved = 0
        /// Whether the board has an enabled PlaneConnect rule of style NoConnect: only then is a barrel's rule looked up (`clears`).
        var noConnect = false
        init(_ board: Board) {
            noConnect = board.planeRules.contains { $0.enabled && !$0.isClearance && $0.style?.lowercased() == "noconnect" }
            let copper = board.copperLayers
            var split = 0, unknown = 0, followed = 0
            var slots: [String: UInt32] = [:]
            for s in 0..<board.nets.slotCount where board.nets.isLive(s) { slots[board.nets.columns.name[s].lowercased()] = UInt32(s) }
            for s in 0..<board.layers.slotCount where board.layers.isLive(s) {
                let layer = board.layers.columns.layer[s]
                guard layer.rawValue >> 16 == 0x0101, let position = copper.firstIndex(of: layer) else { continue }
                positions[layer] = position
                let (found, bad) = PCB3DStackBuilder.splitPlanes(board, layer)
                let list = found.map { ring, slot in Region(net: NetID(board.document, slot), ring: ring, bounds: ring.reduce(into: SceneBounds.empty) { $0.include($1) }) }
                if !list.isEmpty { regions[layer] = list; nested[layer] = PCB3DStackBuilder.splitNesting(found.map(\.0)); followed += list.count { $0.net != nil } }
                unresolved += bad
                guard let name = board.layers.columns.planeNetName[s]?.trimmingCharacters(in: .whitespaces), !name.isEmpty, name != "(No Net)" else { continue }
                if name == "(Multiple Nets)" { if list.isEmpty { split += 1 }; continue }
                if let slot = slots[name.lowercased()], let net = NetID(board.document, slot) { nets[layer] = net } else { unknown += 1 }
            }
            if split > 0 { reasons.append("\(split) split planes: connections through them are not followed (Likely)") }
            if followed > 0 { reasons.append("\(followed) split-plane regions: a plated barrel of the region's net joins it when the region owns its centre (the innermost nested split, else the last saved), without anti-pad or clearance geometry (Likely)") }
            if unresolved > 0 { reasons.append("\(unresolved) split-plane regions have no usable outline: connections through them are not followed") }
            if unknown > 0 { reasons.append("\(unknown) internal planes name a net the board does not have: connections through them are not followed") }
        }

        /// What a plated barrel of `net` centred at `center` joins on `layer`: the plane (`-1`), the owner region's index, or nil.
        /// ponytail: a linear scan of the plane's regions per barrel land (a handful per plane); an index if a board has hundreds.
        func join(_ layer: PcbLayer, _ net: NetID, _ center: ScenePoint) -> Int? {
            guard let list = regions[layer] else { return nets[layer] == net ? -1 : nil }
            let containing = list.indices.filter { i in
                let b = list[i].bounds
                return center.x >= b.minX && center.x <= b.maxX && center.y >= b.minY && center.y <= b.maxY && SceneTriangulation.contains(center, in: list[i].ring)
            }
            return PCB3DStackBuilder.splitOwner(containing, nested: nested[layer]!).flatMap { list[$0].net == net ? $0 : nil }
        }

        /// Whether the PlaneConnect rule the plane artwork applies to this barrel (`PCBPlaneArtwork.rule`, per object, not per
        /// layer) is NoConnect (DF-1150): the artwork clears the barrel, so it joins no plane or region.
        func clears(_ kind: PrimitiveKind, _ header: () -> PrimitiveHeader, board: Board) -> Bool {
            noConnect && PCBPlaneArtwork.rule(board, clearance: false, kind: kind, header: header()).style?.lowercased() == "noconnect"
        }
    }

    /// One neighbour pass (the full one, or the changed and added lands against their neighbours): what it found and counted.
    struct Pass {
        var counts: Counts
        var found: [(key: Violation.Key, violation: Violation)] = []
        /// Touching land pairs (view indices) and the contact point, for the graph; nil (not computed) for a touch the narrow
        /// phase certified (`mayCertifyTouch` pairs only).
        var touches: [(a: Int, b: Int, at: ScenePoint?)] = []
        var edgeTrees: [Int: PackedRTree] = [:]
        var visits = 0
        /// Count pairs only (no gap, no touch, no violation): what stale lands counted, for `advanced` to subtract.
        var countsOnly = false
        /// List a violation's two objects in the scene's order (`sceneOrder`), as the full pass meets them (DF-844); the full
        /// pass already meets them so and leaves it false.
        var sorts = false
        /// A full pass with a narrow phase: the pairs `test` and `touch` leave to `gap`, in enumeration order (rule -1: a touch
        /// test, `required` its limit), decided after the batch (`fullPairs`). Nil: `gap` runs at once, as before.
        var pending: [(a: Int, b: Int, rule: Int, required: Double, copper: Bool)]?
        init(rules: Int) { counts = Counts(rules: rules) }
    }

    /// The committed lands and the lands a pass adds, as one index space (the added ones after the committed ones).
    struct View {
        let base: [PcbCopper.Land], extra: [PcbCopper.Land], baseAdmitted: [UInt8], extraAdmitted: [UInt8], stride: Int
        /// A borrow: `view[i].outline` reads in place (a getter copied the whole land, its arrays retained, per pair).
        subscript(_ i: Int) -> PcbCopper.Land {
            _read { if i < base.count { yield base[i] } else { yield extra[i - base.count] } }
        }
        func admission(_ i: Int) -> ArraySlice<UInt8> {
            i < base.count ? baseAdmitted[i * stride ..< (i + 1) * stride] : extraAdmitted[(i - base.count) * stride ..< (i - base.count + 1) * stride]
        }
        var count: Int { base.count + extra.count }
    }

    // MARK: - Full pass

    /// Checks `rules` on `board` as `scene` draws it, as `PcbRuleCheck.run` did: the rules of one kind compete by ascending
    /// PRIORITY, an object or pair is governed by the first whose scopes match it. `connectivity`: also test every overlapping
    /// copper pair for contact and keep the graph (the live state; the batch only with Short-Circuit or Un-Routed Net rules).
    /// `index`: the board's spatial index, kept for `advanced` and `preview`. A cancelled check reports every rule not checked.
    /// `narrowPhase`: certifies the full pass's pairs clear above `narrowPhaseMinimum` pending pairs (default: the process-wide
    /// `PcbDrc.narrowPhase`; nil: the CPU alone); the result equals the CPU pass's. `boardOutline`: the Board6 outline
    /// (`PcbDocument.boardOutline()`), which Board Outline Clearance measures against and SilkToBoardRegionClearance reads (empty:
    /// those kinds are not checked).
    public init(_ board: Board, scene: PCBScene, rules: [PcbRules.Rule], evaluator: PcbQueryEvaluator? = nil, index: SpatialIndex? = nil, connectivity: Bool = true,
                boardOutline: [ShapeVertex] = [], narrowPhase: (any PcbNarrowPhase)? = PcbDrc.narrowPhase.withLock { $0 }) {
        self.init(board, scene: scene, rules: rules, evaluator: evaluator, index: index, connectivity: connectivity, boardOutline: boardOutline,
                  narrowPhase: narrowPhase, narrowMinimum: Self.narrowPhaseMinimum)
    }

    /// The narrow phase a full pass uses when its caller names none (the app's GPU setting); nil: the CPU.
    public static let narrowPhase = Mutex<(any PcbNarrowPhase)?>(nil)
    /// Below this many pending pairs a full pass stays on the CPU (dispatch latency would dominate; live advances never batch).
    public static let narrowPhaseMinimum = 4_096

    /// The live check's full pass on `copper`, the lands of `board`'s whole scene built once per version and shared with the pour
    /// engine's full build (`PcbCopper(board, scene:)`, the session's `DerivedKey<PcbCopper>`, DF-1426); the mask and silk kinds
    /// read that scene (`PcbCopper.scene`).
    public init(_ board: Board, copper: PcbCopper, rules: [PcbRules.Rule], index: SpatialIndex? = nil, boardOutline: [ShapeVertex] = []) {
        self.init(board, copper: copper, rules: rules, index: index, boardOutline: boardOutline, scene: copper.scene, narrowPhase: PcbDrc.narrowPhase.withLock { $0 },
                  narrowMinimum: Self.narrowPhaseMinimum)
    }

    /// `init` with the narrow-phase threshold (tests lower it).
    init(_ board: Board, scene: PCBScene, rules: [PcbRules.Rule], evaluator: PcbQueryEvaluator? = nil, index: SpatialIndex? = nil, connectivity: Bool = true,
         boardOutline: [ShapeVertex] = [], narrowPhase: (any PcbNarrowPhase)?, narrowMinimum: Int) {
        self.init(board, copper: PcbCopper(board, scene: scene, barrels: true), rules: rules, evaluator: evaluator, index: index, connectivity: connectivity, boardOutline: boardOutline,
                  scene: scene, narrowPhase: narrowPhase, narrowMinimum: narrowMinimum)
    }

    /// `copper` is built only when a Clearance rule, the graph or Board Outline Clearance needs lands. `scene`: the scene `copper`
    /// was built from, whose solder openings and silk the mask and silk kinds read (nil: built here when such a rule is given).
    init(_ board: Board, copper make: @autoclosure () -> PcbCopper, rules: [PcbRules.Rule], evaluator: PcbQueryEvaluator? = nil, index: SpatialIndex? = nil,
         connectivity: Bool = true, boardOutline: [ShapeVertex] = [], scene: PCBScene? = nil, narrowPhase: (any PcbNarrowPhase)?, narrowMinimum: Int) {
        let evaluator = evaluator ?? PcbQueryEvaluator(board)
        let oracle = PcbRuleOracle(board, rules: rules, evaluator: evaluator)
        let planes = Planes(board)
        var graph = PcbConnectivity(document: board.document)
        graph.reasons = planes.reasons
        // Every split-plane region is a node from the start, so an advance that moves its last barrel out leaves the same island
        // a full pass has.
        if connectivity { for (layer, list) in planes.regions { for (i, r) in list.enumerated() where r.net != nil { graph.add(.splitPlane(layer, i), net: r.net, bounds: r.bounds) } } }
        let boardEdges = BoardEdges(board, outline: boardOutline)
        let creepageObstacles = oracle.creepage.isEmpty ? CreepageObstacles() : CreepageObstacles(board, outline: boardOutline)
        // Board Outline Clearance reads the silk too (`silkOutline`).
        let scene = oracle.maskSilkRules().isEmpty && oracle.outlines.isEmpty ? nil : scene ?? PCBScene(board, stopsWhenCancelled: true, triangulates: false)
        let boardRegion = BoardRegion(boardEdges, build: !oracle.silkBoards.isEmpty)
        var reasons = [[String]](repeating: [], count: rules.count)
        // Clearance setup, as `checkClearance` had it: lands only when a Clearance rule, the graph or Board Outline Clearance needs them.
        let copper = !oracle.clearance.isEmpty || connectivity || !oracle.outlines.isEmpty || !oracle.polygonConnects.isEmpty || !oracle.creepage.isEmpty ? make() : nil
        for rule in oracle.clearance { reasons[rule.rule] = rule.reasons }
        func isTie(_ c: UInt32) -> Bool { board.components.isLive(Int(c)) && board.components.columns.kind[Int(c)].netTie }
        var tied: [UInt32: Set<NetID>] = [:]
        for s in 0..<board.pads.slotCount where board.pads.isLive(s) && isTie(board.pads.header.component[s]) {
            if let net = NetID(board.document, board.pads.header.net[s]) { tied[board.pads.header.component[s], default: []].insert(net) }
        }
        // Width setup, as `checkWidth` had it. B324 (Likely, Altium 26.1.1: on Fastino 2026-11-06, 349 = the scope less the 372
        // Top tracks of its 32 pairs; 2026-11-17, 0 with every DiffPairsRouting rule disabled): a track or arc on a net of a saved
        // differential pair is never Width-checked, whatever the DiffPairsRouting rules.
        var pairNets = Set<UInt32>()
        if !oracle.widths.isEmpty {
            let classes = board.classes, pairNames = Set(classes.differentialPairs.flatMap { [$0.positiveNet.lowercased(), $0.negativeNet.lowercased()] })
            pairNets = Set((0..<board.nets.slotCount).filter { board.nets.isLive($0) && pairNames.contains(board.nets.columns.name[$0].lowercased()) }.map(UInt32.init))
            let pairWhy = classes.pairsIncomplete ? ["differential pairs are partly unreadable: tracks of unread pairs are Width-checked"] : []
            for r in oracle.widths { reasons[r.rule] = pairWhy + r.reasons }
        }
        for (r, why) in oracle.holeRules + oracle.maskSilkRules(scene) { reasons[r] = why }
        for r in oracle.planeClearances where planes.unresolved > 0 { reasons[r.rule].append("\(planes.unresolved) split-plane regions have no usable outline: holes near them are not measured") }
        for r in oracle.outlines { reasons[r.rule] = (copper?.reasons ?? []) + r.reasons }
        for r in oracle.antennae { reasons[r.rule] = r.reasons }
        for (r, why) in oracle.placementRules { reasons[r] = why }
        for r in oracle.creepage { reasons[r.rule] = r.reasons }
        for r in oracle.diffPairs { reasons[r.rule] = r.reasons }
        // Every rule's saved waivers, whatever its kind: violations are kept and marked (`isWaived`), never dropped by a check.
        var waived = [Set<Set<PcbRuleCheck.WaiverObject>>](repeating: [], count: rules.count)
        if !board.waivedViolations.isEmpty {
            for r in rules.indices { let (sets, why) = PcbRuleCheck.waivers(board, rules[r]); waived[r] = sets; reasons[r] += why }
        }
        box = Box(State(board: board, rules: rules, oracle: oracle, reach: oracle.clearance.map(\.reach).max() ?? 0, wantsConnectivity: connectivity,
                        reasons: reasons, waived: waived, tied: tied, pairNets: pairNets, planes: planes, boardEdges: boardEdges,
                        boardRegion: boardRegion, creepageObstacles: creepageObstacles, connectivity: graph, index: index, counts: Counts(rules: rules.count)))
        var pass = Pass(rules: rules.count)
        if let copper {
            copperFlags = copper.flags; copperUnpoured = copper.unpoured; polygonPieces = copper.pieces
            let view = add(copper.lands, rows: { _ in nil })
            if !oracle.clearance.isEmpty || connectivity { fullPairs(view, &pass, narrowPhase: narrowPhase, minimum: narrowMinimum) }
            absorb(pass, view)
            pass = Pass(rules: rules.count)
        }
        if !oracle.widths.isEmpty {
            for s in 0..<board.tracks.slotCount where board.tracks.isLive(s) {
                if s % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
                let ref = PrimitiveRef(.tracks, UInt32(s))
                width(ref, in: board, object: evaluator.object(ref), &pass)
            }
            for s in 0..<board.arcs.slotCount where board.arcs.isLive(s) && !pass.counts.cancelled {
                if s % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
                let ref = PrimitiveRef(.arcs, UInt32(s))
                width(ref, in: board, object: evaluator.object(ref), &pass)
            }
            absorb(pass, View(base: lands, extra: [], baseAdmitted: admitted, extraAdmitted: [], stride: stride))
        }
        fullHoles()
        fullDeadCopper()
        fullOutlineClearance()
        fullCreepage()
        fullAntennae()
        fullPlacement()
        fullVias()
        fullSmd()
        fullAngles()
        fullLayers()
        fullRooms()
        fullPolygons()
        if let scene { fullMaskSilk(scene) }
        fullLengths()
        fullPlaneHoles()
        fullPolygonConnect()
        unrouted()
    }

    /// Today's `PcbRuleCheck.Report` from this state: statuses, counts and the worst `cap` violations per rule, in the batch
    /// order (`Worst`). After `advanced`, pairs and objects tested and the matrix-cell counts are those of the live lands (the
    /// stale lands' share subtracted) and the copper reasons those of the live copper (`copperFlags`).
    public func report(cap: Int = PcbRuleCheck.violationCap) -> PcbRuleCheck.Report {
        let copperReasons = copperReasons()
        let graphReasons = copperReasons.filter { $0.contains("no saved poured copper") || $0.contains("cannot draw") }
        func connectivityReasons() -> [String] { connectivity.reasons + graphReasons }
        var results = rules.map { PcbRuleCheck.Result(rule: $0.name, kind: $0.kind, index: $0.index, status: .checked) }
        let checked = Set(PcbRuleOracle.ordered(rules, ["Clearance", "Width", "MinimumAnnularRing", "HoleToHoleClearance", "BoardOutlineClearance", "NetAntennae"] + PcbRuleOracle.holeSizeKinds + PcbRuleOracle.heightKinds + PcbRuleOracle.componentClearanceKinds + PcbRuleOracle.routingViaKinds + PcbRuleOracle.unpouredPolygonKinds + PcbRuleOracle.maskSilkKinds + PcbRuleOracle.lengthKinds + PcbRuleOracle.matchedLengthKinds + PcbRuleOracle.diffPairKinds + PcbRuleOracle.planeClearanceKinds + PcbRuleOracle.polygonConnectKinds + PcbRuleOracle.creepageKinds + PcbRuleOracle.smdKinds + PcbRuleOracle.acuteAngleKinds + PcbRuleOracle.layerPairKinds + PcbRuleOracle.routingLayerKinds + PcbRuleOracle.roomKinds))
        for i in rules.indices where !checked.contains(i) {
            results[i].status = .notChecked(reason: "\(rules[i].kind) rules are not checked yet")
        }
        for (i, reason) in oracle.refused { results[i].status = .notChecked(reason: reason) }
        func status(_ reasons: [String]) -> PcbRuleCheck.Status { reasons.isEmpty ? .checked : .partial(reason: reasons.joined(separator: "; ")) }
        if !oracle.clearance.isEmpty {
            for rule in oracle.clearance {
                let w = rule.rule
                var why = copperReasons + reasons[w]
                if counts.zeroCount[w] > 0 {
                    why.append("\(counts.zeroCount[w]) pairs are not checked: their matrix cell is 0, Likely unchecked (\(counts.zeroPairs[w].filter { $0.value > 0 }.keys.sorted().joined(separator: ", ")))")
                }
                if counts.invalidCount[w] > 0 {
                    why.append("\(counts.invalidCount[w]) pairs are not checked: their matrix cell is negative or out of range (\(counts.invalidPairs[w].filter { $0.value > 0 }.keys.sorted().joined(separator: ", ")))")
                }
                results[w].status = status(why)
            }
        }
        for r in oracle.widths { results[r.rule].status = status(reasons[r.rule]) }
        for (r, _) in oracle.holeRules + oracle.maskSilkRules() { results[r].status = status(reasons[r]) }
        for r in oracle.layerPairs where counts.invalidCount[r.rule] > 0 { results[r.rule].status = status(reasons[r.rule] + ["\(counts.invalidCount[r.rule]) vias are not checked: a span end is not a copper layer of the layer stack"]) }
        for r in oracle.netLengths { results[r.rule].status = status(reasons[r.rule] + lengthReasons(r)) }
        for (m, r) in oracle.matchedLengths.enumerated() { results[r.rule].status = status(reasons[r.rule] + matchedReasons(m)) }
        for r in oracle.diffPairs { results[r.rule].status = status(reasons[r.rule] + diffPairs.reasons) }
        for r in oracle.outlines { results[r.rule].status = boardEdges.closed ? status(reasons[r.rule]) : .notChecked(reason: "no board outline") }
        for r in oracle.creepage { results[r.rule].status = status(copperReasons + reasons[r.rule] + (boardEdges.closed ? [] : ["no board outline: creepage measured as straight distance"])) }
        for r in oracle.antennae {
            results[r.rule].status = wantsConnectivity ? status(connectivityReasons() + reasons[r.rule]) : .notChecked(reason: "\(rules[r.rule].kind) needs the copper graph")
        }
        for (r, _) in oracle.placementRules { results[r].status = status(reasons[r]) }
        for r in oracle.silkBoards where boardRegion.rings.isEmpty { results[r.rule].status = .notChecked(reason: "the board has no board shape") }
        // Short-Circuit rules govern touching pairs by priority and scopes (B1443); an Allow Short Circuit rule reports none.
        for short in oracle.shorts {
            guard wantsConnectivity else { results[short.rule].status = .notChecked(reason: "\(rules[short.rule].kind) needs the copper graph"); continue }
            results[short.rule].status = status(connectivityReasons() + reasons[short.rule])
        }
        // Un-Routed Net (rules U6): a broken net under the first rule whose scope matches the net, dead copper under the first whose
        // scope matches the object (`PcbOutlineCheck.swift`).
        for r in oracle.unrouted {
            guard wantsConnectivity else { results[r.rule].status = .notChecked(reason: "\(rules[r.rule].kind) needs the copper graph"); continue }
            var why = connectivityReasons() + r.reasons
            if connectivity.isStale { why.append("\(connectivity.stale.count) islands are stale after a removal: their nets wait for a full pass") }
            let capped = overCap.count { unroutedRule($0)?.rule == r.rule }
            if capped > 0 { why.append("\(capped) broken nets are above the ratsnest cap: their missing connections are not listed") }
            results[r.rule].status = status(why + reasons[r.rule])
        }
        var found = [PcbRuleCheck.Worst](repeating: PcbRuleCheck.Worst(cap: max(0, cap)), count: rules.count), waivedFound = found
        let waives = waives
        for key in order {
            guard var v = violations[key] else { continue }
            if waives, isWaived(v) { v.waived = true; waivedFound[key.rule].add(v) } else { found[key.rule].add(v) }
        }
        for i in results.indices {
            if counts.cancelled || Task.isCancelled { results[i] = PcbRuleCheck.Result(rule: rules[i].name, kind: rules[i].kind, index: rules[i].index, status: .notChecked(reason: "Cancelled")); continue }
            if let off = unreported[i] { results[i] = PcbRuleCheck.Result(rule: rules[i].name, kind: rules[i].kind, index: rules[i].index, status: .notChecked(reason: off)); continue }
            results[i].pairsTested = counts.pairsTested[i]
            results[i].objectsTested = counts.objectsTested[i]
            results[i].violationCount = found[i].count
            results[i].violations = found[i].sorted
            results[i].waivedCount = waivedFound[i].count
            results[i].waived = waivedFound[i].sorted
        }
        return PcbRuleCheck.Report(results: results)
    }

    /// The copper's partial reasons from the live flags, worded as `PcbCopper.reasons` (the graph's: unpoured polygons, copper
    /// the scene cannot draw).
    func copperReasons() -> [String] {
        copperFlags.map { PcbCopper.reasons($0.values, unpoured: copperUnpoured) } ?? []
    }

    // MARK: - Advancing

    /// This state advanced to `board`, a later version of its board, with `index` that version's spatial index: violations
    /// naming a changed or removed row are dropped, lands are built for the changed and added rows only and tested against the
    /// neighbours `index` lists within `reach` (each pair once); Width is checked for the changed and added tracks and arcs; the
    /// graph loses and gains the same lands. Nil when the state must be rebuilt: a reparse, another document, or rules, classes,
    /// nets, components, polygons, layers, pad stacks, waivers, keep-out restrictions or (LayerPairs) stack rows and drill pairs that differ (R5), or a region row that
    /// changed (its land needs the full scene). The evaluator and the oracle are kept (R6). `boardOutline`: the version's Board6
    /// outline; one other than the state was built with rebuilds it when a Board Outline Clearance or SilkToBoardRegionClearance
    /// rule is checked.
    public func advanced(to board: Board, index: SpatialIndex, text: PCBTextContext = .init(), boardOutline: [ShapeVertex] = []) -> PcbDrc? {
        guard board.document == self.board.document, index.document == board.document, let slots = board.changedSlots(from: self.board),
              oracle.outlines.isEmpty && oracle.silkBoards.isEmpty || boardOutline == boardEdges.outline && board.boardCutoutRegions == self.board.boardCutoutRegions,
              board.rules == self.board.rules, board.classes == self.board.classes, board.copperLayers == self.board.copperLayers,
              board.keepoutRestrictions == self.board.keepoutRestrictions, board.waivedViolations == self.board.waivedViolations,
              oracle.netLengths.isEmpty && oracle.matchedLengths.isEmpty || board.layerStack.layers == self.board.layerStack.layers
                && Self.delays(oracle, board) == Self.delays(oracle, self.board),
              Self.same(board.nets, self.board.nets), Self.same(board.components, self.board.components), Self.same(board.polygons, self.board.polygons),
              Self.same(board.layers, self.board.layers), board.samePadStacks(as: self.board, apartFrom: slots[.pads]?.live ?? []),
              oracle.layerPairs.isEmpty || board.layerStack.layers == self.board.layerStack.layers && board.layerStack.drillPairs == self.board.layerStack.drillPairs,
              oracle.slivers.isEmpty && oracle.silkMasks.isEmpty || board.maskRules == self.board.maskRules && board.primitiveMasks == self.board.primitiveMasks && board.customMaskShapes == self.board.customMaskShapes else { return nil }
        // Creepage: its obstacles (the outline, the cutouts, the unplated holes) are built once per state.
        guard oracle.creepage.isEmpty || boardOutline == boardEdges.outline && board.boardCutoutRegions == self.board.boardCutoutRegions
                && !Self.touchesUnplatedHole(slots, from: self.board, to: board) else { return nil }
        var stale = Set<PrimitiveRef>(), fresh = Set<PrimitiveRef>(), bodies = Set<PrimitiveRef>()
        for (kind, c) in slots {
            if kind == .bodies { bodies = Set((c.removed + c.changed + c.live).map { PrimitiveRef(.bodies, UInt32($0)) }); continue }
            if kind == .regions || kind == .shapeBasedRegions { return nil }
            for s in c.removed + c.changed { stale.insert(PrimitiveRef(kind, UInt32(s))) }
            for s in c.live { fresh.insert(PrimitiveRef(kind, UInt32(s))) }
        }
        var next = self
        next.board = board; next.index = index
        guard !stale.isEmpty || !fresh.isEmpty || !bodies.isEmpty && (oracle.placementChecked || !oracle.rooms.isEmpty) else { return next }
        next.counts.add(counted(stale), sign: -1)
        // The nets whose islands may change: those of the islands the stale nodes leave (before the removal splits them)
        // and of the islands the fresh nodes join (below).
        var touched = wantsConnectivity ? connectivity.nets(around: stale) : []
        // Net Antennae: the unchanged tracks and arcs the stale lands touched (before the graph loses them), and the vias touching
        // those (a via's contact must lead on, B1868: two hops).
        let antennaNear = oracle.antennae.isEmpty ? [] : withVias(touchingRefs(stale).union(holeRefs(stale, in: self.board))).subtracting(stale)
        next.drop(stale)
        next.compact()
        let rows = { (ref: PrimitiveRef) in BoardDelta.row(ref.kind, Int(ref.slot), in: board) }
        let copper = PcbCopper(board, refs: fresh, text: text, barrels: !oracle.clearance.isEmpty)
        if next.copperFlags != nil {
            for ref in stale { next.copperFlags![ref] = nil }
            next.copperFlags!.merge(copper.flags) { $1 }
        }
        let view = next.add(copper.lands, rows: rows)
        var pass = Pass(rules: rules.count)
        pass.sorts = true
        next.neighbourPairs(view, stale: stale, index: index, &pass)
        for ref in fresh.sorted() where ref.kind == .tracks || ref.kind == .arcs {
            guard let row = rows(ref) else { continue }
            next.width(ref, in: board, object: evaluator.object(row, as: ref), &pass)
        }
        let objects = { (ref: PrimitiveRef) in rows(ref).map { evaluator.object($0, as: ref) } }
        next.holes(fresh.sorted(), in: board, object: objects, &pass)
        next.routingVias(fresh.sorted(), in: board, object: objects, &pass)
        next.planeHoles(fresh.sorted(), in: board, object: objects, &pass)
        next.advanceSmd(stale: stale, fresh: fresh, from: self.board, object: objects, &pass)
        next.acuteAngles(fresh.sorted(), in: board, object: objects, near: Self.nearby(index), &pass)
        next.layerRules(fresh.sorted(), in: board, object: objects, &pass)
        next.holePairs(fresh.sorted(), in: board, object: objects, near: Self.holed(index), &pass)
        next.deadCopper(view.extra, in: board, object: objects, &pass)
        next.outlineClearance(view.extra, in: board, object: { ref in rows(ref).map { evaluator.object($0, as: ref) } }, &pass)
        next.creepage(view, stale: stale, index: index, in: board, object: objects, &pass)
        next.advancePlacement(from: self.board, stale.union(fresh).union(bodies), &pass)
        next.advanceMaskSilk(stale: stale, fresh: fresh, text: text, object: objects, &pass)
        next.advanceRooms(from: self.board, stale.union(fresh).union(bodies), &pass)
        next.absorb(pass, view)
        if !oracle.antennae.isEmpty { next.retestAntennae(fresh: fresh, near: antennaNear.union(next.withVias(next.touchingRefs(fresh).union(next.holeRefs(fresh, in: board))))) }
        next.advancePolygons(stale: stale, fresh: fresh, from: self.board)
        next.advanceLengths(stale: stale, fresh: fresh, from: self.board)
        next.advancePolygonConnect(stale: stale, fresh: fresh, from: self)
        if wantsConnectivity { touched.formUnion(next.connectivity.nets(around: fresh)) }
        next.unrouted(touched)
        return next
    }

    /// What the live lands of `stale` refs counted on this version: their pairs with the other live lands and with each
    /// other (once), found as `advanced` found them, counted without a gap test; Width objects for their tracks and arcs.
    func counted(_ stale: Set<PrimitiveRef>) -> Counts {
        var pass = Pass(rules: rules.count)
        pass.countsOnly = true
        let old = stale.sorted().flatMap { landsOf[$0] ?? [] }.filter { live[$0] }
        let view = View(base: lands, extra: old.map { lands[$0] }, baseAdmitted: admitted, extraAdmitted: old.flatMap { admitted[$0 * stride ..< ($0 + 1) * stride] }, stride: stride)
        let index = index ?? SpatialIndex(board)
        neighbourPairs(view, stale: stale, index: index, &pass)
        for ref in stale.sorted() where ref.kind == .tracks && board.tracks.isLive(Int(ref.slot)) || ref.kind == .arcs && board.arcs.isLive(Int(ref.slot)) {
            guard let row = BoardDelta.row(ref.kind, Int(ref.slot), in: board) else { continue }
            width(ref, in: board, object: evaluator.object(row, as: ref), &pass)
        }
        let board = board
        let objects = { (ref: PrimitiveRef) in BoardDelta.row(ref.kind, Int(ref.slot), in: board).map { evaluator.object($0, as: ref) } }
        holes(stale.sorted(), in: board, object: objects, &pass)
        routingVias(stale.sorted(), in: board, object: objects, &pass)
        planeHoles(stale.sorted(), in: board, object: objects, &pass)
        smd(stale.sorted(), in: board, object: objects, near: { _, _, _ in }, &pass)
        acuteAngles(stale.sorted(), in: board, object: objects, near: { _, _, _ in }, &pass)
        layerRules(stale.sorted(), in: board, object: objects, &pass)
        holePairs(stale.sorted(), in: board, object: objects, near: Self.holed(index), &pass)
        deadCopper(view.extra, in: board, object: objects, &pass)
        outlineClearance(view.extra, in: board, object: { ref in BoardDelta.row(ref.kind, Int(ref.slot), in: board).map { evaluator.object($0, as: ref) } }, &pass)
        creepage(view, stale: stale, index: index, in: board, object: objects, &pass)
        antennae(stale.sorted(), in: board, object: { ref in BoardDelta.row(ref.kind, Int(ref.slot), in: board).map { evaluator.object($0, as: ref) } }, &pass)
        countMaskSilk(stale.sorted(), object: objects, &pass)
        return pass.counts
    }

    /// Drops the tombstones once they are more than half the lands (DF-845): the array stays within twice the live lands.
    mutating func compact() {
        guard tombstones * 2 > lands.count else { return }
        let keep = lands.indices.filter { live[$0] }
        admitted = keep.flatMap { admitted[$0 * stride ..< ($0 + 1) * stride] }
        lands = keep.map { lands[$0] }
        live = [Bool](repeating: true, count: lands.count)
        landsOf = [:]
        for (i, land) in lands.enumerated() { landsOf[land.ref, default: []].append(i) }
        tombstones = 0
    }

    /// The violations `delta` would add, committed: the delta's changed and added rows (on a fork of this board) against the
    /// committed neighbours, minus removed refs and minus the old versions of changed ones. Pure; the same pass `advanced` runs,
    /// so it equals the new entries `advanced` adds for that delta. Width of the delta's tracks and arcs included. Empty for a
    /// delta the board refuses. Needs the state's `index` (a state kept without one builds it here).
    public func preview(_ delta: BoardDelta, text: PCBTextContext = .init()) -> [Violation] { preview(delta, text: text, ratsnest: false).violations }

    /// ponytail: a ratsnest preview forks the islands the delta can touch and every pad island of their nets (`previewGraph`,
    /// DF-1185), O(those nodes) per sample plus one id map of the graph's size (a dictionary if a 1M-node board shows it); above
    /// `PcbConnectivity.forkShare` of the graph (a move on a large net) it copies the whole graph, as before the fork. Above these
    /// touched refs or forked nodes it answers nil and the committed ratsnest stays shown.
    public static let ratsnestPreviewTouches = 4_000, ratsnestPreviewNodes = 1_000_000

    /// `preview(_:text:)` and, with `ratsnest`, the Un-Routed Net change the delta would make (DF-1107 closed): on a fork of the
    /// graph (`previewGraph`; this value is unchanged) the delta's removed and changed refs are removed, its changed and added lands
    /// added with the touches the same pass found, and the nets of the islands it touched before and after read
    /// (`PcbConnectivity.Change`, equal to a whole copy's). Nil change without a graph, for a delta the board refuses, or above
    /// `ratsnestPreviewTouches` refs / `ratsnestPreviewNodes` forked nodes.
    public func preview(_ delta: BoardDelta, text: PCBTextContext = .init(), ratsnest: Bool) -> (violations: [Violation], ratsnest: PcbConnectivity.Change?) {
        guard let applied = try? delta.applied(to: board.forked()) else { return ([], nil) }
        let fork = applied.board, stale = delta.removed.union(delta.changed.keys)
        let fresh = Set(delta.changed.keys).union(applied.refs)
        let graph = ratsnest && wantsConnectivity && stale.count + fresh.count <= Self.ratsnestPreviewTouches
        // A removal alone can add an SMDToCorner violation (a via left a chain), or re-key a placement or room entry (a removed body
        // or lowest row moves the stand-in).
        guard !fresh.isEmpty || graph || !oracle.netLengths.isEmpty || !oracle.matchedLengths.isEmpty || !oracle.diffPairs.isEmpty || !oracle.polygonConnects.isEmpty || checksSmd || oracle.placementChecked || !oracle.rooms.isEmpty else { return ([], nil) }
        // The stale refs' committed lands are skipped by the neighbour query; nothing is dropped from this value.
        let rows = { (ref: PrimitiveRef) in BoardDelta.row(ref.kind, Int(ref.slot), in: fork) }
        let view = view(adding: PcbCopper(fork, refs: fresh, text: text, barrels: !oracle.clearance.isEmpty).lands, rows: rows)
        var pass = Pass(rules: rules.count)
        pass.sorts = true
        let index = index ?? SpatialIndex(board)
        neighbourPairs(view, stale: stale, index: index, &pass)
        for ref in fresh.sorted() where ref.kind == .tracks || ref.kind == .arcs {
            guard let row = rows(ref) else { continue }
            width(ref, in: fork, object: evaluator.object(row, as: ref), &pass)
        }
        let objects = { (ref: PrimitiveRef) in rows(ref).map { evaluator.object($0, as: ref) } }
        holes(fresh.sorted(), in: fork, object: objects, &pass)
        routingVias(fresh.sorted(), in: fork, object: objects, &pass)
        planeHoles(fresh.sorted(), in: fork, object: objects, &pass)
        previewSmd(stale: stale, fresh: fresh, in: fork, index: index, object: objects, &pass)
        acuteAngles(fresh.sorted(), in: fork, object: objects, near: Self.nearby(index, plus: fresh.sorted()), count: false, &pass)
        layerRules(fresh.sorted(), in: fork, object: objects, &pass)
        holePairs(fresh.sorted(), in: fork, object: objects, near: Self.holed(index, plus: fresh.sorted()), &pass)
        deadCopper(view.extra, in: fork, object: objects, &pass)
        // ponytail: the committed outline and cutout edges; a dragged board cutout region is measured on commit (a full pass).
        outlineClearance(view.extra, in: fork, object: { ref in rows(ref).map { evaluator.object($0, as: ref) } }, &pass)
        // ponytail: the committed creepage obstacles; a dragged unplated-hole pad or cutout is measured on commit (a full pass).
        creepage(view, stale: stale, index: index, in: fork, object: objects, &pass)
        previewAntennae(fresh, view, in: fork, object: { ref in rows(ref).map { evaluator.object($0, as: ref) } }, &pass)
        // The bodies the delta adds to committed components (`applied` lists no body ref): their owners are decided again with them.
        let bodies = (board.bodies.slotCount..<fork.bodies.slotCount).filter { fork.bodies.isLive($0) && board.components.isLive(Int(fork.bodies.header.component[$0])) }
        let owned = stale.union(fresh).union(bodies.map { PrimitiveRef(.bodies, UInt32($0)) })
        previewPlacement(delta, owned, fork: fork, &pass)
        previewRooms(delta, owned, fork: fork, &pass)
        previewMaskSilk(stale: stale, fresh: fresh, in: fork, text: text, object: objects, &pass)
        previewLengths(stale: stale, fresh: fresh, in: fork, &pass)
        previewPolygonConnect(delta, stale: stale, fresh: fresh, view, in: fork, index: index, object: objects, &pass)
        var found = pass.found.map(\.violation)
        if wantsConnectivity {
            for (a, b, at) in pass.touches {
                if let v = shortViolation(a, b, view, at: at, sorts: true) { found.append(v) }
            }
        }
        if !unreported.isEmpty || waives { found.removeAll { unreported[$0.key.rule] != nil || isWaived($0) } }
        guard graph else { return (found, nil) }
        var copy = previewGraph(stale: stale, fresh: fresh, view: view, touches: pass.touches)
        guard copy.nodeCount <= Self.ratsnestPreviewNodes else { return (found, nil) }
        var nets = copy.islandNets(stale)
        copy.remove(stale)
        for land in view.extra where land.bars == nil && !land.barrel { Self.node(land, board: fork, planes: planes, into: &copy) }
        for (a, b, at) in pass.touches {
            let A = view[a], B = view[b]
            guard let x = copy.ids[.land(A.ref, A.layer)], let y = copy.ids[.land(B.ref, B.layer)] else { continue }
            copy.connect(x, y, .touch(layer: A.layer, at: at))
        }
        nets.formUnion(copy.islandNets(fresh))
        return (found, copy.change(nets))
    }

    /// The graph a ratsnest preview replays the delta on (`PcbConnectivity.fork`): the islands of the delta's refs, of the
    /// committed lands its touches meet and of the planes and split-plane regions its barrels' nets may join (`join`), with
    /// every pad island of their nets.
    func previewGraph(stale: Set<PrimitiveRef>, fresh: Set<PrimitiveRef>, view: View, touches: [(a: Int, b: Int, at: ScenePoint?)]) -> PcbConnectivity {
        var seeds: [Int] = []
        for (a, b, _) in touches { for i in [a, b] where i < view.base.count { if let id = connectivity.ids[.land(view[i].ref, view[i].layer)] { seeds.append(id) } } }
        let barrels = Set(view.extra.filter { $0.ref.kind == .vias || $0.ref.kind == .pads }.compactMap(\.net))
        for (layer, net) in planes.nets where barrels.contains(net) { if let id = connectivity.ids[.plane(layer)] { seeds.append(id) } }
        for (layer, list) in planes.regions {
            for (i, r) in list.enumerated() where r.net.map(barrels.contains) == true { if let id = connectivity.ids[.splitPlane(layer, i)] { seeds.append(id) } }
        }
        return connectivity.fork(refs: stale.union(fresh), seeds: seeds, nets: Set(view.extra.compactMap(\.net)))
    }

    /// Whether two versions hold the same rows of a table (the slots written since they parted compared).
    static func same<S: RowStorage>(_ a: Table<S>, _ b: Table<S>) -> Bool where S.Row: Equatable {
        guard let slots = a.slotCount >= b.slotCount ? a.slotsThatMayDiffer(from: b, growing: true) : b.slotsThatMayDiffer(from: a, growing: true) else { return false }
        return slots.allSatisfy { s in
            a.isLive(s) == b.isLive(s) && (!a.isLive(s) || a.columns.row(at: s, document: a.document) == b.columns.row(at: s, document: b.document))
        }
    }

    /// Drops the lands, graph nodes and violations of `refs`.
    mutating func drop(_ refs: Set<PrimitiveRef>) {
        guard !refs.isEmpty else { return }
        for ref in refs { for i in landsOf.removeValue(forKey: ref) ?? [] where live[i] { live[i] = false; tombstones += 1 } }
        order.removeAll { key in
            guard refs.contains(key.a) || key.b.map(refs.contains) == true else { return false }
            violations.removeValue(forKey: key)
            return true
        }
        if wantsConnectivity { connectivity.remove(refs) }
    }

    /// `new` lands as the extra part of a view over the committed ones, with their scope bits (`rows`: the row of a land whose
    /// row the evaluator did not index, DF-802). Nothing is stored.
    func view(adding new: [PcbCopper.Land], rows: (PrimitiveRef) -> LibraryPrimitive?) -> View {
        let extraAdmitted = new.flatMap { land in oracle.admission(land, row: rows(land.ref)) }
        return View(base: lands, extra: new, baseAdmitted: admitted, extraAdmitted: extraAdmitted, stride: stride)
    }

    /// Stores `new` lands (their scope bits, their graph nodes, barrels and plane connections) and returns the view over all.
    @discardableResult mutating func add(_ new: [PcbCopper.Land], rows: (PrimitiveRef) -> LibraryPrimitive?) -> View {
        let view = view(adding: new, rows: rows)
        let base = lands.count
        for (k, land) in new.enumerated() {
            landsOf[land.ref, default: []].append(base + k)
            // ponytail: a barrel is no graph node: touching other-net copper it is a Clearance violation at gap 0, not
            // a Short-Circuit; a node per barrel layer if a board needs the short.
            if wantsConnectivity, land.bars == nil, !land.barrel { Self.node(land, board: board, planes: planes, into: &connectivity) }
        }
        lands += new; admitted += view.extraAdmitted; live += [Bool](repeating: true, count: new.count)
        return view
    }

    /// The land's node, its barrel (a via, a through-hole or Multi-Layer pad) and the planes a plated barrel of its net meets
    /// (`board`: the version holding the land's row; `connectivity`: the live graph, or a preview's copy).
    static func node(_ land: PcbCopper.Land, board: Board, planes: Planes, into connectivity: inout PcbConnectivity) {
        let bounds = land.outline.bounds, s = Int(land.ref.slot)
        let n = connectivity.add(.land(land.ref, land.layer), net: land.net, bounds: bounds)
        switch land.ref.kind {
        case .vias:
            let b = connectivity.add(.barrel(land.ref), net: land.net, bounds: bounds)
            connectivity.connect(n, b, .barrel)
            let r = board.vias.columns.row(at: s, document: board.document), copper = board.copperLayers
            if let net = land.net, let start = copper.firstIndex(of: r.startLayer), let end = copper.firstIndex(of: r.endLayer), !planes.clears(.vias, { r.header }, board: board) {
                for (layer, position) in planes.positions where (min(start, end)...max(start, end)).contains(position) {
                    join(b, layer, net, ScenePoint(x: Double(r.x), y: Double(r.y)), planes: planes, into: &connectivity)
                }
            }
        case .pads:
            let c = board.pads.columns, center = ScenePoint(x: Double(c.x[s]), y: Double(c.y[s]))
            guard c.holeSize[s] > 0 || c.header.layer[s].rawValue == 0x0103_000F else { connectivity.setPad(n, (land.ref, center)); return }
            let b = connectivity.add(.barrel(land.ref), net: land.net, bounds: bounds, pad: (land.ref, center))
            connectivity.connect(n, b, .barrel)
            if let net = land.net, c.plated[s], c.holeSize[s] > 0, !planes.clears(.pads, { board.pads.columns.row(at: s, document: board.document).header }, board: board) {
                for layer in planes.positions.keys { join(b, layer, net, center, planes: planes, into: &connectivity) }
            }
        default: break
        }
    }

    /// Joins barrel `b` of `net` centred at `center` to `layer`'s plane or to its owner split-plane region (`Planes.join`,
    /// DF-846; region nodes exist from `init`).
    private static func join(_ b: Int, _ layer: PcbLayer, _ net: NetID, _ center: ScenePoint, planes: Planes,
                             into connectivity: inout PcbConnectivity) {
        switch planes.join(layer, net, center) {
        case .some(-1): connectivity.connect(b, connectivity.add(.plane(layer), net: net, bounds: .empty), .plane)
        case let i?: if let r = connectivity.ids[.splitPlane(layer, i)] { connectivity.connect(b, r, .plane) }
        case nil: break
        }
    }

    /// Stores what a pass found: counts, violations in pass order, the touch edges and the Short-Circuit pairs among them.
    mutating func absorb(_ pass: Pass, _ view: View) {
        counts.add(pass.counts)
        for (key, v) in pass.found where violations.updateValue(v, forKey: key) == nil { order.append(key) }
        guard wantsConnectivity else { return }
        for (a, b, at) in pass.touches {
            let A = view[a], B = view[b]
            guard let x = connectivity.ids[.land(A.ref, A.layer)], let y = connectivity.ids[.land(B.ref, B.layer)] else { continue }
            connectivity.connect(x, y, .touch(layer: A.layer, at: at))
            if let v = shortViolation(a, b, view, at: at, sorts: pass.sorts), violations.updateValue(v, forKey: v.key) == nil { order.append(v.key) }
        }
    }

    /// A touching pair of two nets is a Short-Circuit violation under the first Short-Circuit rule whose scopes match it, unless
    /// that rule allows short circuits, or a net tie covers it (a waived one is kept, `isWaived`). `at` is nil only for a certified touch, never of two
    /// nets (`mayCertifyTouch`): such a pair is a bug, asserted in Debug and skipped.
    func shortViolation(_ a: Int, _ b: Int, _ view: View, at: ScenePoint?, sorts: Bool = false) -> Violation? {
        let (P, Q) = (view[a], view[b])
        guard P.net.flatMap({ x in Q.net.map { $0 != x } }) ?? Self.noNetPadAndRoute(P, Q), let governing = oracle.short(view.admission(a), view.admission(b)),
              !governing.allowed, case let rule = governing.rule, !tieExempt(P, Q), !tieExempt(Q, P) else { return nil }
        guard let at else { assertionFailure("a touch between two nets without its contact point"); return nil }
        let (A, B) = sorts ? Self.sceneOrder(P, Q) : (P, Q)
        var frame = A.outline.bounds
        frame.include(B.outline.bounds)
        return Violation(key: Violation.Key(rule: rule, layer: A.layer, A.ref, B.ref), rule: rules[rule].name, objects: [.primitive(board.document, A.ref), .primitive(board.document, B.ref)],
                         layer: A.layer, measured: 0, required: 0, location: at, bounds: frame)
    }

    /// The Un-Routed Net violations, one per missing ratsnest line, computed anew from the graph for `nets` (an advance's
    /// touched nets, DF-841; nil: every net, the full pass), each net under the first rule whose scope matches it (`unroutedRule`;
    /// a net no rule matches is not checked). A net's entries go to the end of `order`.
    mutating func unrouted(_ nets: Set<NetID>? = nil) {
        guard wantsConnectivity, !oracle.unrouted.isEmpty else { return }
        var gone = Set<Violation.Key>()
        if let nets {
            for net in nets { gone.formUnion(unroutedKeys.removeValue(forKey: net) ?? []); overCap.remove(net) }
        } else {
            gone = Set(unroutedKeys.values.joined()); unroutedKeys = [:]; overCap = []
        }
        if !gone.isEmpty {
            for key in gone { violations.removeValue(forKey: key) }
            order.removeAll { gone.contains($0) }
        }
        let multi = PcbLayer(0x0103_000F)
        let islands = connectivity.netIslands(nets)
        let broken = islands.byNet.filter { $0.value.count >= 2 && !islands.stale.contains($0.key) }.keys.sorted { $0.slot < $1.slot }
        for net in broken {
            guard let rule = unroutedRule(net)?.rule else { continue }
            let lines = connectivity.ratsnest(net, islands: islands)
            if lines == nil { overCap.insert(net) }
            for line in lines ?? [] {
                let key = Violation.Key(rule: rule, layer: multi, line.a, line.b)
                guard violations[key] == nil else { continue }
                unroutedKeys[net, default: []].append(key)
                var frame = connectivity.bounds(of: line.a)
                frame.include(connectivity.bounds(of: line.b))
                frame.include(line.from); frame.include(line.to)
                violations[key] = Violation(key: key, rule: rules[rule].name, objects: [.primitive(board.document, line.a), .primitive(board.document, line.b)], layer: multi,
                                            measured: line.distance, required: 0, location: ScenePoint(x: (line.from.x + line.to.x) / 2, y: (line.from.y + line.to.y) / 2), bounds: frame,
                                            closest: line.distance > 0 ? Violation.Closest(line.from, line.to) : nil)
                order.append(key)
            }
        }
    }

    // MARK: - Pair enumeration

    /// Every pair of lands on one layer whose bounds come within `reach`, each once (`a < b`), through a packed tree per layer.
    /// With a narrow phase, in three steps (pcb-drc.md#gpu-drc-design, item 3): enumerate (`test` up to its `gap` call, every
    /// count and oracle decision as without), certify (one batch, above `minimum` pending pairs), finish (in enumeration order: a
    /// certified pair is the nil gap, any other runs `gap` and the rest of `test`).
    func fullPairs(_ view: View, _ pass: inout Pass, narrowPhase: (any PcbNarrowPhase)? = nil, minimum: Int = 0) {
        if narrowPhase != nil { pass.pending = [] }
        let byLayer = Dictionary(grouping: 0..<view.count) { view[$0].layer }
        for layer in byLayer.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            let members = byLayer[layer]!
            // ponytail: PrimitiveRef carries the land index, as for edges below.
            let tree = PackedRTree(members.map { Self.box(view[$0].outline.bounds, grow: 0) }, members.map { PrimitiveRef(.tracks, UInt32($0)) })
            for a in members {
                if pass.counts.cancelled || Task.isCancelled { pass.counts.cancelled = true; return }
                tree.forEach(intersecting: Self.box(view[a].outline.bounds, grow: reach)) { if Int($0.slot) > a { test(a, Int($0.slot), view, &pass) } }
            }
        }
        guard let narrowPhase, let pending = pass.pending else { return }
        pass.pending = nil
        // Barrel pairs (DF-34) stay on the CPU, never sent and not counted as fallback: they are decided in their place below.
        let sent = pending.indices.filter { !view[pending[$0].a].barrel && !view[pending[$0].b].barrel }
        let batch = sent.count > minimum
            ? PcbNarrowBatch(count: view.count, outline: { view[$0].outline }, pairs: sent.map { i in
                let p = pending[i]
                return (p.a, p.b, p.required, p.rule >= 0 ? 0 : PcbNarrowBatch.touchTest | (mayCertifyTouch(p.a, p.b, view) ? PcbNarrowBatch.touchCertifiable : 0))
            }) : nil
        let answers = batch.flatMap { b in narrowPhase.certify(b).flatMap { $0.count == b.pairCount ? $0 : nil } }
        // Per pending pair: its batch slot, -1 when not sent, -2 for a barrel pair.
        var slots = [Int](repeating: -2, count: pending.count)
        for (k, i) in sent.enumerated() { slots[i] = batch?.slots[k] ?? -1 }
        var fallback = 0
        for (i, p) in pending.enumerated() where !pass.counts.cancelled {
            if i % 1024 == 1023, Task.isCancelled { pass.counts.cancelled = true; break }
            if let answers, slots[i] >= 0 {
                let answer = answers[slots[i]]
                if answer == 0 { continue }
                // Certified touch (Q2): the edge the CPU's `touch` would add, in its place, its point not computed.
                if answer == 2, p.rule < 0, mayCertifyTouch(p.a, p.b, view) { pass.touches.append((p.a, p.b, nil)); continue }
            }
            if slots[i] != -2 { fallback += 1 }
            if p.rule < 0 { touch(p.a, p.b, view, &pass); continue }
            guard let (measured, at, edges) = gap(p.a, p.b, below: p.required, view, &pass) else { continue }
            clearance(view[p.a], view[p.b], p.a, p.b, rule: p.rule, required: p.required, copper: p.copper, measured: measured, at: at, edges: edges, view, &pass)
        }
        if let batch {
            WorkCount.record(.gpuPairs, board.document, count: batch.pairCount)
            WorkCount.record(.gpuFallback, board.document, count: fallback)
        }
    }

    /// The view's extra lands against their committed neighbours (`index`, the new version's, within `reach`; the lands of
    /// `stale` refs left out) and against each other, each pair once.
    func neighbourPairs(_ view: View, stale: Set<PrimitiveRef>, index: SpatialIndex, _ pass: inout Pass) {
        let base = view.base.count
        // Board cutouts are Multi-Layer regions the copper index never lists; their cut lands (filed under the twin's ref when
        // it is live, as `PcbCopper.cuts`) are met here so an advance equals a fresh run.
        // ponytail: every live cutout's lands are bounds-tested per extra land; a cutout tree if a board has many.
        let cutouts = board.boardCutoutRegions.sorted().filter { board.regions.isLive(Int($0)) }.map {
            PrimitiveRef(board.shapeBasedRegions.isLive(Int($0)) ? .shapeBasedRegions : .regions, $0)
        }
        for k in view.extra.indices {
            if pass.counts.cancelled || Task.isCancelled { pass.counts.cancelled = true; return }
            let a = base + k, A = view[a]
            var near = Set<Int>()
            for ref in cutouts where ref != A.ref && !stale.contains(ref) {
                for b in landsOf[ref] ?? [] where live[b] && lands[b].layer == A.layer && lands[b].outline.bounds.overlaps(A.outline.bounds, grow: reach) { near.insert(b) }
            }
            func collect(_ ref: PrimitiveRef) {
                guard ref != A.ref, !stale.contains(ref) else { return }
                for b in landsOf[ref] ?? [] where live[b] && lands[b].layer == A.layer { near.insert(b) }
            }
            let box = Self.box(A.outline.bounds, grow: reach)
            index.forEachCopper(on: A.layer, intersecting: box, collect)
            // Keep-Out Layer objects have lands on every signal layer (B1442).
            index.forEach(on: PcbCopper.keepOutLayer, intersecting: box, collect)
            // A via's or pad's barrel lies on layers its copper does not reach (DF-34): `forEachCopper` leaves it out there.
            index.forEachMasked(intersecting: box, collect)
            for b in near.sorted() { test(a, b, view, &pass) }
            for m in view.extra.indices where m > k && view[base + m].layer == A.layer && A.outline.bounds.overlaps(view[base + m].outline.bounds, grow: reach) {
                test(a, base + m, view, &pass)
            }
        }
    }

    // MARK: - The pair test (moved from `PcbRuleCheck.checkClearance`)

    func isTie(_ c: UInt32) -> Bool { board.components.isLive(Int(c)) && board.components.columns.kind[Int(c)].netTie }

    /// A tie's copper against its own copper or copper on a net its pads tie. Observed (Urukul, 0 in Altium 26.1.1's
    /// DRC); applied to every rule as a clear rule, not a caveat. Other nets stay checked.
    func tieExempt(_ a: PcbCopper.Land, _ b: PcbCopper.Land) -> Bool {
        guard isTie(a.component), a.bars == nil, b.bars == nil else { return false }
        return b.component == a.component || b.net.map { tied[a.component]?.contains($0) == true } == true
    }

    func edgeTree(_ i: Int, _ view: View, _ pass: inout Pass) -> PackedRTree {
        if let tree = pass.edgeTrees[i] { return tree }
        let edges = view[i].outline.edges
        // ponytail: PrimitiveRef carries the edge index (PackedRTree's payload type); a generic payload if this spreads.
        let tree = PackedRTree(edges.map { Self.box($0.0, $0.1, grow: 0) }, edges.indices.map { PrimitiveRef(.tracks, UInt32($0)) })
        pass.edgeTrees[i] = tree
        return tree
    }

    /// Whether `p` lies in land `i`'s filled area: even-odd crossings of a ray towards +x, edges found by their tree. Stays
    /// Double (DF-760): a kernel answer outside its >= 1 tick band can never differ from this test (error about 1e-7 tick).
    /// `o`: land `i`'s outline, passed borrowed (a copy per probe was about a fifth of LimeSDR's pass).
    func covers(_ i: Int, _ o: PcbRuleCheck.Outline, _ p: ScenePoint, _ view: View, _ pass: inout Pass) -> Bool {
        guard !o.rings.isEmpty, p.x >= o.bounds.minX, p.x <= o.bounds.maxX, p.y >= o.bounds.minY, p.y <= o.bounds.maxY else { return false }
        guard o.edges.count > 64 else { return o.covers(p) }
        var winding = 0, crossings = 0
        let ray = Self.box(p, ScenePoint(x: o.bounds.maxX, y: p.y), grow: 0)
        edgeTree(i, view, &pass).forEach(intersecting: ray) {
            let c = o.crossing(Int($0.slot), p)
            winding += c; crossings += c & 1
        }
        return o.nonzero ? winding != 0 : crossings % 2 == 1
    }

    /// The gap between two objects' copper and where it is, when it is below `limit`. The kernel decides each edge pair the
    /// trees find, with `need` already reduced by `tolerance` (whole ticks: rule lengths are rounded by `ticks(_:)`); the
    /// kernel's `closest` only reports the value and the marker. `edges`: A's and B's edge closest in Double (`copperEnds` reads
    /// them once a violation is recorded); nil when overlapping.
    func gap(_ a: Int, _ b: Int, below limit: Double, _ view: View, _ pass: inout Pass) -> (Double, ScenePoint, edges: (Int, Int)?)? {
        guard limit > PcbRuleCheck.tolerance else { return nil }
        // Swept in scene order whichever land the pass met first, so tied edge pairs (pads, fills, regions) pick the same
        // pair in the full pass and in `advanced` (as the creepage check does).
        let swapped = Self.sceneOrder(view[a], view[b]).0.ref != view[a].ref
        let (i, j) = swapped ? (b, a) : (a, b)
        guard let r = gap(i, view[i].outline, j, view[j].outline, below: limit, view, &pass) else { return nil }
        return (r.0, r.1, r.edges.map { swapped ? ($0.1, $0.0) : $0 })
    }

    /// The two copper edge points of a gap: the closest centreline points of edges `e` (A's, B's) moved by each half width
    /// towards the other. `hypot` of them is the Double gap `gap` measures.
    static func copperEnds(_ A: PcbRuleCheck.Outline, _ B: PcbRuleCheck.Outline, _ e: (Int, Int)) -> Violation.Closest? {
        let (p, q) = closestPoints(A.edges[e.0].0, A.edges[e.0].1, B.edges[e.1].0, B.edges[e.1].1)
        return Violation.Closest.inset(p, q, A.radius, B.radius)
    }

    /// `gap` on the two outlines, borrowed from the view (no per-pair copy of either land).
    private func gap(_ a: Int, _ A: PcbRuleCheck.Outline, _ b: Int, _ B: PcbRuleCheck.Outline, below limit: Double, _ view: View, _ pass: inout Pass) -> (Double, ScenePoint, edges: (Int, Int)?)? {
        let tolerance = PcbRuleCheck.tolerance
        if let p = B.probes.first(where: { covers(a, A, $0, view, &pass) }) { return (0, p, nil) }
        if let p = A.probes.first(where: { covers(b, B, $0, view, &pass) }) { return (0, p, nil) }
        let reach = limit + A.radius + B.radius, need = Int64((limit - tolerance).rounded())
        var best = reach, at = ScenePoint(x: 0, y: 0), overlap = false, uncertain = false, closer = false
        var edges: (small: Int, big: Int)?
        var reported = (distance: Double.infinity, at: P64(0, 0))
        // The edges of the outline with fewer against the other's (its tree above 64 edges), both borrowed; false when cancelled.
        func sweep(_ small: PcbRuleCheck.Outline, _ big: PcbRuleCheck.Outline, _ bigIndex: Int) -> Bool {
            let frame = Self.box(big.bounds, grow: reach)
            func visit(_ k: Int, _ m: Int) {
                let e = Shape(.segment(small.ticks[k].0, small.ticks[k].1), radius: small.tickRadius, error: small.tickError)
                let f = Shape(.segment(big.ticks[m].0, big.ticks[m].1), radius: big.tickRadius, error: big.tickError)
                switch relation(e, f, need: need) {
                case .clear: return
                case .overlap: overlap = true
                case .uncertain: uncertain = true
                case .closer: closer = true
                }
                let (d, p) = PcbRuleCheck.closest(small.edges[k].0, small.edges[k].1, big.edges[m].0, big.edges[m].1)
                if d < best { best = d; at = p; edges = (k, m) }
                let r = SwiftiumGeometry.closest(e, f)
                if r.distance < reported.distance { reported = r }
            }
            let tree = big.edges.count > 64 ? edgeTree(bigIndex, view, &pass) : nil
            for (k, e) in small.edges.enumerated() {
                if k % 1024 == 1023, Task.isCancelled { pass.counts.cancelled = true; return false }
                let near = Self.box(e.0, e.1, grow: reach)
                guard near.intersects(frame) else { continue }
                if let tree { tree.forEach(intersecting: near) { visit(k, Int($0.slot)) } } else { for m in big.edges.indices { visit(k, m) } }
            }
            return true
        }
        let smallIsA = A.edges.count <= B.edges.count
        guard smallIsA ? sweep(A, B, b) : sweep(B, A, a) else { return nil }
        let marker = ScenePoint(x: Double(reported.at.x), y: Double(reported.at.y))
        if overlap { return (0, marker, nil) }
        let pair = edges.map { smallIsA ? ($0.small, $0.big) : ($0.big, $0.small) }
        // ponytail: inside the kernel's error band (arc chords, rounded contours, rotated pads) the Double distance keeps
        // today's decision, so the corpus counts do not move with the band.
        let g = max(0, best - A.radius - B.radius)
        if uncertain { return best < reach && g < limit - tolerance ? (g, at, pair) : nil }
        return closer ? (reported.distance, marker, pair) : nil
    }

    /// Whether a touch-only pair's contact point may stay not computed when a narrow phase certifies the touch (Q2, owner
    /// 2026-11-18): one net, or a land with no net. No read asks for such a point: `shorts()` and Short-Circuit read touches of
    /// two different nets only, and a land's net changes only through a changed row, whose edges `advanced` drops and re-tests.
    func mayCertifyTouch(_ a: Int, _ b: Int, _ view: View) -> Bool {
        let x = view[a].net, y = view[b].net
        return (x == nil || y == nil || x == y) && !Self.noNetPadAndRoute(view[a], view[b])
    }

    /// B1443 (Altium 26.1.1 2026-11-21, Einsy with net PE3 removed: no-net pads FB37-2 and U2-5 and three no-net tracks):
    /// a no-net pad and a no-net track or arc are never Clearance-checked (touching and 6.5 mil apart under an 8 mil rule, none
    /// listed), and touching they are a Short-Circuit (both pad-track contacts listed; the tracks touching each other are not).
    static func noNetPadAndRoute(_ A: PcbCopper.Land, _ B: PcbCopper.Land) -> Bool {
        guard A.net == nil, B.net == nil, A.bars == nil, B.bars == nil else { return false }
        let kinds: Set = [A.ref.kind, B.ref.kind]
        return kinds.contains(.pads) && !kinds.isDisjoint(with: [.tracks, .arcs])
    }

    /// Whether two copper lands touch (the pair test's gap 0), for pairs no rule governs: a touch edge of the graph.
    func touch(_ a: Int, _ b: Int, _ view: View, _ pass: inout Pass) {
        if pass.pending != nil { pass.pending?.append((a, b, -1, PcbRuleCheck.tolerance + 1, true)); return }
        if let (measured, at, _) = gap(a, b, below: PcbRuleCheck.tolerance + 1, view, &pass), measured == 0 { pass.touches.append((a, b, at)) }
    }

    func test(_ a: Int, _ b: Int, _ view: View, _ pass: inout Pass) {
        pass.visits += 1
        if pass.visits % 1024 == 0, Task.isCancelled { pass.counts.cancelled = true }
        guard !pass.counts.cancelled else { return }
        let A = view[a], B = view[b]
        // A keep-out meets only copper of the kinds it bars, never another keep-out.
        func meets(_ k: PcbCopper.Land, _ o: PcbCopper.Land) -> Bool { k.bars.map { $0 & o.kind.bit != 0 && o.bars == nil } ?? true }
        guard A.ref != B.ref, meets(A, B), meets(B, A) else { return }
        // A pour is built around a barrel by its own clearance (DF-34): a barrel never pairs with pour copper (pieces and
        // polygon-owned regions, tracks, arcs). A cut (an unplated hole, a board cutout: B1806, B1807) does, but never with another
        // cut or barrel.
        guard !(A.barrel && !A.cut && B.polygon != .max || B.barrel && !B.cut && A.polygon != .max), !(A.cut && B.barrel || B.cut && A.barrel) else { return }
        // Two copper lands whose bounds meet may touch: the graph wants to know, whichever rule governs them.
        let copper = !pass.countsOnly && wantsConnectivity && A.bars == nil && B.bars == nil && !A.barrel && !B.barrel && A.outline.bounds.overlaps(B.outline.bounds, grow: 0)
        // A 0 or invalid cell counts only the pairs the full pass discovers (bounds within `reach`; an advance finds neighbours
        // by row boxes), keyed in scene order whichever land the pass met first, so a live state equals a full pass.
        func pairKey() -> String? {
            guard A.outline.bounds.overlaps(B.outline.bounds, grow: reach) else { return nil }
            let (P, Q) = Self.sceneOrder(A, B)
            return P.word + "-" + Q.word
        }
        let w: Int, required: Double
        switch oracle.required(A, view.admission(a), B, view.admission(b)) {
        case .ungoverned, .ignoredPads: if copper { touch(a, b, view, &pass) }; return
        case .zeroCell(let r):
            if let k = pairKey() { pass.counts.zeroCount[r] += 1; pass.counts.zeroPairs[r][k, default: 0] += 1 }
            if copper { touch(a, b, view, &pass) }; return
        case .invalidCell(let r):
            if let k = pairKey() { pass.counts.invalidCount[r] += 1; pass.counts.invalidPairs[r][k, default: 0] += 1 }
            if copper { touch(a, b, view, &pass) }; return
        case .gap(let r, let ticks): (w, required) = (r, ticks)
        }
        guard A.outline.bounds.overlaps(B.outline.bounds, grow: required) else { return }
        pass.counts.pairsTested[w] += 1
        guard !pass.countsOnly else { return }
        guard required > PcbRuleCheck.tolerance else { if copper { touch(a, b, view, &pass) }; return }
        if pass.pending != nil { pass.pending?.append((a, b, w, required, copper)); return }
        guard let (measured, at, edges) = gap(a, b, below: required, view, &pass) else { return }
        clearance(A, B, a, b, rule: w, required: required, copper: copper, measured: measured, at: at, edges: edges, view, &pass)
    }

    /// The rest of `test` once `gap` found one: the touch edge, the same-net and tie exemptions, the violation.
    func clearance(_ A: PcbCopper.Land, _ B: PcbCopper.Land, _ a: Int, _ b: Int, rule w: Int, required: Double, copper: Bool, measured: Double, at: ScenePoint,
                   edges: (Int, Int)?, _ view: View, _ pass: inout Pass) {
        if measured == 0, copper { pass.touches.append((a, b, at)) }
        // Touching copper of one net is connected, not a gap (Likely, for Any Net and Same Net Only rules). Touching copper
        // that has no net is read the same way only for tracks, arcs and texts (Likely, two boards: round 2 lists no pair of
        // two touching no-net tracks, LimeSDR: no two touching no-net texts); no-net pads, vias, fills and regions stay reported.
        // A keep-out is not copper, so its pairs stay reported (Altium lists them). B319 (Likely, Altium 26.1.1 2026-11-17:
        // 0 on four hand-drawn no-net track pairs): two no-net tracks or arcs are never checked, touching or not; nor a no-net pad
        // and a no-net track or arc (B1443). drc-view U4 (a real board, Altium 2026-09-28 report 0 on 8 D2PAK tab pads touching their
        // footprint's extra region): touching no-net copper of one component, any kinds, is connected too; another component's stays reported.
        let stroke: Set<PrimitiveKind> = [.tracks, .arcs, .texts], routing: Set<PrimitiveKind> = [.tracks, .arcs]
        if A.net == B.net, A.bars == nil, B.bars == nil,
           measured == 0 && (A.net != nil || (stroke.contains(A.ref.kind) && stroke.contains(B.ref.kind)) || A.component != .max && A.component == B.component)
            || A.net == nil && routing.contains(A.ref.kind) && routing.contains(B.ref.kind) || Self.noNetPadAndRoute(A, B) { return }
        if tieExempt(A, B) || tieExempt(B, A) { return }
        // B1806/B1807: a cut touching copper of a net is also a Short-Circuit (Altium lists the pad or the cutout and the copper); after the tie exemption, as for other pairs.
        if measured == 0, A.cut != B.cut, (A.cut ? B : A).net != nil, let short = oracle.short(view.admission(a), view.admission(b)), !short.allowed {
            let (P, Q) = Self.sceneOrder(A, B), key = Violation.Key(rule: short.rule, layer: A.layer, A.ref, B.ref)
            var frame = A.outline.bounds
            frame.include(B.outline.bounds)
            pass.found.append((key, Violation(key: key, rule: rules[short.rule].name, objects: [.primitive(board.document, P.ref), .primitive(board.document, Q.ref)],
                                              layer: A.layer, measured: 0, required: 0, location: at, bounds: frame)))
        }
        // A Keep-Out Layer object's lands come after the signal layers' in the scene, and barrels after every land, so a keep-out
        // or barrel pair is put in scene order.
        let (P, Q) = pass.sorts || A.bars != nil || B.bars != nil || A.barrel || B.barrel ? Self.sceneOrder(A, B) : (A, B)
        var frame = A.outline.bounds
        frame.include(B.outline.bounds)
        let key = Violation.Key(rule: w, layer: A.layer, A.ref, B.ref)
        // The ends are found in scene order (P, Q), so the full pass and `advanced` (which meet the pair in different orders) pick
        // the same end on offset parallel tracks.
        let swapped = P.ref != A.ref
        let ends = measured > 0 ? edges.flatMap { e in swapped ? Self.copperEnds(B.outline, A.outline, (e.1, e.0))
                                                       : Self.copperEnds(A.outline, B.outline, e) } : nil
        pass.found.append((key, Violation(key: key, rule: rules[w].name, objects: [.primitive(board.document, P.ref), .primitive(board.document, Q.ref)],
                                          layer: A.layer, measured: measured, required: required, location: at, bounds: frame, closest: ends)))
    }

    // MARK: - Width (moved from `PcbRuleCheck.checkWidth`)

    /// The Width check of one track or arc of `board` (`object`: the row as scopes see it; a would-be row's through
    /// `PcbQueryEvaluator.object(_:as:)`). A pour's hatch tracks are polygon copper, not routing (Likely).
    func width(_ ref: PrimitiveRef, in board: Board, object: PcbQueryEvaluator.Object, _ pass: inout Pass) {
        let h = board.table(ref.kind).header, s = Int(ref.slot), layer = h.layer[s]
        guard PcbRuleCheck.signal(layer), !PcbRuleCheck.isKeepout(board, ref), !board.polygons.isLive(Int(h.polygon[s])),
              !pairNets.contains(h.net[s]),
              let r = oracle.widths.first(where: { $0.scope.matches(object, itself: true) == true }) else { return }
        let width: Double, at: ScenePoint
        // The unit normal at `at` (across a track, radial on an arc): the width's two sides are `at` -/+ width / 2 along it.
        var normal = (x: 0.0, y: 1.0)
        var frame = SceneBounds.empty
        switch ref.kind {
        case .tracks:
            let t = board.tracks.columns
            let (a, b) = (ScenePoint(x: Double(t.startX[s]), y: Double(t.startY[s])), ScenePoint(x: Double(t.endX[s]), y: Double(t.endY[s])))
            width = Double(t.width[s])
            for p in SceneGeometry.track(start: a, end: b, width: width).boundsCorners { frame.include(p) }
            at = ScenePoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            let length = hypot(b.x - a.x, b.y - a.y)
            if length > 0 { normal = (-(b.y - a.y) / length, (b.x - a.x) / length) }
        case .arcs:
            let c = board.arcs.columns
            let (center, radius) = (ScenePoint(x: Double(c.centerX[s]), y: Double(c.centerY[s])), Double(c.radius[s]))
            width = Double(c.width[s])
            let geometry = SceneGeometry.arc(center: center, radius: radius, startAngle: c.startAngle[s], endAngle: c.endAngle[s], width: width)
            var sweep = (c.endAngle[s] - c.startAngle[s]).truncatingRemainder(dividingBy: 360)
            if sweep <= 0 { sweep += 360 }
            let middle = (c.startAngle[s] + sweep / 2) * .pi / 180
            for p in geometry.boundsCorners { frame.include(p) }
            at = ScenePoint(x: center.x + radius * cos(middle), y: center.y + radius * sin(middle))
            normal = (cos(middle), sin(middle))
        default: return
        }
        pass.counts.objectsTested[r.rule] += 1
        let (low, high) = r.limits(on: layer)
        guard width < low || width > high else { return }
        let key = Violation.Key(rule: r.rule, layer: layer, ref), half = width / 2
        let sides = width > 0 ? Violation.Closest(ScenePoint(x: at.x - normal.x * half, y: at.y - normal.y * half), ScenePoint(x: at.x + normal.x * half, y: at.y + normal.y * half)) : nil
        pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref)], layer: layer, measured: width,
                                          required: width < low ? low : high, location: at, bounds: frame, closest: sides)))
    }

    /// Two lands in the order the full scene emits their objects (`PCBSceneBuilder.build` parts: tracks, arcs, fills; pads, vias;
    /// regions; shape-based regions; texts; each by slot), which is the full pass's land order (DF-844).
    static func sceneOrder(_ a: PcbCopper.Land, _ b: PcbCopper.Land) -> (PcbCopper.Land, PcbCopper.Land) {
        func rank(_ ref: PrimitiveRef) -> (Int, UInt32) {
            let part: Int = switch ref.kind {
            case .tracks: 0
            case .arcs: 1
            case .fills: 2
            case .pads: 3
            case .vias: 4
            case .regions: 5
            case .shapeBasedRegions: 6
            case .texts: 7
            case .bodies: 8
            }
            return (part, ref.slot)
        }
        return rank(b.ref) < rank(a.ref) ? (b, a) : (a, b)
    }

    // MARK: - Boxes

    static func box(_ b: SceneBounds, grow: Double) -> BoundingBox {
        BoundingBox(minX: Int64((b.minX - grow).rounded(.down)), minY: Int64((b.minY - grow).rounded(.down)),
                    maxX: Int64((b.maxX + grow).rounded(.up)), maxY: Int64((b.maxY + grow).rounded(.up)))
    }

    static func box(_ a: ScenePoint, _ b: ScenePoint, grow: Double) -> BoundingBox {
        box(SceneBounds(minX: min(a.x, b.x), minY: min(a.y, b.y), maxX: max(a.x, b.x), maxY: max(a.y, b.y)), grow: grow)
    }
}

extension SceneBounds {
    func overlaps(_ other: SceneBounds, grow: Double) -> Bool {
        minX - grow <= other.maxX && other.minX <= maxX + grow && minY - grow <= other.maxY && other.minY <= maxY + grow
    }
}
