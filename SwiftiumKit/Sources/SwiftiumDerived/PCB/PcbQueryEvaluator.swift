// Rule-scope query evaluation: what a SCOPE1/SCOPE2 expression matches on one board version, for the rule
// editor's match counts and highlights. Pure and synchronous over an immutable board; unknown is never a match or a miss.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

/// What a rule scope matches on one board version.
public struct PcbQueryMatch: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case exact
        /// Some candidates evaluated to unknown; the keywords (or operators) that gave unknown, sorted.
        case partial(unsupported: [String])
        /// The text does not parse or is not a Boolean condition: no counts.
        case invalid(message: String)
    }

    public var status: Status
    /// What to highlight: matched primitives, components and polygons plus the children of matched nets, components and
    /// polygons (group expansion), deduplicated; a Region/ShapeBasedRegion pair is the one record the scene draws.
    public var objects: Set<ObjectRef> = []
    /// The primitives the expression itself matched, without group expansion (the rule-eligible set).
    public var matchedPrimitives: Set<ObjectRef> = []
    /// Primitives the expression itself matched, before group expansion (a region pair once).
    public var primitiveCount = 0
    /// Nets the expression matched as net objects.
    public var netNames: Set<String> = []
    public var componentCount = 0
    /// Candidates (primitives, components, polygons and nets) whose result is unknown.
    public var unknownCount = 0

    public init(status: Status) { self.status = status }
}

/// Evaluates rule-scope queries on one board. Candidates are the board's primitives, components, polygons and nets, each
/// tested on its own with three-valued logic (`Not unknown` stays unknown). The candidate and group index is built once,
/// by `init`; keep the value to evaluate many scopes of the same version.
public struct PcbQueryEvaluator: Sendable {
    public let board: Board
    fileprivate let candidates: [Candidate]
    /// Candidate indices of the children of each net, component and polygon slot (group expansion).
    fileprivate let netChildren: [[Int]], componentChildren: [[Int]], polygonChildren: [[Int]]
    fileprivate let padCounts: [Int]
    fileprivate let netSlots: [String: [UInt32]]
    /// The copper stack, top to bottom (`ExistsOnLayer`).
    fileprivate let copper: [PcbLayer]

    public init(_ board: Board) {
        self.board = board
        copper = board.copperLayers
        var candidates: [Candidate] = []
        func header(_ table: any PrimitiveTable, _ kind: PrimitiveKind, _ s: Int) -> Candidate {
            let h = table.header
            return Candidate(kind: .primitive(kind), slot: UInt32(s), layer: h.layer[s], net: Self.live(h.net[s], board.nets),
                             component: Self.live(h.component[s], board.components), polygon: Self.live(h.polygon[s], board.polygons))
        }
        let (regions, shapes) = (board.regions, board.shapeBasedRegions)
        for (kind, table) in zip(PrimitiveKind.allCases, board.primitiveTables.map(\.table)) {
            for s in 0..<table.slotCount where table.isLive(s) {
                // Region and ShapeBasedRegion rows of one slot are one region: keep the record the scene draws (`candidate` too).
                if kind == .regions, regions.header.polygon[s] == .max, shapes.isLive(s) { continue }
                if kind == .shapeBasedRegions, regions.isLive(s), regions.header.polygon[s] != .max { continue }
                candidates.append(header(table, kind, s))
            }
        }
        let c = board.components.columns, p = board.polygons.columns
        for s in 0..<board.components.slotCount where board.components.isLive(s) {
            candidates.append(Candidate(kind: .component, slot: UInt32(s), layer: c.layer[s], net: .max, component: UInt32(s), polygon: .max))
        }
        for s in 0..<board.polygons.slotCount where board.polygons.isLive(s) {
            candidates.append(Candidate(kind: .polygon, slot: UInt32(s), layer: p.layer[s], net: Self.live(p.net[s], board.nets), component: .max, polygon: UInt32(s)))
        }
        var netSlots: [String: [UInt32]] = [:]
        for s in 0..<board.nets.slotCount where board.nets.isLive(s) {
            candidates.append(Candidate(kind: .net, slot: UInt32(s), layer: nil, net: UInt32(s), component: .max, polygon: .max))
            netSlots[board.nets.columns.name[s].lowercased(), default: []].append(UInt32(s))
        }
        var netChildren = [[Int]](repeating: [], count: board.nets.slotCount)
        var componentChildren = [[Int]](repeating: [], count: board.components.slotCount)
        var polygonChildren = [[Int]](repeating: [], count: board.polygons.slotCount)
        var padCounts = [Int](repeating: 0, count: board.components.slotCount)
        for (i, candidate) in candidates.enumerated() {
            guard case .primitive(let kind) = candidate.kind else {
                if candidate.kind == .polygon, candidate.net < netChildren.count { netChildren[Int(candidate.net)].append(i) }
                continue
            }
            if candidate.net < netChildren.count { netChildren[Int(candidate.net)].append(i) }
            if candidate.component < componentChildren.count {
                componentChildren[Int(candidate.component)].append(i)
                if kind == .pads { padCounts[Int(candidate.component)] += 1 }
            }
            if candidate.polygon < polygonChildren.count { polygonChildren[Int(candidate.polygon)].append(i) }
        }
        self.candidates = candidates; self.netChildren = netChildren; self.componentChildren = componentChildren
        self.polygonChildren = polygonChildren; self.padCounts = padCounts; self.netSlots = netSlots
    }

    /// The scope's matches on this board.
    public func match(_ text: String) -> PcbQueryMatch {
        let expression: Compiled, compiler: Compiler
        do throws(Compiler.Failure) { (expression, compiler, _) = try compile(text) } catch { return PcbQueryMatch(status: .invalid(message: error.message)) }
        var match = PcbQueryMatch(status: .exact), unknown: UInt64 = 0
        func expand(_ children: [Int]) { for i in children { if let ref = ref(candidates[i]) { match.objects.insert(ref) } } }
        for candidate in candidates {
            switch expression.eval(candidate) {
            case .bool(true):
                switch candidate.kind {
                case .primitive: match.primitiveCount += 1; match.objects.insert(ref(candidate)!); match.matchedPrimitives.insert(ref(candidate)!)
                case .component: match.componentCount += 1; match.objects.insert(ref(candidate)!); expand(componentChildren[Int(candidate.slot)])
                case .polygon: match.objects.insert(ref(candidate)!); expand(polygonChildren[Int(candidate.slot)])
                case .net: match.netNames.insert(board.nets.columns.name[Int(candidate.slot)]); expand(netChildren[Int(candidate.slot)])
                }
            case .unknown(let mask): match.unknownCount += 1; unknown |= mask
            default: break
            }
        }
        if match.unknownCount > 0 { match.status = .partial(unsupported: compiler.names(unknown)) }
        return match
    }

    /// The scope parsed and compiled to one Boolean closure, the compiler (its leaf names) and the parsed tree.
    fileprivate func compile(_ text: String) throws(Compiler.Failure) -> (Compiled, Compiler, PcbQuery.Node) {
        let query = PcbQuery.parse(text)
        guard let root = query.root else { throw .init(message: query.diagnostics.first?.message ?? "Syntax error") }
        func build(_ root: PcbQuery.Node) throws(Compiler.Failure) -> (Compiled, Compiler, PcbQuery.Node) {
            var compiler = Compiler(evaluator: self)
            let expression = try compiler.compile(root)
            guard expression.type == .bool || expression.type == .any else { throw .init(message: "The scope is not a Boolean condition") }
            return (expression, compiler, root)
        }
        do throws(Compiler.Failure) { return try build(root) } catch {
            // Only a scope that fails as reads it gets the Query Builder reading, so no valid scope changes meaning.
            guard let builder = Self.comparisonLast(root), let compiled = try? build(builder) else { throw error }
            return compiled
        }
    }

