import Foundation
import SwiftiumModel

/// One line of an ECO compare (eco-sync-plan E1): what the schematic changes on the board. `reason` nil means applicable as far
/// as the inputs tell; E2 adds the writer's reasons (save gates) to the lines it cannot apply.
public struct EcoChange: Sendable, Codable, Equatable {
    /// In display order. `pcbOnlyComponent` and `pcbOnlyNet` are info lines (kept by rule 7), never changes.
    public enum Kind: String, Sendable, Codable, CaseIterable, Comparable {
        case componentAdded, componentRemoved, footprintChanged, relink, designator, comment, componentType, parameter
        case netAdded, netRenamed, netRemoved, pinNet, netClass, differentialPair, differentialPairClass, componentClass
        case pcbOnlyComponent, pcbOnlyNet
        public var isInfo: Bool { self == .pcbOnlyComponent || self == .pcbOnlyNet }
        public static func < (a: Kind, b: Kind) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }
    }
    public var kind: Kind
    /// The component designator, `designator.pad`, net name (the PCB name for a rename or removal), `designator parameter`, or
    /// class name.
    public var subject: String
    /// Board value and schematic value; empty when there is none (no net, a new part).
    public var before, after: String
    public var reason: String?
    /// What an applicable line leaves as it is (DF-1550: a re-netted pad's copper kept on the old net); nil for none.
    public var note: String?
    /// A parameter line that drops the parameter (the part has none of that name); otherwise it sets `after`, empty included
    /// (t21-ecoextra: Altium transfers an empty or `*` value as an empty one, R1-R9 Assembly Notes).
    public var drops = false
    public init(_ kind: Kind, _ subject: String, before: String = "", after: String = "", reason: String? = nil) {
        self.kind = kind; self.subject = subject; self.before = before; self.after = after; self.reason = reason
    }
}

/// The schematic-to-PCB compare of a compiled project and the board it is linked to (eco-sync-plan "Matching and the net
/// rules"). Report only: nothing here edits the board.
public struct EcoDiff: Sendable, Codable, Equatable {
    /// By kind, then natural order of subject.
    public var changes: [EcoChange]
    /// eco-place E3 P3: what placing a part needs, by the reference of its Component added line (`parts`) or the PCB designator of
    /// its Footprint changed line (`changedParts`; the two may be equal). Not encoded.
    public var parts: [String: Part] = [:], changedParts: [String: Part] = [:]
    public struct Part: Sendable, Equatable {
        /// Pin designator to the net its pad takes (rule 8: the kept or added net of the pin's schematic net); a pin absent here,
        /// and a pad with no pin, gets no net.
        public var nets: [String: String] = [:]
        /// Component added only: the part's unique-ID path (the new component's SOURCEUNIQUEID), its comment text and its parameters
        /// as the board stores them (`Board.componentParameters`: the transferred ones, `=` stored as `{}`).
        public var uniqueIDPath = "", comment = ""
        public var parameters: [String: String] = [:]
        /// Component added only (t21-ecofirst): the part's Type (`CompiledProject.Component.kind`), which the placed component takes.
        public var kind: PcbComponentKind = .standard
        /// Both kinds: the part's own footprint link, read by the catalog lookup before the by-name search (`ecoCatalog`):
        /// its model's library path (`placedFootprintPath`), the catalog row it was placed from (`placedPart`) and its upper-cased
        /// catalog keys (`placedCatalogKeys`, which name the catalog file).
        public var footprintPath = "", row = PartProjectKey(table: "", designItemID: ""), catalogKeys: [String] = []
        public init() {}
    }
    enum CodingKeys: String, CodingKey { case changes }
    public init(changes: [EcoChange], parts: [String: Part] = [:], changedParts: [String: Part] = [:]) {
        self.changes = changes.sorted(by: Self.order); self.parts = parts; self.changedParts = changedParts
    }
    /// Lines that cannot be applied (info lines excluded).
    public var problems: [EcoChange] { changes.filter { $0.reason != nil && !$0.kind.isInfo } }
    public var counts: [EcoChange.Kind: Int] { changes.reduce(into: [:]) { $0[$1.kind, default: 0] += 1 } }
    /// The reason of a Component added or Footprint changed line whose footprint no library has (EC1).
    public static func notFound(_ name: String) -> String { "Footprint \(name) not found in the project PCB libraries or the catalog" }

    static func order(_ a: EcoChange, _ b: EcoChange) -> Bool {
        if a.kind != b.kind { return a.kind < b.kind }
        if a.subject != b.subject { return CompiledProject.natural(a.subject, b.subject) }
        return a.before != b.before ? CompiledProject.natural(a.before, b.before) : CompiledProject.natural(a.after, b.after)
    }

