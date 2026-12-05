import AltiumContainer
import Foundation
import Synchronization
import SwiftiumModel

/// `PcbDocument.ecoFacts`: what the ECO checks read of the opened streams and `originalBoard` alone, which no version changes,
/// built once per opened board and shared by its versions (DF-1435: about 70 ms per ECO evaluate on ti in Release).
final class PcbEcoFacts: Sendable {
    let namedByName = Mutex<[String: String]?>(nil)
    let groups = Mutex<[UInt32: String]?>(nil)
    let connectionLines = Mutex<[Int: String]?>(nil)
}

// ECO E2 (eco-sync plan, unit E2): the writer side of net appends, renames and removals, class and differential pair edits,
// component parameter edits and a source link of another length, each behind `savesEcoChanges` (read once per opened board).
extension PcbDocument {
    /// Nets6 in a structural save (appends and removals). Not in `StructuralKind.saved`: a net has no mask or violation-index
    /// entry; its ordinal lives in primitive headers, `Connections6`, `Polygons6` `NET` (`renumberingNets`) and its `PrimitiveGuids`
    /// entry (type 0x0208, one per Nets6 record:; `structuralSideStreams`). Type 8 is Altium's net object id.
    static let netsKind = StructuralKind(path: "Nets6/Data", name: "Net", guid: 0x0208, type: 8)

    /// The ECO edits of this version: `nets` any net row change, `gated` the ones only `savesEcoChanges` saves (a net appended,
    /// removed or renamed to another length, classes, component parameters). A same-length rename saved before E2 and still
    /// saves with the gate off, kept as stored (Unicode twins included).
    var ecoEdits: (nets: Bool, gated: Bool) {
        let nets = !board.nets.sharesContent(with: originalBoard.nets) && !sameRows(board.nets, originalBoard.nets)
        let resized = nets && (Self.ordinalChanges(board.nets, originalBoard.nets) != nil || originalBoard.nets.ids.contains { id in
            board.nets[id].map { $0.name.utf8.count != originalBoard.nets[id]!.name.utf8.count } ?? true
        })
        // The built-in component classes following a component edit are part of that edit (B1440), not a class edit.
        let classes = savedClasses != movedClasses.followingComponents(from: originalBoard, to: board, outline: boardOutline())
        return (nets, resized || classes || board.componentParameters != originalBoard.componentParameters)
    }

    /// poly-mirror U2b: the classes the Classes6 bytes this version saves over hold: a flip's (`MoveComponent.sideClassesFlipped`,
    /// `dependentStreams`) decoded as a reopen reads them, else the opened ones. A class edit is what `savedClasses` changes on them.
    var movedClasses: PcbClasses {
        guard let stream = source.stream("Classes6/Data"), let moved = dependentStreams[stream.path] else { return originalBoard.classes }
        return classesDecoded(moved, stream).classes
    }

    /// `bytes`, Classes6 (`stream`) as a flip left it, cut and decoded with the opened DifferentialPairs6, as a reopen reads them.
    func classesDecoded(_ bytes: Data, _ stream: CutStream) -> (cut: CutStream, classes: PcbClasses) {
        let walked = bytes.withUnsafeBytes { CutStream.walk($0, framing: stream.framing, expected: nil) }
        let cut = CutStream(path: stream.path, framing: stream.framing, bytes: bytes, head: walked.head, records: walked.records, problems: [], headerCount: stream.headerCount)
        return (cut, PcbClasses(cut: PcbRecordCut(streams: [cut] + [source.stream("DifferentialPairs6/Data")].compactMap { $0 }, of: source.container)))
    }

    /// The classes this version saves: `board.classes` with the built-in component classes following the component edits since
    /// the open (B1440, `PcbClasses.followingComponents`: removals, designator renames, side changes, additions). Computed from the
    /// final board at save time, so every edit (delete, paste, ECO or CLI placement, ECO rename) routes through it once, with the
    /// user class edits of the same save in one Classes6 rewrite (`ecoSideStreams`).
    var savedClasses: PcbClasses { board.classes.followingComponents(from: originalBoard, to: board, outline: boardOutline()) }

    /// Why the writer refuses this version's ECO edits; nil when none stands or it saves them.
    func ecoRefusal() -> String? {
        let e = ecoEdits
        // A same-length rename saves with the gate off, so its by-name references are checked too.
        guard savesEcoChangesAtOpen else { return e.gated ? Self.ecoChangeRefusal : (e.nets ? netReferenceRefusal() : nil) }
        // poly-mirror U2b: an unsaved component move beside them saves in the same save. A move patches no Nets6, Polygons6,
        // DifferentialPairs6 or PrimitiveParameters; the net renumber runs over its Connections6 and body bytes and a class edit
        // over its flip's Classes6 bytes (`movedClasses`, `ecoSideStreams`).
        guard e.nets || e.gated else { return nil }
        return e.nets ? netRefusal() : nil
    }

    /// The opened names of the renamed and removed nets.
    var renamedOrRemovedNetNames: [String] {
        originalBoard.nets.ids.compactMap { id in
            let was = originalBoard.nets[id]!.name
            return board.nets[id]?.name == was ? nil : was
        }
    }

    /// A renamed or removed net named where the writer does not rewrite it (any rename, whatever the gate): a design rule scope
    /// (plan open question, default refuse), a class or differential pair still naming the old name (the delta's `classes`
    /// carries the rewrite), an internal plane, a from-to or a union (`netsNamedByName`).
    func netReferenceRefusal() -> String? {
        let names = renamedOrRemovedNetNames
        guard !names.isEmpty else { return nil }
        let current = Set(board.nets.ids.map { board.nets[$0]!.name.lowercased() }), namedByName = netsNamedByName
        for name in names {
            if let why = netReferenceRefusal(net: name, gone: !current.contains(name.lowercased()), classes: board.classes, namedByName: namedByName) { return why }
        }
        return nil
    }

