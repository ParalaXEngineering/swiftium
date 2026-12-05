// Paged column tables with stable slots (Architecture 3.1, 3.3).
import Synchronization

/// Names one open document. Every call to `init()` gives a new one, so two open files
/// never share an ID (Architecture 3.1).
public struct DocumentID: Hashable, Codable, Sendable {
    public let rawValue: UInt32
    private static let next = Atomic<UInt32>(1)
    public init() { rawValue = Self.next.add(1, ordering: .relaxed).oldValue }
}

/// A Swiftium ID: the row slot of one object in its kind's table, qualified by its document.
/// Slots are assigned in append order and never reused, not even after undo.
public struct ID<Kind>: Hashable, Codable, Sendable, CustomStringConvertible {
    public let document: DocumentID
    public let slot: UInt32

    /// Nil for the `none` slot that reference columns store for "no object". Importers use it
    /// to name a row by its file position before its table is built: a fresh table gives the
    /// n-th appended (or skipped) row slot n (Architecture 6.1).
    public init?(_ document: DocumentID, _ slot: UInt32) {
        guard slot != .none else { return nil }
        self.document = document
        self.slot = slot
    }

    public var description: String { "\(Kind.self)(\(slot))" }
}

extension UInt32 {
    /// The slot a reference column stores for "no object".
    static var none: UInt32 { .max }
}

/// The slot a reference column stores for `id`.
func slot<Kind>(_ id: ID<Kind>?, in document: DocumentID) -> UInt32 {
    guard let id else { return .none }
    precondition(id.document == document, "\(id) belongs to another document")
    return id.slot
}

/// Where a row's bytes came from (Architecture 2): a byte range of one stream of the
/// document's source, or `generated` for a row Swiftium created.
public struct SourceRecord: Hashable, Sendable {
    /// Index into the document's source stream list; `UInt32.max` when generated.
    public var stream: UInt32
    public var start: UInt32
    public var end: UInt32

    public init(stream: UInt32, range: Range<Int>) {
        self.stream = stream
        start = UInt32(range.lowerBound)
        end = UInt32(range.upperBound)
    }

    public static let generated = SourceRecord(stream: .none, range: 0..<0)
    public var isGenerated: Bool { stream == .none }
    public var range: Range<Int> { Int(start)..<Int(end) }
}

/// One field of a table, cut into pages of `pageSize` rows. Copying a column shares its
/// pages; writing a row copies only that row's page when another version still holds it.
public struct Column<Element: Equatable & Sendable>: Sendable {
    public static var pageSize: Int { 1 << pageShift }
    @usableFromInline static var pageShift: Int { 12 }

    /// Every page but the last is full. Published versions share these buffers read-only.
    public private(set) var pages: [ContiguousArray<Element>] = []
    public private(set) var count = 0

    public init() {}

    /// Inlinable so readers in other modules (index, renderer) get it specialized.
    @inlinable public subscript(slot: Int) -> Element {
        pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)]
    }

    /// Published versions share unchanged page buffers. Compare while both buffers are alive.
    public func sharesPage(_ index: Int, with other: Self) -> Bool {
        guard pages.indices.contains(index), other.pages.indices.contains(index), pages[index].count == other.pages[index].count else { return false }
        return pages[index].withUnsafeBufferPointer { first in
            other.pages[index].withUnsafeBufferPointer { second in first.baseAddress == second.baseAddress }
        }
    }

    /// Writes `value` at `slot`, appending when `slot == count`. An equal value is not
    /// written, so a field the edit did not change never copies its page. `replacingEqual` also retains runtime state
    /// that content equality does not compare (for example a library item's staging allocators).
    @_transparent mutating func store(_ value: Element, at slot: Int, replacingEqual: Bool = false) {
        if slot == count {
            if count & (Self.pageSize - 1) == 0 {
                pages.append([])
                // The first page grows from empty: most tables (each footprint of a library, layers, nets) hold a few rows,
                // and a full page per column cost MBs per board. Later pages are reserved whole.
                if count > 0 { pages[pages.count - 1].reserveCapacity(Self.pageSize) }
            } else if count < Self.pageSize, pages[0].count == pages[0].capacity {
                // Doubling capped at `pageSize`, so a full first page holds `pageSize` slots like the others.
                pages[0].reserveCapacity(Swift.min(Self.pageSize, 2 * pages[0].capacity))
            }
            pages[pages.count - 1].append(value)
            count += 1
        } else if replacingEqual || self[slot] != value {
            pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] = value
        }
    }
}

