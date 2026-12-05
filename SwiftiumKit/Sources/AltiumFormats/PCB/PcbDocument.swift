import AltiumContainer
import Foundation
import SwiftiumModel

public enum PcbReadError: Error, Equatable, CustomStringConvertible {
    case notPCB
    public var description: String { "This file does not contain a binary PCB board." }
}

/// A binary PcbDoc after load steps 1-5 (Architecture 6.1): the linked board, its source
/// bytes and every problem found. Every reference in `board` resolves: a stored index that
/// names no record is listed in `problems` and the model holds no reference there (the
/// record bytes keep the stored value).
public struct PcbDocument: Sendable {
    public var board: Board
    /// Immutable decoded baseline for preservation capability checks.
    public let originalBoard: Board
    public private(set) var sourceURL: URL?
    /// Opaque dependency records translated by the narrow command after validation.
    var dependentStreams: [String: Data] = [:]
    /// Checked outline/dependency snapshot produced only by MoveComponent.
    var outlineSavePlan: Board?
    /// Rules6 and Board6 streams changed by `applying(_:)` and `settingBoardOutline(_:)`, by stream path; a stream whose bytes equal the source is absent.
    public internal(set) var constraintStreams: [String: Data] = [:]
    /// The Board6 outline `settingBoardOutline(_:)` set, nil while it equals the opened one: the save gate and the viewer's
    /// board rings read it without parsing Board6 again.
    public internal(set) var boardOutlineEdit: [ShapeVertex]?
    /// Pour R2c: each landed repour (`PcbEditingSession.land`): the board right after it and the polygon slots it settled. Kept
    /// with the version, so undo and redo restore it; `PcbRepour.needsRepour(_:since:repoured:)` reads it for the badge. A pour
    /// sits in its latest round only (a landing removes its pours from earlier rounds and drops the rounds left empty).
    public var repoured: [(board: Board, pours: Set<UInt32>)] = []
    /// save-base: the pours (polygon slots of this board) a save left needing a repour (`PcbRepour.needsRepour`, its `pending`
    /// form): the badge compares the board with the saved one, so what was pending before the save is carried here.
    public var pendingRepours: Set<UInt32> = []
    /// The layer stack as the board was opened (the impedance estimate's `inputsChanged`: Swiftium saves do not recompute
    /// Altium's solve, so a save keeps it).
    public var openedLayerStack: PcbLayerStack { openedStack ?? originalBoard.layerStack }
    /// Set by a save's rebase only (read on first use otherwise: the stack decodes lazily).
    private var openedStack: PcbLayerStack?
    /// The C2b gate (`savesPolygonEdits`) as it stood when this board was read: its versions and their detached background runs
    /// read this value, not the task's. The gates carry over a save's rebase (`rebased(on:)`).
    private(set) var savesPolygonEditsAtOpen = PcbDocument.savesPolygonEdits
    /// The DF-1253 polygon-removal gate (`savesPolygonRemovals`) as it stood when this board was read.
    private(set) var savesPolygonRemovalsAtOpen = PcbDocument.savesPolygonRemovals
    /// The ECO E2 gate (`savesEcoChanges`) as it stood when this board was read.
    public private(set) var savesEcoChangesAtOpen = PcbDocument.savesEcoChanges
    /// The ECO checks' reads of the baseline board, built on first use, shared by every version of one baseline (`PcbEcoFacts`).
    let ecoFacts = PcbEcoFacts()
    /// repour-opt I1: the last passing commit check's appended records, shared by every version (`PcbCheckMemo`); a save or
    /// reopen reads a new board, with its own.
    let checkMemo = PcbCheckMemo()
    /// The eco-place E3 gate (`savesEcoPlacements`) as it stood when this board was read.
    public private(set) var savesEcoPlacementsAtOpen = PcbDocument.savesEcoPlacements
    /// The DF-1251 vertex-count gate (`savesPolygonVertexCounts`) as it stood when this board was read.
    private(set) var savesPolygonVertexCountsAtOpen = PcbDocument.savesPolygonVertexCounts
    /// The pcb-arcs A1 arc-reshape gate (`savesPolygonArcEdits`) as it stood when this board was read.
    private(set) var savesPolygonArcEditsAtOpen = PcbDocument.savesPolygonArcEdits
    /// The DF-1232 dimension-removal gate (`savesDimensionRemovals`) as it stood when this board was read.
    private(set) var savesDimensionRemovalsAtOpen = PcbDocument.savesDimensionRemovals
    /// The DF-1232 component-removal gate (`savesComponentRemovals`) as it stood when this board was read.
    public private(set) var savesComponentRemovalsAtOpen = PcbDocument.savesComponentRemovals
    /// The save-base gate (`savesComponentRemoveAndPlace`) as it stood when this board was read.
    public private(set) var savesComponentRemoveAndPlaceAtOpen = PcbDocument.savesComponentRemoveAndPlace
    /// The pcb-paste C1 gate (`savesPolygonAdds`) as it stood when this board was read.
    private(set) var savesPolygonAddsAtOpen = PcbDocument.savesPolygonAdds
    /// The board-shape gate (`savesBoardShape`) as it stood when this board was read.
    public private(set) var savesBoardShapeAtOpen = PcbDocument.savesBoardShape
    /// save-base: `saved` (this document's saved bytes read back, `PcbDocument(data:document:)`) as the document the next edit
    /// diffs against: its source, board and baseline are the saved file's, with no unsaved edit, so a refusal that holds "since
    /// the open" clears with a save. The file URL, the opened layer stack and the gates carry over (read at open, not at save);
    /// `ecoFacts` and `checkMemo` are the saved board's own; `repoured` starts empty (`pendingRepours` keeps the badges).
    public func rebased(on saved: PcbDocument) -> PcbDocument {
        var next = saved
        next.sourceURL = sourceURL; next.openedStack = openedLayerStack
        next.savesPolygonEditsAtOpen = savesPolygonEditsAtOpen; next.savesPolygonRemovalsAtOpen = savesPolygonRemovalsAtOpen
        next.savesEcoChangesAtOpen = savesEcoChangesAtOpen; next.savesEcoPlacementsAtOpen = savesEcoPlacementsAtOpen
        next.savesPolygonVertexCountsAtOpen = savesPolygonVertexCountsAtOpen; next.savesDimensionRemovalsAtOpen = savesDimensionRemovalsAtOpen
        next.savesComponentRemovalsAtOpen = savesComponentRemovalsAtOpen; next.savesPolygonAddsAtOpen = savesPolygonAddsAtOpen
        next.savesBoardShapeAtOpen = savesBoardShapeAtOpen; next.savesComponentRemoveAndPlaceAtOpen = savesComponentRemoveAndPlaceAtOpen
        next.savesPolygonArcEditsAtOpen = savesPolygonArcEditsAtOpen
        return next
    }
    /// Whether both carry the same unsaved edits: constraint and dependent streams, and an outline plan or none (not compared
    /// by value: a whole board), the primitive rows, and the ECO-only rows (nets, classes, component parameters: an ECO renaming
    /// nets alone changes no primitive row, and published nothing before DF-1432's test).
    public func sameEdits(as other: PcbDocument) -> Bool {
        constraintStreams == other.constraintStreams && dependentStreams == other.dependentStreams && (outlineSavePlan == nil) == (other.outlineSavePlan == nil)
            && Self.samePrimitives(board, other.board) && sameRows(board.nets, other.board.nets) && board.classes == other.board.classes
            && board.componentParameters == other.board.componentParameters
    }
    /// Whether track, arc, via, fill, pad, text, component, region or polygon rows or dimension records differ from the opened board (a property edit or a move).
    public var primitivesEdited: Bool { !Self.samePrimitives(board, originalBoard) }
    /// Equal track, arc, via, fill, pad, text, component, region and polygon tables (regions by their outline points): versions of one table compare only the slots written since
    /// they parted (`Table.slotsThatMayDiffer`, in both directions: either side may have more slots), so an edit costs its own rows;
    /// a slot that exists on one side only and is dead there is equal (add then delete, or add then undo, is clean again). Pads compare their per-layer stacks, not stack
    /// indices (a reopen shares equal stacks again), row by row when the stacks differ.
    /// Tables that share no page (a reparse, as the save's reopen check) compare column by column first (`sameSlots`), and the
    /// live rows in order only when a slot differs (a dead slot's stale value, a structural save's renumbered slots, or a real
    /// difference). `pourState` false (a save's reopen check) leaves the polygons' `pourStale` out: a session mark the record does not
    /// store (POURED=FALSE where the record has no POURED) reopens as stored.
    public static func samePrimitives(_ a: Board, _ b: Board, pourState: Bool = true) -> Bool {
        func rows<S: RowStorage>(_ x: Table<S>, _ y: Table<S>, _ equal: (S.Row, S.Row) -> Bool) -> Bool {
            WorkCount.record(.rowCompares, x.document, count: x.count)
            return x.count == y.count && zip(x.ids, y.ids).allSatisfy { equal(x[$0]!, y[$1]!) }
        }
        /// The slots two versions may differ in, whichever has more; `isLive` is false past a table's end.
        func candidates<S: RowStorage>(_ x: Table<S>, _ y: Table<S>) -> [Int]? {
            x.slotCount >= y.slotCount ? x.slotsThatMayDiffer(from: y, growing: true) : y.slotsThatMayDiffer(from: x, growing: true)
        }
        func same<S: RowStorage & Equatable>(_ x: Table<S>, _ y: Table<S>) -> Bool where S.Row: Equatable {
            if let slots = candidates(x, y) {
                WorkCount.record(.rowCompares, x.document, count: slots.count)
                return slots.allSatisfy { s in
                    x.isLive(s) == y.isLive(s) && (!x.isLive(s) || x.columns.row(at: s, document: x.document) == y.columns.row(at: s, document: y.document))
                }
            }
            return x.sharesContent(with: y) || x.sameSlots(as: y) || rows(x, y) { $0 == $1 }
        }
        func same<S: RowStorage>(_ x: Table<S>, _ y: Table<S>, shared: Bool, _ equal: (S.Row, S.Row) -> Bool) -> Bool {
            (shared && x.sharesContent(with: y)) || rows(x, y, equal)
        }
        func stack(_ pad: Pad, _ board: Board) -> PadStack? { pad.stack.flatMap { board.padStacks.indices.contains(Int($0)) ? board.padStacks[Int($0)] : nil } }
        let pads = a.padStacks == b.padStacks ? same(a.pads, b.pads) : same(a.pads, b.pads, shared: false) { p, q in
            var p = p, q = q
            let equalStacks = stack(p, a) == stack(q, b)
            p.stack = nil; q.stack = nil
            return equalStacks && p == q
        }
        // Region rows may point at other pool entries holding the same points (an outline edit set back): compared by points.
        func contours(_ x: Range<UInt32>, _ y: Range<UInt32>, shared: Bool) -> Bool {
            (shared && x == y) || (x.upperBound <= UInt32(a.contours.count) && y.upperBound <= UInt32(b.contours.count) && x.map { Array(a.contours[$0]) } == y.map { Array(b.contours[$0]) })
        }
        // `pools`: the pools the rows' indices point into hold the same content on both sides (then equal columns mean equal points).
        func outlined<S: RowStorage & Equatable>(_ x: Table<S>, _ y: Table<S>, pools: Bool, _ equal: (S.Row, S.Row, Bool) -> Bool) -> Bool {
            guard !x.sharesContent(with: y) else { return true }
            guard let slots = candidates(x, y) else { return (pools && x.sameSlots(as: y)) || rows(x, y) { equal($0, $1, false) } }
            return slots.allSatisfy { s in
                x.isLive(s) == y.isLive(s) && (!x.isLive(s) || equal(x.columns.row(at: s, document: x.document), y.columns.row(at: s, document: y.document), true))
            }
        }
        // Pools only grow, so one index holds the same points in every version of a board and in the reparse of a version's save (read in
        // order; an edited outline's entries are new on one side): equal indices are not compared (not so for unrelated boards).
        // A region row not read from a file (an append: no layer byte) equals its reopen, which reads the byte saved for it.
        let regions = outlined(a.regions, b.regions, pools: a.contours.sameContent(as: b.contours)) { r, q, shared in
            var p = r; p.contours = q.contours
            if p.layerByte == nil || q.layerByte == nil { p.layerByte = q.layerByte }
            return p == q && contours(r.contours, q.contours, shared: shared)
        } && outlined(a.shapeBasedRegions, b.shapeBasedRegions, pools: a.contours.sameContent(as: b.contours) && a.shapeOutlines.sameContent(as: b.shapeOutlines)) { r, q, shared in
            var p = r; p.outline = q.outline; p.holes = q.holes
            if p.layerByte == nil || q.layerByte == nil { p.layerByte = q.layerByte }
            return p == q && contours(r.holes, q.holes, shared: shared) && ((shared && r.outline == q.outline)
                || (r.outline < UInt32(a.shapeOutlines.count) && q.outline < UInt32(b.shapeOutlines.count) && a.shapeOutlines[r.outline] == b.shapeOutlines[q.outline]))
        }
        let polygons = outlined(a.polygons, b.polygons, pools: a.shapeOutlines.sameContent(as: b.shapeOutlines)) { r, q, shared in
            var p = r; p.outline = q.outline
            if !pourState { p.pourStale = q.pourStale }
            return p == q && ((shared && r.outline == q.outline)
                || (r.outline < UInt32(a.shapeOutlines.count) && q.outline < UInt32(b.shapeOutlines.count) && a.shapeOutlines[r.outline] == b.shapeOutlines[q.outline]))
        }
        return same(a.tracks, b.tracks) && same(a.arcs, b.arcs) && same(a.vias, b.vias) && same(a.fills, b.fills) && pads
            && same(a.texts, b.texts) && same(a.components, b.components) && regions && polygons && a.dimensionRecords == b.dimensionRecords
            && a.removedDimensions == b.removedDimensions
    }
    /// The source bytes: the original container (`source.container`, the whole file) and
    /// every stream cut into records; `SourceRecord.stream` indexes `source.streams`.
    public let source: PcbRecordCut
    /// Cut, decode, then link problems, in that order.
    public let problems: [RecordProblem]
    let layerProperties: [LayerProperties]

