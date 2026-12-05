import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

public struct SchematicStats: Codable, Sendable {
    public var counts:[String:Int]
    public var problems:[SchematicProblem]
    public var ascii:Bool
}
public struct SchematicStatsQuery: Query {
    public init() {}
    public func run(on document:SchematicDocument) -> SchematicStats {
        var counts:[String:Int] = [:]
        for id in document.schematic.nodes.ids { counts["record\(document.schematic.nodes[id]!.recordKind)",default:0] += 1 }
        return .init(counts:counts,problems:document.problems,ascii:document.isASCII)
    }
}
public struct SchematicDumpNode: Codable, Sendable {
    public var id:SchematicNodeID
    public var kind:Int
    public var parent:SchematicNodeID?
    public var location:SchematicPoint
    public var properties:[String:String]
}
public struct SchematicDumpQuery: Query {
    public let limit:Int
    public init(limit:Int = 20) { self.limit = max(0,limit) }
    public func run(on document:SchematicDocument) -> [SchematicDumpNode] {
        document.schematic.drawingOrder.prefix(limit).compactMap { id in
            guard let node = document.schematic.nodes[id] else { return nil }
            return .init(id:id,kind:node.recordKind,parent:node.parent,location:node.location,properties:node.properties)
        }
    }
}
/// One row of a project's schematic sheet hierarchy: a sheet file and the sheets its sheet symbols reference.
public struct SchematicSheetNode: Codable, Sendable, Equatable, Identifiable {
    /// Lowercased file names from the root (a root: its lowercased path, `rootID`, so one name in two folders stays two rows),
    /// so a sheet referenced by several parents has one row under each.
    public var id: String
    public var name: String
    /// The resolved sheet file; nil when no project sheet has this file name.
    public var path: String?
    public var children: [SchematicSheetNode]

    /// A root sheet's id; the flat list shown before the tree loads uses it too, so a row keeps its identity when the tree arrives.
    // ponytail: root sheets whose paths differ only by case share an id on a case-sensitive volume; lowercased so the flat list and the tree agree.
    public static func rootID(path: String) -> String { "/" + path.lowercased() }

    /// Altium's Projects-panel hierarchy, read from the project's one `SheetInstanceGraph` (`files`: its input sheets, in
    /// order): one row per child file per instance, a symbol naming a missing file as a row without a path, a cycle back to
    /// an ancestor as a leaf. Roots are sheets no symbol references (those with children first), then the graph's extra
    /// roots (sheets only reachable through a cycle).
    public static func hierarchy(_ graph: SheetInstanceGraph, files: [URL]) -> [SchematicSheetNode] {
        func key(_ name: String) -> String { name.lowercased() }
        func sorted(_ nodes: [SchematicSheetNode]) -> [SchematicSheetNode] { nodes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
        func node(_ i: Int, under parent: String) -> SchematicSheetNode {
            let url = files[graph.sheetOf[i]], id = parent.isEmpty ? rootID(path: url.path) : parent + "/" + key(url.lastPathComponent)
            guard !graph.cut.contains(i) else { return .init(id: id, name: url.lastPathComponent, path: url.path, children: []) }
            // ponytail: one row per child file per parent; repeated symbols of one child are not listed separately.
            var children: [String: SchematicSheetNode] = [:]
            for c in graph.children(of: i) where children[key(files[graph.sheetOf[c]].lastPathComponent)] == nil {
                children[key(files[graph.sheetOf[c]].lastPathComponent)] = node(c, under: id)
            }
            for file in graph.missing[graph.sheetOf[i]] where children[key(file)] == nil {
                children[key(file)] = .init(id: id + "/" + key(file), name: file, path: nil, children: [])
            }
            return .init(id: id, name: url.lastPathComponent, path: url.path, children: sorted(Array(children.values)))
        }
        let roots = graph.instances.indices.filter { graph.instances[$0].parent == nil }
        let top = sorted(roots.filter { !graph.referenced.contains(graph.sheetOf[$0]) }.map { node($0, under: "") })
            .sorted { !$0.children.isEmpty && $1.children.isEmpty }
        return top + roots.filter { graph.referenced.contains(graph.sheetOf[$0]) }.map { node($0, under: "") }
    }
}

/// What the selection bar shows for one schematic or PCB object: a header, key properties, every parameter and the links among them.
public struct ObjectInfo: Sendable, Equatable, Codable {
    public struct Field: Sendable, Equatable, Codable {
        public var name: String, value: String
        /// Present in the document but not drawn (hidden parameters).
        public var hidden = false
        /// The selection bar column (a library object's property group); nil for the plain Properties column.
        public var group: String?
        public init(_ name: String, _ value: String, hidden: Bool = false, group: String? = nil) { self.name = name; self.value = value; self.hidden = hidden; self.group = group }
        /// A real value: not empty, `*` or NULL (a DbLib placeholder).
        public var isUsable: Bool {
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return !value.isEmpty && value != "*" && value.uppercased() != "NULL"
        }
    }
    public struct Link: Sendable, Equatable, Codable {
        public var name: String, target: String
        public var isPDF: Bool
        public init(name: String, target: String, isPDF: Bool) { self.name = name; self.target = target; self.isPDF = isPDF }
        /// A web URL as written (www. gets https), otherwise a file path.
        public var url: URL? {
            if target.lowercased().hasPrefix("www.") { return URL(string: "https://" + target) }
            if target.range(of: #"^[A-Za-z][A-Za-z0-9+.-]+:"#, options: .regularExpression) != nil, !target.contains("\\") { return URL(string: target) }
            return URL(filePath: target)
        }
    }
    public var kind: String
    public var title: String
    public var subtitle: String?
    /// Short header lines under the subtitle (library reference, description).
    public var notes: [String] = []
    public var properties: [Field] = []
    public var parameters: [Field] = []
    public var links: [Link] = []
    /// A sheet symbol's child sheet file.
    public var childSheet: String?

