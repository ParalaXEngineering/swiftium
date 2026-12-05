import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived

/// A lightweight text index shared by net and component probes. It never assembles Find Similar's property schema.
public enum ProbeSearch {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case text, designator, comment, parameter, netLabel, port, powerPort, pad, net
    }
    public struct Query: Equatable, Sendable {
        public var text: String
        public var kinds: Set<Kind>
        public var matchCase: Bool
        public var wholeWord: Bool
        public init(text: String, kinds: Set<Kind> = Set(Kind.allCases), matchCase: Bool = false, wholeWord: Bool = false) {
            self.text = text; self.kinds = kinds; self.matchCase = matchCase; self.wholeWord = wholeWord
        }
    }
    public enum Error: Swift.Error, Equatable, Sendable, CustomStringConvertible {
        case staleSnapshot
        case changedInput(String)
        public var description: String {
            switch self {
            case .staleSnapshot: "The design changed; wait for the current matches."
            case .changedInput(let path): "\(path) changed on disk."
            }
        }
    }
    public struct Value: Codable, Sendable {
        public let kind: Kind
        public let text: String
    }
    public struct Entry: Sendable {
        public let object: SceneIdentity
        public let instance: Int?
        public let instancePath: String?
        public let sheet: String?
        public let layers: [PcbLayer]
        public let side: PcbLayer?
        public let bounds: BoundingBox
        public let values: [Value]
    }
    public struct Match: Codable, Sendable {
        public let object: SceneIdentity
        public let bounds: BoundingBox
        public let kinds: [Kind]
    }
    public struct TileMatches: Codable, Sendable {
        public let id: String
        public let count: Int
        public let matches: [Match]
    }
    public struct Elsewhere: Codable, Sendable {
        public let name: String
        public let instance: Int?
        public let copy: String?
        public let layer: PcbLayer?
        public let count: Int
        public let matches: [Match]
    }
    public struct Result: Codable, Sendable {
        /// Component or primitive matches, not string occurrences. Each counts once here, even across several tiles.
        public let total: Int
        public let perKind: [String: Int]
        public let tiles: [TileMatches]
        public let elsewhere: [Elsewhere]
    }
    public struct Index: Sendable {
        public let snapshot: CompiledSnapshot.ID
        public let entries: [Entry]
        private struct Term: Sendable {
            let text: String
            let ascii: [UInt8]?
            let uses: [(entry: Int, kind: Kind)]
        }
        private let terms: [Term]
        private let layerNames: [PcbLayer: String]
        private let instanceNames: [String]

        /// Build once per compile, on a worker. Sources must be the current documents matching the snapshot's inputs.
        init(snapshot: CompiledSnapshot, sheets: [String: Schematic], board: Board?) throws {
            try Task.checkCancellation()
            self.snapshot = snapshot.id
            let compiled = snapshot.compiled
            var entries: [Entry] = []
            var sheetEntries: [String: (drawing: Schematic, values: [(SchematicNodeID, Value)])] = [:]
            for input in snapshot.sheets {
                try Task.checkCancellation()
                guard let sheet = sheets[input.path], sheet.document == input.document else { throw Error.changedInput(input.path) }
                // Build only searchable drawing records; keep ownership and the font table in the source nodes.
                var drawing = sheet
                drawing.drawingOrder = sheet.drawingOrder.filter { sheet.nodes[$0]?.projectText != nil || sheet.nodes[$0]?.record == .sheet }
                var values: [(SchematicNodeID, Value)] = []
                for id in sheet.drawingOrder {
                    try Task.checkCancellation()
                    guard let node = sheet.nodes[id], let (kind, _, text) = node.projectText else { continue }
                    values.append((id, .init(kind: Kind(rawValue: kind.rawValue)!, text: text)))
                }
                sheetEntries[input.path] = (drawing, values)
            }
            for (i, instance) in compiled.instances.enumerated() {
                try Task.checkCancellation()
                let sheetIndex = compiled.graph.sheetOf[i]
                guard snapshot.sheets.indices.contains(sheetIndex),
                      let source = sheetEntries[snapshot.sheets[sheetIndex].path] else { throw Error.changedInput(instance.sheet) }
                let parts = compiled.components.filter { $0.instance == i }, drawing = source.drawing
                let appearance = compiled.variant.map { name in
                    SchematicVariantAppearance(name: name, notFittedUniqueIDs: Set(parts.filter { !$0.fitted }.compactMap { drawing.nodes[$0.id]?.uniqueID }),
                        alternateUniqueIDs: Set(parts.filter { $0.alternate != nil }.compactMap { drawing.nodes[$0.id]?.uniqueID }),
                        parameters: compiled.schematicVariantParameters(sheet: instance.sheet, copy: instance.path))
                }
                let scene = SchematicSceneBuilder.build(drawing, text: compiled.schematicText(instance: i), sourceName: instance.sheet,
                    variant: appearance, designators: Dictionary(uniqueKeysWithValues: parts.map { ($0.id, $0.reference) }), excludingSheet: true)
                var boxes: [SchematicNodeID: BoundingBox] = [:]
                for object in scene.objects {
                    guard let id = object.identity.schematic else { continue }
                    let corners: [ScenePoint]
                    if case let .text(text) = object.geometry {
                        let b = text.hitBounds()
                        corners = b.isEmpty ? [] : [.init(x: b.minX, y: b.minY), .init(x: b.maxX, y: b.maxY)]
                    } else { corners = object.geometry.boundsCorners(textAdvance: 0.62) }
                    for p in corners {
                        boxes[id, default: .empty].formUnion(.init(minX: Int64(p.x.rounded(.down)), minY: Int64(p.y.rounded(.down)),
                                                                  maxX: Int64(p.x.rounded(.up)), maxY: Int64(p.y.rounded(.up))))
                    }
                }
                for (id, value) in source.values {
                    try Task.checkCancellation()
                    guard let node = drawing.nodes[id] else { continue }
                    // ponytail: hidden or inactive text has only its source anchor; visible text uses drawing bounds.
                    let box = boxes[id] ?? .init(minX: node.location.x, minY: node.location.y, maxX: node.location.x, maxY: node.location.y)
                    entries.append(.init(object: .schematic(id), instance: i, instancePath: instance.path, sheet: instance.sheet,
                                         layers: [], side: nil, bounds: box, values: [value]))
                }
            }
            var names: [PcbLayer: String] = [:]
            if let input = snapshot.pcb {
                guard let board, board.document == input.document else { throw Error.changedInput(input.path) }
                let copper = board.copperLayers
                for id in board.layers.ids { if let layer = board.layers[id] { names[layer.layer] = layer.name } }
                var components: [UInt32: Component] = [:], componentValues: [UInt32: [Value]] = [:]
                let comments = TextResolver().componentComments(in: board)
                var rawComments = board.componentParameters.compactMapValues { parameters in
                    parameters.first { $0.key.caseInsensitiveCompare("Comment") == .orderedSame }?.value
                }
                for id in board.texts.ids {
                    guard let text = board.texts[id], let owner = text.header.component, board.components[owner] != nil, text.isComment,
                          rawComments[owner.slot] == nil, text.text.caseInsensitiveCompare(".Comment") != .orderedSame else { continue }
                    rawComments[owner.slot] = text.text
                }
                for id in board.components.ids {
                    guard let component = board.components[id] else { continue }
                    components[id.slot] = component
                    // PCB component search uses designator kind for its reference, comment and footprint artwork.
                    let comment = comments[id.slot] ?? ""
                    componentValues[id.slot] = [component.designator, rawComments[id.slot] ?? "", comment, component.pattern].filter { !$0.isEmpty }.map { .init(kind: .designator, text: $0) }
                }
                var artwork: [UInt32: (object: SceneIdentity, bounds: BoundingBox, layers: Set<PcbLayer>)] = [:]
                var nets: [UInt32: String] = [:]
                for id in board.nets.ids { nets[id.slot] = board.nets[id]?.name }
                for (k, (_, table)) in board.primitiveTables.enumerated() {
                    let kind = PrimitiveKind(rawValue: UInt8(k))!, header = table.header, bounds = PrimitiveBounds.reader(kind, of: board)
                    for s in 0..<table.slotCount where table.isLive(s) {
                        try Task.checkCancellation()
                        let component = components[header.component[s]], layer = header.layer[s]
                        var values: [Value] = []
                        if let component, kind == .pads, let pad = ID<Pad>(board.document, UInt32(s)).flatMap({ board.pads[$0] }) {
                            values.append(.init(kind: .pad, text: component.designator + "." + pad.designator))
                        }
                        var net = header.net[s]
                        if net == .max, header.polygon[s] != .max, Int(header.polygon[s]) < board.polygons.columns.net.count { net = board.polygons.columns.net[Int(header.polygon[s])] }
                        if let name = nets[net] { values.append(.init(kind: .net, text: name)) }
                        let layers: [PcbLayer]
                        if kind == .vias, let a = copper.firstIndex(of: board.vias.columns.startLayer[s]), let b = copper.firstIndex(of: board.vias.columns.endLayer[s]) {
                            layers = Array(copper[min(a, b)...max(a, b)])
                        } else { layers = kind == .pads && layer == PCBViewState.multiLayer ? copper : [layer] }
                        let object = SceneIdentity.pcb(PrimitiveRef(kind, UInt32(s))), box = bounds(s)
                        if component != nil {
                            let slot = header.component[s]
                            if artwork[slot] == nil { artwork[slot] = (object, .empty, []) }
                            artwork[slot]!.bounds.formUnion(box)
                            artwork[slot]!.layers.formUnion(layers.isEmpty ? [layer] : layers)
                        }
                        guard !values.isEmpty else { continue }
                        entries.append(.init(object: object, instance: nil, instancePath: nil, sheet: nil,
                                             layers: layers.isEmpty ? [layer] : layers, side: component?.layer, bounds: box, values: values))
                    }
                }
                // ponytail: components without artwork have no scene identity; owned artwork supplies one representative and full bounds.
                for slot in artwork.keys.sorted() {
                    let item = artwork[slot]!, values = componentValues[slot] ?? []
                    guard !values.isEmpty else { continue }
                    entries.append(.init(object: item.object, instance: nil, instancePath: nil, sheet: nil,
                        layers: item.layers.sorted { $0.rawValue < $1.rawValue }, side: components[slot]?.layer, bounds: item.bounds, values: values))
                }
            }
            var terms: [Data: [(entry: Int, kind: Kind)]] = [:]
            for (i, entry) in entries.enumerated() {
                try Task.checkCancellation()
                // Find uses literal matching; canonically equivalent Unicode strings must stay separate.
                for value in entry.values { terms[Data(value.text.utf8), default: []].append((i, value.kind)) }
            }
            self.entries = entries
            self.terms = terms.map { bytes, uses in
                let text = String(decoding: bytes, as: UTF8.self)
                return .init(text: text, ascii: Self.ascii(text), uses: uses)
            }
            layerNames = names
            instanceNames = compiled.instances.map { $0.sheet + ($0.channel.map { " (\(CompiledProject.alpha($0)))" } ?? "") }
        }

        private static func ascii(_ text: String) -> [UInt8]? {
            let bytes = Array(text.utf8)
            guard bytes.allSatisfy({ $0 < 128 }) else { return nil }
            return bytes.map { (65...90).contains($0) ? $0 + 32 : $0 }
        }

        private static func contains(_ bytes: [UInt8], _ needle: [UInt8]) -> Bool {
            guard !needle.isEmpty, bytes.count >= needle.count else { return false }
            for start in 0...(bytes.count - needle.count) where bytes[start] == needle[0] {
                var i = 1
                while i < needle.count, bytes[start + i] == needle[i] { i += 1 }
                if i == needle.count { return true }
            }
            return false
        }

        /// Generation is mandatory: instance indices and primitive references never cross compile identities.
        public func matches(_ query: Query, tiles: [NetProbe.Tile], snapshot: CompiledSnapshot.ID) throws -> Result {
            guard snapshot == self.snapshot else { throw Error.staleSnapshot }
            try Task.checkCancellation()
            var options = ProjectFindOptions(text: query.text)
            options.matchCase = query.matchCase; options.wholeWord = query.wholeWord
            var perTile = Array(repeating: [Match](), count: tiles.count), total = 0, counts: [String: Int] = [:]
            var elsewhere: [String: (entry: Entry, layer: PcbLayer?, matches: [Match])] = [:], order: [String] = []
            var sheetTiles: [Int: [Int]] = [:], layerTiles: [PcbLayer: [Int]] = [:], sideTiles: [PcbLayer: [Int]] = [:]
            for (i, tile) in tiles.enumerated() {
                if tile.kind == .sheet, let instance = tile.instance { sheetTiles[instance, default: []].append(i) }
                else if let side = tile.side { sideTiles[side, default: []].append(i) }
                else if let layer = tile.layer { layerTiles[layer, default: []].append(i) }
            }
            let kindOrder = Kind.allCases.sorted { $0.rawValue < $1.rawValue }
            let bits = Dictionary(uniqueKeysWithValues: kindOrder.enumerated().map { ($0.element, UInt16(1) << $0.offset) })
            var matched: [Int: UInt16] = [:], matchedKinds: [UInt16: [Kind]] = [:]
            let needle = Self.ascii(query.text)
            for term in terms {
                try Task.checkCancellation()
                // ASCII-only prefilter; Unicode, case and word boundaries still use Find's exact matcher.
                if let needle, let bytes = term.ascii, !Self.contains(bytes, needle) { continue }
                guard term.uses.contains(where: { query.kinds.contains($0.kind) }), !options.ranges(in: term.text, firstOnly: true).isEmpty else { continue }
                for use in term.uses where query.kinds.contains(use.kind) { matched[use.entry, default: 0] |= bits[use.kind]! }
            }
            for i in matched.keys.sorted() {
                try Task.checkCancellation()
                let entry = entries[i], mask = matched[i]!
                let kinds: [Kind] = matchedKinds[mask] ?? kindOrder.filter { mask & bits[$0]! != 0 }
                matchedKinds[mask] = kinds
                let match = Match(object: entry.object, bounds: entry.bounds, kinds: kinds)
                total += 1
                for kind in kinds { counts[kind.rawValue, default: 0] += 1 }
                let destinations: [Int]
                if let instance = entry.instance {
                    destinations = (sheetTiles[instance] ?? []).filter { tiles[$0].copy == nil || tiles[$0].copy == entry.instancePath }
                } else {
                    destinations = Array(Set(entry.layers.flatMap { layerTiles[$0] ?? [] } + (entry.side.flatMap { sideTiles[$0] } ?? [])))
                }
                for i in destinations { perTile[i].append(match) }
                if destinations.isEmpty {
                    for layer in entry.instance == nil ? entry.layers.map(Optional.some) : [nil] {
                        let key = entry.instance.map { "sheet:\($0)" } ?? "layer:\(layer!.rawValue)"
                        if elsewhere[key] == nil { order.append(key); elsewhere[key] = (entry, layer, []) }
                        elsewhere[key]!.matches.append(match)
                    }
                }
            }
            return .init(total: total, perKind: counts,
                         tiles: tiles.indices.map { .init(id: tiles[$0].id, count: perTile[$0].count, matches: perTile[$0]) },
                         elsewhere: order.map { key in
                let group = elsewhere[key]!, entry = group.entry
                let name = entry.instance.map { instanceNames[$0] } ?? group.layer.map { layerNames[$0] ?? "0x" + String($0.rawValue, radix: 16, uppercase: true) } ?? "PCB"
                return .init(name: name, instance: entry.instance, copy: entry.instancePath, layer: group.layer,
                             count: group.matches.count, matches: group.matches)
            })
        }
    }
}

