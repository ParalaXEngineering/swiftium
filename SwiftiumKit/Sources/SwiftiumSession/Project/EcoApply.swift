import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel

/// The ECO apply plan of one board version (eco-sync-plan E2): every line of the compare, each applicable one with reason nil
/// and its change in `delta`, the others with the reason it cannot be applied. `delta` is one `BoardDelta` evaluate's check
/// passes on `version` (`ProjectSession.ecoEvaluate`), committed by `ProjectSession.ecoApply` as one transaction (one undo step).
public struct EcoPlan: Sendable {
    public var lines: [EcoChange]
    public var delta: BoardDelta
    /// The board (`ProjectSession.pcbEditor(at:)`) and the version the plan was made on.
    public var pcb: String
    public var version: VersionToken
    /// What evaluate planned the placement lines with, kept for the re-plan (`ecoApply`).
    var parts: [String: EcoDiff.Part] = [:], changedParts: [String: EcoDiff.Part] = [:]
    var footprints = EcoFootprints()
    /// Lines that cannot be applied (info lines excluded).
    public var problems: [EcoChange] { lines.filter { $0.reason != nil && !$0.kind.isInfo } }
    /// Lines the delta applies, by kind.
    public var applied: [EcoChange.Kind: Int] { lines.reduce(into: [:]) { if $1.reason == nil && !$1.kind.isInfo { $0[$1.kind, default: 0] += 1 } } }
}

/// `ProjectSession.ecoApply`'s commit check refused what evaluate passed (a refusal only the full writer check finds): nothing
/// was committed; `plan` is the plan made again on the same version with the writer check, its new problem lines included.
public struct EcoReplanned: Error, Sendable {
    public var plan: EcoPlan
    public var reason: String
}

extension ProjectSession {
    /// The popup's evaluation (EC6): the compare (`ecoDiff`), then each applicable line turned into the plan's delta and checked,
    /// off the actor. Nothing is changed. DF-1435: by default without the writer's commit check (`PcbDocument.ecoCheck`: its ECO
    /// rules and side streams, under 300 ms on ti in Release); `writerCheck` runs the commit check on each attempt (the CLI).
    /// `extraFootprints` (upper-cased name to footprint; the `eco-scratch` check's footprints cut from the project's own board) serve
    /// the names no project or installed PcbLib or catalog has, after them: a name they find or call ambiguous keeps that answer.
    public func ecoEvaluate(pcb path: String? = nil, writerCheck: Bool = false, extraFootprints: [String: (name: String, board: Board)] = [:]) async throws -> EcoPlan {
        var (compared, path, version, catalog) = try await ecoCompare(pcb: path)
        let document = version.document
        for (i, c) in compared.changes.enumerated() where (c.kind == .componentAdded || c.kind == .footprintChanged) && c.reason == EcoDiff.notFound(c.after)
            && extraFootprints[c.after.uppercased()] != nil { compared.changes[i].reason = nil }
        var footprints = try await ecoFootprints(compared, gate: document.savesEcoPlacementsAtOpen, catalog: catalog)
        for (key, f) in extraFootprints where footprints.found[key] == nil && footprints.missing[key] == nil { footprints.found[key] = f }
        let diff = compared, found = footprints
        let (lines, delta) = try await cancellableDetached(priority: .utility) { EcoApply.plan(diff, document, writerCheck: writerCheck, footprints: found) }
        return EcoPlan(lines: lines, delta: delta, pcb: path, version: version.token, parts: diff.parts, changedParts: diff.changedParts, footprints: found)
    }

    /// The plan made again on `document` with the writer check, from the lines and the placement inputs of `plan`.
    static func replan(_ plan: EcoPlan, _ document: PcbDocument) -> EcoPlan {
        let diff = EcoDiff(changes: plan.lines, parts: plan.parts, changedParts: plan.changedParts)
        let (lines, delta) = EcoApply.plan(diff, document, writerCheck: true, footprints: plan.footprints)
        var next = plan
        next.lines = lines; next.delta = delta
        return next
    }

