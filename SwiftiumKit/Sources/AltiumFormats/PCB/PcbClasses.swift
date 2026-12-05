import Foundation
import SwiftiumModel

extension PcbClasses {
    /// P-framed properties, in file order, with case-insensitive keys.
    public init(cut: PcbRecordCut) {
        self.init()
        var unsupported: [String: Int] = [:]
        // SignalClasses (xSignal classes, KIND 10) reads as Classes6; its problems leave the net and pair classes complete.
        for (path, kinds) in [("Classes6/Data", ["0", "1", "6"]), ("SignalClasses/Data", ["10"])] {
            guard let stream = cut.stream(path) else { continue }
            let classes6 = kinds.count > 1
            stream.bytes.withUnsafeBytes { raw in
                for (index, range) in stream.records.enumerated() {
                    let p = UnsafeRawBufferPointer(rebasing: raw[range.lowerBound + 4..<range.upperBound])
                    let values = Values(p, ["KIND", "NAME", "UNIQUEID", "SUPERCLASS", "UNICODE"])
                    let kind = values[0]?.string(p).trimmingCharacters(in: .whitespaces) ?? "<missing>"
                    guard kinds.contains(kind) else { if classes6 { unsupported[kind, default: 0] += 1 }; continue }
                    guard let name = values[1]?.string(p) else { issues.append("\(classes6 ? "Class" : "xSignal class") record \(index) has no NAME."); classesIncomplete = classesIncomplete || classes6; continue }
                    var picks: [Int: Pick] = [:]
                    let unicode = values.string(4).uppercased().contains("EXISTS")
                    forEachProperty(p) { rawKey, value in
                        let (key, encoding) = p.twin(rawKey)
                        guard let member = p.index(key, "M", ""), encoding != .charlist || unicode else { return }
                        picks[member].offer(value, encoding)
                    }
                    var members: [String] = []
                    while let member = picks[members.count] { members.append(member.string(p)) }
                    let row = Class(name: name, members: members, uniqueID: values[2]?.string(p), builtIn: values[3].map { p.bool($0.range) } ?? false)
                    switch kind {
                    case "0": netClasses.append(row)
                    case "1": componentClasses.append(row)
                    case "10": xSignalClasses.append(row)
                    default: differentialPairClasses.append(row)
                    }
                }
            }
            issues += stream.problems.map(\.description)
            if classes6, !stream.problems.isEmpty { classesIncomplete = true; pairsIncomplete = true }
        }
        // xSignals: Board6 `PINPAIRNAME<i>` / `PINPAIRPINS<i>` (comma-separated pins).
        if let s = cut.stream("Board6/Data"), let record = s.records.first, record.count > 4 {
            var names: [Int: String] = [:], pins: [Int: [String]] = [:]
            s.bytes.withUnsafeBytes { raw in
                let p = UnsafeRawBufferPointer(rebasing: raw[record.lowerBound + 4..<record.upperBound])
                forEachProperty(p) { key, value in
                    if let i = p.index(key, "PINPAIRNAME", "") { names[i] = p.string(value) }
                    else if let i = p.index(key, "PINPAIRPINS", "") { pins[i] = p.string(value).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
                }
            }
            xSignals = names.keys.sorted().map { XSignal(name: names[$0]!, pins: pins[$0] ?? []) }
        }
        if !unsupported.isEmpty {
            issues.append("Uninterpreted Classes6 KIND records: " + unsupported.keys.sorted().map { "\($0): \(unsupported[$0]!)" }.joined(separator: ", ") + ".")
        }
        if let stream = cut.stream("DifferentialPairs6/Data") {
            stream.bytes.withUnsafeBytes { raw in
                for (index, range) in stream.records.enumerated() {
                    let p = UnsafeRawBufferPointer(rebasing: raw[range.lowerBound + 4..<range.upperBound])
                    let values = Values(p, ["NAME", "POSITIVENETNAME", "NEGATIVENETNAME", "UNIQUEID"])
                    guard let name = values[0]?.string(p), let positive = values[1]?.string(p), let negative = values[2]?.string(p) else {
                        issues.append("Differential pair record \(index) is missing NAME, POSITIVENETNAME or NEGATIVENETNAME."); pairsIncomplete = true; continue
                    }
                    differentialPairs.append(Pair(name: name, positiveNet: positive, negativeNet: negative, uniqueID: values[3]?.string(p)))
                }
            }
            issues += stream.problems.map(\.description)
            if !stream.problems.isEmpty { classesIncomplete = true; pairsIncomplete = true }
        }
    }
}

extension PcbClasses {
    /// Even-odd ray test of a point against the outline's vertices.
    static func contains(_ ring: [ShapeVertex], x: Int64, y: Int64) -> Bool {
        var inside = false, j = ring.count - 1
        for i in ring.indices {
            let a = ring[i], b = ring[j]
            if (a.y > y) != (b.y > y), Double(x) < Double(b.x - a.x) * Double(y - a.y) / Double(b.y - a.y) + Double(a.x) { inside.toggle() }
            j = i
        }
        return inside
    }

