import Foundation
import SwiftiumModel

/// An ActiveBOM document (.BomDoc), read-only: plain-text `|RECORD=…|KEY=value` lines.
/// It stores the BOM's catalog items (one per BOM line, with library parameters and part choices) and view settings, not
/// designators or quantities: Altium derives those from the project's placed parts, so callers join `Item.uniqueID` with them.
/// Every key not decoded here stays in `raw`, `settings` or the item's `raw`.
public struct ActiveBom: Sendable, Codable, Equatable {
    public typealias Property = PcbLayerStack.Property

    public struct Item: Sendable, Codable, Equatable, Identifiable {
        /// Catalog position in the file; negative for a synthetic live item.
        public var index: Int
        /// Library source and item (`<source>\<design item ID>`, or vault `<item GUID>\<revision GUID>`).
        public var uniqueID: String
        public var designItemID, itemSource, itemType, status, description, comment, note: String
        /// User line number; empty when Altium numbers lines itself.
        public var lineNumber: String
        /// COMPONENTPARAMETERS, as stored.
        public var parameters: [Property]
        public var customParameters: [Property]
        /// Manufacturer/supplier part choices, in file order, each with every key as stored.
        public var partChoices: [[Property]]
        /// Every other CatalogItem key.
        public var raw: [Property]
        /// A manual line's placements (`Item` records with its UNIQUEID, VERSION 1.00 files), in file order.
        public var placements: [Placement] = []
        public var id: Int { index }
        /// A user-added BOM line (`Manual-Place Holder`, `Manual-Process`), not a library part of the design.
        public var isManual: Bool { itemType.hasPrefix("Manual") }

        public struct Placement: Sendable, Codable, Equatable {
            public var designator: String
            public var quantity: Int
            public init(designator: String, quantity: Int) { self.designator = designator; self.quantity = quantity }
        }

        public init(index: Int, uniqueID: String, designItemID: String = "", itemSource: String = "", itemType: String = "",
                    status: String = "", description: String = "", comment: String = "", note: String = "", lineNumber: String = "",
                    parameters: [Property] = [], customParameters: [Property] = [], partChoices: [[Property]] = [], raw: [Property] = []) {
            self.index = index; self.uniqueID = uniqueID; self.designItemID = designItemID; self.itemSource = itemSource
            self.itemType = itemType; self.status = status; self.description = description; self.comment = comment
            self.note = note; self.lineNumber = lineNumber; self.parameters = parameters; self.customParameters = customParameters
            self.partChoices = partChoices; self.raw = raw
        }

        public func parameter(_ name: String) -> String? {
            (customParameters + parameters).first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        /// A key of the pinned part choice only (absent or empty reads nil); without a pin, of the first part choice that has it.
        public func choice(_ key: String) -> String? {
            let ordered = defaultChoice.map { [partChoices[$0]] } ?? partChoices
            return ordered.lazy.compactMap { $0.first { $0.key == key }?.value }.first { !$0.isEmpty }
        }
        /// The pinned part choice (`PINNED=True`): the line's default solution in ActiveBOM.
        public var defaultChoice: Int? {
            partChoices.firstIndex { $0.first { $0.key == "PINNED" }?.value.caseInsensitiveCompare("True") == .orderedSame }
        }
        /// A hand-typed solution (`PARTCHOICETYPE=MANUAL`), the only kind Swiftium removes.
        public func isManual(_ choice: Int) -> Bool {
            partChoices.indices.contains(choice) && partChoices[choice].first { $0.key == "PARTCHOICETYPE" }?.value == "MANUAL"
        }
    }

    /// The BOM record (date, currency, production quantity…).
    public var header: [Property]
    public var items: [Item]
    /// Variant names with their own quantity column in the consolidated view (`Quantity@<variant>`).
    public var variants: [String]
    /// Every other record's keys as `<Record>.<KEY>`.
    public var settings: [Property]
    public var issues: [String]

    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        try Task.checkCancellation()  // a closed tab's load stops here
        self.init(data: data)
    }

