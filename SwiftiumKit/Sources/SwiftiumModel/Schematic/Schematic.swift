import Foundation

public typealias SchematicNodeID = ID<SchematicNode>

/// All coordinates are exact ticks: one 10 mil unit is 100000 ticks, one fraction is one tick.
public struct SchematicPoint: Hashable, Codable, Sendable {
    public var x, y: Int64
    public init(x: Int64 = 0, y: Int64 = 0) { self.x = x; self.y = y }
}
public struct SchematicFont: Hashable, Codable, Sendable {
    public var name: String
    public var size: Double
    public var bold, italic, underline, strikeout: Bool
    /// Escapement in degrees as stored (`ROTATION<n>`).
    public var rotation: Int
    public init(name: String = "Times New Roman", size: Double = 10, bold: Bool = false, italic: Bool = false, underline: Bool = false, strikeout: Bool = false, rotation: Int = 0) {
        self.name = name; self.size = size; self.bold = bold; self.italic = italic; self.underline = underline; self.strikeout = strikeout; self.rotation = rotation
    }
}
extension SchematicNode {
    /// Map the font references this record uses, appending missing combinations to the destination table.
    public mutating func remapFonts(from source: [SchematicFont], into table: inout [SchematicFont]) throws(CommandError) {
        guard !source.isEmpty else { return }
        func mapped(_ id: Int) throws(CommandError) -> Int {
            if id == 0 { return 0 } // Zero refers to the system font, not a table entry.
            guard id > 0, source.indices.contains(id - 1) else { throw .invalidArgument("Font reference is outside its font table") }
            let font = source[id - 1]
            if table.indices.contains(id - 1), table[id - 1] == font { return id }
            if let index = table.firstIndex(of: font) { return index + 1 }
            table.append(font); return table.count
        }
        let previous = font
        font = try mapped(font)
        if font != previous, properties["FONTID"] != nil { properties["FONTID"] = String(font) }
        for key in properties.keys where key.hasSuffix("_CUSTOMFONTID") || key == "TEXTFONTID" {
            guard let id = Int(properties[key]!) else { throw .invalidArgument("Invalid font reference") }
            let destination = try mapped(id)
            if destination != id { properties[key] = String(destination) }
        }
    }
}
public enum SchematicContent: Hashable, Codable, Sendable {
    case sheet(width: Int64, height: Int64, fonts: [SchematicFont])
    case component(currentPart: Int, displayMode: Int, reference: String)
    case pin(length: Int64, conglomerate: Int, name: String, designator: String)
    case path([SchematicPoint], closed: Bool)
    case rectangle(SchematicPoint)
    case ellipse(radiusX: Int64, radiusY: Int64)
    case arc(radiusX: Int64, radiusY: Int64, start: Double, end: Double)
    case image(corner: SchematicPoint)
    case text(String)
    case junction(size: Int64)
    case power(name: String, style: Int)
    case port(name: String, width: Int64, height: Int64, style: Int)
    case container
    case unsupported
}
public struct SchematicNode: Hashable, Codable, Sendable {
    public var parent: SchematicNodeID?
    public var recordKind: Int
    public var part: Int, displayMode: Int
    public var location: SchematicPoint
    public var color, areaColor: UInt32
    public var lineWidth, lineStyle, orientation, justification, font: Int
    public var hidden, solid, transparent, mirrored: Bool
    public var content: SchematicContent
    /// Decoded properties also retain unsupported electrical/visual facts; raw bytes remain in source.
    public var properties: [String: String]
    public init(recordKind: Int, content: SchematicContent = .unsupported, properties: [String:String] = [:]) {
        self.recordKind = recordKind; self.content = content; self.properties = properties
        parent = nil; part = -1; displayMode = 0; location = .init(); color = 0; areaColor = 0
        lineWidth = 1; lineStyle = 0; orientation = 0; justification = 0; font = 1
        hidden = false; solid = false; transparent = false; mirrored = false
    }
}
public struct SchematicColumns: RowStorage {
    public private(set) var rows = Column<SchematicNode>()
    public init() {}
    public func row(at slot: Int, document: DocumentID) -> SchematicNode { rows[slot] }
    public mutating func store(_ row: SchematicNode, at slot: Int, document: DocumentID) {
        rows.store(row,at:slot)
    }
}
public struct Schematic: Sendable {
    public let document: DocumentID
    public var nodes: Table<SchematicColumns>
    /// Source propblocks for records copied from a template; the writer patches only changed fields.
    public var copiedImageBlocks: [String:Data] = [:]
    public var copiedRecords: [SchematicNodeID:Data] = [:]
    public var imageAssets: [String: Data] = [:]
    public var imageProblems: [String: String] = [:]
    private var replacedImageNames: Set<String> = []
    public var drawingOrder: [SchematicNodeID] = []
    public init(document: DocumentID = DocumentID()) { self.document = document; nodes = Table(document: document) }
}


