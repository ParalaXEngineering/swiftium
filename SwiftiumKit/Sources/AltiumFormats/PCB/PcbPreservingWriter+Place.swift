import Foundation
import AltiumContainer
import SwiftiumModel

// eco-place E3 P2 (eco-sync-plan "Writer"): a component placed from a footprint appends one Components6 record, cloned from a
// board sibling and rewritten key by key; its rows go through the 1d primitive appends. Behind `savesEcoPlacements`.
extension PcbDocument {
    /// The save's refusal while `savesEcoPlacements` was off at open.
    public static let ecoPlacementRefusal = "Placing or changing a footprint is not saved on this board."
    /// pcb-paste C2: the same gate's refusal for a component pasted on the canvas (`Board.placedComponentRecords`).
    public static let pastedComponentRefusal = "A pasted component is not saved on this board."
    /// A body appended where ShapeBasedComponentBodies6 does not hold one record per body (`placedBodyTwins`).
    public static let bodyTwinAppendRefusal = "Adding a 3D body is not saved: this board's shape-based body records do not match its bodies."
    /// A component deletion (DF-1232) and a placement in one save are refused together only while `savesComponentRemoveAndPlace`
    /// was off at open (the gate is on; a test turns it off for this path).
    static let placedWithRemovalRefusal = "Deleting and placing components in one save is not saved yet: save the deletion first."
    /// Whether Components6 removes or appends records since the open (both in one save: `placedWithRemovalRefusal`; the ECO apply
    /// gives its removal or placement lines a reason first, eco-remove).
    public var componentRecordChanges: (removes: Bool, appends: Bool) {
        guard let c = ordinalChanges(of: .components) else { return (false, false) }
        return (c.removes, !c.appended.isEmpty)
    }
    /// save-base: whether a save of this version rebases the document on the saved bytes (`PcbConstraintArchive.rebased`): it
    /// holds an edit a refusal reads "since the open" (a record appended or removed in any table, nets and dimensions included;
    /// a polygon edit; a layer stack edit (Board6); dependent streams, an outline plan or a board outline edit: a component move
    /// has them, so it rebases too). Perf: a rebase reparses the saved file and its
    /// new board rebuilds the scene and index, so a save of other plain row edits (track moves, properties, rules) keeps its
    /// version and baseline as they are.
    public var rebasesOnSave: Bool {
        !dependentStreams.isEmpty || outlineSavePlan != nil || boardOutlineEdit != nil || constraintStreams["Board6/Data"] != nil
            || !board.removedDimensions.isEmpty || !board.polygons.sharesContent(with: originalBoard.polygons)
            || Self.ordinalChanges(board.nets, originalBoard.nets) != nil || StructuralKind.saved.contains { ordinalChanges(of: $0) != nil }
    }
    /// Why no component removal saves on this board whatever is removed (`componentRemovalCheck` reads the opened side streams
    /// only), nil when one can: the ECO pre-screen's reason before any check.
    public var componentRemovalStreamRefusal: String? {
        do { try componentRemovalCheck(); return nil } catch let PcbWriteError.unsupported(why) { return why } catch { return String(describing: error) }
    }

    /// The transform placing a footprint's rows (origin (0, 0), top side) on this board: its origin at (`x`, `y`), turned `degrees`
    /// counter-clockwise, flipped to the bottom side (`bottom`, mechanical layers through the board's `MECHPAIR`s) as `MoveComponent`.
    public func footprintPlacement(x: Int64, y: Int64, degrees: Double, bottom: Bool) throws(CommandError) -> ComponentPlacement {
        var pairs: [PcbLayer: PcbLayer] = [:]
        if bottom {
            guard let found = mechanicalPairs() else { throw .refused(reason: "Board6 mechanical layer pairs are invalid, incomplete or conflicting") }
            pairs = found
        }
        return try ComponentPlacement(x: 0, y: 0, dx: x, dy: y, degrees: degrees, flip: bottom, pairs: pairs)
    }

