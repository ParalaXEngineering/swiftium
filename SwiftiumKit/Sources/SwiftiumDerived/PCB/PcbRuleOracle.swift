// Which Clearance or Width rule governs a copper pair or a track, and what it asks for (C7 `PcbRuleOracle`, batch B2;
// §5.3-§2.3). The rules of a kind are parsed once in priority order, each scope compiled once
// (`PcbQueryEvaluator.Scope`), and a pair's matrix cell read from a table indexed by `PcbCopper.Kind` codes. `PcbRuleCheck.run`
// decides with it; the live check (4b) and routing (3d) ask it per object without evaluating every scope again.
import Foundation
import SwiftiumModel

// A final class of `let`s, so it stays one word wherever it is copied, however many kinds it parses (drc-stack: inline it was
// 984 bytes, its evaluator's board included, and Debug frames keep a slot per copy). New kinds add `let`s here.
public final class PcbRuleOracle: Sendable {
    /// Connective Checking (`NETSCOPE`): which net relations a rule tests. Objects without a net differ from every object (Likely); the clearance test exempts a touching or overlapping (gap 0) no-net pair only when both are tracks, arcs or texts (Likely, two boards); no-net pads, vias, fills and regions stay tested, as do separated no-net pairs.
    enum NetScope: Sendable {
        case different, same, any
        func admits(_ a: NetID?, _ b: NetID?) -> Bool {
            switch self {
            case .any: true
            case .different: a == nil || b == nil || a != b
            case .same: a != nil && a == b
            }
        }
    }

    public struct Clearance: Sendable {
        /// The rule's position in the rules given (`PcbRuleCheck.Report.results`).
        public let rule: Int
        public let name: String
        /// The scopes, as positions in `PcbRuleOracle.scopes` (rules share scope texts).
        let scope1, scope2: Int
        let netScope: NetScope
        /// GENERICCLEARANCE, else GAP, in ticks.
        public let gap: Double
        /// Matrix cells by `First-Second` word, saved order first; a negative or out-of-range cell is -1.
        let cells: [String: Double]
        /// The cells of the copper kinds, at `a.rawValue * count + b.rawValue`.
        let table: [Double?]
        public let ignorePads: Bool
        /// The rule's own partial reasons, in result order: a higher-priority rule not checked or unknown, unreadable matrix
        /// entries, unknown scope matches.
        public let reasons: [String]
        /// The largest gap the rule asks for, cells of other object words included (the pair search reach).
        public var reach: Double { max(gap, cells.values.max() ?? 0) }
    }