    /// Altium 26.1.1's Query Builder saves a comparison after its conditions unparenthesized
    /// (`IsTrack And InNet('AMQ_A') And Width > AsMils('5mil')`, DRC clean, the query kept as valid), which the listed Pascal
    /// precedence reads `(IsTrack And InNet('AMQ_A') And Width) > …`, not a Boolean. Altium's own builder text is taken as
    /// meant: the comparison (or Between) applies to the chain's last operand, `IsTrack And InNet('AMQ_A') And (Width > …)`
    /// (Guess: the saved board has no AMQ_A track, so Altium's 0 does not tell the readings apart). nil for any other root.
    /// ponytail: the root only (the builder's shape); a comparison inside parentheses or first in a chain stays as parsed.
    private static func comparisonLast(_ root: PcbQuery.Node) -> PcbQuery.Node? {
        let lhs: PcbQuery.Node, applied: (PcbQuery.Node) -> PcbQuery.Node.Kind
        switch root.kind {
        case .comparison(let op, let l, let r): (lhs, applied) = (l, { .comparison(op: op, lhs: $0, rhs: r) })
        case .between(let v, let low, let high): (lhs, applied) = (v, { .between(value: $0, low: low, high: high) })
        default: return nil
        }
        guard case .binary(let op, let first, let last) = lhs.kind, [.and, .or, .xor].contains(op) else { return nil }
        var term = last, chain = lhs
        term.kind = applied(last); term.range = last.range.lowerBound..<root.range.upperBound
        chain.kind = .binary(op: op, lhs: first, rhs: term); chain.range = root.range
        return chain
    }

    /// A reference to a live row, else none (the board-outline polygon index, a dangling slot).
    fileprivate static func live<S>(_ slot: UInt32, _ table: Table<S>) -> UInt32 { slot != PolygonID.boardOutlineSlot && table.isLive(Int(slot)) ? slot : .max }

    /// A live primitive's candidate; nil for a dead slot and for the Region/ShapeBasedRegion twin of one slot that the scene does
    /// not draw (one region is one candidate).
    fileprivate static func candidate(_ board: Board, _ ref: PrimitiveRef) -> Candidate? {
        let t = board.table(ref.kind), s = Int(ref.slot), (regions, shapes) = (board.regions, board.shapeBasedRegions)
        guard t.isLive(s) else { return nil }
        if ref.kind == .regions, regions.header.polygon[s] == .max, shapes.isLive(s) { return nil }
        if ref.kind == .shapeBasedRegions, regions.isLive(s), regions.header.polygon[s] != .max { return nil }
        let h = t.header
        return Candidate(kind: .primitive(ref.kind), slot: ref.slot, layer: h.layer[s], net: live(h.net[s], board.nets),
                         component: live(h.component[s], board.components), polygon: live(h.polygon[s], board.polygons))
    }

    fileprivate func ref(_ c: Candidate) -> ObjectRef? {
        switch c.kind {
        case .primitive(let kind): .primitive(board.document, PrimitiveRef(kind, c.slot))
        case .component: ComponentID(board.document, c.slot).map(ObjectRef.component)
        case .polygon: PolygonID(board.document, c.slot).map(ObjectRef.polygon)
        case .net: nil
        }
    }
}

// MARK: - Candidates and values

/// One candidate object; reference slots are `UInt32.max` for none (a net candidate's `net` is itself).
private struct Candidate {
    enum Kind: Equatable { case primitive(PrimitiveKind), component, polygon, net }
    var kind: Kind
    var slot: UInt32
    var layer: PcbLayer?
    var net, component, polygon: UInt32
    /// A would-be row (DF-802: the live check's new copper, a drag preview): the row-reading leaves (Width, HoleSize, Name,
    /// IsSMTPin, ...) read it instead of the board's columns at `slot`.
    var row: LibraryPrimitive? = nil
    var pad: Pad? { if case let .pad(p) = row { p } else { nil } }
    var text: PcbText? { if case let .text(t) = row { t } else { nil } }
}

/// A value per candidate; `unknown` carries the bits of the leaves that produced it (`Compiler.names`).
private enum Value { case bool(Bool), number(Double), text(String), unknown(UInt64) }

private enum ValueType { case bool, number, text, any }

private struct Compiled {
    var eval: (Candidate) -> Value
    var type: ValueType
    /// A length keyword: its exact value in board units (1/10000 mil), nil when the candidate has
    /// none. Two such operands compare in board units without a display unit.
    var units: ((Candidate) -> Int64?)?
}

// MARK: - Compiler

/// Turns a parsed query into one closure over candidates, resolving names (nets, classes, pairs, components, layers,
/// polygons) once. Unsupported keywords become unknown leaves typed by their catalogue return type.
private struct Compiler {
    struct Failure: Error { var message: String }
    let evaluator: PcbQueryEvaluator
    var board: Board { evaluator.board }
    private var leaves: [String] = []

    init(evaluator: PcbQueryEvaluator) { self.evaluator = evaluator }

    /// The leaf names whose bits are set; bit 63 stands for every leaf from the 64th on.
    func names(_ mask: UInt64) -> [String] {
        var names: Set<String> = []
        for i in leaves.indices where mask & (1 << UInt64(min(i, 63))) != 0 { names.insert(leaves[i]) }
        return names.sorted()
    }

    private mutating func bit(_ name: String) -> UInt64 {
        leaves.append(name)
        return 1 << UInt64(min(leaves.count - 1, 63))
    }

    private mutating func unknown(_ name: String, _ type: ValueType) -> Compiled {
        let bit = bit(name)
        return Compiled(eval: { _ in .unknown(bit) }, type: type)
    }

    /// A Boolean keyword: nil from `test` is unknown, named `name`.
    private mutating func predicate(_ name: String, _ test: @escaping (Candidate) -> Bool?) -> Compiled {
        let bit = bit(name)
        return Compiled(eval: { test($0).map(Value.bool) ?? .unknown(bit) }, type: .bool)
    }

    mutating func compile(_ node: PcbQuery.Node) throws(Failure) -> Compiled {
        switch node.kind {
        case .number(let value):
            // A literal 0 is unit-independent, so it compares exactly with a length column (`HoleSize > 0`); other bare numbers stay unitless.
            return Compiled(eval: { _ in .number(value) }, type: .number, units: value == 0 ? { _ in 0 } : nil)
        case .string(let value): return Compiled(eval: { _ in .text(value) }, type: .text)
        case .boolean(let value): return Compiled(eval: { _ in .bool(value) }, type: .bool)
        case .group(let inner): return try compile(inner)
        case .identifier(let name): return try keyword(name, arguments: nil)
        case .call(let name, let arguments): return try keyword(name, arguments: arguments)
        case .unary(let op, let operand):
            let inner = try compile(operand)
            if op == .not {
                try boolean(inner, "Not")
                let eval = inner.eval
                return Compiled(eval: { let v = eval($0); if case .bool(let b) = v { return .bool(!b) }; return v }, type: .bool)
            }
            guard inner.type != .bool && inner.type != .text else { throw Failure(message: "\(op.rawValue) needs a number") }
            let eval = inner.eval, sign: Double = op == .minus ? -1 : 1
            return Compiled(eval: { let v = eval($0); if case .number(let n) = v { return .number(sign * n) }; return v }, type: .number)
        case .binary: return try chain(node)
        case .comparison(let op, let lhs, let rhs):
            let a = try compile(lhs), b = try compile(rhs), bit = bit(op == .like ? "Like" : op.rawValue)
            try Self.comparable(op, a.type, b.type)
            let (x, y) = (a.eval, b.eval)
            if let la = a.units, let lb = b.units {
                return Compiled(eval: { c in
                    guard let p = la(c), let q = lb(c) else { return Self.compare(op, x(c), y(c), bit) }
                    return Self.compare(op, .number(Double(p)), .number(Double(q)), bit)
                }, type: .bool)
            }
            // A length keyword against a plain number (also AsMils(n)/AsMM(n) of a constant): the number is in the board's display
            // unit (Likely, Altium 26.1.1 2026-11-17 on the metric Fastino: `Width <= AsMM(0.2)` 34 = Width <= 0.2 mm,
            // `Width > 7.2835` 0, `HoleDiameter <= 17.7165` 71; imperial boards read mil: Guess). No display unit: unknown.
            if let tick = board.displayMetric.map({ $0 ? 1e8 / 254 : 1e4 }) {
                // ponytail: compared in exact fractional ticks; Altium's rounding of `=` against a converted constant is unverified.
                if let la = a.units, b.units == nil, let n = Self.constant(rhs) {
                    return Compiled(eval: { c in la(c).map { Self.compare(op, .number(Double($0)), .number(n * tick), bit) } ?? Self.compare(op, x(c), y(c), bit) }, type: .bool)
                }
                if let lb = b.units, a.units == nil, let n = Self.constant(lhs) {
                    return Compiled(eval: { c in lb(c).map { Self.compare(op, .number(n * tick), .number(Double($0)), bit) } ?? Self.compare(op, x(c), y(c), bit) }, type: .bool)
                }
            }
            return Compiled(eval: { Self.compare(op, x($0), y($0), bit) }, type: .bool)
        case .between(let value, let low, let high):
            let operands = [try compile(value), try compile(low), try compile(high)], bit = bit("Between")
            guard operands.allSatisfy({ $0.type == .number || $0.type == .any }) else { throw Failure(message: "Between needs numbers") }
            var (v, l, h) = (operands[0].eval, operands[1].eval, operands[2].eval)
            if let lv = operands[0].units, let ll = operands[1].units, let lh = operands[2].units {
                // Exact lengths: a candidate with all three board-unit values compares them; the rest stay unknown.
                let (v0, l0, h0) = (v, l, h)
                (v, l, h) = ({ c in lv(c).map { .number(Double($0)) } ?? v0(c) }, { c in ll(c).map { .number(Double($0)) } ?? l0(c) },
                             { c in lh(c).map { .number(Double($0)) } ?? h0(c) })
            }
            return Compiled(eval: {
                switch (v($0), l($0), h($0)) {
                case (.number(let v), .number(let l), .number(let h)): .bool(l <= v && v <= h)
                case let (a, b, c): .unknown(Self.mask(a) | Self.mask(b) | Self.mask(c) | bit)
                }
            }, type: .bool)
        }
    }

