import SwiftiumModel
import Foundation
import AltiumFormats

/// Stored and live derived BOM lines joined with the project's placed parts by catalog ID, as Altium derives designators
/// and quantities live (the BomDoc stores neither). Without parts, project-only projections are unavailable.
public struct BomTable: Codable, Sendable, Equatable {
    public struct Line: Codable, Sendable, Equatable, Identifiable {
        /// The user line number when stored, else a free number in designator order.
        public var number: Int
        /// One per BOM unit (multi-part components once), natural order.
        public var designators: [String]
        /// Fitted units per project variant, in `variants` order.
        public var variantQuantities: [Int]
        public var comment, description, footprint, manufacturer, partNumber, supplier, supplierPartNumber, lifecycle: String
        public var parameters: [String: String] = [:]
        public var cells: [String: String] = [:]
        /// A live design item absent from the BomDoc; never added to `bom.items`.
        public var derived = false
        public var item: ActiveBom.Item
        public var id: Int { item.index }
        public var catalogID: String { item.uniqueID }
        /// A manual line counts its stored placements' quantities.
        public var quantity: Int { item.isManual ? item.placements.reduce(0) { $0 + $1.quantity } : designators.count }
        public var status: String { item.status }
        public var designItemID: String { item.designItemID }

        /// A column's cell text by column ID (the table's sort key); "" when the line has none.
        public subscript(cell id: String) -> String { cells[id] ?? "" }

        /// Nil when the variant is absent: a table may still render an old row while new columns arrive.
        public func quantity(inVariant index: Int) -> Int? {
            variantQuantities.indices.contains(index) ? variantQuantities[index] : nil
        }
    }

    public var columns: [Column]
    public var bom: ActiveBom
    public var variants: [String]
    public var lines: [Line]
    /// Included placed parts without a catalog key, so no live line can be formed.
    public var unmatched: [String]
    public var hasProjectContext: Bool
    public var totalQuantity: Int { lines.reduce(0) { $0 + $1.quantity } }
    public var header: [PcbLayerStack.Property] { bom.header }
    public var issues: [String] { bom.issues }