extension ProjectSession {
    /// Cached per compiled snapshot; current session documents include unsaved edits. Work runs in the shared worker cache.
    public func probeSearchIndex(for snapshot: CompiledSnapshot) async throws -> ProbeSearch.Index {
        try Task.checkCancellation()
        if let lost = references.first(where: { $0.kind == "schdoc" && $0.status != .found }) { throw ProbeSearch.Error.changedInput(lost.path) }
        let built = try await derived(DerivedKey<ProbeSearch.Index>("ProbeSearch"), [snapshot.id.description]) { [self] in
            var sheets: [String: Schematic] = [:]
            for input in snapshot.sheets {
                try Task.checkCancellation()
                let version = try await sheetEditor(at: input.path).current
                guard version.token == input.version else { throw ProbeSearch.Error.changedInput(input.path) }
                sheets[input.path] = version.document.schematic
            }
            var board: Board?
            if let input = snapshot.pcb {
                let version = try await pcb(at: input.path).current
                guard version.token == input.version else { throw ProbeSearch.Error.changedInput(input.path) }
                board = version.document.board
            }
            return try ProbeSearch.Index(snapshot: snapshot, sheets: sheets, board: board)
        }
        try Task.checkCancellation()
        guard built.value.snapshot == snapshot.id, try await self.snapshot(variant: snapshot.variant).id == snapshot.id else { throw ProbeSearch.Error.staleSnapshot }
        return built.value
    }
}