    /// Steps 1-5 on the file, memory-mapped. Throws `CFBError.notCFB` for a file that is not
    /// a compound file (ASCII PcbDoc: P4.11) and the other `CFBError`s for a damaged container.
    public init(contentsOf url: URL, document: DocumentID = DocumentID()) async throws {
        try await self.init(data: Data(contentsOf: url, options: .alwaysMapped), document: document, sourceURL: url)
    }

    /// The same from the file's bytes already read: `sourceURL` is the file they came from (saving over it is refused).
    public init(data: Data, document: DocumentID, sourceURL: URL?) async throws {
        try await self.init(data: data, document: document)
        self.sourceURL = sourceURL
    }

    /// Steps 1-5: identify by magic bytes and open the container (`CompoundFile`), cut the
    /// streams (in parallel), decode them (one task per stream), link.
    public init(data: Data, document: DocumentID = DocumentID()) async throws {
        WorkCount.record(.parse, document)
        let cut = PcbRecordCut(try CompoundFile(data: data))
        guard cut.stream("Board6/Data") != nil else { throw PcbReadError.notPCB }
        self.init(await PcbImport(cut, document: document))
    }

    /// Step 5 on a decoded import.
    public init(_ imported: PcbImport) {
        var board = imported.board
        let linked = Linker(board: board, cut: imported.cut).link(&board)
        self.board = board
        originalBoard = board
        source = imported.cut
        problems = imported.problems + linked
        layerProperties = imported.layerProperties
    }