/// Equal pages hold equal values at every slot.
extension Column: Equatable {}

// Debug compiles each file apart: `store` called from another file (every row storage) runs unspecialized and looks up the
// pages' array metadata on each call, most of a 265k-track import. These concrete entry points get it inlined (`@_transparent`
// inlines within this file only), with the metadata of concrete types cached.
extension Column where Element == Int64 { mutating func store(_ value: Element, at slot: Int) { store(value, at: slot, replacingEqual: false) } }
extension Column where Element == Bool { mutating func store(_ value: Element, at slot: Int) { store(value, at: slot, replacingEqual: false) } }
extension Column where Element == String { mutating func store(_ value: Element, at slot: Int) { store(value, at: slot, replacingEqual: false) } }
extension Column where Element == UInt32 { mutating func store(_ value: Element, at slot: Int) { store(value, at: slot, replacingEqual: false) } }
extension Column where Element == UInt16 { mutating func store(_ value: Element, at slot: Int) { store(value, at: slot, replacingEqual: false) } }
extension Column where Element == UInt8 { mutating func store(_ value: Element, at slot: Int) { store(value, at: slot, replacingEqual: false) } }
extension Column where Element == Double { mutating func store(_ value: Element, at slot: Int) { store(value, at: slot, replacingEqual: false) } }
extension Column where Element == PcbLayer { mutating func store(_ value: Element, at slot: Int) { store(value, at: slot, replacingEqual: false) } }

// The same for reads: Debug runs the generic subscript unspecialized in every module, and each call looks up the metadata of
// `ContiguousArray<Element>` and its array in the runtime's hash map (about a tenth of the CPU of a TI board open: scene
// build, spatial index, picker). Concrete types read through these instead (cached metadata); Release inlines both alike.
extension Column where Element == Int { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == Int64 { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == Int64? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == Int? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == Bool { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == String { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == String? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == Bool? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == UInt32 { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == UInt32? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == UInt16 { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == UInt16? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == UInt8 { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == UInt8? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == Double { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == PcbLayer { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == PadShape { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == PcbComponentKind { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == Range<UInt32> { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == SourceRecord { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == PcbText.Frame? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == PcbText.Inversion? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == PCBMaskSettings? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == [Int64]? { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == PolygonPour { @inlinable public subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }
extension Column where Element == ContourSpan { subscript(slot: Int) -> Element { pages[slot >> Self.pageShift][slot & (Self.pageSize - 1)] } }

/// The columns of one kind of row: reads a row from its columns and writes it back.
public protocol RowStorage: Sendable {
    associatedtype Row: Sendable
    init()
    func row(at slot: Int, document: DocumentID) -> Row
    /// Writes every field at `slot`; `slot` is at most the current row count.
    mutating func store(_ row: Row, at slot: Int, document: DocumentID)
}

/// Hands out slots for one table of one document, shared by all its versions, so a slot
/// taken by a version that was later undone is never handed out again.
final class SlotCounter: Sendable {
    private let next: Atomic<UInt32>
    init(next: UInt32 = 0) { self.next = Atomic(next) }
    /// The slot `take` hands out next.
    var peek: UInt32 { next.load(ordering: .relaxed) }
    private let edits = Atomic<UInt64>(1)
    func revision() -> UInt64 { edits.add(1,ordering:.relaxed).oldValue }
    func take() -> Int {
        let slot = next.add(1, ordering: .relaxed).oldValue
        precondition(slot != .none, "table full")
        return Int(slot)
    }
}

/// One table of a document version (Architecture 3.3): a value; copies share pages.
/// A row keeps its slot when edited; a removed row leaves a dead slot, so IDs never move.
public struct Table<Storage: RowStorage>: Sendable {
    public typealias Row = Storage.Row