    /// A binary chain as the parser nests it, `((a op b) op c) op …`: its left spine is walked in a loop, and each run of one logic
    /// operator (And with `&&`, Or with `||`, Xor) becomes one closure over its operands, so neither compiling nor evaluating
    /// recurses per link (DF-800: a compile level takes about 10 KB in Debug, a task stack 512 KB). Leaves compile, and
    /// operands are type-checked, in the order of the pairwise fold, so leaf bits, errors and results do not change.
    private mutating func chain(_ root: PcbQuery.Node) throws(Failure) -> Compiled {
        var links: [(PcbQuery.Operator, PcbQuery.Node)] = [], node = root
        while case .binary(let op, let lhs, let rhs) = node.kind { links.append((op, rhs)); node = lhs }
        var a = try compile(node)
        /// The logic run folded so far (its result is `a`, a Boolean, once closed).
        var run: (op: PcbQuery.Operator, operands: [(Candidate) -> Value])?
        func close() { if let r = run { a = Compiled(eval: Self.logic(r.op, r.operands), type: .bool); run = nil } }
        for (op, rhs) in links.reversed() {
            let b = try compile(rhs)
            let family: PcbQuery.Operator? = switch op { case .and, .andAlso: .and; case .or, .orElse: .or; case .xor: .xor; default: nil }
            guard let family else {
                close()
                // `+` may also join texts (Likely Pascal concatenation); every other operator takes numbers.
                let text = op == .plus && a.type != .number && b.type != .number && (a.type == .text || b.type == .text)
                guard text || [a.type, b.type].allSatisfy({ $0 == .number || $0 == .any }) else { throw Failure(message: "\(op.rawValue) needs numbers") }
                // ponytail: arithmetic is unknown; no corpus scope uses it. Add numeric folding when one does.
                a = unknown(op.rawValue, text ? .text : .number)
                continue
            }
            if run == nil { try boolean(a, op.rawValue) }
            try boolean(b, op.rawValue)
            if run?.op == family { run!.operands.append(b.eval) } else { close(); run = (family, [a.eval, b.eval]) }
        }
        close()
        return a
    }

    private func boolean(_ operand: Compiled, _ op: String) throws(Failure) {
        guard operand.type == .bool || operand.type == .any else { throw Failure(message: "\(op) needs Boolean conditions") }
    }

    /// operand types: `=`/`<>` like types (a Boolean also with `'True'`/`'False'` text), ordering numbers or
    /// texts, Like texts. An operand of unknown type is accepted.
    private static func comparable(_ op: PcbQuery.Operator, _ a: ValueType, _ b: ValueType) throws(Failure) {
        if a == .any || b == .any { return }
        let fits = switch op {
        case .equal, .notEqual: a == b || Set([a, b]) == [.bool, .text]
        case .like: a == .text && b == .text
        default: a == b && a != .bool
        }
        guard fits else { throw Failure(message: "\(op == .like ? "Like" : op.rawValue) cannot compare \(a) with \(b)") }
    }

    /// A plain-number operand: a literal, signed or grouped, or AsMils/AsMM of one (a constant stays a plain number); nil otherwise.
    private static func constant(_ node: PcbQuery.Node) -> Double? {
        switch node.kind {
        case .number(let n): n
        case .group(let inner): constant(inner)
        case .unary(.minus, let inner): constant(inner).map { -$0 }
        case .unary(.plus, let inner): constant(inner)
        case .call(let name, let args) where ["asmm", "asmils"].contains(name.lowercased()) && args.count == 1: constant(args[0])
        default: nil
        }
    }

    /// A quoted length's board units (1/10000 mil): a number with an optional `mil`/`mm` suffix, unsuffixed in mm when `mm`
    /// (AsMM) and mil otherwise; nil for any other text.
    /// ponytail: rounded to whole board units as Altium's coordinates are; other units (`in`, `um`) stay invalid until one is seen.
    private static func lengthLiteral(_ text: String, mm: Bool) -> Int64? {
        var number = text.trimmingCharacters(in: .whitespaces).lowercased(), metric = mm
        for (suffix, isMM) in [("mil", false), ("mm", true)] where number.hasSuffix(suffix) {
            number = String(number.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces); metric = isMM
        }
        guard number.allSatisfy({ "0123456789+-.e".contains($0) }), let n = Double(number) else { return nil }
        let ticks = (n * (metric ? 1e8 / 254 : 1e4)).rounded()
        return ticks.isFinite && ticks.magnitude < 1e18 ? Int64(ticks) : nil
    }

    private static func mask(_ value: Value) -> UInt64 { if case .unknown(let m) = value { m } else { 0 } }

    /// Kleene logic over a run of `.and`, `.or` or `.xor`, left to right: And stops at the first false and Or at the first true
    /// (an operand is read only when the ones before it do not decide); otherwise unknown carries every operand's mask. Xor
    /// reads every operand.
    private static func logic(_ op: PcbQuery.Operator, _ operands: [(Candidate) -> Value]) -> (Candidate) -> Value {
        let decisive: Bool? = switch op { case .and: false; case .or: true; default: nil }
        return { c in
            var bits: UInt64 = 0, known = true, parity = false
            for operand in operands {
                let v = operand(c)
                guard case .bool(let b) = v else { known = false; bits |= mask(v); continue }
                if b == decisive { return v }
                parity = parity != b
            }
            return known ? .bool(decisive.map { !$0 } ?? parity) : .unknown(bits)
        }
    }

    /// Numbers compare numerically; texts by `=`, `<>` and Like, ignoring case (Likely collation); Booleans
    /// with Booleans or `'True'`/`'False'`. Anything else is unknown.
    private static func compare(_ op: PcbQuery.Operator, _ a: Value, _ b: Value, _ bit: UInt64) -> Value {
        func ordered(_ r: ComparisonResult) -> Value {
            switch op {
            case .equal: .bool(r == .orderedSame)
            case .notEqual: .bool(r != .orderedSame)
            case .less: .bool(r == .orderedAscending)
            case .greater: .bool(r == .orderedDescending)
            case .lessOrEqual: .bool(r != .orderedDescending)
            case .greaterOrEqual: .bool(r != .orderedAscending)
            default: .unknown(bit)
            }
        }
        switch (a, b) {
        case (.number(let x), .number(let y)): return ordered(x < y ? .orderedAscending : x > y ? .orderedDescending : .orderedSame)
        case (.text(let x), .text(let y)):
            if op == .like { return .bool(PcbQueryEvaluator.matches(y, x, wildcards: true)) }
            return op == .equal || op == .notEqual ? ordered(x.lowercased() == y.lowercased() ? .orderedSame : .orderedAscending) : .unknown(bit)
        case (.bool(let x), .bool(let y)) where op == .equal || op == .notEqual: return .bool((x == y) == (op == .equal))
        case (.bool(let x), .text(let y)) where ["true", "false"].contains(y.lowercased()) && (op == .equal || op == .notEqual):
            return .bool((x == (y.lowercased() == "true")) == (op == .equal))
        case (.unknown, _), (_, .unknown): return .unknown(mask(a) | mask(b))
        default: return .unknown(bit)
        }
    }