    /// The document with `edits` applied in order to its Rules6 records and its Board6 layer stack and impedance
    /// profiles (`BoardStackEditor`); each edit's reference names the state after the edits before it. Rules, plane rules,
    /// mask rules, the layer stack and layer names are decoded again from the edited bytes. Throws `PcbConstraintEditError`
    /// and applies nothing when any edit is stale or unsafe. poly-mirror U2a: an unsaved component move beside them saves in the
    /// same save (a move never patches Rules6, Board6 or the violation streams, and a flip reads only the opened MECHPAIR keys,
    /// which no stack edit writes; `PcbPreservingWriter` keeps the streams disjoint).
    public func applying(_ edits: [PcbConstraintEdit]) throws -> PcbDocument {
        // drc-final W2: waiver edits (`applyingWaivers`) write only `WaivedViolations`, which no component move touches; a call
        // holds them alone (a rule delete in the same call would renumber the RULEINDEX they name).
        let waivers = edits.filter(\.isWaiverEdit)
        if !waivers.isEmpty {
            guard waivers.count == edits.count else {
                throw PcbConstraintEditError.refused("Waive and Unwaive cannot be combined with other rule or layer stack edits.")
            }
            return try applyingWaivers(waivers)
        }
        let rulesStream = source.stream("Rules6/Data"), boardStream = source.stream("Board6/Data")
        var rules: RulesEditor?, stack: BoardStackEditor?, deleted: [Int] = [], stackEdited = false
        func openRules() throws {
            guard rules == nil, let stream = rulesStream else { return }
            guard stream.problems.isEmpty, stream.head.isEmpty, stream.headerCount == stream.records.count else {
                throw PcbConstraintEditError.refused("Rules6 does not cut cleanly or its Header count differs from its records.")
            }
            rules = try RulesEditor(constraintStreams[stream.path] ?? stream.bytes)
        }
        for var edit in edits {
            guard edit.isStackEdit else {
                guard rulesStream != nil else {
                    throw PcbConstraintEditError.refused("The board has no binary Rules6 storage; only binary PcbDoc rules are editable.")
                }
                try openRules()
                if case .ruleImport(let texts, let removing) = edit {
                    // The profile check reads the original stack, so a stack edit before the import would make it stale.
                    guard !stackEdited else { throw PcbConstraintEditError.refused("Import rules before layer stack edits.") }
                    try checkProfiles(texts)
                    // Via templates name the board's stored ones (no edit changes those storages): read once, only when named.
                    edit = .ruleImport(records: try PcbViaTemplates.resolvingTemplates(texts) {
                        do { return try PcbViaTemplates.read(source.container).values.flatMap(\.templates) }
                        catch { throw PcbConstraintEditError.refused("The board's via templates cannot be read: \(error)") }
                    }, removing: removing)
                }
                try rules!.apply(edit)
                if case .ruleDelete(let ref) = edit { deleted.append(ref.index) }
                // Highest first: each index then names the state after the removals before it.
                if case .ruleImport(_, let removing) = edit { deleted += removing.map(\.index).sorted(by: >) }
                continue
            }
            stackEdited = true
            if stack == nil { stack = try stackEditor() }
            for followUp in try stack!.apply(edit) {
                try openRules()
                switch followUp {
                case .retarget(let profile, let old, let value): try rules?.retarget(profile: profile, from: old, to: value)
                case .undriven(let profile):
                    if let rule = rules?.drivenRule(profile: profile) {
                        throw PcbConstraintEditError.refused("Rule “\(rule)” takes its widths from this impedance profile; profile width and gap edits are refused while a rule is driven by it.")
                    }
                case .unprofiled(let profile):
                    if let rule = rules?.drivenRule(profile: profile) {
                        throw PcbConstraintEditError.refused("Rule “\(rule)” takes its widths from this impedance profile; it is not removed while a rule is driven by it.")
                    }
                case .unreferenced(let layer):
                    if let rule = rules?.ruleNaming(layer: layer) {
                        throw PcbConstraintEditError.refused("Rule “\(rule)” names the layer “\(layer)” in its scope; rename it there first.")
                    }
                case .removed(let id, let layer, let saved):
                    // Streams cut short (an unknown record type, an overrunning length) hide records no check reads.
                    let paths = ["Tracks6", "Arcs6", "Pads6", "Vias6", "Fills6", "Texts6", "Regions6", "ShapeBasedRegions6", "ComponentBodies6", "Polygons6", "Dimensions6"]
                    if let stream = source.streams.first(where: { s in !s.problems.isEmpty && paths.contains { s.path.caseInsensitiveCompare($0 + "/Data") == .orderedSame } }) {
                        throw PcbConstraintEditError.refused("\(stream.path) does not cut into whole records; records after the problem may use \(layer), so it is not removed.")
                    }
                    if let rule = rules?.ruleNaming(PcbLayer(id), in: board) ?? rules?.ruleNaming(layer: layer) {
                        throw PcbConstraintEditError.refused("Rule “\(rule)” names the layer “\(layer)” in its scope; it is not removed.")
                    }
                    if let use = board.uses(PcbLayer(id), lands: saved) ?? recordUse(PcbLayer(id)) ?? dimensionUse(PcbLayer(id)) {
                        throw PcbConstraintEditError.refused("\(layer) holds \(use); it is not removed.")
                    }
                }
            }
        }
        var result = self
        if let rules, let stream = rulesStream {
            let data = rules.data, count = rules.records.count
            result.constraintStreams[stream.path] = data == stream.bytes ? nil : data
            result.constraintStreams[String(stream.path.dropLast(4)) + "Header"] =
                count == stream.records.count ? nil : Data((0..<4).map { UInt8(truncatingIfNeeded: count >> (8 * $0)) })
            (result.board.rules, result.board.planeRules, result.board.maskRules) = result.decodedConstraints()
            // Violation and waiver records name rules by Rules6 position (B285).
            if !deleted.isEmpty {
                for (path, data) in try renumberedViolations(after: deleted) { result.constraintStreams[path] = data }
                result.board.waivedViolations = result.decodedWaivers()
            }
        }
        if let stack, let stream = boardStream {
            let data = stack.record
            result.constraintStreams[stream.path] = data == stream.bytes ? nil : data
            result.board = result.stackDecoded(onto: result.board)
        }
        return result
    }