extension Schematic {
    /// Authoritative embedded payloads stored in the document.
    public var embeddedImages: [String:Data] {
        var result: [String:Data] = [:]
        for id in drawingOrder {
            guard let node = nodes[id], node.recordKind == 30, ["T","TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""), let name = node.properties["FILENAME"], let bytes = imageAssets[name] else { continue }
            result[name] = bytes
        }
        return result
    }
    /// Explicit replacements are undoable content; other linked bytes remain refreshable caches.
    public var authoredImages: [String:Data] {
        var result = embeddedImages
        for id in drawingOrder {
            guard let node = nodes[id], node.recordKind == 30, let name = node.properties["FILENAME"],
                  replacedImageNames.contains(name), let bytes = imageAssets[name] else { continue }
            result[name] = bytes
        }
        return result
    }
}

extension Schematic {
    /// Import only referenced assets, refusing a shared name with different bytes.
    public mutating func importImages(from fragment: Schematic) throws(CommandError) {
        let live = Set(drawingOrder.compactMap { id in nodes[id]?.recordKind == 30 ? nodes[id]?.properties["FILENAME"] : nil })
        imageAssets = imageAssets.filter { live.contains($0.key) }
        copiedImageBlocks = copiedImageBlocks.filter { live.contains($0.key) }
        imageProblems = imageProblems.filter { live.contains($0.key) }
        for id in fragment.drawingOrder {
            guard let node = fragment.nodes[id], node.recordKind == 30 else { continue }
            let name = node.properties["FILENAME"] ?? ""
            guard !name.isEmpty else { throw .invalidArgument("Image needs a file name") }
            guard let bytes = fragment.imageAssets[name] else {
                guard !["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? "") else { throw .refused(reason: "Image bytes are unavailable: \(name)") }
                continue
            }
            if let key = imageAssets.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }), imageAssets[key] != bytes {
                throw .refused(reason: "Image file name conflicts: \(name)")
            }
            imageAssets[name] = bytes; imageProblems[name] = nil
            copiedImageBlocks[name] = fragment.copiedImageBlocks[name]
        }
        guard imageAssets.values.allSatisfy({ $0.count <= 16 * 1024 * 1024 }), imageAssets.values.reduce(0, { $0 + $1.count }) <= 64 * 1024 * 1024 else {
            throw .refused(reason: "Images exceed the sheet's 64 MiB input budget")
        }
    }
    /// Mixed linked/embedded copies cannot share a filename: linked bytes retain their original encoding.
    public func separatingImageNames(in source: Schematic) throws(CommandError) -> Schematic {
        var fragment = source
        for id in fragment.drawingOrder {
            guard var node = fragment.nodes[id], node.recordKind == 30, let name = node.properties["FILENAME"],
                  let bytes = fragment.imageAssets[name], let existing = imageAssets.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame }), existing.value != bytes else { continue }
            let embedded = Self.isEmbedded(node)
            guard drawingOrder.contains(where: { nodes[$0].map { $0.recordKind == 30 && $0.properties["FILENAME"]?.caseInsensitiveCompare(name) == .orderedSame && Self.isEmbedded($0) != embedded } ?? false }) else { continue }
            let renamed = imageName(name, embedded: embedded, avoiding: Set(fragment.imageAssets.keys))
            node.properties["FILENAME"] = renamed
            try fragment.nodes.update(id, to: node)
            fragment.imageAssets[renamed] = bytes; fragment.copiedImageBlocks[renamed] = nil
        }
        return fragment
    }
    private static func isEmbedded(_ node: SchematicNode) -> Bool { ["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? "") }
    private func imageName(_ name: String, embedded: Bool, avoiding extra: Set<String> = []) -> String {
        let path = name as NSString, stem = path.deletingPathExtension
        let ext = embedded ? "bmp" : path.pathExtension
        let used = Set(imageAssets.keys.map { $0.uppercased() }).union(extra.map { $0.uppercased() })
        var index = 1
        while true {
            let candidate = "\(stem).\(embedded ? "embedded" : "linked")\(index).\(ext)"
            if !used.contains(candidate.uppercased()) { return candidate }; index += 1
        }
    }
    public mutating func retainImageBytes(from old: SchematicNode?, for node: inout SchematicNode) throws(CommandError) {
        guard node.recordKind == 30 else { return }
        guard case let .image(corner) = node.content, corner.x > node.location.x, corner.y > node.location.y else { throw .invalidArgument("Image width and height must be positive") }
        var name = node.properties["FILENAME"] ?? ""
        guard !name.isEmpty else { throw .invalidArgument("Image needs a file name") }
        if Self.isEmbedded(node), let oldName = old?.properties["FILENAME"], oldName != name, let bytes = imageAssets[oldName] {
            if let key = imageAssets.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }), imageAssets[key] != bytes {
                throw .refused(reason: "Image file name conflicts: \(name)")
            }
            imageAssets[name] = bytes; imageProblems[name] = nil
        }
        if !Self.isEmbedded(node), old?.properties["FILENAME"] != name, imageAssets[name] == nil {
            imageProblems[name] = "Linked image needs to be loaded from the document directory"
        }
        if ["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? "") {
            guard let bytes = imageAssets[name] else { throw .refused(reason: "Embedded image bytes are unavailable") }
            if !["T", "TRUE"].contains(old?.properties["EMBEDIMAGE"]?.uppercased() ?? "") {
                let bitmap = try SchematicImageData(bytes).bitmap
                if bitmap != bytes {
                    if drawingOrder.count(where: { nodes[$0]?.recordKind == 30 && nodes[$0]?.properties["FILENAME"]?.caseInsensitiveCompare(name) == .orderedSame }) > (old == nil ? 0 : 1) {
                        name = imageName(name, embedded: true); node.properties["FILENAME"] = name
                    }
                    copiedImageBlocks[name] = nil
                }
                imageAssets[name] = bitmap
            }
        }
    }
}


extension Schematic {
    /// Replace only the source, preserving the record's identity, geometry, options and painter order.
    public mutating func replaceImage(_ id: SchematicNodeID, with image: SheetImage) throws(CommandError) {
        guard var node = nodes[id], node.recordKind == 30 else { throw .invalidArgument("Missing image") }
        node.properties["FILENAME"] = image.filename
        var fragment = Schematic(); fragment.drawingOrder = [fragment.nodes.append(node)]
        fragment.imageAssets[image.filename] = image.bytes(for: node)
        var destination = self
        // The replaced record does not conflict with its own old payload; other records still do.
        destination.drawingOrder.removeAll { $0 == id }
        fragment = try destination.separatingImageNames(in: fragment)
        node = fragment.nodes[fragment.drawingOrder[0]]!
        try destination.importImages(from: fragment)
        try destination.retainImageBytes(from: nil, for: &node)
        try destination.nodes.update(id, to: node)
        destination.replacedImageNames.insert(node.properties["FILENAME"]!)
        destination.drawingOrder = drawingOrder
        self = destination
    }
}