    // MARK: Keywords

    private mutating func keyword(_ spelling: String, arguments: [PcbQuery.Node]?) throws(Failure) -> Compiled {
        guard let keyword = PcbQuery.keyword(named: spelling) else { return unknown(spelling, .any) }
        let name = keyword.name, e = evaluator
        /// The quoted names a membership keyword takes: at least one, exactly one unless variadic.
        func names() throws(Failure) -> [String] {
            let values = (arguments ?? []).compactMap { if case .string(let v) = $0.kind { v } else { nil } }
            guard let arguments, !arguments.isEmpty, values.count == arguments.count, keyword.variadic || values.count == 1 else {
                throw Failure(message: "\(name) takes \(keyword.variadic ? "quoted names" : "one quoted name")")
            }
            return values
        }
        func bare() throws(Failure) { if let arguments, !arguments.isEmpty { throw Failure(message: "\(name) takes no arguments") } }
        /// names of nets, classes, pairs, components and footprints may hold `*`/`?`.
        func named(_ wanted: [String], _ name: String) -> Bool { wanted.contains { PcbQueryEvaluator.matches($0, name, wildcards: true) } }
        let classes = board.classes
        // missing or partly decoded membership is unknown, never a class proven empty. Altium saves a
        // built-in super class of each class kind, so a kind without rows lacks its storage; pairs are known when either
        // pairs or pair classes were saved.
        let classesDecoded = !classes.classesIncomplete
        let pairsKnown = !classes.pairsIncomplete && !(classes.differentialPairs.isEmpty && classes.differentialPairClasses.isEmpty)
        /// Proven members match; a candidate in no net or component cannot; the rest are unknown unless `complete`.
        func member(_ proven: Set<UInt32>, complete: Bool, _ slot: KeyPath<Candidate, UInt32>) -> Compiled {
            predicate(name) { c in proven.contains(c[keyPath: slot]) ? true : c[keyPath: slot] == .max || complete ? false : nil }
        }
        /// The pairs a pair class names, with whether that membership is complete.
        func pairs(inClass wanted: String) -> ([PcbClasses.Pair], Bool) {
            let rows = classes.differentialPairClasses.filter { named([wanted], $0.name) }
            let complete = pairsKnown && classesDecoded && !classes.differentialPairClasses.isEmpty
            if rows.contains(where: { $0.builtIn && $0.members.isEmpty }) { return (classes.differentialPairs, complete) }
            let members = Set(rows.flatMap(\.members).map { $0.lowercased() })
            return (classes.differentialPairs.filter { members.contains($0.name.lowercased()) }, complete)
        }
        switch name.lowercased() {
        case "all": try bare(); return Compiled(eval: { _ in .bool(true) }, type: .bool)
        case "innet":
            let wanted = try names()
            return member(e.nets { named(wanted, $0) }, complete: true, \.net)
        case "inanynet": try bare(); return predicate(name) { $0.net != .max }
        case "innetclass":
            let wanted = try names()
            let rows = classes.netClasses.filter { named(wanted, $0.name) }, complete = classesDecoded && !classes.netClasses.isEmpty
            // A built-in super class (All Nets) saves no members and holds every net (Likely).
            if rows.contains(where: { $0.builtIn && $0.members.isEmpty }) { return predicate(name) { $0.net != .max } }
            return member(e.nets(named: rows.flatMap(\.members)), complete: complete, \.net)
        case "indifferentialpair":
            let wanted = try names(), chosen = classes.differentialPairs.filter { named(wanted, $0.name) }
            return member(e.nets(named: chosen.flatMap { [$0.positiveNet, $0.negativeNet] }), complete: pairsKnown, \.net)
        case "indifferentialpairclass":
            let (chosen, complete) = pairs(inClass: try names()[0])
            return member(e.nets(named: chosen.flatMap { [$0.positiveNet, $0.negativeNet] }), complete: complete, \.net)
        case "inanydifferentialpair":
            try bare()
            return member(e.nets(named: classes.differentialPairs.flatMap { [$0.positiveNet, $0.negativeNet] }), complete: pairsKnown, \.net)
        case "incomponent":
            let wanted = try names()
            return member(e.components { d, _ in named(wanted, d) }, complete: true, \.component)
        case "hasfootprint":
            let wanted = try names()
            return member(e.components { _, pattern in named(wanted, pattern) }, complete: true, \.component)
        case "incomponentclass":
            let wanted = try names()
            let rows = classes.componentClasses.filter { named(wanted, $0.name) }, complete = classesDecoded && !classes.componentClasses.isEmpty
            if rows.contains(where: { $0.builtIn && $0.members.isEmpty }) { return predicate(name) { $0.component != .max } }
            let members = Set(rows.flatMap(\.members).map { $0.lowercased() })
            return member(e.components { d, _ in members.contains(d.lowercased()) }, complete: complete, \.component)
        case "inanycomponent": try bare(); return predicate(name) { $0.component != .max }
        case "comppincount":
            try bare()
            let bit = bit(name), counts = e.padCounts
            return Compiled(eval: { $0.component == .max ? .unknown(bit) : .number(Double(counts[Int($0.component)])) }, type: .number)
        case "inpolygon":
            try bare()
            let split = board.polygons.columns.isSplitPlane
            // "Signal polygons": split-plane membership is unresolved.
            return predicate(name) { $0.polygon == .max ? false : split[Int($0.polygon)] ? nil : true }
        case "innamedpolygon", "isnamedpolygon":
            let wanted = try names()[0].lowercased(), p = board.polygons
            let slots = Set((0..<p.slotCount).filter { p.isLive($0) && p.columns.name[$0].lowercased() == wanted }.map(UInt32.init))
            return name == "IsNamedPolygon" ? predicate(name) { $0.kind == .polygon && slots.contains($0.slot) } : predicate(name) { slots.contains($0.polygon) }
        case "withinroom":
            // The RoomDefinition rules named (wildcards; none: matches nothing); an unreadable outline leaves the objects outside
            // the readable rooms unknown.
            let wanted = try names()
            var rooms: [PcbQueryEvaluator.Room] = [], unreadable = false
            for rule in board.rules.rules where rule.kind.caseInsensitiveCompare("RoomDefinition") == .orderedSame && named(wanted, rule.name) {
                if case .success(let ring) = PcbRuleOracle.roomOutline(rule) { rooms.append(.init(ring)) } else { unreadable = true }
            }
            return predicate(name) { c in e.within(c, rooms) ? true : unreadable ? nil : false }
        case "name":
            try bare()
            let bit = bit(name)
            return Compiled(eval: { e.name(of: $0).map(Value.text) ?? .unknown(bit) }, type: .text)
        case "asmm", "asmils":
            // Likely: a length keyword with an exact column converts to the named unit exactly
            // (0 mismatches are the B324 pair exemption, not rounding); a constant is a plain number (AsMils(5) = 5),
            // never a length. Anything else stays unsupported (DF-186).
            guard arguments?.count == 1 else { break }
            let isMM = name.lowercased() == "asmm"
            var constant = arguments![0]
            if case .unary(let op, let operand) = constant.kind, op == .plus || op == .minus { constant = operand }
            if case .number = constant.kind { return Compiled(eval: try compile(arguments![0]).eval, type: .number) }  // a signed constant too
            // B292 (Likely, Altium 26.1.1 2026-11-17: `AsMils(Width) = 5.9055` 0, 15.748 and 11.811 exact): the
            // value is rounded half away from zero to 3 decimals of the unit (AsMM: Guess, same rule). mm: ticks * 254 / 1e8.
            let numerator: Int64 = isMM ? 254 : 1, step: Double = isMM ? 100_000 : 10
            // A quoted length (Altium 26.1.1 checks `Width > AsMils('5mil')`): `'5mil'`, `'0.127mm'` (any case, a
            // space allowed), a bare `'5'` in the function's unit (Likely). It is a length in board units, so it compares
            // exactly with a length keyword, and its value is the conversion, so it also compares with `AsMils(Width)`.
            if case .string(let text) = arguments![0].kind, let ticks = Self.lengthLiteral(text, mm: isMM) {
                let value = (Double(ticks &* numerator) / step).rounded() / 1000
                return Compiled(eval: { _ in .number(value) }, type: .number, units: { _ in ticks })
            }
            guard case .identifier(let k) = arguments![0].kind, let column = lengthColumn(k) else { break }
            let bit = bit(name)
            // ponytail: &* wraps above Int64.max / 254 ticks (far beyond any board); trap-free by design.
            return Compiled(eval: { c in column(c).map { .number((Double($0 &* numerator) / step).rounded() / 1000) } ?? .unknown(bit) }, type: .number)
        case "onlayer":
            let layer = e.layer(named: try names()[0])
            // A layer name that resolves to no single layer is unknown, not false.
            return predicate(name) { c in c.layer == nil ? false : layer.map { c.layer == $0 } }
        case "existsonlayer":
            // A via or a Multi-Layer pad on each copper layer it passes through, other objects on their own layer (`exists`).
            let layer = e.layer(named: try names()[0])
            return predicate(name) { c in c.layer == nil ? false : layer.flatMap { e.exists(c, on: $0) } }
        default: break
        }
        if let kinds = Self.objectKinds[name] {
            try bare()
            return predicate(name) { if case .primitive(let k) = $0.kind { kinds.contains(k) } else { false } }
        }
        if let test = Self.objectTests[name] {
            try bare()
            return predicate(name) { test(e, $0) }
        }
        if let set = Self.layerSets[name] {
            try bare()
            let copper = set.contains { $0.rawValue >> 16 <= 0x0101 }
            // A Multi-Layer object's copper layers are not decoded per candidate: unknown for copper sets.
            let multi = PcbQueryEvaluator.multiLayer, decided = !copper || set.contains(multi)
            return predicate(name) { c in c.layer.map { $0 == multi && !decided ? nil : set.contains($0) } ?? false }
        }
        try signature(keyword, arguments)
        let type: ValueType = switch keyword.returns {
        case "Boolean": .bool
        case "Length", "Number", "Number (converted Length)": .number
        case "Text", "enum", "enum / Text": .text
        default: .any
        }
        var leaf = unknown(name, type)
        if keyword.returns == "Length" { leaf.units = lengthColumn(name) }
        return leaf
    }

