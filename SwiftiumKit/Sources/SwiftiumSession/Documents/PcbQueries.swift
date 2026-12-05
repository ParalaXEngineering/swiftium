import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel

extension PcbDocument {
    /// The load pipeline (Architecture 6.1 steps 1-7): reads the file and publishes it, with
    /// its problems, as version 1 of a new session, then builds the spatial index of every
    /// published version in the background (`run(derived: LayerRectQuery(...))`). The work
    /// runs off the caller's actor.
    public static func load(url: URL) async throws -> DocumentSession<PcbDocument> {
        try await load(data: Data(contentsOf: url, options: .alwaysMapped), document: DocumentID(), sourceURL: url)
    }

    /// The same from the file's bytes already read, with the document ID its objects carry and the file they came from.
    public static func load(data: Data, document: DocumentID, sourceURL: URL) async throws -> DocumentSession<PcbDocument> {
        let session = DocumentSession(try await PcbDocument(data: data, document: document, sourceURL: sourceURL))
        await session.derive(DerivedKey<SpatialIndex>(), pcbSpatialIndexBuilder())
        return session
    }

    /// Rows per kind, by the names `PcbDumpQuery` takes.
    public var counts: [String: Int] {
        let b = board
        var counts = ["components": b.components.count, "nets": b.nets.count, "layers": b.layers.count,
                      "polygons": b.polygons.count]
        for (kind, table) in b.primitiveTables {
            counts[kind] = (0..<table.slotCount).count(where: table.isLive)
        }
        return counts
    }
}

/// Rows per kind, primitives per layer and a problem summary of a PCB document.
public struct PcbStatsQuery: Query {
    public init() {}

    public func run(on document: PcbDocument) -> PcbStats {
        let b = document.board
        var perLayer: [PcbLayer: Int] = [:]
        for (_, table) in b.primitiveTables {
            let h = table.header
            for s in 0..<table.slotCount where table.isLive(s) { perLayer[h.layer[s], default: 0] += 1 }
        }
        let names = b.layerNames
        let layers = perLayer.sorted { $0.key.rawValue < $1.key.rawValue }.map {
            PcbStats.LayerUse(id: $0.key.hex, name: names[$0.key] ?? "", primitives: $0.value)
        }
        var byKind: [String: Int] = [:]
        for problem in document.problems { byKind[problem.reason.kind, default: 0] += 1 }
        var streams = PcbStats.Streams()
        for stream in document.source.streams {
            if stream.framing == .opaque {
                streams.opaque += 1
                continue
            }
            streams.records += stream.records.count
            if stream.problems.isEmpty { streams.cut += 1 } else { streams.partial.append(stream.path) }
        }
        return PcbStats(
            counts: document.counts, layers: layers, streams: streams,
            problems: .init(
                total: document.problems.count, byKind: byKind, first: document.problems.prefix(10).map(\.description)))
    }
}

public struct PcbStats: Codable, Sendable, Hashable {
    public var counts: [String: Int]
    /// Layers holding at least one primitive, by V7 id.
    public var layers: [LayerUse]
    public var streams: Streams
    public var problems: Problems

    /// How the container's streams were cut. Every stream keeps all its bytes.
    public struct Streams: Codable, Sendable, Hashable {
        /// Cut into records to the end.
        public var cut = 0
        /// Records in the cut and partial streams.
        public var records = 0
        /// Cut up to a problem (a misfit or a damaged chain); the bytes from there on are kept
        /// as they are. Paths, in container order.
        public var partial: [String] = []
        /// Not cut (`opaque` framing: unlisted or not record-structured), kept as bytes.
        public var opaque = 0
    }

    public struct LayerUse: Codable, Sendable, Hashable {
        /// V7 layer id, `0x01000001`.
        public var id: String
        /// From the board's layer list; empty when the layer is not in it.
        public var name: String
        public var primitives: Int
    }

    public struct Problems: Codable, Sendable, Hashable {
        public var total: Int
        /// Count per `RecordProblem.Reason.kind`.
        public var byKind: [String: Int]
        /// The first ten, in load order.
        public var first: [String]
    }
}

/// The rows of one kind, in ID order, as fields: ID, layer, net, component, polygon and the
/// kind's decoded values, with lengths in ticks, mm and mil.
public struct PcbDumpQuery: Query {
    public static let kinds = [
        "tracks", "arcs", "pads", "vias", "fills", "regions", "shapeBasedRegions", "texts", "bodies", "components",
        "nets", "layers", "polygons", "dimensions",
    ]
    public var kind: String
    /// At most this many rows; nil for all.
    public var limit: Int?