    public let document: DocumentID
    /// The rows sit behind one copy-on-write box, so a table (and a 13-table `Board`) stays a few words wide. Inline, a
    /// board was 3 KB, and Debug frames keep a slot per copy: library edits took 150-270 KB frames and overflowed the
    /// 512 KB stack of a cooperative thread.
    /// `slotVersions`: by page, the revision of each slot's last write after its append (an update, a removal, a fork's
    /// append), 0 for none; only pages with such a write have one (`slotsThatMayDiffer`).
    private struct State { var columns = Storage(), sources = Column<SourceRecord>(), live = Column<Bool>(), pageVersions: [UInt64] = [], slotVersions: [Int: [UInt64]] = [:], count = 0 }
    private final class Box: @unchecked Sendable {  // Mutated only through `state`, once uniquely referenced.
        var state: State
        init(_ state: State) { self.state = state }
    }
    private var box = Box(State())
    private var state: State {
        _read { yield box.state }
        _modify { if !isKnownUniquelyReferenced(&box) { box = Box(box.state) }; yield &box.state }
    }
    /// Read-only for renderers and codecs; dead slots hold stale values (check `contains`).
    public var columns: Storage { _read { yield box.state.columns } }
    public var sources: Column<SourceRecord> { _read { yield box.state.sources } }
    /// Whether each slot holds a row (`isLive`), for whole-page scans.
    public var live: Column<Bool> { _read { yield box.state.live } }
    private let counter = SlotCounter()
    /// A fork's own slots (`forked`); nil: the shared `counter`'s.
    private var slots: SlotCounter?
    private var pageVersions: [UInt64] { box.state.pageVersions }
    /// Number of live rows.
    public var count: Int { box.state.count }

    public init(document: DocumentID) { self.document = document }

    /// Whether `other` is a version of this table, so a slot names the same object in both: edits and undo keep a table's
    /// slots, a reparse starts a new table whose slots name other objects.
    public func isVersion(of other: Self) -> Bool { counter === other.counter }
    /// A throwaway copy (an editor's preview) whose new rows take slots of its own, so the document's next slots stay unused.
    /// It stays a version of this table (pages compare), but its new slots may name other records in later versions.
    public func forked() -> Self { var copy = self; copy.slots = SlotCounter(next: (slots ?? counter).peek); return copy }

    /// A page revision includes row, source and liveness changes and is shared across value snapshots.
    public func sharesContentPage(_ page: Int,with other: Self) -> Bool {
        isVersion(of:other) && pageVersions.indices.contains(page) && other.pageVersions.indices.contains(page) && pageVersions[page] == other.pageVersions[page]
    }
    public func sharesContent(with other: Self) -> Bool { isVersion(of:other) && slotCount == other.slotCount && pageVersions == other.pageVersions }
    private mutating func changed(_ slot: Int) {
        let page = slot / Column<Bool>.pageSize, revision = counter.revision()
        while pageVersions.count <= page { state.pageVersions.append(0) }
        state.pageVersions[page] = revision
        Self.record(revision, at: slot, in: &state)
    }
    private static func record(_ revision: UInt64, at slot: Int, in state: inout State) {
        state.slotVersions[slot / Column<Bool>.pageSize, default: [UInt64](repeating: 0, count: Column<Bool>.pageSize)][slot % Column<Bool>.pageSize] = revision
    }

    /// The slots whose row or liveness may differ from `other`'s, ascending: those whose last writes differ, on the pages the
    /// two do not share. Every other slot holds the same row and liveness in both (a slot's last write is one event, a revision
    /// names one event; a slot written only by its append got it from the one append that took it, or from a fork's, which
    /// is recorded). Nil when `other` is not a version of this table or the slot counts differ; with `growing`, this table
    /// may have more slots: those `other` lacks are listed too (appended since; an append records no revision).
    public func slotsThatMayDiffer(from other: Self, growing: Bool = false) -> [Int]? {
        guard isVersion(of: other), slotCount == other.slotCount || growing && slotCount > other.slotCount else { return nil }
        let size = Column<Bool>.pageSize, mine = box.state.slotVersions, theirs = other.box.state.slotVersions, shared = other.slotCount
        var slots: [Int] = []
        for page in 0..<(shared + size - 1) / size where !sharesContentPage(page, with: other) {
            let a = mine[page], b = theirs[page]
            guard a != b else { continue }
            var i = 0 // `while`: Debug iterates a range through generic witnesses
            while i < size && page * size + i < shared {
                if (a?[i] ?? 0) != (b?[i] ?? 0) { slots.append(page * size + i) }
                i += 1
            }
        }
        return slots + Array(shared..<slotCount)
    }