    public init(kind: String, title: String, subtitle: String? = nil, notes: [String] = [], properties: [Field] = [], parameters: [Field] = [], links: [Link] = [], childSheet: String? = nil) {
        self.kind = kind; self.title = title; self.subtitle = subtitle; self.notes = notes
        self.properties = properties; self.parameters = parameters; self.links = links; self.childSheet = childSheet
    }

    /// Several selected objects as one: "N objects", their kinds counted, and the properties and parameters every one of them
    /// shows alike. One object is itself; none is nil.
    public static func summary(_ infos: [ObjectInfo]) -> ObjectInfo? {
        guard let first = infos.first, infos.count > 1 else { return infos.first }
        var counts: [String: Int] = [:]
        for info in infos { counts[info.kind, default: 0] += 1 }
        let kinds = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { "\($0.value) \($0.key)" }
        return ObjectInfo(kind: "Selection", title: "\(infos.count) objects", subtitle: kinds.joined(separator: " · "),
                          properties: first.properties.filter { field in infos.dropFirst().allSatisfy { $0.properties.contains(field) } },
                          parameters: first.parameters.filter { field in infos.dropFirst().allSatisfy { $0.parameters.contains(field) } })
    }

    /// Selection counts and common fields without resolving parts, parameters, links or connectivity per object.
    public static func schematicSelection(_ ids: Set<SchematicNodeID>, in sheet: Schematic, sheetName: String, objects cached: SchematicObjects? = nil, unit: LengthUnit = .mil) -> ObjectInfo? {
        guard ids.count > 1 else { return ids.first.flatMap { schematic($0, in: sheet, sheetName: sheetName, unit: unit) } }
        let typed = ids.contains { sheet.nodes[$0]?.record == .parameterSet } ? cached ?? SchematicObjects(sheet) : nil
        let objects = ids.compactMap { id in sheet.nodes[id].map { node in
            LibraryObject(.node(node), parameters: node.record == .parameterSet ? (typed?.children(of: id) ?? []).compactMap { sheet.nodes[$0] }.filter { $0.record == .parameter } : [])
        } }
        let fonts: [SchematicFont]
        if let root = sheet.drawingOrder.first, case let .sheet(_, _, table)? = sheet.nodes[root]?.content { fonts = table } else { fonts = [] }
        var summary = LibraryProperties.selectionInfo(objects, .init(unit: unit, fonts: fonts)) { object in
            guard case let .node(node) = object.primitive else { return "Object" }
            return schematicKind(node) ?? "Object"
        }
        summary?.properties.removeAll { $0.name == "Selection" }
        summary?.properties.insert(Field("Sheet", sheetName), at: 0)
        return summary
    }