    /// `project` must be linked to `board` (`project.pcb` built from it, see `CompiledProject.linked(to:)`). `footprints`: names
    /// of the footprints a new or changed part may use (project PcbLibs, catalog); nil when unknown (no "not found" lines).
    public static func compare(_ project: CompiledProject, board: Board, footprints: Set<String>? = nil) -> EcoDiff {
        guard let pcb = project.pcb else { return EcoDiff(changes: []) }
        let match = Match(project, pcb: pcb, board: board)
        var changes = match.components(footprints: footprints.map { Set($0.map { $0.uppercased() }) })
        let (lines, addedNets, changedNets) = match.nets()
        changes += lines + match.componentClasses()
        var parts: [String: Part] = [:], changedParts: [String: Part] = [:]
        for (subject, nets) in addedNets { parts[subject, default: Part()].nets = nets }
        for (subject, nets) in changedNets { changedParts[subject, default: Part()].nets = nets }
        func link(_ c: CompiledProject.Component, _ p: inout Part) { p.footprintPath = c.placedFootprintPath; p.row = c.placedPart; p.catalogKeys = c.placedCatalogKeys }
        let units = Dictionary(grouping: match.added.keys) { match.added[$0]! }
        for (p, subject) in match.added.sorted(by: { $0.key < $1.key }) where parts[subject]?.uniqueIDPath.isEmpty ?? true {
            let part = project.components[p]
            link(part, &parts[subject, default: Part()])
            parts[subject, default: Part()].uniqueIDPath = project.components[Match.sourcePart(units[subject]!, project.components)].uniqueIDPath
            parts[subject]!.comment = part.placedComment.isEmpty ? part.placedFootprint : part.placedComment
            // As the componentType line (B1795): a kind with no Altium type is left at Standard.
            if PcbComponentKind.types.contains(part.kind) { parts[subject]!.kind = part.kind }
            parts[subject]!.parameters = Dictionary(Match.parameters(units[subject]!, project.components).compactMap { name, value in
                Match.transfers(name) ? (name, Match.transferred(value).replacingOccurrences(of: "=", with: "{}")) : nil
            }, uniquingKeysWith: { first, _ in first })
        }
        for (i, c) in pcb.components.enumerated() where match.footprintChanged(i) { link(project.components[match.partsOf[i][0]], &changedParts[c.designator, default: Part()]) }
        return EcoDiff(changes: changes, parts: parts, changedParts: changedParts)
    }
}

extension CompiledProject {
    /// This compile linked to another board of the project (eco-sync-plan: a PcbDoc other than the one the compile linked).
    /// `check` is cleared (it compared the other board).
    public func linked(to pcb: PCBSide) -> CompiledProject {
        var project = self
        project.pcb = pcb; project.check = nil
        for i in project.components.indices { project.components[i].pcbDesignator = nil; project.components[i].pcbUniqueID = nil }
        Self.link(&project.components, &project.nets, pcb)
        return project
    }
}

/// The component match of one compare: PCB component index to its parts, and what the net rules read from the board.
struct Match {
    let project: CompiledProject, pcb: PCBSide, board: Board
    /// Per PCB component (index in `pcb.components`, aligned with `board.components.ids`): its parts (indices in
    /// `project.components`), linked by path or sibling, else by the `unlinkedParts` fallback (`relinked`).
    var partsOf: [[Int]] = [], relinked = Set<Int>()
    /// Relinked components whose match is ambiguous: no relink applies, and the net rules keep their pads (rule 7).
    var ambiguous = Set<Int>()
    /// Part index to its PCB component index.
    var componentOf: [Int: Int] = [:]
    /// PCB components with no part and an empty source link (fiducials, mounting holes): kept, rule 7.
    var pcbOnly = Set<Int>()
    /// Parts with a footprint and no PCB component (Component added), to their line's subject (the first such part's reference).
    var added: [Int: String] = [:]
    let slots: [UInt32]

