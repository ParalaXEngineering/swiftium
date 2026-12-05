import Foundation
import SwiftiumModel

/// Where one net appears (Net Probe): one tile per sheet instance and one per copper layer, each with the bounds to frame
/// and the objects to highlight. Read straight from the compiled project; nothing is recomputed.
public struct NetProbe: Codable, Sendable {
    public struct Tile: Codable, Sendable, Identifiable {
        public enum Kind: String, Codable, Sendable { case sheet, layer }
        public var kind: Kind
        /// `sheet:<instance>` or `layer:<raw layer ID>`.
        public var id: String
        /// The sheet's file name (with its channel letter) or the layer name.
        public var title: String
        /// Pins on the sheet instance, primitives on the layer.
        public var members: Int
        /// Schematic units on a sheet, ticks on a layer (both 10,000 per mil).
        public var bounds: BoundingBox
        public var sheet: String?
        /// The sheet instance (an index valid for the compile that made this probe; `CompiledSnapshot`).
        public var instance: Int?
        /// The channel copy's unique-ID path (`SheetInstance.path`) when the instance is one: names it in any compile.
        public var copy: String?
        public var layer: PcbLayer?
        /// Component tiles frame a placement side and highlight owned artwork across its layers.
        public var side: PcbLayer?
        public var schematicObjects: [SchematicNodeID] = []
        public var pcbObjects: [PrimitiveRef] = []
        /// A plane layer's negative plane copper of the net: its split-plane outlines (`PCBSide.Layer.planes`).
        public var planes: [[ScenePoint]] = []
        enum CodingKeys: String, CodingKey { case kind, id, title, members, bounds, sheet, instance, copy, layer, side }
        /// The scene objects to highlight.
        public var identities: Set<SceneIdentity> { Set(schematicObjects.map(SceneIdentity.schematic) + pcbObjects.map(SceneIdentity.pcb)) }
    }
    public var net: String
    /// The net highlight key of a single-net probe (`CompiledProject.netName`), distinct from `net` when names repeat.
    public var key = ""
    public var pcbNets: [String]
    /// Other names joined into the net (net labels, ports, sheet entries, power ports), natural order.
    /// Component probes retain shared comment/footprint values here for existing callers; use the explicit arrays below.
    public var aliases: [String]
    public var pins: Int
    public var tiles: [Tile]
    /// A bus or harness probe: its member nets (natural order); empty for a single net.
    public var members: [String] = []
    /// The bus or harness name when `probe(group:)` made this probe (its own lines can be coloured); nil for a net, a net
    /// class or pair, or several copies' nets.
    public var group: String?
    /// Physical designators of a component probe, in natural order; empty for net probes.
    public var components: [String] = []
    /// Distinct nonempty values from schematic and PCB placements, in natural order; empty for net probes.
    public var comments: [String] = []
    public var footprints: [String] = []
    /// The members' net highlight keys (`CompiledProject.netKey`), distinct even when names repeat.
    public var memberKeys: [String] = []
    public var sheets: Int { tiles.count { $0.kind == .sheet } }
    public var layers: Int { tiles.count { $0.kind == .layer } }

    /// A tile image's cache key: its scene (version and variant), net, tile and pixel size. A bus or harness and a net of
    /// the same name, or two same-named sheet-local nets, highlight different objects: the key carries the highlight key or
    /// members.
    public func tileKey(scene: String, tile: String, width: Int, height: Int) -> String {
        let members = memberKeys.isEmpty ? "net:" + key : "group:" + memberKeys.joined(separator: ",")
        return "\(scene)|\(net)|\(members)|\(tile)|\(width)x\(height)"
    }
}

extension CompiledProject {
    /// The probe of a net by name: a compiled net (exact, then case-insensitive), else a net whose PCB net has the name,
    /// else a PCB-only net. Copper tiles merge every PCB net the members' pads are on. Nil when nothing has the name.
    public func probe(net name: String) -> NetProbe? {
        let (k, pcbNames) = resolve(name)
        guard var result = probe(k.map { nets[$0] }, pcbNames: pcbNames, name: name) else { return nil }
        result.key = k.map(netKey) ?? result.net
        return result
    }

