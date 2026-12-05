import Foundation
import SwiftiumModel

/// The electrical groups of one schematic sheet, from geometry only: wires join at their vertices and
/// wherever a vertex or an object's hot spot lies on another wire's segment (Altium's T connection); crossing segments
/// join only through a junction. Buses and signal harnesses form their own groups and never join wires directly (bus
/// entries are drawing only; bus members connect by name). Built once per sheet version and cached by the project.
public struct SheetConnectivity: Sendable {
    public enum NamerKind: String, Codable, Sendable { case netLabel, powerPort, crossSheet, port, sheetEntry }
    /// An object that names or joins its group: net label, power port, cross-sheet connector, port or sheet entry.
    public struct Namer: Sendable {
        public var kind: NamerKind
        public var name: String
        public var id: SchematicNodeID
        public var location: SchematicPoint
        /// The sheet symbol owning a sheet entry.
        public var symbol: SchematicNodeID?
        /// Port or sheet entry harness type (empty for none).
        public var harnessType: String
    }
    public struct Pin: Sendable {
        public var id: SchematicNodeID
        /// Index into `components`.
        public var component: Int
        public var designator, name: String
        public var electrical: SchematicElectricalType?
        public var location: SchematicPoint
        public var hidden = false
    }
    public enum Layer: UInt8, Sendable { case wire, bus, harness }
    public struct Group: Sendable {
        public var layer: Layer
        /// Indices into `pins` and `namers`.
        public var pins: [Int] = [], namers: [Int] = []
        /// A harness group's connector entries: entry name, the wire group it touches and the entry; the connector's harness type.
        public var harnessEntries: [(name: String, group: Int, id: SchematicNodeID)] = []
        public var harnessType = ""
        /// The directives (parameter sets) on the group: on one of its lines, pins, labels or ports, or on the outline of a blanket
        /// covering it (Altium's coverage rules, see `init`).
        public var directives: [SchematicNodeID] = []
        /// Wires, buses, harnesses and junctions of the group (the objects a net probe highlights besides pins and namers).
        public var wires: [SchematicNodeID] = []
        /// Wire vertices, pin hot spots and namer locations.
        public var box = BoundingBox.empty
    }

    public let objects: SchematicObjects
    public let components: [SchematicComponent]
    public let sheetSymbols: [SchematicSheetSymbol]
    /// Harness type to entry names of each harness connector on this sheet.
    public let harnessTypes: [String: [String]]
    public let pins: [Pin]
    public let namers: [Namer]
    /// Groups holding at least one pin, namer or harness entry (`everyLine`: or a line).
    public let groups: [Group]
    /// The wire tool's electrical snap points, unrounded: shown pin hot spots, namer locations (a port's both ends), harness
    /// connector entries, wire vertices and junctions.
    public let hotspots: [SchematicPoint]

    /// Connection tolerance: 1 mil in schematic units (1e-5 of 10 mil).
    public static let tolerance: Int64 = 10_000

    /// `stopsWhenCancelled`: in a cancelled task (a superseded derived build, never read) the joining phases after the node
    /// pass are skipped, checked between phases. `everyLine`: wiring on no net gets its groups too (a drag's check, editor-ux I3).
    /// `objects` and `nodes` are version-owned indexes for a drag: `nodes` must include every electrical record;
    /// ownership, parameter values and records reached through owners still come from the complete sheet.
    public init(_ sheet: Schematic, stopsWhenCancelled: Bool = false, everyLine: Bool = false,
                objects: SchematicObjects? = nil, nodes: [SchematicNodeID]? = nil) {
        self.init(sheet, stopsWhenCancelled: stopsWhenCancelled, everyLine: everyLine, afterNodePass: {}, objects: objects, nodes: nodes)
    }