    /// The exact board-unit column of a Length keyword, nil for a keyword with none or a candidate it does not apply to.
    /// Unsupported: per-layer or Multi-Layer stacks (PadXSize_AllLayers, _MidLayerN, mask/paste, ViaSize_* layers), a via with
    /// per-layer diameters, coordinates (X1, Y1), tolerances, component, text, polygon and body lengths.
    private func lengthColumn(_ spelling: String) -> ((Candidate) -> Int64?)? {
        guard let name = PcbQuery.keyword(named: spelling)?.name.lowercased() else { return nil }
        let b = board
        /// The column at the candidate's slot, or the same value of its would-be row (DF-802).
        func column(_ kinds: [PrimitiveKind], _ value: @escaping (Int) -> Int64?, row: @escaping (LibraryPrimitive) -> Int64?) -> (Candidate) -> Int64? {
            { c in
                guard case .primitive(let k) = c.kind, kinds.contains(k) else { return nil }
                return c.row.map(row) ?? value(Int(c.slot))
            }
        }
        switch name {
        case "width", "w": return { c in
            if let row = c.row { if case let .track(t) = row { return t.width }; if case let .arc(a) = row { return a.width }; return nil }
            switch c.kind {
            case .primitive(.tracks): return b.tracks.columns.width[Int(c.slot)]
            case .primitive(.arcs): return b.arcs.columns.width[Int(c.slot)]
            default: return nil
            }
        }
        case "trackwidth": return column([.tracks], { b.tracks.columns.width[$0] }, row: { if case let .track(t) = $0 { t.width } else { nil } })
        case "arcradius": return column([.arcs], { b.arcs.columns.radius[$0] }, row: { if case let .arc(a) = $0 { a.radius } else { nil } })
        case "hole", "holediameter", "holesize": return { c in
            if let row = c.row { if case let .pad(p) = row { return p.holeSize }; if case let .via(v) = row { return v.holeSize }; return nil }
            switch c.kind {
            case .primitive(.pads): return b.pads.columns.holeSize[Int(c.slot)]
            case .primitive(.vias): return b.vias.columns.holeSize[Int(c.slot)]
            default: return nil
            }
        }
        case "viadiameter", "viasize": return column([.vias], { b.vias.columns.layerDiameters[$0] == nil ? b.vias.columns.diameter[$0] : nil },
                                                       row: { if case let .via(v) = $0 { v.layerDiameters == nil ? v.diameter : nil } else { nil } })
        case "padxsize_toplayer": return column([.pads], { b.pads.columns.top[$0].sizeX }, row: { if case let .pad(p) = $0 { p.top.sizeX } else { nil } })
        case "padysize_toplayer": return column([.pads], { b.pads.columns.top[$0].sizeY }, row: { if case let .pad(p) = $0 { p.top.sizeY } else { nil } })
        case "padxsize_bottomlayer": return column([.pads], { b.pads.columns.bottom[$0].sizeX }, row: { if case let .pad(p) = $0 { p.bottom.sizeX } else { nil } })
        case "padysize_bottomlayer": return column([.pads], { b.pads.columns.bottom[$0].sizeY }, row: { if case let .pad(p) = $0 { p.bottom.sizeY } else { nil } })
        default: return nil
        }
    }

    /// Catalogue rows whose spec signature cell is malformed (P1 generator warnings): arity unchecked.
    private static let unverifiedSignatures: Set<String> = ["IsNoBOMComponent", "NetLength", "TraceLength", "InFromTo"]

    /// A keyword not evaluated here still has its catalogue signature checked: argument count (one or more when
    /// variadic) and each argument's type; the arguments compile too, so their own errors surface.
    private mutating func signature(_ keyword: PcbQuery.Keyword, _ arguments: [PcbQuery.Node]?) throws(Failure) {
        let name = keyword.name, wanted = keyword.arguments
        guard !Self.unverifiedSignatures.contains(name) else { for node in arguments ?? [] { _ = try compile(node) }; return }
        let given = arguments ?? []
        if arguments == nil, !wanted.isEmpty { throw Failure(message: "\(name) needs arguments") }
        let countFits = keyword.variadic ? !given.isEmpty : given.count == wanted.count
        guard countFits else { throw Failure(message: "\(name) takes \(keyword.variadic ? "one or more" : String(wanted.count)) argument\(wanted.count == 1 && !keyword.variadic ? "" : "s")") }
        for (i, node) in given.enumerated() {
            let type = try compile(node).type, declared = wanted[min(i, wanted.count - 1)].type
            let allowed: Set<ValueType> = switch declared {
            case "String": [.text]
            case "Number", "Integer": [.number]
            case "Number / Numeric_String": [.number, .text]
            case "Boolean Query": [.bool]
            default: [.bool, .number, .text]
            }
            guard type == .any || allowed.contains(type) else { throw Failure(message: "\(name) argument \(i + 1) must be \(declared)") }
        }
    }

    /// Table-kind tests.
    private static let objectKinds: [String: Set<PrimitiveKind>] = [
        "IsTrack": [.tracks], "IsArc": [.arcs], "IsPad": [.pads], "IsVia": [.vias], "IsFill": [.fills],
        "IsRegion": [.regions, .shapeBasedRegions], "IsText": [.texts], "IsComponentBody": [.bodies],
    ]

