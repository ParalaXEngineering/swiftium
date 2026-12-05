import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

/// Properties of an existing track, arc, via, fill, pad or text of a binary PcbDoc (pcb-properties plans P1, P3): the footprint
/// schema of `LibraryProperties` plus the board's net, with what the preserving writer saves editable and every other field
/// read-only with the reason; of a component (`component`) and of a region, its outline editable (`region`, P4). `PcbPrimitiveEdit`
/// writes them.
public enum PcbProperties {
    /// A pad's size keys, per stack part.
    static let padSizes = Set(["Size X", "Size Y"] + ["Top", "Middle", "Bottom"].flatMap { ["\($0) size X", "\($0) size Y"] })
    /// Tenting and fabrication test points (header flags), the solder mask mode and its manual values (the via's per-side form as
    /// stored: @241 is not toggled) and from-hole-edge (`RecordEncoder.mask`; pcb-editing `#mask-tenting`). A
    /// component's via, otherwise its footprint's, may change these (and its lock).
    static let maskKeys: Set<String> = ["Tented top", "Tented bottom", "Fabrication test point top", "Fabrication test point bottom", "Solder mask",
                                        "Solder expansion", "Top expansion", "Bottom expansion", "Solder from hole edge"]
    /// The fields the writer saves per kind (plan field table); any other is listed read-only.
    static let writable: [PrimitiveKind: Set<String>] = [
        .tracks: ["Net", "Layer", "Start X", "Start Y", "End X", "End Y", "Width", "Keepout", "Locked"],
        .arcs: ["Net", "Layer", "Center X", "Center Y", "Radius", "Start angle", "End angle", "Width", "Keepout", "Locked"],
        .vias: maskKeys.union(["Net", "X", "Y", "Diameter", "Hole size", "Start layer", "End layer", "Locked"]),
        .fills: ["Net", "Layer", "Center X", "Center Y", "Width", "Height", "Rotation", "Keepout", "Locked"],
        // The existing stack's shapes, sizes, corner radius and offsets; Simple <-> Top-Middle-Bottom of a pad without a stack, and the
        // hole shape and slot of a pad with one (`#pad-hole-stack`); the designator at any length (record resized).
        .pads: padSizes.union(maskKeys).union(["Net", "X", "Y", "Rotation", "Shape", "Top shape", "Middle shape", "Bottom shape", "Corner radius", "Hole size", "Plated",
                                               "Offset X", "Offset Y", "Locked", "Designator", "Paste mask", "Paste expansion",
                                               "Stack mode", "Hole shape", "Slot length", "Slot rotation"]),
        // Text of any length up to 255 Windows-1252 bytes (the writer resizes the record and its wide copy); the other record
        // fields `PcbPreservingWriter` re-encodes in place; the text box of a record that has one (`textBox`).
        .texts: ["Text", "Layer", "Height", "Stroke width", "Mirrored", "X", "Y", "Rotation", "Locked", "Text box", "Box width", "Box height", "Justification", "Border margin"],
    ]

    /// The board's layer menus, copper stack and layer names (its layer list, else the standard name), lengths in `unit`.
    public static func context(_ board: Board, unit: LengthUnit, locale: Locale = .current) -> LibraryPropertyContext {
        context(board, Lookup.Facts(board), unit: unit, locale: locale)
    }
    static func context(_ board: Board, _ f: Lookup.Facts, unit: LengthUnit, locale: Locale) -> LibraryPropertyContext {
        var c = LibraryProperties.context(unit, locale: locale)
        let names = f.names
        c.copper = f.copper; c.masks = board; c.layers = f.layers; c.padLayers = f.padLayers
        c.layerName = { names[$0].flatMap { $0.isEmpty ? nil : $0 } ?? Board.standardLayerName($0) }
        return c
    }

    /// The layers a track, arc or fill may move to: signal layers of the stack, enabled mechanical layers and the fixed
    /// non-copper layers (overlays, paste, solder, Drill Guide, Keep-Out, Drill Drawing); never Multi-Layer or a plane.
    static func layers(_ board: Board) -> [PcbLayer] {
        let mechanical = (0..<board.layers.slotCount).filter { board.layers.isLive($0) && board.layers.columns.mechanicalEnabled[$0] }.map { board.layers.columns.layer[$0] }
        let fixed = (6...14).map { PcbLayer(0x0103_0000 + UInt32($0)) }
        return Array(Set(board.copperLayers.filter { $0.rawValue >> 16 == 0x0100 } + mechanical.filter { $0.rawValue >> 16 == 0x0102 } + fixed)).sorted { $0.rawValue < $1.rawValue }
    }

    /// The board's field context and net choices, built once per listing or command and shared by every object of a selection
    /// (a board scan per object is the pitfall).
    struct Lookup {
        let c: LibraryPropertyContext
        /// Choice labels are net names; a repeated name, or one spelled "No net", gets its slot (again, until no other label or
        /// name has it) so every label names one net.
        let labels: [String], byLabel: [String: NetID], label: [NetID: String], uses: [String: Int]
        /// The Net menu, "No net" first: one array every object's field shares.
        let choices: [String]
        /// Each component slot's first owned comment text (one column pass).
        let comments: [UInt32: String]
        /// The board-wide part (scans of every primitive, text and net), the same in every unit and locale: an editing state
        /// makes it once per version (`EditingState.memo`).
        struct Facts: Sendable {
            let layers, padLayers, copper: [PcbLayer], names: [PcbLayer: String]
            let labels: [String], byLabel: [String: NetID], label: [NetID: String], uses: [String: Int], choices: [String], comments: [UInt32: String]
            init(_ board: Board) {
                layers = PcbProperties.layers(board); padLayers = board.layerChoices(pad: true); copper = board.copperLayers; names = board.layerNames
                let t = board.texts.columns
                var comments: [UInt32: String] = [:]
                for s in 0..<board.texts.slotCount where board.texts.isLive(s) && t.isComment[s] && t.header.component[s] != .max && comments[t.header.component[s]] == nil {
                    comments[t.header.component[s]] = t.text[s]
                }
                self.comments = comments
                let nets = board.nets.ids.compactMap { id in board.nets[id].map { (name: $0.name, id: id) } }
                let uses = nets.reduce(into: [String: Int]()) { $0[$1.name, default: 0] += 1 }
                var taken = Set(nets.map(\.name).filter { uses[$0] == 1 } + ["No net"])
                let labels = nets.map { net in
                    guard uses[net.name]! > 1 || net.name == "No net" else { return net.name }
                    var label = "\(net.name) (net \(net.id.slot))"
                    while taken.contains(label) { label += " (net \(net.id.slot))" }
                    taken.insert(label)
                    return label
                }
                self.uses = uses; self.labels = labels; choices = ["No net"] + labels
                byLabel = Dictionary(zip(labels, nets.map(\.id)), uniquingKeysWith: { first, _ in first })
                label = Dictionary(zip(nets.map(\.id), labels), uniquingKeysWith: { first, _ in first })
            }
        }
        init(_ board: Board, unit: LengthUnit, locale: Locale, facts: Facts? = nil) {
            let f = facts ?? Facts(board)
            c = PcbProperties.context(board, f, unit: unit, locale: locale)
            labels = f.labels; byLabel = f.byLabel; label = f.label; uses = f.uses; choices = f.choices; comments = f.comments
        }
    }

    /// The fields of `ref` in panel order, derived values (length, area) read-only; nil when it is no live track, arc, via, fill,
    /// pad or text.
    public static func fields(_ ref: PrimitiveRef, in document: PcbDocument, unit: LengthUnit, locale: Locale = .current) -> [LibraryProperty]? {
        fields(ref, in: document, Lookup(document.board, unit: unit, locale: locale))
    }
    /// As above, for a primitive, a component or a polygon (`polygon`) of this board; nil for anything else.
    public static func fields(_ object: ObjectRef, in document: PcbDocument, unit: LengthUnit, locale: Locale = .current) -> [LibraryProperty]? {
        fields(object, in: document, Lookup(document.board, unit: unit, locale: locale))
    }
    static func fields(_ object: ObjectRef, in document: PcbDocument, _ l: Lookup) -> [LibraryProperty]? {
        switch object {
        case let .primitive(id, ref) where id == document.board.document: fields(ref, in: document, l)
        case let .component(id) where id.document == document.board.document: component(id, document, l)?.map(\.property)
        case let .dimension(id) where id.document == document.board.document: dimension(id.slot, in: document.board, l.c)
        case let .polygon(id) where id.document == document.board.document: polygon(id, document.board, l)
        default: nil
        }
    }

    /// The dimension fields the writer saves (pcb-editing `#dimensions`), each to its record key; Layer and From X/Y write every
    /// layer key and move every coordinate key (`dimensionKeys`).
    static let dimensionWritable: [String: String] = [
        "Units": "TEXTDIMENSIONUNIT", "Precision": "TEXTPRECISION", "Prefix": "TEXTPREFIX", "Suffix": "TEXTSUFFIX", "Arrow position": "ARROWPOSITION",
        "Text height": "TEXTHEIGHT", "Text width": "TEXTWIDTH", "Text gap": "TEXTGAP", "Line width": "LINEWIDTH", "Arrow size": "ARROWSIZE",
        "Arrow length": "ARROWLENGTH", "Arrow line width": "ARROWLINEWIDTH", "Extension offset": "EXTENSIONOFFSET",
        "Extension line width": "EXTENSIONLINEWIDTH", "Extension pick gap": "EXTENSIONPICKGAP", "Layer": "", "From X": "", "From Y": "",
    ]
    /// Why the other dimension fields are read-only.
    static let dimensionReadOnly: [String: String] = [
        "Kind": "A dimension keeps its kind",
        "To X": dimensionSpan, "To Y": dimensionSpan, "Rotation": dimensionSpan, "Text position": dimensionSpan,
        "Format": dimensionLikely, "Font": dimensionLikely, "Locked": dimensionLikely,
    ]
    static let dimensionSpan = "Changing the span or angle moves extension and text keys Swiftium does not compute yet"
    static let dimensionLikely = "Likely keys or TrueType dimension text Swiftium does not draw: not saved yet"