    public init(kind: String, limit: Int? = nil) {
        self.kind = kind
        self.limit = limit
    }

    public func run(on document: PcbDocument) throws(CommandError) -> PcbDump {
        var dump = try run(onBoard: document.board)
        dump.problems = document.problems.isEmpty ? nil : document.problems.map(\.description)
        return dump
    }

    /// Shared read-only dump for binary and ASCII boards.
    public func run(onBoard b: Board, text: PCBTextContext = .init()) throws(CommandError) -> PcbDump {
        let names = b.layerNames
        func layer(_ l: PcbLayer) -> DumpValue { .object(["id": .string(l.hex), "name": names[l].map(DumpValue.string) ?? .null]) }
        func ref<K>(_ id: ID<K>?, _ name: (ID<K>) -> String?) -> DumpValue {
            guard let id else { return .null }
            return .object(["id": .string(id.description), "name": name(id).map(DumpValue.string) ?? .null])
        }
        func point(_ x: Int64, _ y: Int64) -> DumpValue { .object(["x": .length(x), "y": .length(y)]) }
        func layout(_ base: SceneText, frame: PcbText.Frame? = nil, strokeFont: UInt16? = nil, alignInk: Bool = true) -> DumpValue {
            let lines = frame.map { base.framedLines(width: Double($0.width), height: Double($0.height), justification: Int($0.justification), margin: Double($0.margin), strokeFont: strokeFont).texts } ?? [alignInk ? base.inkLeftAligned() : base]
            let values: [DumpValue] = lines.map { line in
                let ink = line.inkBox(), mm = 0.00000254
                let bounds: [DumpValue] = [ink.minX, ink.minY, ink.maxX, ink.maxY].map { .number($0 * mm) }
                let fields: DumpObject = ["text": .string(line.text), "xMM": .number(line.anchor.x * mm), "yMM": .number(line.anchor.y * mm), "inkMM": .array(bounds)]
                return .object(fields)
            }
            return .array(values)
        }
        func box(_ points: some Sequence<(Int64, Int64)>) -> DumpValue {
            var (x0, y0, x1, y1) = (Int64.max, Int64.max, Int64.min, Int64.min)
            for (x, y) in points { (x0, y0, x1, y1) = (min(x0, x), min(y0, y), max(x1, x), max(y1, y)) }
            return x0 > x1 ? .null : .object(["min": point(x0, y0), "max": point(x1, y1)])
        }
        /// Bounding box of plain contours, whole ticks rounded down.
        func box(contours: Range<UInt32>) -> DumpValue {
            box(contours.lazy.flatMap { b.contours[$0] }.map { ($0.x.whole, $0.y.whole) })
        }
        func header(_ h: PrimitiveHeader) -> DumpObject {
            [
                "layer": layer(h.layer), "net": ref(h.net) { b.nets[$0]?.name },
                "component": ref(h.component) { b.components[$0]?.designator },
                "polygon": h.polygon?.isBoardOutline == true ? .string("board outline") : ref(h.polygon) { b.polygons[$0]?.name },
            ]
        }
        func dump<S>(_ table: Table<S>, _ fields: (ID<S.Row>, S.Row) -> DumpObject) -> PcbDump {
            let ids = table.ids.prefix(limit ?? .max)
            return PcbDump(
                kind: kind, total: table.count,
                objects: ids.map { .object(["id": .string($0.description)] + fields($0, table[$0]!)) })
        }
        /// Live primitives per referenced slot of one header column, over every primitive table.
        func owned(_ column: KeyPath<HeaderColumns, Column<UInt32>>) -> [UInt32: Int] {
            var n: [UInt32: Int] = [:]
            for (_, table) in b.primitiveTables {
                let c = table.header[keyPath: column]
                for s in 0..<table.slotCount where table.isLive(s) && c[s] != .max { n[c[s], default: 0] += 1 }
            }
            return n
        }

        switch kind {
        case "tracks":
            return dump(b.tracks) { _, t in
                header(t.header) + ["start": point(t.startX, t.startY), "end": point(t.endX, t.endY), "width": .length(t.width)]
            }
        case "arcs":
            return dump(b.arcs) { _, a in
                header(a.header) + [
                    "center": point(a.centerX, a.centerY), "radius": .length(a.radius), "startAngle": .number(a.startAngle),
                    "endAngle": .number(a.endAngle), "width": .length(a.width),
                ]
            }
        case "pads":
            return dump(b.pads) { _, p in
                header(p.header) + [
                    "designator": .string(p.designator), "at": point(p.x, p.y),
                    "top": .object(["shape": .int(Int64(p.top.shape)), "size": point(p.top.sizeX, p.top.sizeY)]),
                    // Altium stores a rounded rectangle as base shape 1 plus a rounded pad stack (binary and ASCII).
                    "effectiveShape": resolvedPadShape(p, stack: p.stack.flatMap { Int($0) < b.padStacks.count ? b.padStacks[Int($0)] : nil }, slot: 0, layer: PcbLayer(0x01000001), top: PcbLayer(0x01000001), bottom: PcbLayer(0x0100FFFF)).map { .int(Int64($0.shape.shape)) } ?? .null,
                    "hole": .length(p.holeSize), "rotation": .number(p.rotation), "plated": .bool(p.plated),
                    "stackMode": .int(Int64(p.stackMode)),
                ]
            }
        case "vias":
            return dump(b.vias) { _, v in
                header(v.header) + [
                    "at": point(v.x, v.y), "diameter": .length(v.diameter), "hole": .length(v.holeSize),
                    "from": layer(v.startLayer), "to": layer(v.endLayer),
                ]
            }
        case "fills":
            return dump(b.fills) { _, f in
                header(f.header) + ["corner1": point(f.x1, f.y1), "corner2": point(f.x2, f.y2), "rotation": .number(f.rotation)]
            }
        case "regions":
            return dump(b.regions) { _, r in
                header(r.header) + [
                    "kind": .int(Int64(r.kind)), "vertices": .int(Int64(b.contours[r.contours.lowerBound].count)),
                    "holes": .int(Int64(r.contours.count - 1)), "bounds": box(contours: r.contours),
                ]
            }
        case "shapeBasedRegions":
            return dump(b.shapeBasedRegions) { _, r in
                let outline = b.shapeOutlines[r.outline]
                return header(r.header) + [
                    "kind": .int(Int64(r.kind)), "vertices": .int(Int64(outline.count)),
                    "arcs": .int(Int64(outline.count(where: \.isArc))), "holes": .int(Int64(r.holes.count)),
                    "bounds": box(outline.lazy.map { ($0.x, $0.y) }),
                ]
            }
        case "texts":
            return dump(b.texts) { _, t in
                var base = SceneText(anchor: .init(x: Double(t.x), y: Double(t.y)), height: Double(t.height), strokeWidth: Double(t.strokeWidth), rotation: t.rotation, mirrored: t.mirrored, kind: t.kind, font: t.font, text: t.text, bold: t.bold, italic: t.italic, cellHeight: t.kind == 1)
                base.text = text.resolveSpecialStrings ? text.resolver.resolveLines(t, in: b, boardName: text.boardName).text : t.text
                let faces = b.embeddedFonts.filter { $0.matches(t.font) && $0.bold == t.bold && $0.italic == t.italic }
                if faces.count == 1 { base.embeddedFont = faces[0] }
                if t.kind == 1, t.inverted?.fixed == false { base.kerning = false }
                if t.kind == 0 { base.strokeFont = t.strokeFont ?? 0 }
                return header(t.header) + [
                    "at": point(t.x, t.y), "height": .length(t.height), "strokeWidth": .length(t.strokeWidth),
                    "rotation": .number(t.rotation), "mirrored": .bool(t.mirrored), "kind": .int(Int64(t.kind)),
                    "font": .string(t.font), "strokeFont": t.strokeFont.map { .int(Int64($0)) } ?? .null, "text": .string(t.text),
                    "layoutText": .string(base.text),
                    "isDesignator": .bool(t.isDesignator), "isComment": .bool(t.isComment),
                    "frame": t.frame.map { .object(["width": .length($0.width), "height": .length($0.height), "margin": .length($0.margin), "justification": .int(Int64($0.justification))]) } ?? .null,
                    "positionedLines": layout(base, frame: t.frame, strokeFont: t.strokeFont),
                ]
            }
        case "dimensions":
            return PcbDump(kind: kind, total: b.dimensions.count, objects: b.dimensions.prefix(limit ?? .max).map { d in
                let base = SceneText(anchor: .init(x: d.textPosition.x, y: d.textPosition.y), height: d.textHeight, strokeWidth: d.textWidth, rotation: d.textAngle, mirrored: d.mirrored, kind: 1, font: "Arial", text: d.text)
                return .object(["id": .string("dimension:\(d.slot)"), "layer": layer(d.layer),
                    "at": point(Int64(d.textPosition.x), Int64(d.textPosition.y)), "height": .length(Int64(d.textHeight)), "strokeWidth": .length(Int64(d.textWidth)),
                    "rotation": .number(d.textAngle), "mirrored": .bool(d.mirrored), "kind": .int(0), "text": .string(d.text),
                    "textGapMM": .number(d.textGap * 0.00000254), "lineWidthMM": .number((d.lines.map(\.width).max() ?? 0) * 0.00000254),
                    "positionedLines": layout(base, alignInk: false)])
            })
        case "bodies":
            return dump(b.bodies) { _, body in
                header(body.header) + [
                    "standoffHeight": .length(body.standoffHeight), "overallHeight": .length(body.overallHeight),
                    "vertices": .int(Int64(b.contours[body.contours.lowerBound].count)), "bounds": box(contours: body.contours),
                ]
            }
        case "components":
            let children = owned(\.component)
            return dump(b.components) { id, c in
                [
                    "layer": layer(c.layer), "designator": .string(c.designator), "pattern": .string(c.pattern),
                    "at": point(c.x, c.y), "rotation": .number(c.rotation), "uniqueID": .string(c.uniqueID),
                    "sourceDesignator": .string(c.sourceDesignator), "primitives": .int(Int64(children[id.slot] ?? 0)),
                    "nameVisible": .bool(c.nameVisible), "commentVisible": .bool(c.commentVisible),
                ]
            }
        case "nets":
            let members = owned(\.net)
            return dump(b.nets) { id, n in ["name": .string(n.name), "primitives": .int(Int64(members[id.slot] ?? 0))] }
        case "layers":
            return dump(b.layers) { _, l in
                [
                    "layer": layer(l.layer), "stackPosition": l.stackPosition.map { .int(Int64($0)) } ?? .null,
                    "mechanicalEnabled": .bool(l.mechanicalEnabled),
                ]
            }
        case "polygons":
            let pieces = owned(\.polygon)
            return dump(b.polygons) { id, p in
                let outline = b.shapeOutlines[p.outline]
                return [
                    "layer": layer(p.layer), "net": ref(p.net) { b.nets[$0]?.name }, "name": .string(p.name),
                    "splitPlane": .bool(p.isSplitPlane), "hatchStyle": .string(p.hatchStyle),
                    "trackWidth": .length(p.trackWidth), "shelved": .bool(p.shelved), "vertices": .int(Int64(outline.count)),
                    "bounds": box(outline.lazy.map { ($0.x, $0.y) }), "primitives": .int(Int64(pieces[id.slot] ?? 0)),
                ]
            }
        default:
            throw .invalidArgument("unknown kind \(kind); one of \(Self.kinds.joined(separator: ", "))")
        }
    }
}