    /// `netReferenceRefusal` for one renamed or removed net `name` (also the ECO pre-screen's, `EcoApply.plan`): a rule naming it,
    /// and when `gone` (no net keeps the name after the edit) `classes` (nil: not checked) or a place `namedByName`
    /// (`netsNamedByName`) still naming it.
    public func netReferenceRefusal(net name: String, gone: Bool, classes: PcbClasses?, namedByName: [String: String]) -> String? {
        let lower = name.lowercased()
        // A quoted name, either quote (the rule editor reads `InNetClass("Power")` too); a quoted class or component of that
        // name refuses as well (safe). Scopes are refused, not rewritten (plan default).
        if let rule = board.rules.rules.first(where: { rule in
            [rule.scope1, rule.scope2].contains { s in let s = s.lowercased(); return s.contains("'\(lower)'") || s.contains("\"\(lower)\"") }
                || rule.raw.contains { $0.key.uppercased().hasSuffix("_VALUE") && $0.value.lowercased() == lower }
        }) { return "The design rule \(rule.name) names net \(name): renaming or removing it is not saved yet" }
        guard gone else { return nil }
        if let c = classes, c.netClasses.contains(where: { $0.members.contains { $0.lowercased() == lower } })
            || c.differentialPairs.contains(where: { $0.positiveNet.lowercased() == lower || $0.negativeNet.lowercased() == lower }) {
            return "A class or differential pair still names net \(name)"
        }
        if let place = namedByName[lower] { return "Net \(name) names \(place): renaming or removing it is not saved yet" }
        return nil
    }

    /// Where the writer does not rewrite a net named by name (a lowercase name's place): an internal plane (Board6
    /// `PLANE<n>NETNAME`), a `FromTos6` `NET`, a `SmartUnions` `NETNAME` or `VIANETNAME`. Read of the opened streams alone: built
    /// once per opened board (`ecoFacts`).
    public var netsNamedByName: [String: String] {
        ecoFacts.namedByName.withLock { cached in
            if cached == nil { cached = openedNetsNamedByName }
            return cached!
        }
    }

    private var openedNetsNamedByName: [String: String] {
        var out: [String: String] = [:]
        for stream in source.streams where [.props, .prefixedProps].contains(stream.framing) && !stream.bytes.isEmpty {
            let path = stream.path.lowercased()
            let plane = path.hasPrefix("board6/data")
            guard plane || path.hasPrefix("fromtos6/data") || path.hasPrefix("smartunions/data") else { continue }
            for token in stream.bytes.withUnsafeBytes({ Data($0) }).split(whereSeparator: { $0 == UInt8(ascii: "|") || $0 == 0 }) {
                let text = String(decoding: token, as: UTF8.self), parts = text.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let key = parts[0].uppercased()
                let hit = plane ? key.hasPrefix("PLANE") && key.hasSuffix("NETNAME") : ["NET", "NETNAME", "VIANETNAME"].contains(key)
                if hit { out[parts[1].trimmingCharacters(in: .whitespaces).lowercased()] = plane ? "an internal plane" : "a record of \(stream.path)" }
            }
        }
        return out
    }

    /// `netReferenceRefusal`, then for a removal a polygon edit in the same save, a live row naming the removed net and a side
    /// stream naming a net object (`ID=Net`, `KIND=Net`).
    func netRefusal() -> String? {
        if let why = netReferenceRefusal() { return why }
        guard let map = netOrdinals else { return nil }
        // ponytail: an append past dead slots renumbers polygons too, so it refuses a polygon edit beside it as a removal does.
        guard board.polygons.sharesContent(with: originalBoard.polygons) else { return "Save the polygon edit before adding or removing a net" }
        guard map.removes else { return nil }
        // As `BoardDelta.applied`: the commit check skips edited records' bytes, so a live row naming a removed net refuses here.
        // ponytail: one scan of every table's net column per save removing a net.
        func removed(_ slot: UInt32) -> Bool { Int(slot) < map.map.count && map.map[Int(slot)] == nil }
        for table in board.primitiveTables.map(\.table) {
            let net = table.header.net
            for s in 0..<table.slotCount where table.isLive(s) && removed(net[s]) { return "A removed net is still named by a board object" }
        }
        if board.polygons.ids.contains(where: { board.polygons[$0]!.net.map { removed($0.slot) } == true }) { return "A removed net is still named by a board object" }
        for stream in source.streams where [.props, .prefixedProps].contains(stream.framing) && !stream.bytes.isEmpty {
            guard !stream.path.lowercased().hasPrefix("nets6") else { continue }
            if Self.namesNetObjects(stream.bytes) { return "Removing a net is not saved yet: \(stream.path) names net objects by index" }
        }
        return nil
    }

    /// Whether props `bytes` hold `ID=Net` or `KIND=Net` (case as stored, any key ending so) not followed by an ASCII letter: a
    /// side record naming a net object by index. Foundation's byte search (DF-1435: a regex over the decoded text cost 75 ms per
    /// check on ti in Release).
    static func namesNetObjects(_ bytes: Data) -> Bool {
        let needle = Data("=Net".utf8)
        var from = bytes.startIndex
        while let r = bytes.range(of: needle, in: from..<bytes.endIndex) {
            func ends(_ key: String) -> Bool { r.lowerBound - bytes.startIndex >= key.utf8.count && bytes[r.lowerBound - key.utf8.count..<r.lowerBound].elementsEqual(key.utf8) }
            let next = r.upperBound < bytes.endIndex ? bytes[r.upperBound] : 0
            if !(UInt8(ascii: "a")...UInt8(ascii: "z")).contains(next | 0x20), ends("ID") || ends("KIND") { return true }
            from = r.lowerBound + 1
        }
        return false
    }

