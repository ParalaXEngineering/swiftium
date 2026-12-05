import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

/// Journey B of the add-component plan (section 4): several parts of one series become records in one transaction. UI-free; the series page (U4)
/// presents it. Two seeds: a found part (its siblings are fetched page by page) or a pasted list of part numbers (each looked up). No stock anywhere
/// (owner decision 2026-11-15): default ticks follow the lifecycle only.
@MainActor @Observable public final class ComponentSeries {
    public enum Seed: Sendable { case part(SupplierPart), list(String) }
    /// One fetched or pasted candidate: a part, or (list seed) the line with why it has none.
    public struct Member: Identifiable, Equatable, Sendable {
        public let id: Int
        /// The pasted text (list seed); nil for a fetched part.
        public let line: String?
        public let part: SupplierPart?
        public let error: String?
    }
    /// Candidates with equal structural and symbol-changing parameters (`groupingParameters`). The seed's group is the active one; the others are named by
    /// the values that differ from it ("SMB (DO-214AA)", "no Package / Case").
    public struct Group: Identifiable, Equatable, Sendable {
        public let id: Int
        public let values: [String: String]
        public let name: String
        public let members: [Int]
        public var count: Int { members.count }
    }
    /// One review row: a member of the active group, or an error row (list seed: not found, failed, other manufacturer).
    public struct Row: Identifiable {
        public let id: Int
        /// The part's MPN, else the pasted line.
        public let title: String
        public let part: SupplierPart?
        /// The part's values of `varying`, in its order ("" when it carries none).
        public let values: [String]
        public let ticked: Bool
        /// The record already holding this MPN or supplier number: unticked and locked, the page offers Open.
        public let inLibrary: CatalogDuplicates.Match?
        /// The error, "other manufacturer" or "same parameters as <MPN>".
        public let note: String?
        public let key: String
        public let description: String
        /// The cells Create writes (`table.columns` order); empty for an error row.
        public let cells: [CatalogCell]
    }

    nonisolated public static let structuralParameters = ["Package / Case", "Supplier Device Package", "Mounting Type", "Number of Pins"]
    /// Parameters that change the symbol: a TVS A (unidirectional) and CA (bidirectional) part need different symbols (owner decision 2026-11-15).
    /// ponytail: a short named list (DigiKey spellings); extend it as other symbol-changing families appear.
    nonisolated public static let symbolParameters = ["Unidirectional Channels", "Bidirectional Channels", "Polarity"]
    nonisolated public static var groupingParameters: [String] { structuralParameters + symbolParameters }
    nonisolated public static let pageLimit = 50
    nonisolated public static var maxPages: Int { SupplierSync.maxRecords / pageLimit }

    public let seed: Seed
    public private(set) var table: CatalogTable
    public let mappings: [CatalogDraftMapping]
    /// The library's supplier field overrides: a value naming a column the table lacks ("Store in > New column") is added by `create()`.
    public var supplierFields: [String: String]
    public var namingConvention: NamingConvention
    public var namingStyle: QuantityStyle
    /// Server-generated keys (`SQLServerCatalogBackend.generatesKey`): no proposal and no key cell.
    public let generatesKey: Bool
    public private(set) var members: [Member] = []
    public private(set) var isRunning = false
    /// The duplicate and key reads after the fetch.
    public private(set) var isChecking = false
    public private(set) var isCreating = false
    /// Progress: pages (part seed) or lines (list seed) done of planned.
    public private(set) var done = 0
    public private(set) var planned = 0
    /// Text-free: the stop reason, a cap, a refusal; nil when all went well.
    public var message: String?
    /// Exact duplicates by member id (one `anyOf` statement on the MPN column, one per Supplier Part Number column).
    public private(set) var inLibrary: [Int: CatalogDuplicates.Match] = [:]
    /// The key rule's numbers (editable prefix and start); nil when the keys are MPNs (`keysAreMPNs`) or no pattern was found.
    public var keyPattern: KeyPattern?
    public private(set) var keysAreMPNs = false
    /// Typed keys by member id, over the proposal.
    public var keyEdits: [Int: String] = [:]
    /// The user's tick changes by member id, over the default ticks.
    public var ticks: [Int: Bool] = [:]
    /// The description template (`{Parameter name}` placeholders); nil uses `proposedTemplate`.
    public var template: String?
    /// The shared symbol and footprint every record takes (the first `[Footprint Ref]` slot), as the picker stores them.
    public struct Item: Equatable { public var path, item: String }
    public var symbol: Item?
    public var footprint: Item?
    /// The picker's check line of each pick ("passes 1 of 1"), by kind; cleared by a new pick of that kind.
    public var pickChecks: [CatalogLibraryReference.Kind: String] = [:]
    /// The open symbol / footprint picker (S4), held here as `ComponentBatch` holds its own.
    public var picker: ComponentPicker?
    /// The table's mapped footprint slot (the first); Create waits for a footprint when there is one (owner rule: required before Create).
    public func model(_ kind: CatalogLibraryReference.Kind) -> CatalogDraftModel? { CatalogDraft(base: base, table: table, mode: .add, cells: blankCells, mappings: mappings).models.first { $0.kind == kind } }
    public var needsFootprint: Bool { footprint == nil && model(.footprint) != nil }