    /// The record keys (upper-cased, as stored) a dimension field writes: Layer every layer key; From X (Y) every X (Y) coordinate
    /// key, moved by one delta (reference points, `X<i>`, text positions, the bounding corners); otherwise its one key.
    static func dimensionKeys(_ field: String, _ record: PCBDimensionRecord) -> [String] {
        let keys = record.properties.map { $0.key.uppercased() }
        switch field {
        case "Layer": return keys.filter { ["LAYER", "LAYER_V7", "DIMENSIONLAYER", "DIMENSIONLAYER_V7"].contains($0) }
        case "From X": return keys.filter { $0.wholeMatch(of: /REFERENCE[0-9]+POINTX|X[0-9]+|TEXT[0-9]*X|LX|HX/) != nil }
        case "From Y": return keys.filter { $0.wholeMatch(of: /REFERENCE[0-9]+POINTY|Y[0-9]+|TEXT[0-9]*Y|LY|HY/) != nil }
        default: return dimensionWritable[field].map { keys.contains($0) ? [$0] : [] } ?? []
        }
    }

    /// A dimension's fields from its record (pcb-properties P6, mockup groups), those in `dimensionWritable` editable when the
    /// record is drawn (a decoded kind), unlocked and stores their key; for a kind Swiftium does not decode, only Kind and Layer,
    /// read-only with the reason. Measured is the value as drawn (derived). Nil for no record at `slot`.
    static func dimension(_ slot: UInt32, in board: Board, _ c: LibraryPropertyContext) -> [LibraryProperty]? {
        guard board.isDimensionLive(slot) else { return nil }
        let record = board.dimensionRecords[Int(slot)], v = record.values
        let drawn = board.dimension(slot: slot) != nil
        func field(_ key: String, _ group: String, _ value: String?, kind: LibraryProperty.Kind = .text, exact: String? = nil,
                   reason: String? = nil) -> LibraryProperty {
            var reason = reason ?? dimensionReadOnly[key]
            // A radial dimension's reference point is pinned to its arc's centre: a move would detach it.
            if reason == nil, v.kind == 10, key == "From X" || key == "From Y" { reason = "A radial dimension is pinned to its arc's centre: move the arc" }
            if reason == nil, dimensionWritable[key] != nil {
                let keys = dimensionKeys(key, record)
                reason = !drawn ? "Swiftium does not draw this dimension: not saved"
                    : v.locked == true ? "Locked: Swiftium does not unlock dimensions yet"
                    : keys.isEmpty ? "The dimension record stores no \(dimensionWritable[key]!.isEmpty ? "\(key) key" : dimensionWritable[key]!)" : nil
            }
            return .init(key: key, group: group, kind: kind, editable: reason == nil && dimensionWritable[key] != nil, value: value ?? "", reason: reason, comparison: exact)
        }
        func length(_ key: String, _ group: String, _ ticks: Int64?) -> LibraryProperty {
            field(key, group, ticks.map { PropertyFormat.length($0, c.unit, locale: c.locale) }, kind: .length, exact: ticks.map { String($0) })
        }
        func yesNo(_ flag: Bool?) -> String? { flag.map { $0 ? "Yes" : "No" } }
        let layerNames = c.layers.map(c.layerName)
        let layer = field("Layer", "Placement", v.layer.map(c.layerName),
                          kind: .choice(v.layer.map { layerNames.contains(c.layerName($0)) ? layerNames : layerNames + [c.layerName($0)] } ?? layerNames))
        guard let kind = v.kind, [1, 4, 10].contains(kind) else {
            let reason = "Swiftium does not decode this dimension kind"
            return [field("Kind", "General", record.kindName, reason: reason), { var f = layer; f.reason = reason; return f }()]
        }
        let from = v.references.first ?? nil, to = v.references.count > 1 ? v.references[1] : nil
        return [
            field("Kind", "General", record.kindName),
            field("Locked", "General", yesNo(v.locked), kind: .flag),
            layer,
            length("From X", "Placement", from?.x), length("From Y", "Placement", from?.y),
            length("To X", "Placement", to?.x), length("To Y", "Placement", to?.y),
            field("Rotation", "Placement", v.angle.map { PropertyFormat.angle($0, locale: c.locale) }, kind: .angle, exact: v.angle.map { String($0) }),
            field("Measured", "Value", board.dimension(slot: slot)?.text, reason: nil),
            field("Units", "Value", v.unit, kind: .choice(["Mils", "Millimeters", "Inches", "Centimeters"])),
            field("Format", "Value", v.textFormat),
            field("Precision", "Value", v.precision.map { String($0) }, kind: .integer),
            field("Prefix", "Value", v.prefix), field("Suffix", "Value", v.suffix),
            field("Font", "Text", v.trueType.map { $0 ? "TrueType" : "Stroke" }, kind: .choice(["Stroke", "TrueType"])),
            length("Text height", "Text", v.textHeight), length("Text width", "Text", v.textWidth),
            field("Text position", "Text", v.textPosition), length("Text gap", "Text", v.textGap),
            length("Line width", "Lines & Arrows", v.lineWidth),
            field("Arrow position", "Lines & Arrows", v.arrowPosition, kind: .choice(["Inside", "Outside"])),
            length("Arrow size", "Lines & Arrows", v.arrowSize), length("Arrow length", "Lines & Arrows", v.arrowLength),
            length("Arrow line width", "Lines & Arrows", v.arrowLineWidth),
            length("Extension offset", "Lines & Arrows", v.extensionOffset), length("Extension line width", "Lines & Arrows", v.extensionLineWidth),
            length("Extension pick gap", "Lines & Arrows", v.extensionPickGap),
        ]
    }

    /// Writes `edits` (field key to edit text) into the dimension record at `slot` (`PcbDocument.dimensionRecord(_:setting:)`:
    /// only the edited values respelled) and redraws it; a text equal to the shown value is no change. An unknown key, a
    /// read-only field, a bad value, a value the record cannot spell or a result Swiftium cannot draw refuses. Whether it changed.
    static func setDimension(_ edits: [String: String], _ slot: UInt32, in board: inout Board, _ c: LibraryPropertyContext) throws -> Bool {
        guard let fields = dimension(slot, in: board, c) else { throw CommandError.invalidArgument("No dimension \(slot) on this board") }
        if let key = edits.keys.sorted().first(where: { key in !fields.contains { $0.key == key } }) {
            throw CommandError.invalidArgument("\(key) is not a property of Dimension(\(slot)); properties: \(fields.map(\.key).joined(separator: ", "))")
        }
        let record = board.dimensionRecords[Int(slot)]
        var changes: [String: PcbDocument.DimensionValue] = [:]
        for key in edits.keys.sorted() {
            let field = fields.first { $0.key == key }!, text = edits[key]!
            guard field.editable else { throw CommandError.refused(reason: "\(key) is read-only: \(field.reason ?? "a derived value")") }
            guard text != field.value else { continue }
            let keys = dimensionKeys(key, record)
            switch key {
            case "Layer":
                guard let layer = (c.layers + [record.values.layer].compactMap { $0 }).first(where: { c.layerName($0) == text }) else {
                    throw CommandError.invalidArgument("Layer: \(text) is not a layer a dimension can be placed on")
                }
                for k in keys { changes[k] = .layer(layer) }
            case "From X", "From Y":
                guard let ticks = PropertyFormat.parseLength(text, c.unit, locale: c.locale) else { throw CommandError.invalidArgument("\(key): enter a length (\(c.unit.rawValue), or with mm or mil)") }
                guard let from = record.values.references.first ?? nil else { throw CommandError.refused(reason: "\(key): the record has no readable first reference point") }
                let (delta, overflow) = ticks.subtractingReportingOverflow(key == "From X" ? from.x : from.y)
                guard !overflow, Int32(exactly: ticks) != nil else { throw CommandError.invalidArgument("\(key): exceeds the PCB coordinate range") }
                for k in keys { changes[k] = .offset(delta) }
            case "Units", "Arrow position":
                let options: [String] = if case let .choice(o) = field.kind { o } else { [] }
                guard options.contains(text) else { throw CommandError.invalidArgument("\(key): choose \(options.joined(separator: ", "))") }
                changes[keys[0]] = .text(text)
            case "Precision":
                guard let n = Int(text.trimmingCharacters(in: .whitespaces)), (0...8).contains(n) else { throw CommandError.invalidArgument("Precision: enter 0 to 8 decimals") }
                changes[keys[0]] = .text(String(n))
            case "Prefix", "Suffix": changes[keys[0]] = .affix(text)
            default:
                // Lengths: positive; the two line widths may be 0 (TI stores `0mil`: no line drawn).
                let zero = key == "Arrow line width" || key == "Extension line width"
                guard let ticks = PropertyFormat.parseLength(text, c.unit, locale: c.locale), ticks > 0 || (zero && ticks == 0) else {
                    throw CommandError.invalidArgument("\(key): enter a \(zero ? "length of zero or more" : "positive length")")
                }
                changes[keys[0]] = .coordinate(ticks)
            }
        }
        guard !changes.isEmpty else { return false }
        let next: PCBDimensionRecord, geometry: PCBDimension
        do { next = try PcbDocument.dimensionRecord(record, setting: changes) } catch { throw CommandError.refused(reason: "The PCB writer cannot save this edit: \(error)") }
        guard next != record else { return false }
        do { geometry = try PcbDocument.dimensionGeometry(next, board: board) } catch { throw CommandError.refused(reason: "Swiftium cannot draw the edited dimension: \(error)") }
        board.dimensionRecords[Int(slot)] = next
        if let i = board.dimensionIndex(slot: slot) { board.dimensions[i] = geometry }
        return true
    }
    static func fields(_ ref: PrimitiveRef, in document: PcbDocument, _ l: Lookup) -> [LibraryProperty]? {
        if ref.kind == .regions { return region(ref.slot, document, l) }
        guard let object = libraryObject(ref, in: document.board) else { return nil }
        return specs(object, ref: ref, document: document, l).map {
            .init(options: $0.options, key: $0.key, group: $0.group, kind: $0.kind, editable: $0.set != nil, value: $0.get(object),
                  reason: $0.set == nil ? $0.reason : nil, comparison: $0.compare?(object))
        }
    }

    /// The primitive with, for a pad, its per-layer stack.
    static func libraryObject(_ ref: PrimitiveRef, in board: Board) -> LibraryObject? {
        let d = board.document
        switch ref.kind {
        case .tracks: return ID<Track>(d, ref.slot).flatMap { board.tracks[$0] }.map { .init(.track($0)) }
        case .arcs: return ID<Arc>(d, ref.slot).flatMap { board.arcs[$0] }.map { .init(.arc($0)) }
        case .vias: return ID<Via>(d, ref.slot).flatMap { board.vias[$0] }.map { .init(.via($0)) }
        case .fills: return ID<Fill>(d, ref.slot).flatMap { board.fills[$0] }.map { .init(.fill($0)) }
        case .texts: return ID<PcbText>(d, ref.slot).flatMap { board.texts[$0] }.map { .init(.text($0)) }
        case .pads:
            return ID<Pad>(d, ref.slot).flatMap { board.pads[$0] }.map { pad in
                .init(.pad(pad), stack: pad.stack.flatMap { board.padStacks.indices.contains(Int($0)) ? board.padStacks[Int($0)] : nil })
            }
        default: return nil
        }
    }