    /// Why the save refuses this version: a placed component or a changed footprint (`PATTERN`) while `savesEcoPlacements` was off
    /// at open; nil otherwise. Commits pass while it stands (`PcbConstraintArchive.checked`), as for `polygonEditBlocker`.
    public var ecoPlacementBlocker: String? {
        let a = originalBoard.components, b = board.components
        guard !savesEcoPlacementsAtOpen, !b.sharesContent(with: a),
              let slots = b.slotCount >= a.slotCount ? b.slotsThatMayDiffer(from: a, growing: true) : a.slotsThatMayDiffer(from: b, growing: true) else { return nil }
        for s in slots where b.isLive(s) {
            guard a.isLive(s) else { return board.placedComponentRecords[UInt32(s)] == nil ? Self.ecoPlacementRefusal : Self.pastedComponentRefusal }
            if b.columns.row(at: s, document: b.document).pattern != a.columns.row(at: s, document: a.document).pattern { return Self.ecoPlacementRefusal }
        }
        return nil
    }

    /// The live row of the opened `table` read from record `own` (`structuralTemplate`'s `like` source): a binary search over the
    /// slots, which an opened table holds in record order, checked, else a scan (eco-place-50: 500 rows of one placement).
    static func opened<S: RowStorage>(_ own: SourceRecord, in table: Table<S>) -> ID<S.Row>? {
        var low = 0, high = table.slotCount
        while low < high {
            let mid = (low + high) / 2, s = table.sources[mid]
            if (s.stream, s.start) < (own.stream, own.start) { low = mid + 1 } else { high = mid }
        }
        if low < table.slotCount, table.sources[low] == own, table.isLive(low), let id = ID<S.Row>(table.document, UInt32(low)) { return id }
        return table.ids.first { table.source(of: $0) == own }
    }

    /// The keys a placed component's record rewrites (`placedComponentRecord`): a template storing a Unicode copy of one is not used.
    static let placedKeys: [StaticString] = [
        "LAYER", "X", "Y", "ROTATION", "PATTERN", "SOURCEDESIGNATOR", "UNIQUEID", "SOURCEUNIQUEID", "NAMEON", "COMMENTON", "LOCKED", "PRIMITIVELOCK",
        "SOURCEDESCRIPTION", "SOURCEFOOTPRINTLIBRARY", "FOOTPRINTDESCRIPTION", "SOURCECOMPONENTLIBRARY", "SOURCELIBREFERENCE", "SOURCEHIERARCHICALPATH",
        "SOURCECOMPLIBRARYIDENTIFIER", "SOURCECOMPDESIGNITEMID", "VAULTGUID", "ITEMGUID", "ITEMREVISIONGUID", "CHANNELOFFSET", "HEIGHT", "AREA",
        "FOOTPRINTCONFIGURATORNAME",
    ]

    /// The opened component whose record a placed one clones: the first in slot order in the BOM, not a net tie, of the Standard
    /// kind (`standardKind`), outside a union, with no `UNICODE__` or `%UTF8%` copy of a placed key; nil when none qualifies or no component is placed (one scan per run).
    func componentTemplate() -> Int? {
        guard Self.ordinalChanges(board.components, originalBoard.components)?.appended.isEmpty == false else { return nil }
        let table = originalBoard.components
        for id in table.ids {
            guard let c = table[id], c.includedInBOM, !c.netTie, let src = table.source(of: id), !src.isGenerated, !inUnion(id) else { continue }
            let usable = source.streams[Int(src.stream)].bytes.withUnsafeBytes { raw in
                let p = UnsafeRawBufferPointer(rebasing: raw[src.range.lowerBound + 4..<src.range.upperBound])
                return Self.standardKind(p) && Self.plainPlacedKeys(p)
            }
            if usable { return Int(id.slot) }
        }
        return nil
    }

