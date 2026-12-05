import Foundation
import SwiftiumModel

extension CompiledProject {
    /// Drafting checks keep their native violation name for specific No ERC directives and message consumers.
    static func draftingERC(_ graph: SheetInstanceGraph, _ sheets: [(name: String, connectivity: SheetConnectivity)], nets: [Net], scope: NetScope, options: Options) -> [Violation] {
        var found: [Violation] = []
        let tolerance = SheetConnectivity.tolerance
        let levels = ProjectERCOptions(levels: options.ercErrorLevels)
        let markerObjects = sheets.map { ercMarkers($0.connectivity) }
        var markers: [Int: [SchematicNoERC]] = [:]
        for s in sheets.indices {
            let nodes = sheets[s].connectivity.objects.sheet.nodes
            markers[s] = nodes.ids.compactMap { id in nodes[id].flatMap { SchematicNoERC(id, $0) } }.filter(\.isActive)
        }
        func emit(_ rule: String, _ detail: String, _ instance: Int, _ id: SchematicNodeID, at point: SchematicPoint? = nil) {
            let level = levels.level(for: rule)
            guard level != 0 else { return }
            let s = graph.sheetOf[instance], node = sheets[s].connectivity.objects.sheet.nodes[id]
            let point = point ?? node?.location ?? .init()
            if markerObjects[s].contains(where: { marker, objects in
                (objects.contains(id) || abs(marker.location.x - point.x) <= tolerance && abs(marker.location.y - point.y) <= tolerance) &&
                    (marker.silencesAll || marker.suppresses(rule))
            }) { return }
            found.append(.init(message: rule + ": " + detail, instance: instance, id: id, severity: level == 3 ? .fatal : level == 2 ? .error : .warning, kind: rule))
        }
        // Use the compiled net, including aliases on different sheets and hierarchical connections.
        for net in nets {
            let names = Set(net.namers.filter(\.names).map { $0.name.uppercased() })
            guard names.count > 1, let namer = net.namers.first(where: \.names) else { continue }
            let suppressed = net.namers.contains { n in
                markerObjects[graph.sheetOf[n.instance]].contains { marker, objects in
                    (marker.silencesAll || marker.suppresses("Nets with multiple names")) &&
                        (objects.contains(n.id) || abs(marker.location.x - n.location.x) <= tolerance && abs(marker.location.y - n.location.y) <= tolerance)
                }
            }
            if !suppressed { emit("Nets with multiple names", names.sorted().joined(separator: ", "), namer.instance, namer.id, at: namer.location) }
        }
        var first: [Int: Int] = [:]
        for (i, s) in graph.sheetOf.enumerated() where first[s] == nil { first[s] = i }
        for (s, i) in first.sorted(by: { $0.key < $1.key }) {
            let sheet = sheets[s].connectivity, objects = sheet.objects, nodes = objects.sheet.nodes
            // Top-level objects (components, wires, labels, ports, sheet symbols, text, ...) with any anchor point or vertex off the
            // sheet. Ports use their far end, components their electrical pin ends (placed part and display mode only). Parameters,
            // hidden objects and graphics are not checked, and text extents and radii are not measured.
            // ponytail: needs fonts/scene geometry for body graphics; goomba (2 components) matches Altium without.
            if let root = nodes.ids.first(where: { nodes[$0]?.record == .sheet }), case let .sheet(width, height, _)? = nodes[root]?.content {
                var pinEnds: [SchematicNodeID: [SchematicPoint]] = [:]
                for pin in sheet.pins where !(nodes[pin.id].flatMap { SchematicPin(pin.id, $0) }?.hidden ?? false) { pinEnds[sheet.components[pin.component].id, default: []].append(pin.location) }
                for id in nodes.ids {
                    guard let node = nodes[id], node.parent == root, !node.hidden, let record = node.record, record != .sheet, record != .parameter else { continue }
                    var points = [node.location]
                    switch node.content {
                    case let .path(vertices, _): points += vertices
                    case let .rectangle(corner), let .image(corner): points.append(corner)
                    default: break
                    }
                    if record == .component { points += pinEnds[id] ?? [] }
                    if let port = SchematicPort(id, node) { points.append(port.otherEnd) }
                    guard points.contains(where: { $0.x < 0 || $0.y < 0 || $0.x > width || $0.y > height }) else { continue }
                    var kind = String(describing: record).capitalized, name = node.properties["TEXT"] ?? node.properties["NAME"] ?? ""
                    if record == .component {
                        kind = "Component"
                        let designator = objects.children(of: id).compactMap { nodes[$0] }.first { $0.record == .designator }
                        name = designator?.properties["TEXT"] ?? node.properties["LIBREFERENCE"] ?? ""
                    }
                    emit("Object not completely within sheet boundaries", (kind + " " + name).trimmingCharacters(in: .whitespaces), i, id)
                }
            }
            var busIndex = SchematicSegmentIndex(), wireIndex = SchematicSegmentIndex()
            let allConnectors = nodes.ids.compactMap { objects.harnessConnector($0) }
            for (g, group) in sheet.groups.enumerated() {
                for id in group.wires {
                    guard let node = nodes[id], let wire = SchematicWire(id, node) else { continue }
                    if node.record == .bus { busIndex.add(wire.vertices.map(SchematicSegmentIndex.snapped), line: g) }
                    if node.record == .wire { wireIndex.add(wire.vertices.map(SchematicSegmentIndex.snapped), line: g) }
                }
                if group.layer == .bus {
                    for pin in group.pins.map({ sheet.pins[$0] }) { emit("Mismatched Bus/Wire object on Wire/Bus", "Pin " + pin.designator, i, pin.id, at: pin.location) }
                }
                if group.wires.contains(where: { nodes[$0]?.record == .wire }), let bus = group.wires.first(where: { nodes[$0]?.record == .bus }) {
                    emit("Mismatched Bus/Wire object on Wire/Bus", "Wire connected directly to bus", i, bus)
                }
                let namers = group.namers.map { sheet.namers[$0] }
                let ranges = namers.compactMap { n in expand(SheetInstanceGraph.repeatedEntry(n.name) ?? n.name).map { (n, $0) } }
                for n in namers {
                    let repeated = n.kind == .sheetEntry ? SheetInstanceGraph.repeatedEntry(n.name) : nil
                    let name = repeated ?? n.name
                    let bracketed = name.contains("[") || name.contains("]")
                    if bracketed {
                        if let range = busRange(name) {
                            if range.first < 0 || range.last < 0 { emit("Illegal bus range values", n.name, i, n.id, at: n.location) }
                            else if abs(range.first - range.last) >= 4096 { emit("Bus range exceeds supported width", n.name, i, n.id, at: n.location) }
                        } else { emit("Bus range syntax errors", n.name, i, n.id, at: n.location) }
                    }
                    if repeated == nil && ((group.layer == .bus && !bracketed && n.harnessType.isEmpty) || (group.layer == .wire && !ranges.isEmpty && expand(n.name) != nil && group.wires.contains(where: { nodes[$0]?.record == .wire }))) {
                        emit("Mismatched Bus/Wire object on Wire/Bus", n.name, i, n.id, at: n.location)
                    }
                }
                if Set(ranges.map { $0.1.count }).count > 1, let n = ranges.first?.0 {
                    emit("Mismatched bus widths", ranges.map { $0.0.name }.joined(separator: ", "), i, n.id, at: n.location)
                }
                if group.layer == .harness {
                    let entryIDs = Set(group.harnessEntries.map(\.id))
                    let connectors = allConnectors.filter { $0.entries.contains { entryIDs.contains($0.id) } }
                    let types = Set((connectors.compactMap(\.type) + namers.map(\.harnessType)).filter { !$0.isEmpty }.map { $0.uppercased() })
                    if types.count > 1, let id = connectors.first?.id ?? namers.first?.id {
                        emit("Multiple Harness Types on Harness", types.sorted().joined(separator: ", "), i, id)
                    }
                    for entry in group.harnessEntries {
                        let wire = sheet.groups[entry.group]
                        if wire.pins.isEmpty && wire.namers.isEmpty && !wire.wires.contains(where: { nodes[$0]?.record != .junction }) {
                            let point = connectors.flatMap(\.entries).first { $0.id == entry.id }?.location
                            emit("Unconnected Harness Entry", entry.name, i, entry.id, at: point)
                        }
                    }
                }
            }
            var electrical = SchematicSegmentIndex()
            for id in nodes.ids {
                if let node = nodes[id], [.wire, .bus, .signalHarness].contains(node.record), let wire = SchematicWire(id, node) {
                    electrical.add(wire.vertices.map(SchematicSegmentIndex.snapped), line: 0)
                }
            }
            let portEnds = sheet.namers.compactMap { n in nodes[n.id].flatMap { SchematicPort(n.id, $0)?.otherEnd } }
            let points = sheet.pins.map(\.location) + sheet.namers.map(\.location) + portEnds + allConnectors.flatMap { $0.entries.map(\.location) }
            let noERCLevel = levels.level(for: "Floating Directive Object")
            for marker in markers[s, default: []] {
                var touches = false
                electrical.touching(SchematicSegmentIndex.snapped(marker.location)) { _ in touches = true }
                if noERCLevel != 0 && !touches && !points.contains(where: { abs($0.x - marker.location.x) <= tolerance && abs($0.y - marker.location.y) <= tolerance }) {
                    found.append(.init(message: "Floating No ERC", instance: i, id: marker.id, severity: noERCLevel == 3 ? .fatal : noERCLevel == 2 ? .error : .warning, kind: "Floating Directive Object"))
                }
            }
            var checked: [Int: Set<Int>] = [:]
            func checkIndices(_ buses: Set<Int>, _ wires: Set<Int>) {
                for b in buses {
                    let ranges = sheet.groups[b].namers.compactMap { expand(sheet.namers[$0].name) }
                    for w in wires where checked[b, default: []].insert(w).inserted {
                        for n in sheet.groups[w].namers.map({ sheet.namers[$0] }) {
                            for range in ranges {
                                guard let first = range.first, let last = range.last else { continue }
                                let base = String(first.1.dropLast(String(first.0).count))
                                guard n.name.uppercased().hasPrefix(base.uppercased()), let index = Int(n.name.dropFirst(base.count)),
                                      index < min(first.0, last.0) || index > max(first.0, last.0) else { continue }
                                emit("Bus indices out of range", n.name, i, n.id, at: n.location)
                            }
                        }
                    }
                }
            }
            // A bus entry is optional; a wire endpoint can touch the bus directly.
            for (g, group) in sheet.groups.enumerated() {
                var buses = Set<Int>(), wires = Set<Int>()
                for id in group.wires {
                    guard let node = nodes[id], let wire = SchematicWire(id, node) else { continue }
                    if node.record == .wire {
                        for point in wire.vertices { busIndex.touching(SchematicSegmentIndex.snapped(point)) { buses.insert($0) } }
                    } else if node.record == .bus {
                        for point in wire.vertices { wireIndex.touching(SchematicSegmentIndex.snapped(point)) { wires.insert($0) } }
                    }
                }
                checkIndices(buses, [g])
                checkIndices([g], wires)
            }
            for id in nodes.ids {
                guard let node = nodes[id] else { continue }
                if let entry = SchematicBusEntry(id, node) {
                    var buses = Set<Int>(), wires = Set<Int>()
                    busIndex.touching(SchematicSegmentIndex.snapped(entry.busEnd)) { buses.insert($0) }
                    wireIndex.touching(SchematicSegmentIndex.snapped(entry.wireEnd)) { wires.insert($0) }
                    checkIndices(buses, wires)
                }
            }
            let symbols = Dictionary(grouping: sheet.sheetSymbols.filter { !($0.name ?? "").isEmpty }, by: { ($0.name ?? "").uppercased() })
            for (_, duplicates) in symbols where duplicates.count > 1 {
                for symbol in duplicates { emit("Sheet Names Clash", symbol.name ?? "", i, symbol.id) }
            }
            for symbol in sheet.sheetSymbols {
                let files = (symbol.fileName ?? "").split(separator: ";").map { String($0).trimmingCharacters(in: .whitespaces) }
                if files.isEmpty || files.contains(where: { graph.missing[s].contains($0.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? $0) }) {
                    emit("Missing child sheet for sheet symbol", symbol.fileName ?? "(no filename)", i, symbol.id)
                }
                let fileLabels = objects.children(of: symbol.id).compactMap { nodes[$0] }.filter { $0.record == .sheetFileName }.map { ($0.properties["TEXT"] ?? "").uppercased() }
                let sameUID = sheet.sheetSymbols.filter { !$0.uniqueID.isEmpty && $0.uniqueID == symbol.uniqueID }
                let ambiguous = files.contains { file in sheets.count { SheetInstanceGraph.key($0.name) == SheetInstanceGraph.key(file) } > 1 }
                if ambiguous || Set(fileLabels).count > 1 || Set(sameUID.compactMap(\.fileName)).count > 1 {
                    emit("Conflicting sheet references", symbol.fileName ?? "", i, symbol.id)
                }
            }
            // Parameters belong to any object, including pins, sheet symbols and the sheet itself.
            var parameters: [SchematicNodeID: [String: SchematicNodeID]] = [:]
            for id in nodes.ids {
                guard let node = nodes[id], node.record == .parameter, let owner = node.parent else { continue }
                let name = (node.properties["NAME"] ?? "").uppercased()
                if parameters[owner, default: [:]][name] != nil { emit("Duplicate parameter names", (node.properties["NAME"] ?? ""), i, id) }
                parameters[owner, default: [:]][name] = id
            }
        }
        // B64: Altium 26.1.1 reports one error for a HierarchyMode=2 project with two root sheets. Flat multi-sheet designs are
        // normal; Automatic and Strict Hierarchical scopes are unobserved, so only the observed mode is checked. ponytail: the native
        // TErrorKind key is unknown, so a project level override is not read.
        let roots = graph.instances.indices.filter { graph.instances[$0].parent == nil && !graph.referenced.contains(graph.sheetOf[$0]) }
        if options.scope == .hierarchical, roots.count > 1 {
            found.append(.init(message: "Multiple top-level documents: " + roots.map { graph.instances[$0].sheet }.joined(separator: ", "), instance: roots[1],
                               id: root(of: sheets[graph.sheetOf[roots[1]]].connectivity), severity: .error, kind: "Multiple Top-Level Documents"))
        }
        if scope == .hierarchical || scope == .strictHierarchical {
            for (i, instance) in graph.instances.enumerated() {
                let sheet = sheets[graph.sheetOf[i]].connectivity
                for symbol in sheet.sheetSymbols {
                    let children = graph.children(of: i).filter { graph.instances[$0].symbolID == symbol.id }
                    for entry in symbol.entries {
                        let name = SheetInstanceGraph.repeatedEntry(entry.name) ?? entry.name
                        let ports = children.flatMap { child in sheets[graph.sheetOf[child]].connectivity.namers.filter { $0.kind == .port && $0.name.caseInsensitiveCompare(name) == .orderedSame }.map { (child, $0) } }
                        if ports.isEmpty {
                            emit("Sheet Entry not linked to child sheet", entry.name, i, entry.id, at: entry.location)
                            if let range = expand(name), let open = name.lastIndex(of: "[") {
                                let base = String(name[..<open])
                                for child in children {
                                    for port in sheets[graph.sheetOf[child]].connectivity.namers where port.kind == .port {
                                        if let other = expand(port.name), let bracket = port.name.lastIndex(of: "["),
                                           port.name[..<bracket].caseInsensitiveCompare(base) == .orderedSame, range.count != other.count {
                                            emit("Mismatched bus widths", name + ", " + port.name, i, entry.id, at: entry.location)
                                        }
                                    }
                                }
                            }
                        }
                        for (child, port) in ports {
                            let node = sheets[graph.sheetOf[child]].connectivity.objects.sheet.nodes[port.id]
                            // Higher-level entries inherit an unspecified type from their child ports.
                            let parentType = entry.harnessType.isEmpty ? port.harnessType : entry.harnessType
                            let childType = port.harnessType.isEmpty ? parentType : port.harnessType
                            if parentType.caseInsensitiveCompare(childType) != .orderedSame {
                                emit("Multiple Harness Types on Harness", entry.harnessType + ", " + port.harnessType, i, entry.id, at: entry.location)
                            }
                            // A harness entry or port has no I/O type in Altium (not editable there): never a mismatch.
                            if entry.harnessType.isEmpty, port.harnessType.isEmpty, entry.ioType != node.flatMap({ SchematicPort(port.id, $0)?.ioType }) {
                                emit("Sheet Entry not linked to child sheet", entry.name + " (mismatched I/O type)", i, entry.id, at: entry.location)
                                emit("Port not linked to parent sheet symbol", port.name + " (mismatched I/O type)", child, port.id, at: port.location)
                            }
                        }
                    }
                }
                if let parent = instance.parent, let symbolID = instance.symbolID,
                   let symbol = sheets[graph.sheetOf[parent]].connectivity.sheetSymbols.first(where: { $0.id == symbolID }) {
                    for port in sheet.namers where port.kind == .port {
                        if !symbol.entries.contains(where: { (SheetInstanceGraph.repeatedEntry($0.name) ?? $0.name).caseInsensitiveCompare(port.name) == .orderedSame }) {
                            emit("Port not linked to parent sheet symbol", port.name, i, port.id, at: port.location)
                        }
                    }
                }
            }
        }
        // Equal names in different off-sheet scopes do not connect. Report the local label that can look global.
        if scope != .global {
            let connectors = nets.flatMap(\.namers).filter { $0.kind == .crossSheet }
            for net in nets {
                for label in net.namers where label.kind == .netLabel {
                    if connectors.contains(where: { connector in connector.instance != label.instance && connector.name.caseInsensitiveCompare(label.name) == .orderedSame && !net.namers.contains(where: { n in n.instance == connector.instance && n.id == connector.id }) }) {
                        emit("Net label scope mismatch", label.name, label.instance, label.id, at: label.location)
                    }
                }
            }
        }
        return found
    }
}