    /// The ECO evaluate check (DF-1435, `EcoApply.plan` without the writer check): the writer's ECO rules (`ecoRefusal`) and the
    /// side streams an ECO save rewrites (`structuralSideStreams`, `ecoSideStreams`), without the record encoders, the stream
    /// renumber walks and the container checks of `checkWritable`. Weaker than it: what only those find, the apply's commit
    /// check finds. Skipped, as the commit check is, while a refused polygon edit stands. Parameter edits are checked against
    /// `parameterGroupRefusals` (built once per board) instead of rewriting PrimitiveParameters (ti: 43844 records, 68 ms per
    /// check in Release). ponytail: a component with no record to copy or a record the encoder refuses is found at apply.
    public func ecoCheck() throws {
        guard polygonEditBlocker == nil else { return }
        if let why = ecoRefusal() { throw PcbWriteError.unsupported(why) }
        _ = try structuralSideStreams()
        _ = try ecoSideStreams(parameters: false)
        let new = board.componentParameters, old = originalBoard.componentParameters
        guard new != old else { return }
        let refusals = parameterGroupRefusals
        if let why = Set(new.keys).union(old.keys).lazy.filter({ new[$0] != old[$0] }).compactMap({ refusals[$0] }).first { throw PcbWriteError.unsupported(why) }
    }

    /// The net-ordinal map of a save removing nets or appending them past dead slots (an ECO evaluate attempt or an undone
    /// version took slots from the document counter: appended net i saves at ordinal kept + i); nil otherwise (appends right
    /// after the opened slots keep every ordinal).
    var netOrdinals: OrdinalChanges? {
        Self.ordinalChanges(board.nets, originalBoard.nets).flatMap { $0.removes || $0.appended != Array($0.kept..<$0.count) ? $0 : nil }
    }

    /// Whether `reopened` (this version saved and read back) keeps every live primitive and polygon on its net by name; true when
    /// no net was appended or removed. The reopen checks compare net indices, which a slot saved at a wrong ordinal would pass.
    /// ponytail: one walk of every net column per save appending or removing nets.
    public func keepsNetsByName(_ reopened: Board) -> Bool {
        guard Self.ordinalChanges(board.nets, originalBoard.nets) != nil else { return true }
        func names(_ x: Board) -> [String?] {
            func name(_ slot: UInt32?) -> String? { slot.flatMap { NetID(x.document, $0) }.flatMap { x.nets[$0]?.name } }
            let rows = x.primitiveTables.flatMap { t in (0..<t.table.slotCount).filter { t.table.isLive($0) }.map { name(t.table.header.net[$0]) } }
            return rows + x.polygons.ids.map { name(x.polygons[$0]!.net?.slot) }
        }
        return names(board) == names(reopened)
    }

    /// Net slot `slot`'s saved ordinal under `c` (an appended net after the kept ones); nil for a removed net. An index naming no
    /// opened or appended net (none 0xFFFF, a dangling one) stays.
    static func savedNet(_ slot: Int, _ c: OrdinalChanges) -> Int? {
        if slot < c.map.count { return c.map[slot] }
        return c.appended.firstIndex(of: slot).map { c.kept + $0 } ?? slot
    }

    /// `data` (a `polygonIndexStreams` stream) with each header net index at its saved ordinal; a kept record naming a removed
    /// net refuses (a `Connections6` line of it included: Altium's own update drops it, the writer does not guess).
    static func renumberingNets(_ data: Data, framing: PcbFraming, _ nets: OrdinalChanges, path: String, skipping: IndexSet = []) throws -> Data {
        try renumberingHeaders(data, framing: framing, field: 3, skipping: skipping) { old, i in
            guard let new = savedNet(old, nets) else { throw PcbWriteError.unsupported(removedNetRecordRefusal(path, i, old)) }
            return new
        }
    }

    static func removedNetRecordRefusal(_ path: String, _ record: Int, _ net: Int) -> String {
        "Removing a net is not saved yet: \(path) record \(record) names net \(net), which is removed"
    }

    /// DF-1432: the writer's refusal of removing each opened net ordinal a `Connections6` line names (`renumberingNets` refuses
    /// it whatever the D9 gate: a net's ordinal is not a primitive ordinal), keyed by ordinal, for the ECO pre-screen
    /// (`EcoApply.prescreen`). The same header walk, on the opened stream; built once per opened board (`ecoFacts`).
    public var connectionLineRefusals: [Int: String] {
        ecoFacts.connectionLines.withLock { cached in
            if cached == nil {
                var out: [Int: String] = [:]
                for i in polygonIndexStreams where source.streams[i].framing != .binary {
                    let s = source.streams[i]
                    _ = try? Self.renumberingHeaders(s.bytes.withUnsafeBytes { Data($0) }, framing: s.framing, field: 3) { old, record in
                        if out[old] == nil { out[old] = Self.removedNetRecordRefusal(s.path, record, old) }
                        return old
                    }
                }
                cached = out
            }
            return cached!
        }
    }