    /// `afterNodePass` runs between the node pass and the joining phases (tests cancel there).
    init(_ sheet: Schematic, stopsWhenCancelled: Bool, everyLine: Bool = false, afterNodePass: () -> Void, objects known: SchematicObjects? = nil, nodes knownNodes: [SchematicNodeID]? = nil) {
        var cancelled = false
        func check() { cancelled = cancelled || (stopsWhenCancelled && Task.isCancelled) }
        let objects = known?.over(sheet) ?? SchematicObjects(sheet)
        self.objects = objects
        // One pass over the nodes (each pass costs about 3 ms on OpenRex's largest sheet): items are every line (wire,
        // bus, harness) and every point object; a point object has one or two points.
        var components: [SchematicComponent] = [], symbols: [SchematicSheetSymbol] = [], connectors: [SchematicHarnessConnector] = []
        var rawPins: [(SchematicPin, SchematicNode)] = []
        var lines: [(layer: Layer, vertices: [SchematicPoint], id: SchematicNodeID)] = [], lineItem: [Int] = []
        var junctions: [(id: SchematicNodeID, point: SchematicPoint, item: Int)] = []
        var points: [(point: SchematicPoint, item: Int)] = []
        var namers: [Namer] = [], namerItem: [Int] = [], hotspots: [SchematicPoint] = []
        var directives: [(id: SchematicNodeID, point: SchematicPoint)] = [], blankets: [[SchematicPoint]] = []
        var itemCount = 0
        func item() -> Int { defer { itemCount += 1 }; return itemCount }
        let q = SchematicSegmentIndex.snapped
        func add(_ namer: Namer, at extra: SchematicPoint? = nil, shown: Bool = true) {
            if shown { hotspots.append(namer.location); if let extra { hotspots.append(extra) } }
            namers.append(namer)
            let i = item(); namerItem.append(i)
            points.append((q(namer.location), i))
            if let extra { points.append((q(extra), i)) }
        }
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces) }
        for id in knownNodes ?? Array(sheet.nodes.ids) {
            guard let node = sheet.nodes[id], let record = node.record else { continue }
            switch record {
            case .component: if let c = objects.component(id) { components.append(c) }
            case .sheetSymbol:
                guard let s = objects.sheetSymbol(id) else { continue }
                symbols.append(s)
                for e in s.entries { add(.init(kind: .sheetEntry, name: trimmed(e.name), id: e.id, location: e.location, symbol: s.id, harnessType: trimmed(e.harnessType))) }
            case .harnessConnector: if let c = objects.harnessConnector(id) { connectors.append(c) }
            case .wire, .bus, .signalHarness:
                guard let wire = SchematicWire(id, node), wire.vertices.count >= 2 else { continue }
                lines.append((record == .bus ? .bus : record == .signalHarness ? .harness : .wire, wire.vertices.map(q), id)); lineItem.append(item())
                if record == .wire { hotspots += wire.vertices }
            case .pin: if let pin = SchematicPin(id, node) { rawPins.append((pin, node)) }
            case .netLabel: if let l = SchematicNetLabel(id, node) { add(.init(kind: .netLabel, name: trimmed(l.text), id: id, location: l.location, harnessType: "")) }
            case .powerPort:
                if let p = SchematicPowerPort(id, node) {
                    add(.init(kind: p.isCrossSheetConnector ? .crossSheet : .powerPort, name: trimmed(p.text), id: id, location: p.location, harnessType: ""))
                }
            case .port:
                if let p = SchematicPort(id, node) { add(.init(kind: .port, name: trimmed(p.name), id: id, location: p.location, harnessType: trimmed(p.harnessType)), at: p.otherEnd) }
            // Junctions join every line passing through them.
            case .junction: let i = item(); points.append((q(node.location), i)); junctions.append((id, node.location, i)); hotspots.append(node.location)
            case .parameterSet: directives.append((id, q(node.location)))
            case .blanket: if case let .path(p, _) = node.content, p.count >= 3 { blankets.append(p.map(q)) }
            default: break
            }
        }
        afterNodePass()
        self.components = components
        sheetSymbols = symbols
        var componentIndex: [SchematicNodeID: Int] = [:]
        for (i, c) in components.enumerated() { componentIndex[c.id] = i }
        // Pins of the part and display mode each component record shows.
        var pins: [Pin] = [], pinItem: [Int] = [], hiddenItems = Set<Int>()
        for (pin, node) in rawPins {
            guard let owner = pin.owner, let c = componentIndex[owner], Self.shows(pin, node, in: sheet) else { continue }
            pins.append(.init(id: pin.id, component: c, designator: pin.designator, name: pin.name, electrical: pin.electrical, location: pin.hotspot, hidden: pin.hidden))
            let i = item(); pinItem.append(i); points.append((q(pin.hotspot), i))
            if !pin.hidden { hotspots.append(pin.hotspot) }
            // A hidden power pin joins the global net of its `HIDDENNETNAME`, else of its name (Azure RDB U18 pins 7
            // GND and 14 3V3, no HIDDENNETNAME, are on those PCB nets).
            if pin.hidden, pin.electrical == .power {
                let net = trimmed(node.properties["HIDDENNETNAME"] ?? "")
                add(.init(kind: .powerPort, name: net.isEmpty ? trimmed(pin.name) : net, id: pin.id, location: pin.hotspot, harnessType: ""), shown: false)
                hiddenItems.insert(namerItem.last!)
            }
            if pin.hidden { hiddenItems.insert(i) }
        }
        // Harness connectors join a harness at their primary point; each harness entry joins the wire at its location.
        var connectorItem: [Int] = [], entryItems: [[(name: String, item: Int, id: SchematicNodeID)]] = [], types: [String: [String]] = [:]
        for c in connectors {
            let i = item(); connectorItem.append(i); points.append((q(Self.primaryPoint(c, sheet.nodes[c.id])), i))
            entryItems.append(c.entries.map { e in
                let i = item(); points.append((q(e.location), i)); hotspots.append(e.location); return (trimmed(e.name), i, e.id)
            })
            if let type = c.type.map(trimmed), !type.isEmpty { types[type, default: []] += c.entries.map { trimmed($0.name) } }
        }
        harnessTypes = types
        self.hotspots = hotspots

        var parent = Array(0..<itemCount)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        func union(_ a: Int, _ b: Int) { let (ra, rb) = (find(a), find(b)); if ra != rb { parent[ra] = rb } }

        // Points within `tolerance` of a segment or of each other connect (Chebyshev distance), see `SchematicSegmentIndex`.
        let tolerance = Self.tolerance, cell = SchematicSegmentIndex.cell
        var index = SchematicSegmentIndex()
        check()
        for (l, line) in lines.enumerated() where !cancelled { index.add(line.vertices, line: l) }
        let touching = index.touching
        // A line vertex joins lines of its own layer; an object point joins any line it touches.
        check()
        for (l, line) in lines.enumerated() where !cancelled {
            for v in line.vertices { touching(v) { other in if lines[other].layer == line.layer { union(lineItem[l], lineItem[other]) } } }
        }
        // Coincident hot spots join directly (pin on pin, label or power port on a pin end).
        struct Cell: Hashable { var x, y: Int64 }
        var atCell: [Cell: [(point: SchematicPoint, item: Int)]] = [:]
        /// The items of the points already in `atCell` within tolerance of `p`.
        func near(_ p: SchematicPoint, _ body: (Int) -> Void) {
            let c = Cell(x: cell(p.x), y: cell(p.y))
            for dx in -1...1 {
                for dy in -1...1 {
                    for o in atCell[Cell(x: c.x + Int64(dx), y: c.y + Int64(dy))] ?? [] where abs(o.point.x - p.x) <= tolerance && abs(o.point.y - p.y) <= tolerance { body(o.item) }
                }
            }
        }
        check()
        for (p, i) in points where !cancelled {
            touching(p) { union(i, lineItem[$0]) }
            near(p) { union(i, $0) }
            atCell[Cell(x: cell(p.x), y: cell(p.y)), default: []].append((p, i))
        }

        var groupOf: [Int: Int] = [:], groups: [Group] = []
        func group(_ i: Int, layer: Layer) -> Int {
            let root = find(i)
            if let g = groupOf[root] { return g }
            groupOf[root] = groups.count; groups.append(.init(layer: layer))
            return groups.count - 1
        }
        // A root's layer is that of any line in it (wire unless it holds only a bus or harness).
        var rootLayer: [Int: Layer] = [:]
        for (l, line) in lines.enumerated() {
            let root = find(lineItem[l])
            if line.layer == .wire || rootLayer[root] == nil { rootLayer[root] = line.layer }
        }
        // A port placed straight on a harness connector, with no harness line, is on the harness (NG2092 LEVEL_SHIFT).
        for i in connectorItem where rootLayer[find(i)] == nil { rootLayer[find(i)] = .harness }
        for (p, i) in pinItem.enumerated() {
            let g = group(i, layer: rootLayer[find(i)] ?? .wire)
            groups[g].pins.append(p); groups[g].box.add(x: pins[p].location.x, y: pins[p].location.y)
        }
        for (n, i) in namerItem.enumerated() {
            let g = group(i, layer: rootLayer[find(i)] ?? .wire)
            groups[g].namers.append(n); groups[g].box.add(x: namers[n].location.x, y: namers[n].location.y)
        }
        for (c, i) in connectorItem.enumerated() {
            let harness = group(i, layer: rootLayer[find(i)] ?? .harness)
            if groups[harness].harnessType.isEmpty { groups[harness].harnessType = connectors[c].type.map(trimmed) ?? "" }
            for e in entryItems[c] { groups[harness].harnessEntries.append((e.name, group(e.item, layer: rootLayer[find(e.item)] ?? .wire), e.id)) }
        }
        if everyLine { for (l, line) in lines.enumerated() { _ = group(lineItem[l], layer: rootLayer[find(lineItem[l])] ?? line.layer) } }
        // Lines and junctions of kept groups (a group with nothing but wires is on no net).
        for (l, line) in lines.enumerated() {
            guard let g = groupOf[find(lineItem[l])] else { continue }
            groups[g].wires.append(line.id)
            for v in line.vertices { groups[g].box.add(x: v.x, y: v.y) }
        }
        for j in junctions { if let g = groupOf[find(j.item)] { groups[g].wires.append(j.id) } }
        // A directive on a blanket's outline applies to the nets the blanket covers, Altium's rules: a line with a
        // connected end vertex (on a line of its layer or an object's point) or a whole segment under it, a shown pin or a net
        // identifier with its hot spot under it (a line only passing through, or with a dangling end under it, is not); else to
        // the net it touches: a wire, bus or signal harness, or a pin, label or port with none.
        // A bus or harness group's directive classes its member nets (`CompiledProject`).
        let covering = Set(pinItem + namerItem).subtracting(hiddenItems)
        func connected(_ v: SchematicPoint, _ l: Int) -> Bool {
            var any = false
            touching(v) { any = any || ($0 != l && lines[$0].layer == lines[l].layer) }; near(v) { _ in any = true }
            return any
        }
        for d in directives {
            var hit = Set<Int>()
            func add(_ item: Int) { if let g = groupOf[find(item)] { hit.insert(g) } }
            if let blanket = blankets.first(where: { Self.onOutline(d.point, $0) }) {
                for (l, line) in lines.enumerated() where [line.vertices[0], line.vertices[line.vertices.count - 1]].contains(where: { Self.within($0, blanket) && connected($0, l) })
                    || zip(line.vertices, line.vertices.dropFirst()).contains(where: { Self.covers($0.0, $0.1, blanket) }) { add(lineItem[l]) }
                for (p, i) in points where covering.contains(i) && Self.within(p, blanket) { add(i) }
            } else {
                touching(d.point) { add(lineItem[$0]) }
                near(d.point, add)
            }
            for g in hit { groups[g].directives.append(d.id) }
        }
        self.pins = pins; self.namers = namers; self.groups = groups
    }

    /// Whether a pin belongs to the part and display mode its component record shows.
    public static func shows(_ pin: SchematicPin, _ node: SchematicNode, in sheet: Schematic) -> Bool {
        guard let owner = pin.owner, case let .component(part, mode, _) = sheet.nodes[owner]?.content else { return false }
        return (pin.part == -1 || pin.part == part) && node.displayMode == mode
    }

    /// `p` within tolerance of the closed polygon `shape`'s outline.
    static func onOutline(_ p: SchematicPoint, _ shape: [SchematicPoint]) -> Bool {
        var index = SchematicSegmentIndex(), on = false
        index.add(shape + [shape[0]], line: 0); index.touching(p) { _ in on = true }
        return on
    }

    /// `p` inside the closed polygon `shape` or within tolerance of its outline.
    static func within(_ p: SchematicPoint, _ shape: [SchematicPoint]) -> Bool {
        if onOutline(p, shape) { return true }
        var inside = false
        for (a, b) in zip(shape, shape.dropFirst() + [shape[0]]) where (a.y > p.y) != (b.y > p.y) {
            if Double(p.x) < Double(a.x) + Double(p.y - a.y) * Double(b.x - a.x) / Double(b.y - a.y) { inside.toggle() }
        }
        return inside
    }

    /// The segment `a`-`b` wholly inside the closed polygon `shape` (or on its outline): cut where the outline meets it, the
    /// middle of every piece is (a concave shape's gap between two inside ends is not).
    static func covers(_ a: SchematicPoint, _ b: SchematicPoint, _ shape: [SchematicPoint]) -> Bool {
        let d = (x: Double(b.x) - Double(a.x), y: Double(b.y) - Double(a.y))
        var cuts: [Double] = [0, 1]
        for (p, q) in zip(shape, shape.dropFirst() + [shape[0]]) {
            let e = (x: Double(q.x) - Double(p.x), y: Double(q.y) - Double(p.y)), w = (x: Double(p.x) - Double(a.x), y: Double(p.y) - Double(a.y))
            let den = d.x * e.y - d.y * e.x
            guard den != 0 else { continue }   // parallel: an overlap is on the outline, within
            let t = (w.x * e.y - w.y * e.x) / den, u = (w.x * d.y - w.y * d.x) / den
            if (0...1).contains(t), (0...1).contains(u) { cuts.append(t) }
        }
        cuts.sort()
        return zip(cuts, cuts.dropFirst()).allSatisfy { t0, t1 in
            let t = (t0 + t1) / 2
            return within(.init(x: a.x + Int64((d.x * t).rounded()), y: a.y + Int64((d.y * t).rounded())), shape)
        }
    }

    /// Where a harness connector joins its harness: `PRIMARYCONNECTIONPOSITION` along its side, from the top or left.
    public static func primaryPoint(_ c: SchematicHarnessConnector, _ node: SchematicNode?) -> SchematicPoint {
        let position = Int64(node.map { Int($0.properties["PRIMARYCONNECTIONPOSITION"] ?? "") ?? 0 } ?? 0) &* 100_000
            &+ Int64(node.map { Int($0.properties["PRIMARYCONNECTIONPOSITION_FRAC"] ?? "") ?? 0 } ?? 0)
        return switch c.side ?? .left {
        case .left: .init(x: c.location.x, y: c.location.y &- position)
        case .right: .init(x: c.location.x &+ c.size.x, y: c.location.y &- position)
        case .top: .init(x: c.location.x &+ position, y: c.location.y)
        case .bottom: .init(x: c.location.x &+ position, y: c.location.y &- c.size.y)
        }
    }
}