    /// An imported profile-driven Width or DiffPairsRouting rule takes its widths from a profile of this board's stack.
    private func checkProfiles(_ texts: [Data]) throws {
        let targets = Dictionary(board.layerStack.impedanceProfiles.compactMap { p in p.id.map { (impedanceID($0), p.targetOhms) } }) { first, _ in first }
        for text in texts {
            // `range(of:)` refuses a repeated key or a Unicode twin, which would hide the value this check reads.
            let record = RuleRecord(prefix: Data(), text: text)
            func read(_ key: String) throws -> String? { try record.range(of: key).map(record.string) }
            let driven = try read("IMPEDANCEPROFILEDRIVEN"), id = try read("IMPEDANCEPROFILEID") ?? "", saved = try read("IMPEDANCEPROFILEVALUE")
            guard impedanceBool(driven) == true else { continue }
            let name = record.value("NAME") ?? ""
            guard let target = targets[impedanceID(id)] else {
                throw PcbConstraintEditError.refused("Imported rule “\(name)” takes its widths from impedance profile \(id.isEmpty ? "(none)" : id), which this board's layer stack does not have.")
            }
            // The cached copy must be the profile's target (as `retarget` keeps it), or the rule saves a stale value.
            if let saved, Double(saved.trimmingCharacters(in: .whitespaces)) != target {
                throw PcbConstraintEditError.refused("Imported rule “\(name)” saves the impedance target \(saved), not the profile's \(target.map { String($0) } ?? "(none)").")
            }
        }
    }