    /// The streams an ECO save rewrites whole, by path: the Nets6 Header count of a structural net edit, `Polygons6` with each
    /// `NET` at its saved ordinal (a net removal), `Classes6`, `DifferentialPairs6` and `PrimitiveParameters` (edited), each
    /// with its Header count. The writer and `verifyPreservedStreams` both compute it (deterministic). Without `parameters`,
    /// PrimitiveParameters is left out (`ecoCheck`).
    func ecoSideStreams(parameters: Bool = true) throws -> [String: Data] {
        var out: [String: Data] = [:]
        func put(_ cut: CutStream, _ data: Data, count: Int) {
            guard data != cut.bytes else { return }
            out[cut.path] = data
            let header = String(cut.path.dropLast(4)) + "Header"
            if source.container.stream(header) != nil { out[header] = libraryLE(UInt32(count)) }
        }
        if let c = Self.ordinalChanges(board.nets, originalBoard.nets), let cut = source.stream(Self.netsKind.path), source.container.stream(Self.netsKind.header) != nil {
            out[String(cut.path.dropLast(4)) + "Header"] = libraryLE(UInt32(c.count))
        }
        // DF-1433: `RESTORENET` (the polygon's net by name, empty on the corpus' no-net polygons) follows a rename; one naming a
        // removed net is emptied (its polygon is no-net: `netRefusal`), by opened name, any case.
        let restored = Dictionary(originalBoard.nets.ids.compactMap { id -> (String, String)? in
            let was = originalBoard.nets[id]!.name, now = board.nets[id]?.name ?? ""
            return now == was ? nil : (was.lowercased(), now)
        }, uniquingKeysWith: { first, _ in first })
        let nets = netOrdinals
        // DF-1442: a polygon's owner (`COMPONENT`, the corpus stores none) at its component's saved ordinal; a polygon of a removed
        // component stays as a free polygon (65535, the none index; the model has no polygon owner and the screen keeps it).
        let components = ordinalChanges(of: .components).flatMap { $0.removes ? [StructuralKind.components.name: $0] : nil }
        let polygonStream = source.stream("Polygons6/Data")
        let owned = components != nil && polygonStream?.bytes.range(of: Data("|COMPONENT=".utf8)) != nil
        if nets != nil || !restored.isEmpty || owned, let cut = polygonStream {
            var edited = false, ownerEdited = false
            let records = try Self.wholeRecords(cut).map { record -> Data in
                let p = Self.properties(record)
                var set: [(String, String)] = []
                if let nets, let value = p["NET"], let old = Int(value.trimmingCharacters(in: .whitespaces)) {
                    guard let new = Self.savedNet(old, nets) else { throw PcbWriteError.unsupported("Removing a net is not saved yet: a polygon names it") }
                    if new != old { set.append(("NET", String(new))) }
                }
                if let value = p["RESTORENET"], let new = restored[value.lowercased()] { set.append(("RESTORENET", new)); edited = true }
                if let components, let value = p["COMPONENT"], let old = Int(value.trimmingCharacters(in: .whitespaces)), old != 65535, old != -1 {
                    let new = try Self.renumber(components, StructuralKind.components.name, old)
                    if new != old { set.append(("COMPONENT", String(new ?? 65535))); ownerEdited = true }
                }
                return set.isEmpty ? record : try Self.editedRecord(record, set: set)
            }
            // The stream is rewritten whole from its opened records: a polygon edit of this save would be lost. A component move
            // never patches Polygons6 (`MoveComponent`), so it passes.
            if edited || ownerEdited, !(board.polygons.sharesContent(with: originalBoard.polygons) && dependentStreams[cut.path] == nil) {
                throw PcbWriteError.unsupported(edited ? "Save the polygon edit before renaming a net its polygon names"
                                                       : "Removing a component is not saved yet: save the polygon edit first, a polygon names the component")
            }
            put(cut, records.reduce(into: Data()) { $0 += $1 }, count: records.count)
        }
        // The built-in members alone (B1440) save on incomplete classes too: the rewrite skips the records the reader skips (DF-1433).
        // poly-mirror U2b: a flip's side class members stand as its Classes6 bytes (`MoveComponent.sideClassesFlipped`); the class
        // edits beside it and the built-in members the other component edits (a rename) change are composed onto those bytes, in
        // one rewrite against their decode (`movedClasses`), so the check and the save agree. A move never patches
        // DifferentialPairs6: pair edits compare with the opened pairs.
        let new = savedClasses, old = movedClasses
        if new.netClasses != old.netClasses || new.componentClasses != old.componentClasses || new.differentialPairClasses != old.differentialPairClasses {
            // B1913: a board with no Classes6 stream (made by an older New PCB) refuses with its own reason, not "not completely read".
            guard var cut = source.stream("Classes6/Data") else { throw PcbWriteError.unsupported(Self.noClassTableRefusal) }
            guard !originalBoard.classes.classesIncomplete || board.classes == originalBoard.classes else { throw PcbWriteError.unsupported("This board's classes are not completely read: class edits are not saved") }
            if let moved = dependentStreams[cut.path] { cut = classesDecoded(moved, cut).cut }
            let records = try editedClasses(try Self.wholeRecords(cut), new, old)
            put(cut, records.reduce(into: Data()) { $0 += $1 }, count: records.count)
        }
        if new.differentialPairs != originalBoard.classes.differentialPairs {
            let old = originalBoard.classes, refusal = "Removing or renaming a differential pair is not saved yet"
            guard !old.pairsIncomplete, new.differentialPairs.count >= old.differentialPairs.count,
                  zip(new.differentialPairs, old.differentialPairs).allSatisfy({ $0.name == $1.name && $0.uniqueID == $1.uniqueID }) else {
                throw PcbWriteError.unsupported(refusal)
            }
            let cut = source.stream("DifferentialPairs6/Data")
            var i = 0, template: Data?
            var records = try (cut.map(Self.wholeRecords) ?? []).map { record -> Data in
                let p = Self.properties(record)
                guard p["NAME"] != nil, p["POSITIVENETNAME"] != nil, p["NEGATIVENETNAME"] != nil else { return record }
                defer { i += 1 }
                template = record
                let n = new.differentialPairs[i], o = old.differentialPairs[i]
                return n == o ? record : try Self.editedRecord(record, set: [("POSITIVENETNAME", n.positiveNet), ("NEGATIVENETNAME", n.negativeNet)])
            }
            // t21-ecoextra: an added pair (the ECO's sheet directives) is cloned from the last pair record, else Altium's own
            // (bunny-brain's USB1); a board with no stream (a generated one) gets it with its Header.
            let added = new.differentialPairs.dropFirst(old.differentialPairs.count)
            if !added.isEmpty {
                // ponytail: PrimitiveGuids type 0x0B51 counts bunny-brain's 2 pairs (Likely); a board storing such
                // entries refuses an added pair rather than guess its entry.
                if let guids = source.stream("PrimitiveGuids/Data"), guids.records.contains(where: { r in r.count == 24 && guids.bytes.withUnsafeBytes { $0.le(r.lowerBound, UInt32.self) } == 0x0B51 }) {
                    throw PcbWriteError.unsupported("This board lists its differential pairs in PrimitiveGuids: adding one is not saved yet")
                }
                let t = template ?? PcbBuiltInRecords.differentialPair
                for n in added {
                    guard let id = n.uniqueID, !id.isEmpty else { throw PcbWriteError.unsupported("The added differential pair \(n.name) carries no UNIQUEID") }
                    records.append(try Self.editedRecord(t, set: [("POSITIVENETNAME", n.positiveNet), ("NEGATIVENETNAME", n.negativeNet), ("NAME", n.name), ("UNIQUEID", id)], twins: true))
                }
            }
            let data = records.reduce(into: Data()) { $0 += $1 }
            if let cut { put(cut, data, count: records.count) }
            else { out["DifferentialPairs6/Data"] = data; out["DifferentialPairs6/Header"] = libraryLE(UInt32(records.count)) }
        }
        if parameters, board.componentParameters != originalBoard.componentParameters {
            // Header counts the groups (records carrying COUNT), not the records; an edit never adds or drops one
            // (a component removal drops its groups, a placement appends some).
            if let cut = source.stream("PrimitiveParameters/Data") {
                let (records, groups) = try editedParameters(try Self.wholeRecords(cut))
                put(cut, records.reduce(into: Data()) { $0 += $1 }, count: groups)
            } else {
                // t21-ecofirst P1 (B1912): a board with no stream (made by an older New PCB) gets one, as Altium's empty board holds.
                let (records, groups) = try editedParameters([])
                out["PrimitiveParameters/Data"] = records.reduce(into: Data()) { $0 += $1 }; out["PrimitiveParameters/Header"] = libraryLE(UInt32(groups))
            }
        // ponytail: with a component deletion standing, each commit check parses the whole PrimitiveParameters stream (ti: 43844
        // records, ~50-68 ms Release); upgrade path: skip the walk in checkOnly when no `Component#` header needs a refusal.
        } else if parameters, components != nil, let cut = source.stream("PrimitiveParameters/Data"), cut.bytes.range(of: Data("|ID=Component#".utf8)) != nil,
                  let renumbered = try renumberedParameterGroups(try Self.wholeRecords(cut)) {
            put(cut, renumbered.records.reduce(into: Data()) { $0 += $1 }, count: renumbered.groups)
        }
        return out
    }