    static func selection(_ counts: [String: Int], properties: [Field]) -> ObjectInfo? {
        let count = counts.values.reduce(0, +)
        guard count > 0 else { return nil }
        let kinds = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { "\($0.value) \($0.key)" }
        return ObjectInfo(kind: "Selection", title: "\(count) objects", subtitle: kinds.joined(separator: " · "), properties: properties)
    }

    /// Datasheet detection: a value ending in .pdf (URL or path) or a Datasheet-named parameter is a PDF link; any other URL value,
    /// or a HelpURL/ComponentLink*URL value, is a generic link. Nil for anything else.
    public static func link(name: String, value: String) -> Link? {
        let target = value.trimmingCharacters(in: .whitespaces), n = name.lowercased(), lower = target.lowercased()
        guard !target.isEmpty, target != "*" else { return nil }
        let path = URL(string: target)?.path.lowercased() ?? lower
        let pdf = path.hasSuffix(".pdf") || lower.hasSuffix(".pdf")
        let url = lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.") || lower.hasPrefix("file:")
        let named = n.contains("datasheet") || n == "helpurl" || (n.hasPrefix("componentlink") && n.hasSuffix("url"))
        guard pdf || url || named else { return nil }
        return Link(name: name, target: target, isPDF: pdf || n.contains("datasheet"))
    }

    /// Links among fields, one per target, in field order.
    static func links(in fields: [Field]) -> [Link] {
        var seen = Set<String>()
        return fields.compactMap { link(name: $0.name, value: $0.value) }.filter { seen.insert($0.target).inserted }
    }