    /// Whether a box (min x, min y, max x, max y) meets the outline's polygon: a corner inside it or a vertex inside the box.
    /// ponytail: a box crossing the outline with no corner and no vertex inside the other (a plus sign) reads as apart.
    static func meets(_ ring: [ShapeVertex], _ b: (Int64, Int64, Int64, Int64)) -> Bool {
        [(b.0, b.1), (b.2, b.1), (b.0, b.3), (b.2, b.3)].contains { contains(ring, x: $0.0, y: $0.1) }
            || ring.contains { (b.0...b.2).contains($0.x) && (b.1...b.3).contains($0.y) }
    }

    /// The boxes (min x, min y, max x, max y) of the components at `slots` over their pads, tracks, arcs, vias and fills (texts,
    /// regions and bodies not counted): one owner-column scan per kind. A component without such a child has no box.
    static func boxes(_ slots: Set<UInt32>, in board: Board) -> [UInt32: (Int64, Int64, Int64, Int64)] {
        var out: [UInt32: (Int64, Int64, Int64, Int64)] = [:]
        func add(_ c: UInt32, _ x: Int64, _ y: Int64, _ r: Int64 = 0) {
            let r = max(r, 0)  // A negative width or size (a corrupt file) would give min > max, which `meets`' ranges trap on.
            let b = out[c] ?? (x - r, y - r, x + r, y + r)
            out[c] = (min(b.0, x - r), min(b.1, y - r), max(b.2, x + r), max(b.3, y + r))
        }
        func scan<S: PrimitiveStorage>(_ table: Table<S>, _ visit: (UInt32, S.Row) -> Void) {
            let owner = table.header.component
            for s in 0..<table.slotCount where table.isLive(s) && slots.contains(owner[s]) {
                if let id = ID<S.Row>(table.document, UInt32(s)), let row = table[id] { visit(owner[s], row) }
            }
        }
        scan(board.pads) { c, p in add(c, p.x, p.y, max(p.top.sizeX, p.top.sizeY, p.bottom.sizeX, p.bottom.sizeY) / 2) }
        scan(board.tracks) { c, t in add(c, t.startX, t.startY, t.width / 2); add(c, t.endX, t.endY, t.width / 2) }
        scan(board.arcs) { c, a in add(c, a.centerX, a.centerY, a.radius + a.width / 2) }
        scan(board.vias) { c, v in add(c, v.x, v.y, v.diameter / 2) }
        scan(board.fills) { c, f in add(c, f.x1, f.y1); add(c, f.x2, f.y2) }
        return out
    }