    @ObservationIgnored private let session: CatalogSession
    @ObservationIgnored private let base: CatalogSnapshot
    @ObservationIgnored private let store: any SupplierCredentialStore
    @ObservationIgnored private let makeClient: @Sendable (SupplierCredential) -> any SupplierClient
    @ObservationIgnored private let isSaving: @MainActor () -> Bool
    @ObservationIgnored private let today: Date
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    /// `isSaving` says another change of the catalog is being saved (`CatalogViewModel.isMutating`): Create refuses meanwhile.
    public init(seed: Seed, session: CatalogSession, table: CatalogTable, mappings: [CatalogDraftMapping], base: CatalogSnapshot, supplierFields: [String: String] = [:],
                namingConvention: NamingConvention = .none, namingStyle: QuantityStyle = QuantityStyle(), generatesKey: Bool = false,
                store: any SupplierCredentialStore = KeychainSupplierCredentialStore(),
                makeClient: @escaping @Sendable (SupplierCredential) -> any SupplierClient = { makeSupplierClient($0) },
                isSaving: @escaping @MainActor () -> Bool = { false }, today: Date = Date(), templateSuggester: TemplateSuggester? = nil) {
        self.seed = seed; self.session = session; self.table = table; self.mappings = mappings; self.base = base; self.supplierFields = supplierFields
        self.namingConvention = namingConvention; self.namingStyle = namingStyle; self.generatesKey = generatesKey
        self.store = store; self.makeClient = makeClient; self.isSaving = isSaving; self.today = today; self.templateSuggester = templateSuggester
    }
    /// The on-device model's template (U5, `CatalogViewModel.templateSuggester`), asked once after the review; nil = rules only.
    @ObservationIgnored private let templateSuggester: TemplateSuggester?
    /// The model's answer, kept only when every placeholder names a varying parameter (`ComponentAssist.keeps`).
    public private(set) var modelTemplate: String?
    @ObservationIgnored private var templateAsked = false

    // MARK: Fetch

    /// Starts once: credentials off the main actor, then the series pages (DigiKey first; Mouser only without a DigiKey credential) or the list's
    /// lookups, then the duplicate and key reads. A 429 stops with `SupplierSync.rateLimited`; what arrived stays.
    public func start() {
        guard !isRunning, members.isEmpty, message == nil else { return }
        generation += 1
        let run = generation, store = store, makeClient = makeClient
        isRunning = true
        task = Task { [weak self] in
            let clients: [any SupplierClient]
            do { clients = try await Task.detached { try store.all().map(makeClient) }.value } catch {
                await self?.finish(run, SupplierLookup.text(error)); return
            }
            guard let self, run == generation else { return }
            guard !clients.isEmpty else { await finish(run, SupplierLookup.missingCredential); return }
            switch seed {
            case let .part(part): await fetchSeries(part, clients.first { $0.provider == .digikey } ?? clients[0], run)
            case let .list(text): await lookUp(text, clients, run)
            }
        }
    }