public struct PcbDump: Codable, Sendable, Hashable {
    public var kind: String
    /// Live rows of the kind; `objects` may hold fewer.
    public var total: Int
    public var objects: [DumpValue]
    /// Import problems of the file (for example approximated body arcs); nil when there are none.
    public var problems: [String]?
}

public struct DumpField: Sendable, Hashable {
    public var name: String
    public var value: DumpValue
}

/// Named values in order (the text form keeps it); JSON: an object with these keys.
public struct DumpObject: Codable, Sendable, Hashable, ExpressibleByDictionaryLiteral {
    public var fields: [DumpField]

    public init(dictionaryLiteral elements: (String, DumpValue)...) {
        fields = elements.map { DumpField(name: $0.0, value: $0.1) }
    }

    public static func + (a: Self, b: Self) -> Self {
        var a = a
        a.fields += b.fields
        return a
    }

    struct Name: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { nil }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Name.self)
        for field in fields { try c.encode(field.value, forKey: DumpObject.Name(field.name)) }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Name.self)
        fields = try c.allKeys.map { DumpField(name: $0.stringValue, value: try c.decode(DumpValue.self, forKey: $0)) }
    }
}

/// A dumped value. JSON: a length is `{"ticks": n, "mm": n, "mil": n}`.
public indirect enum DumpValue: Codable, Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case number(Double)
    case string(String)
    /// A length or coordinate in ticks (1 tick = 1/10,000 mil = 2.54 nm).
    case length(Int64)
    case object(DumpObject)
    case array([DumpValue])

    /// One line: `name=value` pairs, objects in braces, lengths as `<mm>mm/<mil>mil`, exact.
    public var text: String {
        switch self {
        case .null: "-"
        case .bool(let value): "\(value)"
        case .int(let value): "\(value)"
        case .number(let value): "\(value)"
        case .string(let value): value
        case .length(let ticks): "\(decimal(ticks * 254, places: 8))mm/\(decimal(ticks, places: 4))mil"
        case .object(let object): "{" + object.fields.map { "\($0.name)=\($0.value.text)" }.joined(separator: " ") + "}"
        case .array(let values): "[" + values.map(\.text).joined(separator: ", ") + "]"
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .object(let object): try object.encode(to: encoder)
        case .array(let values): try values.encode(to: encoder)
        case .length(let ticks):
            // Correctly rounded quotients of exact integers: the shortest decimal is exact.
            var c = encoder.container(keyedBy: DumpObject.Name.self)
            try c.encode(ticks, forKey: DumpObject.Name("ticks"))
            try c.encode(Double(ticks * 254) / 1e8, forKey: DumpObject.Name("mm"))
            try c.encode(Double(ticks) / 1e4, forKey: DumpObject.Name("mil"))
        case .null:
            var c = encoder.singleValueContainer()
            try c.encodeNil()
        case .bool(let value): try value.encode(to: encoder)
        case .int(let value): try value.encode(to: encoder)
        case .number(let value): try value.encode(to: encoder)
        case .string(let value): try value.encode(to: encoder)
        }
    }

    public init(from decoder: any Decoder) throws {
        if let values = try? [DumpValue](from: decoder) { self = .array(values); return }
        if let c = try? decoder.container(keyedBy: DumpObject.Name.self) {
            if Set(c.allKeys.map(\.stringValue)) == ["ticks", "mm", "mil"] {
                self = .length(try c.decode(Int64.self, forKey: DumpObject.Name("ticks")))
            } else {
                self = .object(try DumpObject(from: decoder))
            }
            return
        }
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let value = try? c.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? c.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? c.decode(Double.self) {
            self = .number(value)
        } else {
            self = .string(try c.decode(String.self))
        }
    }
}

