import Foundation

/// The ECO popup's list (eco-view): an apply plan's lines as tagged rows with their state, sectioned by kind or by component,
/// with the summary chips and the counts of "Apply N of M". Built once per plan; the popup only draws it.
public struct EcoChangeList: Sendable, Equatable {
    public enum Tone: Sendable, Equatable { case add, change, remove, info }
    public enum Grouping: String, Sendable, CaseIterable { case kind, component }
    public enum State: Sendable, Equatable {
        case ready, blocked(String), info
        /// Blocked only because another blocked line is: `on` is that line's subject, `reason` its reason.
        case waiting(on: String, reason: String)
    }

    public struct Row: Sendable, Equatable, Identifiable {
        /// The line's index in the plan.
        public let id: Int
        public let line: EcoChange
        public let tag: String
        public let tone: Tone
        /// Board value and schematic value as shown: an added line only new, a removed line only old (nil when it is the subject),
        /// a changed member list only the items removed (old) and added (new); the CSV keeps the full `line.before`/`line.after`.
        public let old, new: String?
        public let state: State
        /// The text under the row: the reason of a blocked line, what a waiting line needs (worded per grouping), a ready line's `EcoChange.note`.
        public internal(set) var note: String?
        /// Blocked or waiting.
        public var isBlocked: Bool { state != .ready && state != .info }
        /// The subject as shown: nil when it equals the new value (a new net), which then carries the text once.
        public var subject: String? { line.subject == new ? nil : line.subject }
        public var isWaiting: Bool { if case .waiting = state { true } else { false } }
    }

    public struct Section: Sendable, Equatable, Identifiable {
        public let title: String
        public let rows: [Row]
        /// The kept section (`pcbOnly*` lines): drawn dimmed, never blocked.
        public let isInfo: Bool
        /// Shown open when the popup opens (by kind: all but Parameters and the kept section).
        public let expanded: Bool
        public var id: String { title }
        public var count: Int { rows.count }
        /// Blocked rows (waiting ones excluded), and waiting rows.
        public var blocked: Int { rows.count(where: { $0.isBlocked && !$0.isWaiting }) }
        public var waiting: Int { rows.count(where: \.isWaiting) }
        /// The header's flag: "N blocked", "M waiting" or both; nil when neither.
        public var flag: String? {
            let parts = [blocked > 0 ? "\(blocked) blocked" : nil, waiting > 0 ? "\(waiting) waiting" : nil].compactMap(\.self)
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
    }

    public let rows: [Row]
    public let byKind: [Section], byComponent: [Section]
    /// Change lines (info lines excluded), ready lines (what the apply commits), and blocked plus waiting lines.
    public let total: Int, applicable: Int, blocked: Int

    public init(_ lines: [EcoChange]) {
        var blockedNets: [String: (net: String, reason: String)] = [:]
        for line in lines where line.kind == .netAdded { if let reason = line.reason { blockedNets[line.subject.uppercased()] = (line.subject, reason) } }
        let rows = lines.enumerated().map { Self.row($0.offset, $0.element, blockedNets: blockedNets) }
        self.rows = rows
        let kindSections: [(String, Set<EcoChange.Kind>)] = [
            ("Nets", [.netAdded, .netRenamed, .netRemoved]), ("Pin connections", [.pinNet]),
            ("Components", [.componentAdded, .componentRemoved, .footprintChanged, .relink]),
            ("Parameters", [.designator, .comment, .componentType, .parameter]), ("Classes", [.netClass, .differentialPair, .differentialPairClass, .componentClass]),
            ("Only on the board (kept)", [.pcbOnlyComponent, .pcbOnlyNet]),
        ]
        byKind = kindSections.compactMap { title, kinds in
            let r = rows.filter { kinds.contains($0.line.kind) }
            let info = title.hasPrefix("Only")
            return r.isEmpty ? nil : Section(title: title, rows: r, isInfo: info, expanded: !info && title != "Parameters")
        }
        var designators: [String: [Row]] = [:], nets: [Row] = [], classes: [Row] = []
        for var row in rows {
            if case let .waiting(net, reason) = row.state { row.note = "Needs the new net \(net): \(reason)" }
            switch row.line.kind {
            case .netAdded, .netRenamed, .netRemoved, .pcbOnlyNet: nets.append(row)
            case .netClass, .differentialPair, .differentialPairClass, .componentClass: classes.append(row)
            default: designators[Self.designator(of: row.line), default: []].append(row)
            }
        }
        byComponent = designators.keys.sorted(by: CompiledProject.natural).map { Section(title: $0, rows: designators[$0]!, isInfo: false, expanded: true) }
            + [("Nets", nets), ("Classes", classes)].compactMap { $0.1.isEmpty ? nil : Section(title: $0.0, rows: $0.1, isInfo: false, expanded: true) }
        total = rows.count(where: { $0.state != .info })
        applicable = rows.count(where: { $0.state == .ready })
        blocked = rows.count(where: \.isBlocked)
    }

    /// The sections of one grouping; `onlyBlocked` keeps blocked and waiting rows and drops the sections left empty.
    public func sections(_ grouping: Grouping, onlyBlocked: Bool = false) -> [Section] {
        let all = grouping == .kind ? byKind : byComponent
        guard onlyBlocked else { return all }
        return all.compactMap { s in
            let r = s.rows.filter(\.isBlocked)
            return r.isEmpty ? nil : Section(title: s.title, rows: r, isInfo: s.isInfo, expanded: s.expanded)
        }
    }