    /// Resolves a selectable schematic record to model data (never rendered text). Net facts come only from `compiled`, for
    /// the sheet `file` on one channel copy (`instance`, else its first): a copy's physical part designator, pin nets, the net
    /// of a wire, net label, power port or port, the name of a bus or harness line. Without it none are shown. Measurements
    /// are written for `locale` (the app: the user's; the CLI: `en_US_POSIX`).
    public static func schematic(_ id: SchematicNodeID, in sheet: Schematic, sheetName: String, compiled: CompiledProject? = nil,
                                 file: String = "", instance: Int? = nil, locale: Locale = .current, objects: SchematicObjects? = nil, unit: LengthUnit = .mil) -> ObjectInfo? {
        func mil(_ ticks: Int64) -> String { PropertyFormat.length(ticks, unit, locale: locale) }
        guard let node = sheet.nodes[id], let record = node.record, let kind = schematicKind(node) else { return nil }
        let p = node.properties
        func typed() -> SchematicObjects { objects ?? SchematicObjects(sheet) }
        let net = compiled?.net(at: id, sheet: file, instance: instance)?.name
        // A namer on a bus or harness names that (its member nets are many); elsewhere its net.
        let netField = (compiled?.group(at: id, sheet: file, instance: instance) ?? net).map { [Field("Net", $0)] } ?? []
        func nonEmpty(_ label: String, _ value: String) -> Field? { value.isEmpty || value == "*" ? nil : Field(label, value) }
        let place = [Field("Sheet", sheetName),
                     Field("Location", "\(mil(node.location.x)) · \(mil(node.location.y))"),
                     Field("Orientation", "\(node.orientation % 4 * 90)°" + (node.mirrored ? " · mirrored" : ""))]
        var info = ObjectInfo(kind: kind, title: "Unnamed")
        switch record {
        case .component:
            guard let part = typed().component(id) else { return nil }
            let c = compiled?.component(ofPart: id, sheet: file, instance: instance)
            // A channel copy names the part by its physical designator; the sheet file keeps the logical one it draws.
            info.title = part.reference.isEmpty ? "Unannotated" : instance.flatMap { _ in c.map { compiled!.components[$0].designator } } ?? part.designator
            // The compiled comment is resolved with the project and variant (`TextResolver`); the sheet's own part only by its owners.
            info.subtitle = part.parameters.contains { $0.name.caseInsensitiveCompare("Comment") == .orderedSame } ? c.map { compiled!.components[$0].comment } ?? part.comment : nil
            info.notes = [part.libraryReference, part.description].filter { !$0.isEmpty }
            info.parameters = part.parameters.map { Field($0.name.isEmpty ? "?" : $0.name, $0.value, hidden: $0.hidden) }
            // The selected variant's values: varied parameters (resolved, as compiled) and its alternate part.
            var variantFields: [Field] = []
            if let c, let compiled, let name = compiled.variant, let v = compiled.variants.firstIndex(of: name) {
                let component = compiled.components[c], varied = component.parameterVariations[v]
                func value(_ key: String) -> String? {
                    // An alternate part's comment is the compiled one (its own, resolved).
                    if component.alternate != nil, key.caseInsensitiveCompare("Comment") == .orderedSame { return component.comment }
                    return component.parameters.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
                }
                let changed = Array(varied.keys) + (component.alternate != nil ? ["Comment"] : [])
                info.parameters = info.parameters.map { f in
                    changed.contains { $0.caseInsensitiveCompare(f.name) == .orderedSame } ? Field(f.name, value(f.name) ?? f.value, hidden: f.hidden) : f
                } + varied.keys.filter { key in !part.parameters.contains { $0.name.caseInsensitiveCompare(key) == .orderedSame } }.sorted()
                    .map { Field($0, value($0) ?? varied[$0]!) }
                if let alternate = component.alternate {
                    variantFields = [Field("Alternate part (\(name))", alternate.designItemID.isEmpty ? alternate.libraryReference : alternate.designItemID),
                                     Field("Footprint (\(name))", component.footprint)]
                }
                if !varied.isEmpty { variantFields.append(Field("Parameter variations (\(name))", "\(varied.count)")) }
            }
            let models = part.implementations.compactMap { m -> Field? in
                guard !m.modelName.isEmpty else { return nil }
                let label = switch m.modelType.uppercased() { case "PCBLIB": "Footprint"; case "SIM": "Simulation"; case "PCB3DLIB": "3D model"; case "SI": "Signal integrity"; default: "Model" }
                return Field(label, m.modelName + (m.isCurrent && m.modelType.uppercased() == "PCBLIB" ? " (current)" : ""))
            }
            info.properties = variantFields + [nonEmpty("Library reference", part.libraryReference),
                               part.designItemID == part.libraryReference ? nil : nonEmpty("Design item", part.designItemID),
                               nonEmpty("Source library", part.sourceLibrary), nonEmpty("Library path", part.libraryPath)].compactMap { $0 }
                + models + place
                + (c.map { compiled!.pins(ofComponent: $0) } ?? []).map { Field("Pin \($0.pad)" + ($0.name.isEmpty ? "" : " · \($0.name)"), $0.net) }
        case .sheetSymbol:
            guard let symbol = typed().sheetSymbol(id) else { return nil }
            info.title = symbol.name ?? "Unnamed"
            info.subtitle = symbol.fileName
            info.childSheet = symbol.fileName
            info.properties = [Field("File", symbol.fileName ?? "None"), Field("Entries", "\(symbol.entries.count)"),
                               Field("Size", "\(mil(symbol.size.x)) × \(mil(symbol.size.y))")] + place
        case .powerPort:
            guard let power = SchematicPowerPort(id, node) else { return nil }
            info.title = power.text.isEmpty ? "Unnamed" : power.text
            let styles = ["Circle", "Arrow", "Bar", "Wave", "Power ground", "Signal ground", "Earth", "GOST arrow", "GOST power ground", "GOST earth", "GOST bar"]
            info.properties = netField + [Field("Style", styles.indices.contains(power.style) ? styles[power.style] : "Style \(power.style)"),
                               Field("Show net name", power.showNetName ? "Yes" : "No")] + place
        case .port:
            guard let port = SchematicPort(id, node) else { return nil }
            info.title = port.name.isEmpty ? "Unnamed" : port.name
            let io = ["Unspecified", "Output", "Input", "Bidirectional"]
            info.subtitle = port.ioType.map { io[$0.rawValue] } ?? "Unsupported I/O type"
            info.properties = netField + [Field("Name", info.title), Field("IO type", info.subtitle!), nonEmpty("Harness", port.harnessType),
                               Field("Width", mil(port.width))].compactMap { $0 } + place
        case .wire, .bus, .busEntry, .signalHarness:
            guard case let .path(points, _) = node.content, let first = points.first else { return nil }
            let length = zip(points, points.dropFirst()).reduce(0.0) { $0 + hypot(Double($1.1.x - $1.0.x), Double($1.1.y - $1.0.y)) }
            let widths = ["Smallest", "Small", "Medium", "Large"]
            // A wire is named by its net, a bus or harness by its compiled bus name or harness type.
            let name = record == .wire ? net : compiled?.group(at: id, sheet: file, instance: instance)
            info.title = name ?? kind
            if name != nil { info.subtitle = kind }
            info.properties = (record == .wire ? netField : []) + [Field("Segments", "\(points.count - 1)"), Field("Length", mil(Int64(length.rounded()))),
                               Field("Width", widths.indices.contains(node.lineWidth) ? widths[node.lineWidth] : "\(node.lineWidth)"),
                               Field("Sheet", sheetName), Field("Start", "\(mil(first.x)) · \(mil(first.y))")]
        case .harnessConnector:
            guard let connector = typed().harnessConnector(id) else { return nil }
            info.title = connector.type.flatMap { $0.isEmpty ? nil : $0 } ?? "Harness"
            info.subtitle = connector.entries.isEmpty ? nil : connector.entries.map(\.name).joined(separator: ", ")
            info.properties = [Field("Harness type", info.title), Field("Entries", "\(connector.entries.count)"),
                               Field("Size", "\(mil(connector.size.x)) × \(mil(connector.size.y))")] + place
        case .harnessEntry:
            info.title = p["NAME"].flatMap { $0.isEmpty ? nil : $0 } ?? "Unnamed"
            let owner = node.parent.flatMap { typed().harnessConnector($0) }
            info.subtitle = owner?.type
            info.properties = [Field("Name", info.title), nonEmpty("Harness", p["HARNESSTYPE"] ?? ""), Field("Sheet", sheetName)].compactMap { $0 }
        default:
            // A text or note by its text, a graphic by its kind (editor-ux H6).
            info.title = SchematicNetLabel(id, node)?.text ?? { if case let .text(t) = node.content, !t.isEmpty { t } else { p["TEXT"].flatMap { $0.isEmpty ? nil : $0 } ?? kind } }()
            // A channel copy's net carries the channel suffix.
            info.properties = netField + place
        }
        if record != .component {
            let fonts: [SchematicFont]
            if let root = sheet.drawingOrder.first, case let .sheet(_, _, table)? = sheet.nodes[root]?.content { fonts = table } else { fonts = [] }
            let parameters = typed().children(of: id).compactMap { sheet.nodes[$0] }.filter {
                $0.record == .parameter || record == .sheetSymbol && [.sheetName, .sheetFileName].contains($0.record)
            }
            var context = LibraryPropertyContext(unit: unit, locale: locale, fonts: fonts)
            context.schematicDetails = netField + info.properties.filter { ["Harness", "Harness type", "Entries", "File", "Sheet"].contains($0.name) }
            let schema = LibraryProperties.fields(.init(.node(node), parameters: parameters), context)
            info.properties = schema.map { Field($0.key, $0.value, group: $0.group) }
            info.parameters = []
        }
        info.links = links(in: info.parameters)
        return info
    }

    private static func schematicKind(_ node: SchematicNode) -> String? {
        guard let record = node.record else { return nil }
        if record == .powerPort, ["T", "TRUE"].contains(node.properties["ISCROSSSHEETCONNECTOR"]?.uppercased() ?? "") { return "Off Sheet Connector" }
        if record == .parameterSet, node.properties["NAME"]?.uppercased() == "DIFFPAIR" { return "Differential Pair" }
        return SchematicPicker.kinds[record]
    }
}

/// Schematic ticks as mils (100000 ticks per 10 mil).
func mil(_ ticks: Int64, _ locale: Locale) -> String {
    (Double(ticks) / 10_000).formatted(.number.precision(.fractionLength(0...2)).grouping(.never).locale(locale)) + " mil"
}