/// `value / 10^places` in decimal, without trailing zeros.
private func decimal(_ value: Int64, places: Int) -> String {
    let scale = (0..<places).reduce(Int64(1)) { r, _ in r * 10 }
    let magnitude = value.magnitude
    var fraction = String(magnitude % UInt64(scale))
    fraction = String(repeating: "0", count: places - fraction.count) + fraction
    while fraction.last == "0" { fraction.removeLast() }
    return (value < 0 ? "-" : "") + "\(magnitude / UInt64(scale))" + (fraction.isEmpty ? "" : "." + fraction)
}

extension PcbLayer {
    /// `0x01000001`.
    var hex: String {
        let digits = String(rawValue, radix: 16, uppercase: true)
        return "0x" + String(repeating: "0", count: max(0, 8 - digits.count)) + digits
    }
}

extension Board {
    /// Layer list names by id; the first row wins.
    var layerNames: [PcbLayer: String] {
        var names: [PcbLayer: String] = [:]
        for id in layers.ids {
            let row = layers[id]!
            if names[row.layer] == nil { names[row.layer] = row.name }
        }
        return names
    }
}

extension ObjectInfo {
    /// A picked or selected PCB object of `board`'s document: a primitive, a component or a polygon pour; nil otherwise.
    /// Measurements are written for `locale` (the app: the user's; the CLI: `en_US_POSIX`).
    public static func pcb(_ object: ObjectRef, in board: Board, locale: Locale = .current, layerName: (PcbLayer) -> String) -> ObjectInfo? {
        pcb(object, in: board, picker: nil, locale: locale, layerName: layerName)
    }