    public init(bom: ActiveBom, parts: VariantMatrix?) {
        self.bom = bom
        hasProjectContext = parts != nil
        let variants = parts?.variants.map(\.name) ?? []
        self.variants = variants
        let index = Dictionary(bom.items.map { ($0.uniqueID.uppercased(), $0.index) }, uniquingKeysWith: { first, _ in first })
        let included = parts?.components.filter(\.includedInBOM) ?? []
        func storedIndex(of keys: [String]) -> Int? { keys.lazy.compactMap { index[$0] }.first }
        let keys = Set(included.flatMap { [$0.catalogKeys] + $0.alternateKeys.compactMap { $0 } }
            .filter { storedIndex(of: $0) == nil }.compactMap(\.first)).sorted()
        let derived = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($0.element, -1 - $0.offset) })
        let items = bom.items + keys.map { key in
            let split = key.lastIndex(of: "\\")
            return ActiveBom.Item(index: derived[key]!, uniqueID: key,
                                  designItemID: split.map { String(key[key.index(after: $0)...]) } ?? key,
                                  itemSource: split.map { String(key[..<$0]) } ?? "", itemType: "Automatic-NonVault", status: "Not in BomDoc")
        }
        var members: [Int: [VariantMatrix.Component]] = [:], alternates: [Int: [VariantMatrix.Component]] = [:], unmatched: [String] = []
        func itemIndex(of keys: [String]) -> Int? { storedIndex(of: keys) ?? keys.first.flatMap { derived[$0] } }
        for part in included {
            if let item = itemIndex(of: part.catalogKeys) { members[item, default: []].append(part) } else { unmatched.append(part.designator) }
            // A variant's alternate part counts on its own item in that variant.
            for keys in Set(part.alternateKeys.compactMap { $0 }) { if let item = itemIndex(of: keys) { alternates[item, default: []].append(part) } }
        }
        func natural(_ names: some Sequence<String>) -> [String] { names.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
        var lines = items.map { item in
            let parts = members[item.index] ?? [], swappedParts = alternates[item.index] ?? []
            // Multi-part components: one unit per reference; a unit is fitted in a variant when any of its parts is, on the
            // placed part's item unless the variant fits an alternate part.
            let units = Dictionary(grouping: parts, by: \.reference)
            let swapped = Dictionary(grouping: swappedParts, by: \.reference)
            // A manual line's designators are its stored placements' (`_A`, `_WK`).
            let designators = item.isManual ? item.placements.map(\.designator).filter { !$0.isEmpty } : natural(units.keys)
            // Every line, including derived items, has exactly one quantity per variant in this snapshot.
            let fitted = variants.indices.map { v -> [String] in
                guard !item.isManual else { return designators }
                let placed = units.filter { $0.value.contains { $0.fitting[v] == .fitted || $0.fitting[v] == .unknown } }.keys
                let alternate = swapped.filter { $0.value.contains { part in
                    part.fitting[v] == .alternate && part.alternateKeys[v].flatMap { itemIndex(of: $0) } == item.index
                } }.keys
                return natural(Set(placed).union(alternate))
            }
            let manualQuantity = item.placements.reduce(0) { $0 + $1.quantity }
            let counts = item.isManual ? variants.map { _ in manualQuantity } : fitted.map(\.count)
            func first(_ values: String?...) -> String { values.lazy.compactMap { $0 }.first { !$0.isEmpty } ?? "" }
            var line = Line(number: 0, designators: designators, variantQuantities: counts,
                        comment: first(item.comment, item.parameter("Comment")), description: first(item.description, item.parameter("Description")),
                        footprint: first(item.parameter("Footprint"), parts.first?.footprint),
                        manufacturer: first(item.choice("MANUFACTURER"), item.parameter("Manufacturer"), item.parameter("Manufacturer 1")),
                        partNumber: first(item.choice("MANUFACTURERPARTNO"), item.parameter("Manufacturer Part Number"), item.parameter("Manufacturer Part Number 1")),
                        supplier: first(item.choice("SUPPLIER"), item.parameter("Supplier 1"), item.parameter("Supplier")),
                        supplierPartNumber: first(item.choice("SUPPLIERPARTNO"), item.parameter("Supplier Part Number 1"), item.parameter("Supplier Part Number")),
                        lifecycle: first(item.choice("LIFECYCLESTATUS")), derived: item.index < 0, item: item)
            var values: [String: Set<String>] = [:]
            for part in parts {
                for (key, value) in part.parameters {
                    let name = values.keys.first { $0.caseInsensitiveCompare(key) == .orderedSame } ?? key
                    values[name, default: []].insert(value)
                }
            }
            line.parameters = values.mapValues { $0.filter { !$0.isEmpty }.sorted().joined(separator: "; ") }
            for field in (item.customParameters + item.parameters).reversed() {
                let name = line.parameters.keys.first { $0.caseInsensitiveCompare(field.key) == .orderedSame } ?? field.key
                line.parameters[name] = field.value
            }
            func parameter(_ name: String) -> String? { line.parameters.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value }
            func pick(_ current: String, _ names: String...) -> String {
                return ([current] + names.map(parameter)).lazy.compactMap { $0 }.first { !$0.isEmpty } ?? ""
            }
            line.comment = pick(line.comment, "Comment")
            line.description = pick(line.description, "Description")
            line.footprint = pick(line.footprint, "Footprint")
            line.manufacturer = pick(line.manufacturer, "Manufacturer", "Manufacturer 1")
            line.partNumber = pick(line.partNumber, "Manufacturer Part Number", "Manufacturer Part Number 1")
            line.supplier = pick(line.supplier, "Supplier", "Supplier 1")
            line.supplierPartNumber = pick(line.supplierPartNumber, "Supplier Part Number", "Supplier Part Number 1")
            return line
        }
        // Designator order (the BomDoc's default sort); items without placed parts and manual lines last, in file order.
        lines.sort { a, b in
            switch (a.item.isManual ? nil : a.designators.first, b.item.isManual ? nil : b.designators.first) {
            case let (x?, y?): x.localizedStandardCompare(y) == .orderedAscending
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): a.id < b.id
            }
        }
        var usedNumbers = Set(lines.compactMap { Int($0.item.lineNumber) }), nextNumber = 1
        for i in lines.indices {
            if let stored = Int(lines[i].item.lineNumber) { lines[i].number = stored }
            else {
                while usedNumbers.contains(nextNumber) { nextNumber += 1 }
                lines[i].number = nextNumber
                usedNumbers.insert(nextNumber)
            }
        }
        columns = Self.columnDefinitions(bom: bom, variants: variants, lines: lines)
        if parts == nil {
            columns.removeAll { ["designator", "designators", "quantity"].contains($0.id.lowercased()) || $0.id.lowercased().hasPrefix("quantity@") }
        }
        for i in lines.indices { lines[i].cells = Self.cells(lines[i], columns: columns, variants: variants) }
        self.lines = lines
        self.unmatched = unmatched
    }

    /// The selection bar's view of one line: summary fields, then every stored parameter, part choice keys ("<choice>.<KEY>") and raw keys.
    public func info(_ line: Line) -> ObjectInfo {
        let item = line.item
        var info = ObjectInfo(kind: "BOM line", title: line.comment.isEmpty ? item.designItemID : line.comment,
                              subtitle: hasProjectContext ? "Line \(line.number) · ×\(line.quantity)" : "Line \(line.number)")
        info.notes = line.description.isEmpty ? [] : [line.description]
        typealias Field = ObjectInfo.Field
        info.properties = (hasProjectContext ? [Field("Designators", line.designators.joined(separator: ", ")), Field("Quantity", String(line.quantity))] : [])
            + zip(variants, line.variantQuantities).map { Field("Qty \($0)", String($1)) }
            + [Field("Footprint", line.footprint), Field("Manufacturer", line.manufacturer), Field("Manufacturer part", line.partNumber),
               Field("Supplier", line.supplier), Field("Supplier part", line.supplierPartNumber), Field("Lifecycle", line.lifecycle),
               Field("Status", line.status), Field("Design item ID", item.designItemID), Field("Item source", item.itemSource),
               Field("Item type", item.itemType), Field("Note", item.note), Field("Catalog ID", item.uniqueID)]
        info.parameters = line.parameters.sorted { $0.key < $1.key }.map { Field($0.key, $0.value) }
            + item.partChoices.enumerated().flatMap { n, choice in choice.map { Field("\(n + 1).\($0.key)", $0.value) } }
            + item.raw.map { Field($0.key, $0.value) }
        info.links = ObjectInfo.links(in: info.parameters)
        return info
    }
}