    /// Tests that read a candidate's group or row; nil is unknown.
    private static let objectTests: [String: @Sendable (PcbQueryEvaluator, Candidate) -> Bool?] = [
        "IsComponent": { $1.kind == .component },
        "IsPolygon": { $1.kind == .polygon },
        "IsDesignator": { e, c in c.kind == .primitive(.texts) && (c.text?.isDesignator ?? e.board.texts.columns.isDesignator[Int(c.slot)]) },
        "IsComment": { e, c in c.kind == .primitive(.texts) && (c.text?.isComment ?? e.board.texts.columns.isComment[Int(c.slot)]) },
        "IsComponentArc": { $1.kind == .primitive(.arcs) && $1.component != .max },
        "IsComponentFill": { $1.kind == .primitive(.fills) && $1.component != .max },
        "IsComponentText": { $1.kind == .primitive(.texts) && $1.component != .max },
        "IsComponentTrack": { $1.kind == .primitive(.tracks) && $1.component != .max },
        "IsComponentVia": { $1.kind == .primitive(.vias) && $1.component != .max },
        // Likely: surface-mount means no hole (marks pin state Partial).
        "IsSMTPin": { e, c in c.kind == .primitive(.pads) && (c.pad?.holeSize ?? e.board.pads.columns.holeSize[Int(c.slot)]) == 0 },
        "IsThruPin": { e, c in c.kind == .primitive(.pads) && (c.pad?.holeSize ?? e.board.pads.columns.holeSize[Int(c.slot)]) > 0 },
    ]

    /// Stored-layer sets of the Layer Checks, by V7 id.
    private static let layerSets: [String: Set<PcbLayer>] = {
        let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)
        let signal = Set((0x0100_0001...0x0100_0020).map(PcbLayer.init)).union([bottom])
        let planes = Set((0x0101_0001...0x0101_0010).map(PcbLayer.init))
        let fixed = { (p: UInt32) in PcbLayer(0x0103_0000 + p) }
        return [
            "OnTopLayer": [top], "OnBottomLayer": [bottom], "OnOutside": [top, bottom],
            "OnMid": signal.subtracting([top, bottom]), "OnSignal": signal, "OnPlane": planes, "OnCopper": signal.union(planes),
            "OnMultiLayer": [PcbQueryEvaluator.multiLayer], "OnMechanical": Set((1...1024).map { PcbLayer(0x0102_0000 + UInt32($0)) }),
            "OnTopSilkscreen": [fixed(6)], "OnBottomSilkscreen": [fixed(7)], "OnSilkscreen": [fixed(6), fixed(7)],
            "OnTop": [top, fixed(6), fixed(8), fixed(10)], "OnBottom": [bottom, fixed(7), fixed(9), fixed(11)],
        ]
    }()
}

// MARK: - Name resolution

extension PcbQueryEvaluator {
    fileprivate static let multiLayer = PcbLayer(0x0103_000F)

    /// `*` any run, `?` one character, ignoring case (Likely collation); without wildcards plain equality.
    static func matches(_ pattern: String, _ name: String, wildcards: Bool) -> Bool {
        let p = Array(pattern.lowercased()), n = Array(name.lowercased())
        guard wildcards, p.contains(where: { $0 == "*" || $0 == "?" }) else { return p == n }
        var (i, j, star, mark) = (0, 0, -1, 0)
        while j < n.count {
            if i < p.count, p[i] == "?" || p[i] == n[j] { i += 1; j += 1 }
            else if i < p.count, p[i] == "*" { star = i; mark = j; i += 1 }
            else if star >= 0 { i = star + 1; mark += 1; j = mark }
            else { return false }
        }
        while i < p.count, p[i] == "*" { i += 1 }
        return i == p.count
    }

    fileprivate func nets(where test: (String) -> Bool) -> Set<UInt32> {
        let n = board.nets
        return Set((0..<n.slotCount).filter { n.isLive($0) && test(n.columns.name[$0]) }.map(UInt32.init))
    }

    fileprivate func nets(named names: [String]) -> Set<UInt32> { Set(names.flatMap { netSlots[$0.lowercased()] ?? [] }) }

    fileprivate func components(where test: (_ designator: String, _ pattern: String) -> Bool) -> Set<UInt32> {
        let c = board.components
        return Set((0..<c.slotCount).filter { c.isLive($0) && test(c.columns.designator[$0], c.columns.pattern[$0]) }.map(UInt32.init))
    }

    /// The layer a scope names: a board display name, else a conventional name (`Top Layer`, `MidLayer1`,
    /// `Multi-Layer`), ignoring case, spaces and hyphens (Likely). nil when no layer or several match.
    fileprivate func layer(named name: String) -> PcbLayer? { board.layer(named: name) }

    /// Whether candidate `c` exists on `layer` (`ExistsOnLayer`): on its own layer, a via on every copper layer of its span, a
    /// Multi-Layer pad on every copper layer (Likely: Altium's "including multilayer objects"; a removed or hole-only land still
    /// has its barrel or hole checked there). Nil for a would-be via known by neither slot nor row, or a span off the stack.
    fileprivate func exists(_ c: Candidate, on layer: PcbLayer) -> Bool? {
        guard c.layer != layer else { return true }
        guard case .primitive(let kind) = c.kind, kind == .vias || kind == .pads && c.layer == Self.multiLayer,
              let i = copper.firstIndex(of: layer) else { return false }
        guard kind == .vias else { return true }
        let v = board.vias.columns, s = Int(c.slot)
        let span: (PcbLayer, PcbLayer)? = if case let .via(r)? = c.row { (r.startLayer, r.endLayer) } else if s < board.vias.slotCount { (v.startLayer[s], v.endLayer[s]) } else { nil }
        guard let span, let a = copper.firstIndex(of: span.0), let b = copper.firstIndex(of: span.1) else { return nil }
        return min(a, b) <= i && i <= max(a, b)
    }

    /// Name: a component's designator, a pad's `U1-1` or `Free-1` (B820, Altium 26.1.1 2026-11-17:
    /// `IsPad And (Name = 'U200-1')` matches Pad(307), `Name = '1'` none; `Name Like 'U*'` = 0 stays unexplained),
    /// a polygon's name; nil otherwise.
    fileprivate func name(of c: Candidate) -> String? {
        switch c.kind {
        case .component: return board.components.columns.designator[Int(c.slot)]
        case .polygon: return board.polygons.columns.name[Int(c.slot)]
        case .primitive(.pads):
            let pad = c.pad?.designator ?? board.pads.columns.designator[Int(c.slot)]
            return (c.component == .max ? "Free" : board.components.columns.designator[Int(c.component)]) + "-" + pad
        default: return nil
        }
    }
}

// MARK: - Rooms

extension PcbQueryEvaluator {
    /// A room outline as `WithinRoom` tests it, in ticks.
    struct Room: Sendable {
        let xs: [Double], ys: [Double]
        let lo: SIMD2<Double>, hi: SIMD2<Double>

        init(_ ring: [P64]) {
            xs = ring.map { Double($0.x) }; ys = ring.map { Double($0.y) }
            lo = SIMD2(xs.min() ?? 0, ys.min() ?? 0); hi = SIMD2(xs.max() ?? 0, ys.max() ?? 0)
        }

        /// How far outside the outline a point still counts as on it, in ticks. Guess from TI PROC181E1: Altium
        /// takes Track(17609), whose end lies 0.086 mil left of room BGA, as within, and Track(139377), 1.01 mil right of it, as not.
        /// ponytail: one fixed 0.5 mil inside that bracket; narrow it when Altium's own tolerance is measured.
        static let tolerance = 5_000.0

        /// Whether the point lies inside the outline, on it or within `tolerance` of it (even-odd).
        func contains(_ x: Double, _ y: Double) -> Bool {
            var inside = false, j = xs.count - 1
            for i in xs.indices {
                let (xi, yi, xj, yj) = (xs[i], ys[i], xs[j], ys[j])
                j = i
                let (dx, dy) = (xj - xi, yj - yi), length = dx * dx + dy * dy
                let t = length > 0 ? min(1, max(0, ((x - xi) * dx + (y - yi) * dy) / length)) : 0
                let (ex, ey) = (xi + t * dx - x, yi + t * dy - y)
                if ex * ex + ey * ey <= Self.tolerance * Self.tolerance { return true }
                if (yi > y) != (yj > y), x < dx * (y - yi) / dy + xi { inside.toggle() }
            }
            return inside
        }

        /// Whether the box lies inside the outline (its boundary allowed): its corners are inside and no outline vertex lies
        /// strictly inside it, so no edge of a simple outline cuts it.
        func contains(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Bool {
            let grown = SIMD2(repeating: Self.tolerance)
            guard all(a .>= lo - grown), all(b .<= hi + grown), contains(a.x, a.y), contains(b.x, b.y), contains(a.x, b.y), contains(b.x, a.y) else { return false }
            return !xs.indices.contains { xs[$0] > a.x && xs[$0] < b.x && ys[$0] > a.y && ys[$0] < b.y }
        }
    }

    /// `WithinRoom` (Guess, Altium 26.1.1's 20 Clearance violations agree): the candidate's bounding box lies
    /// completely inside one of `rooms` (`Room.tolerance` allowed), on any layer (the room's layer is its components' side, not a
    /// filter: TI PROC181E1's TOP rooms govern inner-layer pairs). A pad or via is its centre; a track its centreline
    /// ends, an arc its full circle, both without their width (Track(21217), whose width crosses room BGA's edge by 0.1 mil,
    /// is within); a fill its rotated corners; a region, body or polygon its outline vertices; a text its anchor; a component the
    /// boxes of its primitives other than texts and bodies (as RoomDefinition confines it). Nets are never within.
    /// ponytail: arc circles, outline vertices and text anchors, not swept arcs or text extents; tighten if a room edge splits them.
    fileprivate func within(_ c: Candidate, _ rooms: [Room]) -> Bool {
        guard !rooms.isEmpty, let (a, b) = extent(c) else { return false }
        return rooms.contains { $0.contains(a, b) }
    }

    /// The candidate's bounding box in ticks (`within`); nil when it draws nothing.
    fileprivate func extent(_ c: Candidate) -> (SIMD2<Double>, SIMD2<Double>)? {
        var lo = SIMD2(Double.infinity, .infinity), hi = -lo
        func add(_ x: Int64, _ y: Int64, _ r: Int64 = 0) {
            let p = SIMD2(Double(x), Double(y)), d = SIMD2(repeating: Double(r) / 2)
            lo = pointwiseMin(lo, p - d); hi = pointwiseMax(hi, p + d)
        }
        func fill(_ f: Fill) {
            let (cx, cy) = (Double(f.x1 + f.x2) / 2, Double(f.y1 + f.y2) / 2), t = f.rotation * .pi / 180, (cs, sn) = (cos(t), sin(t))
            for (x, y) in [(f.x1, f.y1), (f.x2, f.y1), (f.x2, f.y2), (f.x1, f.y2)] {
                let (dx, dy) = (Double(x) - cx, Double(y) - cy), p = SIMD2(cx + dx * cs - dy * sn, cy + dx * sn + dy * cs)
                lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p)
            }
        }
        func contour(_ range: Range<UInt32>) {
            guard let first = range.first, Int(first) < board.contours.count else { return }
            for p in board.contours[first] { lo = pointwiseMin(lo, SIMD2(p.x.doubleValue, p.y.doubleValue)); hi = pointwiseMax(hi, SIMD2(p.x.doubleValue, p.y.doubleValue)) }
        }
        func shape(_ outline: UInt32) {
            guard Int(outline) < board.shapeOutlines.count else { return }
            for v in board.shapeOutlines[outline] { add(v.x, v.y) }
        }
        let s = Int(c.slot)
        switch (c.kind, c.row) {
        case (.net, _): return nil
        case (.component, _):
            for i in componentChildren[s] where candidates[i].kind != .primitive(.texts) && candidates[i].kind != .primitive(.bodies) {
                guard let (a, b) = extent(candidates[i]) else { continue }
                lo = pointwiseMin(lo, a); hi = pointwiseMax(hi, b)
            }
        case (.polygon, _): shape(board.polygons.columns.outline[s])
        case (_, .track(let t)?): add(t.startX, t.startY); add(t.endX, t.endY)
        case (_, .arc(let a)?): add(a.centerX, a.centerY, 2 * a.radius)
        case (_, .pad(let p)?): add(p.x, p.y)
        case (_, .via(let v)?): add(v.x, v.y)
        case (_, .fill(let f)?): fill(f)
        case (_, .text(let t)?): add(t.x, t.y)
        case (_, .region(_, _, let outline, _)?): for p in outline { add(p.x, p.y) }
        case (_, .node?): return nil
        case (.primitive(let kind), nil):
            switch kind {
            case .tracks: let t = board.tracks.columns; add(t.startX[s], t.startY[s]); add(t.endX[s], t.endY[s])
            case .arcs: let a = board.arcs.columns; add(a.centerX[s], a.centerY[s], 2 * a.radius[s])
            case .pads: add(board.pads.columns.x[s], board.pads.columns.y[s])
            case .vias: add(board.vias.columns.x[s], board.vias.columns.y[s])
            case .fills: fill(board.fills.columns.row(at: s, document: board.document))
            case .regions: contour(board.regions.columns.contours[s])
            case .shapeBasedRegions: shape(board.shapeBasedRegions.columns.outline[s])
            case .texts: add(board.texts.columns.x[s], board.texts.columns.y[s])
            case .bodies: contour(board.bodies.columns.contours[s])
            }
        }
        return lo.x <= hi.x ? (lo, hi) : nil
    }
}

// MARK: - Per-object scope test

extension PcbQueryEvaluator {
    /// A rule scope compiled once (C7 `PcbRuleOracle`): every candidate evaluated once for the status and the cached own,
    /// component, polygon and net results, so one object is then decided by its own result and its groups' as `match` expands
    /// them (`match(text).objects`), never by evaluating every candidate again (drc-connectivity blocker B2).
    // ponytail: unchecked, the compiled closures capture only immutable board values; mark `Compiled.eval` @Sendable if that changes.
    public struct Scope: @unchecked Sendable {
        /// As `match(text).status`.
        public let status: PcbQueryMatch.Status
        /// As `match(text).unknownCount`.
        public let unknownCount: Int
        fileprivate let evaluator: PcbQueryEvaluator
        fileprivate let expression: Compiled?
        /// Whether the scope reads only kind, layer, net, component and polygon (a hypothetical primitive can be evaluated).
        fileprivate let rowFree: Bool
        /// Per primitive slot from `offsets[kind]`: 1 true, 0 false, -1 unknown, -2 not a candidate.
        fileprivate let own: [Int8], offsets: [Int]
        fileprivate let components, polygons, nets: [Bool]
    }

    /// The scope of `text`, every candidate evaluated once (an invalid text matches nothing).
    public func scope(_ text: String) -> Scope {
        do throws(Compiler.Failure) { return try scope(compile(text)) } catch {
            return Scope(status: .invalid(message: error.message), unknownCount: 0, evaluator: self, expression: nil, rowFree: false, own: [], offsets: [], components: [], polygons: [], nets: [])
        }
    }

    private func scope(_ compiled: (Compiled, Compiler, PcbQuery.Node)) -> Scope {
        let (expression, compiler, root) = compiled
        var offsets: [Int] = [], total = 0
        for t in board.primitiveTables { offsets.append(total); total += t.table.slotCount }
        var own = [Int8](repeating: -2, count: total)
        var components = [Bool](repeating: false, count: board.components.slotCount), polygons = [Bool](repeating: false, count: board.polygons.slotCount)
        var nets = [Bool](repeating: false, count: board.nets.slotCount), unknown: UInt64 = 0, unknownCount = 0
        for c in candidates {
            let v = expression.eval(c), r = Self.code(v)
            if case .unknown(let mask) = v { unknownCount += 1; unknown |= mask }
            switch c.kind {
            case .primitive(let kind): own[offsets[Int(kind.rawValue)] + Int(c.slot)] = r
            case .component: components[Int(c.slot)] = r == 1
            case .polygon: polygons[Int(c.slot)] = r == 1
            case .net: nets[Int(c.slot)] = r == 1
            }
        }
        return Scope(status: unknownCount > 0 ? .partial(unsupported: compiler.names(unknown)) : .exact, unknownCount: unknownCount, evaluator: self,
                     expression: expression, rowFree: Self.rowFree(root), own: own, offsets: offsets, components: components, polygons: polygons, nets: nets)
    }

    /// A board primitive as scopes see it, built once to test many scopes (`Scope.matches(_:itself:)`). `netless`: as if the row
    /// saved no net (a keep-out, `PcbRuleOracle`), so its own result is evaluated again (`again`; also for a would-be row).
    public struct Object: Sendable {
        fileprivate let candidate: Candidate?
        fileprivate let again: Bool
    }