    /// As above on `picker`'s board, with the board-wide facts the picker made once for its version (layer menus, pour piece
    /// counts): the selection bar and the CLI ask once per selected object, so nothing here scans the board.
    public static func pcb(_ object: ObjectRef, in picker: PCBPicker, locale: Locale = .current, layerName: (PcbLayer) -> String) -> ObjectInfo? {
        pcb(object, in: picker.board, picker: picker, locale: locale, layerName: layerName)
    }

    private static func pcb(_ object: ObjectRef, in board: Board, picker: PCBPicker?, locale: Locale, layerName: (PcbLayer) -> String) -> ObjectInfo? {
        guard object.document == board.document else { return nil }
        switch object {
        case let .primitive(_, ref): return pcb(ref, in: board, locale: locale, layerChoices: picker?.layerChoices, layerName: layerName)
        case let .component(id): return board.components[id] == nil ? nil : pcbComponent(id.slot, in: board, locale: locale, layerName: layerName)
        case let .polygon(id):
            return board.polygons[id] == nil ? nil : pcbPolygon(id.slot, in: board, pieces: picker.map { $0.polygonPieces[id.slot] ?? 0 }, layerName: layerName)
        case let .dimension(id): return pcbDimension(id.slot, in: board, locale: locale, layerName: layerName)
        case .schematic: return nil
        }
    }

