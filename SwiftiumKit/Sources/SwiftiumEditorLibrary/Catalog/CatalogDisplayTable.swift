import Foundation
import SwiftiumModel
import SwiftiumSession

/// What one Records / Place Part cell shows, computed once (`CatalogDisplayTable`): the content the view draws, the one-line text
/// and the tooltip. A folded Suppliers / Documents cell is one line, its first entry and "+n" (owner default, plan A3), with every
/// entry in the tooltip.
public struct CatalogDisplayCell: Equatable, Sendable {
    /// A folded cell's first entry (`.text("")` when it has none).
    public let content: CatalogTableColumn.Content
    /// A folded cell's entries after the first; 0 for a plain cell.
    public let more: Int
    /// A folded cell's entries in order (the Mac Records grid draws one icon per entry); empty for a plain cell.
    public let entries: [CatalogTableColumn.Content]
    public let text: String
    public let help: String
    /// A plain cell (the view keeps the content's own link / supplier tooltip).
    public init(_ content: CatalogTableColumn.Content) {
        self.content = content; more = 0; entries = []; text = content.spoken
        switch content {
        case let .link(_, url), let .image(_, url): help = url.absoluteString
        default: help = content.spoken
        }
    }
    /// A folded cell: "first +n", the tooltip one entry per line.
    public init(folded contents: [CatalogTableColumn.Content]) {
        content = contents.first ?? .text(""); more = max(contents.count - 1, 0); entries = contents
        text = content.spoken + (more > 0 ? " +\(more)" : "")
        help = contents.map(\.spoken).joined(separator: "\n")
    }
}

extension CatalogTableColumn.Content {
    /// The plain-text form of a cell or a folded entry (its tooltip line, its spoken form).
    public var spoken: String {
        switch self {
        case let .supplier(name, part): part.isEmpty ? name : name + " " + part
        case let .link(label, _), let .image(label, _): label
        case let .text(text): text
        }
    }
}

/// Every cell of one table snapshot (`CatalogTableSnapshot`) for a set of shown columns, built once off the main actor (plan A3):
/// a keystroke only changes which rows show, a new snapshot (its serial) or other columns build a new one. Each column computes
/// once per distinct combination of the cells it reads (`distinct` counts them), so the Value column's parsing and a link
/// column's URL check run per value, not per row. Records keys its columns by table index, Place Part by its column id.
public final class CatalogDisplayTable<ColumnID: Hashable & Sendable>: Sendable {
    /// One shown column: the table columns it reads (positions in a record's cells) and its cell from their values.
    public struct Column: Sendable {
        public let id: ColumnID
        public let inputs: [Int]
        public let cell: @Sendable ([CatalogCell]) -> CatalogDisplayCell
        public init(id: ColumnID, inputs: [Int], cell: @escaping @Sendable ([CatalogCell]) -> CatalogDisplayCell) { self.id = id; self.inputs = inputs; self.cell = cell }
    }
    public let serial: UInt64
    /// Cell computations made (distinct values per block of 512 rows of a column, summed).
    public let distinct: Int
    private let rows: [CatalogRecordKey: Int]
    private let columns: [ColumnID: Int]
    /// Column-major: `cells[column * rowCount + row]`.
    private let cells: [CatalogDisplayCell]
    private let rowCount: Int

    public init(_ snapshot: CatalogTableSnapshot, columns: [Column]) {
        serial = snapshot.serial
        rows = Dictionary(snapshot.records.enumerated().map { ($1.key, $0) }) { first, _ in first }
        self.columns = Dictionary(columns.enumerated().map { ($1.id, $0) }) { first, _ in first }
        // Parallel blocks of one column's rows (the cell functions are pure; header parsing memoizes under a lock): a column of
        // distinct links per row (Documents) would otherwise bound the build. Each block memoizes its own values.
        let records = snapshot.records, count = records.count, chunk = 512, blocks = (count + chunk - 1) / chunk
        var computed = [Int](repeating: 0, count: columns.count * blocks)
        cells = Array(unsafeUninitializedCapacity: columns.count * count) { buffer, initialized in
            nonisolated(unsafe) let out = buffer
            computed.withUnsafeMutableBufferPointer { tally in
                nonisolated(unsafe) let tally = tally
                DispatchQueue.concurrentPerform(iterations: columns.count * blocks) { task in
                    let index = task / blocks, column = columns[index], start = (task % blocks) * chunk
                    var memo: [[CatalogCell]: CatalogDisplayCell] = [:]
                    for row in start..<min(start + chunk, count) {
                        let values = column.inputs.map { records[row].cells.indices.contains($0) ? records[row].cells[$0] : .null }
                        let cell = memo[values] ?? column.cell(values)
                        memo[values] = cell
                        (out.baseAddress! + index * count + row).initialize(to: cell)
                    }
                    tally[task] = memo.count
                }
            }
            initialized = columns.count * count
        }
        rowCount = count
        distinct = computed.reduce(0, +)
    }
    /// The cell of a record of this snapshot; nil for another record (a newer page) or a column it was not built for.
    public func cell(_ record: CatalogRecordKey, _ column: ColumnID) -> CatalogDisplayCell? {
        guard let row = rows[record], let index = columns[column] else { return nil }
        return cells[index * rowCount + row]
    }
}