/// Which lines a point touches within `SheetConnectivity.tolerance` (Chebyshev distance). Altium joins pin ends 0.79 mil
/// from a wire (LimeSDR R88.1, IC13.F10, IC1.AE29: all on the PCB net) but not 1.58 mil away (NG2092 X1.2, no PCB net);
/// 1 mil sits between. Axis-aligned segments are indexed by the tolerance cell of their fixed coordinate, others kept in
/// one list; a zero-length segment is a point. Vertices and queried points go through `snapped` first (unsnapped, it finds the
/// candidates of an exact test: the sheet editor's joints, `TrackDrag`).
public struct SchematicSegmentIndex: Sendable {
    public init() {}
    private var horizontal: [Int64: [(at: Int64, lo: Int64, hi: Int64, line: Int)]] = [:]
    private var vertical: [Int64: [(at: Int64, lo: Int64, hi: Int64, line: Int)]] = [:]
    private var diagonal: [(a: SchematicPoint, b: SchematicPoint, line: Int)] = []

    /// Snapped to 0.1 mil: metric libraries leave a few 1e-5 units of rounding noise between a pin end and its wire
    /// (LimeSDR), and a wire must stay horizontal when its ends differ only by that noise. Clamped to a quarter of the
    /// Int64 range first, so rounding and the tolerance sums below never overflow (real sheets are far smaller).
    public static func snapped(_ p: SchematicPoint) -> SchematicPoint {
        func r(_ v: Int64) -> Int64 {
            let limit = Int64.max / 4, snap: Int64 = 1_000
            let (q, rest) = min(max(v, -limit), limit).quotientAndRemainder(dividingBy: snap)
            return (rest >= snap / 2 ? q + 1 : rest <= -snap / 2 ? q - 1 : q) * snap
        }
        return .init(x: r(p.x), y: r(p.y))
    }
    static func cell(_ v: Int64) -> Int64 {
        let t = SheetConnectivity.tolerance
        return v >= 0 ? v / t : (v - t + 1) / t
    }