    /// Commits `plan.delta` on its board as one transaction ("Update PCB", one undo step) through the full commit check. Refused
    /// when the board moved past `plan.version` (`CommandError.staleVersion`: evaluate again). When the commit check refuses
    /// a delta evaluate passed, the plan is made again with the writer check (the group and line retry) and thrown as
    /// `EcoReplanned`, for the popup to show; a refusal the re-plan does not change is thrown as is.
    public func ecoApply(_ plan: EcoPlan, as lease: ControlLease? = nil) async throws -> TransactionResult {
        guard !plan.delta.isEmpty else { throw CommandError.invalidArgument("Nothing to apply") }
        let editor = try await pcbEditor(at: plan.pcb)
        do { return try await editor.apply([.delta(plan.delta)], base: plan.version, label: "Update PCB", as: lease) }
        catch let CommandError.refused(reason) {
            let current = await editor.current
            guard current.token == plan.version else { throw CommandError.staleVersion(base: plan.version, current: current.token) }
            let document = current.document
            let next = try await cancellableDetached(priority: .utility) { Self.replan(plan, document) }
            guard next.delta != plan.delta else { throw CommandError.refused(reason: reason) }
            throw EcoReplanned(plan: next, reason: reason)
        }
    }
}

/// ECO lines to one `BoardDelta` (eco-sync-plan "Module placement"): the whole delta checked first; when the commit check
/// refuses it, kind group by group, a refusing group line by line, each refusal becoming that line's reason. Every step adds to
/// what passed so far, so the final delta passes as a whole.
enum EcoApply {
    /// A Component removed line while `savesComponentRemovals` was off at open.
    static let componentRemovalRefusal = "Removing a component is not saved on this board."
    /// The writer refuses a save whose Components6 both removes and appends since the open (`placedWithRemovalRefusal`): removals
    /// win, so a Component added line waits while a removal applies or stands, and a removal waits while a placement stands.
    /// Neither stands while `savesComponentRemoveAndPlace` was on at open (save-base).
    static let placementWithRemovalRefusal = "Removing and placing components in one save is not saved yet: apply and save the removals, then update the PCB again."
    static let removalWithPlacementRefusal = "Placing and removing components in one save is not saved yet: save the placed components, then update the PCB again."
    /// The order groups are tried in: a line may depend on the groups before it (a pin on a renamed or added net).
    static let groups: [[EcoChange.Kind]] = [[.netRenamed], [.netAdded], [.netRemoved], [.pinNet], [.componentRemoved], [.componentAdded, .footprintChanged], [.relink],
                                             [.designator], [.comment], [.componentType], [.parameter], [.netClass], [.differentialPair], [.differentialPairClass], [.componentClass]]