    /// The Board6 stack editor over the current stack bytes (each call decodes Board6 and its stack XML again).
    private func stackEditor() throws -> BoardStackEditor {
        guard let stream = source.stream("Board6/Data"), stream.problems.isEmpty, stream.records == [0..<stream.bytes.count] else {
            throw PcbConstraintEditError.refused("Board6/Data does not cut into one record.")
        }
        WorkCount.record(.board6, board.document)
        return try BoardStackEditor(record: constraintStreams[stream.path] ?? stream.bytes, source: stream.bytes,
                                    boardLayers: board.layers.ids.compactMap { board.layers[$0].map { ($0.layer.rawValue, $0.name) } })
    }

    /// What `applying([edit])` throws for each of `edits`, alone (nil: it applies), with Board6 decoded once for every stack
    /// edit (the Layer Stack tab probes each row on open). An edit that needs Rules6 checked, or is not a stack edit, runs
    /// `applying` itself.
    public func refusals(_ edits: [PcbConstraintEdit]) -> [(any Error)?] {
        // `applying([])` opens nothing.
        let opened = Result { _ = try applying([]); return try stackEditor() }
        return edits.map { edit in
            do {
                guard edit.isStackEdit else { _ = try applying([edit]); return nil }
                var stack = try opened.get()
                if try !stack.apply(edit).isEmpty { _ = try applying([edit]) }
                return nil
            } catch { return error }
        }
    }
}