    /// Whether the component properties `p` are a Standard component's (B1768): COMPONENTKIND, COMPONENTKINDVERSION2 and
    /// COMPONENTKINDVERSION3 each absent or 0. The placed record copies these keys, so a Mechanical, Graphical or Jumper template
    /// would save the placed footprint as that kind.
    static func standardKind(_ p: UnsafeRawBufferPointer) -> Bool {
        let v = Values(p, ["COMPONENTKIND", "COMPONENTKINDVERSION2", "COMPONENTKINDVERSION3"])
        return (0..<3).allSatisfy { ["", "0"].contains(v.string($0).trimmingCharacters(in: .whitespaces)) }
    }

    /// DF-79: component record `record` (length-prefixed) with its Type set to `kind` as Altium 26 writes it:
    /// `COMPONENTKIND` 0-4 (inserted when absent), a kind of 5 or more as `0` plus `COMPONENTKINDVERSION2=5` (Standard (No BOM)) or
    /// `COMPONENTKINDVERSION3=6` (Jumper); a VERSION2/3 key holding 5 or more that the new type does not need is set to `0` (the
    /// corpus spelling of no extended kind), any other key and value kept. Unchanged when the record already reads `kind`; refuses
    /// an unmapped stored combination or target.
    static func kindRecord(_ record: Data, _ kind: PcbComponentKind) throws -> Data {
        let p = properties(record)
        let v2 = p["COMPONENTKINDVERSION2"] ?? "", v3 = p["COMPONENTKINDVERSION3"] ?? ""
        let stored = PcbComponentKind(kind: p["COMPONENTKIND"] ?? "", version2: v2, version3: v3)
        guard stored != kind else { return record }
        if case .unmapped = stored { throw PcbWriteError.unsupported("This component's stored kind tokens map to no known type: kept as stored") }
        guard let set = kind.tokens(version2: v2, version3: v3) else { throw PcbWriteError.unsupported("A component type this format does not offer") }
        let edited = try editedRecord(record, set: set.map { ($0.key, $0.value) }), q = properties(edited)
        guard PcbComponentKind(kind: q["COMPONENTKIND"] ?? "", version2: q["COMPONENTKINDVERSION2"] ?? "", version3: q["COMPONENTKINDVERSION3"] ?? "") == kind else {
            throw PcbWriteError.unsupported("The component type does not read back")
        }
        return edited
    }

    /// Whether the component properties `p` store no `UNICODE__` or `%UTF8%` copy of one of `keys`.
    static func plainPlacedKeys(_ p: UnsafeRawBufferPointer, _ keys: ArraySlice<StaticString> = placedKeys[...]) -> Bool {
        var plain = true
        forEachProperty(p) { key, _ in
            let (base, encoding) = p.twin(key)
            if encoding != .ansi, keys.contains(where: { p.matches(base, $0) }) { plain = false }
        }
        return plain
    }

