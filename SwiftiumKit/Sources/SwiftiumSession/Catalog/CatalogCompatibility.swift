import Foundation
import AltiumFormats
import SwiftiumModel

public enum CatalogCheckStatus: String, Codable, Sendable, Comparable {
    case ok, review, error
    private var rank: Int { switch self { case .ok: 0; case .review: 1; case .error: 2 } }
    public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
}
/// One symbol pin in display mode 0, any part. `electrical` is the type name (`passive`, `inputOutput`, ...), nil outside the eight.
public struct CatalogCheckPin: Codable, Hashable, Sendable {
    public let designator, name: String
    public let electrical: String?
}
/// One role-matrix row: a pad designator and the pin(s) on it, none for an unused pad.
public struct CatalogPadRole: Codable, Sendable {
    public let pad: String
    public let pins: [CatalogCheckPin]
}
public struct CatalogFootprintCheck: Codable, Sendable {
    /// The `[Footprint Ref n]` slot and its stored path/item.
    public let index: Int
    public let path, item: String?
    public let entry: CatalogLibraryEntry?
    public let status: CatalogCheckStatus
    public let reasons: [String]
    /// Distinct pad designators in natural order ("2" before "10"); empty when pins and pads were not compared.
    public let matrix: [CatalogPadRole]
    /// An unused slot (BOM-only part): no path or item stored, nothing resolved, nothing wrong.
    public var isEmptySlot: Bool { entry == nil && (path ?? "").isEmpty && (item ?? "").isEmpty && status == .ok }
}
/// A footprint that passes for the same symbol in `count` other checked records: its stored path/item, for slot `index`.
public struct CatalogFootprintSuggestion: Codable, Sendable {
    public let index: Int
    public let path, item: String
    public let count: Int
}
public struct CatalogRecordCheck: Codable, Sendable {
    public let key: CatalogRecordKey
    /// The record's cells as checked: the prior image of `suggestedEdit`.
    public let prior: [CatalogCell]
    /// The worst of the symbol and every footprint association.
    public let status: CatalogCheckStatus
    /// Symbol reasons; each footprint carries its own.
    public let reasons: [String]
    public let symbol: CatalogLibraryEntry?
    public let footprints: [CatalogFootprintCheck]
    public let suggestion: CatalogFootprintSuggestion?
    /// The footprint to show for the record: the first that resolved, else the first non-empty one (owner rule R2: an unresolved
    /// slot ahead of a resolved one is exempt, so it is never the subject). Nil for a BOM-only part.
    public var primaryFootprint: CatalogFootprintCheck? {
        footprints.first { $0.entry != nil } ?? footprints.first { !($0.item ?? "").isEmpty || $0.status != .ok }
    }
    /// The footprints worth showing: every slot that holds a footprint, in slot order.
    public var usedFootprints: [CatalogFootprintCheck] { footprints.filter { !$0.isEmptySlot } }
    /// The reasons to show: the symbol's, then each footprint's; empty slots say nothing once another slot holds a footprint.
    public var displayReasons: [String] {
        reasons + (usedFootprints.isEmpty ? footprints : usedFootprints).flatMap(\.reasons)
    }
    /// The one edit linking the suggested footprint.
    public var suggestedEdit: CatalogEdit? {
        suggestion.map { .association(key: key, prior: prior, kind: .footprint, index: $0.index, path: .text($0.path), item: .text($0.item)) }
    }
}
/// One resolved footprint across the checked records: each pad's distinct pin names (several are roles to review).
public struct CatalogFootprintRoles: Codable, Sendable {
    public struct Pad: Codable, Sendable { public let pad: String; public let names: [String] }
    public let entry: CatalogLibraryEntry
    public let pads: [Pad]
}

/// Symbol pin designators against footprint pad designators, per record. Disk bytes only: an open editor's
/// unsaved version is not checked. Each library file is listed and read at most once per check.
public struct CatalogCompatibility: Codable, Sendable {
    /// Severity of a pad no pin uses (owner decision: review; may become error).
    public static let unusedPadStatus = CatalogCheckStatus.review
    public let records: [CatalogRecordCheck]
    public let footprintRoles: [CatalogFootprintRoles]