    static func plan(_ diff: EcoDiff, _ document: PcbDocument, writerCheck: Bool = true, footprints: EcoFootprints = .init()) -> (lines: [EcoChange], delta: BoardDelta) {
        var lines = diff.changes
        let candidates = lines.indices.filter { lines[$0].reason == nil && !lines[$0].kind.isInfo }
        guard !candidates.isEmpty else { return (lines, BoardDelta()) }
        var context = Context(document.board, removing: candidates.compactMap { lines[$0].kind == .netRemoved ? lines[$0].subject : nil },
                              pins: candidates.compactMap { lines[$0].kind == .pinNet ? lines[$0].subject : nil })
        prescreen(&lines, candidates, context, document)
        context.placement = placement(&lines, candidates, diff, document, footprints, context)
        var kept: [Int] = [], delta = BoardDelta(), notes: [Int: String] = [:]
        /// `more` joins the kept lines when the delta of all passes; a line that does not resolve gets its reason. Returns the refusal.
        func attempt(_ more: [Int]) -> String? {
            let (next, unresolved, nextNotes) = context.delta(for: (kept + more).map { ($0, lines[$0]) })
            if let k = kept.first(where: { unresolved[$0] != nil }) { return unresolved[k] }
            for (i, why) in unresolved { lines[i].reason = why }
            let resolved = more.filter { unresolved[$0] == nil }
            guard !resolved.isEmpty else { return nil }
            if let why = check(next, document, writer: writerCheck) { return why }
            kept += resolved; delta = next; notes = nextNotes
            return nil
        }
        let open = candidates.filter { lines[$0].reason == nil }
        if !open.isEmpty, attempt(open) != nil {
            for kinds in groups {
                let group = candidates.filter { kinds.contains(lines[$0].kind) && lines[$0].reason == nil }
                guard !group.isEmpty, attempt(group) != nil else { continue }
                // A component's parameter lines are one set in the delta (`componentParameters`): retried together, one reason.
                var units: [[Int]] = [], bySlot: [UInt32: Int] = [:]
                for i in group where lines[i].reason == nil {
                    if lines[i].kind == .parameter, let slot = try? context.component(lines[i].subject, separator: " ").slot {
                        if let u = bySlot[slot] { units[u].append(i) } else { bySlot[slot] = units.count; units.append([i]) }
                    } else { units.append([i]) }
                }
                // The whole group just refused: its halves.
                let half = units.count / 2
                for part in [units[..<half], units[half...]] {
                    halving(part, { attempt($0.count > 1 ? $0.filter { lines[$0].reason == nil } : $0) }) { unit, why in
                        for i in unit where lines[i].reason == nil { lines[i].reason = why }
                    }
                }
            }
        }
        // A re-plan's lines carry the last plan's notes.
        for i in candidates { lines[i].note = lines[i].reason == nil ? notes[i] : nil }
        return (lines, delta)
    }

    /// B1924: retried units in order, halved: a passing run is kept in one check (`attempt` nil), a refusing one halved again down
    /// to one unit, which is `refused` with its reason. k refusing units among n cost about 2k log n checks, not n (einsy's 416
    /// placements with the writer check: over 10 minutes in Debug line by line).
    static func halving(_ units: ArraySlice<[Int]>, _ attempt: ([Int]) -> String?, _ refused: ([Int], String) -> Void) {
        guard units.count > 1 else {
            if let unit = units.first, let why = attempt(unit) { refused(unit, why) }
            return
        }
        guard attempt(Array(units.joined())) != nil else { return }
        let half = units.startIndex + units.count / 2
        halving(units[..<half], attempt, refused); halving(units[half...], attempt, refused)
    }