    /// A Nets6 record cloned from `raw` for the appended net `name` at `slot`: its NAME, and when the template stores a UNIQUEID a
    /// new one (8 letters from the name and slot, unique among the opened Nets6 records).
    func appendedNetRecord(_ raw: Data, name: String, slot: Int) throws -> Data {
        var set = [("NAME", name)]
        if Self.properties(raw)["UNIQUEID"] != nil {
            let existing = Set(((source.stream(Self.netsKind.path)).flatMap { try? Self.wholeRecords($0) } ?? []).compactMap { Self.properties($0)["UNIQUEID"] })
            set.append(("UNIQUEID", PcbClasses.uniqueID(forNewClass: "\(slot):\(name)", kind: "Net", avoiding: existing)))
        }
        return try Self.editedRecord(raw, set: set)
    }

    /// `cut`'s records, each a whole length-prefixed property record; refuses a stream with a head or cut problems.
    static func wholeRecords(_ cut: CutStream) throws -> [Data] {
        guard cut.problems.isEmpty, cut.head.isEmpty, cut.records.last.map({ $0.upperBound == cut.bytes.count }) ?? true else {
            throw PcbWriteError.unsupported("\(cut.path) does not cut into whole records")
        }
        return cut.bytes.withUnsafeBytes { raw in cut.records.map { Data(raw[$0]) } }
    }

    /// A length-prefixed property record's values by uppercase key (Unicode twins preferred, as the reader).
    static func properties(_ record: Data) -> [String: String] { SchematicDocument.properties(Data(record.dropFirst(4))) }