extension SchematicNoERC {
    /// Names Swiftium saved before the 2026-11-06 Altium rename still select and suppress the renamed check (the floating alias is recognized in Properties but a marker's list does not suppress its own finding).
    public static let legacyNames = ["floating no erc": "Floating Directive Object", "duplicate sheet symbol names": "Sheet Names Clash", "global power object scope changes": "Global Power-Object scope changes"]
    func suppresses(_ kind: String) -> Bool {
        errorKinds.split(separator: ",").contains { token in
            let name = token.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))
            return (Self.legacyNames[name.lowercased()] ?? name).caseInsensitiveCompare(kind) == .orderedSame
        }
    }
    /// The marker lists the code of the connection-matrix pair (indices of `ProjectERCOptions.connectionNames`, either order); an unknown code suppresses nothing.
    func suppressesPair(_ a: Int, _ b: Int) -> Bool {
        guard let code = ProjectERCOptions.connectionPairCodes.first(where: { ($0.a, $0.b) == (a, b) || ($0.a, $0.b) == (b, a) })?.code else { return false }
        return connectionPairs.uppercased().split(whereSeparator: { !$0.isLetter && $0 != "_" }).contains { $0 == code }
    }
}

extension CompiledProject {
    /// Altium's name for a diagonal (same-type) Connection Matrix finding.
    static let similarObjects = "Nets containing multiple similar objects"
    static func connectionERC(_ graph: SheetInstanceGraph, _ sheets: [(name: String, connectivity: SheetConnectivity)], components: [Component], nets: [Net], options: Options) -> [Violation] {
        let matrix = ercMatrix(options)
        let scope = effectiveScope(options.scope, sheets)
        var found: [Violation] = []
        struct Endpoint {
            var type: Int, instance: Int
            var id: SchematicNodeID
            var point: SchematicPoint
            var name: String
        }
        func level(_ a: Int, _ b: Int) -> Character {
            let levels = Array("NWEF")
            return levels[max(levels.firstIndex(of: matrix[a][b])!, levels.firstIndex(of: matrix[b][a])!)]
        }
        func endpoint(_ n: SheetConnectivity.Namer, _ i: Int) -> Endpoint? {
            guard n.kind == .port || n.kind == .sheetEntry else { return nil }
            let node = sheets[graph.sheetOf[i]].connectivity.objects.sheet.nodes[n.id]
            // A harness port or entry counts as unspecified: Altium ignores (and hides) its I/O type.
            let io = (node?.properties["HARNESSTYPE"] ?? "").isEmpty ? Int(node?.properties["IOTYPE"] ?? "0") ?? 0 : 0
            guard (0...3).contains(io) else { return nil }
            let offset = [3, 1, 0, 2][io]
            return .init(type: (n.kind == .port ? 8 : 12) + offset, instance: i, id: n.id, point: n.location, name: n.name)
        }
        let pins = sheets.map { Dictionary(uniqueKeysWithValues: $0.connectivity.pins.map { ($0.id, $0) }) }
        let namers = sheets.map { Dictionary(uniqueKeysWithValues: $0.connectivity.namers.map { ($0.id, $0) }) }
        let quiet = sheets.map { ercMarkers($0.connectivity) }
        let lines = sheets.map { lineObjects($0.connectivity) }
        func suppressed(_ e: Endpoint, _ other: Int, _ kind: String? = nil) -> Bool {
            quiet[graph.sheetOf[e.instance]].contains { marker, ids in
                let atPoint = abs(marker.location.x - e.point.x) <= SheetConnectivity.tolerance && abs(marker.location.y - e.point.y) <= SheetConnectivity.tolerance
                return (atPoint || ids.contains(e.id)) && (marker.silencesAll || kind.map(marker.suppresses) == true || marker.suppressesPair(e.type, other))
            }
        }
        func emit(_ e: Endpoint, _ other: Int, _ message: String, kind: String? = nil) {
            let value = level(e.type, other)
            guard value != "N", !suppressed(e, other, kind) else { return }
            found.append(.init(message: message, instance: e.instance, id: e.id, severity: value == "F" ? .fatal : value == "E" ? .error : .warning, kind: kind))
        }
        var first = Set<Int>()
        for (i, s) in graph.sheetOf.enumerated() where first.insert(s).inserted {
            let sheet = sheets[s].connectivity, nodes = sheet.objects.sheet.nodes
            for group in sheet.groups where group.pins.isEmpty && group.harnessEntries.isEmpty && !group.wires.contains(where: { nodes[$0]?.record != .junction }) {
                for n in group.namers {
                    if let e = endpoint(sheet.namers[n], i) { emit(e, 16, "Unconnected \(e.type < 12 ? "port" : "sheet entry") \(e.name)", kind: "Unconnected objects in net") }
                }
            }
        }
        for net in nets {
            var endpoints: [Endpoint] = [], seen: [Int: Set<SchematicNodeID>] = [:]
            for member in net.members where seen[member.component, default: []].insert(member.id).inserted {
                let i = components[member.component].instance
                if let pin = pins[graph.sheetOf[i]][member.id], let type = pin.electrical?.rawValue {
                    endpoints.append(.init(type: type, instance: i, id: pin.id, point: pin.location, name: member.designator + "-" + member.pin))
                }
            }
            var named: [Int: Set<SchematicNodeID>] = [:]
            // A port or sheet entry on a bus or harness carries a whole line, so it is no endpoint of one member's net (assumed: a
            // board Altium reports clean has Output vs Bidirectional bus entries the matrix makes Errors; Urukul lists 16 Warnings,
            // not the 48 member rows). Its own type is compared with nothing yet.
            for n in net.namers where named[n.instance, default: []].insert(n.id).inserted && !lines[graph.sheetOf[n.instance]].contains(n.id) {
                if let source = namers[graph.sheetOf[n.instance]][n.id], let e = endpoint(source, n.instance) { endpoints.append(e) }
            }
            let types = Dictionary(grouping: endpoints, by: \.type)
            let local = Dictionary(grouping: endpoints, by: \.instance).sorted { $0.key < $1.key }.map { Dictionary(grouping: $0.value, by: \.type) }
            for a in 0..<16 {
                // Pins only compare with local connectors; flat/global port pairs still compare across sheets.
                let groups = a < 8 || scope == .hierarchical || scope == .strictHierarchical ? local : [types]
                for types in groups {
                    for b in max(a, 8)..<16 {
                        guard let left = types[a], let right = types[b], level(a, b) != "N" else { continue }
                        let kind = a == b ? similarObjects : nil
                        let l = left.filter { !suppressed($0, b, kind) }, r = right.filter { !suppressed($0, a, kind) }
                        guard let e = l.first, !r.isEmpty, a != b || l.count > 1 else { continue }
                        let names = ProjectERCOptions.connectionNames
                        emit(e, b, a == b ? "Net \(net.name) contains multiple \(names[a])s (\(l.map(\.name).joined(separator: ", ")))"
                             : "\(names[a]) [\(l.map(\.name).joined(separator: ", "))] conflicts with \(names[b]) [\(r.map(\.name).joined(separator: ", "))] on net \(net.name)", kind: kind)
                    }
                }
            }
        }
        return found
    }
    /// The namers a sheet's buses and harnesses carry.
    static func lineObjects(_ sheet: SheetConnectivity) -> Set<SchematicNodeID> {
        Set(sheet.groups.filter { $0.layer != .wire }.flatMap { $0.namers.map { sheet.namers[$0].id } })
    }
    static func ercMarkers(_ sheet: SheetConnectivity) -> [(SchematicNoERC, Set<SchematicNodeID>)] {
        let nodes = sheet.objects.sheet.nodes
        let markers = nodes.ids.compactMap { id in nodes[id].flatMap { SchematicNoERC(id, $0) } }.filter(\.isActive)
        guard !markers.isEmpty else { return [] }
        var index = SchematicSegmentIndex()
        for (g, group) in sheet.groups.enumerated() {
            for id in group.wires {
                if let node = nodes[id], let wire = SchematicWire(id, node) { index.add(wire.vertices.map(SchematicSegmentIndex.snapped), line: g) }
            }
            for n in group.namers.map({ sheet.namers[$0] }) {
                var points = [n.location]
                if let node = nodes[n.id], let port = SchematicPort(n.id, node) { points.append(port.otherEnd) }
                for point in points { let p = SchematicSegmentIndex.snapped(point); index.add([p, p], line: g) }
            }
        }
        return markers.map { marker in
            var groups = Set<Int>(); index.touching(SchematicSegmentIndex.snapped(marker.location)) { groups.insert($0) }
            let ids = Set(groups.flatMap { g in
                sheet.groups[g].wires + sheet.groups[g].namers.map { sheet.namers[$0].id } + sheet.groups[g].pins.map { sheet.pins[$0].id } + sheet.groups[g].harnessEntries.map(\.id)
            })
            return (marker, ids)
        }
    }
    static func ercMatrix(_ options: Options) -> [[Character]] {
        let rows = options.ercConnectionMatrix ?? ProjectERCOptions.defaultMatrix
        return (rows.count == 17 && rows.allSatisfy { $0.count == 17 && $0.allSatisfy { "NWEF".contains($0) } } ? rows : ProjectERCOptions.defaultMatrix).map(Array.init)
    }
}
