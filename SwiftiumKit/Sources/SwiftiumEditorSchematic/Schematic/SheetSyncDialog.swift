import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

/// Design > Synchronize Sheet Entries and Ports (`ProjectSession.sheetSyncPlan`): the differences between a sheet symbol and
/// its child sheet, each with a checkbox and a direction, and an unmatched entry optionally paired with an unmatched port (a
/// rename). Apply makes one undo step per changed sheet.
@MainActor @Observable public final class SheetSyncDialog: Identifiable {
    public let id = UUID()
    public let session: ProjectSession
    public let sheet, child: String
    public let symbol: SchematicNodeID
    public internal(set) var plan: SheetSyncPlan?
    public private(set) var busy = false
    public var message: String?
    /// Checked rows by `Row.id`, their direction (true: Entry -> Port) and an entry row's paired port name.
    public var checked: Set<String> = []
    public var toPort: [String: Bool] = [:]
    public var pairs: [String: String] = [:]

    public init(session: ProjectSession, sheet: String, symbol: SchematicNodeID, child: String) {
        self.session = session; self.sheet = sheet; self.symbol = symbol; self.child = child
    }
    /// The rows shown: a port paired with an entry row is not listed on its own.
    public var rows: [SheetSync.Row] {
        let paired = Set(pairs.values.map { $0.uppercased() })
        return (plan?.rows ?? []).filter { $0.entry != nil || !paired.contains($0.port?.uppercased() ?? "") }
    }
    /// The ports an entry-only row can pair with: unmatched ones not paired with another row.
    public func unmatchedPorts(for row: SheetSync.Row) -> [String] {
        let taken = Set(pairs.filter { $0.key != row.id }.values.map { $0.uppercased() })
        return (plan?.rows ?? []).filter { $0.entry == nil }.compactMap(\.port).filter { !taken.contains($0.uppercased()) }
    }
    /// Whether a row has both directions: a type difference or a pair (a missing side is only added).
    public func hasBothDirections(_ row: SheetSync.Row) -> Bool { row.port != nil && row.entry != nil || pairs[row.id] != nil }
    public func direction(_ row: SheetSync.Row) -> Bool { hasBothDirections(row) ? toPort[row.id] ?? true : row.port == nil }
    public var canApply: Bool { !busy && rows.contains { checked.contains($0.id) } }

    public func refresh() async {
        guard !busy else { return }
        busy = true; plan = nil; message = nil; defer { busy = false }
        do {
            let plan = try await session.sheetSyncPlan(sheet: sheet, symbol: symbol, child: child)
            self.plan = plan; checked = Set(plan.rows.map(\.id)); toPort = [:]; pairs = [:]
            if plan.rows.isEmpty { message = "The sheet entries and ports match." }
        } catch { message = String(describing: error) }
    }
    public func apply() async -> Bool {
        guard canApply, let plan else { return false }
        let actions = rows.filter { checked.contains($0.id) }.map { row in
            SheetSync.Action(entry: row.entry, port: row.port ?? pairs[row.id], toPort: direction(row))
        }
        busy = true
        do { try await session.synchronizeSheet(plan, actions); busy = false; return true }
        catch {
            // The plan stays for another try; a sheet changed since it was made: a fresh list, with the reason shown.
            busy = false
            let why = String(describing: error)
            if case .staleVersion? = error as? CommandError { await refresh() }
            else if error as? CommandError == .refused(reason: SheetSyncPlan.staleRefusal) { await refresh() }
            message = why; return false
        }
    }
}