    /// Stop: the pending answer is dropped, what arrived stays and is checked.
    public func cancel() {
        guard isRunning else { return }
        task?.cancel(); generation += 1
        isRunning = false; isChecking = true; message = "Stopped after \(done) of \(planned)."
        task = Task { [weak self] in await self?.review() }
    }

    /// Pages of 50 until the cap (`SupplierSync.maxRecords`), the supplier's total, or a series-filtered page shorter than the limit. A sifted page
    /// (keyword guess) can be empty before the end, so it never stops the paging; at most `maxPages` requests.
    /// ponytail: no package narrowing (`packageFilter`) of a series over 200 parts; the message says the rest was left out.
    private func fetchSeries(_ seed: SupplierPart, _ client: any SupplierClient, _ run: Int) async {
        members = [Member(id: 0, line: nil, part: seed, error: nil)]
        planned = Self.maxPages
        var offset = 0, total: Int?
        while done < Self.maxPages, members.count < SupplierSync.maxRecords {
            let page: SupplierSeriesPage
            do { page = try await client.seriesPage(of: seed, offset: offset, limit: Self.pageLimit, packageFilter: nil) }
            catch SupplierError.http(status: 429) { await finish(run, SupplierSync.rateLimited); return }
            catch { await finish(run, "\(client.provider.title): \(SupplierLookup.text(error))"); return }
            guard run == generation, !Task.isCancelled else { return }
            done += 1; offset += Self.pageLimit; total = page.total ?? total
            if let total { planned = min(Self.maxPages, max(done, (total + Self.pageLimit - 1) / Self.pageLimit)) }
            for part in page.parts where members.count < SupplierSync.maxRecords && SupplierPart.sameManufacturer(part.manufacturer, seed.manufacturer)
                && !members.contains(where: { $0.part.map { Self.same($0.manufacturerPartNumber, part.manufacturerPartNumber) } ?? false }) {
                members.append(Member(id: members.count, line: nil, part: part, error: nil))
            }
            if let total, offset >= total { break }
            if page.seriesFiltered, page.parts.count < Self.pageLimit { break }
        }
        planned = done
        let over = total.map { $0 > SupplierSync.maxRecords } ?? false
        await finish(run, over ? "The series has \(total ?? 0) parts: the first \(SupplierSync.maxRecords) are listed." : nil)
    }

    /// Each line by the ordered lookups (`AddComponent.lookups`), over the providers in order until one finds the typed part; a line not found or
    /// failing stays as an error row with its text and reason.
    private func lookUp(_ text: String, _ clients: [any SupplierClient], _ run: Int) async {
        let (lines, dropped) = Self.lines(text)
        planned = lines.count
        if dropped > 0 { message = "Only the first \(SupplierSync.maxRecords) part numbers are looked up (\(dropped) more left out)." }
        for (index, line) in lines.enumerated() {
            var found: SupplierPart?, failure: String?
            for client in clients {
                do {
                    let parts = try await SupplierLookup.find(AddComponent.lookups(line), client)
                    if let hit = parts.first(where: { AddComponent.isTyped($0, line) }) ?? (parts.count == 1 ? parts[0] : nil) { found = hit; break }
                    if !parts.isEmpty { failure = failure ?? "no exact match (\(parts.count) results)" }
                } catch SupplierError.http(status: 429) {
                    await finish(run, SupplierSync.rateLimited); return
                } catch {
                    failure = failure ?? "\(client.provider.title): \(SupplierLookup.text(error))"
                }
            }
            guard run == generation, !Task.isCancelled else { return }
            members.append(Member(id: index, line: line, part: found, error: found == nil ? failure ?? "not found" : nil))
            done = index + 1
        }
        await finish(run, message)
    }

    /// The pasted list: one per line, or separated by commas, semicolons or spaces; trimmed, deduplicated case-insensitively, at most
    /// `SupplierSync.maxRecords` (`dropped` counts the rest).
    public nonisolated static func lines(_ text: String) -> (lines: [String], dropped: Int) {
        var seen = Set<String>(), lines: [String] = []
        for item in text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" }) where seen.insert(item.uppercased()).inserted { lines.append(String(item)) }
        return (Array(lines.prefix(SupplierSync.maxRecords)), max(0, lines.count - SupplierSync.maxRecords))
    }