    static func store(_ object: LibraryObject, _ ref: PrimitiveRef, in board: inout Board) throws(CommandError) {
        let d = board.document
        switch object.primitive {
        case let .track(r): guard let id = ID<Track>(d, ref.slot) else { break }; try board.tracks.update(id, to: r); return
        case let .arc(r): guard let id = ID<Arc>(d, ref.slot) else { break }; try board.arcs.update(id, to: r); return
        case let .via(r): guard let id = ID<Via>(d, ref.slot) else { break }; try board.vias.update(id, to: r); return
        case let .fill(r): guard let id = ID<Fill>(d, ref.slot) else { break }; try board.fills.update(id, to: r); return
        case let .text(r): guard let id = ID<PcbText>(d, ref.slot) else { break }; try board.texts.update(id, to: r); return
        case let .pad(r):
            guard let id = ID<Pad>(d, ref.slot) else { break }
            try board.pads.update(id, to: r)
            // The stack is this pad's alone (`validate`); the writer saves it in the pad's own sub-block 6.
            if let index = r.stack.map(Int.init), let stack = object.stack, board.padStacks.indices.contains(index) { board.padStacks[index] = stack }
            return
        default: break
        }
        throw .invalidArgument("\(ref) is not a track, arc, via, fill, pad or text")
    }

