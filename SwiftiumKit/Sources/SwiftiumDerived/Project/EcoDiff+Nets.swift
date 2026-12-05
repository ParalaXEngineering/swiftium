import SwiftiumModel

/// The net rules 1-9 of eco-sync-plan "Matching and the net rules", on a component match.
extension Match {
    /// A linked pin: its pad key (`<geometry key>.<pad>`, as `PCBSide.padNet`, rule 9) and display name (`<PCB designator>.<pad>`).
    /// `added`: a pin of a part the ECO places (Component added): it counts in pins(S) (E3) but has no board pad yet.
    struct Pin { let key: String, subject: String; var added = false }

    /// The net lines, and the target net of each pin (`EcoDiff.Part.nets`) per Component added reference and per Footprint changed
    /// PCB designator.
    func nets() -> (changes: [EcoChange], added: [String: [String: String]], changed: [String: [String: String]]) {
        let natural = CompiledProject.natural, nets = project.nets
        func same(_ a: String?, _ b: String?) -> Bool { a?.uppercased() == b?.uppercased() }
        // Board pads: lock per pad key of a matched component (all pads sharing a designator), and the nets rule 7 keeps (pads
        // of PCB-only components and free pads; a removed component's pads do not count).
        var slotIndex: [UInt32: Int] = [:]
        for (i, s) in slots.enumerated() { slotIndex[s] = i }
        let pads = board.pads.columns, header = pads.header, netNames = board.nets.columns.name
        func netName(_ slot: UInt32) -> String? { board.nets.isLive(Int(slot)) ? netNames[Int(slot)] : nil }
        var padLocked: [String: Bool] = [:], linkedPads: [String: String] = [:], keptByPad = Set<String>()
        for s in 0..<board.pads.slotCount where board.pads.isLive(s) {
            guard let i = slotIndex[header.component[s]], !pcbOnly.contains(i), !ambiguous.contains(i) else {
                if let net = netName(header.net[s]) { keptByPad.insert(net.uppercased()) }
                continue
            }
            guard !partsOf[i].isEmpty else { continue }
            let key = pcb.components[i].geometryKey + "." + pads.designator[s]
            // Flags bit 0x0004 set means unlocked.
            padLocked[key] = (padLocked[key] ?? false) || header.flags[s] & 0x0004 == 0
            linkedPads[key] = pcb.components[i].designator + "." + pads.designator[s]
        }
        // pins(S): members on matched components, one per pad key, and on added parts (E3).
        let pins: [[Pin]] = nets.map { net in
            var seen = Set<String>()
            return net.members.compactMap { m in
                if let subject = added[m.component] {
                    let pin = Pin(key: "+" + subject.uppercased() + "." + m.pin, subject: subject + "." + m.pin, added: true)
                    return seen.insert(pin.key).inserted ? pin : nil
                }
                guard let i = componentOf[m.component], !ambiguous.contains(i) else { return nil }
                let c = pcb.components[i], pin = Pin(key: c.geometryKey + "." + m.pin, subject: c.designator + "." + m.pin)
                return seen.insert(pin.key).inserted ? pin : nil
            }
        }
        // Rule 1: pairs (S, N) weighed by the pads of pins(S) on N, taken greedily; a net with one pin and an automatic name
        // (DF-1431), or with none, takes no part.
        // Rule 6: an automatic single-pin net takes part only when the board already has a net of that name (kept, never added).
        let boardNames = Set(pcb.nets.map { $0.name.uppercased() })
        func takesPart(_ k: Int) -> Bool {
            pins[k].count >= 2 || (pins[k].count == 1 && !nets[k].name.isEmpty
                                    && (nets[k].nameSource != "automatic" || boardNames.contains(nets[k].name.uppercased())))
        }
        var pairs: [(s: Int, n: String, w: Int)] = []
        for (k, ps) in pins.enumerated() where takesPart(k) {
            var weight: [String: Int] = [:]
            for p in ps { if let n = pcb.padNet[p.key] { weight[n, default: 0] += 1 } }
            pairs += weight.map { (k, $0.key, $0.value) }
        }
        pairs.sort { a, b in
            if a.w != b.w { return a.w > b.w }
            let ea = same(a.n, nets[a.s].name), eb = same(b.n, nets[b.s].name)
            if ea != eb { return ea }
            if nets[a.s].name != nets[b.s].name { return natural(nets[a.s].name, nets[b.s].name) }
            return a.n != b.n ? natural(a.n, b.n) : a.s < b.s
        }
        var keeps: [Int: String] = [:], keeper: [String: Int] = [:]
        for p in pairs where keeps[p.s] == nil && keeper[p.n.uppercased()] == nil { keeps[p.s] = p.n; keeper[p.n.uppercased()] = p.s }
        // B1898: an S no pad pairs (its pins on added parts only, or its nets kept by heavier S) keeps the unkept PCB net of its
        // name, as Altium matches nets by name: never a Net added beside a Net removed of the same name (the add refused as
        // "already on the board" while the board net and its copper went).
        var boardNet: [String: String] = [:]
        for n in pcb.nets where boardNet[n.name.uppercased()] == nil { boardNet[n.name.uppercased()] = n.name }
        for k in nets.indices where takesPart(k) && keeps[k] == nil {
            guard let n = boardNet[nets[k].name.uppercased()], keeper[n.uppercased()] == nil else { continue }
            keeps[k] = n; keeper[n.uppercased()] = k
        }
        /// A PCB net's name after the ECO: its keeper's (rename), its own when rule 7 keeps it, nil when removed.
        func final(_ n: String) -> String? { keeper[n.uppercased()].map { nets[$0].name } ?? (keptByPad.contains(n.uppercased()) ? n : nil) }
        func stays(_ name: String) -> String? {
            keeper[name.uppercased()] == nil && keptByPad.contains(name.uppercased()) ? "PCB net \(name) stays (free pads or PCB-only components use it)" : nil
        }
        var changes: [EcoChange] = []
        // Rules 2-6: rename, add.
        for (k, net) in nets.enumerated() where takesPart(k) {
            if let n = keeps[k] {
                if !same(n, net.name) { changes.append(.init(.netRenamed, n, before: n, after: net.name, reason: stays(net.name))) }
            } else { changes.append(.init(.netAdded, net.name, after: net.name, reason: stays(net.name))) }
        }
        // Rules 5 and 7: an unkept PCB net is removed, or kept as info. B1920: a net class member too; the apply drops it from
        // its classes, as Altium.
        for n in pcb.nets where keeper[n.name.uppercased()] == nil {
            if keptByPad.contains(n.name.uppercased()) { changes.append(.init(.pcbOnlyNet, n.name, before: n.name)); continue }
            changes.append(.init(.netRemoved, n.name, before: n.name))
        }
        // Rule 8: one target net per linked pad (its pin's kept or added net, else no net); pads with no pin get no net (owner 2026-11-20).
        var assigned = Set<String>()
        func pin(_ key: String, _ subject: String, _ target: String?) {
            let current = pcb.padNet[key]
            guard !same(target, current.flatMap(final)) else { return }
            let reason: String? = padLocked[key].map { $0 ? "Pad is locked" : nil } ?? "Pad not in footprint"
            // The board net's name after the ECO, so a renamed net reads as its final name.
            changes.append(.init(.pinNet, subject, before: current.map { final($0) ?? $0 } ?? "", after: target ?? "", reason: reason))
        }
        for (k, net) in nets.enumerated() {
            for p in pins[k] where !p.added && assigned.insert(p.key).inserted { pin(p.key, p.subject, takesPart(k) ? net.name : nil) }
        }
        for (key, subject) in linkedPads where !assigned.contains(key) { pin(key, subject, nil) }
        // E3: the pins of added parts and of components whose footprint changes, first net wins as above.
        // Two maps: an added part's subject is its reference, a changed one's the PCB designator, and they may be equal.
        var changed: [Int: String] = [:], addedTargets: [String: [String: String]] = [:], changedTargets: [String: [String: String]] = [:]
        var targeted = Set<String>()
        for i in pcb.components.indices where footprintChanged(i) { for p in partsOf[i] { changed[p] = pcb.components[i].designator } }
        for (k, net) in nets.enumerated() {
            for m in net.members {
                let isAdded = added[m.component] != nil
                guard let subject = added[m.component] ?? changed[m.component],
                      targeted.insert((isAdded ? "+" : "") + subject.uppercased() + "." + m.pin).inserted, takesPart(k) else { continue }
                if isAdded { addedTargets[subject, default: [:]][m.pin] = net.name } else { changedTargets[subject, default: [:]][m.pin] = net.name }
            }
        }
        // Net classes the sheets define, against the board's (members by their names after the ECO): a missing class, or
        // members the board class lacks.
        // ponytail: members only the board class has are kept (openrex adds some on the PCB); remove them if the owner wants
        // Altium's full membership sync.
        var boardClasses: [String: [String: String]] = [:]
        // A removed net has left its classes (B1920).
        for n in pcb.nets {
            guard let name = final(n.name) else { continue }
            for c in n.classes { boardClasses[c.uppercased(), default: [:]][name.uppercased()] = name }
        }
        let onBoard = Set(nets.indices.filter(takesPart).map { nets[$0].name.uppercased() })
            .union(keptByPad.filter { keeper[$0] == nil })
        // B1927: a member whose net the ECO leaves off the board (an unnamed single-pin net, rule 6; a net label with no pin) is
        // left out and the rest applies (it refused the whole class), as Altium's own DM3370 QSPI leaves out its pinless SPI1_SIO2.
        for (name, members) in project.netClasses {
            let have = boardClasses[name.uppercased()] ?? [:]
            var after = have
            for m in members where after[m.uppercased()] == nil && onBoard.contains(m.uppercased()) { after[m.uppercased()] = m }
            guard boardClasses[name.uppercased()] == nil || after.count > have.count else { continue }
            changes.append(.init(.netClass, name, before: have.values.sorted(by: natural).joined(separator: ", "),
                                 after: after.values.sorted(by: natural).joined(separator: ", ")))
        }
        // t21-ecoextra: the differential pairs the directives define (both nets on the board after the ECO), against the board's by
        // their two nets (names after the ECO), as Altium's comparator (PrjPcb `Kind=Differential Pair|...|UseName=0`: urukul's board
        // names its LVDS pairs apart from their nets): a pair no board pair holds is added (Altium's "Add Differential Pair"
        // USB0 and USB1), `after` "positive, negative"; a board pair of its name on other nets is a problem line. Board pairs are kept.
        func pairKey(_ a: String, _ b: String) -> String { [a.uppercased(), b.uppercased()].sorted().joined(separator: "\u{0}") }
        var boardPairNames: [String: String] = [:], boardPairNets: [String: String] = [:]
        for p in board.classes.differentialPairs {
            boardPairNames[p.name.uppercased()] = p.name
            boardPairNets[pairKey(final(p.positiveNet) ?? p.positiveNet, final(p.negativeNet) ?? p.negativeNet)] = p.name
        }
        // A sheet pair's name after the ECO (its board pair's when one holds its nets), upper-cased, for the pair class members.
        var pairsAfter: [String: String] = [:]
        for p in project.differentialPairs where onBoard.contains(p.positiveNet.uppercased()) && onBoard.contains(p.negativeNet.uppercased()) {
            if let held = boardPairNets[pairKey(p.positiveNet, p.negativeNet)] { pairsAfter[p.name.uppercased()] = held; continue }
            let clash = boardPairNames[p.name.uppercased()].map { "The board's differential pair \($0) names other nets" }
            if clash == nil { pairsAfter[p.name.uppercased()] = p.name }
            changes.append(.init(.differentialPair, p.name, after: p.positiveNet + ", " + p.negativeNet, reason: clash))
        }
        // Pair classes as net classes ("Add Differential Pair Classes"): a missing user class, or members the board class lacks.
        var boardPairClasses: [String: [String: String]] = [:]
        for c in board.classes.differentialPairClasses where !c.builtIn {
            for m in c.members { boardPairClasses[c.name.uppercased(), default: [:]][m.uppercased()] = m }
            if boardPairClasses[c.name.uppercased()] == nil { boardPairClasses[c.name.uppercased()] = [:] }
        }
        for (name, members) in project.differentialPairClasses {
            let have = boardPairClasses[name.uppercased()] ?? [:]
            var after = have
            for m in members { if let n = pairsAfter[m.uppercased()], after[n.uppercased()] == nil { after[n.uppercased()] = n } }
            guard boardPairClasses[name.uppercased()] == nil || after.count > have.count else { continue }
            changes.append(.init(.differentialPairClass, name, before: have.values.sorted(by: natural).joined(separator: ", "),
                                 after: after.values.sorted(by: natural).joined(separator: ", ")))
        }
        return (changes, addedTargets, changedTargets)
    }
}
