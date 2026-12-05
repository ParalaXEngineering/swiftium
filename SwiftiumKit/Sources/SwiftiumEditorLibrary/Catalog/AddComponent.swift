import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

/// The Add Component sheet (add-component plan S1): the first step of a new-record draft (`CatalogDraft.addStep`). It chooses the source and finds
/// the part; a pick fills the draft (`CatalogDraft.pick`) and the record editor (S2) takes over. UI-free: the view is `AddComponentSheet`.
@MainActor @Observable public final class AddComponent {
    public enum Source: String, CaseIterable, Sendable {
        case supplier, series, scratch
        public var title: String { switch self { case .supplier: "From a supplier"; case .series: "A series"; case .scratch: "From scratch" } }
    }
    /// The source the last sheet was on, for this app session: `catalog.add` opens on it.
    public static var lastSource: Source = .supplier
    public var source: Source { didSet { Self.lastSource = source } }
    public let lookup: SupplierLookup
    /// Whole-table duplicates of `lookup.results`, by result index (`CatalogViewModel.markResults`); a row without one is not checked yet.
    public var marks: [Int: CatalogDuplicates] = [:]
    public init(source: Source? = nil, lookup: SupplierLookup) {
        self.source = source ?? Self.lastSource; self.lookup = lookup
        Self.lastSource = self.source
    }
    /// Return on a single result that is the typed part and not already in the library goes straight to the record editor.
    public var directPick: SupplierPart? {
        guard lookup.results.count == 1, let part = lookup.results.first, let query = lookup.searchedQuery,
              let mark = marks[0], mark.exact.isEmpty, Self.isTyped(part, query) else { return nil }
        return part
    }
    /// The part is the one typed: its MPN or supplier part number equals a lookup of the query (case-insensitive).
    nonisolated static func isTyped(_ part: SupplierPart, _ query: String) -> Bool {
        Self.lookups(query).contains { lookup in
            [part.manufacturerPartNumber, part.supplierPartNumber ?? ""].contains { $0.caseInsensitiveCompare(lookup.text) == .orderedSame }
        }
    }
}

/// One supplier request for typed input, tried in order until one finds something (`SupplierLookup`).
public enum AddComponentLookup: Equatable, Sendable {
    /// A DigiKey number (`...-ND`): ProductDetails through `SupplierClient.part(supplierPartNumber:)`.
    case supplierNumber(String)
    /// The MPN of a DigiKey product URL: `SupplierClient.part(manufacturerPartNumber:)`.
    case mpn(String)
    case keyword(String)
    public var text: String { switch self { case let .supplierNumber(text), let .mpn(text), let .keyword(text): text } }
}

extension AddComponent {
    /// The ordered lookups for typed text (plan 3, step 1). A DigiKey product URL gives the DigiKey number of its path (last segment, or the
    /// segment ending in `-ND` of the old `product-detail` form) and the MPN of `/products/detail/<mfr>/<mpn>/<id>`, then that MPN as a keyword;
    /// another web URL its last path segment as a keyword; a DigiKey number itself then as a keyword; anything else is one keyword.
    public nonisolated static func lookups(_ text: String) -> [AddComponentLookup] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        if let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host?.lowercased() {
            let parts = url.pathComponents.filter { $0 != "/" }.map { $0.removingPercentEncoding ?? $0 }
            var found: [AddComponentLookup] = []
            if host.contains("digikey") {
                if let number = parts.last(where: isDigiKeyNumber) { found.append(.supplierNumber(number)) }
                if let detail = parts.firstIndex(of: "detail"), parts.indices.contains(detail + 2) { found.append(.mpn(parts[detail + 2])) }
            }
            if let keyword = found.last?.text ?? parts.last { found.append(.keyword(keyword)) }
            return found.isEmpty ? [.keyword(text)] : found
        }
        return isDigiKeyNumber(text) ? [.supplierNumber(text), .keyword(text)] : [.keyword(text)]
    }
    /// A DigiKey part number: no space and ending in `-ND` (`296-50439-1-ND`).
    public nonisolated static func isDigiKeyNumber(_ text: String) -> Bool {
        text.count > 3 && !text.contains(where: \.isWhitespace) && text.uppercased().hasSuffix("-ND")
    }
    /// The MPN without its last letter group and what follows it (`TPS7A2033PDBVR` -> `TPS7A2033`, `LM358DR2G` -> `LM358DR2`); empty when the
    /// MPN is letters only.
    public nonisolated static func stem(_ mpn: String) -> String {
        guard let last = mpn.lastIndex(where: \.isLetter) else { return mpn }
        var start = last
        while start > mpn.startIndex, mpn[mpn.index(before: start)].isLetter { start = mpn.index(before: start) }
        return String(mpn[..<start])
    }
    /// Plan section 9: two different MPNs (trimmed, case-insensitive) are similar when they share their first 8 characters, or the shorter equals
    /// the longer without its last letter group (a packaging suffix).
    public nonisolated static func similar(_ a: String, _ b: String) -> Bool {
        let x = a.trimmingCharacters(in: .whitespaces).uppercased(), y = b.trimmingCharacters(in: .whitespaces).uppercased()
        guard x != y, !x.isEmpty, !y.isEmpty else { return false }
        if x.count >= 8, y.count >= 8, x.prefix(8) == y.prefix(8) { return true }
        let (short, long) = x.count < y.count ? (x, y) : (y, x)
        return stem(long) == short
    }
    /// The text every record similar to `mpn` and longer than it contains, for one `.text` statement: its first 8 characters (a shorter MPN is
    /// a prefix of those records). A record equal to `stem(mpn)` is found by an equality statement instead (`CatalogViewModel.duplicates`).
    nonisolated static func searchText(_ mpn: String) -> String { String(mpn.prefix(8)) }
}