    public init(data: Data) {
        // Older files are ANSI; accept UTF-8 when it is valid.
        self.init(text: String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self))
    }

    public init(text: String) {
        header = []; items = []; variants = []; settings = []; issues = []
        let physical = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var records: [(number: Int, text: String)] = []
        for (number, line) in physical.enumerated() {
            let start = line.uppercased()
            if start.hasPrefix("|RECORD=") || start.hasPrefix("RECORD=") { records.append((number, line)) }
            else if !records.isEmpty, number != physical.count - 1 || !line.isEmpty { records[records.count - 1].text += "\n" + line }
            else if !line.trimmingCharacters(in: .whitespaces).isEmpty { issues.append("Line \(number + 1) has no RECORD.") }
        }
        for (number, line) in records {
            var fields: [Property] = line.split(separator: "|", omittingEmptySubsequences: true).compactMap { field in
                guard let eq = field.firstIndex(of: "=") else { return nil }
                return Property(key: String(field[..<eq]), value: String(field[eq...].dropFirst()))
            }
            guard let record = fields.first(where: { $0.key.caseInsensitiveCompare("RECORD") == .orderedSame })?.value else {
                issues.append("Line \(number + 1) has no RECORD."); continue
            }
            fields.removeAll { $0.key.caseInsensitiveCompare("RECORD") == .orderedSame }
            func value(_ key: String) -> String { fields.first { $0.key == key }?.value ?? "" }
            switch record {
            case "BOM": header = fields
            case "CatalogItem":
                let decoded: Set = ["UNIQUEID", "DESIGNITEMID", "ITEMSOURCE", "ITEMTYPE", "STATUS", "DESCRIPTION", "USERCOMMENTS", "NOTE",
                                    "LINENUMBER", "COMPONENTPARAMETERS", "CUSTOMPARAMETERS"]
                items.append(Item(index: items.count, uniqueID: value("UNIQUEID"), designItemID: value("DESIGNITEMID"), itemSource: value("ITEMSOURCE"),
                                  itemType: value("ITEMTYPE"), status: value("STATUS"), description: value("DESCRIPTION"), comment: value("USERCOMMENTS"),
                                  note: value("NOTE"), lineNumber: value("LINENUMBER"), parameters: Self.parameters(value("COMPONENTPARAMETERS")),
                                  customParameters: Self.parameters(value("CUSTOMPARAMETERS")), partChoices: [],
                                  raw: fields.filter { !decoded.contains($0.key) }))
            case "PartChoice":
                // A part choice belongs to the catalog item before it.
                if items.isEmpty { issues.append("Line \(number + 1): part choice before any catalog item.") } else { items[items.count - 1].partChoices.append(fields) }
            default:
                if record == "Item", value("ITEMTYPE").hasPrefix("Manual"),
                   let item = items.firstIndex(where: { $0.uniqueID == value("UNIQUEID") && $0.isManual }) {
                    items[item].placements.append(.init(designator: value("DESIGNATOR"), quantity: Int(value("QUANTITY")) ?? 1))
                }
                if record == "VisibleOrderOptions2" {
                    // "Quantity@AD9912=-1!Price@AD9912=-1": per-variant columns.
                    for column in value("CONSOLIDATEDVIEW").split(separator: "!") where column.hasPrefix("Quantity@") {
                        variants.append(String(column.dropFirst(9).prefix { $0 != "=" }))
                    }
                }
                settings += fields.map { Property(key: record + "." + $0.key, value: $0.value) }
            }
        }
    }

    /// `"Key=Value",Key=Value,…`: comma-separated, double-quoted when the field holds a comma or quote ("" escapes a quote).
    static func parameters(_ text: String) -> [Property] {
        var fields: [String] = [], current = "", quoted = false, previous: Character?
        for c in text {
            if c == "\"" {
                // A quote right after a closing quote is an escaped quote.
                if !quoted, previous == "\"" { current.append(c); previous = nil; quoted = true; continue }
                quoted.toggle()
            } else if c == ",", !quoted {
                fields.append(current); current = ""
            } else {
                current.append(c)
            }
            previous = c
        }
        if !current.isEmpty || !fields.isEmpty { fields.append(current) }
        return fields.compactMap { field in
            guard let eq = field.firstIndex(of: "=") else { return field.isEmpty ? nil : Property(key: field, value: "") }
            return Property(key: String(field[..<eq]), value: String(field[eq...].dropFirst()))
        }
    }
}