    init(_ project: CompiledProject, pcb: PCBSide, board: Board) {
        self.project = project; self.pcb = pcb; self.board = board
        slots = board.components.ids.map(\.slot)
        partsOf = Array(repeating: [], count: pcb.components.count)
        var byUniqueID: [String: Int] = [:]
        for (i, c) in pcb.components.enumerated() where !c.uniqueID.isEmpty { byUniqueID[c.uniqueID] = i }
        for (p, part) in project.components.enumerated() { if let id = part.pcbUniqueID, let i = byUniqueID[id] { partsOf[i].append(p) } }
        let fallback = project.unlinkedParts(pcb.components.map { ($0.uniqueID, $0.sourceDesignator, $0.designator) })
        for i in partsOf.indices where partsOf[i].isEmpty && !fallback[i].isEmpty { partsOf[i] = fallback[i]; relinked.insert(i) }
        for (i, parts) in partsOf.enumerated() {
            for p in parts where componentOf[p] == nil { componentOf[p] = i }
            // ponytail: PCB-only by SOURCEUNIQUEID alone: the model fills an absent SOURCEDESIGNATOR with the designator.
            if parts.isEmpty, pcb.components[i].sourceUniqueID.isEmpty { pcbOnly.insert(i) }
        }
        // Fallback parts claimed by several PCB components, or naming two physical parts with one designator.
        var claims: [Int: Int] = [:]
        for i in relinked { for p in partsOf[i] { claims[p, default: 0] += 1 } }
        for i in relinked {
            let designators = partsOf[i].map { project.components[$0].designator.uppercased() }
            if partsOf[i].contains(where: { claims[$0, default: 0] > 1 }) || Set(designators).count < designators.count { ambiguous.insert(i) }
        }
        var subjects: [String: String] = [:]
        for (p, part) in project.components.enumerated() where componentOf[p] == nil && !part.placedFootprint.isEmpty {
            added[p] = subjects[part.reference.uppercased(), default: part.reference]
            subjects[part.reference.uppercased()] = added[p]
        }
    }

    /// Whether PCB component `i` gets a Footprint changed line: its part names another footprint (case-insensitive).
    func footprintChanged(_ i: Int) -> Bool {
        guard let p = partsOf[i].first else { return false }
        let name = project.components[p].placedFootprint
        return !name.isEmpty && pcb.components[i].footprint.caseInsensitiveCompare(name) != .orderedSame
    }

    /// The part whose unique-ID path a PCB component stores as `SOURCEUNIQUEID`: a multi-part component's highest unit
    /// (all 15 on the corpus' Altium-saved boards, e.g. LimeSDR IC1 unit E, IC8 unit M; with unit A's, Altium relinks U1 by designator).
    static func sourcePart(_ ids: [Int], _ parts: [CompiledProject.Component]) -> Int {
        ids.max { parts[$0].designator < parts[$1].designator }!
    }

    /// A part's parameters over all its units, the lowest unit's value first: Altium's Update PCB transfers every unit's
    /// (bunny-brain U1's MFG_NAME01 and MFG_PN01 sit on unit H only).
    static func parameters(_ ids: [Int], _ parts: [CompiledProject.Component]) -> [String: String] {
        var out: [String: String] = [:], seen = Set<String>()
        for p in ids.sorted(by: { parts[$0].designator < parts[$1].designator }) {
            for (name, value) in parts[p].placedParameters.sorted(by: { $0.key < $1.key }) where seen.insert(name.uppercased()).inserted { out[name] = value }
        }
        return out
    }

    /// A schematic parameter value as the board stores it: `*` (Altium's "no value") as empty (Y1 and U1 Parameter 1; the
    /// original bunny-brain board stores them `VALUE=`).
    static func transferred(_ value: String) -> String { value == "*" ? "" : value }

    /// Whether a part parameter is a board parameter (`Board.componentParameters`): not the comment, the part's kind and footprint,
    /// nor vault links (urukul).
    static func transfers(_ name: String) -> Bool {
        let key = name.uppercased()
        return !["COMMENT", "COMPONENT KIND", "FOOTPRINT"].contains(key) && !key.hasPrefix("COMPONENT.")
    }