    private func probe(_ net: Net?, pcbNames: Set<String>, name: String) -> NetProbe? {
        func same(_ a: String) -> Bool { a.caseInsensitiveCompare(name) == .orderedSame }
        guard net != nil || !pcbNames.isEmpty else { return nil }
        var tiles: [NetProbe.Tile] = net?.sheets.map { span in
            let instance = instances[span.instance]
            return .init(kind: .sheet, id: "sheet:\(span.instance)", title: instance.sheet + (instance.channel.map { " (\(Self.alpha($0)))" } ?? ""),
                         members: span.pins, bounds: span.bounds, sheet: instance.sheet, instance: span.instance,
                         copy: instance.channel == nil ? nil : instance.path, schematicObjects: span.objects)
        }.sorted { $0.title == $1.title ? $0.instance! < $1.instance! : Self.natural($0.title, $1.title) } ?? []
        var copper: [PcbLayer: NetProbe.Tile] = [:], order: [PcbLayer] = []
        let pcbNets = (pcb?.nets ?? []).filter { pcbNames.contains($0.name.uppercased()) }
        // A layer the net only passes through with vias and multi-layer pads gets no tile, unless no layer has more.
        let routed = pcbNets.contains { $0.layers.contains { $0.copper && !$0.spanOnly } }
        for pcbNet in pcbNets {
            for l in pcbNet.layers where l.copper && (!routed || !l.spanOnly) {
                if copper[l.layer] == nil {
                    order.append(l.layer)
                    copper[l.layer] = .init(kind: .layer, id: "layer:\(l.layer.rawValue)", title: l.name, members: 0, bounds: .empty, layer: l.layer)
                }
                copper[l.layer]!.members += l.primitives.count
                copper[l.layer]!.bounds.formUnion(l.bounds)
                copper[l.layer]!.pcbObjects += l.primitives
                copper[l.layer]!.planes += l.planes
            }
        }
        tiles += order.map { copper[$0]! }
        let title = net?.name ?? pcb?.nets.first { same($0.name) }?.name ?? name
        let aliases = Set((net?.namers ?? []).filter(\.names).map(\.name)).subtracting([title, ""]).sorted(by: Self.natural)
        return .init(net: title, pcbNets: pcbNames.isEmpty ? [] : (net?.pcbNets ?? [title]), aliases: aliases, pins: net?.members.count ?? 0, tiles: tiles)
    }

    /// The probe of a bus or harness (as the sidebar names it): every member net's tiles merged per sheet instance and copper
    /// layer, so each tile highlights all members. Nil when the name is no known bus or harness with members.
    public func probe(group name: String) -> NetProbe? {
        guard var p = probe(members: groups[name.uppercased()] ?? [], named: name) else { return nil }
        p.group = name
        return p
    }

    /// The probe of a PCB net class or differential pair: its member nets (each resolved as `probe(net:)` does) merged like a
    /// bus. Nil when no member is a compiled net.
    /// True when `name` is a compiled net (as `probe(net:)` resolves it).
    public func hasNet(named name: String) -> Bool { resolve(name).0 != nil }

    public func probe(nets names: [String], named name: String) -> NetProbe? {
        probe(members: Array(Set(names.compactMap { resolve($0).0 })).sorted(), named: name)
    }

    /// The probe of a clicked object's net on a sheet (by file name): on one channel copy (`instance`, a copy tab), else on
    /// every instance of the sheet (its file tab): one net when they share it, else each copy's net merged like a bus.
    public func probe(object: SchematicNodeID, sheet: String, instance: Int? = nil) -> NetProbe? {
        let keys = Set(instances.indices.filter { on($0, sheet: sheet, instance: instance) }.compactMap { netByObject[$0]?[object] }).sorted()
        guard let first = keys.first else { return nil }
        return keys.count == 1 ? probe(net: netKey(first)) : probe(members: keys, named: keys.map { nets[$0].name }.joined(separator: ", "))
    }