    public static func check(_ records: [CatalogInspection], resolver: CatalogReferenceResolver) async throws -> CatalogCompatibility {
        let resolutions = try await resolver.resolve(records.flatMap(\.references))
        func resolved(_ r: CatalogResolution) -> CatalogLibraryEntry? { [.found, .foundByFallback].contains(r.status) && r.candidates.count == 1 ? r.candidates[0] : nil }
        let items = try await resolver.designators(resolutions.compactMap(resolved))
        // A symbol with neither path nor item and a clean mapping is empty; a broken mapping or a path without item is not.
        // An empty footprint is a BOM-only part in any slot, whatever its mapping diagnostics (owner rule R2).
        func isEmpty(_ r: CatalogLibraryReference) -> Bool {
            CatalogResolution.isEmptyFootprint(r) || (r.kind == .symbol && (r.path ?? "").isEmpty && (r.item ?? "").isEmpty && r.diagnostics.isEmpty)
        }
        func failure(_ noun: String, _ r: CatalogResolution) -> String {
            "\(noun) \(r.reference.item ?? ""): \(r.status.rawValue)" + (r.diagnostics.isEmpty ? "" : " (\(r.diagnostics.joined(separator: "; ")))")
        }
        var checks: [CatalogRecordCheck] = [], offset = 0
        for record in records {
            let own = Array(resolutions[offset..<offset + record.references.count]); offset += record.references.count
            let broken = CatalogResolution.brokenLinks(own) // owner rule R2: an unresolved footprint is broken only when no footprint of the record resolves
            var reasons: [String] = [], symbol: CatalogLibraryEntry?, pins: [CatalogCheckPin]?, symbolProblems: [String] = []
            if let s = own.first(where: { $0.reference.kind == .symbol }) {
                if isEmpty(s.reference) { reasons.append("Symbol reference is empty (broken link)") }
                else if let entry = resolved(s) {
                    symbol = entry
                    switch items[entry.itemKey] {
                    case let .success(read)?: pins = read.pins; symbolProblems = read.problems
                    case let .failure(error)?: reasons.append("Cannot read symbol \(entry.name): \(error)")
                    case nil: reasons.append("Cannot read symbol \(entry.name)")
                    }
                } else { reasons.append(failure("Symbol", s)) }
            } else { reasons.append("No symbol reference is mapped") }
            let unnamed = pins?.filter { $0.designator.trimmingCharacters(in: .whitespaces).isEmpty } ?? []
            if !unnamed.isEmpty { reasons.append("Pins without a designator: " + unnamed.map { $0.name.isEmpty ? "(unnamed)" : $0.name }.joined(separator: ", ")) }
            let footprints = own.enumerated().filter { $0.element.reference.kind == .footprint }.map { position, f -> CatalogFootprintCheck in
                func result(_ status: CatalogCheckStatus, _ reasons: [String], _ entry: CatalogLibraryEntry? = nil, _ matrix: [CatalogPadRole] = []) -> CatalogFootprintCheck {
                    .init(index: f.reference.index, path: f.reference.path, item: f.reference.item, entry: entry, status: status, reasons: reasons, matrix: matrix)
                }
                if isEmpty(f.reference) { return result(.ok, ["No footprint (BOM-only part)"]) }
                guard let entry = resolved(f) else {
                    return broken.contains(position) ? result(.error, [failure("Footprint", f)]) : result(.ok, [failure("Footprint", f) + " (not flagged: another footprint of this record resolves)"])
                }
                guard case let .success(read)? = items[entry.itemKey] else {
                    let detail = if case let .failure(error)? = items[entry.itemKey] { ": \(error)" } else { "" }
                    return result(.error, ["Cannot read footprint \(entry.name)\(detail)"], entry)
                }
                guard let pins else { return result(.ok, ["Pins not compared: the symbol is unavailable"], entry) }
                var (status, reasons, matrix) = compare(pins.filter { !unnamed.contains($0) }, read.pads)
                // An object the reader skipped may be a pin or pad: never ok, so never a suggestion either.
                for (noun, objects, problems) in [("Symbol \(symbol?.name ?? "")", "pins", symbolProblems), ("Footprint \(entry.name)", "pads", read.problems)] where !problems.isEmpty {
                    status = max(status, .review)
                    reasons.append("\(noun) has unread objects; \(objects) may be incomplete: " + problems.prefix(3).joined(separator: "; ") + (problems.count > 3 ? " (+\(problems.count - 3) more)" : ""))
                }
                return result(status, reasons, entry, matrix)
            }
            let status = max(reasons.isEmpty ? .ok : .error, footprints.map(\.status).max() ?? .ok)
            checks.append(.init(key: record.record.key, prior: record.record.cells, status: status, reasons: reasons, symbol: symbol, footprints: footprints, suggestion: nil))
        }
        // Only a footprint already passing for the same symbol entry is ever suggested. Votes count resolved footprints,
        // so spellings of one item add up; the most common stored spelling is proposed.
        var passing: [[String]: [[String]: [[String]: Int]]] = [:] // symbol -> footprint -> stored [path, item] -> records
        for check in checks where check.status == .ok {
            guard let symbol = check.symbol else { continue }
            let used = Dictionary(check.footprints.compactMap { f in f.entry.map { ($0.identity, [f.path ?? "", f.item ?? ""]) } }) { first, _ in first }
            for (footprint, spelling) in used { passing[symbol.identity, default: [:]][footprint, default: [:]][spelling, default: 0] += 1 }
        }
        func first(_ votes: [([String], Int)]) -> ([String], Int)? { votes.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.lexicographicallyPrecedes($1.0) }.first }
        checks = checks.map { check in
            guard check.status != .ok, let symbol = check.symbol, let slot = check.primaryFootprint.flatMap({ $0.status != .ok ? $0 : nil }) ?? check.footprints.first(where: { $0.status != .ok }),
                  let best = first((passing[symbol.identity] ?? [:]).values.compactMap { spellings in
                      first(spellings.map { ($0.key, $0.value) }).map { ($0.0, spellings.values.reduce(0, +)) }
                  }) else { return check }
            return .init(key: check.key, prior: check.prior, status: check.status, reasons: check.reasons, symbol: check.symbol, footprints: check.footprints,
                         suggestion: .init(index: slot.index, path: best.0[0], item: best.0[1], count: best.1))
        }
        var roles: [[String]: (entry: CatalogLibraryEntry, pads: [String: Set<String>])] = [:]
        for footprint in checks.flatMap(\.footprints) where !footprint.matrix.isEmpty {
            guard let entry = footprint.entry else { continue }
            for row in footprint.matrix { roles[entry.identity, default: (entry, [:])].pads[row.pad, default: []].formUnion(row.pins.map(\.name)) }
        }
        let footprintRoles = roles.values.sorted { $0.entry.identity.lexicographicallyPrecedes($1.entry.identity) }.map { role in
            CatalogFootprintRoles(entry: role.entry, pads: role.pads.keys.sorted(by: natural).map { .init(pad: $0, names: role.pads[$0]!.sorted(by: natural)) })
        }
        return .init(records: checks, footprintRoles: footprintRoles)
    }

    private static func natural(_ a: String, _ b: String) -> Bool { a.localizedStandardCompare(b) == .orderedAscending }
    private static func compare(_ pins: [CatalogCheckPin], _ pads: [String]) -> (CatalogCheckStatus, [String], [CatalogPadRole]) {
        func list(_ noun: String, _ names: [String], _ tail: String) -> String {
            names.count == 1 ? "\(noun) \(names[0]) has \(tail)" : "\(noun)s \(names.joined(separator: ", ")) have \(tail)"
        }
        let padSet = Set(pads), onPad = Dictionary(grouping: pins.filter { padSet.contains($0.designator) }, by: \.designator)
        let matrix = padSet.sorted(by: natural).map { CatalogPadRole(pad: $0, pins: onPad[$0] ?? []) }
        var status = CatalogCheckStatus.ok, reasons: [String] = []
        let padless = Set(pins.map(\.designator)).subtracting(padSet).sorted(by: natural)
        if !padless.isEmpty { status = .error; reasons.append(list("Pin", padless, "no pad")) }
        let unused = matrix.filter(\.pins.isEmpty).map(\.pad)
        if !unused.isEmpty { status = max(status, unusedPadStatus); reasons.append(list("Pad", unused, "no pin")) }
        for row in matrix where row.pins.count > 1 {
            status = max(status, .review); reasons.append("Pad \(row.pad) has \(row.pins.count) pins: " + row.pins.map(\.name).joined(separator: ", "))
        }
        return (status, reasons, matrix)
    }
}