    private func finish(_ run: Int, _ text: String?) async {
        guard run == generation else { return }
        isRunning = false; message = text
        await review()
    }

    /// The exact-duplicate marks and the key proposal, after the fetch or a Stop.
    private func review() async {
        isChecking = true; defer { isChecking = false }
        do { inLibrary = try await duplicates() } catch { message = "The library check failed: \(error)" }
        await proposeKeys()
        await askTemplate()
    }
    /// Plan 6: the model proposes the template from the seed's description and the varying parameters' seed values; the rules stay the fallback.
    /// ponytail: asked inside the review (Create waits for it, about a second); move out of `isChecking` if the wait shows.
    private func askTemplate() async {
        guard !templateAsked, modelTemplate == nil, let templateSuggester, let seed = seedPart else { return }
        templateAsked = true
        let names = varying
        let parameters = names.compactMap { name in seed.parameters[name].map { (name: name, value: $0) } }
        guard !parameters.isEmpty, let answer = await templateSuggester(seed.description, parameters),
              ComponentAssist.keeps(template: answer, varying: names) else { return }
        modelTemplate = answer
    }

    // MARK: Library reads

    private var columns: SupplierFieldColumns {
        SupplierFieldColumns(columns: table.columns, mappings: mappings, overrides: supplierFields, convention: namingConvention)
    }
    private func index(_ name: String?) -> Int? { name.flatMap { name in table.columns.firstIndex { $0.name == name } } }
    private func text(_ row: CatalogInspection, _ index: Int?) -> String {
        index.flatMap { row.record.cells.indices.contains($0) ? row.record.cells[$0].text : nil }?.trimmingCharacters(in: .whitespaces) ?? ""
    }
    private func rows(_ predicate: CatalogPredicate) async throws -> [CatalogInspection] {
        try await session.rows(schema: table.schema, table: table.name, where: predicate, limit: 10_000)
    }