    /// A dimension by its record: "Linear Dimension", subtitle "<layer> · <value as drawn> · horizontal|vertical|<angle>°";
    /// nil for no record at `slot` (or a removed one).
    public static func pcbDimension(_ slot: UInt32, in board: Board, locale: Locale = .current, layerName: (PcbLayer) -> String) -> ObjectInfo? {
        guard board.isDimensionLive(slot) else { return nil }
        let record = board.dimensionRecords[Int(slot)], v = record.values
        let text = board.dimension(slot: slot)?.text
        let layer = v.layer.map(layerName) ?? "Unknown layer"
        // The dimension's direction: its saved ANGLE, else its first two reference points.
        var degrees = v.angle
        if degrees == nil, v.references.count > 1, let a = v.references[0], let b = v.references[1], a != b {
            degrees = atan2(Double(b.y) - Double(a.y), Double(b.x) - Double(a.x)) * 180 / .pi
        }
        let direction = degrees.map { d -> String in
            let line = (d.truncatingRemainder(dividingBy: 180) + 180).truncatingRemainder(dividingBy: 180)
            return line == 0 ? "horizontal" : line == 90 ? "vertical" : PropertyFormat.angle(line, locale: locale)
        }
        var info = ObjectInfo(kind: "Dimension", title: record.kindName, subtitle: [layer, text, direction].compactMap { $0 }.joined(separator: " · "))
        info.properties = [Field("Layer", layer), Field("Measured", text ?? ""), Field("Units", v.unit ?? ""),
                           Field("Locked", v.locked.map { $0 ? "Yes" : "No" } ?? "")].filter { !$0.value.isEmpty }
        return info
    }

    /// Copper with a net, a pad, or free copper shows the net, layer and size; anything else owned by a component shows the component.
    /// `layerChoices`: the board's layer menus when already known (`PCBPicker.layerChoices`), else read from `board`.
    public static func pcb(_ ref: PrimitiveRef, in board: Board, locale: Locale = .current, layerChoices: (plain: [PcbLayer], pad: [PcbLayer])? = nil,
                           layerName: (PcbLayer) -> String) -> ObjectInfo? {
        let table = board.primitiveTables[Int(ref.kind.rawValue)].table, s = Int(ref.slot)
        guard table.isLive(s) else { return nil }
        let header = table.header, net = header.net[s], component = header.component[s], none = UInt32.max
        let designator = component == none ? nil : board.components.columns.designator[Int(component)]
        let kind = ["Track", "Arc", "Pad", "Via", "Fill", "Region", "Region", "Text", "Body"][Int(ref.kind.rawValue)]
        let primitive: LibraryPrimitive?
        var stack: PadStack?
        switch ref.kind {
        case .tracks: primitive = .track(board.tracks.columns.row(at: s, document: board.document))
        case .arcs: primitive = .arc(board.arcs.columns.row(at: s, document: board.document))
        case .pads:
            let pad = board.pads.columns.row(at: s, document: board.document)
            primitive = .pad(pad)
            if let index = pad.stack.map(Int.init), board.padStacks.indices.contains(index) { stack = board.padStacks[index] }
        case .vias: primitive = .via(board.vias.columns.row(at: s, document: board.document))
        case .fills: primitive = .fill(board.fills.columns.row(at: s, document: board.document))
        case .texts: primitive = .text(board.texts.columns.row(at: s, document: board.document))
        default: primitive = nil
        }
        if let primitive {
            let choices = layerChoices ?? (board.layerChoices(pad: false), board.layerChoices(pad: true))
            var context = LibraryPropertyContext(unit: .mm, locale: locale, layers: choices.plain)
            let names = Dictionary(uniqueKeysWithValues: choices.plain.map { ($0, layerName($0)) })
            context.layerName = { names[$0] ?? "Unknown layer" }; context.masks = board
            context.padLayers = choices.pad; context.copper = board.copperLayers
            var info = LibraryProperties.info(.init(primitive, stack: stack), context)
            info.properties.insert(Field("Net", net == none ? "No net" : board.nets.columns.name[Int(net)], group: "General"), at: 0)
            if let designator { info.properties.append(Field("Component", designator, group: "General")) }
            return info
        }
        if component != none { return pcbComponent(component, in: board, locale: locale, layerName: layerName) }
        var info = ObjectInfo(kind: kind, title: layerName(header.layer[s]), properties: [Field("Layer", layerName(header.layer[s]), group: "General")])
        // Free regions and bodies: net, flags, vertex count and, for straight outlines, bounds and area, read-only like the rest.
        // One pass over the pool slice, no copies. ponytail: runs on the main actor via the selection bar; a 100k-vertex region costs one
        // linear pass per selection change, cache per ref if that shows up in profiles.
        var holes = 0, curved = false, count = 0
        var x0 = Double.infinity, x1 = -Double.infinity, y0 = Double.infinity, y1 = -Double.infinity, twice = 0.0
        var previous: (Double, Double)?
        func add(_ p: (Double, Double)) {
            x0 = min(x0, p.0); x1 = max(x1, p.0); y0 = min(y0, p.1); y1 = max(y1, p.1)
            if let q = previous { twice += q.0 * p.1 - p.0 * q.1 }
            previous = p; count += 1
        }
        switch ref.kind {
        case .regions:
            let range = board.regions.columns.contours[s]
            holes = range.count - 1
            let points = board.contours[range.lowerBound]
            previous = points.last.map { ($0.x.doubleValue, $0.y.doubleValue) }
            for point in points { add((point.x.doubleValue, point.y.doubleValue)) }
        case .shapeBasedRegions:
            let row = board.shapeBasedRegions.columns.row(at: s, document: board.document)
            holes = row.holes.count
            var points = board.shapeOutlines[row.outline]
            // A shape-based outline stores N + 1 vertices, the last repeating the first.
            if points.count > 1, points.first?.x == points.last?.x, points.first?.y == points.last?.y { points = points.dropLast() }
            previous = points.last.map { (Double($0.x), Double($0.y)) }
            for point in points { add((Double(point.x), Double(point.y))); curved = curved || point.isArc }
        case .bodies:
            let points = board.contours[board.bodies.columns.contours[s].lowerBound]
            previous = points.last.map { ($0.x.doubleValue, $0.y.doubleValue) }
            for point in points { add((point.x.doubleValue, point.y.doubleValue)) }
            let c = board.bodies.columns
            info.properties += [Field("Standoff height", PropertyFormat.length(c.standoffHeight[s], .mm, locale: locale), group: "Size"),
                                Field("Overall height", PropertyFormat.length(c.overallHeight[s], .mm, locale: locale), group: "Size")]
        default: return info
        }
        func mm(_ ticks: Double) -> String { PropertyFormat.length(measured: ticks.rounded(), .mm, locale: locale) }
        let flags = PrimitiveHeader(layer: header.layer[s], flags: header.flags[s])
        info.properties.insert(Field("Net", net == none ? "No net" : board.nets.columns.name[Int(net)], group: "General"), at: 0)
        info.properties += [Field("Locked", flags.locked ? "Yes" : "No", group: "General"), Field("Keepout", flags.keepout ? "Yes" : "No", group: "General"),
                            Field("Vertices", "\(count)", group: "Size")]
        if holes > 0 { info.properties.append(Field("Holes", "\(holes)", group: "Size")) }
        // A curved outline's vertex bounds and area would omit its arcs, so they are not shown.
        if count > 0, !curved {
            info.properties += [Field("Width", mm(x1 - x0), group: "Size"), Field("Height", mm(y1 - y0), group: "Size"),
                                Field("Bounds", "\(mm(x0)) · \(mm(y0)) to \(mm(x1)) · \(mm(y1))", group: "Location")]
            if count > 2 {
                let area = abs(twice) / 2 * 2.54e-6 * 2.54e-6
                info.properties.append(Field("Outline area", area.formatted(.number.locale(locale).precision(.fractionLength(0...4)).grouping(.never)) + " mm²", group: "Size"))
            }
        }
        return info
    }