    /// DF-1435: the writer refusals that need no writer check, given to their lines before the first attempt so the whole delta
    /// usually passes in one check: with the gate off every gated line (`PcbDocument.ecoEdits`), a component's parameter lines
    /// when its groups refuse (`parameterGroupRefusals`), a renamed or removed net a rule or a by-name place names
    /// (`netReferenceRefusal(net:)`), a removed net a `Connections6` line names (`connectionLineRefusals`), a removal with its gate off or on a board whose side streams refuse every removal
    /// (`componentRemovalStreamRefusal`), a removal and a placement in one save (`componentRecordChanges`).
    /// The group and line retry stays for the rest.
    static func prescreen(_ lines: inout [EcoChange], _ candidates: [Int], _ context: Context, _ document: PcbDocument) {
        let board = context.board, gate = document.savesEcoChangesAtOpen, records = document.componentRecordChanges
        // save-base: with `savesComponentRemoveAndPlace` on at open one save holds both kinds, so neither waits.
        let both = document.savesComponentRemoveAndPlaceAtOpen
        var groups: [UInt32: String]?, namedByName: [String: String]?, streams: String??, removing = records.removes
        // B1920: a removed net leaves its net classes in the delta (`Context.delta`); a differential pair naming it still refuses.
        var pairsOnly = board.classes; pairsOnly.netClasses = []
        let renamedTo = Set(candidates.filter { lines[$0].kind == .netRenamed }.map { lines[$0].after.lowercased() })
        for i in candidates {
            let c = lines[i]
            switch c.kind {
            case .netAdded, .netClass, .differentialPair, .differentialPairClass, .componentClass: if !gate { lines[i].reason = PcbDocument.ecoChangeRefusal }
            case .netRemoved, .netRenamed:
                if !gate, c.kind == .netRemoved || c.subject.utf8.count != c.after.utf8.count { lines[i].reason = PcbDocument.ecoChangeRefusal; continue }
                if namedByName == nil { namedByName = document.netsNamedByName }
                lines[i].reason = document.netReferenceRefusal(net: c.subject, gone: !renamedTo.contains(c.subject.lowercased()),
                                                               classes: c.kind == .netRemoved ? pairsOnly : nil, namedByName: namedByName!)
                // DF-1432: a Connections6 line naming the removed net (the writer's net renumber refuses it).
                if lines[i].reason == nil, c.kind == .netRemoved, let slot = context.nets[c.subject.uppercased()] {
                    lines[i].reason = document.connectionLineRefusals[Int(slot)]
                }
            case .parameter:
                if !gate { lines[i].reason = PcbDocument.ecoChangeRefusal; continue }
                guard let slot = try? context.component(c.subject, separator: " ").slot else { continue }
                if groups == nil { groups = document.parameterGroupRefusals }
                lines[i].reason = groups![slot]
            case .relink:
                guard !gate, let slot = try? context.component(c.subject).slot, let row = board.components[ComponentID(board.document, slot)!] else { continue }
                if row.sourceUniqueID.utf8.count != c.after.utf8.count { lines[i].reason = PcbDocument.ecoChangeRefusal }
            case .componentRemoved:
                if !document.savesComponentRemovalsAtOpen { lines[i].reason = componentRemovalRefusal; continue }
                if streams == nil { streams = .some(document.componentRemovalStreamRefusal) }
                if let why = streams! { lines[i].reason = why }
                else if records.appends, !both { lines[i].reason = removalWithPlacementRefusal }
                else if (try? context.component(c.subject)) != nil { removing = true }
            default: break
            }
        }
        // With the placement gate off, `placement` gives the Component added lines its own reason.
        guard removing, !both, document.savesEcoPlacementsAtOpen else { return }
        for i in candidates where lines[i].kind == .componentAdded && lines[i].reason == nil { lines[i].reason = placementWithRemovalRefusal }
    }

    /// The commit check of `PcbEdit.delta` (`refusal`, `applied`, `PcbConstraintArchive.checked`), its reason as the writer says it;
    /// without `writer`, `PcbDocument.ecoCheck` in place of the writer's check (evaluate, DF-1435).
    static func check(_ delta: BoardDelta, _ document: PcbDocument, writer: Bool = true) -> String? {
        if let why = delta.refusal(in: document) { return why }
        do {
            var next = document
            next.board = try delta.applied(to: document.board).board
            if writer { try PcbConstraintArchive.checked(next) } else { try next.ecoCheck() }
            return nil
        } catch {
            switch error {
            case let PcbWriteError.unsupported(why), let CommandError.invalidArgument(why), let CommandError.refused(reason: why): return why
            default: return String(describing: error)
            }
        }
    }

    struct Unresolved: Error { let reason: String }

    /// What the lines name on one board, read once: components by designator, their pads, designator and comment texts, live
    /// nets by name, for the nets the compare removes, the rows naming them (or why their copper cannot go no-net), and for the
    /// pads of the pin lines, the copper of their net they reach (DF-1550).
    struct Context {
        let board: Board
        var components: [String: [UInt32]] = [:]
        var pads: [UInt32: [String: [UInt32]]] = [:]
        var designatorText: [UInt32: UInt32] = [:], commentText: [UInt32: UInt32] = [:]
        var nets: [String: UInt32] = [:]
        var rows: [UInt32: [PrimitiveRef]] = [:], blocked: [UInt32: String] = [:]
        var islands: [UInt32: PCBCopperConnectivity.Island] = [:]
        /// eco-place E3 P3: the placement lines' components and footprint changes (`EcoApply+Place`).
        var placement: Placement?

