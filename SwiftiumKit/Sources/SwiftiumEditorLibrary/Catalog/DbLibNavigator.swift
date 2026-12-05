import Foundation
import os
import SwiftiumModel
import SwiftiumSession

/// A smart view of the DbLib navigator: a filter over the loaded page's rows (no second model).
public enum CatalogSmartView: String, Sendable { case endOfLife = "End of life" }

/// A `.SchLib` / `.PcbLib` the records reference: stored paths grouped case-insensitively, `\` read as `/`.
public struct CatalogLinkedLibrary: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: CatalogLibraryReference.Kind
    /// File name as first stored.
    public let name: String
    /// The first stored reference to this file, which locates it under the granted folder.
    public let reference: CatalogLibraryReference
}

/// `CatalogSession.referenceUses` indexed once off the main actor: the linked libraries and how many records use each item.
/// The records themselves load per item when it is opened (`CatalogViewModel.requestUsers`).
public struct CatalogUseIndex: Sendable {
    /// Symbol libraries first, then footprint libraries, each in first-use order.
    public let libraries: [CatalogLinkedLibrary]
    /// Records using each item (a record naming it through two stored paths counts twice): by `fileKey`, then lowercased item name.
    public let counts: [String: [String: Int]]

    public static func fileKey(_ kind: CatalogLibraryReference.Kind, _ file: String) -> String { kind.rawValue + ":" + file.lowercased() }
    // ponytail: "used by" matches by stored file name, like the resolver's fallback; same-named files in two folders share
    // their uses. Resolve each stored path against the granted root if that ever matters.
    // A folder-only or bare-name path names no file: key it as `<item>.SchLib|PcbLib`, the resolver's extension-less fallback.
    public static func fileName(_ path: String, item: String, kind: CatalogLibraryReference.Kind) -> String {
        let normalized = path.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(filePath: normalized)
        guard url.pathExtension.isEmpty || normalized.hasSuffix("/") else { return url.lastPathComponent }
        return item + (kind == .symbol ? ".SchLib" : ".PcbLib")
    }

    public init(_ uses: [CatalogReferenceUse]) {
        var seen = Set<String>(), libraries: [CatalogLinkedLibrary] = [], counts: [String: [String: Int]] = [:]
        for kind in [CatalogLibraryReference.Kind.symbol, .footprint] {
            for use in uses where use.kind == kind {
                let id = kind.rawValue + ":" + use.path.replacingOccurrences(of: "\\", with: "/").lowercased(), file = Self.fileName(use.path, item: use.item, kind: kind)
                if seen.insert(id).inserted {
                    libraries.append(.init(id: id, kind: kind, name: file, reference: .init(kind: kind, path: use.path, item: use.item)))
                }
                counts[Self.fileKey(kind, file), default: [:]][use.item.lowercased(), default: 0] += use.count
            }
        }
        self.libraries = libraries; self.counts = counts
    }
}

extension CatalogViewModel {
    /// os_signpost intervals (category Catalog) around the navigator's loads and a record selection, for Instruments.
    nonisolated public static let signposter = OSSignposter(subsystem: Bundle.main.bundleIdentifier ?? "engineering.paralax.SwiftiumPreview", category: "Catalog")

    /// Records whose stored reference names `item` (case-insensitive) in a library file named `file`, each once.
    /// Empty until `requestUsers` loaded them (`usersLoaded`).
    public func uses(of item: String, kind: CatalogLibraryReference.Kind, file: String) -> [CatalogReferenceUse.Record] {
        useRecords[Self.usersKey(item, kind, file)] ?? []
    }
    public func usersLoaded(of item: String, kind: CatalogLibraryReference.Kind, file: String) -> Bool { useRecords[Self.usersKey(item, kind, file)] != nil }
    static func usersKey(_ item: String, _ kind: CatalogLibraryReference.Kind, _ file: String) -> String { CatalogUseIndex.fileKey(kind, file) + "\n" + item.lowercased() }
    /// Shows a record on Records: its table searched by its key, then, once that page loads, the row with its record key
    /// (`CatalogRecordKey`) selected; when the page does not hold it (over 200 matches), `operationError` says so.
    public func reveal(_ record: CatalogReferenceUse.Record) { reveal(record.id, key: record.key) }
    public func reveal(_ id: CatalogRecordKey, key: String) {
        guard !isClosed, let index = summary?.tables.firstIndex(where: { $0.schema == id.schema && $0.name == id.table }) else { return }
        browserPage = .records; showingPreview = false; smartView = nil; operationError = nil
        selection = nil; pendingReveal = (id, key)
        tableIndex = index; query = key; search(debounce: false)
    }

    /// Lifecycle values the End of life view keeps (case-insensitive, trimmed).
    public static let endOfLifeStatuses: Set<String> = ["nrnd", "last time buy", "obsolete"]
    public var hasLifecycle: Bool { roleBindings.contains { $0.role == .lifecycle } }
    /// The loaded page's rows in a smart view; nil when it cannot be evaluated (links not checked, Lifecycle unbound).
    public func smartRows(_ view: CatalogSmartView) -> [CatalogInspection]? { smartViewRows[view] }
    /// `smartRows` evaluated now (`smartViewRows` keeps it).
    public func filteredRows(_ view: CatalogSmartView) -> [CatalogInspection]? {
        guard let rows = page?.rows else { return nil }
        switch view {
        case .endOfLife:
            guard let lifecycle = roleBindings.first(where: { $0.role == .lifecycle }) else { return nil }
            return rows.filter { row in lifecycle.value(in: row)?.text.map { Self.endOfLifeStatuses.contains($0.trimmingCharacters(in: .whitespaces).lowercased()) } == true }
        }
    }
    /// Records of the loaded page with at least one broken link (owner rule R2); empty until the page is resolved. The records list marks them.
    /// The broken links of one record, one line each, for the records list's red cross.
    public func brokenLinkHelp(for record: CatalogInspection) -> String {
        let lines = referenceTags(for: record).filter(\.isIssue).map { tag in
            "\(tag.kind == .symbol ? "Symbol" : "Footprint") \(tag.name): \(tag.status.map(Self.status) ?? "unchecked")"
        }
        return "Broken link\(lines.count == 1 ? "" : "s")\n" + lines.joined(separator: "\n")
    }
    /// The record table's rows: the loaded page, or its smart-view rows (none while the view cannot be evaluated); `tableRows` keeps them wrapped.
    public var visibleRows: [CatalogInspection] { smartView.map { smartRows($0) ?? [] } ?? page?.rows ?? [] }
    /// Up / Down in the record table: the neighbouring visible row, clamped at the ends; no selection (or one filtered out) starts at the first.
    public func moveSelection(by step: Int) {
        let rows = visibleRows
        guard !rows.isEmpty else { return }
        let at = rows.firstIndex { $0.record.key == selection }
        selection = rows[at.map { min(max($0 + step, 0), rows.count - 1) } ?? 0].record.key
    }
    /// A navigator smart view row: Records shows it; the table row clears it.
    public func showSmartView(_ view: CatalogSmartView) {
        browserPage = .records; showingPreview = false; smartView = view
    }
}

/// One record table row (`CatalogViewModel.tableRows`).
public struct CatalogTableRow: Identifiable {
    public let inspection: CatalogInspection
    public var id: CatalogRecordKey { inspection.record.key }
    public init(_ inspection: CatalogInspection) { self.inspection = inspection }
    public func cell(_ index: Int) -> CatalogCell { inspection.record.cells.indices.contains(index) ? inspection.record.cells[index] : .null }
}