    /// Adds the segments of a snapped polyline (`[p, p]` adds the point `p`), reported as `line`.
    public mutating func add(_ vertices: [SchematicPoint], line: Int) {
        let cell = Self.cell
        for (a, b) in zip(vertices, vertices.dropFirst()) {
            if a.y == b.y { horizontal[cell(a.y), default: []].append((a.y, min(a.x, b.x), max(a.x, b.x), line)) }
            else if a.x == b.x { vertical[cell(a.x), default: []].append((a.x, min(a.y, b.y), max(a.y, b.y), line)) }
            else { diagonal.append((a, b, line)) }
        }
    }

    /// Calls `body` with the line of each segment within tolerance of the snapped point `p` (once per segment).
    public func touching(_ p: SchematicPoint, _ body: (Int) -> Void) {
        let tolerance = SheetConnectivity.tolerance, cell = Self.cell
        for c in cell(p.y) - 1...cell(p.y) + 1 {
            for s in horizontal[c] ?? [] where abs(s.at - p.y) <= tolerance && s.lo - tolerance <= p.x && p.x <= s.hi + tolerance { body(s.line) }
        }
        for c in cell(p.x) - 1...cell(p.x) + 1 {
            for s in vertical[c] ?? [] where abs(s.at - p.x) <= tolerance && s.lo - tolerance <= p.y && p.y <= s.hi + tolerance { body(s.line) }
        }
        // ponytail: linear scan of non-orthogonal segments; index them if a sheet ever has many.
        for s in diagonal where min(s.a.x, s.b.x) - tolerance <= p.x && p.x <= max(s.a.x, s.b.x) + tolerance
            && min(s.a.y, s.b.y) - tolerance <= p.y && p.y <= max(s.a.y, s.b.y) + tolerance {
            let (dx, dy) = (Double(s.b.x - s.a.x), Double(s.b.y - s.a.y))
            let cross = dx * Double(p.y - s.a.y) - dy * Double(p.x - s.a.x)
            if abs(cross) <= Double(tolerance) * (dx * dx + dy * dy).squareRoot() { body(s.line) }
        }
    }
}