    /// The built-in component classes after the component edits from `old` to `new`, as Altium's save keeps them (B1440: Altium
    /// run 2026-11-21; B1021 for a flip). By component slot: a removed component's designator
    /// leaves "Top Side Components", "Bottom Side Components" and "Inside Board Components" (unless a live component keeps it); a
    /// renamed one is renamed in place; one moved to the other side leaves the side class it was listed in and joins the other;
    /// an added one joins its side's class and "Inside Board Components" when its box (`boxes`) meets the `outline`, else "Outside
    /// Board Components" (Altium 2026-11-23: U99 and Y99 apart from it, Outside; L3 with its origin 29 mil
    /// past the right edge and its pads across it, Inside; no outline gives Inside). An inserted member keeps Components6 order (before the
    /// first member of a later slot). A user class drops a removed designator too (C9 removed, C10 stays; an emptied class stays, no members) but keeps a renamed one under its old name and takes no side or add changes. A member already
    /// where it belongs stays, so classes that followed already (a flip's) follow again unchanged.
    /// ponytail: built-in classes by Altium's English names (AUTOGENERATEDCLASSKIND is not decoded); a moved part keeps its Inside
    /// or Outside membership (that rule is not known); the outline is its vertex polygon (arcs as chords); in-memory `board.classes` stays unfollowed until save and
    /// reopen (`InComponentClass` on Top/Bottom/Inside sees the old list).
    public func followingComponents(from old: Board, to new: Board, outline: @autoclosure () -> [ShapeVertex] = []) -> PcbClasses {
        let a = old.components, b = new.components
        guard !componentClasses.isEmpty, !b.sharesContent(with: a) else { return self }
        let (top, bottom, inside, outside) = ("top side components", "bottom side components", "inside board components", "outside board components")
        var added: [(slot: Int, component: Component)] = []
        func side(_ c: Component) -> String? { c.layer == .top ? top : c.layer == .bottom ? bottom : nil }
        let listed = Dictionary(componentClasses.map { ($0.name.lowercased(), Set($0.members.map { $0.lowercased() })) }, uniquingKeysWith: { first, _ in first })
        var renamed: [String: String] = [:], removed: Set<String> = [], left: [String: Set<String>] = [:], joined: [(slot: Int, designator: String, classes: [String])] = []
        let slots = (b.slotCount >= a.slotCount ? b.slotsThatMayDiffer(from: a, growing: true) : a.slotsThatMayDiffer(from: b, growing: true)) ?? Array(0..<max(a.slotCount, b.slotCount))
        for s in slots {
            let was = ComponentID(a.document, UInt32(s)).flatMap { a[$0] }, now = ComponentID(b.document, UInt32(s)).flatMap { b[$0] }
            if let was, now == nil { removed.insert(was.designator.lowercased()) }
            if was == nil, let now { added.append((s, now)) }
            guard let was, let now else { continue }
            if was.designator != now.designator { renamed[was.designator.lowercased()] = now.designator }
            if let from = side(was), let to = side(now), from != to, listed[from]?.contains(was.designator.lowercased()) == true {
                left[from, default: []].insert(now.designator.lowercased())
                joined.append((s, now.designator, [to]))
            }
        }
        if !added.isEmpty {
            // B1446: Inside when the part's box meets the outline, so a part straddling the edge is inside.
            let ring = outline(), boxes = ring.count < 3 ? [:] : Self.boxes(Set(added.map { UInt32($0.slot) }), in: new)
            for (s, c) in added {
                let onBoard = ring.count < 3 || Self.meets(ring, boxes[UInt32(s)] ?? (c.x, c.y, c.x, c.y))
                joined.append((s, c.designator, [side(c), onBoard ? inside : outside].compactMap { $0 }))
            }
        }
        guard !renamed.isEmpty || !removed.isEmpty || !joined.isEmpty else { return self }
        // The first live slot of each designator: which removed names a component keeps, where an inserted member goes.
        var slotOf: [String: Int] = [:]
        if !removed.isEmpty || !joined.isEmpty { for id in b.ids { let d = b[id]!.designator.lowercased(); if slotOf[d] == nil { slotOf[d] = Int(id.slot) } } }
        var out = self
        for k in out.componentClasses.indices {
            let name = out.componentClasses[k].name.lowercased()
            guard [top, bottom, inside, outside].contains(name) else {
                // A user class only drops a removed designator; a renamed one stays under its old name.
                if !removed.isEmpty { out.componentClasses[k].members.removeAll { removed.contains($0.lowercased()) && slotOf[$0.lowercased()] == nil } }
                continue
            }
            var members = out.componentClasses[k].members.compactMap { m -> String? in
                let key = m.lowercased()
                if removed.contains(key), slotOf[key] == nil { return nil }
                return renamed[key] ?? m
            }
            if let gone = left[name] { members.removeAll { gone.contains($0.lowercased()) } }
            for j in joined where j.classes.contains(name) && !members.contains(where: { $0.lowercased() == j.designator.lowercased() }) {
                members.insert(j.designator, at: members.firstIndex { (slotOf[$0.lowercased()] ?? -1) > j.slot } ?? members.count)
            }
            out.componentClasses[k].members = members
        }
        return out
    }
}

extension PcbRecordCut {
    /// User net classes, retained for PCBSide callers.
    public var netClasses: [String: [String]] { PcbClasses(cut: self).userNetClasses }
}
