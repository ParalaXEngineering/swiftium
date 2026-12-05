import Foundation
import AltiumFormats
import SwiftiumModel

public enum AnnotationOrder: String, CaseIterable, Codable, Sendable {
    case upThenAcross = "Up then across"
    case downThenAcross = "Down then across"
    case acrossThenUp = "Across then up"
    case acrossThenDown = "Across then down"

    func precedes(_ a: SchematicPoint, _ b: SchematicPoint) -> Bool {
        switch self {
        case .upThenAcross: a.x != b.x ? a.x < b.x : a.y < b.y
        case .downThenAcross: a.x != b.x ? a.x < b.x : a.y > b.y
        case .acrossThenUp: a.y != b.y ? a.y < b.y : a.x < b.x
        case .acrossThenDown: a.y != b.y ? a.y > b.y : a.x < b.x
        }
    }
}

/// A read-only proposal. Its version tokens bind Accept to the sheets that supplied the displayed changes.
public struct AnnotationPlan: Sendable {
    public struct Change: Codable, Sendable, Equatable {
        public let path: String
        public let current: String
        public let proposed: String
    }
    public let changes: [Change]
    let resetOnly: Bool
    let reset: Bool
    let order: AnnotationOrder
    let sheet: String?
    let versions: [String: VersionToken]
}

extension SchematicEdit {
    /// Locking one numbered unit keeps its whole physical package together during annotation and reset.
    static func lockedAnnotationParts(_ sheets: [Schematic]) throws(CommandError) -> Set<SchematicNodeID> {
        let parts = sheets.flatMap { sheet in SchematicObjects(sheet).components.map { ($0, sheet.nodes[$0.id]!) } }
        let locked = parts.filter { !$0.0.isGraphical && ["T", "TRUE"].contains($0.1.properties["DESIGNATORLOCKED"]?.uppercased() ?? "") }.map(\.0)
        var result = Set(locked.map(\.id))
        let numbered = Dictionary(grouping: parts.map(\.0).filter { !$0.isGraphical && !$0.reference.hasSuffix("?") }, by: \.reference)
        for (reference, units) in numbered where units.contains(where: { $0.partCount > 1 }) {
            let first = units[0]
            guard units.allSatisfy({ $0.libraryReference == first.libraryReference && $0.comment == first.comment && $0.partCount == first.partCount }) else {
                throw .refused(reason: "\(reference) has conflicting package metadata. Resolve its library reference, comment and unit count before annotating.")
            }
            // Only distinct units of a verified multipart package inherit another unit's lock.
            if units.allSatisfy({ (1...$0.partCount).contains($0.currentPart) }),
               Set(units.map(\.currentPart)).count == units.count, units.contains(where: { result.contains($0.id) }) {
                result.formUnion(units.map(\.id))
            }
        }
        return result
    }