    public struct Width: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        let native: PcbRules.Rule
        /// MINLIMIT and MAXLIMIT in ticks.
        public let low: Double, high: Double
        /// A higher-priority rule not checked or unknown, an unknown scope, the checking mode, unreadable per-layer limits,
        /// substacks, impedance profiles.
        public let reasons: [String]
        /// The limits on a layer: its saved `<CU>_MINWIDTH`/`_MAXWIDTH`, else the global ones (Likely).
        public func limits(on layer: PcbLayer) -> (low: Double, high: Double) {
            guard let cu = PcbRuleCheck.copperKey(layer) else { return (low, high) }
            return (PcbRuleCheck.ticks(PcbRuleCheck.value(native, cu + "_MINWIDTH")) ?? low, PcbRuleCheck.ticks(PcbRuleCheck.value(native, cu + "_MAXWIDTH")) ?? high)
        }
        /// The preferred width on a layer in ticks: its saved `<CU>_PREFWIDTH`, else `PREFEREDWIDTH`; nil when neither is readable.
        public func preferred(on layer: PcbLayer) -> Double? {
            PcbRuleCheck.copperKey(layer).flatMap { PcbRuleCheck.ticks(PcbRuleCheck.value(native, $0 + "_PREFWIDTH")) }
                ?? PcbRuleCheck.ticks(PcbRuleCheck.value(native, "PREFEREDWIDTH"))
        }
    }

    /// A Short-Circuit rule: its scopes as positions in `scopes`, and whether it allows the short.
    public struct Short: Sendable {
        public let rule: Int
        let scope1, scope2: Int
        public let allowed: Bool
    }

    /// The checked rules of each kind, highest priority first.
    public let clearance: [Clearance], widths: [Width], shorts: [Short]
    /// The checked HoleSize, MinimumAnnularRing and HoleToHoleClearance rules, highest priority first (`PcbHoleCheck.swift`).
    public let holeSizes: [HoleSize], rings: [AnnularRing], holeGaps: [HoleGap]
    /// The checked BoardOutlineClearance rules, highest priority first (`PcbOutlineCheck.swift`).
    public let outlines: [OutlineClearance]
    /// The checked NetAntennae rules, highest priority first (`PcbOutlineCheck.swift`).
    public let antennae: [Antenna]
    /// The checked Height and ComponentClearance rules, highest priority first (`PcbPlacementCheck.swift`).
    public let heights: [Height], componentGaps: [ComponentGap]
    /// The checked RoutingVias rules, highest priority first (`PcbRoutingViaCheck.swift`).
    public let routingVias: [RoutingVia]
    /// The checked UnpouredPolygon rules, highest priority first (`PcbPolygonCheck.swift`).
    public let unpouredPolygons: [UnpouredPolygon]
    /// The checked MinimumSolderMaskSliver, SilkToSolderMaskClearance, SilkToSilkClearance and SilkToBoardRegionClearance rules, highest priority first (`PcbMaskSilkCheck.swift`).
    public let slivers: [MaskSliver], silkMasks: [SilkMask], silkGaps: [MaskSliver], silkBoards: [MaskSliver]
    /// The checked Length rules, highest priority first (`PcbLengthCheck.swift`).
    public let netLengths: [NetLength]
    /// The checked MatchedLengths rules, highest priority first (`PcbLengthCheck.swift`).
    public let matchedLengths: [MatchedLength]
    /// The checked DiffPairsRouting rules, highest priority first (`PcbDiffPairCheck.swift`).
    public let diffPairs: [DiffPairRouting]
    /// The checked PlaneClearance rules, highest priority first (`PcbPlaneCheck.swift`).
    public let planeClearances: [PlaneClearance]
    /// The checked PolygonConnect rules, highest priority first (`PcbPolygonConnectCheck.swift`).
    public let polygonConnects: [PolygonConnect]
    /// The checked Creepage rules, highest priority first (`PcbCreepageCheck.swift`).
    public let creepage: [Creepage]
    /// The checked ViasUnderSMD and SMDToCorner rules, highest priority first (`PcbSmdCheck.swift`).
    public let smdVias: [SmdRule], smdCorners: [SmdRule]
    /// The checked AcuteAngle rules, highest priority first (`PcbAcuteAngleCheck.swift`).
    public let acuteAngles: [AcuteAngle]
    /// The checked LayerPairs and RoutingLayers rules, highest priority first (`PcbLayerRuleCheck.swift`).
    public let layerPairs: [LayerPair], routingLayers: [RoutingLayer]
    /// The checked RoomDefinition rules, highest priority first (`PcbRoomCheck.swift`).
    public let rooms: [Room]
    /// The checked UnRoutedNet rules, highest priority first (`PcbOutlineCheck.swift`).
    public let unrouted: [UnroutedNet]
    /// Why a Clearance, Width or hole rule is not checked at all, by its position in the rules given.
    public let refused: [Int: String]
    /// The board's candidates the scopes were compiled on, and the Clearance rules' distinct scopes.
    let evaluator: PcbQueryEvaluator, scopes: [PcbQueryEvaluator.Scope]

    /// The rules of one kind by ascending PRIORITY, then position.
    static func ordered(_ rules: [PcbRules.Rule], _ kinds: String...) -> [Int] { ordered(rules, kinds) }

    /// `ordered(_:_:)` for a kind saved under several RULEKIND words (HoleSize, MaxMinHoleSize).
    static func ordered(_ rules: [PcbRules.Rule], _ kinds: [String]) -> [Int] {
        rules.indices.filter { i in kinds.contains { rules[i].kind.caseInsensitiveCompare($0) == .orderedSame } }
            .sorted { (rules[$0].priority ?? .max, $0) < (rules[$1].priority ?? .max, $1) }
    }

    /// Parses `rules`' Clearance and Width rules on `board` (an object or pair is governed by the first of its kind whose scopes
    /// match it, enabled or not). A rule that cannot be checked shadows the rules below it with a reason.
    public init(_ board: Board, rules: [PcbRules.Rule], evaluator: PcbQueryEvaluator? = nil) {
        let evaluator = evaluator ?? PcbQueryEvaluator(board)
        // Each scope text is compiled once, when a rule that passed the refusal guards reads it.
        var scopes: [String: PcbQueryEvaluator.Scope] = [:]
        func scope(_ text: String) -> PcbQueryEvaluator.Scope {
            if let s = scopes[text] { return s }
            let s = evaluator.scope(text)
            scopes[text] = s
            return s
        }
        var distinct: [PcbQueryEvaluator.Scope] = [], position: [String: Int] = [:]
        func index(_ text: String) -> Int {
            if let i = position[text] { return i }
            position[text] = distinct.count
            distinct.append(scope(text))
            return distinct.count - 1
        }
        var refused: [Int: String] = [:], clearance: [Clearance] = [], shadow: String?
        for i in Self.ordered(rules, "Clearance") {
            let rule = rules[i]
            var why: [String] = []
            if let shadow { why.append(shadow) }
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            guard let gap = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "GENERICCLEARANCE") ?? PcbRuleCheck.value(rule, "GAP")), gap >= 0 else {
                refuse("no readable minimum clearance (GENERICCLEARANCE or GAP)"); continue
            }
            let netScope: NetScope
            switch PcbRuleCheck.value(rule, "NETSCOPE")?.lowercased() {
            case nil, "differentnets": netScope = .different
            case "anynet": netScope = .any
            case "samenetonly": netScope = .same
            case let other?: refuse("Connective Checking \(other) is not checked"); continue
            }
            if let kind = PcbRuleCheck.value(rule, "LAYERKIND"), kind.caseInsensitiveCompare("SameLayer") != .orderedSame { refuse("LAYERKIND \(kind) is not checked"); continue }
            let matrix = PcbClearanceMatrix(PcbRuleCheck.value(rule, "OBJECTCLEARANCES") ?? "")
            var cells: [String: Double] = [:]
            // A negative or out-of-range cell is kept as -1: its pair is not checked.
            func cellValue(_ ticks: Int64) -> Double { ticks >= 0 && Double(ticks) <= 0x1p50 ? Double(ticks) : -1 }
            for cell in matrix.cells { cells[cell.first + "-" + cell.second] = cellValue(cell.ticks) }
            for cell in matrix.cells where cells[cell.second + "-" + cell.first] == nil { cells[cell.second + "-" + cell.first] = cellValue(cell.ticks) }
            if matrix.cells.count < matrix.entries.count { why.append("\(matrix.entries.count - matrix.cells.count) matrix entries are unreadable") }
            let one = scope(rule.scope1), two = scope(rule.scope2)
            if let invalid = Self.invalid(one, 1) ?? Self.invalid(two, 2) { refuse(invalid); continue }
            let unknown = [Self.unknown(one, 1, board), Self.unknown(two, 2, board)].compactMap { $0 }
            why += unknown
            if !unknown.isEmpty, shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            let kinds = PcbCopper.Kind.allCases
            let table = kinds.flatMap { a in kinds.map { b in cells[a.word + "-" + b.word] } }
            clearance.append(Clearance(rule: i, name: rule.name, scope1: index(rule.scope1), scope2: index(rule.scope2), netScope: netScope, gap: gap, cells: cells, table: table,
                                       ignorePads: PcbRuleCheck.flag(rule, "IGNOREPADTOPADCLEARANCEINFOOTPRINT"), reasons: why))
        }
        var widths: [Width] = []
        shadow = nil
        for i in Self.ordered(rules, "Width") {
            let rule = rules[i]
            var why: [String] = []
            if let shadow { why.append(shadow) }
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            guard let low = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "MINLIMIT")), let high = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "MAXLIMIT")) else {
                refuse("no readable MINLIMIT and MAXLIMIT"); continue
            }
            // B324: the primitives the scope matches itself; a component's other-layer tracks are not governed through it.
            let one = scope(rule.scope1)
            if let invalid = Self.invalid(one, 1) { refuse(invalid); continue }
            // Only tracks and arcs are checked, by their own result: other objects the scope leaves unknown (a pad's Width) do not matter.
            if let unknown = Self.unknown(one, 1, board), one.unknownCount(of: [.tracks, .arcs]) > 0 {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            switch PcbRuleCheck.value(rule, "CHECKCONNECTEDCOPPER")?.uppercased() {
            // Likely: absent is the individual check. Altium 26.1.1 writes no key for a new Width rule and
            // keeps TRUE on re-save; no corpus file saves FALSE; 34 equals the individual count.
            case "FALSE", nil: break
            case "TRUE": why.append("connected-copper width is not measured: each track and arc is checked alone")
            default: why.append("the width checking mode (CHECKCONNECTEDCOPPER) is unreadable: each track and arc is checked alone")
            }
            let unreadable = rule.native.count(where: { field in
                (PcbRuleSchema.matches("<CU>_MINWIDTH", field.key) || PcbRuleSchema.matches("<CU>_MAXWIDTH", field.key)) && PcbRuleCheck.ticks(field.value) == nil
            })
            if unreadable > 0 { why.append("\(unreadable) per-layer width limits are unreadable: the global limit is used on those layers") }
            if rule.native.contains(where: { PcbRuleSchema.matches("<CU>_{guid}_MINWIDTH", $0.key) || PcbRuleSchema.matches("<CU>_{guid}_MAXWIDTH", $0.key) }) {
                why.append("substack widths are not resolved: the layer keys without a substack are used")
            }
            if PcbRuleCheck.flag(rule, "IMPEDANCEPROFILEDRIVEN") { why.append("impedance-profile widths are not resolved: the saved limits are used") }
            widths.append(Width(rule: i, name: rule.name, scope: one, native: rule, low: low, high: high, reasons: why))
        }
        // B1443 (Altium 26.1.1 2026-11-21): a touching pair is governed by the first Short-Circuit rule whose scopes match it,
        // as Clearance; Einsy's priority-1 `bot_entry_header` (Allowed, two pad classes) left its other shorts to `ShortCircuit`.
        (holeSizes, rings, holeGaps) = Self.holeRules(board, rules, scope: scope, refused: &refused)
        outlines = Self.outlineRules(board, rules, scope: scope, refused: &refused)
        antennae = Self.antennaRules(board, rules, scope: scope, refused: &refused)
        heights = Self.heightRules(board, rules, scope: scope, refused: &refused)
        componentGaps = Self.componentGapRules(board, rules, scope: scope, refused: &refused)
        routingVias = Self.routingViaRules(board, rules, scope: scope, refused: &refused)
        unpouredPolygons = Self.unpouredPolygonRules(board, rules, scope: scope, refused: &refused)
        slivers = Self.sliverRules(board, rules, scope: scope, refused: &refused); silkMasks = Self.silkMaskRules(board, rules, scope: scope, refused: &refused)
        silkGaps = Self.silkGapRules(board, rules, scope: scope, refused: &refused); silkBoards = Self.silkBoardRules(board, rules, scope: scope, refused: &refused)
        netLengths = Self.lengthRules(board, rules, scope: scope, refused: &refused)
        matchedLengths = Self.matchedLengthRules(board, rules, scope: scope, refused: &refused)
        diffPairs = Self.diffPairRules(board, rules, scope: scope, refused: &refused)
        planeClearances = Self.planeClearanceRules(board, rules, scope: scope, refused: &refused)
        polygonConnects = Self.polygonConnectRules(board, rules, scope: scope, refused: &refused)
        creepage = Self.creepageRules(board, rules, scope: scope, refused: &refused)
        (smdVias, smdCorners) = Self.smdRules(board, rules, scope: scope, refused: &refused)
        acuteAngles = Self.acuteAngleRules(board, rules, scope: scope, refused: &refused)
        (layerPairs, routingLayers) = Self.layerRules(board, rules, scope: scope, refused: &refused)
        rooms = Self.roomRules(board, rules, scope: scope, refused: &refused)
        unrouted = Self.unroutedRules(board, rules, scope: scope, refused: &refused)
        shorts = Self.ordered(rules, "ShortCircuit").map { Short(rule: $0, scope1: index(rules[$0].scope1), scope2: index(rules[$0].scope2), allowed: PcbRuleCheck.flag(rules[$0], "ALLOWED")) }
        self.clearance = clearance; self.widths = widths; self.refused = refused; self.evaluator = evaluator; self.scopes = distinct
    }

    static func invalid(_ scope: PcbQueryEvaluator.Scope, _ n: Int) -> String? {
        if case .invalid(let message) = scope.status { "scope \(n) is invalid: \(message)" } else { nil }
    }

    /// Why some objects' matches are unknown. `InPolygon` is unknown only for split-plane membership, so a scope whose only unknown
    /// keyword it is leaves only plane-layer objects undecided when every split plane and its copper lie off the signal and
    /// Multi-Layer layers, which neither Clearance nor Width checks (Urukul: one split plane on P5): the scope is exact for the check.
    static func unknown(_ scope: PcbQueryEvaluator.Scope, _ n: Int, _ board: Board) -> String? {
        guard case .partial(let names) = scope.status else { return nil }
        if names.allSatisfy({ $0.caseInsensitiveCompare("InPolygon") == .orderedSame }) && PcbRuleCheck.splitPlanesOffSignal(board) { return nil }
        return "scope \(n) is unknown for \(scope.unknownCount) objects (\(names.joined(separator: ", ")))"
    }

    // MARK: - Clearance

    /// What governs a pair of lands on one layer.
    public enum Required: Sendable, Equatable {
        /// The governing rule (its position in the rules given) and the gap it asks for, in ticks.
        case gap(rule: Int, ticks: Double)
        /// Governed by `rule`, not checked: a 0 matrix cell (Likely unchecked, never a zero threshold), a negative or out-of-range
        /// cell, or two pads of one footprint under Ignore Pad to Pad Clearances within a footprint.
        case zeroCell(rule: Int), invalidCell(rule: Int), ignoredPads(rule: Int)
        /// No rule's scopes and Connective Checking admit the pair.
        case ungoverned
    }

    /// Per Clearance rule, bit 1 when its first scope matches `land`, bit 2 its second: the land, or the polygon it belongs to (a
    /// pour's copper follows its polygon). A keep-out is matched as if it saved no net, as the pair test reads it (`netlessKeepouts`
    /// of old: a keep-out saved on GND must not match `InNet('GND')`). Unknown is not a match.
    public func admission(_ land: PcbCopper.Land) -> [UInt8] { admission(land, row: nil) }

    /// `admission(_:)` for a land whose row is not (or not yet) the one the evaluator indexed: the live check's changed and
    /// added copper (DF-802), decided on `row` through `PcbQueryEvaluator.object(_:as:netless:)`.
    public func admission(_ land: PcbCopper.Land, row: LibraryPrimitive?) -> [UInt8] {
        // Texts keep their saved net for the scopes (keep-out texts are not observed).
        let netless = land.bars != nil && land.ref.kind != .texts
        let object = row.map { evaluator.object($0, as: land.ref, netless: netless) } ?? evaluator.object(land.ref, netless: netless)
        func matched(_ s: PcbQueryEvaluator.Scope) -> Bool {
            s.matches(object) == true || land.polygon != .max && s.matches(polygon: land.polygon)
        }
        let hits = scopes.map(matched)
        return clearance.map { (hits[$0.scope1] ? 1 : 0) | (hits[$0.scope2] ? 2 : 0) } + shorts.map { (hits[$0.scope1] ? 1 : 0) | (hits[$0.scope2] ? 2 : 0) }
    }

    /// The admission bits per land: the Clearance rules', then the Short-Circuit rules'.
    var stride: Int { clearance.count + shorts.count }

    /// The Short-Circuit rule that governs a touching pair (the first whose scopes match it in either order), nil for none.
    func short(_ sa: ArraySlice<UInt8>, _ sb: ArraySlice<UInt8>) -> Short? {
        let (i, j) = (sa.startIndex + clearance.count, sb.startIndex + clearance.count)
        return shorts.indices.first { w in sa[i + w] & 1 != 0 && sb[j + w] & 2 != 0 || sb[j + w] & 1 != 0 && sa[i + w] & 2 != 0 }.map { shorts[$0] }
    }

    /// The rule that governs lands `a` and `b` (the first whose scopes match them in either order and whose Connective Checking
    /// admits their nets) and the gap it asks for: their matrix cell, else its clearance.
    public func required(_ a: PcbCopper.Land, _ b: PcbCopper.Land) -> Required { required(a, admission(a)[...], b, admission(b)[...]) }

    /// `required(a, b)` with the lands' `admission` already known.
    func required(_ a: PcbCopper.Land, _ sa: ArraySlice<UInt8>, _ b: PcbCopper.Land, _ sb: ArraySlice<UInt8>) -> Required {
        let (i, j) = (sa.startIndex, sb.startIndex)
        guard let w = clearance.indices.first(where: { w in
            (sa[i + w] & 1 != 0 && sb[j + w] & 2 != 0 || sb[j + w] & 1 != 0 && sa[i + w] & 2 != 0) && clearance[w].netScope.admits(a.net, b.net)
        }) else { return .ungoverned }
        let rule = clearance[w]
        // Ignore Pad to Pad Clearances within a footprint: the rule governs the pair and exempts it.
        if rule.ignorePads, a.ref.kind == .pads, b.ref.kind == .pads, a.component != .max, a.component == b.component { return .ignoredPads(rule: rule.rule) }
        // A barrel reads the `Hole` cells (`cells` holds both orders); no cell: the scalar gap.
        guard let cell = a.barrel || b.barrel ? rule.cells[a.word + "-" + b.word] : rule.table[a.kind.rawValue * PcbCopper.Kind.allCases.count + b.kind.rawValue] else { return .gap(rule: rule.rule, ticks: rule.gap) }
        if cell == 0 { return .zeroCell(rule: rule.rule) }
        return cell < 0 ? .invalidCell(rule: rule.rule) : .gap(rule: rule.rule, ticks: cell)
    }

    // MARK: - Width

    /// The Width rule that governs a free track (no component, no polygon, not a keep-out) of `net` on signal `layer`, with its
    /// limits there; nil when none does. `exact` is false when a higher-priority scope was unknown for it (a scope reading a row:
    /// TrackWidth, Name, …), so the answer may be another rule. A differential-pair routing rule's claim (B324) is not applied.
    public func width(net: NetID?, layer: PcbLayer) -> (rule: Int, low: Double, high: Double, exact: Bool)? {
        guard PcbRuleCheck.signal(layer) else { return nil }
        return width(layer: layer) { $0.matches(kind: .tracks, layer: layer, net: net, component: nil, polygon: nil, itself: true) }
    }

    /// The preferred width (`Width.preferred(on:)`) of the rule `width(net:layer:)` names; nil when no rule governs or it saves none.
    public func preferredWidth(net: NetID?, layer: PcbLayer) -> Double? {
        guard let governing = width(net: net, layer: layer) else { return nil }
        return widths.first { $0.rule == governing.rule }?.preferred(on: layer)
    }

    /// `width(net:layer:)` for a would-be track or arc row (DF-802): the scopes read the row, so a `TrackWidth`-style scope
    /// decides it and `exact` stays true. `ref`: the slot a changed row keeps. Nil for other rows and off the signal layers.
    public func width(_ row: LibraryPrimitive, as ref: PrimitiveRef? = nil) -> (rule: Int, low: Double, high: Double, exact: Bool)? {
        let layer: PcbLayer
        switch row {
        case let .track(r): layer = r.header.layer
        case let .arc(r): layer = r.header.layer
        default: return nil
        }
        guard PcbRuleCheck.signal(layer) else { return nil }
        let object = evaluator.object(row, as: ref)
        return width(layer: layer) { $0.matches(object, itself: true) }
    }

    private func width(layer: PcbLayer, _ matches: (PcbQueryEvaluator.Scope) -> Bool?) -> (rule: Int, low: Double, high: Double, exact: Bool)? {
        var exact = true
        for w in widths {
            switch matches(w.scope) {
            case true?:
                let (low, high) = w.limits(on: layer)
                return (w.rule, low, high, exact)
            case nil: exact = false
            case false?: continue
            }
        }
        return nil
    }
}