    /// Several nets probed as one: every member's tiles merged per sheet instance and copper layer.
    private func probe(members keys: [Int], named name: String) -> NetProbe? {
        let members = keys.compactMap { k in
            probe(nets[k], pcbNames: Set(nets[k].pcbNets.map { $0.uppercased() }), name: nets[k].name).map { (k, $0) }
        }
        let probes = members.map(\.1)
        guard !probes.isEmpty else { return nil }
        var tiles: [NetProbe.Tile] = [], index: [String: Int] = [:]
        for tile in probes.flatMap(\.tiles) {
            guard let i = index[tile.id] else { index[tile.id] = tiles.count; tiles.append(tile); continue }
            tiles[i].members += tile.members; tiles[i].bounds.formUnion(tile.bounds)
            tiles[i].schematicObjects += tile.schematicObjects; tiles[i].pcbObjects += tile.pcbObjects; tiles[i].planes += tile.planes
        }
        tiles.sort { $0.kind != $1.kind ? $0.kind == .sheet : $0.kind == .sheet ? Self.natural($0.title, $1.title) : false }
        return .init(net: name, pcbNets: Array(Set(probes.flatMap(\.pcbNets))).sorted(by: Self.natural), aliases: [],
                     pins: probes.reduce(0) { $0 + $1.pins }, tiles: tiles, members: probes.map(\.net), memberKeys: members.map { netKey($0.0) })
    }

    /// A net's key (highlight, probe, colour overrides): its name, `\u{1F}`, then the identity of its first pin, else of its
    /// first namer as that net's member: instance path, sheet file, the object's document incarnation and slot, and for a
    /// namer the member name it joins as (`\SYM|Ch.SchDoc|7.41|SPI.MOSI`: one port names every harness member). No index and
    /// no designator: a key from one compile resolves in a later one (`netName`) to the net holding that object, whatever the
    /// order of the nets, a renumbered pin or a name another net now shares; a document read again from other bytes (a new
    /// `DocumentID`) resolves none of its old keys. The incarnation is process-local, like `SchematicNodeID`.
    public func netKey(_ k: Int) -> String { nets[k].name + "\u{1F}" + anchor(k) }

    private func anchor(_ k: Int) -> String {
        func object(_ instance: Int, _ id: SchematicNodeID) -> String { "\(instances[instance].path)|\(instances[instance].sheet)|\(id.document.rawValue).\(id.slot)" }
        if let pin = nets[k].members.first { return object(components[pin.component].instance, pin.id) }
        return nets[k].namers.first.map { object($0.instance, $0.id) + "|" + $0.name } ?? ""
    }

    /// The net holding the object a key's identity names: a pin of its members, else a namer joining it under that member
    /// name; nil when no instance has it (or the document was read again from other bytes).
    private func net(identity: Substring) -> Int? {
        let parts = identity.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count >= 3, let dot = parts[2].firstIndex(of: "."), let document = UInt32(parts[2][..<dot]),
              let slot = UInt32(parts[2][parts[2].index(after: dot)...]) else { return nil }
        let member = parts.count == 4 ? String(parts[3]) : nil
        for i in instances.indices where instances[i].path == parts[0] && instances[i].sheet.caseInsensitiveCompare(parts[1]) == .orderedSame {
            guard let objects = netByObject[i], let id = objects.keys.first.flatMap({ $0.document.rawValue == document ? SchematicNodeID($0.document, slot) : nil })
            else { continue }
            if let member {
                if let k = nets.indices.first(where: { nets[$0].namers.contains { $0.instance == i && $0.id == id && $0.name == member } }) { return k }
            } else if let k = objects[id], nets[k].members.contains(where: { $0.id == id && components[$0.component].instance == i }) { return k }
        }
        return nil
    }

    /// The compiled net (index) and the upper-cased PCB net names a name or `netKey` stands for, as `probe(net:)` resolves it:
    /// a key by its identity only, a bare name by name (exact, case-insensitive, then a member's PCB net).
    private func resolve(_ name: String) -> (net: Int?, pcbNames: Set<String>) {
        func same(_ a: String) -> Bool { a.caseInsensitiveCompare(name) == .orderedSame }
        let k: Int?
        if let separator = name.firstIndex(of: "\u{1F}") { k = net(identity: name[name.index(after: separator)...]) }
        else { k = nets.firstIndex { $0.name == name } ?? nets.firstIndex { same($0.name) } ?? nets.firstIndex { $0.pcbNets.contains(where: same) } }
        return (k, Set((k.map { nets[$0].pcbNets } ?? (pcb?.nets.first { same($0.name) }.map { [$0.name] } ?? [])).map { $0.uppercased() }))
    }