    /// A length-prefixed property record (`UInt32` length, flags in its top byte, then `|KEY=VALUE` tokens and trailing NULs) with
    /// each `set` value replaced where the key is stored, else appended, and, when `members` is given, its `M0`, `M1`, ... tokens
    /// replaced in place (at the first, else before `SELECTED`, else at the end). Every other byte is kept. Refuses a value that is
    /// not Windows-1252 or holds `|`, and an edited key the record also stores as Unicode (`%UTF8%`, `UNICODE__`).
    /// `twins` (B1929): a `set` value Windows-1252 cannot spell, or one whose key the record stores as a
    /// `UNICODE__` twin, is written as Altium does (urukul's Components6 and PrimitiveParameters): its plain form
    /// (`?` for the rest), then `UNICODE__<KEY>` (its UTF-16 charlist, replaced where stored, else appended) and `UNICODE=EXISTS` where the record lacks it (first and last token, as Altium).
    static func editedRecord(_ record: Data, set: [(String, String)] = [], members: [String]? = nil, twins: Bool = false) throws -> Data {
        var set = set, leading = false
        if twins {
            let stored = properties(record), keys = Set(String(decoding: record.dropFirst(4), as: UTF8.self).split(separator: "|").map { $0.prefix { $0 != "=" }.uppercased() })
            var plain: [(String, String)] = [], extra: [(String, String)] = []
            for (k, v) in set {
                let twin = "UNICODE__" + k.uppercased()
                guard !v.contains("\0"), !v.contains("|"), v.data(using: .windowsCP1252) == nil || keys.contains(twin) else { plain.append((k, v)); continue }
                plain.append((k, pcbPlainText(v))); extra.append((twin, v.precomposedStringWithCanonicalMapping.utf16.map(String.init).joined(separator: ",")))
            }
            if !extra.isEmpty, stored["UNICODE"]?.uppercased().contains("EXISTS") != true { extra.append(("UNICODE", "EXISTS")); leading = !keys.contains("UNICODE") }
            set = plain + extra
        }
        let word = record.withUnsafeBytes { $0.le(0, UInt32.self) }
        guard record.count >= 4, Int(word & 0x00FF_FFFF) == record.count - 4 else { throw PcbWriteError.unsupported("property record framing") }
        var payload = Array(record.dropFirst(4)), tail: [UInt8] = []
        while payload.last == 0 { tail.append(payload.removeLast()) }
        var tokens = payload.split(separator: UInt8(ascii: "|"), omittingEmptySubsequences: false).map(Array.init)
        func key(_ t: [UInt8]) -> String { String(decoding: t.prefix { $0 != UInt8(ascii: "=") }, as: UTF8.self).uppercased() }
        func isMember(_ k: String) -> Bool { k.count > 1 && k.hasPrefix("M") && k.dropFirst().allSatisfy(\.isNumber) }
        func encoded(_ v: String) throws -> [UInt8] {
            guard let d = v.data(using: .windowsCP1252), !d.contains(0), !d.contains(UInt8(ascii: "|")) else { throw PcbWriteError.unsupported(RecordEncoder.textEncodingRefusal) }
            return Array(d)
        }
        let edited = Set(set.map { $0.0.uppercased() })
        for t in tokens {
            let k = key(t)
            for prefix in ["%UTF8%", "UNICODE__"] where k.hasPrefix(prefix) {
                let base = String(k.dropFirst(prefix.count))
                if twins, prefix == "UNICODE__", edited.contains(k) { continue }
                if edited.contains(base) || (members != nil && isMember(base)) { throw PcbWriteError.unsupported("This record stores \(base) as Unicode: kept as stored") }
            }
        }
        let end = tokens.last?.isEmpty == true ? tokens.count - 1 : tokens.count
        var appended: [[UInt8]] = []
        for (k, v) in set {
            let token = Array(k.utf8) + [UInt8(ascii: "=")] + (try encoded(v))
            if let i = tokens.firstIndex(where: { key($0) == k.uppercased() }) { tokens[i] = token } else { appended.append(token) }
        }
        tokens.insert(contentsOf: appended, at: end)
        if leading { tokens.insert(Array("UNICODE=EXISTS".utf8), at: tokens.first?.isEmpty == true ? 1 : 0) }  // Altium writes the marker at both ends
        if let members {
            let at = tokens.indices.filter { isMember(key(tokens[$0])) }
            guard at.isEmpty || (at == Array(at[0]..<at[0] + at.count) && at.enumerated().allSatisfy { key(tokens[$1]) == "M\($0)" }) else {
                throw PcbWriteError.unsupported("This class record does not store its members as M0, M1, ... in order")
            }
            let first = at.first ?? tokens.firstIndex { key($0) == "SELECTED" } ?? (tokens.last?.isEmpty == true ? tokens.count - 1 : tokens.count)
            tokens.replaceSubrange(first..<first + at.count, with: try members.enumerated().map { Array("M\($0)=".utf8) + (try encoded($1)) })
        }
        let out = Array(tokens.joined(separator: [UInt8(ascii: "|")])) + tail
        guard out.count < 0x100_0000 else { throw PcbWriteError.unsupported("property record too long") }
        return libraryLE(word & 0xFF00_0000 | UInt32(out.count)) + Data(out)
    }

    /// Classes6 records with each net (KIND 0), component (1) and pair (6) class whose members differ rewritten, and each class
    /// `new` adds (past the opened ones of its kind) appended, cloned from the last user (neither SUPERCLASS nor auto-generated) record of its kind
    /// with its NAME, its UNIQUEID (the producer's, derived from kind and name, rehashed past existing ids) and its members. Removing or renaming refuses.
    /// B1913: a class edit on a board with no Classes6 stream (a board made by an older New PCB).
    static let noClassTableRefusal = "This board stores no class table (Classes6, which a board made by an older New PCB lacked): class edits are not saved."