    static func checkAnnotationScope(_ sheets: [Schematic], reset: Bool = true,
                                     order: AnnotationOrder = .acrossThenDown, only selected: Set<Int>?) throws(CommandError) {
        guard let selected else { return }
        // Use the same package grouping as all-sheet annotation, including repeated unnumbered part IDs.
        let grouped = try annotate(sheets, reset: reset, order: order)
        let locked = try lockedAnnotationParts(sheets)
        var inside: Set<String> = [], outside: Set<String> = []
        for (index, sheet) in sheets.enumerated() {
            var proposed = sheet
            for case let .replace(id, node, _) in grouped[index] { try proposed.nodes.update(id, to: node) }
            let after = SchematicObjects(proposed)
            for part in SchematicObjects(sheet).components where !part.isGraphical && !locked.contains(part.id) && part.partCount > 1 && (reset || part.reference.hasSuffix("?")) {
                guard let next = after.component(part.id) else { continue }
                let key = next.libraryReference + "|" + next.reference
                if selected.contains(index) { inside.insert(key) } else { outside.insert(key) }
            }
        }
        if let package = inside.intersection(outside).sorted().first {
            throw .refused(reason: "Package \(package) has parts on another sheet. Annotate all project sheets together.")
        }
    }
    /// Standalone reset must not erase the only information distinguishing interleaved numbered multipart packages.
    public static func resetAnnotation(_ sheets: [Schematic], order: AnnotationOrder = .acrossThenDown,
                                       only selected: Set<Int>? = nil) throws(CommandError) -> [[SchematicEdit]] {
        // Validate the numbered packages before clearing, including locked repeated units.
        _ = try annotate(sheets, reset: true, order: order, only: selected)
        let locked = try lockedAnnotationParts(sheets)
        var cleared = sheets, edits = sheets.map { _ in [SchematicEdit]() }
        for (index, sheet) in sheets.enumerated() where selected == nil || selected!.contains(index) {
            let objects = SchematicObjects(sheet)
            for id in sheet.nodes.ids {
                guard let part = objects.component(id), !part.isGraphical, !locked.contains(id),
                      let designator = objects.children(of: id).first(where: { sheet.nodes[$0]?.record == .designator }),
                      var node = sheet.nodes[designator], case let .text(text) = node.content else { continue }
                var prefix = text; while let last = prefix.last, last.isNumber || last == "?" { prefix.removeLast() }
                node.content = .text(prefix + "?")
                if node != sheet.nodes[designator] {
                    edits[index].append(.replace(designator, node)); try cleared[index].nodes.update(designator, to: node)
                }
            }
        }
        for futureOrder in AnnotationOrder.allCases {
            let numbered = try annotate(cleared, order: futureOrder, only: selected)
            var packages: [String: String] = [:], owners: [String: String] = [:]
            for (index, sheet) in sheets.enumerated() where selected == nil || selected!.contains(index) {
                var proposed = cleared[index]
                for case let .replace(id, node, _) in numbered[index] { try proposed.nodes.update(id, to: node) }
                let before = SchematicObjects(sheet), after = SchematicObjects(proposed)
                for id in sheet.nodes.ids {
                    guard let part = before.component(id), !part.isGraphical, part.partCount > 1,
                          !part.reference.hasSuffix("?"), let next = after.component(id) else { continue }
                    let key = part.libraryReference + "|" + part.reference
                    let value = next.libraryReference + "|" + next.reference
                    if packages[key].map({ $0 != value }) == true || owners[value].map({ $0 != key }) == true {
                        throw .refused(reason: "Reset would lose the package identity of \(part.reference). Use Annotate with renumbering instead.")
                    }
                    packages[key] = value; owners[value] = key
                }
            }
        }
        return edits
    }
}

/// Sheets annotated and sheets refused at apply time. Behaves as the collection of applied sheets.
public struct AnnotationResult: RandomAccessCollection, Sendable {
    public var sheets: [(path: String, changes: [String])] = []
    public var refused: [(path: String, reason: String)] = []
    public init() {}
    public var startIndex: Int { 0 }
    public var endIndex: Int { sheets.count }
    public subscript(i: Int) -> (path: String, changes: [String]) { sheets[i] }
    /// Text for a popup or the CLI: applied count, then each refused sheet with its reason.
    public var summary: String {
        "\(sheets.count) sheet(s) annotated" + (refused.isEmpty ? "" : "; refused:\n" + refused.map { URL(filePath: $0.path).lastPathComponent + ": " + $0.reason }.joined(separator: "\n"))
    }
}

extension ProjectSession {
    private func prepareAnnotation(reset: Bool, resetOnly: Bool, order: AnnotationOrder, sheet: String?) async throws
        -> (AnnotationPlan, [SheetEditingSession], [DocumentSession<SchematicDocument>.Version], [[SchematicEdit]]) {
        if let lost = references.first(where: { $0.kind == "schdoc" && $0.status != .found }) {
            throw CommandError.refused(reason: "\(lost.path) is \(lost.status): annotate needs every sheet of the project")
        }
        var seen: Set<String> = []
        if let duplicate = sheets.first(where: { !seen.insert(DocumentStore.locator($0.path)).inserted }) {
            throw CommandError.refused(reason: "\(duplicate.lastPathComponent) is referenced more than once. Remove duplicate sheet references before annotating.")
        }
        let selected: Set<Int>?
        if let sheet {
            guard let index = sheets.firstIndex(where: { DocumentStore.locator($0.path) == DocumentStore.locator(sheet) }) else {
                throw CommandError.refused(reason: "The current sheet is no longer in this project")
            }
            selected = [index]
        } else { selected = nil }
        var editors: [SheetEditingSession] = [], versions: [DocumentSession<SchematicDocument>.Version] = []
        for url in sheets { let editor = try await sheetEditor(at: url.path); editors.append(editor); versions.append(await editor.current) }
        let documents = versions.map(\.document.schematic)
        let edits = try resetOnly ? SchematicEdit.resetAnnotation(documents, order: order, only: selected)
                                 : SchematicEdit.annotate(documents, reset: reset, order: order, only: selected)
        var changes: [AnnotationPlan.Change] = []
        for i in edits.indices where !edits[i].isEmpty {
            try await editors[i].session.authorizeMutation()
            let state = await editors[i].state()
            guard !state.saving && !state.closing else { throw CommandError.refused(reason: "\(sheets[i].lastPathComponent) is saving or closing") }
            if let reason = await editors[i].capability(edits[i], base: versions[i].token) {
                throw CommandError.refused(reason: "\(sheets[i].lastPathComponent): \(reason)")
            }
            for case let .replace(id, node, _) in edits[i] {
                if case let .text(old)? = documents[i].nodes[id]?.content, case let .text(new) = node.content {
                    changes.append(.init(path: sheets[i].path, current: old, proposed: new))
                }
            }
        }
        let plan = AnnotationPlan(changes: changes, resetOnly: resetOnly, reset: reset, order: order, sheet: sheet,
                                  versions: Dictionary(uniqueKeysWithValues: zip(sheets.map(\.path), versions.map(\.token))))
        return (plan, editors, versions, edits)
    }