    /// Retained bytes of `page`'s per-slot revisions (`slotsThatMayDiffer`); 0 when it has none.
    public func slotVersionBytes(ofPage page: Int) -> Int { box.state.slotVersions[page] == nil ? 0 : Column<Bool>.pageSize * MemoryLayout<UInt64>.stride }

    public func sharesLivePage(_ index: Int, with other: Self) -> Bool { live.sharesPage(index, with: other.live) }

    /// Number of slots, live or dead: the bound of every column.
    public var slotCount: Int { live.count }

    @discardableResult
    public mutating func append(_ row: Row, source: SourceRecord = .generated) -> ID<Row> {
        let slot = (slots ?? counter).take()
        // One state access per row, not one per column (an importer appends every record: Debug pays per generic access).
        if !isKnownUniquelyReferenced(&box) { box = Box(box.state) }
        Self.append(row, source, at: slot, document, counter, forked: slots != nil, to: &box.state)
        return ID(document, UInt32(slot))!
    }

    /// `append` on the uniquely held state, `changed` inlined.
    private static func append(_ row: Row, _ source: SourceRecord, at slot: Int, _ document: DocumentID, _ counter: SlotCounter, forked: Bool, to state: inout State) {
        // Slots taken by versions that were undone stay dead here; fill them with this row.
        while state.live.count <= slot {
            let fill = state.live.count, page = fill / Column<Bool>.pageSize
            state.columns.store(row, at: fill, document: document)
            state.sources.store(fill == slot ? source : .generated, at: fill)
            state.live.store(fill == slot, at: fill)
            while state.pageVersions.count <= page { state.pageVersions.append(0) }
            state.pageVersions[page] = counter.revision()
            // A fork's slot may be taken again by the document (`slotsThatMayDiffer`).
            if forked { record(state.pageVersions[page], at: fill, in: &state) }
        }
        state.count += 1
    }

    /// Takes the next slot without a row, so later rows keep their file-order slots when an
    /// importer cannot decode a record. The slot stays dead.
    public mutating func skipSlot() { _ = (slots ?? counter).take() }

    /// Whether `slot` holds a live row; false past the end.
    public func isLive(_ slot: Int) -> Bool { slot < live.count && live[slot] }

    public func contains(_ id: ID<Row>) -> Bool {
        id.document == document && Int(id.slot) < live.count && live[Int(id.slot)]
    }

    /// The row, or nil when the ID is dead, unknown here or from another document.
    public subscript(id: ID<Row>) -> Row? {
        contains(id) ? columns.row(at: Int(id.slot), document: document) : nil
    }

    public func source(of id: ID<Row>) -> SourceRecord? {
        contains(id) ? sources[Int(id.slot)] : nil
    }

    /// Replaces the row in place. Its source record stays: the preserving writer patches it.
    public mutating func update(_ id: ID<Row>, to row: Row) throws(CommandError) {
        guard contains(id) else { throw .invalidArgument("no \(id) in this version") }
        state.columns.store(row, at: Int(id.slot), document: document)
        changed(Int(id.slot))
    }

    public mutating func remove(_ id: ID<Row>) throws(CommandError) {
        guard contains(id) else { throw .invalidArgument("no \(id) in this version") }
        state.live.store(false, at: Int(id.slot))
        changed(Int(id.slot))
        state.count -= 1
    }

    /// Live IDs in slot order, which is file order for imported rows.
    public var ids: some Sequence<ID<Row>> {
        (0..<live.count).lazy.filter { live[$0] }.map { ID(document, UInt32($0))! }
    }
}

extension Table where Storage: Equatable {
    /// Every slot equal, live or dead (each column and the liveness), in the same document: then every live row and ID is
    /// equal. Compares column pages, not rebuilt rows (a fresh parse of a large board shares no page). False does not mean a
    /// live row differs: dead slots keep stale values.
    public func sameSlots(as other: Self) -> Bool {
        document == other.document && box.state.live == other.box.state.live && box.state.columns == other.box.state.columns
    }
}