extension Board {
    /// What the board has on `layer`: primitives, via ends, polygons (split planes included), decoded dimensions and, when
    /// `lands` (the layer is in the saved stack), pad and via lands saved for it; nil when nothing.
    ///
    /// A Multi-Layer pad in simple or top-middle-bottom mode, and a via with one diameter, store one inner land for every inner
    /// layer: removing a layer changes none of their saved geometry, and copper on the layer itself is checked as primitives.
    /// A full-stack pad (mode 2) or a `PadStack` entry saves a land for the layer itself; a via with a
    /// per-layer diameter mode spanning the layer has lands Swiftium does not decode, so it counts as a use.
    func uses(_ layer: PcbLayer, lands: Bool = true) -> String? {
        /// A table's objects as a user reads them, singular and plural.
        let nouns = ["tracks": ("track", "tracks"), "arcs": ("arc", "arcs"), "pads": ("pad", "pads"), "vias": ("via", "vias"), "fills": ("fill", "fills"),
                     "regions": ("region", "regions"), "shapeBasedRegions": ("shape-based region", "shape-based regions"), "texts": ("text", "texts"),
                     "bodies": ("component body", "component bodies")]
        for (kind, table) in primitiveTables {
            let n = (0..<table.slotCount).count { table.isLive($0) && table.header.layer[$0] == layer }
            if n > 0 { return counted(n, nouns[kind]?.0 ?? kind, nouns[kind]?.1 ?? kind) }
        }
        let spans = vias.ids.count { vias[$0].map { $0.startLayer == layer || $0.endLayer == layer } ?? false }
        if spans > 0 { return counted(spans, "via", "vias") + " starting or ending on it" }
        let pours = polygons.ids.count { polygons[$0]?.layer == layer }
        if pours > 0 { return counted(pours, "polygon", "polygons") }
        let drawn = dimensions.count { $0.layer == layer }
        if drawn > 0 { return counted(drawn, "dimension", "dimensions") }
        // Copper slots 0 Top, 1-30 Mid 1-30, 31 Bottom: only inner signal layers are removed, planes have no slot.
        guard lands, layer.rawValue >> 16 == 0x0100, layer.rawValue != 0x0100_0001, layer.rawValue != 0x0100_FFFF else { return nil }
        let slot = Int(layer.rawValue & 0xFFFF) - 1, multi = PcbLayer(0x0103_000F)
        var saved = 0, unknown = 0
        for id in pads.ids {
            guard let pad = pads[id], pad.header.layer == multi else { continue }
            let stack = pad.stack.flatMap { Int($0) < padStacks.count ? padStacks[Int($0)] : nil }
            if let stack, stack.entries.contains(where: { $0.layer == layer && ($0.sizeX > 0 || $0.sizeY > 0) }) { saved += 1; continue }
            guard pad.stackMode == 2 else { continue }
            guard let stack, slot <= stack.innerSizeX.count, slot <= stack.innerSizeY.count else { unknown += 1; continue }
            if slot < stack.removed.count, stack.removed[slot] { continue }
            if stack.innerSizeX[slot - 1] > 0 || stack.innerSizeY[slot - 1] > 0 { saved += 1 }
        }
        if saved > 0 { return counted(saved, "pad", "pads") + " with a land saved for this layer (full-stack or per-layer pad data)" }
        if unknown > 0 { return counted(unknown, "full-stack pad", "full-stack pads") + " whose per-layer lands cannot be read" }
        let order = copperLayers
        guard let at = order.firstIndex(of: layer) else { return nil }
        func crosses(_ via: Via) -> Bool {
            guard let a = order.firstIndex(of: via.startLayer), let b = order.firstIndex(of: via.endLayer) else { return false }
            return min(a, b) < at && at < max(a, b)
        }
        let perLayer = vias.ids.count { vias[$0].map { $0.nativeStackMode != nil && crosses($0) } ?? false }
        if perLayer > 0 { return counted(perLayer, "via", "vias") + " with per-layer diameters spanning it (their lands are not decoded)" }

        // The copper of each object on this layer: the shared inner land of a pad in simple or top-middle-bottom mode or of a
        // single-diameter via spanning it, and every plated hole barrel (round, square or slot), also where the land is removed or
        // absent. Two overlapping ones may be the only copper joining two objects there: they refuse, whatever their nets.
        // ponytail: bounding boxes of the rotated lands and barrels, a conservative overlap; exact outlines if it refuses real boards.
        typealias Box = (Double, Double, Double, Double)
        func box(_ cx: Double, _ cy: Double, _ w: Double, _ h: Double, degrees: Double) -> Box {
            let a = degrees * .pi / 180, hx = (abs(w * cos(a)) + abs(h * sin(a))) / 2, hy = (abs(w * sin(a)) + abs(h * cos(a))) / 2
            return (cx - hx, cy - hy, cx + hx, cy + hy)
        }
        func union(_ a: Box?, _ b: Box?) -> Box? {
            guard let a else { return b }
            guard let b else { return a }
            return (min(a.0, b.0), min(a.1, b.1), max(a.2, b.2), max(a.3, b.3))
        }
        var lands: [(name: String, box: Box)] = []
        for s in 0..<pads.slotCount where pads.isLive(s) {
            let pad = pads.columns.row(at: s, document: document)
            guard pad.header.layer == multi else { continue }
            let stack = pad.stack.flatMap { Int($0) < padStacks.count ? padStacks[Int($0)] : nil }
            var copper: Box?
            if pad.plated, pad.holeSize > 0 {
                // The barrel is centred on the hole (offsets move the land); a slot runs along the slot rotation.
                let length = stack?.holeShape == 2 ? max(pad.holeSize, stack!.slotLength) : pad.holeSize
                copper = box(Double(pad.x), Double(pad.y), Double(length), Double(pad.holeSize), degrees: pad.rotation + (stack?.slotRotation ?? 0))
            }
            // Full-stack lands saved for this layer refused above; a removed land leaves the barrel.
            let removed = stack.map { slot < $0.removed.count && $0.removed[slot] } ?? false
            let land = pad.stackMode == 0 ? pad.top : pad.middle
            if pad.stackMode < 2, !removed, land.sizeX > 0 || land.sizeY > 0 {
                let a = pad.rotation * .pi / 180
                var ox = 0.0, oy = 0.0
                if let stack, slot < stack.offsetX.count, slot < stack.offsetY.count { ox = Double(stack.offsetX[slot]); oy = Double(stack.offsetY[slot]) }
                copper = union(copper, box(Double(pad.x) + ox * cos(a) - oy * sin(a), Double(pad.y) + ox * sin(a) + oy * cos(a),
                                           Double(land.sizeX), Double(land.sizeY), degrees: pad.rotation))
            }
            if let copper { lands.append(("pad “\(pad.designator)” (Pads6 record \(s))", copper)) }
        }
        for s in 0..<vias.slotCount where vias.isLive(s) {
            let via = vias.columns.row(at: s, document: document)
            guard via.nativeStackMode == nil, crosses(via), via.diameter > 0 || via.holeSize > 0 else { continue }
            let r = Double(max(via.diameter, via.holeSize)) / 2, x = Double(via.x), y = Double(via.y)
            lands.append(("via (Vias6 record \(s))", (x - r, y - r, x + r, y + r)))
        }
        // A grid of the largest land's size: each land falls in at most 2 x 2 cells, so the pairs compared stay near-linear.
        struct Cell: Hashable { var x, y: Int }
        let cell = max(1, lands.map { max($0.box.2 - $0.box.0, $0.box.3 - $0.box.1) }.max() ?? 1)
        var grid: [Cell: [Int]] = [:]
        for (i, land) in lands.enumerated() {
            let b = land.box
            guard [b.0, b.1, b.2, b.3].allSatisfy({ $0.isFinite && abs($0 / cell) < 1e15 }) else { return "\(land.name), whose inner land cannot be placed" }
            for x in Int((b.0 / cell).rounded(.down))...Int((b.2 / cell).rounded(.down)) {
                for y in Int((b.1 / cell).rounded(.down))...Int((b.3 / cell).rounded(.down)) {
                    for j in grid[Cell(x: x, y: y), default: []] {
                        let o = lands[j].box
                        if b.0 <= o.2 && o.0 <= b.2 && b.1 <= o.3 && o.1 <= b.3 {
                            return "the overlapping inner lands of \(lands[j].name) and \(land.name), which may connect only there"
                        }
                    }
                    grid[Cell(x: x, y: y), default: []].append(i)
                }
            }
        }
        return nil
    }
}