    /// A polygon pour as one object: its net, layer, name and how many primitives (pieces) it was poured as.
    /// `pieces`: the count when already known (`PCBPicker.polygonPieces`), else counted on `board`.
    public static func pcbPolygon(_ polygon: UInt32, in board: Board, pieces: Int? = nil, layerName: (PcbLayer) -> String) -> ObjectInfo {
        let c = board.polygons.columns, i = Int(polygon), net = c.net[i]
        let pieces = pieces ?? board.primitiveTables.reduce(0) { n, t in
            let owner = t.table.header.polygon
            return n + (0..<t.table.slotCount).count { t.table.isLive($0) && owner[$0] == polygon }
        }
        let name = net == .max || Int(net) >= board.nets.columns.name.count ? "No net" : board.nets.columns.name[Int(net)]
        var info = ObjectInfo(kind: "Polygon", title: name, subtitle: c.name[i].isEmpty ? nil : c.name[i])
        info.properties = [Field("Net", name), Field("Layer", layerName(c.layer[i])), Field("Pieces", "\(pieces)"),
                           Field("Type", c.isSplitPlane[i] ? "Split plane" : "Polygon pour"), Field("Hatch", c.hatchStyle[i])].filter { !$0.value.isEmpty }
        return info
    }

    /// A placed component: designator, comment, footprint, side, placement and unique IDs.
    public static func pcbComponent(_ component: UInt32, in board: Board, locale: Locale = .current, layerName: (PcbLayer) -> String) -> ObjectInfo {
        let c = board.components.columns, i = Int(component), texts = board.texts
        func mm(_ t: Int64) -> String { PropertyFormat.length(t, .mm, locale: locale) }
        let comment = (0..<texts.slotCount).first { texts.isLive($0) && texts.columns.isComment[$0] && texts.columns.header.component[$0] == component }
            .map { texts.columns.text[$0] }
        // Boards often rename copper layers (OpenRex: L1 to L10), so a component reads as its side first.
        func side(_ layer: PcbLayer) -> String {
            let side = [0x0100_0001: "Top Layer", 0x0100_FFFF: "Bottom Layer"][layer.rawValue], name = layerName(layer)
            guard let side else { return name }
            return name == side ? side : "\(side) (\(name))"
        }
        let parameters = board.componentParameters[component] ?? [:]
        func yes(_ flag: Bool) -> String { flag ? "Yes" : "No" }
        var info = ObjectInfo(kind: "Component", title: c.designator[i], subtitle: comment)
        info.parameters = parameters.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { Field($0, parameters[$0]!) }
        info.links = ObjectInfo.links(in: info.parameters)
        info.notes = [c.pattern[i]].filter { !$0.isEmpty }
        info.properties = [Field("Footprint", c.pattern[i]), Field("Layer", side(c.layer[i])), Field("Location", "\(mm(c.x[i])) · \(mm(c.y[i]))"),
                           Field("Rotation", "\(c.rotation[i])°"), Field("Unique ID", c.uniqueID[i]), Field("Source unique ID", c.sourceUniqueID[i]),
                           Field("Source designator", c.sourceDesignator[i] == c.designator[i] ? "" : c.sourceDesignator[i]),
                           Field("Description", c.sourceDescription[i]), Field("Designator shown", yes(c.nameVisible[i])),
                           Field("Comment shown", yes(c.commentVisible[i])), Field("Type", c.kind[i].name),
                           Field("In BOM", yes(c.kind[i].includedInBOM)), Field("Net tie", yes(c.kind[i].netTie))]
            .filter { !$0.value.isEmpty }
        return info
    }
}

