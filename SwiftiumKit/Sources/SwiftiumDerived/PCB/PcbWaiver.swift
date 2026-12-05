// drc-final W2: Waive and Unwaive of one violation: the record a Waive saves, in the kind words and index
// spaces `PcbRuleCheck.waivers` reads back, and the saved records that waive a violation (what Unwaive removes). Both are
// checked against `isWaived`, so what is written is what the next check reads as waived.
import Foundation
import SwiftiumModel

extension PcbDrc {
    /// The record a Waive of `v` saves: its rule's Rules6 position and the first of these object lists that `isWaived` reads
    /// back as `v`'s: MatchedLengths' net and reference net (DM3370's `Net`-`Net`), a net kind's net, UnpouredPolygon's polygon
    /// (`Poly`), the objects the violation lists (Board Outline Clearance after `Board` 0, as DM3370 saves it), the key's
    /// primitives. Nil when `v` is waived already, its rule is not this state's, or no list has kind words (a body).
    public func waiver(for v: Violation, author: String, at date: Date = Date()) -> PCBWaivedViolation? {
        guard rules.indices.contains(v.key.rule), !isWaived(v) else { return nil }
        typealias W = PcbRuleCheck.WaiverObject
        let rule = rules[v.key.rule], k = v.key
        var forms: [[W]] = []
        if let n = k.net {
            if let name = v.reference?.lowercased(),
               let other = (0..<board.nets.slotCount).first(where: { board.nets.isLive($0) && board.nets.columns.name[$0].lowercased() == name }) {
                forms.append([.net(n), .net(UInt32(other))])
            }
            forms.append([.net(n)])
        }
        if let p = k.polygon { forms.append([.polygon(p)]) }
        forms.append(v.objects.compactMap(W.init))
        if k.a.slot != .max { forms.append([.primitive(k.a)] + (k.b.map { [.primitive($0)] } ?? [])) }
        var probe = board
        for form in forms where !form.isEmpty {
            let objects = form.compactMap(Self.waiverObject)
            guard objects.count == form.count else { continue }
            let w = PCBWaivedViolation(rule: rule.index, objects: (rule.kind == "BoardOutlineClearance" ? [.init(kind: "Board", index: 0)] : []) + objects,
                                       createdAt: PCBWaivedViolation.createdAt(date), author: author)
            probe.waivedViolations = [w]
            if isWaived(v, by: PcbRuleCheck.waivers(probe, rule).0) { return w }
        }
        return nil
    }

    /// The saved records of `v`'s rule that waive it (`isWaived`), in file order: what Unwaive removes.
    public func waivers(of v: Violation) -> [PCBWaivedViolation] {
        guard rules.indices.contains(v.key.rule) else { return [] }
        let rule = rules[v.key.rule]
        var probe = board
        return board.waivedViolations.filter { w in
            guard w.rule == rule.index else { return false }
            probe.waivedViolations = [w]
            return isWaived(v, by: PcbRuleCheck.waivers(probe, rule).0)
        }
    }

    /// Waive (an open `v`: the record `waiver(for:author:at:)` saves, with `comment` when given) or Unwaive (a waived one: every
    /// saved record `waivers(of:)` lists) of `v` as edits; nil when no record form names its objects or no saved record waives
    /// it. The Mac app's Waive and Unwaive (`PcbViewer.waiverEdits`) and the CLI's `drc waive` / `drc unwaive`.
    public func waiverEdits(_ v: Violation, author: String, comment: String? = nil, at date: Date = Date()) -> [PcbConstraintEdit]? {
        if v.waived || isWaived(v) { let saved = waivers(of: v); return saved.isEmpty ? nil : saved.map(PcbConstraintEdit.unwaive) }
        return waiver(for: v, author: author, at: date).map { w in var w = w; w.comment = comment; return [.waive(w)] }
    }

    /// The reported open violations (`waived`: the waived ones, `reportedWaived`) of the rule named `name` (case aside) whose
    /// objects are `objects` as `drc --json` prints them (`ObjectRef.description`, either order).
    public func violations(rule name: String, objects: [String], waived: Bool) -> [Violation] {
        let wanted = objects.sorted()
        return (waived ? reportedWaived : reportedViolations).filter {
            $0.rule.caseInsensitiveCompare(name) == .orderedSame && $0.objects.map(\.description).sorted() == wanted
        }
    }

    /// The kind word and slot Altium saves for `o` (the inverse of `PcbRuleCheck.waivers`); nil for a kind without one.
    static func waiverObject(_ o: PcbRuleCheck.WaiverObject) -> PCBWaivedViolation.Object? {
        switch o {
        case let .primitive(ref):
            let words: [PrimitiveKind: String] = [.tracks: "Track", .arcs: "Arc", .pads: "Pad", .vias: "Via", .shapeBasedRegions: "PolyRegion",
                                                  .texts: "Text", .fills: "Fill", .regions: "Region"]
            return words[ref.kind].map { PCBWaivedViolation.Object(kind: $0, index: ref.slot) }
        case let .polygon(slot): return .init(kind: "Poly", index: slot)
        case let .component(slot): return .init(kind: "Component", index: slot)
        case let .net(slot): return .init(kind: "Net", index: slot)
        }
    }
}