    /// The popup's Export list (owner 2026-11-30): every row in plan order as CSV (RFC 4180, CRLF), header `kind,object,action,old,new,status,message`:
    /// the CLI's kind name (`EcoChange.Kind.rawValue`), the subject, the tag, the board and schematic values, ready / blocked /
    /// waiting / info, and the text under the row (the reason, what a waiting line needs, or a ready line's note).
    public var csv: String {
        func field(_ s: String) -> String { s.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s }
        func status(_ s: State) -> String { switch s { case .ready: "ready"; case .blocked: "blocked"; case .waiting: "waiting"; case .info: "info" } }
        let lines = rows.map { r in
            [r.line.kind.rawValue, r.line.subject, r.tag, r.line.before, r.line.after, status(r.state), r.note ?? ""].map(field).joined(separator: ",")
        }
        return (["kind,object,action,old,new,status,message"] + lines).map { $0 + "\r\n" }.joined()
    }

    /// The designator a component-side line belongs to: before the first `.` of a pin, before the first space of a parameter,
    /// the subject itself otherwise (a designator rename groups under the board designator, its subject).
    static func designator(of line: EcoChange) -> String {
        switch line.kind {
        case .pinNet: String(line.subject.prefix { $0 != "." })
        case .parameter: String(line.subject.prefix { $0 != " " })
        default: line.subject
        }
    }

    /// A blocked line waits on another line when it is a pin line whose new net is the subject (case-insensitive) of a blocked
    /// Net added line (EcoApply: "its Net added line is not applied"); any other blocked line is blocked on its own reason.
    /// ponytail: only the pin-on-new-net dependency; add others when a reason names another line.
    static func state(_ line: EcoChange, blockedNets: [String: (net: String, reason: String)]) -> State {
        if line.kind.isInfo { return .info }
        guard let reason = line.reason else { return .ready }
        if line.kind == .pinNet, let net = blockedNets[line.after.uppercased()] { return .waiting(on: net.net, reason: net.reason) }
        return .blocked(reason)
    }

    static func row(_ index: Int, _ line: EcoChange, blockedNets: [String: (net: String, reason: String)]) -> Row {
        let old = line.before.isEmpty ? nil : line.before, new = line.after.isEmpty ? nil : line.after
        let tag: String, tone: Tone
        var shownOld = old, shownNew = new
        switch line.kind {
        case .netAdded, .componentAdded: (tag, tone) = ("New", .add)
        case .netRenamed: (tag, tone) = ("Rename", .change)
        case .netRemoved, .componentRemoved: (tag, tone) = ("Remove", .remove)
        case .pinNet:
            if old == nil { (tag, tone) = ("Connect", .add) } else if new == nil { (tag, tone) = ("Disconnect", .remove) } else { (tag, tone) = ("Move", .change) }
        case .footprintChanged: (tag, tone) = ("Footprint", .change)
        case .relink: (tag, tone) = ("Relink", .change)
        case .designator: (tag, tone) = ("Designator", .change)
        case .comment: (tag, tone) = ("Comment", .change)
        case .componentType: (tag, tone) = ("Type", .change)
        case .parameter:
            let name = line.subject.drop { $0 != " " }.dropFirst()
            tag = name.caseInsensitiveCompare("Value") == .orderedSame ? "Value" : "Parameter"
            tone = line.drops ? .remove : old == nil ? .add : new == nil ? .remove : .change
        case .differentialPair: (tag, tone) = old == nil ? ("New", .add) : ("Nets", .change)
        case .netClass, .differentialPairClass, .componentClass:
            // The compare's class line: no board class (before empty) or members added (after holds both sides').
            (tag, tone) = old == nil ? ("New", .add) : new == nil ? ("Remove", .remove) : ("Members", .change)
        case .pcbOnlyComponent, .pcbOnlyNet:
            // Kept as it is: the footprint (a component) shown plainly; a net's before is its own name.
            (tag, tone) = ("Kept", .info); shownOld = nil; shownNew = line.kind == .pcbOnlyComponent ? old : nil
        }
        // Owner 2026-12-01: an added line shows only what is added, a removed line only what is removed (never the subject again,
        // struck), a changed list (class members, pair nets) only the items that left (old) and came (new).
        switch tone {
        case .add: shownOld = nil
        case .remove: shownNew = nil; if shownOld == line.subject { shownOld = nil }
        case .change where [EcoChange.Kind.netClass, .differentialPairClass, .componentClass, .differentialPair].contains(line.kind):
            let before = shownOld?.components(separatedBy: ", ") ?? [], after = shownNew?.components(separatedBy: ", ") ?? []
            let gone = before.filter { !after.contains($0) }, came = after.filter { !before.contains($0) }
            shownOld = gone.isEmpty ? nil : gone.joined(separator: ", "); shownNew = came.isEmpty ? nil : came.joined(separator: ", ")
        default: break
        }
        let state = state(line, blockedNets: blockedNets)
        let note: String? = switch state {
        case .blocked(let reason): reason
        case .waiting(let net, _): "Needs \(net) above"
        case .ready: line.note
        case .info: nil
        }
        return Row(id: index, line: line, tag: tag, tone: tone, old: shownOld, new: shownNew, state: state, note: note)
    }
}