extension ObjectInfo {
    /// A layer-stack row: decoded fields as properties, undecoded Board6 keys as the record.
    public static func stackLayer(_ layer: PcbLayerStack.Layer, position: Int) -> ObjectInfo {
        func number(_ v: Double, _ digits: Int) -> String { v.formatted(.number.precision(.fractionLength(0...digits)).grouping(.never)) }
        var info = ObjectInfo(kind: "Layer", title: layer.name.isEmpty ? "Unnamed" : layer.name, subtitle: layer.kind.rawValue)
        info.notes = ["Position \(position) from the top"]
        let placement = layer.componentPlacement.map { [0: "None", 1: "Body up", 2: "Body down"][$0] ?? String($0) }
        info.properties = [
            Field("Type", layer.kind.rawValue), Field("Material", layer.material ?? ""),
            Field("Thickness", layer.thicknessTicks.map { "\(number(Double($0) * 2.54e-6, 4)) mm (\(number(Double($0) / 1e4, 4)) mil)" } ?? ""),
            Field("Dielectric constant", layer.dielectricConstant.map { number($0, 3) } ?? ""),
            Field("Copper weight", layer.approximateCopperOunces.map { "≈\(number($0, 2)) oz (derived)" } ?? ""),
            Field("Component placement", placement ?? ""), Field("Copper orientation", layer.copperOrientation.map(String.init) ?? ""),
            Field("Layer ID", layer.layerID.map { String(format: "0x%08X", $0) } ?? ""),
        ].filter { !$0.value.isEmpty }
        info.parameters = layer.raw.map { Field($0.key, $0.value) }
        return info
    }
}

extension ObjectInfo {
    /// A design rule: common keys and decoded constraints as properties, undecoded Rules6 keys as the record.
    public static func rule(_ rule: PcbRules.Rule) -> ObjectInfo {
        var info = ObjectInfo(kind: "Rule", title: rule.name.isEmpty ? "Unnamed" : rule.name, subtitle: "\(rule.category.rawValue) · \(rule.kind)")
        info.notes = rule.comment.isEmpty ? [] : [rule.comment]
        info.properties = [
            Field("Kind", rule.kind), Field("Enabled", rule.enabled ? "Yes" : "No"), Field("Priority", rule.priority.map(String.init) ?? "—"),
            Field("Scope 1", rule.scope1), Field("Scope 2", rule.scope2),
        ] + rule.constraints.map { Field($0.key, $0.value) }
        info.parameters = rule.raw.map { Field($0.key, $0.value) }
        return info
    }
}