    /// The saved sub-block holding the record's header (a pad's fifth, any other's first), nil for a row not read from the file.
    static func payload(_ ref: PrimitiveRef, _ document: PcbDocument) -> Data? {
        let b = document.board, d = b.document
        let src: SourceRecord? = switch ref.kind {
        case .tracks: ID<Track>(d, ref.slot).flatMap { b.tracks.source(of: $0) }
        case .arcs: ID<Arc>(d, ref.slot).flatMap { b.arcs.source(of: $0) }
        case .vias: ID<Via>(d, ref.slot).flatMap { b.vias.source(of: $0) }
        case .fills: ID<Fill>(d, ref.slot).flatMap { b.fills.source(of: $0) }
        case .pads: ID<Pad>(d, ref.slot).flatMap { b.pads.source(of: $0) }
        case .texts: ID<PcbText>(d, ref.slot).flatMap { b.texts.source(of: $0) }
        case .regions: RegionID(d, ref.slot).flatMap { b.regions.source(of: $0) }
        default: nil
        }
        guard let src, !src.isGenerated, document.source.streams.indices.contains(Int(src.stream)) else { return nil }
        let bytes = document.source.streams[Int(src.stream)].bytes, end = bytes.startIndex + src.range.upperBound
        func length(_ at: Int) -> Int? { at + 4 <= end ? (0..<4).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } : nil }
        var at = bytes.startIndex + src.range.lowerBound + 1
        for _ in 0..<(ref.kind == .pads ? 4 : 0) { guard let n = length(at) else { return nil }; at += 4 + n }
        guard let n = length(at), n > 0, at + 4 + n <= end else { return nil }
        return Data(bytes[at + 4..<at + 4 + n])
    }

    /// Why no field of the primitive can change, nil for free copper, pads and texts the writer saves; `childVia`: the reason for a
    /// via's `maskKeys` and lock, which a component's via may change too.
    static func refusal(_ header: PrimitiveHeader, _ ref: PrimitiveRef, _ document: PcbDocument, childVia: Bool = false) -> String? {
        let board = document.board, raw = payload(ref, document)
        let maskKind = ref.kind == .tracks ? "Track" : ref.kind == .arcs ? "Arc" : ref.kind == .regions ? "Region" : ref.kind == .pads ? "Pad" : ref.kind == .vias ? "Via" : nil
        // The writer refuses any primitive edit while a mask record is malformed, and edits of one with a mask record (a pad's
        // CustomMaskShapes entry).
        if !board.maskIssues.isEmpty || maskKind.flatMap({ board.primitiveMasks[$0]?[ref.slot] }) != nil || (ref.kind == .pads && board.customMaskShapes[ref.slot] != nil) {
            return "It has a saved solder or paste mask entry, kept as stored"
        }
        // The linker clears an index naming no record (net @3, polygon @5, component @7); the stored one still holds.
        func stored(_ at: Int) -> UInt16? { raw.flatMap { $0.count >= at + 2 ? UInt16($0[at]) | UInt16($0[at + 1]) << 8 : nil } }
        if (header.net == nil && stored(3).map { $0 != 0xFFFF } == true) || (header.polygon == nil && stored(5).map { $0 != 0xFFFF } == true)
            || (header.component == nil && stored(7).map { $0 != 0xFFFF } == true) {
            return "Its saved net, polygon or component reference names no record, kept as stored"
        }
        // Members carry their union index (@48, 5.3 @106, 5.4 @70-71, 5.5 @36; @119; fills save none).
        let union: (at: Int, size: Int)? = switch ref.kind {
        case .tracks: (36, 4); case .arcs: (48, 4); case .vias: (70, 2); case .pads: (106, 4); case .texts: (119, 4); default: nil
        }
        // A row added since the open clones its `like` record with the union index zeroed (`StructuralKind.leavingUnion`, DF-1100).
        let added = !document.originalBoard.primitiveTables[Int(ref.kind.rawValue)].table.isLive(Int(ref.slot))
        if !added, let union, let raw, raw.count > union.at, raw[union.at..<min(raw.count, union.at + union.size)].contains(where: { $0 != 0 }) {
            return "Part of a union, kept as stored"
        }
        if let reason = unmappedUnions(document) { return reason }
        // Named unions (UnionNames/Data: uint32le count) also leave fill membership unknown; a stub shorter than the count counts as present.
        func unionsSaved(_ stream: CutStream) -> Bool {
            switch stream.path.lowercased() {
            case "smartunions/data": !stream.bytes.isEmpty
            case "unionnames/data": stream.bytes.prefix(4).contains { $0 != 0 } || (!stream.bytes.isEmpty && stream.bytes.count < 4)
            default: false
            }
        }
        if ref.kind == .fills, document.source.streams.contains(where: unionsSaved) {
            return "The board saves unions and union membership of fills is not recorded, kept as stored"
        }
        // Custom pad shapes and exact corner radii are side tables naming pads that Swiftium does not map.
        if ref.kind == .pads, document.source.streams.contains(where: { ["customshapes/data", "cornerradiuschamfer/data"].contains($0.path.lowercased()) && !$0.bytes.isEmpty }) {
            return "The board saves custom pad shapes or corner radii Swiftium does not map to pads, kept as stored"
        }
        if header.polygon != nil { return "Part of a polygon pour: it keeps the polygon's net and shape until repoured" }
        if let id = header.component {
            let name = board.components[id]?.designator ?? ""
            if board.components[id]?.primitivesLocked == true { return "Its component \(name) locks its primitives: unlock the component first (clear its Lock primitives)" }
            // The designator and comment texts mirror the component's fields (`PcbPreservingWriter` checks the designator).
            if ref.kind == .texts, let text = ID<PcbText>(board.document, ref.slot).flatMap({ board.texts[$0] }), text.isDesignator || text.isComment {
                return "The \(text.isDesignator ? "designator" : "comment") of component \(name): edit the component"
            }
            // A footprint's pads and texts are edited in place; its copper keeps the footprint's shape.
            if ref.kind != .pads, ref.kind != .texts, !(childVia && ref.kind == .vias) { return "Part of component \(name): edit its footprint" }
        }
        return nil
    }

    /// A union whose members the index above cannot tell: a non-empty `SharedUnion/Data` (it names members by `REF<i>INDEX`), a SmartUnions
    /// stream that does not cut into whole records, or a record without a numeric `UNIONINDEX`/`FUNIONINDEX`.
    static func unmappedUnions(_ document: PcbDocument) -> String? {
        for stream in document.source.streams where !stream.bytes.isEmpty {
            let path = stream.path.lowercased()
            if path == "sharedunion/data" { return "The board saves a SharedUnion whose members Swiftium does not decode, kept as stored" }
            guard path == "smartunions/data" else { continue }
            let indexed = stream.problems.isEmpty && stream.records.allSatisfy { range in
                let text = String(decoding: stream.bytes[stream.bytes.startIndex + min(range.lowerBound + 4, range.upperBound)..<stream.bytes.startIndex + range.upperBound], as: UTF8.self)
                return text.split(separator: "|").contains { field in
                    let pair = field.split(separator: "=", maxSplits: 1)
                    return pair.count == 2 && ["UNIONINDEX", "FUNIONINDEX"].contains(pair[0].uppercased()) && Int(pair[1].trimmingCharacters(in: .controlCharacters)) != nil
                }
            }
            if !indexed { return "The board saves a union (SmartUnions) without a readable index, kept as stored" }
        }
        return nil
    }

    static func specs(_ object: LibraryObject, ref: PrimitiveRef, document: PcbDocument, _ l: Lookup) -> [LibraryProperties.Spec] {
        guard let header = object.primitive.pcbHeader else { return [] }
        let board = document.board, c = l.c, labels = l.labels, byLabel = l.byLabel, label = l.label, uses = l.uses
        var b = LibraryProperties.Builder(c: c, current: object, read: { $0 }, write: { $0 = $1 })
        b.add("Net", .choice(l.choices), compare: { $0.primitive.pcbHeader?.net.map { String($0.slot) } ?? "none" },
              get: { $0.primitive.pcbHeader?.net.flatMap { label[$0] } ?? "No net" }) { value, text in
            if text == "No net" { value.primitive.pcbNet = nil; return }
            guard let id = byLabel[text] else {
                guard uses[text, default: 0] < 2 else {
                    throw CommandError.invalidArgument("Net: \(text) names several nets; choose one of \(labels.filter { $0.hasPrefix(text + " (net ") }.joined(separator: ", "))")
                }
                throw CommandError.invalidArgument("Net: no net named \(text)")
            }
            value.primitive.pcbNet = id
        }
        // Texts carry no net.
        var specs = (ref.kind == .texts ? [] : b.specs) + LibraryProperties.specs(object, c)
        switch object.primitive {
        case let .arc(arc):
            var a = LibraryProperties.Builder(c: c, current: arc, read: { if case let .arc(v) = $0.primitive { v } else { arc } }, write: { $0.primitive = .arc($1) })
            a.measuredLength("Length") { arc in
                var sweep = (arc.endAngle - arc.startAngle).truncatingRemainder(dividingBy: 360)
                if sweep <= 0 { sweep += 360 }
                return Double(arc.radius) * sweep * .pi / 180
            }
            specs += a.specs
        case let .fill(fill):
            // Centre and size instead of the footprint schema's first-corner Width/Height and corners.
            specs.removeAll { ["Width", "Height", "X1", "Y1", "X2", "Y2"].contains($0.key) }
            var f = LibraryProperties.Builder(c: c, current: fill, read: { if case let .fill(v) = $0.primitive { v } else { fill } }, write: { $0.primitive = .fill($1) })
            for (key, x) in [("Width", true), ("Height", false)] {
                f.add(key, .length, compare: { String(abs($0.corners(x).1 - $0.corners(x).0)) },
                      get: { PropertyFormat.length(abs($0.corners(x).1 - $0.corners(x).0), c.unit, locale: c.locale) }) { value, text in
                    guard let size = PropertyFormat.parseLength(text, c.unit, locale: c.locale), size > 0 else { throw CommandError.invalidArgument("\(key): enter a positive length") }
                    // The size is exact; the centre stays, half a tick lower when the new size's parity cannot keep it.
                    let (a, b) = value.corners(x)
                    let low = try coordinate(try checked((a + b).subtractingReportingOverflow(size), key) >> 1, key)
                    let high = try coordinate(try checked(low.addingReportingOverflow(size), key), key)
                    if a <= b { value.setCorners(x, low, high) } else { value.setCorners(x, high, low) }
                }
            }
            f.group = "Location"
            for (key, x) in [("Center X", true), ("Center Y", false)] {
                f.add(key, .length, compare: { String($0.corners(x).0 + $0.corners(x).1) },
                      get: { PropertyFormat.length(measured: (Double($0.corners(x).0) + Double($0.corners(x).1)) / 2, c.unit, locale: c.locale) }) { value, text in
                    guard let centre = PropertyFormat.parseLength(text, c.unit, locale: c.locale) else { throw CommandError.invalidArgument("\(key): enter a length (\(c.unit.rawValue), or with mm or mil)") }
                    // The size stays exact; an odd size puts the centre half a tick above the typed value.
                    let (a, b) = value.corners(x), size = b - a
                    let first = try coordinate(try checked(centre.subtractingReportingOverflow(size >> 1), key), key)
                    value.setCorners(x, first, try coordinate(try checked(first.addingReportingOverflow(size), key), key))
                }
            }
            f.info("Area", .text, compare: { String(Double(abs($0.x2 - $0.x1)) * Double(abs($0.y2 - $0.y1))) }) {
                PropertyFormat.number(Double(abs($0.x2 - $0.x1)) * Double(abs($0.y2 - $0.y1)) / (c.unit.ticks * c.unit.ticks), digits: c.unit == .mm ? 4 : 2, locale: c.locale)
                    + " \(c.unit.rawValue)²"
            }
            specs += f.specs
        case let .text(text): specs += textBox(text, raw: payload(ref, document), c)
        default: break
        }
        // Ownership and stored references are the version's row, not the pending edit's.
        let stored = libraryObject(ref, in: board)?.primitive
        let row = stored?.pcbHeader ?? header, allowed = writable[ref.kind] ?? [], all = refusal(row, ref, document)
        let viaMask = ref.kind == .vias && row.component != nil ? refusal(row, ref, document, childVia: true) : all
        func whole(_ key: String) -> String? { maskKeys.contains(key) || key == "Locked" ? viaMask : all }
        func limit(_ key: String) -> String? {
            switch stored {
            case let .pad(pad)? where key == "Hole size" && pad.holeSize == 0: "A surface-mount pad has no hole"
            // `padStack`: Top-Middle-Bottom blocks store per-side entries Swiftium does not write.
            case let .pad(pad)? where key == "Stack mode" && pad.stack != nil: "A pad with a per-layer block keeps its stack mode: not saved yet"
            // An inverted text's knock-out box is stored beside its height and stroke (@124/@128).
            case let .text(text)? where text.inverted != nil && ["Height", "Stroke width", "Text box", "Box width", "Box height", "Border margin"].contains(key):
                "An inverted text keeps its stored box: not saved yet"
            default: nil
            }
        }
        for i in specs.indices where specs[i].set != nil {
            let key = specs[i].key
            let reason = whole(key) ?? (!allowed.contains(key) ? "Not saved by the PCB writer yet" : limit(key) ?? (key != "Locked" && header.locked ? "Locked: unlock it first" : nil))
            if let reason { specs[i].set = nil; specs[i].reason = reason }
        }
        return specs
    }

    /// A component's field and, when the writer saves it, how an edit text sets it.
    struct ComponentField {
        var property: LibraryProperty
        var set: ((inout Component, String) throws -> Void)?
    }

    /// A component's fields: X, Y, Rotation and Layer (Top / Bottom Layer: a side flip; saved through `MoveComponent`, its children
    /// following), name/comment visibility, the Type (DF-79)
    /// and the Locked / Lock primitives flags are editable; the rest is read-only. `pending`: the row an edit has set so far (its lock
    /// decides "Locked: unlock it first"). Nil when it is no component of this board.
    static func component(_ id: ComponentID, _ document: PcbDocument, _ l: Lookup, pending: Component? = nil) -> [ComponentField]? {
        guard id.document == document.board.document, let stored = document.board.components[id] else { return nil }
        let row = pending ?? stored, c = l.c, isLocked = row.locked || document.inUnion(id)
        var fields: [ComponentField] = []
        func add(_ key: String, _ group: String, _ kind: LibraryProperty.Kind, _ value: String, exact: String? = nil, locked: String? = nil, set: ((inout Component, String) throws -> Void)? = nil) {
            let set = locked != nil && isLocked ? nil : set
            fields.append(.init(property: .init(key: key, group: group, kind: kind, editable: set != nil, value: value,
                                                reason: set == nil ? (isLocked ? locked : nil) ?? "Not saved by the PCB writer yet" : nil, comparison: exact), set: set))
        }
        add("Designator", "General", .text, row.designator)
        add("Comment", "General", .text, l.comments[id.slot] ?? "")
        add("Footprint", "General", .text, row.pattern)
        add("Description", "General", .text, row.sourceDescription)
        // DF-79: the Type (COMPONENTKIND and its VERSION2/3 key); a stored combination that maps to no type stays as stored.
        let types = PcbComponentKind.types.map(\.name)
        if case .unmapped = stored.kind {
            fields.append(.init(property: .init(key: "Type", group: "General", kind: .text, editable: false, value: stored.kind.name,
                                                reason: "Its stored component kind tokens map to no known type: kept as stored"), set: nil))
        } else {
            add("Type", "General", .choice(types), row.kind.name) { value, text in
                guard let i = types.firstIndex(of: text) else { throw CommandError.invalidArgument("Type: one of \(types.joined(separator: ", "))") }
                value.kind = PcbComponentKind.types[i]
            }
        }
        let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), sides = [top, bottom].map(c.layerName)
        if [top, bottom].contains(stored.layer) {
            add("Layer", "General", .choice(sides), c.layerName(row.layer), locked: "Locked: unlock it first") { value, text in
                guard let side = sides.firstIndex(of: text) else { throw CommandError.invalidArgument("Layer: choose \(sides.joined(separator: " or "))") }
                value.layer = side == 0 ? top : bottom
            }
        } else {
            add("Layer", "General", .text, c.layerName(row.layer))
        }
        for (key, path) in [("Show name", \Component.nameVisible), ("Show comment", \Component.commentVisible)] {
            add(key, "General", .flag, row[keyPath: path] ? "Yes" : "No", locked: "Locked: unlock it first") { $0[keyPath: path] = $1 == "Yes" }
        }
        for (key, path) in [("Locked", \Component.locked), ("Lock primitives", \Component.primitivesLocked)] {
            add(key, "General", .flag, row[keyPath: path] ? "Yes" : "No") { $0[keyPath: path] = $1 == "Yes" }
        }
        for (key, path) in [("X", \Component.x), ("Y", \Component.y)] {
            add(key, "Location", .length, PropertyFormat.length(row[keyPath: path], c.unit, locale: c.locale), exact: String(row[keyPath: path])) { value, text in
                guard let ticks = PropertyFormat.parseLength(text, c.unit, locale: c.locale) else { throw CommandError.invalidArgument("\(key): enter a length (\(c.unit.rawValue), or with mm or mil)") }
                guard Int32(exactly: ticks) != nil else { throw CommandError.invalidArgument("\(key): exceeds the PCB coordinate range") }
                value[keyPath: path] = ticks
            }
        }
        // The shown text set back is no change (the display rounds to 3 digits).
        add("Rotation", "Location", .angle, PropertyFormat.angle(row.rotation, locale: c.locale), exact: String(row.rotation)) { value, text in
            guard text != PropertyFormat.angle(value.rotation, locale: c.locale) else { return }
            guard let degrees = PropertyFormat.parse(text, suffix: "°", locale: c.locale), degrees.isFinite else { throw CommandError.invalidArgument("Rotation: enter an angle in degrees") }
            value.rotation = degrees
        }
        return fields
    }

    /// Writes `edits` into a component row; an unknown key or a read-only field refuses with its reason. An unlock goes first
    /// and a lock last (as for primitives), so one edit can unlock and move, or move and lock.
    static func set(_ edits: [String: String], in row: inout Component, _ id: ComponentID, document: PcbDocument, _ l: Lookup) throws {
        guard let fields = component(id, document, l) else { throw CommandError.invalidArgument("No component \(id) on this board") }
        if let key = edits.keys.sorted().first(where: { key in !fields.contains { $0.property.key == key } }) {
            throw CommandError.invalidArgument("\(key) is not a property of \(id); properties: \(fields.map(\.property.key).joined(separator: ", "))")
        }
        func write(_ key: String) throws {
            let field = component(id, document, l, pending: row)!.first { $0.property.key == key }!
            guard let set = field.set else { throw CommandError.refused(reason: "\(key) is read-only: \(field.property.reason ?? "")") }
            if field.property.kind == .flag, !["Yes", "No"].contains(edits[key]!) { throw CommandError.invalidArgument("\(key): enter Yes or No") }
            try set(&row, edits[key]!)
        }
        if edits["Locked"] == "No" { try write("Locked") }
        for key in edits.keys.sorted() where key != "Locked" { try write(key) }
        if let lock = edits["Locked"], lock != "No" { try write("Locked") }
    }

    /// The move from `row` to `next` (an edit's row): its translation, its side flip, then its rotation about the moved origin; nil
    /// when nothing changes. A flip alone negates ROTATION (Altium's flip); a Rotation set in the same edit (`rotationGiven`, even
    /// to the current value) is the final one.
    static func move(_ id: ComponentID, from row: Component, to next: Component, rotationGiven: Bool = false) -> MoveComponent? {
        let flip = next.layer != row.layer
        guard next.x != row.x || next.y != row.y || next.rotation != row.rotation || flip else { return nil }
        let degrees = next.rotation == row.rotation && !(flip && rotationGiven) ? 0 : next.rotation - (flip ? -row.rotation : row.rotation)
        return MoveComponent(component: id, deltaX: next.x - row.x, deltaY: next.y - row.y, degrees: degrees, flip: flip)
    }

    /// `document` with component `id` unlocked when `next` (an edit's row) unlocks it, so `MoveComponent` moves it.
    static func unlocking(_ id: ComponentID, to next: Component, in document: PcbDocument) throws -> PcbDocument {
        guard var row = document.board.components[id], row.locked, !next.locked else { return document }
        var result = document
        row.locked = false
        try result.board.components.update(id, to: row)
        return result
    }

    /// A polygon's fields (pcb-editing `#polygon-fields`): Name, Pour order and Ignore violations editable where its record stores
    /// them (a split plane stores none) unless it is locked; pour-fields P1: the pour settings (groups Fill, Same-net objects,
    /// Removals) editable where the record stores their key, never on a split plane or a locked polygon, each dependent one only
    /// while the setting it depends on uses it; its net, layer, type, shelved, vertices and lock read-only. Nil when it is no
    /// polygon of this board.
    static func polygon(_ id: PolygonID, _ board: Board, _ l: Lookup) -> [LibraryProperty]? {
        guard id.document == board.document, let row = board.polygons[id] else { return nil }
        return polygonFields(row, board, l)
    }

    /// The Fill choices as shown; stored without the space (`HATCHSTYLE=45Degree`, `PcbPour.hatchAngles`).
    static let polygonFills = ["Solid", "90 Degree", "45 Degree", "Horizontal", "Vertical", "None"]
    /// The Pour over choices, `POUROVERSTYLE` 0, 1, 2; `POUROVER` is TRUE with 1 only (every corpus record, 2026-11-21).
    static let pourOverStyles = ["Don't pour over", "Pour over all", "Polygons only"]
    /// Set first in an edit: the fields that decide whether the others are used.
    static let polygonSwitches: Set = ["Fill", "Pour over", "Remove dead copper", "Remove islands", "Remove necks"]

    static func polygonFields(_ row: Polygon, _ board: Board, _ l: Lookup) -> [LibraryProperty] {
        let c = l.c, absent = "Not stored in this \(row.isSplitPlane ? "split plane" : "polygon")'s record, kept as stored"
        var fields: [LibraryProperty] = []
        /// `stored`: writable where the record stores it; nil: read-only. `unused`: why the settings leave it unused (still shown).
        func add(_ key: String, _ kind: LibraryProperty.Kind, _ value: String, stored: Bool? = nil, unused: String? = nil, group: String = "General") {
            let reason = stored == nil ? "Not saved by the PCB writer yet" : row.locked ? "Locked: unlock it first" : stored! ? unused : absent
            fields.append(.init(key: key, group: group, kind: kind, editable: reason == nil, value: value, reason: reason))
        }
        let p = row.pour, pour = !row.isSplitPlane
        let fill = polygonFills.first { $0.replacingOccurrences(of: " ", with: "").caseInsensitiveCompare(row.hatchStyle) == .orderedSame }
        func length(_ ticks: Int64?) -> String { ticks.map { PropertyFormat.length($0, c.unit, locale: c.locale) } ?? "" }
        func flag(_ value: Bool?) -> String { value == true ? "Yes" : "No" }
        add("Name", .text, row.name, stored: row.nameStored)
        add("Pour order", .integer, row.pourIndex.map(String.init) ?? "", stored: row.pourIndex != nil)
        add("Ignore violations", .flag, flag(row.ignoreViolations), stored: row.ignoreViolations != nil)
        add("Net", .text, row.net.flatMap { l.label[$0] } ?? "No net")
        add("Layer", .text, c.layerName(row.layer))
        add("Type", .text, row.isSplitPlane ? "Split Plane" : "Polygon")
        add("Fill", .choice(fill == nil && !row.hatchStyle.isEmpty ? polygonFills + [row.hatchStyle] : polygonFills), fill ?? row.hatchStyle,
            stored: pour && fill != nil, group: "Fill")
        add("Track width", .length, length(row.trackWidth), stored: pour && row.trackWidthStored, unused: fill == "Solid" ? "Solid fill draws no tracks" : nil, group: "Fill")
        add("Grid size", .length, length(p.gridSize), stored: pour && p.gridSize != nil,
            unused: fill == "Solid" || fill == "None" ? "Only a hatched fill has a grid" : nil, group: "Fill")
        let style = p.pourOverStyle.flatMap { pourOverStyles.indices.contains($0) ? pourOverStyles[$0] : nil }
        add("Pour over", .choice(pourOverStyles), style ?? p.pourOverStyle.map(String.init) ?? "",
            stored: pour && style != nil && p.pourOver != nil, group: "Same-net objects")
        add("Remove dead copper", .flag, flag(p.removeDead), stored: pour && p.removeDead != nil, group: "Removals")
        add("Remove islands", .flag, flag(p.removeIslandsByArea), stored: pour && p.removeIslandsByArea != nil, group: "Removals")
        add("Island area", .text, p.areaThreshold.map { polygonArea($0, c) } ?? "", stored: pour && p.areaThreshold != nil,
            unused: p.removeIslandsByArea == true ? nil : "Used only while Remove islands is Yes", group: "Removals")
        add("Remove necks", .flag, flag(p.removeNecks), stored: pour && p.removeNecks != nil, group: "Removals")
        add("Neck width", .length, length(p.neckWidthThreshold), stored: pour && p.neckWidthThreshold != nil,
            unused: p.removeNecks == true ? nil : "Used only while Remove necks is Yes", group: "Removals")
        add("Shelved", .flag, row.shelved ? "Yes" : "No")
        add("Vertices", .integer, String(row.outline < UInt32(board.shapeOutlines.count) ? board.shapeOutlines[row.outline].count : 0))
        add("Locked", .flag, row.locked ? "Yes" : "No")
        return fields
    }

    /// An `AREATHRESHOLD` (ticks²) in the context unit squared, as the fill's Area (`2500 mil²`, `1.6129 mm²`).
    static func polygonArea(_ ticks: Double, _ c: LibraryPropertyContext) -> String {
        PropertyFormat.number(ticks / (c.unit.ticks * c.unit.ticks), digits: c.unit == .mm ? 4 : 2, locale: c.locale) + " \(c.unit.rawValue)²"
    }
    /// A typed area in ticks², whole (as Altium stores most): in the context unit squared, or the one it names (`mil²`, `sq mil`,
    /// `mm²`, `sq mm`); nil when negative or not a number.
    static func parsePolygonArea(_ text: String, _ c: LibraryPropertyContext) -> Double? {
        var t = text.trimmingCharacters(in: .whitespaces).lowercased(), unit = c.unit
        for (suffix, named) in [("sq mil", LengthUnit.mil), ("mil²", .mil), ("sq mm", .mm), ("mm²", .mm)] where t.hasSuffix(suffix) {
            unit = named; t.removeLast(suffix.count); break
        }
        guard let value = PropertyFormat.parse(t, locale: c.locale), value >= 0 else { return nil }
        let ticks = (value * unit.ticks * unit.ticks).rounded()
        return ticks < 0x1p60 ? ticks : nil
    }

    /// Writes `edits` into polygon `id` of `board`; false when nothing changes. Pour orders are unique per board in the corpus
    /// (2026-11-06): a value another polygon holds swaps the two, an unused one inside the board's range is taken, any other refuses.
    /// pour-fields P1: the switches (`polygonSwitches`) are set first, and every other key is checked against the row they make,
    /// so Solid -> 45 Degree with a Grid size, or Remove islands Yes with an Island area, is one edit.
    static func setPolygon(_ edits: [String: String], _ id: PolygonID, document: PcbDocument, in board: inout Board, _ l: Lookup) throws -> Bool {
        guard let fields = polygon(id, document.board, l), var row = board.polygons[id] else { throw CommandError.invalidArgument("No polygon \(id) on this board") }
        /// The edited text of `key` when it changes the field (read-only: refused), nil when absent or as shown.
        func changed(_ key: String, in fields: [LibraryProperty]) throws -> String? {
            guard let text = edits[key] else { return nil }
            guard let field = fields.first(where: { $0.key == key }) else {
                throw CommandError.invalidArgument("\(key) is not a property of \(id); properties: \(fields.map(\.key).joined(separator: ", "))")
            }
            guard field.editable || text == field.value else { throw CommandError.refused(reason: "\(key) is read-only: \(field.reason ?? "kept as stored")") }
            if field.kind == .flag, !["Yes", "No"].contains(text) { throw CommandError.invalidArgument("\(key): enter Yes or No") }
            if case let .choice(options) = field.kind, !options.contains(text) { throw CommandError.invalidArgument("\(key): one of \(options.joined(separator: ", "))") }
            return text == field.value ? nil : text
        }
        let original = row
        for key in edits.keys.sorted() where polygonSwitches.contains(key) {
            guard let text = try changed(key, in: fields) else { continue }
            switch key {
            case "Fill": row.hatchStyle = text.replacingOccurrences(of: " ", with: "")
            case "Pour over":
                let style = pourOverStyles.firstIndex(of: text)!
                row.pour.pourOverStyle = style; row.pour.pourOver = style == 1
            case "Remove dead copper": row.pour.removeDead = text == "Yes"
            case "Remove islands": row.pour.removeIslandsByArea = text == "Yes"
            default: row.pour.removeNecks = text == "Yes"
            }
        }
        let after = polygonFields(row, board, l)
        for key in edits.keys.sorted() where !polygonSwitches.contains(key) { _ = try changed(key, in: after) }
        func positive(_ key: String) throws -> Int64? {
            guard let text = try changed(key, in: after) else { return nil }
            guard let ticks = PropertyFormat.parseLength(text, l.c.unit, locale: l.c.locale), ticks > 0, ticks <= Int64(Int32.max) else {
                throw CommandError.invalidArgument("\(key): enter a positive length (\(l.c.unit.rawValue), or with mm or mil)")
            }
            return ticks
        }
        if let ticks = try positive("Track width") { row.trackWidth = ticks }
        if let ticks = try positive("Grid size") { row.pour.gridSize = ticks }
        if let ticks = try positive("Neck width") { row.pour.neckWidthThreshold = ticks }
        if let text = try changed("Island area", in: after) {
            guard let area = parsePolygonArea(text, l.c) else { throw CommandError.invalidArgument("Island area: enter an area of zero or more (\(l.c.unit.rawValue)², or with mil² or mm²)") }
            row.pour.areaThreshold = area
        }
        var swapped: (PolygonID, Polygon)?
        if let name = edits["Name"], name != row.name {
            guard let bytes = name.data(using: .windowsCP1252), !bytes.contains(0), !name.contains("|") else {
                throw CommandError.invalidArgument("Name: Windows-1252 characters only (no NUL or |)")
            }
            guard bytes.count <= 255 else { throw CommandError.invalidArgument("Name: at most 255 Windows-1252 bytes") }
            row.name = name
        }
        if let flag = edits["Ignore violations"], flag != fields.first(where: { $0.key == "Ignore violations" })?.value {
            guard ["Yes", "No"].contains(flag) else { throw CommandError.invalidArgument("Ignore violations: enter Yes or No") }
            row.ignoreViolations = flag == "Yes"
        }
        if let text = edits["Pour order"], let current = row.pourIndex, text.trimmingCharacters(in: .whitespaces) != String(current) {
            let p = board.polygons.columns
            var holders: [Int: Int] = [:]
            for s in 0..<board.polygons.slotCount where board.polygons.isLive(s) { if let n = p.pourIndex[s] { holders[n, default: -1] = holders[n] == nil ? s : -1 } }
            guard !holders.values.contains(-1), let low = holders.keys.min(), let high = holders.keys.max() else {
                throw CommandError.refused(reason: "Pour order: the board's pour orders are not unique, kept as stored")
            }
            guard let value = Int(text.trimmingCharacters(in: .whitespaces)), (low...high).contains(value) else {
                throw CommandError.invalidArgument("Pour order: enter a whole number from \(low) to \(high)")
            }
            if let slot = holders[value], let other = PolygonID(board.document, UInt32(slot)), var held = board.polygons[other] {
                guard !held.locked else { throw CommandError.refused(reason: "Pour order: polygon \(other) (\(held.name)) holds \(value) and is locked") }
                held.pourIndex = current
                swapped = (other, held)
            }
            row.pourIndex = value
        }
        guard row != original else { return false }
        if let (other, held) = swapped { try board.polygons.update(other, to: held) }
        try board.polygons.update(id, to: row)
        return true
    }

    /// A region's fields (pcb-properties P4): Layer and Holes read-only, Outline editable unless `regionRefusal` names a reason. The
    /// Outline is `outlineText` of `Board.regionOutline` (arcs from the shape twin), exact to the tick so a get then set is no change.
    static func region(_ slot: UInt32, _ document: PcbDocument, _ l: Lookup) -> [LibraryProperty]? {
        let board = document.board
        guard let row = RegionID(board.document, slot).flatMap({ board.regions[$0] }) else { return nil }
        let reason = regionRefusal(slot, document)
        return LibraryProperties.fields(row, in: board, l.c).map { field in
            guard field.key == "Outline" else { return field }
            guard let outline = board.regionOutline(slot) else { var f = field; f.reason = reason; return f }
            return .init(key: field.key, group: field.group, kind: .points, editable: reason == nil, value: outlineText(outline, l.c.unit),
                         reason: reason, comparison: outline.indices.map { k in
                let v = outline[k]
                return "\(v.x),\(v.y)" + (v.isArc ? "@\(v.centerX),\(v.centerY)" + (Board.isClockwise(v, to: outline[(k + 1) % outline.count]) ? "cw" : "") : "")
            }.joined(separator: ";"))
        }
    }

    /// Why a region's outline cannot change, nil for a free region the writer saves (decision list of pcb-properties P4).
    static func regionRefusal(_ slot: UInt32, _ document: PcbDocument) -> String? {
        let board = document.board, ref = PrimitiveRef(.regions, slot)
        guard let row = RegionID(board.document, slot).flatMap({ board.regions[$0] }) else { return "No region \(slot)" }
        if let reason = refusal(row.header, ref, document) { return reason }
        // Locked, teardrop, fractional/disagreeing outlines and the record's property keys: one check with the writer's.
        if let reason = document.regionRecordRefusal(slot) { return reason }
        return nil
    }

    /// "x, y; x, y arc cx, cy; x, y arc cx, cy cw mil": a vertex starts a straight edge, or an arc (counterclockwise unless `cw`)
    /// around the centre, to the next vertex; the last edge closes to the first. Exact digits (4 for mil, 7 for mm).
    static func outlineText(_ outline: [ShapeVertex], _ unit: LengthUnit) -> String {
        func n(_ v: Int64) -> String { PropertyFormat.number(Double(v) / unit.ticks, digits: unit == .mm ? 7 : 4, locale: posix) }
        return outline.indices.map { k in
            let v = outline[k]
            guard v.isArc else { return "\(n(v.x)), \(n(v.y))" }
            return "\(n(v.x)), \(n(v.y)) arc \(n(v.centerX)), \(n(v.centerY))" + (Board.isClockwise(v, to: outline[(k + 1) % outline.count]) ? " cw" : "")
        }.joined(separator: "; ") + " " + unit.rawValue
    }
    static let posix = Locale(identifier: "en_US_POSIX")

    /// `outlineText`'s inverse: coordinates in the PCB range; the outline's own checks are `Board.outlineRefusal`'s.
    static func parseOutline(_ text: String, _ unit: LengthUnit) throws -> [ShapeVertex] {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), unit = unit
        if let named = LengthUnit.allCases.first(where: { t.hasSuffix($0.rawValue) }) { unit = named; t.removeLast(named.rawValue.count) }
        let usage = CommandError.invalidArgument("Outline: use x, y; x, y arc cx, cy [cw]; ... in \(unit.rawValue)")
        func pair(_ s: Substring) throws -> (Int64, Int64) {
            let xy = s.split(separator: ",").compactMap { PropertyFormat.parseLength(String($0).trimmingCharacters(in: .whitespaces), unit, locale: posix) }
            guard xy.count == 2, s.split(separator: ",").count == 2 else { throw usage }
            guard xy.allSatisfy({ Int32(exactly: $0) != nil }) else { throw CommandError.invalidArgument("Outline: a coordinate exceeds the PCB coordinate range") }
            return (xy[0], xy[1])
        }
        var vertices: [(x: Int64, y: Int64, centre: (Int64, Int64)?, clockwise: Bool)] = []
        for item in t.split(separator: ";") {
            let parts = item.components(separatedBy: "arc")
            guard parts.count <= 2 else { throw usage }
            let (x, y) = try pair(Substring(parts[0]))
            guard parts.count == 2 else { vertices.append((x, y, nil, false)); continue }
            var arc = parts[1].trimmingCharacters(in: .whitespaces), clockwise = false
            if arc.hasSuffix("ccw") { arc.removeLast(3) } else if arc.hasSuffix("cw") { arc.removeLast(2); clockwise = true }
            vertices.append((x, y, try pair(Substring(arc)), clockwise))
        }
        return vertices.indices.map { k in
            let v = vertices[k], next = vertices[(k + 1) % vertices.count]
            guard let (cx, cy) = v.centre else { return ShapeVertex(x: v.x, y: v.y) }
            return Board.regionArc(x: v.x, y: v.y, centerX: cx, centerY: cy, clockwise: v.clockwise, to: (next.x, next.y))
        }
    }

    /// Writes `edits` into region `slot` of `board` (its outline, the only editable field); false when the outline is unchanged.
    static func setRegion(_ edits: [String: String], _ slot: UInt32, document: PcbDocument, in board: inout Board, _ l: Lookup) throws -> Bool {
        guard let fields = region(slot, document, l) else { throw CommandError.invalidArgument("No region \(slot) on this board") }
        for key in edits.keys.sorted() {
            guard let field = fields.first(where: { $0.key == key }) else {
                throw CommandError.invalidArgument("\(key) is not a property of Region(\(slot)); properties: \(fields.map(\.key).joined(separator: ", "))")
            }
            guard field.editable else { throw CommandError.refused(reason: "\(key) is read-only: \(field.reason ?? "kept as stored")") }
        }
        guard let text = edits["Outline"], let saved = document.board.regionOutline(slot) else { return false }
        // The displayed (or opened) text set back is no change, whatever its repeated vertices or arcs' endpoint radii (checked
        // before the text is parsed or the geometry validated).
        let opened = document.originalBoard.regionOutline(slot)
        let submitted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func shown(_ outline: [ShapeVertex]) -> String { outlineText(outline, l.c.unit) }
        if submitted == shown(saved) { return false }
        if let opened, submitted == shown(opened) {
            if Board.sameOutline(opened, saved) { return false }
            try board.setRegionOutline(slot, to: opened, opened: document.originalBoard)
            return true
        }
        let outline = try parseOutline(text, l.c.unit)
        if Board.sameOutline(outline, saved) { return false }
        if let opened, Board.sameOutline(outline, opened) {
            try board.setRegionOutline(slot, to: opened, opened: document.originalBoard)
            return true
        }
        if let reason = Board.outlineRefusal(outline, keeping: [saved] + [opened].compactMap { $0 }) { throw CommandError.invalidArgument(reason) }
        if document.board.shapeTwin(of: slot) == nil, outline.contains(where: \.isArc) { throw CommandError.refused(reason: Board.regionArcsWithoutTwin) }
        // Set back to the opened outline, the rows point at the opened entries again (clean, undo-equal bytes).
        try board.setRegionOutline(slot, to: outline, opened: document.originalBoard)
        return true
    }

    /// Writes `edits` (field key to edit text) into `primitive`: fields in panel order, then choices and flags; an unlock goes first
    /// and a lock last, so one edit can unlock or lock and change a primitive. An unknown key or a read-only field refuses with
    /// its reason.
    static func set(_ edits: [String: String], in value: inout LibraryObject, ref: PrimitiveRef, document: PcbDocument, _ l: Lookup) throws {
        var object = value
        let c = l.c
        // `strict` refuses an unknown key; the mode pass is lenient because a mode can make an expansion key known.
        func schema(strict: Bool = true) throws -> [LibraryProperties.Spec] {
            let specs = Self.specs(object, ref: ref, document: document, l)
            if strict, let key = edits.keys.sorted().first(where: { key in !specs.contains { $0.key == key } }) {
                throw CommandError.invalidArgument("\(key) is not a property of \(ref); properties: \(specs.map(\.key).joined(separator: ", "))")
            }
            return specs
        }
        func write(_ spec: LibraryProperties.Spec, _ text: String) throws {
            guard let set = spec.set else { throw CommandError.refused(reason: "\(spec.key) is read-only: \(spec.reason ?? "a derived value")") }
            if spec.kind == .flag, !["Yes", "No"].contains(text) { throw CommandError.invalidArgument("\(spec.key): enter Yes or No") }
            try set(&object, text)
        }
        func lock() throws { if let lock = edits["Locked"], let spec = try schema(strict: false).first(where: { $0.key == "Locked" }) { try write(spec, lock) } }
        if edits["Locked"] == "No" { try lock() }
        // Mask modes, the hole shape and the text box first: they decide which expansion, slot and box fields are listed, so the schema
        // is rebuilt from the updated object.
        let modes = ["Paste mask", "Solder mask", "Hole shape", "Text box"]
        for spec in try schema(strict: false) where modes.contains(spec.key) && edits[spec.key] != nil { try write(spec, edits[spec.key]!) }
        let specs = try schema().filter { edits[$0.key] != nil && $0.key != "Locked" && !modes.contains($0.key) }
        func structural(_ spec: LibraryProperties.Spec) -> Bool { if case .choice = spec.kind { true } else { spec.kind == .flag } }
        for spec in specs.filter({ !structural($0) }) + specs.filter(structural) { try write(spec, edits[spec.key]!) }
        if edits["Locked"] != "No" { try lock() }
        // Keep-out restrictions (track @45, arc @56, fill @46) are not edited; a keep-out needs some stored.
        if object.primitive.pcbHeader?.keepout == true, value.primitive.pcbHeader?.keepout == false {
            let at: Int? = switch ref.kind { case .tracks: 45; case .arcs: 56; case .fills: 46; default: nil }
            guard let at, let raw = payload(ref, document), raw.count > at, raw[at] != 0 else {
                throw CommandError.refused(reason: "Keepout restrictions are not editable yet; the record stores none")
            }
        }
        // A box edit keeps the justification point on the board, as Altium does (`textFrameAnchor`); an X or Y typed in the same
        // edit wins.
        if edits["X"] == nil, edits["Y"] == nil, case let .text(o) = value.primitive, let old = o.frame, case var .text(t) = object.primitive, t.frame != nil {
            (t.x, t.y) = textFrameAnchor(t, from: old)
            object.primitive = .text(t)
        }
        try validate(object, original: value, ref: ref, edited: Set(edits.keys), board: document.board, c)
        value = object
    }

    /// The anchor (X, Y) of `t` after its box changed from `old` to `t.frame` (pcb-editing `#text-frame`): Altium 26.1.1 keeps the
    /// box's justification point J (5.1.5: left/centre/right x top/middle/bottom of the box, margin not counted; stored as the snap
    /// point @244/@248) and derives (X, Y) = J - the justification offset of the new box, mirrored in the text frame, then rotated
    /// (re-saves, within 0.0001 mil).
    static func textFrameAnchor(_ t: PcbText, from old: PcbText.Frame) -> (Int64, Int64) {
        guard let new = t.frame else { return (t.x, t.y) }
        func offset(_ f: PcbText.Frame) -> (Double, Double) {
            let j = Int(f.justification)
            guard (1...9).contains(j) else { return (0, 0) }
            return (Double((j - 1) / 3) / 2 * Double(f.width) * (t.mirrored ? -1 : 1), Double(2 - (j - 1) % 3) / 2 * Double(f.height))
        }
        let (a, b) = (offset(old), offset(new)), dx = a.0 - b.0, dy = a.1 - b.1
        let r = t.rotation * .pi / 180, cosine = cos(r), sine = sin(r)
        return (t.x + Int64((dx * cosine - dy * sine).rounded()), t.y + Int64((dx * sine + dy * cosine).rounded()))
    }

    /// Sizes typed must be positive (a via's hole within its land), a changed via span must be a drill pair of the board and a
    /// changed pad stack must be the pad's own.
    static func validate(_ object: LibraryObject, original: LibraryObject, ref: PrimitiveRef, edited: Set<String>, board: Board, _ c: LibraryPropertyContext) throws {
        let primitive = object.primitive
        if let layer = primitive.pcbHeader?.layer, layer != original.primitive.pcbHeader?.layer, !c.layers.contains(layer) {
            throw CommandError.invalidArgument("Layer: \(c.layerName(layer)) is not a layer a \(LibraryProperties.kind(.init(primitive)).lowercased()) can be placed on")
        }
        func positive(_ key: String, _ value: Int64) throws {
            if edited.contains(key), value <= 0 { throw CommandError.invalidArgument("\(key) must be greater than zero") }
        }
        switch primitive {
        case let .track(t): try positive("Width", t.width)
        case let .arc(a): try positive("Width", a.width); try positive("Radius", a.radius)
        case let .text(t):
            try positive("Height", t.height); try positive("Stroke width", t.strokeWidth)
            // A new box needs a size, edited in the same edit or already stored (`textBox`).
            if let f = t.frame, f.width <= 0 || f.height <= 0, case let .text(o) = original.primitive, o.frame == nil || edited.contains("Box width") || edited.contains("Box height") {
                throw CommandError.invalidArgument(o.frame == nil ? "Text box: Yes needs a Box width and Box height greater than zero (edit them, or they are stored as 0)" : "Box width and Box height must be greater than zero")
            }
        case let .pad(p):
            if !edited.isDisjoint(with: padSizes), [p.top, p.middle, p.bottom].contains(where: { $0.sizeX <= 0 || $0.sizeY <= 0 }) {
                throw CommandError.invalidArgument("Pad sizes must be greater than zero")
            }
            try positive("Hole size", p.holeSize)
            if case let .pad(o) = original.primitive { try padStack(p, object.stack, original: o, original.stack, edited: edited) }
            // A manual value at or below the sentinel selects CustomMaskShapes (@86/@90), which no edit writes.
            if let m = p.mask, case let .pad(o) = original.primitive, let n = o.mask,
               (m.solderMode == 2 && m.solder <= -999_989_999 && (m.solderMode, m.solder) != (n.solderMode, n.solder))
                || (m.pasteMode == 2 && m.paste <= -999_989_999 && (m.pasteMode, m.paste) != (n.pasteMode, n.paste)) {
                throw CommandError.refused(reason: "A manual mask expansion of -999989999 ticks or less selects custom mask shapes, which Swiftium does not write")
            }
            // Equal stacks load as one (`PcbImport.pads`): editing a shared one would change every pad that has it.
            // ponytail: refused; give the pad its own stack when the writer accepts a stack reassignment.
            // The stack column, not each pad's row (a row read per pad is ~50 ms on the TI board in Debug), whole pages through
            // buffers: a per-slot closure through `isLive` and the column subscript was ~8 ms per keystroke there (pcb-perf P3).
            if object.stack != original.stack, let index = p.stack {
                let stacks = board.pads.columns.stack, live = board.pads.live, own = Int(ref.slot)
                var shared = false
                for page in 0..<min(stacks.pages.count, live.pages.count) where !shared {
                    stacks.pages[page].withUnsafeBufferPointer { s in
                        live.pages[page].withUnsafeBufferPointer { v in
                            var i = 0
                            let n = min(s.count, v.count), base = page * Column<Bool>.pageSize
                            while i < n, !shared {
                                if let stack = s[i], stack == index, v[i], base + i != own { shared = true }
                                i += 1
                            }
                        }
                    }
                }
                if shared { throw CommandError.refused(reason: "Its per-layer stack is shared with other pads of the board (equal stacks are stored once), kept as stored") }
            }
        case let .via(v):
            try positive("Diameter", v.diameter); try positive("Hole size", v.holeSize)
            if !edited.isDisjoint(with: ["Diameter", "Hole size"]), v.holeSize > v.diameter { throw CommandError.invalidArgument("Hole size must not exceed the diameter") }
            guard !edited.isDisjoint(with: ["Start layer", "End layer"]) else { break }
            let copper = board.copperLayers, span = "\(c.layerName(v.startLayer)) to \(c.layerName(v.endLayer))"
            guard let top = copper.firstIndex(of: v.startLayer), let bottom = copper.firstIndex(of: v.endLayer), top < bottom else {
                throw CommandError.refused(reason: "Via span \(span): the start layer must be a copper layer above the end layer")
            }
            guard let pairs = board.layerStack.drillPairLayers else {
                throw CommandError.refused(reason: "Via span \(span): the board's drill pairs name layers Swiftium cannot read, so the span is kept as stored")
            }
            let paired = pairs.contains { ($0.low == v.startLayer && $0.high == v.endLayer) || ($0.low == v.endLayer && $0.high == v.startLayer) }
            // A board saving no drill pair drills through only.
            guard paired || (pairs.isEmpty && top == 0 && bottom == copper.count - 1) else {
                throw CommandError.refused(reason: "Via span \(span) is not a drill pair of this board")
            }
        default: break
        }
    }

    /// Hole shape, hole size, slot and stack mode edits (pcb-editing `#pad-hole-stack`): a slot at least as long as its hole. A pad
    /// with a per-layer block keeps its stack mode (Top-Middle-Bottom blocks store Top and Bottom Layer entries besides the
    /// whole-stack one, 16 of 16 in the corpus, which Swiftium does not write); a pad without one has no hole shape to edit.
    static func padStack(_ p: Pad, _ now: PadStack?, original o: Pad, _ before: PadStack?, edited: Set<String>) throws {
        if let now, now.holeShape == 2, !edited.isDisjoint(with: ["Hole shape", "Slot length", "Hole size"]), now.slotLength < p.holeSize {
            throw CommandError.invalidArgument("Slot length must be at least the hole size")
        }
        if before != nil, p.stackMode != o.stackMode {
            throw CommandError.refused(reason: "Stack mode: a pad with a per-layer block keeps its mode (Top-Middle-Bottom blocks store per-side entries Swiftium does not write yet)")
        }
    }

    /// A board text's box (pcb-editing `#text-frame`): `Text box` where the record stores the frame flag @230 (232 bytes
    /// or more), and while there is a box its width @124, height @128, justification @132 (5.1.5) and border margin @111 (margin mode
    /// @231 = 0; the offset @133 of offset mode is Likely, kept). `raw`: the opened record's sub-block 1, whose stored justification and
    /// margin a new box starts from (only @230, @124 and @128 change); its size must be given in the same edit (`validate`).
    static func textBox(_ t: PcbText, raw: Data?, _ c: LibraryPropertyContext) -> [LibraryProperties.Spec] {
        var b = LibraryProperties.Builder(c: c, current: t, read: { if case let .text(v) = $0.primitive { v } else { t } }, write: { $0.primitive = .text($1) })
        b.group = "Text Box"
        let raw = raw ?? Data(), n = raw.count
        func byte(_ at: Int) -> UInt8 { n > at ? raw[at] : 0 }
        let offsetMode = byte(231) != 0, margin = n >= 115 ? Int64(Int32(littleEndian: raw.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 111, as: Int32.self) })) : 0
        func stored(_ at: Int) -> Int64 { n >= at + 4 ? Int64(Int32(littleEndian: raw.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: Int32.self) })) : 0 }
        // A new box starts from the stored size, justification and margin: only @230 (and edited sizes) change.
        let start = PcbText.Frame(width: stored(124), height: stored(128), justification: n > 240 && byte(240) == 0 ? 3 : byte(132), margin: offsetMode ? 0 : margin)
        b.add("Text box", .flag, editable: n >= 232, reason: n >= 232 ? nil : "This text's record has no text box flag: kept as stored", get: { $0.frame == nil ? "No" : "Yes" }) { value, text in
            if text == "No" { value.frame = nil; return }
            if value.frame == nil { value.frame = start }
        }
        if t.frame == nil {
            // Without a box the stored size is listed; only `Text box` = Yes (earlier pass: then the box exists and these are the
            // other branch's specs) turns a box on, so a size edit here (no box, or `Text box` = No) refuses.
            guard n >= 232 else { return b.specs }
            for (key, at) in [("Box width", 124), ("Box height", 128)] {
                let c = c
                b.add(key, .length, get: { _ in PropertyFormat.length(stored(at), c.unit, locale: c.locale) }) { _, _ in
                    throw CommandError.refused(reason: "\(key): set Text box to Yes in the same edit to give this text a box (sizes are kept as stored while there is none)")
                }
            }
            return b.specs
        }
        b.length("Box width", \.box.width); b.length("Box height", \.box.height)
        let names = [3: "Bottom Left", 6: "Bottom Center", 9: "Bottom Right", 2: "Center Left", 5: "Center", 8: "Center Right", 1: "Top Left", 4: "Top Center", 7: "Top Right"]
        b.choice("Justification", [3, 6, 9, 2, 5, 8, 1, 4, 7].map { (names[$0]!, UInt8($0)) }, \.box.justification, other: { $0 == 0 ? "Manual" : "Unsupported justification" })
        b.length("Border margin", \.box.margin, editable: !offsetMode,
                 reason: offsetMode ? "The text is placed by its offset from the box edge (@133, offset mode), which Swiftium does not decode, kept as stored" : nil)
        return b.specs
    }

    /// An intermediate sum without overflow, then a corner within the records' 32-bit range.
    static func checked(_ result: (partialValue: Int64, overflow: Bool), _ key: String) throws -> Int64 {
        guard !result.overflow else { throw CommandError.invalidArgument("\(key): corner exceeds the PCB coordinate range") }
        return result.partialValue
    }
    static func coordinate(_ value: Int64, _ key: String) throws -> Int64 {
        guard Int32(exactly: value) != nil else { throw CommandError.invalidArgument("\(key): corner exceeds the PCB coordinate range") }
        return value
    }
}