/// Whole-table duplicates of a new record (plan section 9, `CatalogViewModel.duplicates(mpn:numbers:)`).
public struct CatalogDuplicates: Equatable, Sendable {
    public struct Match: Equatable, Sendable {
        /// The record's key value (`CatalogViewModel.recordKey`) and its MPN cell, for "Similar · <key>" with both MPNs.
        public let key: String
        public let record: CatalogRecordKey
        public let mpn: String
        public init(key: String, record: CatalogRecordKey, mpn: String) { self.key = key; self.record = record; self.mpn = mpn }
    }
    /// Same MPN or same supplier part number: Open, never Add; Create is disabled.
    public var exact: [Match]
    /// `AddComponent.similar`: shown with both MPNs; Add and Create stay.
    public var similar: [Match]
    public init(exact: [Match] = [], similar: [Match] = []) { self.exact = exact; self.similar = similar }
    public var isEmpty: Bool { exact.isEmpty && similar.isEmpty }
}

extension CatalogDraft {
    /// The MPN and the Supplier Part Number cells (every pair, `SupplierPair.pairs`) the duplicate check reads.
    public var duplicateQuery: (mpn: String, numbers: [String]) {
        func value(_ index: Int?) -> String { index.map { nulls[$0] ? "" : text[$0].trimmingCharacters(in: .whitespaces) } ?? "" }
        let numbers = SupplierPair.pairs(table.columns.map(\.name), labels: SupplierFieldColumns.labels(mappings)).map { value(column($0.number)) }
        return (value(lookupColumn), numbers.filter { !$0.isEmpty })
    }
    /// A part's datasheet link no column took (the table has no Datasheet role column) goes to the first free ComponentLink pair, kind Datasheet, both cells
    /// suggested; a ComponentLink 1 URL column that took it (a Datasheet alias) gets the kind when its description is blank. Never adds columns (the draft cannot).
    private func fillDatasheetLink(_ part: SupplierPart) {
        let names = table.columns.map(\.name)
        func blank(_ i: Int) -> Bool { nulls[i] || text[i].isEmpty }
        func set(_ name: String, _ value: String) { let i = column(name)!; text[i] = value; nulls[i] = false; suggested.insert(i) }
        guard let url = part.datasheetURL?.trimmingCharacters(in: .whitespaces), !url.isEmpty else { return }
        let pairs = DocumentPair.pairs(names, labels: SupplierFieldColumns.labels(mappings))
        if let taken = supplierColumns.resolved[.datasheet].flatMap({ column($0) }) {
            if let pair = pairs.first(where: { $0.url == names[taken] }), text[taken] == url, blank(column(pair.description)!) { set(pair.description, DocumentKind.datasheet.title) }
        } else if let pair = pairs.first(where: { blank(column($0.description)!) && blank(column($0.url)!) }) {
            set(pair.description, DocumentKind.datasheet.title); set(pair.url, url)
        }
    }
    /// The one fill of a supplier part into a new record, S1's pick and each series member (`ComponentSeries.draft`): every field the part resolves to,
    /// under the saved mapping and the name rule's proposals (plan 3 step 2, applied silently and never saved by this), then the datasheet link. The picture
    /// is the `photo` field (the Thumbnail column, only when empty).
    public func fillAsPick(_ part: SupplierPart, today: Date = Date()) {
        let saved = supplierFields
        supplierFields = mappingStep(for: part, today: today).overrides
        defer { supplierFields = saved }
        fill(from: part, today: today)
        fillDatasheetLink(part)
    }
    /// S1's pick: `fillAsPick` as supplier suggestions, then the sheet closes on the record editor and its Create opens the new record's page.
    public func pick(_ part: SupplierPart, today: Date = Date()) {
        fillAsPick(part, today: today)
        addStep?.lookup.cancel(); addStep = nil; opensComponent = true
    }
}

extension CatalogInspection {
    /// The column the catalog uses for the record's picture: the one mapped to the parameter Thumbnail, else the one named Thumbnail (any case); nil when neither.
    public var thumbnailColumn: String? {
        SupplierFieldColumns.thumbnailColumn(columns.map(\.name), labels: Dictionary(mapped.map { ($0.column, $0.parameter) }, uniquingKeysWith: { first, _ in first }))
    }
}