        init(_ board: Board, removing: [String], pins: [String] = []) {
            self.board = board
            for id in board.components.ids { components[board.components[id]!.designator, default: []].append(id.slot) }
            let p = board.pads.columns
            for s in 0..<board.pads.slotCount where board.pads.isLive(s) && p.header.component[s] != .max {
                pads[p.header.component[s], default: [:]][p.designator[s], default: []].append(UInt32(s))
            }
            let t = board.texts.columns
            for s in 0..<board.texts.slotCount where board.texts.isLive(s) && t.header.component[s] != .max {
                if t.isDesignator[s] { designatorText[t.header.component[s]] = UInt32(s) }
                if t.isComment[s] { commentText[t.header.component[s]] = UInt32(s) }
            }
            for id in board.nets.ids { nets[board.nets[id]!.name.uppercased()] = id.slot }
            let pinPads = pins.flatMap { subject in (try? component(subject, separator: ".")).flatMap { pads[$0.slot]?[$0.rest] } ?? [] }
            islands = PCBCopperConnectivity.islands(ofPads: pinPads, in: board)
            let removed = Set(removing.compactMap { nets[$0.uppercased()] })
            guard !removed.isEmpty else { return }
            // One scan of every net column for the removed nets (EC3: their copper goes no-net in the same delta).
            for kind in PrimitiveKind.allCases {
                let table = board.primitiveTables[Int(kind.rawValue)].table, h = table.header
                for s in 0..<table.slotCount where table.isLive(s) && removed.contains(h.net[s]) {
                    let net = h.net[s]
                    if kind == .bodies || kind == .shapeBasedRegions { blocked[net] = "A \(kind.name) on this net cannot be set to no net yet" }
                    else if h.polygon[s] != .max { blocked[net] = "A polygon pour uses this net: re-net or remove it outside Swiftium first" }
                    else { rows[net, default: []].append(PrimitiveRef(kind, UInt32(s))) }
                }
            }
            for id in board.polygons.ids {
                if let net = board.polygons[id]!.net, removed.contains(net.slot) { blocked[net.slot] = "\(id) uses this net: re-net or remove it outside Swiftium first" }
            }
        }

        /// The component a subject starts with (`designator`, `designator<separator>rest`: the longest designator that fits).
        func component(_ subject: String, separator: Character? = nil) throws -> (slot: UInt32, rest: String) {
            var found: (String, String)?
            if separator == nil { found = (subject, "") }
            else { for i in subject.indices where subject[i] == separator && components[String(subject[..<i])] != nil { found = (String(subject[..<i]), String(subject[subject.index(after: i)...])) } }
            guard let (designator, rest) = found, let slots = components[designator] else { throw Unresolved(reason: "No component \(subject) on the board") }
            guard slots.count == 1 else { throw Unresolved(reason: "Several components are named \(designator)") }
            return (slots[0], rest)
        }

        func net(_ ref: PrimitiveRef, _ net: NetID?, in d: BoardDelta) -> LibraryPrimitive {
            var row = d.changed[ref] ?? BoardDelta.row(ref, in: board)!
            row.boardHeader?.net = net
            return row
        }