extension PcbDocument {
    /// The primitive records naming `layer` by their saved layer bytes (legacy byte, V7 id, `V7_LAYER` text; a via's
    /// start and end), read independently of geometry decoding, so a record the decoders skip still counts; a record whose layer
    /// cannot be read counts too.
    func recordUse(_ layer: PcbLayer) -> String? {
        let specs: [(path: String, type: UInt8, block: Int, v7At: Int?, minimum: Int, text: Bool)] = [
            ("Tracks6/Data", 4, 0, 41, 1, false), ("Arcs6/Data", 1, 0, 52, 1, false), ("Vias6/Data", 3, 0, nil, 31, false),
            ("Fills6/Data", 6, 0, 42, 1, false), ("Texts6/Data", 5, 0, 226, 1, false), ("Pads6/Data", 2, 4, 114, 1, false),
            ("Regions6/Data", 11, 0, nil, 22, true), ("ShapeBasedRegions6/Data", 11, 0, nil, 22, true), ("ComponentBodies6/Data", 12, 0, nil, 22, true),
        ]
        var named = 0, unknown = 0
        for spec in specs {
            guard let stream = source.stream(spec.path) else { continue }
            stream.bytes.withUnsafeBytes { raw in
                for range in stream.records {
                    // Sub-block `spec.block`, each sub-block a uint32 length and its payload, bounds checked.
                    var o = range.lowerBound + 1, block: Range<Int>?
                    for n in 0...spec.block {
                        guard o + 4 <= range.upperBound else { block = nil; break }
                        let end = o + 4 + Int(raw.le(o, UInt32.self))
                        guard end <= range.upperBound else { block = nil; break }
                        if n == spec.block { block = o + 4..<end }
                        o = end
                    }
                    guard raw[range.lowerBound] == spec.type, let block, block.count >= spec.minimum else { unknown += 1; continue }
                    let p = UnsafeRawBufferPointer(rebasing: raw[block])
                    var layers = [PcbLayer(legacy: p[0], v7: spec.v7At.flatMap { p.count >= $0 + 4 ? p.le($0, UInt32.self) : nil })]
                    if spec.type == 3 { layers += [PcbLayer(legacy: p[29]), PcbLayer(legacy: p[30])] }
                    if spec.text {
                        let end = 22 + Int(p.le(18, UInt32.self))
                        guard end <= p.count else { unknown += 1; continue }
                        if let token = previewProperties(Data(p[22..<end]), offset: 0)["V7_LAYER"] {
                            guard let parsed = PcbLayer(token: token.trimmingCharacters(in: .whitespaces)) else { unknown += 1; continue }
                            layers[0] = parsed
                        }
                    }
                    if layers.contains(layer) { named += 1 }
                }
            }
        }
        if let stream = source.stream("Polygons6/Data") {
            for range in stream.records {
                let token = previewProperties(stream.bytes.withUnsafeBytes { Data($0[range]) }, offset: 4)["LAYER"]
                guard let parsed = token.flatMap({ PcbLayer(token: $0.trimmingCharacters(in: .whitespaces)) }) else { unknown += 1; continue }
                if parsed == layer { named += 1 }
            }
        }
        return named > 0 ? counted(named, "primitive record", "primitive records") : unknown > 0 ? counted(unknown, "primitive record", "primitive records") + " whose layer cannot be read" : nil
    }

    /// The Dimensions6 records naming `layer` in a layer key (`LAYER`, `LAYER_V7`, `DIMENSIONLAYER`, `DIMENSIONLAYER_V7`),
    /// every record, decoded geometry or not; a record without a readable layer key counts too, as its layer is unknown.
    func dimensionUse(_ layer: PcbLayer) -> String? {
        guard let stream = source.stream("Dimensions6/Data") else { return nil }
        var named = 0, unknown = 0
        for range in stream.records {
            let p = previewProperties(stream.bytes.withUnsafeBytes { Data($0[range]) }, offset: 6)
            let layers = ["LAYER", "LAYER_V7", "DIMENSIONLAYER", "DIMENSIONLAYER_V7"].compactMap { p[$0] }
            let parsed = layers.compactMap { PcbLayer(token: $0.trimmingCharacters(in: .whitespaces)) }
            if parsed.isEmpty || parsed.count < layers.count { unknown += 1 } else if parsed.contains(layer) { named += 1 }
        }
        return named > 0 ? counted(named, "dimension record", "dimension records") : unknown > 0 ? counted(unknown, "dimension record", "dimension records") + " whose layer cannot be read" : nil
    }
}

extension PcbDocument {
    /// Read-only Components6 catalog identity; never inferred from a footprint name alone.
    public var componentCatalogIdentities: [UInt32: (itemGUID: String, revisionGUID: String, library: String, table: String, item: String)] {
        guard let stream = source.stream("Components6/Data") else { return [:] }
        return stream.bytes.withUnsafeBytes { raw in
            var identities: [UInt32: (String, String, String, String, String)] = [:]
            for (slot, range) in stream.records.enumerated() where board.components.isLive(slot) {
                let p = UnsafeRawBufferPointer(rebasing: raw[range.lowerBound + 4..<range.upperBound])
                let values = Values(p, ["ITEMGUID", "ITEMREVISIONGUID", "SOURCECOMPONENTLIBRARY", "SOURCELIBREFERENCE",
                                        "SOURCECOMPLIBRARYIDENTIFIER", "SOURCECOMPDESIGNITEMID", "SOURCEFOOTPRINTLIBRARY"])
                let parameters = board.componentParameters[UInt32(slot)] ?? [:]
                let table = parameters.first { $0.key.caseInsensitiveCompare("Database Table Name") == .orderedSame }?.value ?? ""
                let library = values.string(4).isEmpty ? values.string(2) : values.string(4)
                let item = values.string(5).isEmpty ? values.string(3) : values.string(5)
                let footprintOnly = library.isEmpty && item.isEmpty
                identities[UInt32(slot)] = (values.string(0), values.string(1), footprintOnly ? values.string(6) : library,
                                           table, footprintOnly ? board.components.columns.pattern[slot] : item)
            }
            return identities
        }
    }
}

