import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

/// The BOM tab's BomDoc authoring (DF-1145, DF-1219): Apply, Undo and Redo each step the tab's pooled `BomDocEditingSession`
/// (`DocumentStore.bomDocEditor`, history across Applies, crash recovery) and save at once, then the tab re-reads.
@MainActor @Observable public final class BomDocEditModel {
    public private(set) var error: String?
    public private(set) var busy = false
    private let url: URL
    private let store: DocumentStore
    private let reload: @MainActor () -> Void

    public init(url: URL, store: DocumentStore, reload: @escaping @MainActor () -> Void) { self.url = url; self.store = store; self.reload = reload }

    /// The edits that turn `bom` into the drafts: only changed header values. Empty text for CURRENCY or a quantity that is not a number is passed on to be refused.
    public static func edits(for table: BomTable, currency: String, productionQuantity: String) -> [BomDocEdit] {
        var edits: [BomDocEdit] = []
        func header(_ key: String) -> String { table.headerValue(key) }
        if currency != header("CURRENCY") { edits.append(.setCurrency(currency)) }
        if productionQuantity != header("PRODUCTIONQUANTITY") { edits.append(.setProductionQuantity(Int(productionQuantity) ?? 0)) }
        return edits
    }

    /// The catalog item whose solutions the BOM tab lists: exactly one selected stored line (a derived line has no catalog item yet).
    public static func solutionsItem(in table: BomTable, selection: Set<Int>) -> Int? {
        guard selection.count == 1, let line = table.lines.first(where: { selection.contains($0.id) }), !line.derived else { return nil }
        return line.id
    }

    /// What a solution row offers: pin or unpin the default, and remove only a hand-typed one.
    public enum SolutionAction: Sendable, Equatable { case setDefault, clearDefault, remove }
    public static func actions(for solution: BomSolution) -> [SolutionAction] {
        (solution.isDefault ? [.clearDefault] : [.setDefault]) + (solution.manual ? [.remove] : [])
    }
    public static func edit(_ action: SolutionAction, item: Int, solution: BomSolution) -> BomDocEdit {
        switch action {
        case .setDefault: .setDefaultSolution(item: item, choice: solution.index)
        case .clearDefault: .setDefaultSolution(item: item, choice: nil)
        case .remove: .removeManualSolution(item: item, choice: solution.index)
        }
    }

    /// The "Add Manual Solution" form: manufacturer and part number are required, the unit price is a plain number (empty: 0).
    public struct SolutionForm: Sendable, Equatable {
        public var manufacturer = "", partNumber = "", supplier = "", supplierPartNumber = "", unitPrice = ""
        public init() {}
        /// One price break at quantity 1, like the CLI's `--add-manual-solution`; the text is the refusal.
        public func solution() -> Result<ManualSolution, SolutionFormError> {
            let price = unitPrice.trimmingCharacters(in: .whitespaces)
            guard !manufacturer.trimmingCharacters(in: .whitespaces).isEmpty, !partNumber.trimmingCharacters(in: .whitespaces).isEmpty else {
                return .failure(.init(text: "Manufacturer and Manufacturer Part Number are required"))
            }
            // Decimal(string:) accepts a numeric prefix ("1.5x"), so the whole text is checked first.
            guard price.isEmpty || price.range(of: #"^(\d+\.?\d*|\.\d+)$"#, options: .regularExpression) != nil,
                  let value = price.isEmpty ? 0 : Decimal(string: price, locale: Locale(identifier: "en_US_POSIX")) else {
                return .failure(.init(text: "Unit price is a plain number"))
            }
            return .success(ManualSolution(manufacturer: manufacturer, partNumber: partNumber, supplier: supplier,
                                           supplierPartNumber: supplierPartNumber, priceBreaks: [.init(quantity: 1, price: value)]))
        }
    }
    public struct SolutionFormError: Error, Sendable, Equatable { public var text: String }

    /// One action on a solution row: one transaction.
    @discardableResult public func perform(_ action: SolutionAction, item: Int, solution: BomSolution) async -> Bool {
        await commit([Self.edit(action, item: item, solution: solution)])
    }
    /// Adds the form's solution as one transaction; a refused form shows its text and writes nothing.
    @discardableResult public func addSolution(item: Int, form: SolutionForm) async -> Bool {
        switch form.solution() {
        case .success(let solution): return await commit([.addManualSolution(item: item, solution)])
        case .failure(let refusal): error = refusal.text; return false
        }
    }

    /// Applies and saves; true when the file changed (the tab was told to re-read). A refused edit leaves the file untouched.
    @discardableResult public func commit(_ edits: [BomDocEdit]) async -> Bool {
        guard !edits.isEmpty else { return false }
        return await change { editor in
            _ = try await editor.apply(edits.map(BomDocCommand.init), base: await editor.current.token, label: "BomDoc")
        }
    }
    /// Steps the history back or forward and saves the file as that state; false when there is nothing to step.
    @discardableResult public func undo() async -> Bool { await change { editor in
        guard await editor.state().undoCount > 0 else { throw Idle() }; _ = try await editor.undo() } }
    @discardableResult public func redo() async -> Bool { await change { editor in
        guard await editor.state().redoCount > 0 else { throw Idle() }; _ = try await editor.redo() } }

    private struct Idle: Error {}
    private func change(_ step: (BomDocEditingSession) async throws -> Void) async -> Bool {
        guard !busy else { return false }
        busy = true; error = nil
        defer { busy = false }
        var editor: BomDocEditingSession?
        do {
            editor = try await store.bomDocEditor(at: url)
            try await step(editor!)
            try await editor!.save()
            reload()
            return true
        } catch is Idle { return false
        } catch {
            // A refused or unsaved step leaves the file as it was; the session goes back to its saved state.
            if let editor, await editor.state().dirty { _ = try? await editor.discard() }
            self.error = String(describing: error); return false
        }
    }
}