        /// The delta of `items` (index, line), the lines it could not resolve with their reasons, and the notes of the lines it
        /// applies (`EcoChange.note`).
        func delta(for items: [(Int, EcoChange)]) -> (BoardDelta, [Int: String], [Int: String]) {
            var d = BoardDelta(), bad: [Int: String] = [:], names = nets, renamed: [String: String] = [:], moved: [(Int, NetID?, [UInt32])] = []
            d.ecoFields = true
            let doc = board.document
            func each(_ kind: EcoChange.Kind, _ body: (EcoChange) throws -> Void) {
                for (i, c) in items where c.kind == kind {
                    do { try body(c) } catch let e as Unresolved { bad[i] = e.reason } catch { bad[i] = String(describing: error) }
                }
            }
            // Nets: renames (swaps legal: final names only), adds (slot `slotCount + i`), removals with their copper no-net.
            each(.netRenamed) { c in
                guard let s = nets[c.subject.uppercased()] else { throw Unresolved(reason: "No net \(c.subject) on the board") }
                d.renamedNets[s] = c.after; renamed[c.subject.uppercased()] = c.after
            }
            for old in renamed.keys { names[old] = nil }
            for (s, name) in d.renamedNets { names[name.uppercased()] = s }
            each(.netAdded) { c in
                guard names[c.after.uppercased()] == nil else { throw Unresolved(reason: "Net \(c.after) is already on the board") }
                names[c.after.uppercased()] = UInt32(board.nets.slotCount + d.addedNets.count)
                d.addedNets.append(c.after)
            }
            var removedNames: [(Int, String)] = []
            for (i, c) in items where c.kind == .netRemoved {
                guard let s = nets[c.subject.uppercased()], names[c.subject.uppercased()] == s else { bad[i] = "No net \(c.subject) on the board"; continue }
                if let why = blocked[s] { bad[i] = why; continue }
                d.removedNets.insert(s); names[c.subject.uppercased()] = nil; removedNames.append((i, c.subject.uppercased()))
                for ref in rows[s] ?? [] { d.changed[ref] = net(ref, nil, in: d) }
            }
            for (i, c) in items where c.kind == .pinNet {
                do {
                    let (slot, pad) = try component(c.subject, separator: ".")
                    guard let refs = pads[slot]?[pad] else { throw Unresolved(reason: "Pad not in footprint") }
                    var target: NetID?
                    if !c.after.isEmpty {
                        guard let s = names[c.after.uppercased()] else { throw Unresolved(reason: "Net \(c.after) is not on the board (its Net added line is not applied)") }
                        target = NetID(doc, s)
                    }
                    for s in refs { let ref = PrimitiveRef(.pads, s); d.changed[ref] = net(ref, target, in: d) }
                    moved.append((i, target, refs))
                } catch let e as Unresolved { bad[i] = e.reason } catch { bad[i] = String(describing: error) }
            }
            place(items, &d, &bad, names)
            // Component removed lines: each component with every row it owns, one scan for all; row edits of those rows dropped
            // (a removed net's rows hold the component's pads). Its component class memberships stay, as the canvas Delete.
            var gone: Set<UInt32> = []
            each(.componentRemoved) { c in gone.insert(try component(c.subject).slot) }
            if !gone.isEmpty {
                let owned = BoardDelta.rows(ofComponents: gone, in: board)
                for ref in owned { d.changed[ref] = nil }
                d.removed.formUnion(owned); d.removedComponents.formUnion(gone)
            }
            var notes = renetCopper(moved, &d)
            // Components: Components6 rows, their designator and comment texts, parameters.
            func componentRow(_ slot: UInt32) -> Component { d.changedComponents[slot] ?? board.components[ComponentID(doc, slot)!]! }
            func text(_ slot: UInt32, _ value: String) {
                let ref = PrimitiveRef(.texts, slot)
                guard case var .text(t)? = d.changed[ref] ?? BoardDelta.row(ref, in: board) else { return }
                t.text = value; d.changed[ref] = .text(t)
            }
            each(.relink) { c in
                let slot = try component(c.subject).slot
                var row = componentRow(slot); row.sourceUniqueID = c.after; d.changedComponents[slot] = row
            }
            each(.designator) { c in
                let slot = try component(c.subject).slot
                var row = componentRow(slot); row.designator = c.after
                // The physical designator is the owned designator text, else SOURCEDESIGNATOR (`Board.designatorTexts`).
                if let s = designatorText[slot] { text(s, c.after) } else { row.sourceDesignator = c.after }
                d.changedComponents[slot] = row
            }
            each(.comment) { c in
                let slot = try component(c.subject).slot
                guard let s = commentText[slot] else { throw Unresolved(reason: "The component has no comment text; adding one comes with E3") }
                text(s, c.after)
            }
            each(.componentType) { c in
                let slot = try component(c.subject).slot
                guard let kind = PcbComponentKind.types.first(where: { $0.name == c.after }) else { throw Unresolved(reason: "Unknown component type \(c.after)") }
                var row = componentRow(slot); row.kind = kind; d.changedComponents[slot] = row
            }
            each(.parameter) { c in
                let (slot, name) = try component(c.subject, separator: " ")
                var parameters = d.componentParameters[slot] ?? board.componentParameters[slot] ?? [:]
                let key = parameters.keys.first { $0.caseInsensitiveCompare(name) == .orderedSame } ?? name
                // PrimitiveParameters stores `=` in a value as `{}`, which the model keeps raw (`EcoDiff` unescapes it to compare).
                parameters[key] = c.drops ? nil : c.after.replacingOccurrences(of: "=", with: "{}")
                d.componentParameters[slot] = parameters
            }
            // Classes: renamed members and pair nets rewritten, then the class lines (net class members only added: the compare's
            // `after` holds the board's members and the schematic's; a component class line's `after` is its whole membership,
            // DF-1430: members it lacks are dropped, kept ones keep their order).
            var classes = d.classes ?? board.classes
            func rename(_ n: String) -> String { renamed[n.uppercased()] ?? n }
            if !renamed.isEmpty {
                for i in classes.netClasses.indices { classes.netClasses[i].members = classes.netClasses[i].members.map(rename) }
                for i in classes.differentialPairs.indices {
                    classes.differentialPairs[i].positiveNet = rename(classes.differentialPairs[i].positiveNet)
                    classes.differentialPairs[i].negativeNet = rename(classes.differentialPairs[i].negativeNet)
                }
            }
            func classLine(_ list: WritableKeyPath<PcbClasses, [PcbClasses.Class]>, kind: String) -> (EcoChange) throws -> Void {
                { c in
                    // ponytail: members split on ", " (the compare joins them so); a member name holding ", " breaks it.
                    var members = c.after.isEmpty ? [] : c.after.components(separatedBy: ", ")
                    if kind == "6" {
                        // A pair class names only pairs the board holds once the pair lines applied (a refused pair line adds none).
                        let held = Set(classes.differentialPairs.map { $0.name.uppercased() })
                        let wanted = members
                        members = members.filter { held.contains($0.uppercased()) }
                        if members.isEmpty, !wanted.isEmpty { throw Unresolved(reason: "Its differential pair \(wanted[0]) is not on the board") }
                    }
                    if let i = classes[keyPath: list].firstIndex(where: { $0.name.caseInsensitiveCompare(c.subject) == .orderedSame }) {
                        guard !classes[keyPath: list][i].builtIn else { throw Unresolved(reason: "\(c.subject) is a built-in class") }
                        if kind == "1" {
                            let wanted = Set(members.map { $0.uppercased() })
                            classes[keyPath: list][i].members.removeAll { !wanted.contains($0.uppercased()) }
                        }
                        let have = Set(classes[keyPath: list][i].members.map { $0.uppercased() })
                        classes[keyPath: list][i].members += members.filter { !have.contains($0.uppercased()) }
                    } else {
                        let ids = Set((classes.netClasses + classes.componentClasses + classes.differentialPairClasses).compactMap(\.uniqueID))
                        classes[keyPath: list].append(.init(name: c.subject, members: members, uniqueID: PcbClasses.uniqueID(forNewClass: c.subject, kind: kind, avoiding: ids)))
                    }
                }
            }
            each(.netClass, classLine(\.netClasses, kind: "0"))
            // t21-ecoextra: a sheet's differential pair (its `after` "P, N") no board pair holds; then its pair class lines.
            each(.differentialPair) { c in
                // ponytail: the nets split on ", " (the compare joins them so); a net name holding ", " breaks it.
                let nets = c.after.components(separatedBy: ", ")
                guard nets.count == 2 else { throw Unresolved(reason: "Differential pair \(c.subject) needs two nets") }
                let ids = Set(classes.differentialPairs.compactMap(\.uniqueID))
                classes.differentialPairs.append(.init(name: c.subject, positiveNet: nets[0], negativeNet: nets[1],
                                                       uniqueID: PcbClasses.uniqueID(forNewClass: c.subject, kind: "Pair", avoiding: ids)))
            }
            each(.differentialPairClass, classLine(\.differentialPairClasses, kind: "6"))
            each(.componentClass, classLine(\.componentClasses, kind: "1"))
            // B1920: a removed net leaves every net class naming it (after the class lines, which may list it), as Altium's
            // Update PCB; an emptied class stays (Altium keeps a class record with no member: every corpus board's All Nets).
            for (i, name) in removedNames {
                var left: [String] = []
                for k in classes.netClasses.indices where classes.netClasses[k].members.contains(where: { $0.uppercased() == name }) {
                    classes.netClasses[k].members.removeAll { $0.uppercased() == name }
                    left.append(classes.netClasses[k].name)
                }
                if !left.isEmpty { notes[i] = "Leaves net class " + left.joined(separator: ", ") }
            }
            if classes != board.classes { d.classes = classes }
            return (d, bad, notes)
        }