/// Pipeline step 5: checks every net, polygon and component reference of the primitives and
/// polygons against the live rows of its table, and every layer against the board's layer
/// list. Unresolved references are cleared; unknown layers stay as stored.
/// Problems come in table order, then record order.
private struct Linker {
    let cut: PcbRecordCut
    let nets: [Bool], polygons: [Bool], components: [Bool]
    let layers: Set<PcbLayer>

    init(board: Board, cut: PcbRecordCut) {
        func live<S>(_ table: Table<S>) -> [Bool] { (0..<table.slotCount).map(table.isLive) }
        self.cut = cut
        nets = live(board.nets)
        polygons = live(board.polygons)
        components = live(board.components)
        layers = Set(board.layers.ids.lazy.map { board.layers[$0]!.layer })
    }

    func resolves(_ slot: UInt32, in live: [Bool]) -> Bool {
        slot == .max || (Int(slot) < live.count && live[Int(slot)])
    }

    func link(_ board: inout Board) -> [RecordProblem] {
        var problems: [RecordProblem] = []
        func problem(_ source: SourceRecord?, _ reason: RecordProblem.Reason) {
            let path = source.map { cut.streams[Int($0.stream)].path } ?? ""
            problems.append(RecordProblem(path: path, range: source?.range ?? 0..<0, reason: reason))
        }
        func layer(_ layer: PcbLayer, _ source: SourceRecord?) {
            if !layers.contains(layer) { problem(source, .unknownLayer(layer.rawValue)) }
        }

        func primitives<S: PrimitiveStorage>(_ table: inout Table<S>) {
            // Scans whole pages: `Column`'s subscript is not specialized outside its module.
            let h = table.columns.header
            var bad: [(slot: Int, net: Bool, polygon: Bool, component: Bool, layer: Bool)] = []
            var known: PcbLayer?  // primitives come in runs on one layer
            for page in h.layer.pages.indices {
                let (layer, net, polygon, component) =
                    (h.layer.pages[page], h.net.pages[page], h.polygon.pages[page], h.component.pages[page])
                for i in layer.indices {
                    let badNet = !resolves(net[i], in: nets)
                    let badPolygon = polygon[i] != ID<Polygon>.boardOutlineSlot && !resolves(polygon[i], in: polygons)
                    let badComponent = !resolves(component[i], in: components)
                    let badLayer = layer[i] != known && !layers.contains(layer[i])
                    if !badLayer { known = layer[i] }
                    if badNet || badPolygon || badComponent || badLayer {
                        bad.append((page * Column<PcbLayer>.pageSize + i, badNet, badPolygon, badComponent, badLayer))
                    }
                }
            }
            for (s, badNet, badPolygon, badComponent, badLayer) in bad where table.isLive(s) {
                let (net, polygon, component, l) = (h.net[s], h.polygon[s], h.component[s], h.layer[s])
                let id = ID<S.Row>(table.document, UInt32(s))!
                let source = table.source(of: id)
                var row = table[id]!
                if badNet {
                    problem(source, .unresolved("net", net))
                    row.header.net = nil
                }
                if badPolygon {
                    problem(source, .unresolved("polygon", polygon))
                    row.header.polygon = nil
                }
                if badComponent {
                    problem(source, .unresolved("component", component))
                    row.header.component = nil
                }
                if badLayer { problem(source, .unknownLayer(l.rawValue)) }
                try! table.update(id, to: row)
            }
        }
        primitives(&board.tracks)
        primitives(&board.arcs)
        primitives(&board.pads)
        primitives(&board.vias)
        primitives(&board.fills)
        primitives(&board.regions)
        primitives(&board.shapeBasedRegions)
        primitives(&board.texts)
        primitives(&board.bodies)

        // Via spans: legacy layer bytes.
        let vias = board.vias.columns
        for page in vias.startLayer.pages.indices {
            for (i, (start, end)) in zip(vias.startLayer.pages[page], vias.endLayer.pages[page]).enumerated()
            where !layers.contains(start) || !layers.contains(end) {
                let s = page * Column<PcbLayer>.pageSize + i
                guard board.vias.isLive(s) else { continue }
                let source = board.vias.source(of: ID(board.document, UInt32(s))!)
                layer(start, source)
                layer(end, source)
            }
        }
        for id in Array(board.polygons.ids) {
            var polygon = board.polygons[id]!
            let source = board.polygons.source(of: id)
            layer(polygon.layer, source)
            if let net = polygon.net, !resolves(net.slot, in: nets) {
                problem(source, .unresolved("net", net.slot))
                polygon.net = nil
                try! board.polygons.update(id, to: polygon)
            }
        }
        for id in board.components.ids {
            layer(board.components[id]!.layer, board.components.source(of: id))
        }
        return problems
    }
}

/// "1 track", "2 tracks": a count with its noun's singular or plural, for refusal texts.
func counted(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }
