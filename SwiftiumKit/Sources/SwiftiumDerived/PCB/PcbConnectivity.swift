// Copper connectivity by geometric contact (C7 `PcbConnectivity`, batch C 4c; drc-connectivity 3.3): nodes are the copper lands
// of `PcbCopper`, the barrels joining a via's or through-hole pad's lands, the internal planes of one net and the split-plane
// regions (DF-846); edges are the
// touches the rule check's neighbour pass found (gap 0), barrels and plane connections. Islands come from a union-find with an
// iterative `find` (Debug SIGBUS pitfall: no recursion per land); a removal re-floods its old islands with an explicit stack, or
// marks a huge one stale. Shorts, broken nets and ratsnest lines are reads. `PcbDrc` feeds it: both advance from one pass.
import Foundation
import SwiftiumModel

public struct PcbConnectivity: Sendable {
    public enum Node: Hashable, Sendable {
        /// One copper land: a primitive on one signal layer (a text's objects are one land).
        case land(PrimitiveRef, PcbLayer)
        /// A via's or through-hole pad's lands joined as one pin (Likely for a non-plated pad: Altium's pin is one node; only a
        /// plated barrel meets planes).
        case barrel(PrimitiveRef)
        /// An internal plane saving one net: every plated barrel of that net through it is joined.
        case plane(PcbLayer)
        /// A split-plane region of an internal plane, by its index among the plane's (`PcbDrc.Planes.regions`, DF-846): every plated
        /// barrel of its net through the plane whose centre its outline holds is joined (Likely; no anti-pad geometry).
        case splitPlane(PcbLayer, Int)
    }

    public enum Edge: Sendable, Equatable {
        /// Two lands of one layer touching or overlapping (the rule check's gap 0), at the contact point; nil (not computed) for a
        /// touch a narrow phase certified (Q2: only same-net or no-net pairs, whose point no read asks: `shorts()` reads touches
        /// joining two different nets only).
        case touch(layer: PcbLayer, at: ScenePoint?)
        case barrel, plane
    }

    /// An island whose two or more nets a touch joined, named by the first such touch (nil when only no-net copper bridges them).
    public struct Short: Sendable, Equatable {
        public var nets: [NetID]
        public var a: Node, b: Node
        public var layer: PcbLayer?, at: ScenePoint?
    }

    /// One missing connection of a net: the two closest pads (or, for an island without a pad, objects) of two of its islands.
    public struct Line: Sendable, Equatable {
        public var a: PrimitiveRef, b: PrimitiveRef
        public var from: ScenePoint, to: ScenePoint
        public var distance: Double
    }

    /// An island with more live nodes than this is marked stale on a removal instead of being re-flooded (a GND-sized island);
    /// its nets then answer stale until a full pass. 50,000 keeps every corpus board below it.
    public static let staleAbove = 50_000
    /// ponytail: pad pairs a net's ratsnest may compare before `ratsnest` answers nil; a stale answer above it.
    public var ratsnestCap = 4_000_000
    /// ponytail: a preview `fork` above this share of the nodes is a whole copy instead, cheaper than renumbering that many (TI,
    /// Debug: about 3.6 us a forked node, 10 ms to copy all 43,837; 11 nodes fork in 0.1 ms, 10,004 in 37 ms); a cheaper fork (no
    /// dictionaries) if a large-net drag shows the copy.
    var forkShare = 0.05

    struct Info: Sendable {
        var node: Node
        var net: NetID?
        var bounds: SceneBounds
        /// Set on a pad's representative node (its barrel, or its one land): the pad and its centre, for the ratsnest.
        var pad: (ref: PrimitiveRef, center: ScenePoint)?
        var live = true
    }
    struct EdgeKey: Hashable, Sendable {
        let a, b: Int
        init(_ x: Int, _ y: Int) { (a, b) = x < y ? (x, y) : (y, x) }
    }

    let document: DocumentID
    var infos: [Info] = []
    var ids: [Node: Int] = [:]
    /// The land and barrel nodes of each primitive.
    var nodesOf: [PrimitiveRef: [Int]] = [:]
    var parent: [Int] = [], size: [Int] = []
    /// The live members of each island, by root.
    var members: [Int: [Int]] = [:]
    var adjacency: [[Int]] = []
    var edges: [EdgeKey: Edge] = [:]
    /// The nodes ever given each net (dead or renamed ones filtered on read): a net's islands without a board scan.
    var netNodes: [NetID: Set<Int>] = [:]
    /// Roots of the islands marked stale.
    public internal(set) var stale: Set<Int> = []
    /// Why the graph is partial: split planes and planes without a readable net (connections through them are not followed).
    public internal(set) var reasons: [String] = []

    init(document: DocumentID) { self.document = document }

    public var isStale: Bool { !stale.isEmpty }
    public var islandCount: Int { members.count }
    public var nodeCount: Int { ids.count }

    /// The island of `node`, as a root id stable until the next change; nil for a node not in the graph.
    public func island(of node: Node) -> Int? { ids[node].flatMap { infos[$0].live ? root($0) : nil } }

    /// The nets of an island's live nodes.
    public func nets(ofIsland root: Int) -> Set<NetID> { Set((members[root] ?? []).compactMap { infos[$0].net }) }

    func root(_ x: Int) -> Int {
        var r = x
        while parent[r] != r { r = parent[r] }
        return r
    }

    /// Iterative find with path compression (never recursive).
    mutating func find(_ x: Int) -> Int {
        let r = root(x)
        var y = x
        while parent[y] != r { let next = parent[y]; parent[y] = r; y = next }
        return r
    }

    mutating func union(_ a: Int, _ b: Int) {
        var (ra, rb) = (find(a), find(b))
        guard ra != rb else { return }
        if size[ra] < size[rb] { swap(&ra, &rb) }
        parent[rb] = ra; size[ra] += size[rb]
        members[ra, default: []] += members.removeValue(forKey: rb) ?? []
        if stale.remove(rb) != nil { stale.insert(ra) }
    }

    /// The node's id, added as its own island when new (a dead node of the same name comes back to life).
    @discardableResult mutating func add(_ node: Node, net: NetID?, bounds: SceneBounds, pad: (ref: PrimitiveRef, center: ScenePoint)? = nil) -> Int {
        if let i = ids[node] {
            if !infos[i].live {
                infos[i] = Info(node: node, net: net, bounds: bounds); parent[i] = i; size[i] = 1; members[i] = [i]
                if let net { netNodes[net, default: []].insert(i) }
            }
            else { infos[i].bounds.include(bounds) }
            if let pad { setPad(i, pad) }
            return i
        }
        let i = infos.count
        infos.append(Info(node: node, net: net, bounds: bounds)); ids[node] = i
        if let net { netNodes[net, default: []].insert(i) }
        parent.append(i); size.append(1); members[i] = [i]; adjacency.append([])
        switch node {
        case let .land(ref, _), let .barrel(ref): nodesOf[ref, default: []].append(i)
        case .plane, .splitPlane: break
        }
        if let pad { setPad(i, pad) }
        return i
    }

    /// Marks node `i` as a pad's representative (the ratsnest end of its island).
    mutating func setPad(_ i: Int, _ pad: (ref: PrimitiveRef, center: ScenePoint)) { infos[i].pad = pad }

    /// The nets of the islands holding the live nodes of `refs` (DF-841: the nets whose islands an edit of `refs` may
    /// change). ponytail: walks those islands' members, O(island) per touched island; an island net count cache if a profile asks.
    func nets(around refs: some Sequence<PrimitiveRef>) -> Set<NetID> {
        var roots = Set<Int>()
        for ref in refs { for i in nodesOf[ref] ?? [] where infos[i].live { roots.insert(root(i)) } }
        return roots.reduce(into: Set<NetID>()) { $0.formUnion(nets(ofIsland: $1)) }
    }

    mutating func connect(_ a: Int, _ b: Int, _ edge: Edge) {
        guard a != b, edges.updateValue(edge, forKey: EdgeKey(a, b)) == nil else { return }
        adjacency[a].append(b); adjacency[b].append(a)
        union(a, b)
    }

    /// Removes the lands and barrels of `refs` and re-floods their islands (explicit stack), or marks an island above
    /// `staleAbove` stale. Counts the nodes visited (`WorkCount.floodLands`).
    mutating func remove(_ refs: Set<PrimitiveRef>) {
        let dead = refs.flatMap { nodesOf[$0] ?? [] }.filter { infos[$0].live }
        guard !dead.isEmpty else { return }
        var roots = Set<Int>()
        for i in dead {
            roots.insert(find(i))
            infos[i].live = false
            for n in adjacency[i] { adjacency[n].removeAll { $0 == i }; edges.removeValue(forKey: EdgeKey(i, n)) }
            adjacency[i] = []
        }
        var visited = 0
        for r in roots {
            let alive = (members.removeValue(forKey: r) ?? []).filter { infos[$0].live }
            let wasStale = stale.remove(r) != nil
            guard let first = alive.first else { continue }
            if wasStale || alive.count > Self.staleAbove {
                for m in alive { parent[m] = first }
                size[first] = alive.count; members[first] = alive; stale.insert(first)
                continue
            }
            var seen = Set<Int>()
            for start in alive where !seen.contains(start) {
                var stack = [start], island: [Int] = []
                seen.insert(start)
                while let m = stack.popLast() {
                    island.append(m); parent[m] = start
                    for n in adjacency[m] where infos[n].live && seen.insert(n).inserted { stack.append(n) }
                }
                size[start] = island.count; members[start] = island
                visited += island.count
            }
        }
        WorkCount.record(.floodLands, document, count: visited)
    }

    // MARK: - Reads

    /// Islands holding two or more nets, each named by the first touch joining two nets of it (a net tie's copper counts: it
    /// is a graph fact, the rule check exempts it). Stale islands are left out.
    public func shorts() -> [Short] {
        var found: [Short] = []
        for (r, nodes) in members.sorted(by: { $0.key < $1.key }) where !stale.contains(r) {
            let nets = Set(nodes.compactMap { infos[$0].net })
            guard nets.count >= 2 else { continue }
            var short = Short(nets: nets.sorted { $0.slot < $1.slot }, a: infos[nodes[0]].node, b: infos[nodes[0]].node)
            search: for m in nodes {
                for n in adjacency[m] where infos[m].net != nil && infos[n].net != nil && infos[m].net != infos[n].net {
                    if case let .touch(layer, at)? = edges[EdgeKey(m, n)] {
                        // Two nets: never a certified touch (`PcbDrc.mayCertifyTouch`), so the point was computed.
                        assert(at != nil, "a touch between two nets without its contact point")
                        short.a = infos[m].node; short.b = infos[n].node; short.layer = layer; short.at = at; break search
                    }
                }
            }
            found.append(short)
        }
        return found
    }

    /// The ratsnest end of node `i`: its pad, else its primitive at its bounds' centre (nil for a plane node).
    func end(_ i: Int) -> (ref: PrimitiveRef, center: ScenePoint)? {
        if let pad = infos[i].pad { return pad }
        switch infos[i].node {
        case let .land(ref, _), let .barrel(ref): return (ref, infos[i].bounds.center)
        case .plane, .splitPlane: return nil
        }
    }

    /// Each net's islands (`nets`: those nets only), by their smallest node: its live nodes joined by edges between two nodes of
    /// that net only (Confirmed: other-net copper a short joins connects no net, and an island without a pad, a free
    /// track, counts; Altium lists both). Each island lists its pad nodes, or without a pad its primitive nodes (`end`); an island
    /// of planes only is left out. Nets with a node in a stale island are set apart.
    func netIslands(_ nets: Set<NetID>? = nil) -> (byNet: [NetID: [Int: [Int]]], stale: Set<NetID>) {
        var byNet: [NetID: [Int: [Int]]] = [:], staleNets = Set<NetID>()
        for net in nets.map(Array.init) ?? Array(netNodes.keys) {
            var seen = Set<Int>()
            for start in (netNodes[net] ?? []).sorted() where infos[start].live && infos[start].net == net && !seen.contains(start) {
                if stale.contains(root(start)) { staleNets.insert(net) }
                var stack = [start], pads: [Int] = [], others: [Int] = []
                seen.insert(start)
                while let m = stack.popLast() {
                    if infos[m].pad != nil { pads.append(m) } else if end(m) != nil { others.append(m) }
                    for n in adjacency[m] where infos[n].live && infos[n].net == net && seen.insert(n).inserted { stack.append(n) }
                }
                let ends = pads.isEmpty ? others : pads
                if !ends.isEmpty { byNet[net, default: [:]][start] = ends.sorted() }
            }
        }
        return (byNet, staleNets)
    }

    /// Nets in two or more islands, by slot. Nets with a node in a stale island are not decided (`staleNets`).
    public func brokenNets() -> [NetID] {
        let (byNet, staleNets) = netIslands()
        return byNet.filter { $0.value.count >= 2 && !staleNets.contains($0.key) }.keys.sorted { $0.slot < $1.slot }
    }

    /// Nets with a node in a stale island: their answers wait for a full pass.
    public func staleNets() -> Set<NetID> { netIslands().stale }

    /// The missing connections of `net`: a minimum spanning tree over its islands (`netIslands`) by end distance (Prim), each line
    /// the closest end pair of two islands. Empty for a connected net; nil for a stale net or one above `ratsnestCap` end pairs.
    public func ratsnest(_ net: NetID) -> [Line]? { ratsnest(net, islands: netIslands([net])) }

    /// The lines of every broken net (stale and over-cap nets draw none), the islands computed once.
    public func brokenRatsnest() -> [Line] {
        let islands = netIslands()
        return islands.byNet.filter { $0.value.count >= 2 && !islands.stale.contains($0.key) }.keys.sorted { $0.slot < $1.slot }
            .flatMap { ratsnest($0, islands: islands) ?? [] }
    }

    func ratsnest(_ net: NetID, islands all: (byNet: [NetID: [Int: [Int]]], stale: Set<NetID>)) -> [Line]? {
        let (byNet, staleNets) = all
        guard !staleNets.contains(net) else { return nil }
        guard let islands = byNet[net], islands.count >= 2 else { return [] }
        let groups = islands.sorted { $0.key < $1.key }.map { $0.value.sorted() }
        let pads = groups.reduce(0) { $0 + $1.count }
        guard pads * pads <= ratsnestCap else { return nil }
        func closest(_ g: [Int], _ h: [Int]) -> (Double, Int, Int) {
            var best = (Double.infinity, g[0], h[0])
            for a in g { for b in h {
                let (p, q) = (end(a)!.center, end(b)!.center), d = hypot(p.x - q.x, p.y - q.y)
                if d < best.0 || d == best.0 && (a, b) < (best.1, best.2) { best = (d, a, b) }
            } }
            return best
        }
        var inTree = [Bool](repeating: false, count: groups.count), best = [(Double, Int, Int)?](repeating: nil, count: groups.count), lines: [Line] = []
        inTree[0] = true
        for j in 1..<groups.count { best[j] = closest(groups[0], groups[j]) }
        for _ in 1..<groups.count {
            guard let j = (0..<groups.count).filter({ !inTree[$0] }).min(by: { best[$0]!.0 < best[$1]!.0 || best[$0]!.0 == best[$1]!.0 && $0 < $1 }), let (d, a, b) = best[j] else { break }
            inTree[j] = true
            let (from, to) = (end(a)!, end(b)!)
            lines.append(Line(a: from.ref, b: to.ref, from: from.center, to: to.center, distance: d))
            for k in 0..<groups.count where !inTree[k] {
                let c = closest(groups[j], groups[k])
                if c.0 < best[k]!.0 { best[k] = c }
            }
        }
        return lines
    }

    /// What a delta would change in the ratsnest (`PcbDrc.preview(_:text:ratsnest:)`, read from a `fork` of the graph): the nets of
    /// the islands it touched whose answer is known (stale and over-cap nets left out: their shown lines stay), those of them
    /// that would be broken and their lines.
    public struct Change: Sendable, Equatable {
        public var nets: Set<NetID> = [], broken: [NetID] = [], lines: [Line] = []
        /// `shown` (the committed ratsnest of `graph`) with the changed nets' lines replaced by the change's.
        public func applied(to shown: [Line], graph: PcbConnectivity) -> [Line] {
            shown.filter { graph.net(of: $0.a).map { !nets.contains($0) } ?? true } + lines
        }
    }

    /// The net of a primitive's first node (a ratsnest line's pad).
    public func net(of ref: PrimitiveRef) -> NetID? { nodesOf[ref]?.first.flatMap { infos[$0].net } }

    /// The nets of the islands holding the live nodes of `refs` (no-net copper joining a net's pads counts through its island).
    func islandNets(_ refs: Set<PrimitiveRef>) -> Set<NetID> {
        var roots = Set<Int>()
        for ref in refs { for i in nodesOf[ref] ?? [] where infos[i].live { roots.insert(root(i)) } }
        return roots.reduce(into: []) { $0.formUnion(nets(ofIsland: $1)) }
    }

    /// A fork of only the islands a preview can touch or read (DF-1185): the islands of `refs`' live nodes and of `seeds`, and
    /// every island of their nets and of `nets`; `refs`' dead nodes come along (`add` revives one in place). Ids are
    /// renumbered in ascending order, so every order-dependent read (roots, group and pad order, Prim and union ties) and the
    /// nodes added after it (ids above all kept ones) answer as on a whole copy. Above `forkShare` of the graph's nodes it answers
    /// this graph (a whole copy, copy-on-write).
    func fork(refs: some Sequence<PrimitiveRef>, seeds: some Sequence<Int>, nets read: Set<NetID>) -> PcbConnectivity {
        var roots = Set<Int>(), keep: [Int] = []
        func whole() -> Bool { Double(roots.reduce(keep.count) { $0 + (members[$1]?.count ?? 0) }) > forkShare * Double(infos.count) }
        for ref in refs { for i in nodesOf[ref] ?? [] { if infos[i].live { roots.insert(root(i)) } else { keep.append(i) } } }
        for i in seeds where infos[i].live { roots.insert(root(i)) }
        if whole() { return self }
        var read = read
        for r in roots { read.formUnion(nets(ofIsland: r)) }
        for net in read { for i in netNodes[net] ?? [] where infos[i].live && infos[i].net == net { roots.insert(root(i)) } }
        if whole() { return self }
        for r in roots { keep += members[r] ?? [] }
        keep.sort()
        var map = [Int](repeating: -1, count: infos.count)
        for (k, i) in keep.enumerated() { map[i] = k }
        var sub = PcbConnectivity(document: document)
        sub.ratsnestCap = ratsnestCap; sub.reasons = reasons
        sub.infos = keep.map { infos[$0] }; sub.size = keep.map { size[$0] }
        // A dead node's parent may lie outside the fork: never read (`add` resets it on revival).
        sub.parent = keep.indices.map { map[parent[keep[$0]]] < 0 ? $0 : map[parent[keep[$0]]] }
        sub.adjacency = keep.map { adjacency[$0].compactMap { map[$0] < 0 ? nil : map[$0] } }
        sub.ids.reserveCapacity(keep.count); sub.edges.reserveCapacity(keep.count)
        for (k, i) in keep.enumerated() {
            let info = infos[i]
            sub.ids[info.node] = k
            switch info.node {
            case let .land(ref, _), let .barrel(ref): sub.nodesOf[ref, default: []].append(k)
            case .plane, .splitPlane: break
            }
            if let net = info.net { sub.netNodes[net, default: []].insert(k) }
            for n in adjacency[i] where i < n && map[n] >= 0 { if let edge = edges[EdgeKey(i, n)] { sub.edges[EdgeKey(k, map[n])] = edge } }
        }
        for r in roots where map[r] >= 0 { sub.members[map[r]] = members[r]?.compactMap { map[$0] < 0 ? nil : map[$0] } }
        sub.stale = Set(stale.compactMap { map[$0] < 0 ? nil : map[$0] })
        return sub
    }

    /// The change of `nets` read from this graph, the islands of those nets computed once (`ratsnest` reads only them).
    func change(_ nets: Set<NetID>) -> Change {
        let islands = netIslands(nets)
        var change = Change()
        for net in nets.sorted(by: { $0.slot < $1.slot }) {
            guard let lines = ratsnest(net, islands: islands) else { continue }
            change.nets.insert(net)
            if !lines.isEmpty { change.broken.append(net); change.lines += lines }
        }
        return change
    }

    /// The bounds of a primitive's live nodes (a pad's lands and barrel).
    func bounds(of ref: PrimitiveRef) -> SceneBounds {
        var b = SceneBounds.empty
        for i in nodesOf[ref] ?? [] where infos[i].live { b.include(infos[i].bounds) }
        return b
    }
}