    /// Plan section 9 for every candidate at once: ONE `anyOf` statement on the MPN column over all MPNs (as given, uppercased and lowercased: `anyOf`
    /// is a binary equality), then one per
    /// Supplier Part Number column over the DigiKey and Mouser numbers (variations included). Equal is trimmed and case-insensitive.
    private func duplicates() async throws -> [Int: CatalogDuplicates.Match] {
        let parts = members.compactMap { member in member.part.map { (member.id, $0) } }
        guard !parts.isEmpty else { return [:] }
        let mpnColumn = columns.readColumn(.manufacturerPartNumber), mpnIndex = index(mpnColumn)
        var found: [Int: CatalogDuplicates.Match] = [:]
        func values(_ texts: [String]) -> [CatalogCell] {
            var seen = Set<String>()
            return texts.flatMap { [$0, $0.uppercased(), $0.lowercased()] }.filter { !$0.isEmpty && seen.insert($0).inserted }.map { .text($0) }
        }
        func mark(_ row: CatalogInspection, _ id: Int) {
            if found[id] == nil { found[id] = .init(key: CatalogViewModel.recordKey(row), record: row.record.key, mpn: text(row, mpnIndex)) }
        }
        if let mpnColumn {
            for row in try await rows(.anyOf(column: mpnColumn, values: values(parts.map { $0.1.manufacturerPartNumber.trimmingCharacters(in: .whitespaces) }))) {
                let cell = text(row, mpnIndex)
                for (id, part) in parts where Self.same(part.manufacturerPartNumber, cell) { mark(row, id) }
            }
        }
        func numbers(_ part: SupplierPart) -> [String] {
            ([part.supplierPartNumber ?? ""] + part.variations.map(\.digiKeyNumber)).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let all = parts.flatMap { numbers($0.1) }
        if !all.isEmpty {
            for pair in SupplierPair.pairs(table.columns.map(\.name), labels: SupplierFieldColumns.labels(mappings)) {
                let numberIndex = index(pair.number)
                for row in try await rows(.anyOf(column: pair.number, values: values(all))) {
                    let cell = text(row, numberIndex)
                    for (id, part) in parts where numbers(part).contains(where: { Self.same($0, cell) }) { mark(row, id) }
                }
            }
        }
        return found
    }

    /// Plan section 7 rule 1: the table's last 50 keys in identity order (one `page` statement from the summary's row count), then `KeyPattern.proposal`.
    private func proposeKeys() async {
        guard !generatesKey, let keyIndex = index(mappings.first(where: \.isKey)?.column) else { return }
        let summary = await session.summary()
        let count = zip(summary.tables, summary.counts).first { $0.0.schema == table.schema && $0.0.name == table.name }?.1 ?? 0
        guard let page = try? await session.page("", schema: table.schema, table: table.name, offset: max(0, count - 50), limit: 50) else { return }
        let mpnIndex = index(columns.readColumn(.manufacturerPartNumber))
        switch KeyPattern.proposal(recent: page.rows.map { (text($0, keyIndex), text($0, mpnIndex)) }, generatesKey: generatesKey) {
        case let .pattern(pattern): keyPattern = pattern; keysAreMPNs = false
        case .mpn: keyPattern = nil; keysAreMPNs = true
        case .none: keyPattern = nil; keysAreMPNs = false
        }
    }

    // MARK: Review

    /// The seed part: the found part, or the list's first found part.
    public var seedPart: SupplierPart? {
        switch seed {
        case let .part(part): part
        case .list: members.lazy.compactMap(\.part).first
        }
    }
    private func eligible(_ part: SupplierPart) -> Bool { seedPart.map { SupplierPart.sameManufacturer(part.manufacturer, $0.manufacturer) } ?? false }

    /// The groups of same-manufacturer candidates, the seed's first (the active group), the others in order of first appearance.
    public var groups: [Group] {
        guard let seed = seedPart else { return [] }
        func signature(_ part: SupplierPart) -> [String: String] {
            Self.groupingParameters.reduce(into: [:]) { result, name in if let value = part.parameters[name] { result[name] = value } }
        }
        var signatures = [signature(seed)], lists: [[Int]] = [[]]
        for member in members {
            guard let part = member.part, eligible(part) else { continue }
            let value = signature(part)
            if let index = signatures.firstIndex(of: value) { lists[index].append(member.id) } else { signatures.append(value); lists.append([member.id]) }
        }
        return zip(signatures, lists).enumerated().map { index, group in
            // A structural value reads as itself ("DO-214AA, SMB"), a symbol value with its name ("Bidirectional Channels: 1"); a missing one only when nothing else differs.
            let differing = Self.groupingParameters.filter { index == 0 || group.0[$0] != signatures[0][$0] }
            let named = differing.compactMap { name in group.0[name].map { Self.structuralParameters.contains(name) ? $0 : "\(name): \($0)" } }
            let name = named.isEmpty && index > 0 ? differing.map { "no \($0)" } : named
            return Group(id: index, values: group.0, name: name.joined(separator: " · "), members: group.1)
        }
    }
    public var activeGroup: Group? { groups.first }
    public var otherGroups: [Group] { Array(groups.dropFirst()) }

    private func part(_ id: Int) -> SupplierPart? { members.first { $0.id == id }?.part }

    /// "same parameters as <MPN>" by member id over the active group, in order: same `baseNumber` (both known), else equal non-empty parameters, as
    /// an earlier member that is Active or in the library.
    public var sameAs: [Int: String] {
        var references: [SupplierPart] = [], result: [Int: String] = [:]
        for id in activeGroup?.members ?? [] {
            guard let part = part(id) else { continue }
            if let reference = references.first(where: { Self.sameParameters($0, part) }) { result[id] = reference.manufacturerPartNumber }
            else if part.lifecycle == .active || inLibrary[id] != nil { references.append(part) }
        }
        return result
    }
    nonisolated static func sameParameters(_ a: SupplierPart, _ b: SupplierPart) -> Bool {
        // A DigiKey base number is often a family stem, so equal base numbers alone prove nothing: the parameters must match too.
        if let x = a.baseNumber, let y = b.baseNumber, !x.isEmpty, !y.isEmpty, !same(x, y) { return false }
        return !a.parameters.isEmpty && a.parameters == b.parameters
    }

    /// Default: Active ticked; NRND, Last Time Buy, Obsolete, Unknown unticked; a same-parameter variant unticked. In the library: never ticked.
    public func isTicked(_ id: Int, sameAs: [Int: String]? = nil) -> Bool {
        guard inLibrary[id] == nil, activeGroup?.members.contains(id) == true, let part = part(id) else { return false }
        return ticks[id] ?? (part.lifecycle == .active && (sameAs ?? self.sameAs)[id] == nil)
    }
    public func tick(_ id: Int, _ on: Bool) { if inLibrary[id] == nil { ticks[id] = on } }
    /// The ticked members of the active group, in order.
    public var tickedIDs: [Int] {
        let same = sameAs
        return (activeGroup?.members ?? []).filter { isTicked($0, sameAs: same) }
    }

    /// Parameters whose values differ across the ticked members of the active group, most distinct values first (the first is the row title).
    public var varying: [String] {
        let parts = tickedIDs.compactMap(part), fixed = Set(Self.groupingParameters)
        let names = Set(parts.flatMap(\.parameters.keys)).subtracting(fixed)
        return names.map { name in (name, Set(parts.map { $0.parameters[name] ?? "" }).count) }.filter { $0.1 > 1 }
            .sorted { ($1.1, $0.0) < ($0.1, $1.0) }.map(\.0)
    }
    /// The header sentence's facts: manufacturer, series, then the group's structural and symbol values.
    public var sharedFacts: [String] {
        guard let seed = seedPart else { return [] }
        return [seed.manufacturer, seed.series].compactMap { $0?.isEmpty == false ? $0 : nil } + Self.groupingParameters.compactMap { seed.parameters[$0] }
    }

    // MARK: Description template

    /// The seed's supplier description with each varying parameter's seed value (exact substring, case-insensitive, first occurrence) replaced by
    /// `{name}`; nil when no value is found (each row then keeps its own supplier description).
    /// The model's template wins while its placeholders still name varying parameters (`templateByModel`, the panel's "rules only" otherwise).
    public var proposedTemplate: String? { templateByModel ? modelTemplate : seedPart.flatMap { Self.proposeTemplate($0.description, $0, varying) } }
    public var templateByModel: Bool { modelTemplate.map { ComponentAssist.keeps(template: $0, varying: varying) } ?? false }
    public var effectiveTemplate: String? { template ?? proposedTemplate }

    nonisolated static func proposeTemplate(_ description: String, _ part: SupplierPart, _ names: [String]) -> String? {
        var taken: [(range: Range<String.Index>, name: String)] = []
        for name in names {
            guard let value = part.parameters[name]?.trimmingCharacters(in: .whitespaces), !value.isEmpty,
                  let range = description.range(of: value, options: .caseInsensitive), !taken.contains(where: { $0.range.overlaps(range) }) else { continue }
            taken.append((range, name))
        }
        guard !taken.isEmpty else { return nil }
        var result = "", cursor = description.startIndex
        for (range, name) in taken.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            result += description[cursor..<range.lowerBound] + "{\(name)}"; cursor = range.upperBound
        }
        return result + description[cursor...]
    }
    /// `{Parameter name}` placeholders replaced by the part's values; a name the part does not carry renders empty and is listed in `unknown`.
    public nonisolated static func render(_ template: String, _ part: SupplierPart) -> (text: String, unknown: [String]) {
        var text = "", unknown: [String] = [], rest = template[...]
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            let name = rest[rest.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            text += rest[..<open]
            if let value = part.parameters[name] { text += value } else if !unknown.contains(name) { unknown.append(name) }
            rest = rest[rest.index(after: close)...]
        }
        return (text + rest, unknown)
    }
    /// Placeholders of the template that some ticked part does not carry (they render empty).
    public var unknownPlaceholders: [String] {
        guard let template = effectiveTemplate else { return [] }
        var result: [String] = []
        for part in tickedIDs.compactMap(part) { for name in Self.render(template, part).unknown where !result.contains(name) { result.append(name) } }
        return result
    }