    public func object(_ ref: PrimitiveRef, netless: Bool = false) -> Object {
        guard var c = Self.candidate(board, ref) else { return Object(candidate: nil, again: false) }
        let again = netless && c.net != .max
        if again { c.net = .max }
        return Object(candidate: c, again: again)
    }

    /// A would-be row as scopes see it (DF-802): its header gives kind, layer and groups (live slots of this board's nets,
    /// components and polygons), the row itself what the row-reading keywords ask (width, sizes, designator, hole). Its own
    /// result is evaluated on the row; the groups' results are this board's. `ref`: the slot the row has or will have (a changed
    /// row), nil for a new one.
    public func object(_ row: LibraryPrimitive, as ref: PrimitiveRef? = nil, netless: Bool = false) -> Object {
        let kind: PrimitiveKind, header: PrimitiveHeader
        switch row {
        case let .track(r): (kind, header) = (.tracks, r.header)
        case let .arc(r): (kind, header) = (.arcs, r.header)
        case let .pad(r): (kind, header) = (.pads, r.header)
        case let .via(r): (kind, header) = (.vias, r.header)
        case let .fill(r): (kind, header) = (.fills, r.header)
        case let .text(r): (kind, header) = (.texts, r.header)
        case let .region(h, _, _, _): (kind, header) = (.regions, h)
        case .node: return Object(candidate: nil, again: false)
        }
        let c = Candidate(kind: .primitive(ref?.kind ?? kind), slot: ref?.slot ?? .max, layer: header.layer, net: netless ? .max : Self.live(header.net?.slot ?? .max, board.nets),
                          component: Self.live(header.component?.slot ?? .max, board.components), polygon: Self.live(header.polygon?.slot ?? .max, board.polygons), row: row)
        return Object(candidate: c, again: true)
    }

    fileprivate static func code(_ v: Value) -> Int8 { switch v { case .bool(true): 1; case .unknown: -1; default: 0 } }

    /// Keywords that read only a candidate's kind, layer, net, component and polygon (not its row), by catalogue name.
    private static let rowFreeKeywords: Set<String> = [
        "all", "innet", "inanynet", "innetclass", "indifferentialpair", "indifferentialpairclass", "inanydifferentialpair", "incomponent",
        "hasfootprint", "incomponentclass", "inanycomponent", "comppincount", "inpolygon", "innamedpolygon", "isnamedpolygon", "onlayer",
        "iscomponent", "ispolygon", "iscomponentarc", "iscomponentfill", "iscomponenttext", "iscomponenttrack", "iscomponentvia",
        "istrack", "isarc", "ispad", "isvia", "isfill", "isregion", "istext", "iscomponentbody", "ontoplayer", "onbottomlayer", "onoutside",
        "onmid", "onsignal", "onplane", "oncopper", "onmultilayer", "onmechanical", "ontopsilkscreen", "onbottomsilkscreen", "onsilkscreen",
        "ontop", "onbottom",
    ]

    /// Walks the tree with a stack, not recursion: a long And/Or chain is one level per link (DF-800).
    private static func rowFree(_ root: PcbQuery.Node) -> Bool {
        func known(_ name: String) -> Bool { PcbQuery.keyword(named: name).map { rowFreeKeywords.contains($0.name.lowercased()) } ?? true }
        var stack = [root]
        while let node = stack.popLast() {
            switch node.kind {
            case .number, .string, .boolean: break
            case .identifier(let name): if !known(name) { return false }
            case .call(let name, let arguments): if !known(name) { return false }; stack += arguments
            case .unary(_, let operand), .group(let operand): stack.append(operand)
            case .binary(_, let lhs, let rhs), .comparison(_, let lhs, let rhs): stack += [lhs, rhs]
            case .between(let value, let low, let high): stack += [value, low, high]
            }
        }
        return true
    }
}

extension PcbQueryEvaluator.Scope {
    /// Whether `match(text).objects` holds primitive `ref` (with `itself`, `matchedPrimitives`: its own result alone); nil when its
    /// own result is unknown and no group of it matched. `netless`: as if the row saved no net (a keep-out, `PcbRuleCheck`), which
    /// evaluates its own candidate again. A slot that is no candidate (dead, or the undrawn twin of a region) is never held.
    public func matches(_ ref: PrimitiveRef, itself: Bool = false, netless: Bool = false) -> Bool? {
        matches(evaluator.object(ref, netless: netless), itself: itself)
    }

    /// Candidates of these primitive kinds whose own result is unknown (what `matches(itself: true)` leaves undecided).
    public func unknownCount(of kinds: [PrimitiveKind]) -> Int {
        guard !own.isEmpty else { return 0 }
        return kinds.reduce(0) { n, kind in
            let start = offsets[Int(kind.rawValue)], end = start + evaluator.board.primitiveTables[Int(kind.rawValue)].table.slotCount
            return n + own[start..<end].count(where: { $0 == -1 })
        }
    }

    /// `matches(_:itself:netless:)` for an object built once by `PcbQueryEvaluator.object`.
    public func matches(_ object: PcbQueryEvaluator.Object, itself: Bool = false) -> Bool? {
        guard let expression, let c = object.candidate, case .primitive(let kind) = c.kind else { return false }
        return decide(c, object.again ? PcbQueryEvaluator.code(expression.eval(c)) : own[offsets[Int(kind.rawValue)] + Int(c.slot)], itself)
    }

    /// A primitive not on the board, of `kind` on `layer` with these groups (the live check's new copper, routing's next track).
    /// A scope that reads a row (Width, Name, IsSMTPin, AsMM, …) is unknown for it unless one of its groups matched.
    public func matches(kind: PrimitiveKind, layer: PcbLayer, net: NetID?, component: ComponentID?, polygon: PolygonID?, itself: Bool = false) -> Bool? {
        guard let expression else { return false }
        let b = evaluator.board
        let c = Candidate(kind: .primitive(kind), slot: .max, layer: layer, net: PcbQueryEvaluator.live(net?.slot ?? .max, b.nets),
                          component: PcbQueryEvaluator.live(component?.slot ?? .max, b.components), polygon: PcbQueryEvaluator.live(polygon?.slot ?? .max, b.polygons))
        if decide(c, 0, itself) == true { return true }
        return rowFree ? decide(c, PcbQueryEvaluator.code(expression.eval(c)), itself) : nil
    }

    /// The own result of component `slot` as a version `board` of the scope's board places it (its side from `board`'s row; names,
    /// classes and footprints from the scope's board): what the component kinds (Height) govern. Nil when unknown, and for a
    /// component the scope's board does not hold (a preview's placed one).
    public func matches(component slot: UInt32, in board: Board) -> Bool? {
        guard let expression, board.components.isLive(Int(slot)) else { return false }
        guard evaluator.board.components.isLive(Int(slot)) else { return nil }
        let c = Candidate(kind: .component, slot: slot, layer: board.components.columns.layer[Int(slot)], net: .max, component: slot, polygon: .max)
        switch PcbQueryEvaluator.code(expression.eval(c)) { case 1: return true; case -1: return nil; default: return false }
    }

    /// Whether `match(text).objects` holds polygon `slot`: the polygon matched, or its net did.
    public func matches(polygon slot: UInt32) -> Bool {
        let p = evaluator.board.polygons, s = Int(slot)
        guard expression != nil, p.isLive(s) else { return false }
        let net = PcbQueryEvaluator.live(p.columns.net[s], evaluator.board.nets)
        return polygons[s] || net < nets.count && nets[Int(net)]
    }

    /// Whether `match(text).objects` holds net `slot` (the net kinds: Length, Un-Routed Net): the net's own result (`All`, `InNet`, `InNetClass`,
    /// the pair keywords); false when unknown (xSignal keywords: the scope's status says partial).
    public func matches(net slot: UInt32) -> Bool {
        expression != nil && Int(slot) < nets.count && nets[Int(slot)]
    }

    private func decide(_ c: Candidate, _ result: Int8, _ itself: Bool) -> Bool? {
        if result == 1 { return true }
        if !itself, c.component < components.count && components[Int(c.component)] || c.polygon < polygons.count && polygons[Int(c.polygon)]
            || c.net < nets.count && nets[Int(c.net)] { return true }
        return result == -1 ? nil : false
    }
}