struct CatalogItemKey: Hashable, Sendable {
    let fingerprint: String, embeddedPath: String?, name: String, kind: CatalogLibraryReference.Kind
}
struct CatalogItemDesignators: Sendable {
    var pins: [CatalogCheckPin] = []
    /// Every pad with a non-empty designator; several pads may share one.
    var pads: [String] = []
    /// Reader problems: skipped objects may be pins or pads.
    var problems: [String] = []
}
extension CatalogLibraryEntry {
    var itemKey: CatalogItemKey { .init(fingerprint: sourceFingerprint, embeddedPath: embeddedPath, name: name, kind: kind) }
    /// The resolved entry, not its content: two copies of one library are different entries.
    var identity: [String] { [source.path, embeddedPath ?? "", String(index)] }
}

extension CatalogReferenceResolver {
    /// Pin or pad designators of each entry. Each source file (and each IntLib stream) is read and parsed at most once;
    /// only designator lists are cached, never geometry.
    func designators(_ entries: [CatalogLibraryEntry]) async throws -> [CatalogItemKey: Result<CatalogItemDesignators, any Error>] {
        var result: [CatalogItemKey: Result<CatalogItemDesignators, any Error>] = [:]
        let unique = Dictionary(entries.map { ($0.itemKey, $0) }) { first, _ in first }
        for (key, _) in unique { if let cached = itemCache[key] { result[key] = .success(cached) } }
        let pending = Dictionary(grouping: unique.values.filter { result[$0.itemKey] == nil }, by: \.source)
        for (source, group) in pending {
            try Task.checkCancellation()
            let bytes = Result { try data(source) }
            if case .success = bytes { itemReads += 1 }
            let fingerprint = bytes.map(Self.fingerprint)
            var integrated: Result<IntegratedLibrary, any Error>?
            for (embedded, items) in Dictionary(grouping: group, by: \.embeddedPath) {
                do {
                    let file = try bytes.get()
                    guard try fingerprint.get() == items[0].sourceFingerprint else { invalidateCache(); throw CatalogError.invalid("library changed since it was listed; check again") }
                    var stream = file
                    if let embedded {
                        if integrated == nil { integrated = Result { try IntegratedLibrary(data: file) } }
                        stream = try integrated!.get().embeddedData(at: embedded, maximumBytes: limits.embeddedBytes)
                    }
                    if items[0].kind == .symbol {
                        let library = try SchematicLibrary(data: stream)
                        for entry in items {
                            result[entry.itemKey] = Result {
                                let symbol = try library.symbol(named: entry.name)
                                return .init(pins: symbol.schematic.drawingOrder.compactMap { id in
                                    guard let node = symbol.schematic.nodes[id], node.displayMode == 0, let pin = SchematicPin(id, node) else { return nil }
                                    return CatalogCheckPin(designator: pin.designator, name: pin.name, electrical: pin.electrical.map { String(describing: $0) })
                                }, problems: symbol.problems.map(\.message))
                            }
                        }
                    } else {
                        let library = try PcbLibrary(data: stream)
                        for entry in items {
                            do {
                                let footprint = try await library.footprint(named: entry.name), board = footprint.board
                                result[entry.itemKey] = .success(.init(pads: board.pads.ids.compactMap { board.pads[$0]?.designator }.filter { !$0.isEmpty }, problems: footprint.problems.map(\.description)))
                            } catch is CancellationError { throw CancellationError() }
                            catch { result[entry.itemKey] = .failure(error) }
                        }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { for entry in items { result[entry.itemKey] = .failure(error) } }
            }
        }
        // Same bound and policy as the listing cache: over budget, start again rather than grow.
        for (key, read) in result where itemCache[key] == nil {
            guard case let .success(value) = read else { continue }
            let cost = 64 + key.name.utf8.count + value.pads.reduce(0) { $0 + 16 + $1.utf8.count }
                + value.pins.reduce(0) { $0 + 48 + $1.designator.utf8.count + $1.name.utf8.count } + value.problems.reduce(0) { $0 + 16 + $1.utf8.count }
            if cost > limits.cachedCatalogBytes - itemCacheBytes { itemCache.removeAll(keepingCapacity: true); itemCacheBytes = 0 }
            if cost <= limits.cachedCatalogBytes { itemCache[key] = value; itemCacheBytes += cost }
        }
        return result
    }
}