    // MARK: Rows and Create

    /// The key column (none: no key cell); writing a key is skipped for server-generated keys.
    private var keyColumn: Int? { generatesKey ? nil : index(mappings.first(where: \.isKey)?.column) }
    /// The proposed key of each ticked member: the pattern's consecutive numbers, else its MPN when the keys are MPNs, else empty; `keyEdits` win.
    public var keys: [Int: String] {
        guard keyColumn != nil else { return [:] }
        let ids = tickedIDs, numbers = keyPattern?.keys(ids.count)
        var result: [Int: String] = [:]
        for (offset, id) in ids.enumerated() { result[id] = keyEdits[id] ?? numbers?[offset] ?? (keysAreMPNs ? part(id)?.manufacturerPartNumber ?? "" : "") }
        return result
    }

    private var blankCells: [CatalogCell] { table.columns.map { $0.nullable ? .null : $0.type == "int" ? .integer(0) : .text("") } }
    /// The first ticked part's draft (else the first part of the active group) inspected: what the symbol / footprint picker checks candidates against.
    public func sampleInspection(_ catalog: ComponentCatalog) -> CatalogInspection? {
        guard let id = tickedIDs.first ?? activeGroup?.members.first(where: { part($0) != nil }), let part = part(id) else { return nil }
        let draft = draft(part, key: keys[id], template: effectiveTemplate)
        draft.catalog = catalog
        return draft.inspection()
    }
    /// One draft per candidate in add mode, cells by a single Add's fill (`CatalogDraft.fillAsPick`: name-rule proposals, datasheet link, thumbnail), then its key, the rendered description and the shared symbol and footprint.
    private func draft(_ part: SupplierPart, key: String?, template: String?) -> CatalogDraft {
        let draft = CatalogDraft(base: base, table: table, mode: .add, cells: blankCells, mappings: mappings)
        draft.supplierFields = supplierFields; draft.namingConvention = namingConvention; draft.namingStyle = namingStyle
        draft.fillAsPick(part, today: today)
        if let key, !key.isEmpty, let index = keyColumn { draft.text[index] = key; draft.nulls[index] = false }
        if let template, let index = index(columns.column(.description)) {
            draft.text[index] = Self.render(template, part).text; draft.nulls[index] = false
        }
        for (item, kind) in [(symbol, CatalogLibraryReference.Kind.symbol), (footprint, .footprint)] {
            if let item, let model = draft.models.first(where: { $0.kind == kind }) { draft.set(path: item.path, item: item.item, for: model) }
        }
        return draft
    }

