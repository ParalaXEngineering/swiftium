import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel

extension BomTable {
    public struct Column: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var title: String
        public var visible: Bool
    }

    /// A stored `!`-list option (`<Record>.<KEY>`) as name/value pairs, in order.
    static func optionList(_ bom: ActiveBom, _ key: String) -> [(String, String)] {
        bom.settings.filter { $0.key == key }.flatMap { property in
            property.value.split(separator: "!").map { entry in
                let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
            }
        }
    }

    /// Native column names are also customization IDs, so aliases never change saved visibility.
    static func columnDefinitions(bom: ActiveBom, variants: [String], lines: [Line]) -> [Column] {
        func pairs(_ key: String) -> [(String, String)] { optionList(bom, key) }
        let legacy = pairs("VisibleOrderOptions.VISIBLEORDER"), base = pairs("VisibleOrderOptions2.BASEVIEW")
        let layout = base.isEmpty ? legacy : base
        let defaults = ["Line #", "Designator", "Quantity", "Comment", "Footprint", "Manufacturer", "Manufacturer Part Number", "Supplier", "Supplier Part Number"] + variants.map { "Quantity@" + $0 }
        let visible = Set((layout.isEmpty ? defaults : layout.filter { $0.1 != "-1" }.map(\.0)).map { $0.lowercased() })
        let aliases = Dictionary(pairs("ColumnsAliases.COLUMNSALIASES"), uniquingKeysWith: { first, _ in first })
        let builtins = defaults + ["Description", "Lifecycle", "Status", "DesignItemId", "Item Source", "Item Type", "Note", "Catalog ID", "LibRef", "Library Reference", "Fitted", "Revision ID", "Revision State", "Revision Status"]
        var names = layout.map(\.0) + builtins + variants.map { "Quantity@" + $0 }
        for key in ["VisibleOrderOptions.VISIBLEORDER", "VisibleOrderOptions2.BASEVIEW", "VisibleOrderOptions2.FLATVIEW",
                    "VisibleOrderOptions2.CONSOLIDATEDVIEW", "ColumnsAliases.COLUMNSALIASES", "CustomColumns.CUSTOMCOLUMNS"] {
            names += pairs(key).map(\.0)
        }
        names += lines.flatMap { $0.parameters.keys }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var seen = Set<String>()
        return names.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.map {
            Column(id: $0, title: aliases[$0] ?? ($0.hasPrefix("Quantity@") ? "Qty " + $0.dropFirst(9) : $0), visible: visible.contains($0.lowercased()))
        }
    }

    /// Format once per joined snapshot, never on row selection or a cell's body evaluation.
    static func cells(_ line: Line, columns: [Column], variants: [String]) -> [String: String] {
        func parameter(_ name: String) -> String? { line.parameters.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value }
        func value(_ name: String) -> String {
            switch name.lowercased() {
            case "line #": return String(line.number)
            case "designator", "designators": return line.designators.joined(separator: ", ")
            case "quantity": return String(line.quantity)
            case "comment": return line.comment
            case "description": return line.description
            case "footprint": return line.footprint
            case "libref", "library reference": return parameter("LibRef") ?? parameter("Library Reference") ?? ""
            case "manufacturer": return line.manufacturer
            case "manufacturer part number": return line.partNumber
            case "supplier": return line.supplier
            case "supplier part number": return line.supplierPartNumber
            case "lifecycle": return line.lifecycle
            case "status": return line.status
            case "designitemid": return line.item.designItemID
            case "item source": return line.item.itemSource
            case "item type": return line.item.itemType
            case "note": return line.item.note
            case "catalog id": return line.item.uniqueID
            default: break
            }
            if name.hasPrefix("Quantity@") {
                return variants.firstIndex(of: String(name.dropFirst(9))).flatMap { line.quantity(inVariant: $0) }.map(String.init) ?? "—"
            }
            let fields = name.split(separator: " ")
            // Keep each numbered offer's vendor, part and price together, ahead of stale library parameters.
            if let last = fields.last, let index = Int(last), index > 0, line.item.partChoices.indices.contains(index - 1) {
                let key: String? = switch fields.dropLast().joined(separator: " ").lowercased() {
                case "manufacturer": "MANUFACTURER"
                case "manufacturer part number": "MANUFACTURERPARTNO"
                case "manufacturer lifecycle": "LIFECYCLESTATUS"
                case "supplier": "SUPPLIER"
                case "supplier part number": "SUPPLIERPARTNO"
                case "supplier unit price": "BESTUNITPRICE"
                default: nil
                }
                if let key { return line.item.partChoices[index - 1].first { $0.key == key }?.value ?? "" }
                if fields.dropLast().joined(separator: " ").lowercased() == "supplier subtotal" {
                    return subtotal(unitPrice: line.item.partChoices[index - 1].first { $0.key == "BESTUNITPRICE" }?.value ?? "", quantity: line.quantity)
                }
            }
            if let value = parameter(name) { return value }
            // ponytail: expose stored values only; live supplier pricing and custom formulas need their own evaluator.
            return line.item.raw.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value ?? ""
        }
        return Dictionary(uniqueKeysWithValues: columns.map { ($0.id, value($0.id)) })
    }

    /// `Supplier Subtotal <k>`: the stored unit price times the line's quantity, in the unit price's own text form (symbol or
    /// currency text around the number kept, decimals of the price, 2 when it has none). Public for the tests and the BOM tab.
    /// Only a plain dot-decimal price (the first run of digits, dots and commas matching `^[0-9]+(\.[0-9]+)?$`) is multiplied;
    /// anything else (comma, second dot, leading or trailing dot, no number) gives "".
    /// ponytail: the first run is the price; a text with several numbers uses the first. No quantity price breaks.
    public static func subtotal(unitPrice: String, quantity: Int) -> String {
        guard let run = unitPrice.firstRange(of: /[0-9.,]+/) else { return "" }
        let number = String(unitPrice[run])
        guard number.wholeMatch(of: /[0-9]+(\.[0-9]+)?/) != nil, let price = Double(number) else { return "" }
        let decimals = number.firstIndex(of: ".").map { number.distance(from: $0, to: number.endIndex) - 1 } ?? 2
        return String(unitPrice[..<run.lowerBound]) + String(format: "%.\(decimals)f", price * Double(quantity)) + String(unitPrice[run.upperBound...])
    }

    /// Nil when the stored grid filter is empty, inactive or has no criteria; else why a BomDoc-sourced OutJob BOM (`ProjectBOM(_:bomDoc:includeNotFitted:)`) refuses it. The filter is hex
    /// text of a Delphi `TPF0` stream: `Filter.Active` with a value byte (8 false, 9 true), `Filter.Criteria` with 0x0A, a
    /// little-endian Int32 length and that many bytes, all zero when there is no criterion (Mini-Rambo).
    static func filterRefusal(_ bom: ActiveBom) -> String? {
        guard let hex = bom.settings.first(where: { $0.key == "FilterOptions.FILTER" })?.value, !hex.isEmpty else { return nil }
        let digits = Array(hex.utf8)
        let bytes = stride(from: 0, to: digits.count - 1, by: 2).compactMap { UInt8(String(decoding: digits[$0...$0 + 1], as: UTF8.self), radix: 16) }
        func after(_ name: String, _ count: Int) -> ArraySlice<UInt8>? {
            guard let range = bytes.firstRange(of: Array(name.utf8)), range.upperBound + count <= bytes.count else { return nil }
            return bytes[range.upperBound..<range.upperBound + count]
        }
        if bytes.count * 2 == digits.count, bytes.starts(with: Array("TPF0".utf8)) {
            if after("Filter.Active", 1)?.first == 8 { return nil }
            if let head = after("Filter.Criteria", 5), head.first == 0x0A {
                let length = head.dropFirst().reversed().reduce(0) { $0 << 8 | Int($1) }
                if let data = after("Filter.Criteria", 5 + length), data.dropFirst(5).allSatisfy({ $0 == 0 }) { return nil }
            }
        }
        return "The BomDoc's stored line filter is not decoded; Swiftium cannot write its filtered BOM"
    }

    public func filteredLines(_ query: String) -> [Line] {
        query.isEmpty ? lines : lines.filter { $0.cells.values.contains { $0.localizedCaseInsensitiveContains(query) } }
    }

    /// Document-qualified targets shared by the GUI and the headless BOM query.
    public struct DesignSelection: Codable, Sendable, Equatable {
        public struct Sheet: Codable, Sendable, Equatable {
            public var file: String
            public var parts: [SchematicNodeID]
            public var partsByInstance: [String: [SchematicNodeID]] = [:]
        }
        public struct Component: Codable, Sendable, Equatable {
            public var uniqueID: String?
            public var designator: String
            public init(uniqueID: String?, designator: String) { self.uniqueID = uniqueID; self.designator = designator }
        }
        public var sheets: [Sheet]
        public var components: [Component]
    }

    /// Physical references, including PCB-only placements and every schematic unit/channel selected by a stored or live line.
    public func probeReferences(_ lines: Set<Line.ID>, in compiled: CompiledProject) -> [String] {
        let selection = designSelection(lines, in: compiled)
        let pcb = Self.pcbOnlyComponents(in: compiled)
        let identities = Set(pcb.map(\.uniqueID).filter { !$0.isEmpty })
        let labels = Set(pcb.map { $0.designator.uppercased() })
        let placed = selection.components.filter {
            if let id = $0.uniqueID, !id.isEmpty { return identities.contains(id) }
            return labels.contains($0.designator.uppercased())
        }.map(\.designator)
        return Array(Set(placed + compiled.components.filter { part in
            let instance = compiled.instances[part.instance]
            return selection.sheets.contains { $0.file == instance.sheet && $0.partsByInstance[instance.path]?.contains(part.id) == true }
        }.map(\.reference))).sorted(by: CompiledProject.natural)
    }

    private static func pcbOnlyComponents(in compiled: CompiledProject) -> [PCBSide.Component] {
        let linked = Set(compiled.components.compactMap(\.pcbUniqueID).filter { !$0.isEmpty })
        let references = Set(compiled.components.map { $0.reference.uppercased() })
        return (compiled.pcb?.components ?? []).filter { !linked.contains($0.uniqueID) && !references.contains($0.designator.uppercased()) }
    }

    public func designSelection(_ selected: Set<Line.ID>, in compiled: CompiledProject, firstOnly: Bool = false) -> DesignSelection {
        var references = Set(lines.filter { selected.contains($0.id) }.flatMap(\.designators))
        let catalog = Dictionary(bom.items.map { ($0.uniqueID.uppercased(), $0.index) }, uniquingKeysWith: { first, _ in first })
        let derived = Dictionary(lines.filter(\.derived).map { ($0.item.uniqueID.uppercased(), $0.id) }, uniquingKeysWith: { first, _ in first })
        func selectedItem(_ keys: [String]) -> Bool {
            let item = keys.lazy.compactMap { catalog[$0.uppercased()] }.first ?? keys.first.flatMap { derived[$0.uppercased()] }
            return item.map { selected.contains($0) } ?? false
        }
        for part in compiled.components where !references.contains(part.reference) {
            if selectedItem(part.placedCatalogKeys) || selectedItem(part.catalogKeys)
                || part.alternates.contains(where: { $0.map { selectedItem($0.catalogKeys) } ?? false }) {
                references.insert(part.reference)
            }
        }
        let parts = compiled.components.filter { references.contains($0.reference) }
        var sheets: [DesignSelection.Sheet] = [], components: [DesignSelection.Component] = []
        for part in parts {
            let instance = compiled.instances[part.instance], file = instance.sheet
            if let index = sheets.firstIndex(where: { $0.file == file }) {
                if !sheets[index].parts.contains(part.id) { sheets[index].parts.append(part.id) }
                sheets[index].partsByInstance[instance.path, default: []].append(part.id)
            } else { sheets.append(.init(file: file, parts: [part.id], partsByInstance: [instance.path: [part.id]])) }
            let component = DesignSelection.Component(uniqueID: part.pcbUniqueID, designator: part.pcbDesignator ?? part.reference)
            if !components.contains(component) { components.append(component) }
        }
        for part in Self.pcbOnlyComponents(in: compiled) where references.contains(part.designator) || selectedItem(compiled.pcb?.componentCatalogKeys[part.geometryKey] ?? []) {
            let component = DesignSelection.Component(uniqueID: part.uniqueID.isEmpty ? nil : part.uniqueID, designator: part.designator)
            components.append(component)
        }
        if firstOnly, let first = parts.first {
            let instance = compiled.instances[first.instance]
            return DesignSelection(sheets: [.init(file: instance.sheet, parts: [first.id], partsByInstance: [instance.path: [first.id]])],
                                   components: Array(components.prefix(1)))
        }
        return DesignSelection(sheets: sheets, components: firstOnly ? Array(components.prefix(1)) : components)
    }
}
