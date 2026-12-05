import Foundation

/// Original BomDoc bytes (Windows-1252, the file's own line ends). The writer (`BomDocText.replacing`, AltiumFormats) splices
/// in place: every other byte (records, continuation lines, duplicate keys, key order) stays as read.
public struct BomDocText: Sendable, Equatable {
    public let originalData: Data
    public init(originalData: Data) { self.originalData = originalData }
}

/// The BomDoc edits Swiftium writes (release plan RA7, DF-41). Anything else (CatalogItem LINENUMBER and NOTE, CUSTOMPARAMETERS,
/// USERCOMMENTS, caches, supplier offers, filters, columns) has no edit: line order does not matter (owner 2026-11-19), Altium
/// renumbers on save and drops NOTE. `item` is the catalog position (`ActiveBom.Item.index`), `choice` the part choice position
/// within that item (`ActiveBom.Item.partChoices`).
public enum BomDocEdit: Sendable, Equatable {
    /// `RECORD=BOM` `CURRENCY`: three upper-case letters (ISO 4217). No price is converted or refreshed.
    case setCurrency(String)
    /// `RECORD=BOM` `PRODUCTIONQUANTITY`: a positive integer.
    case setProductionQuantity(Int)
    /// Appends a `PARTCHOICETYPE=MANUAL` PartChoice after the item's last part choice, in Altium Designer 26's own layout.
    case addManualSolution(item: Int, ManualSolution)
    /// Pins one part choice as the line's default (`PINNED=True|PRIORITY=1`) and unpins the item's others; nil unpins all.
    case setDefaultSolution(item: Int, choice: Int?)
    /// Removes a `PARTCHOICETYPE=MANUAL` part choice (automatic ones come back from the component's supplier links).
    case removeManualSolution(item: Int, choice: Int)
}

/// A hand-typed manufacturer/supplier solution (Altium's "Add Manual Solution").
public struct ManualSolution: Sendable, Equatable, Codable {
    /// One supplier price break: the unit price from `quantity` parts on, in the BOM currency.
    public struct PriceBreak: Sendable, Equatable, Codable {
        public var quantity: Int
        public var price: Decimal
        public init(quantity: Int, price: Decimal) { self.quantity = quantity; self.price = price }
    }
    public var manufacturer, partNumber, supplier, supplierPartNumber, description: String
    public var availableQuantity: Int
    /// At least one break, quantities increasing.
    public var priceBreaks: [PriceBreak]
    public init(manufacturer: String, partNumber: String, supplier: String = "", supplierPartNumber: String = "", description: String = "",
                availableQuantity: Int = 0, priceBreaks: [PriceBreak]) {
        self.manufacturer = manufacturer; self.partNumber = partNumber; self.supplier = supplier
        self.supplierPartNumber = supplierPartNumber; self.description = description
        self.availableQuantity = availableQuantity; self.priceBreaks = priceBreaks
    }
}

public enum BomDocWriteError: Error, Equatable, Sendable, CustomStringConvertible {
    case refused(String)
    public var description: String { switch self { case let .refused(reason): "BomDoc edit refused: \(reason)" } }
}