    /// A placed component's Components6 record (eco-sync-plan Writer table): the template's (`componentTemplate`, row `o`, record
    /// `raw`) with LAYER, X, Y, ROTATION, PATTERN, SOURCEDESIGNATOR, UNIQUEID, SOURCEUNIQUEID, SOURCEDESCRIPTION, NAMEON, COMMENTON,
    /// LOCKED and PRIMITIVELOCK set to `r`'s and the template part's library and identity keys blanked, each where the record stores
    /// it (a key is never inserted or dropped: one the record lacks must hold the reader's default). The record resizes.
    /// pcb-paste C2: a pasted component's record (`pasted`, its source's) is cloned instead: the same keys rewritten except
    /// SOURCEDESCRIPTION, UNIONINDEX set to 0 where stored, nothing blanked (library keys and HEIGHT kept).
    func placedComponentRecord(_ r: Component, template o: Component?, raw: Data?, pasted: Data? = nil) throws -> Data {
        if let pasted {
            // Only the keys rewritten below (the first 12 placed keys and UNIONINDEX) must have no Unicode copy.
            guard pasted.count > 4, pasted.withUnsafeBytes({ Self.plainPlacedKeys(UnsafeRawBufferPointer(rebasing: $0[4...]), Self.placedKeys.prefix(12) + ["UNIONINDEX"]) }) else {
                throw PcbWriteError.unsupported("The pasted component's record stores a Unicode copy of a key the paste rewrites")
            }
        }
        // t21-ecofirst P1 (B1910): no template (a board with no component yet) takes Altium's own Standard component record.
        var e = RecordEncoder(bytes: pasted ?? (o == nil ? nil : raw) ?? PcbBuiltInRecords.component)
        e.payload = 4
        func pick(_ key: StaticString) -> Pick? { e.bytes.withUnsafeBytes { Values(e.propertyBytes($0), [key])[0] } }
        /// B1929: values Windows-1252 cannot spell, given their `UNICODE__` twins at the end (`editedRecord(twins:)`).
        var unicode: [(String, String)] = []
        /// `key` set to `text`; a record without it must want `absent` (the reader's default).
        func set(_ key: StaticString, _ text: String, absent: String = "") throws {
            guard let at = pick(key) else {
                guard text == absent else { throw PcbWriteError.unsupported("The cloned component record has no \(key)") }
                return
            }
            if text.data(using: .windowsCP1252) == nil, !text.contains("\0"), !text.contains("|") {
                unicode.append((key.description, text)); return  // the stored token: `editedRecord` replaces it
            }
            guard let bytes = text.data(using: .windowsCP1252), !bytes.contains(0), !bytes.contains(UInt8(ascii: "|")) else {
                throw PcbWriteError.unsupported("\(key) may hold Windows-1252 characters only (no | or NUL)")
            }
            try e.resizeValue(at.range, to: bytes)
        }
        guard r.layer == .top || r.layer == .bottom else { throw PcbWriteError.unsupported("component layer change") }
        try set("LAYER", r.layer == .top ? "TOP" : "BOTTOM", absent: "TOP")
        try set("X", coordinateText(r.x), absent: coordinateText(0))
        try set("Y", coordinateText(r.y), absent: coordinateText(0))
        // Altium's own lexical form where the template's reads back (" 9.00000000000000E+0001"), else the shortest exact one.
        let rotation = pick("ROTATION").flatMap { at in PropertyLexeme(String(decoding: e.bytes[e.payload + at.range.lowerBound..<e.payload + at.range.upperBound], as: UTF8.self)) }
            .flatMap { $0.double(r.rotation) }.flatMap { text in Double(text.trimmingCharacters(in: .whitespaces)) == r.rotation ? text : nil } ?? String(r.rotation)
        try set("ROTATION", rotation, absent: r.rotation == 0 ? rotation : "")
        for (key, value) in [("PATTERN", r.pattern), ("SOURCEDESIGNATOR", r.sourceDesignator), ("UNIQUEID", r.uniqueID), ("SOURCEUNIQUEID", r.sourceUniqueID),
                             ("SOURCEDESCRIPTION", r.sourceDescription)] as [(StaticString, String)] where pasted == nil || key.description != "SOURCEDESCRIPTION" {
            try set(key, value)
        }
        for (key, value, absent) in [("NAMEON", r.nameVisible, true), ("COMMENTON", r.commentVisible, false), ("LOCKED", r.locked, false),
                                     ("PRIMITIVELOCK", r.primitivesLocked, false)] as [(StaticString, Bool, Bool)] {
            guard let at = pick(key) else {
                guard value == absent else { throw PcbWriteError.unsupported("The cloned component record has no \(key)") }
                continue
            }
            let token = String(decoding: e.bytes[e.payload + at.range.lowerBound..<e.payload + at.range.upperBound], as: UTF8.self).uppercased()
            try e.resizeValue(at.range, to: token.count == 1 ? (value ? "T" : "F") : (value ? "TRUE" : "FALSE"))
        }
        // DF-1231: the placed row's auto positions where stored (the reopen compares them); an absent key reads 0.
        try set("NAMEAUTOPOSITION", String(r.nameAutoPosition), absent: "0")
        try set("COMMENTAUTOPOSITION", String(r.commentAutoPosition), absent: "0")
        if pasted != nil { if let at = pick("UNIONINDEX") { try e.resizeValue(at.range, to: "0") } }
        else { for key in Self.placedKeys.dropFirst(13) { if let at = pick(key) { try e.resizeValue(at.range, to: "") } } }
        // DF-79: a Type set before the save (the template is Standard; a pasted record keeps its source's).
        return try Self.kindRecord(unicode.isEmpty ? e.bytes : Self.editedRecord(e.bytes, set: unicode, twins: true), r.kind)
    }