    func editedClasses(_ records: [Data], _ new: PcbClasses, _ old: PcbClasses) throws -> [Data] {
        let lists: [String: (new: [PcbClasses.Class], old: [PcbClasses.Class])] = [
            "0": (new.netClasses, old.netClasses), "1": (new.componentClasses, old.componentClasses), "6": (new.differentialPairClasses, old.differentialPairClasses)]
        var seen: [String: Int] = [:], template: [String: Data] = [:], out: [Data] = []
        for record in records {
            let p = Self.properties(record)
            guard let kind = p["KIND"]?.trimmingCharacters(in: .whitespaces), let list = lists[kind], p["NAME"] != nil else { out.append(record); continue }
            let i = seen[kind, default: 0]
            seen[kind] = i + 1
            // B1441: an auto-generated class (AUTOGENERATEDCLASS=TRUE, KIND 3 ...) is Altium's own: a clone of it is treated as built-in and emptied.
            if p["SUPERCLASS"]?.uppercased() != "TRUE", p["AUTOGENERATEDCLASS"]?.uppercased() != "TRUE" { template[kind] = record }
            guard i < list.new.count, i < list.old.count else { throw PcbWriteError.unsupported("Removing a class is not saved yet") }
            let n = list.new[i], o = list.old[i]
            guard n.name == o.name, n.builtIn == o.builtIn, n.uniqueID == o.uniqueID else { throw PcbWriteError.unsupported("Renaming or reordering a class is not saved yet") }
            out.append(n.members == o.members ? record : try Self.editedRecord(record, members: n.members))
        }
        for kind in ["0", "1", "6"] {
            let list = lists[kind]!
            for n in list.new.dropFirst(list.old.count) {
                // t21-ecofirst P2 (B1911): no user class of the kind to copy (a new board has only built-in ones) takes Altium's own.
                guard !n.builtIn else { throw PcbWriteError.unsupported("This board has no class of that kind to copy: adding the class \(n.name) is not saved yet") }
                let t = template[kind] ?? PcbBuiltInRecords.userClass(kind: kind)
                // The producer gives it (`PcbClasses.uniqueID(forNewClass:)`), so the edited board equals its reopen.
                guard let id = n.uniqueID, !id.isEmpty else { throw PcbWriteError.unsupported("The added class \(n.name) carries no UNIQUEID") }
                out.append(try Self.editedRecord(t, set: [("NAME", n.name), ("UNIQUEID", id)], members: n.members))
            }
        }
        return out
    }

    /// PrimitiveParameters records with each component group whose parameters differ edited: a changed VALUE rewritten and a
    /// removed parameter's record dropped in the group storing it, an added one appended to the component's receiving group
    /// (cloned from a NAME record of the stream), each group's COUNT following. Owners as the reader assigns them
    /// (`PcbImport.componentParameters`, which merges a component's groups). DF-1434: a component may have several groups (ti:
    /// a `System` variant group with the vault link beside the default one); the receiving group is its first default-variant
    /// (`VARIANTGUID` empty) group, else its first. A component with no group, or storing a NAME twice, refuses. Also returns
    /// the group count (records carrying COUNT).
    func editedParameters(_ records: [Data]) throws -> (records: [Data], groups: Int) {
        let new = board.componentParameters, old = originalBoard.componentParameters
        let changed = Set(new.keys).union(old.keys).filter { new[$0] != old[$0] }
        let components = originalBoard.components
        let ids = Dictionary(grouping: components.ids, by: { components[$0]!.uniqueID.uppercased() })
        // Each record's properties read once (ti: 43844 records, about 50 ms per pass in Release).
        let properties = records.map(Self.properties)
        let template = records.indices.first { properties[$0]["NAME"] != nil && properties[$0]["COUNT"] == nil }.map { records[$0] }
        // One walk first: the names each changed component stores (any group) and its receiving group (by header ordinal).
        var stored: [UInt32: Set<String>] = [:], receiver: [UInt32: (header: Int, isDefault: Bool)] = [:]
        do {
            var owner: UInt32?, remaining = 0
            for (i, p) in properties.enumerated() {
                if let count = p["COUNT"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
                    remaining = max(0, count)
                    owner = Self.parameterOwner(p, ids, components).flatMap { changed.contains($0) ? $0 : nil }
                    if let owner, receiver[owner].map({ !$0.isDefault && (p["VARIANTGUID"] ?? "").isEmpty }) ?? true {
                        receiver[owner] = (i, (p["VARIANTGUID"] ?? "").isEmpty)
                    }
                    continue
                }
                guard remaining > 0 else { continue }
                remaining -= 1
                if let owner, let name = p["NAME"], !name.isEmpty, !stored[owner, default: []].insert(name).inserted {
                    throw PcbWriteError.unsupported(Self.duplicateParameter(name))
                }
            }
        }
        var out: [Data] = [], owners: Set<UInt32> = []
        var group: (header: Int, owner: UInt32, receives: Bool, kept: Int, count: Int)?, remaining = 0
        func flush() throws {
            guard let g = group else { return }
            group = nil
            let want = new[g.owner] ?? [:], missing = g.receives ? want.keys.filter { stored[g.owner]?.contains($0) != true }.sorted() : []
            for name in missing {
                guard let template else { throw PcbWriteError.unsupported("This board stores no parameter record to copy") }
                out.append(try Self.editedRecord(template, set: [("NAME", name), ("VALUE", want[name]!)], twins: true))
            }
            if g.kept + missing.count != g.count { out[g.header] = try Self.editedRecord(out[g.header], set: [("COUNT", String(g.kept + missing.count))]) }
        }
        for (i, record) in records.enumerated() {
            let p = properties[i]
            if let count = p["COUNT"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
                try flush()
                remaining = max(0, count)
                out.append(record)
                if let owner = Self.parameterOwner(p, ids, components), changed.contains(owner) {
                    owners.insert(owner)
                    group = (out.count - 1, owner, receiver[owner]?.header == i, 0, remaining)
                    if remaining == 0 { try flush() }
                }
                continue
            }
            guard remaining > 0 else { out.append(record); continue }
            remaining -= 1
            if var g = group {
                let name = p["NAME"] ?? ""
                if name.isEmpty { out.append(record); g.kept += 1 }  // the reader skips it; kept as stored
                else if let value = new[g.owner]?[name] {
                    out.append(value == p["VALUE"] ? record : try Self.editedRecord(record, set: [("VALUE", value)], twins: true))
                    g.kept += 1
                }
                group = g
            } else { out.append(record) }
            if remaining == 0 { try flush() }
        }
        try flush()
        // eco-place E3 P3: a placed component's groups are appended (`placedParameterGroups`); the header counts them too.
        let placed = changed.subtracting(owners).filter { !components.isLive(Int($0)) && new[$0] != nil }.sorted()
        guard changed.subtracting(placed).isSubset(of: owners) else { throw PcbWriteError.unsupported(Self.noParameterGroup) }
        let added = placed.isEmpty ? [] : try placedParameterGroups(records, placed)
        // DF-1442: the opened groups past a removed component renumbered (the appended ones are at their saved ordinals already).
        let renumbered = try renumberedParameterGroups(out)
        let groups = renumbered?.groups ?? properties.filter { $0["COUNT"] != nil }.count
        return ((renumbered?.records ?? out) + added, groups + added.map(Self.properties).filter { $0["COUNT"] != nil }.count)
    }