    /// The active group's members, then the error rows (list seed), in fetch order.
    /// ponytail: rebuilt on each read (a draft per row, at most 200); cache by members/ticks/settings if the page redraws too often.
    public var rows: [Row] {
        let active = Set(activeGroup?.members ?? []), same = sameAs, keys = keys, names = varying, template = effectiveTemplate
        return members.compactMap { member -> Row? in
            guard let part = member.part else {
                return Row(id: member.id, title: member.line ?? "", part: nil, values: [], ticked: false, inLibrary: nil, note: member.error, key: "", description: "", cells: [])
            }
            let other = !eligible(part)
            guard active.contains(member.id) || other else { return nil }
            let key = keys[member.id] ?? ""
            let cells: [CatalogCell]
            if !other, case let .add(_, _, written)? = try? draft(part, key: key, template: template).command() { cells = written } else { cells = [] }
            let note = other ? "other manufacturer" : inLibrary[member.id].map { $0.key.isEmpty ? "In the library" : "In the library as \($0.key)" } ?? same[member.id].map { "same parameters as \($0)" }
            return Row(id: member.id, title: part.manufacturerPartNumber, part: part, values: names.map { part.parameters[$0] ?? "" }, ticked: !other && isTicked(member.id, sameAs: same),
                       inLibrary: inLibrary[member.id], note: note, key: key, description: template.map { Self.render($0, part).text } ?? part.description, cells: cells)
        }
    }