    /// eco-place E3 P4: appended body `slot`'s ComponentBodies6 record: its placement's (`Board.placedBodies`, made by
    /// `ComponentPlacement.placed(_:bottom:)`) with the component index of `row` (@12, as the header's other kinds).
    func placedBodyRecord(_ slot: Int, _ row: ComponentBody) throws -> Data {
        guard var record = board.placedBodies[UInt32(slot)]?.record, record.count >= 27, let owner = row.header.component, owner.slot < 0xFFFF else {
            throw PcbWriteError.unsupported("A 3D body is added only with a placed footprint")
        }
        record.replaceSubrange(12..<14, with: libraryLE(UInt16(owner.slot)))
        return record
    }

    /// The ShapeBasedComponentBodies6 edit of a body save (`plain`: the ComponentBodies6 one): the same records removed (the
    /// twins hold the bodies slot by slot), and per appended record its twin (as Altium saves it): the same type,
    /// header and properties, then the point count and count + 1 vertices of 37 bytes (a line vertex: kind 0, x, y as `Int32`,
    /// centre, radius and angles 0; the first repeated last) from the plain outline's doubles.
    /// Both refuse unless the twin stream holds as many records as ComponentBodies6 (neither stream, or both equal).
    func placedBodyTwins(_ plain: (removed: IndexSet, appended: [Data])) throws -> (removed: IndexSet, appended: [Data]) {
        if !plain.removed.isEmpty || !plain.appended.isEmpty {
            guard source.stream(StructuralKind.shapeBasedBodies.path)?.records.count == source.stream(StructuralKind.bodies.path)?.records.count else {
                throw PcbWriteError.unsupported(plain.removed.isEmpty ? Self.bodyTwinAppendRefusal : "Removing a 3D body is not saved: this board's shape-based body records do not match its bodies")
            }
        }
        return (plain.removed, try plain.appended.map { record in
            let length = record.withUnsafeBytes { Int($0.le(23, UInt32.self)) }, at = 27 + length
            let count = record.count >= at + 4 ? record.withUnsafeBytes { Int($0.le(at, UInt32.self)) } : -1
            guard count >= 3, record.count == at + 4 + 16 * count else { throw PcbWriteError.unsupported("body outline with holes or a tail") }
            var vertices = Data()
            for i in 0...count {
                let p = at + 4 + 16 * (i % count)
                let (x, y) = record.withUnsafeBytes { ($0.f64(p), $0.f64(p + 8)) }
                guard let ix = Int32(exactly: x.rounded()), let iy = Int32(exactly: y.rounded()) else { throw PcbWriteError.unsupported("body outline point") }
                vertices += Data([0]) + libraryLE(UInt32(bitPattern: ix)) + libraryLE(UInt32(bitPattern: iy)) + Data(count: 28)
            }
            var twin = Data(record[0..<at]) + libraryLE(UInt32(count)) + vertices
            twin.replaceSubrange(1..<5, with: libraryLE(UInt32(twin.count - 5)))
            return twin
        })
    }