    /// The key `probe(net:)`'s net is highlighted by (`netKey` of the compiled net, else the PCB net's name); nil when nothing
    /// has the name.
    public func netName(_ name: String) -> String? {
        let (k, pcbNames) = resolve(name)
        return k.map(netKey) ?? pcb?.nets.first { pcbNames.contains($0.name.uppercased()) }?.name
    }

    /// Net highlight: the net's objects (wires, junctions, pins, namers) on a sheet by file name: on one channel copy
    /// (`instance`), else on every instance.
    public func objects(ofNet name: String, onSheet sheet: String, instance: Int? = nil) -> Set<SchematicNodeID> {
        guard let net = resolve(name).net.map({ nets[$0] }) else { return [] }
        return Set(net.sheets.filter { on($0.instance, sheet: sheet, instance: instance) }.flatMap(\.objects))
    }

    /// The bus or harness lines, junctions and namers named `name` (case-insensitive) on a sheet by file name: on one channel
    /// copy (`instance`), else on every instance. Like `objects(ofNet:)`, for a group.
    // ponytail: a bus named differently on another sheet is a different group, as the sidebar lists it.
    public func objects(ofGroup name: String, onSheet sheet: String, instance: Int? = nil) -> Set<SchematicNodeID> {
        let upper = name.uppercased()
        return Set(instances.indices.filter { on($0, sheet: sheet, instance: instance) }.flatMap { i in
            (groupByObject[i] ?? [:]).filter { $0.value.uppercased() == upper }.keys
        })
    }

    /// Net highlight: the upper-cased PCB net names a net stands for (its compiled PCB nets, else a PCB net of that name). The
    /// compiled (main) board uses only that; another board (`compiledBoard` false) falls back to the name when there is no mapping.
    /// Viewers match their scene objects' nets against it on every layer, whatever is shown.
    public func pcbNetNames(_ name: String, compiledBoard: Bool = true) -> Set<String> {
        let names = resolve(name).pcbNames
        return names.isEmpty && !compiledBoard ? [name.uppercased()] : names
    }

    /// The compiled net of a probed object (wire, junction, pin, namer) on a sheet (by file name): on one channel copy
    /// (`instance`), else on the sheet's first instance.
    public func net(at object: SchematicNodeID, sheet: String, instance: Int? = nil) -> Net? {
        netIndex(at: object, sheet: sheet, instance: instance).map { nets[$0] }
    }

    /// The highlight key (`netKey`) of a probed object's net, as `net(at:sheet:instance:)` finds it.
    public func netKey(at object: SchematicNodeID, sheet: String, instance: Int? = nil) -> String? {
        netIndex(at: object, sheet: sheet, instance: instance).map(netKey)
    }

    /// The bus name or harness type of a bus or signal-harness line (or its junction) on a sheet, as `net(at:)` finds nets.
    public func group(at object: SchematicNodeID, sheet: String, instance: Int? = nil) -> String? {
        instances.indices.lazy.filter { on($0, sheet: sheet, instance: instance) }.compactMap { groupByObject[$0]?[object] }.first
    }

    /// The compiled component (index) of a placed part on a sheet: on one channel copy (`instance`), else the sheet's first.
    public func component(ofPart id: SchematicNodeID, sheet: String, instance: Int? = nil) -> Int? {
        components.firstIndex { $0.id == id && on($0.instance, sheet: sheet, instance: instance) }
    }

    /// A placed part's pads with their pin names and nets, in natural pad order; pins shared by every part of a multi-part
    /// component are listed for each part.
    public func pins(ofComponent c: Int) -> [(pad: String, name: String, net: String)] {
        (pinsByComponent[c] ?? []).map { ($0.pad, $0.name, nets[$0.net].name) }.sorted { Self.natural($0.pad, $1.pad) }
    }

    private func netIndex(at object: SchematicNodeID, sheet: String, instance: Int?) -> Int? {
        for i in instances.indices where on(i, sheet: sheet, instance: instance) {
            if let k = netByObject[i]?[object] { return k }
        }
        return nil
    }
}