    /// Create n records: refused while nothing is ticked, a key is missing or collides (one statement), the fetch or check runs, or another change
    /// is being saved. The columns the mapping stores into and the table lacks are added first, alone (an add-column is its own transaction);
    /// then ONE `apply` of n `.add` labelled "Add n records" (one undo step). Returns the new records' keys; empty when refused (`message` says why).
    @discardableResult public func create() async -> [CatalogRecordKey] {
        guard !isCreating, !isRunning, !isChecking else { return [] }
        if isSaving() { message = "Another change is being saved: try again when it is done."; return [] }
        let ids = tickedIDs
        guard !ids.isEmpty else { message = "No part is ticked."; return [] }
        if needsFootprint { message = "Pick a footprint first."; return [] }
        isCreating = true; defer { isCreating = false }
        let keys = keys, template = effectiveTemplate
        if let keyColumn {
            let wanted = ids.map { keys[$0] ?? "" }
            if wanted.contains(where: \.isEmpty) { message = "Every record needs a key."; return [] }
            if Set(wanted.map { $0.uppercased() }).count < wanted.count { message = "Two records have the same key."; return [] }
            let name = table.columns[keyColumn].name
            do {
                let taken = try await KeyPattern.collisions(wanted, column: name) { [self] predicate in try await rows(predicate).map { text($0, index(name)) } }
                if !taken.isEmpty { message = "Already in the library: \(taken.joined(separator: ", ")). Change the prefix or the start."; return [] }
            } catch { message = "The key check failed: \(error)"; return [] }
        }
        // Plan section 9: the exact-duplicate check again, so a second create() or a record added meanwhile is not added twice.
        // Merged, not replaced: on a table with no MPN / supplier pair column the check finds nothing, and the created-member marks must stay.
        do { inLibrary.merge(try await duplicates()) { _, found in found } } catch { message = "The library check failed: \(error)"; return [] }
        let now = ids.filter { inLibrary[$0] != nil }
        if !now.isEmpty { message = "Already in the library: \(now.compactMap { part($0)?.manufacturerPartNumber }.joined(separator: ", "))."; return [] }
        let label = "Add \(ids.count) record\(ids.count == 1 ? "" : "s")"
        // Only the override columns some ticked part writes (the ComponentSuppliers.apply rule), so a column of another table or a stale override is not added.
        let day = CatalogDraft.checkedDay(today), parts = ids.compactMap(part)
        var added: [String] = []
        for (key, column) in supplierFields.sorted(by: { $0.value < $1.value }) where !column.isEmpty && !(table.columns.map(\.name) + added).contains(where: { $0.caseInsensitiveCompare(column) == .orderedSame }) {
            if parts.contains(where: { SupplierField.value(for: key, in: $0, day: day, column: column, convention: namingConvention, style: namingStyle)?.written != nil }) { added.append(column) }
        }
        if !added.isEmpty {
            do { _ = try await session.apply(added.map { .addColumn(schema: table.schema, table: table.name, name: $0) }, label: label) }
            catch { message = "The new columns could not be added: \(error)"; return [] }
            if let fresh = await session.tables().first(where: { $0.schema == table.schema && $0.name == table.name }) { table = fresh }
        }
        do {
            let edits = try ids.compactMap { id in try part(id).map { try draft($0, key: keys[id], template: template).command() } }
            let result = try await session.apply(edits, base: await session.summary().snapshot, label: label)
            message = nil
            let created = result.changes.added.compactMap(\.catalogKey)
            // The created members count as in the library, so a second create() cannot add them again.
            if created.count == ids.count {
                for (id, record) in zip(ids, created) { inLibrary[id] = .init(key: keys[id] ?? "", record: record, mpn: part(id)?.manufacturerPartNumber ?? "") }
            }
            return created
        } catch { message = (added.isEmpty ? "Nothing was added" : "The new columns were added, no record") + ": \(error)"; return [] }
    }

    nonisolated static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(b.trimmingCharacters(in: .whitespaces)) == .orderedSame
    }
}