    /// The Models streams of a body save: each embedded model an appended body names (`Board.placedBodies`) that the board lacks,
    /// once per model ID (a model already stored is reused, as a moved body's), as `Models/<n>` with its Models/Data block, and
    /// the Header count; empty when no model is added.
    func placedModelStreams() throws -> [String: Data] {
        guard let changes = ordinalChanges(of: .bodies), !changes.appended.isEmpty else { return [:] }
        let embedded = try EmbeddedPCBModels(container: source.container)
        var known = Set(embedded.models.map(\.id)), count = embedded.models.count, out: [String: Data] = [:]
        var data = source.container.stream("Models/Data") == nil ? Data() : try libraryStream(source.container, "Models/Data")
        for slot in changes.appended {
            guard let model = board.placedBodies[UInt32(slot)]?.model, known.insert(model.id).inserted else { continue }
            data += model.block; out["Models/\(count)"] = model.payload; count += 1
        }
        guard !out.isEmpty else { return [:] }
        out["Models/Data"] = data; out["Models/Header"] = libraryLE(UInt32(count))
        return out
    }

    /// eco-place E3 P3: a component record (length-prefixed) whose footprint changed in place: PATTERN set (any length, the record
    /// resized) and SOURCEFOOTPRINTLIBRARY blanked where stored (the old library no longer names it). The save refuses it while
    /// `savesEcoPlacements` was off (`ecoPlacementBlocker`).
    func changedPatternRecord(_ record: Data, pattern: String) throws -> Data {
        let library = Self.properties(record)["SOURCEFOOTPRINTLIBRARY"].map { _ in [("SOURCEFOOTPRINTLIBRARY", "")] } ?? []
        return try Self.editedRecord(record, set: [("PATTERN", pattern)] + library)
    }

    /// eco-place E3 P3: the PrimitiveParameters groups of components this save appends (`appended`, by slot) with their parameters:
    /// the group headers of the first owned component in the stream (Altium writes a Footprint, a System and a plain group) cloned
    /// with PRIMITIVEID = the new UNIQUEID, `ID` = `Component#<saved ordinal>` where stored, COUNT 0 except the plain group (empty
    /// VARIANTGUID, else the last), which takes the parameters (records cloned from a NAME record of the stream).
    func placedParameterGroups(_ records: [Data], _ appended: [UInt32]) throws -> [Data] {
        let components = originalBoard.components
        let ids = Dictionary(grouping: components.ids, by: { components[$0]!.uniqueID.uppercased() })
        var headers: [Data] = [], owner: UInt32?
        for record in records {
            let p = Self.properties(record)
            guard p["COUNT"] != nil, let o = Self.parameterOwner(p, ids, components) else { continue }
            if owner == nil { owner = o }
            if o == owner { headers.append(record) }
        }
        var template = records.first(where: { Self.properties($0)["NAME"] != nil && Self.properties($0)["COUNT"] == nil })
        // t21-ecofirst P1 (B1912): no group to copy (no component stores one) takes Altium's own group headers and parameter record.
        if headers.isEmpty || template == nil { headers = headers.isEmpty ? PcbBuiltInRecords.parameterGroups : headers; template = template ?? PcbBuiltInRecords.parameter }
        guard !headers.isEmpty, let template else {
            throw PcbWriteError.unsupported("This board stores no parameter group to copy for a placed component")
        }
        let plain = headers.lastIndex { (Self.properties($0)["VARIANTGUID"] ?? "").isEmpty } ?? headers.count - 1
        let ordinals = Self.ordinalChanges(board.components, components)
        var out: [Data] = []
        for slot in appended {
            guard let row = board.components[ComponentID(board.document, slot)!], let i = ordinals?.appended.firstIndex(of: Int(slot)) else { continue }
            let parameters = board.componentParameters[slot] ?? [:]
            for (k, header) in headers.enumerated() {
                var set = [("PRIMITIVEID", row.uniqueID), ("COUNT", String(k == plain ? parameters.count : 0))]
                if Self.properties(header)["ID"] != nil { set.append(("ID", "Component#\(ordinals!.kept + i)")) }
                out.append(try Self.editedRecord(header, set: set))
                if k == plain { for name in parameters.keys.sorted() { out.append(try Self.editedRecord(template, set: [("NAME", name), ("VALUE", parameters[name]!)], twins: true)) } }
            }
        }
        return out
    }
}