        /// DF-1550 (owner): the free copper a moved pad reaches on its old net (`islands`) follows it onto its new net,
        /// unless that copper also reaches a pad the delta leaves on another net (removed or placed ones too), a pour, footprint
        /// copper, a region or a plane of the old net, or a contact is uncertain: then all of it stays (goes no-net with a removed
        /// old net), and the line gets a note; a pad whose shape cannot be read gets a note too. Run after every pad edit.
        func renetCopper(_ moved: [(Int, NetID?, [UInt32])], _ d: inout BoardDelta) -> [Int: String] {
            var notes: [Int: String] = [:]
            let header = board.pads.columns.header
            func net(of pad: PrimitiveRef) -> NetID? {
                d.changed[pad].map { $0.boardHeader?.net } ?? NetID(board.document, header.net[Int(pad.slot)])
            }
            func name(_ ref: PrimitiveRef) -> String {
                let s = Int(ref.slot)
                guard ref.kind == .pads else {
                    if board.primitiveTables[Int(ref.kind.rawValue)].table.header.polygon[s] != .max { return "a pour" }
                    return [.tracks: "a track", .arcs: "an arc", .vias: "a via", .fills: "a fill"][ref.kind] ?? "a region"
                }
                let number = board.pads.columns.designator[s]
                return ComponentID(board.document, header.component[s]).flatMap { board.components[$0]?.designator }.map { $0 + "." + number } ?? "pad " + number
            }
            func list(_ refs: [PrimitiveRef]) -> String { Set(refs.map(name)).sorted(by: CompiledProject.natural).prefix(3).joined(separator: ", ") }
            for (i, target, refs) in moved where refs.allSatisfy({ !d.removed.contains(PrimitiveRef(.pads, $0)) }) {
                let found = refs.compactMap { islands[$0] }
                if found.contains(where: \.unread) { notes[i] = "Copper not checked: pad shape unreadable"; continue }
                let copper = found.reduce(into: Set<PrimitiveRef>()) { $0.formUnion($1.copper) }
                let unsure = found.flatMap(\.uncertain)
                guard !copper.isEmpty || !unsure.isEmpty else { continue }
                let others = found.flatMap(\.pads).filter { d.removed.contains($0) || net(of: $0) != target }
                if !others.isEmpty || found.contains(where: \.keeps) {
                    let slot = header.net[Int(refs[0])], old = NetID(board.document, slot).flatMap { board.nets[$0]?.name } ?? "its net"
                    let fate = d.removedNets.contains(slot) ? "go to no net" : "stay on \(old)"
                    let why = !others.isEmpty ? "they also reach \(list(others)) on \(old)"
                        : !unsure.isEmpty ? "uncertain contact with \(list(unsure))" : "they also reach a pour, a plane or footprint copper on \(old)"
                    notes[i] = "Its tracks and vias \(fate): \(why)"
                    continue
                }
                for ref in copper { d.changed[ref] = self.net(ref, target, in: d) }
            }
            return notes
        }
    }
}