/// Sets property fields (key to edit text, as `PcbProperties.fields` lists them) of one or several tracks, arcs, vias, fills, pads
/// or texts, of one or several components or dimensions, or of polygons (`PcbProperties.setPolygon`; a multi-selection: the same values on each;
/// components, dimensions, polygons and primitives are edited separately), then runs the writer check (`PcbConstraintArchive.patched`: one encode and verify) so a version it cannot save is
/// refused on every path that applies it (editing session, Properties preflight, a transaction straight on `ProjectSession.pcb(at:)`).
/// A component's X, Y or Rotation is `MoveComponent.moved` (its children follow; its refusals stand; the writer check above covers it).
public struct PcbPrimitiveEdit: Command, Equatable {
    public let objects: [ObjectRef]
    public let values: [String: String]
    public let unit: LengthUnit
    public let locale: Locale
    public init(_ object: ObjectRef, _ values: [String: String], unit: LengthUnit = .mil, locale: Locale = .current) {
        self.init([object], values, unit: unit, locale: locale)
    }
    public init(_ objects: [ObjectRef], _ values: [String: String], unit: LengthUnit = .mil, locale: Locale = .current) {
        self.objects = objects; self.values = values; self.unit = unit; self.locale = locale
    }
    public func apply(to document: PcbDocument) throws(CommandError) -> PcbDocument {
        guard !objects.isEmpty, !values.isEmpty else { throw .invalidArgument("No changes supplied") }
        var result = document, changed = false
        let lookup = PcbProperties.Lookup(document.board, unit: unit, locale: locale)
        func guarded(_ body: () throws -> Void) throws(CommandError) {
            do { try body() } catch let error as CommandError { throw error } catch { throw .invalidArgument(String(describing: error)) }
        }
        let components = objects.compactMap { object -> ComponentID? in if case let .component(id) = object { id } else { nil } }
        guard components.isEmpty || components.count == objects.count else { throw .invalidArgument("Edit components and primitives separately") }
        let polygons = objects.compactMap { object -> PolygonID? in if case let .polygon(id) = object { id } else { nil } }
        guard polygons.isEmpty || polygons.count == objects.count else { throw .invalidArgument("Edit polygons and other objects separately") }
        guard polygons.count < 2 || values["Pour order"] == nil else { throw .invalidArgument("Pour order: set one polygon at a time") }
        for id in polygons {
            guard id.document == document.board.document else { throw .invalidArgument("\(id) is not a polygon of this board") }
            try guarded { if try PcbProperties.setPolygon(values, id, document: document, in: &result.board, lookup) { changed = true } }
        }
        for id in components {
            guard id.document == document.board.document, let row = result.board.components[id] else { throw .invalidArgument("\(id) is not a component of this board") }
            var next = row
            try guarded { try PcbProperties.set(values, in: &next, id, document: document, lookup) }
            // Without `MoveComponent`'s own writer run: the check below is the edit's one writer run (DF-226).
            if let move = PcbProperties.move(id, from: row, to: next, rotationGiven: values["Rotation"] != nil) {
                try guarded { result = try PcbProperties.unlocking(id, to: next, in: result) }
                result = try move.moved(result); changed = true
            }
            guard var moved = result.board.components[id], moved.nameVisible != next.nameVisible || moved.commentVisible != next.commentVisible
                    || moved.locked != next.locked || moved.primitivesLocked != next.primitivesLocked || moved.kind != next.kind else { continue }
            moved.nameVisible = next.nameVisible; moved.commentVisible = next.commentVisible; moved.kind = next.kind
            moved.locked = next.locked; moved.primitivesLocked = next.primitivesLocked
            try result.board.components.update(id, to: moved)
            changed = true
        }
        let dimensions = objects.compactMap { object -> DimensionID? in if case let .dimension(id) = object { id } else { nil } }
        guard dimensions.isEmpty || dimensions.count == objects.count else { throw .invalidArgument("Edit dimensions and other objects separately") }
        for id in dimensions {
            guard id.document == document.board.document else { throw .invalidArgument("\(id) is not a dimension of this board") }
            try guarded { if try PcbProperties.setDimension(values, id.slot, in: &result.board, lookup.c) { changed = true } }
        }
        for object in objects where components.isEmpty && dimensions.isEmpty && polygons.isEmpty {
            guard case let .primitive(id, ref) = object, id == document.board.document else { throw .invalidArgument("\(object) is not a primitive of this board") }
            if ref.kind == .regions {
                try guarded { if try PcbProperties.setRegion(values, ref.slot, document: document, in: &result.board, lookup) { changed = true } }
                continue
            }
            guard var value = PcbProperties.libraryObject(ref, in: result.board) else { throw .invalidArgument("No track, arc, via, fill, pad or text \(ref) on this board") }
            let original = value
            // Each object reads the version's stored row (ownership, mask tables), as a single edit does.
            try guarded { try PcbProperties.set(values, in: &value, ref: ref, document: document, lookup) }
            guard value != original else { continue }
            try PcbProperties.store(value, ref, in: &result.board)
            changed = true
        }
        guard changed else { return result }
        do { try PcbConstraintArchive.checked(result) } catch { throw .refused(reason: "The PCB writer cannot save this edit: \(error)") }
        return result
    }
}