    public func annotationPlan(reset: Bool = false, resetOnly: Bool = false, order: AnnotationOrder = .acrossThenDown,
                               sheet: String? = nil) async throws -> AnnotationPlan {
        try await prepareAnnotation(reset: reset, resetOnly: resetOnly, order: order, sheet: sheet).0
    }

    /// Every sheet is checked before publication; each changed sheet has one undo transaction. Other sheets reserve numbers
    /// even for current-sheet scope.
    /// Per-sheet transactions: a sheet refused at apply time (competing edit, saving) is reported in `refused` and the
    /// remaining sheets still apply. Revoked or lost control aborts the run.
    public func annotate(reset: Bool = false, resetOnly: Bool = false, order: AnnotationOrder = .acrossThenDown,
                         sheet: String? = nil, accepting: AnnotationPlan? = nil, as supplied: ControlLease? = nil) async throws -> AnnotationResult {
        try await annotate(reset: reset, resetOnly: resetOnly, order: order, sheet: sheet, accepting: accepting, as: supplied, preparing: nil)
    }
    func annotate(reset: Bool = false, resetOnly: Bool = false, order: AnnotationOrder = .acrossThenDown,
                  sheet: String? = nil, accepting: AnnotationPlan? = nil, as supplied: ControlLease? = nil,
                  preparing: (@Sendable () async -> Void)?) async throws -> AnnotationResult {
        let lease: ControlLease
        if let supplied { lease = supplied } else { lease = try await acquireControl(client: "Annotate") }
        do {
            try await ProjectFile.authorizeMutation(at: url, as: lease)
            let (plan, editors, versions, edits) = try await prepareAnnotation(reset: reset, resetOnly: resetOnly, order: order, sheet: sheet)
            if let accepting {
                guard accepting.versions == plan.versions, accepting.reset == reset, accepting.resetOnly == resetOnly,
                      accepting.order == order, accepting.sheet == sheet, accepting.changes == plan.changes else {
                    throw CommandError.refused(reason: "Sheets changed since the changes list was prepared. Update Changes List before accepting.")
                }
            }
            var result = AnnotationResult()
            for i in edits.indices where !edits[i].isEmpty {
                do {
                    try await ProjectFile.authorizeMutation(at: url, as: lease)
                    _ = try await editors[i].apply(edits[i], base: versions[i].token, label: resetOnly ? "Reset Annotation" : "Annotate", controlledBy: lease, preparing: preparing)
                } catch let CommandError.refused(reason) {
                    result.refused.append((sheets[i].path, reason)); continue
                } catch CommandError.staleVersion {
                    result.refused.append((sheets[i].path, "The sheet changed during annotation")); continue
                } catch where !result.sheets.isEmpty {
                    // Lost control (or another failure) after some sheets applied: say which ones.
                    throw CommandError.refused(reason: "Annotation stopped (\(error)); \(result.sheets.count) sheet(s) were already annotated, the rest were not changed")
                }
                result.sheets.append((sheets[i].path, plan.changes.filter { $0.path == sheets[i].path }.map { $0.current + " -> " + $0.proposed }))
            }
            if supplied == nil { try await releaseControl(lease) }
            return result
        } catch {
            if supplied == nil { try? await releaseControl(lease) }
            throw error
        }
    }
    public func acquireControl(client: String) async throws -> ControlLease {
        guard !isClosed else { throw CommandError.refused(reason: "Project is closed") }
        return try await ProjectFile.acquireControl(at: url, client: client)
    }
    public func releaseControl(_ lease: ControlLease) async throws { try await ProjectFile.releaseControl(lease, at: url) }
    public func revokeControl() async { await ProjectFile.revokeControl(at: url) }
}