extension SheetConnectivity {
    /// What a colour override paints of a net's or group's objects: only its wires, buses, signal harnesses (a harness probe is a
    /// group too, so its colour would otherwise do nothing) and junctions, plus every bus entry of the sheet with an end on one
    /// of those lines. Entries sit in no connectivity group, so they are found by touch (`SchematicSegmentIndex`).
    public static func coloured(_ ids: Set<SchematicNodeID>, in sheet: Schematic) -> Set<SchematicNodeID> {
        var kept = Set<SchematicNodeID>(), index = SchematicSegmentIndex(), lines = 0
        for id in ids {
            guard let node = sheet.nodes[id], let record = node.record else { continue }
            if record == .junction { kept.insert(id) }
            else if let wire = SchematicWire(id, node) { kept.insert(id); index.add(wire.vertices.map(SchematicSegmentIndex.snapped), line: lines); lines += 1 }
        }
        guard lines > 0 else { return kept }
        for id in sheet.nodes.ids {
            guard let node = sheet.nodes[id], let entry = SchematicBusEntry(id, node) else { continue }
            var hit = false
            for end in [entry.wireEnd, entry.busEnd] { index.touching(SchematicSegmentIndex.snapped(end)) { _ in hit = true } }
            if hit { kept.insert(id) }
        }
        return kept
    }
}