extension LibraryPrimitive {
    /// The header of a board track, arc, via, fill, pad or text.
    var pcbHeader: PrimitiveHeader? {
        switch self {
        case let .track(r): r.header
        case let .arc(r): r.header
        case let .via(r): r.header
        case let .fill(r): r.header
        case let .pad(r): r.header
        case let .text(r): r.header
        default: nil
        }
    }
    var pcbNet: NetID? {
        get { pcbHeader?.net }
        set {
            switch self {
            case var .track(r): r.header.net = newValue; self = .track(r)
            case var .arc(r): r.header.net = newValue; self = .arc(r)
            case var .via(r): r.header.net = newValue; self = .via(r)
            case var .fill(r): r.header.net = newValue; self = .fill(r)
            case var .pad(r): r.header.net = newValue; self = .pad(r)
            default: break
            }
        }
    }
}

extension PcbText {
    /// The text box being edited (`PcbProperties.textBox` lists Box width / Box height also without one (the stored size)).
    fileprivate var box: Frame {
        get { frame ?? .init(width: 0, height: 0, justification: 3) }
        set { frame = newValue }
    }
}

extension Fill {
    /// One axis as stored; either corner may be the lower.
    fileprivate func corners(_ x: Bool) -> (Int64, Int64) { x ? (x1, x2) : (y1, y2) }
    fileprivate mutating func setCorners(_ x: Bool, _ a: Int64, _ b: Int64) { if x { x1 = a; x2 = b } else { y1 = a; y2 = b } }
}