    /// DF-1442: PrimitiveParameters `records` (the opened groups) with each group header's `ID=Component#n` at its component's
    /// saved ordinal and the groups of a removed component dropped (header and its `COUNT` parameter records, as the reader groups
    /// them, `PcbImport.componentParameters`); a header naming no opened component refuses (`renumber`). A group without
    /// `ID=Component#n` stays as stored (an orphan group names nothing). Nil without a component removal; else the records and
    /// their group count (the Header value).
    func renumberedParameterGroups(_ records: [Data]) throws -> (records: [Data], groups: Int)? {
        guard let c = ordinalChanges(of: .components), c.removes else { return nil }
        let name = StructuralKind.components.name, changes = [name: c]
        var out: [Data] = [], groups = 0, remaining = 0, dropping = false
        out.reserveCapacity(records.count)
        for record in records {
            let p = Self.properties(record)
            if let count = p["COUNT"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
                remaining = max(0, count); dropping = false
                if let id = p["ID"], id.hasPrefix("Component#"), let old = Int(id.dropFirst(10)) {
                    guard let new = try Self.renumber(changes, name, old) else { dropping = true; continue }
                    out.append(new == old ? record : try Self.editedRecord(record, set: [("ID", "Component#\(new)")]))
                } else { out.append(record) }
                groups += 1
                continue
            }
            if remaining > 0 {
                remaining -= 1
                if dropping { continue }
            }
            out.append(record)
        }
        return (out, groups)
    }

    static let noParameterGroup = "A component has no parameter record: adding its first parameter is not saved yet"
    static func duplicateParameter(_ name: String) -> String { "A component stores the parameter \(name) twice: editing its parameters is not saved yet" }

    /// The component a PrimitiveParameters group header record `p` belongs to, as the reader assigns it (`PcbImport.componentParameters`):
    /// a system or footprint variant only, by `PRIMITIVEID` (one component of that UNIQUEID, `ids`), else `ID=Component#<slot>`.
    static func parameterOwner(_ p: [String: String], _ ids: [String: [ComponentID]], _ components: Table<ComponentColumns>) -> UInt32? {
        let variant = p["VARIANTGUID"] ?? ""
        guard variant.isEmpty || ["SYSTEM", "FOOTPRINT"].contains(variant.uppercased()) else { return nil }
        let id = p["PRIMITIVEID"] ?? "", matches = ids[id.uppercased()] ?? []
        if !id.isEmpty, matches.count == 1 { return matches[0].slot }
        if let s = p["ID"], s.hasPrefix("Component#"), let slot = UInt32(s.dropFirst(10)), let cid = ComponentID(components.document, slot), components[cid] != nil { return slot }
        return nil
    }

    /// ECO pre-screen (`EcoApply.plan`, DF-1435): why `editedParameters` refuses any parameter edit of a component, by its slot (one
    /// walk of the opened PrimitiveParameters): no stream or not whole records (every component), no group, a NAME stored twice
    /// (in one group or across its groups). Components absent here may still refuse at the save (no record to copy).
    /// Read of the opened streams alone: built once per opened board (`ecoFacts`).
    public var parameterGroupRefusals: [UInt32: String] {
        ecoFacts.groups.withLock { cached in
            if cached == nil { cached = openedParameterGroupRefusals }
            return cached!
        }
    }

    private var openedParameterGroupRefusals: [UInt32: String] {
        let components = originalBoard.components
        guard let cut = source.stream("PrimitiveParameters/Data") else {
            return Dictionary(uniqueKeysWithValues: components.ids.map { ($0.slot, "This board stores no component parameters: adding them is not saved yet") })
        }
        let records: [Data]
        do { records = try Self.wholeRecords(cut) } catch { return Dictionary(uniqueKeysWithValues: components.ids.map { ($0.slot, "\(cut.path) does not cut into whole records") }) }
        let ids = Dictionary(grouping: components.ids, by: { components[$0]!.uniqueID.uppercased() })
        var names: [UInt32: Set<String>] = [:], out: [UInt32: String] = [:], owner: UInt32?, remaining = 0
        for record in records {
            let p = Self.properties(record)
            if let count = p["COUNT"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
                remaining = max(0, count)
                owner = Self.parameterOwner(p, ids, components)
                if let owner, names[owner] == nil { names[owner] = [] }
                continue
            }
            guard remaining > 0 else { continue }
            remaining -= 1
            if let owner, let name = p["NAME"], !name.isEmpty, !names[owner]!.insert(name).inserted { out[owner] = Self.duplicateParameter(name) }
        }
        for id in components.ids where names[id.slot] == nil { out[id.slot] = Self.noParameterGroup }
        return out
    }
}