    /// Component added and removed, relink, designator, comment, footprint and parameter lines, and the PCB-only info lines.
    func components(footprints: Set<String>?) -> [EcoChange] {
        var changes: [EcoChange] = []
        let columns = board.components.columns, parts = project.components
        func footprintReason(_ name: String) -> String? {
            footprints.map { !$0.contains(name.uppercased()) } == true ? EcoDiff.notFound(name) : nil
        }
        for (i, c) in pcb.components.enumerated() {
            let ids = partsOf[i]
            guard let first = ids.first else {
                if pcbOnly.contains(i) { changes.append(.init(.pcbOnlyComponent, c.designator, before: c.footprint)); continue }
                let s = Int(slots[i])
                changes.append(.init(.componentRemoved, c.designator, before: c.footprint, reason: columns.locked[s] ? "Component is locked" : nil))
                continue
            }
            let part = parts[first]
            if relinked.contains(i) {
                changes.append(.init(.relink, c.designator, before: c.sourceUniqueID, after: parts[Self.sourcePart(ids, parts)].uniqueIDPath,
                                     reason: ambiguous.contains(i) ?"Ambiguous match: \(c.designator) names several parts" : nil))
            }
            if c.designator != part.reference { changes.append(.init(.designator, c.designator, before: c.designator, after: part.reference)) }
            // An empty schematic comment never matches: the board keeps the footprint name there.
            if !part.placedComment.isEmpty, c.comment != part.placedComment { changes.append(.init(.comment, c.designator, before: c.comment, after: part.placedComment)) }
            // B1795: the schematic Type is carried to the footprint; a combination either side maps to no type is left alone.
            if case let kind = columns.kind[Int(slots[i])], kind != part.kind,
               PcbComponentKind.types.contains(kind), PcbComponentKind.types.contains(part.kind) {
                changes.append(.init(.componentType, c.designator, before: kind.name, after: part.kind.name))
            }
            if footprintChanged(i) {
                changes.append(.init(.footprintChanged, c.designator, before: c.footprint, after: part.placedFootprint, reason: footprintReason(part.placedFootprint)))
            }
            changes += parameters(c.designator, schematic: Self.parameters(ids, parts), board: board.componentParameters[slots[i]] ?? [:])
        }
        // A part with a footprint and no PCB component: one line per physical designator. Footprint-less parts are BOM-only.
        var added = Set<String>()
        for (p, part) in parts.enumerated() where componentOf[p] == nil && !part.placedFootprint.isEmpty && added.insert(part.reference.uppercased()).inserted {
            changes.append(.init(.componentAdded, part.reference, after: part.placedFootprint, reason: footprintReason(part.placedFootprint)))
        }
        return changes
    }

    /// DF-1430: the component classes the compile generates against the board's, by name case-insensitively: a missing one, or one
    /// whose members differ from the compile's (physical designators: a matched part's designator after the ECO). `after` is the
    /// whole membership: members the compile does not give are removed, as Altium's ECO does for a generated class. Board-only and
    /// built-in classes are never touched. Parts not on the board (no footprint) are members too, as Altium saves them
    /// (azure JP1-JP4, ti ACC1). A board member naming neither a board component nor a part (DM3370's stale `2`) names nothing: it
    /// stays and is not compared (unconfirmed).
    func componentClasses() -> [EcoChange] {
        guard !project.componentClasses.isEmpty else { return [] }
        var rows: [String: PcbClasses.Class] = [:]
        for c in board.classes.componentClasses where rows[c.name.uppercased()] == nil { rows[c.name.uppercased()] = c }
        let known = Set(pcb.components.map { $0.designator.uppercased() } + project.components.map { $0.reference.uppercased() })
        var changes: [EcoChange] = []
        for (name, wanted) in project.componentClasses {
            let row = rows[name.uppercased()]
            let members = Dictionary((row?.members ?? []).map { ($0.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
            let dangling = members.filter { !known.contains($0.key) }.values
            guard row?.builtIn != true, row == nil || Set(members.keys).subtracting(dangling.map { $0.uppercased() }) != Set(wanted.map { $0.uppercased() }) else { continue }
            changes.append(.init(.componentClass, name, before: members.values.sorted(by: CompiledProject.natural).joined(separator: ", "),
                                 after: (wanted + dangling).sorted(by: CompiledProject.natural).joined(separator: ", ")))
        }
        return changes
    }

    /// Parameters the part adds, changes or drops against the board's PrimitiveParameters, by name case-insensitively. The
    /// comment has its own line.
    /// ponytail: a component with no board parameters is skipped (openrex: none transferred, as Altium's comparator options
    /// allow); read the PrjPcb comparator options if a project needs them added.
    func parameters(_ designator: String, schematic: [String: String], board: [String: String]) -> [EcoChange] {
        guard !board.isEmpty else { return [] }
        // Not parameters on the board: the comment, the part's kind and footprint, vault links (urukul).
        func keyed(_ values: [String: String], unescape: Bool) -> [String: (name: String, value: String)] {
            Dictionary(values.compactMap { name, value in
                let key = name.uppercased()
                guard Self.transfers(name) else { return nil }
                // ponytail: PrimitiveParameters stores `=` in a value as `{}` and the model keeps it raw; unescape it in the model
                // if another reader needs it.
                return (key, (name, unescape ? value.replacingOccurrences(of: "{}", with: "=") : Self.transferred(value)))
            }, uniquingKeysWith: { first, _ in first })
        }
        let s = keyed(schematic, unescape: false), b = keyed(board, unescape: true)
        var changes: [EcoChange] = []
        // t21-ecoextra: an empty value is a value (Altium adds `Assembly Notes` empty); absent and empty differ.
        for key in Set(s.keys).union(b.keys) where s[key]?.value != b[key]?.value {
            var line = EcoChange(.parameter, designator + " " + (s[key]?.name ?? b[key]!.name), before: b[key]?.value ?? "", after: s[key]?.value ?? "")
            line.drops = s[key] == nil
            changes.append(line)
        }
        return changes
    }
}
