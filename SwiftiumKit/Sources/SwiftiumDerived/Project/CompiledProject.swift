import Foundation
import SwiftiumModel

/// The compiled design of a project (wiki Editor-roadmap 1): sheet instances, component instances with physical
/// designators, resolved parameters and fitting, nets merged across sheets by the project's net identifier scope, and
/// the PCB side (pad nets, classes, primitives per net). Never stored; derived from the sheet connectivities, the
/// project options and the selected variant, and recomputed when any of them changes.
public struct CompiledProject: Sendable, Encodable {
    /// PrjPcb `HierarchyMode`.
    public enum NetScope: String, Codable, Sendable {
        case automatic, flat, hierarchical, global, strictHierarchical
        public init(hierarchyMode: Int) {
            self = switch hierarchyMode { case 1: .flat; case 2: .hierarchical; case 3: .global; case 4: .strictHierarchical; default: .automatic }
        }
    }
    /// PrjPcb `[Design]` netlist options, with Altium's defaults.
    public struct Options: Sendable, Codable, Equatable {
        public var scope = NetScope.automatic
        public var allowPortNetNames = false, allowSheetEntryNetNames = true, appendSheetNumberToLocalNets = false
        public var powerPortNamesTakePriority = false, nameNetsHierarchically = false
        public var channelDesignatorFormat = "$Component_$RoomName"
        public var ercConnectionMatrix: [String]? = nil
        public var ercErrorLevels: [String: Int] = [:]
        /// Sheet file names (lower-cased) whose PrjPcb document has `ClassGenCCAutoEnabled=1`: each instance with parts gives a
        /// component class (`componentClasses`); nil: none.
        public var componentClassSheets: Set<String>? = nil
        /// `[PrjClassGen] CompClassManualEnabled=1`: a part's `ClassName` parameter puts it in that component class.
        public var componentClassParameters: Bool? = nil
        public init() {}
    }
    /// A variant: its name and Not Fitted unique-ID paths, upper-cased (`\SYMBOL\PART` or `\PART`), its alternate parts by
    /// path and its parameter variations by upper-cased physical designator (parameter name to value). `projectParameters`
    /// are its variant-level definitions: they override project parameters of the same name.
    public struct Variant: Sendable {
        public var name: String, notFitted: Set<String>
        public var alternates: [String: Alternate]
        public var parameters: [String: [String: String]]
        public var projectParameters: [String: String]
        public init(name: String, notFitted: Set<String>, alternates: [String: Alternate] = [:], parameters: [String: [String: String]] = [:],
                    projectParameters: [String: String] = [:]) {
            self.name = name; self.notFitted = notFitted; self.alternates = alternates; self.parameters = parameters; self.projectParameters = projectParameters
        }
    }
    /// The part a variant fits instead of the placed one (Kind=2): its comment (may be `=Name`), library link and footprint
    /// (empty: the placed part's, which the PCB keeps).
    public struct Alternate: Codable, Sendable, Equatable {
        public var comment, libraryReference, designItemID, sourceLibrary, databaseTable, itemGUID, revisionGUID, footprint: String
        public init(comment: String, libraryReference: String, designItemID: String, sourceLibrary: String, databaseTable: String = "",
                    itemGUID: String = "", revisionGUID: String = "", footprint: String = "") {
            self.comment = comment; self.libraryReference = libraryReference; self.designItemID = designItemID; self.sourceLibrary = sourceLibrary
            self.databaseTable = databaseTable; self.itemGUID = itemGUID; self.revisionGUID = revisionGUID; self.footprint = footprint
        }
        public var catalogKeys: [String] {
            CompiledProject.catalogKeys(itemGUID: itemGUID, revisionGUID: revisionGUID, library: sourceLibrary, table: databaseTable, item: designItemID)
        }
    }
    public typealias SheetInstance = SheetInstanceGraph.Instance
    public struct Component: Codable, Sendable {
        public var instance: Int
        public var id: SchematicNodeID
        /// `\PART` or `\CHANNELSYMBOL\PART`, as PCB `SOURCEUNIQUEID` stores it.
        public var uniqueIDPath: String
        /// Physical designator without and with the multi-part letter, and the logical one on the sheet.
        public var reference, designator, logicalDesignator: String
        /// `reference` as automatic net names write it, when it differs (`SheetInstanceGraph.netDesignator`).
        public var netReference: String?
        public var comment, footprint, libraryReference: String
        /// Parameter values with `=Name` resolved (component, sheet, project, variant name, document name).
        public var parameters: [String: String]
        /// Upper-cased ActiveBOM catalog IDs this part may have, best first (vault item\revision, library/table\item, library\item).
        public var catalogKeys: [String]
        /// Fitted in the selected variant.
        public var fitted: Bool
        /// False for standard and net-tie parts explicitly excluded from the BOM; still netlisted.
        public var includedInBOM = true
        /// The schematic Type (`COMPONENTKIND` and its VERSION2/3 key); Update PCB carries it to the footprint (B1795).
        public var kind: PcbComponentKind = .standard
        /// Fitted in each of `variants`, in order.
        public var fitting: [Bool]
        /// The PCB component linked by unique-ID path.
        public var pcbDesignator, pcbUniqueID: String?
        /// The alternate part the selected variant fits instead (its comment, footprint, library reference and catalog keys
        /// are the ones above); nil for the placed part.
        public var alternate: Alternate?
        /// Per variant, in `variants` order: the alternate part fitted instead, and the parameter values it varies (as
        /// written; the selected variant's are resolved in `parameters`). Not encoded.
        public var alternates: [Alternate?] = [], parameterVariations: [[String: String]] = []
        /// The fitted part's Design Item ID (the alternate's in the selected variant); empty when unset. Not encoded.
        public var designItemID = ""
        /// The placed part's `COMPONENTDESCRIPTION`, a BOM's `Description` column (B1882); not encoded.
        public var componentDescription = ""
        /// A BOM's `LibRef` (Library Reference) column and grouping key: the Design Item ID (B1880: Altium
        /// 26.1.1 prints it, e.g. CW308T's `CCHIP-100n-0603` on symbol `CAP`), empty when the part has none (B1883: goomba-sb0041b's
        /// Altium CSV and XML BOMs print `LibRef=""` for U1-U8, R10, PCB1, which store only `LIBREFERENCE`).
        public var bomLibraryReference: String { designItemID }
        /// The placed part as drawn (Base), whatever variant was compiled: comment, footprint, catalog keys and library
        /// reference (not encoded).
        public var placedComment = "", placedFootprint = "", placedCatalogKeys: [String] = [], placedLibraryReference = ""
        /// The placed part's footprint library path: its current model's `MODELDATAFILE0`, empty when absent (not encoded).
        public var placedFootprintPath = ""
        public var placedParameters: [String: String] = [:]
        /// The placed part's (database table, design item ID; the library reference when unset), as Place Part's
        /// "Already in project" view matches catalog rows (not encoded).
        public var placedPart = PartProjectKey(table: "", designItemID: "")
        enum CodingKeys: String, CodingKey {
            case instance, id, uniqueIDPath, reference, designator, logicalDesignator, comment, footprint, libraryReference, parameters, catalogKeys
            case fitted, fitting, pcbDesignator, pcbUniqueID, alternate
        }
    }
    public struct Member: Codable, Sendable, Hashable {
        /// Index into `components`.
        public var component: Int
        /// Physical designator and pad: `U1` and `3` (the footprint pin map or a `2,74` pin gives one member per pad).
        public var designator, pin, pinName: String
        public var id: SchematicNodeID
        /// The pin's electrical type (Wire List `PIN TYPE`; not encoded).
        public var electrical: SchematicElectricalType?
        public var key: String { designator + "." + pin }
        enum CodingKeys: String, CodingKey { case component, designator, pin, pinName, id }
    }
    public struct Namer: Codable, Sendable {
        public var kind: SheetConnectivity.NamerKind
        /// As it joins this net (a bus member's own name, `Port.Entry` for a harness member).
        public var name: String
        public var instance: Int
        public var sheet: String
        public var id: SchematicNodeID
        public var location: SchematicPoint
        /// False for harness members, which join but never name.
        public var names: Bool
    }
    /// One sheet instance a net appears on (a Net Probe tile): its pins, the objects a probe highlights (wires, junctions,
    /// pins, namers) and their bounds in schematic units.
    public struct Span: Codable, Sendable {
        public var instance: Int
        public var pins: Int
        public var bounds: BoundingBox
        public var objects: [SchematicNodeID] = []
        enum CodingKeys: String, CodingKey { case instance, pins, bounds }
    }
    public struct Net: Codable, Sendable {
        public var name: String
        /// The namer kind that gave the name, or `automatic`.
        public var nameSource: String
        public var members: [Member]
        public var namers: [Namer]
        /// The PCB nets of the members' pads.
        public var pcbNets: [String]
        /// The sheet instances it appears on, in instance order.
        public var sheets: [Span] = []
    }
    public struct Timing: Codable, Sendable {
        public var connectivityMS = 0.0, mergeMS = 0.0, pcbMS = 0.0
        public var rebuiltSheets = 0, cachedSheets = 0
        public var totalMS: Double { connectivityMS + mergeMS + pcbMS }
        public init() {}
    }

    public var options: Options
    public var effectiveScope: NetScope
    /// The selected variant (nil is Base).
    public var variant: String?
    /// Every variant the project defines (that parses), as `Component.fitting` and `unmatchedNotFitted` are ordered.
    public var variants: [String]
    /// Per variant, its Not Fitted paths that match no component.
    public var unmatchedNotFitted: [Int]
    /// The sheet hierarchy this compile elaborated: the same graph navigation and variant targeting read.
    public let graph: SheetInstanceGraph
    public var instances: [SheetInstance] { graph.instances }
    public var components: [Component]
    /// Version-owned sheets and text context for component probe geometry; not encoded.
    var probeSheets: [SchematicObjects] = []
    var probeText: [TextResolver] = []
    /// Selected variant parameter names by physical reference, including when no all-variants matrix was requested.
    var schematicParameterNames: [String: [String]] = [:]
    /// Sorted by name.
    public var nets: [Net]
    public var pcb: PCBSide?
    /// Compiled nets against the PCB's pad nets by partition (E2.3: equal, or each difference listed).
    public var check: NetlistCheck?
    public var issues: [String]
    public var timing = Timing()
    /// `U1.3` to its index in `nets`.
    public var netByPin: [String: Int]
    /// Per sheet instance, each probed object (wire, junction, pin, namer) to its index in `nets`.
    public var netByObject: [Int: [SchematicNodeID: Int]] = [:]
    /// Bus names (as their labels and ports write them, `D[7..0]`) and harness types, upper-cased, to their member nets
    /// (indices in `nets`, natural name order; not encoded).
    public var groups: [String: [Int]] = [:]
    /// Per sheet instance, each bus or signal-harness line, junction and namer on it to its bus name or harness type (not encoded).
    public var groupByObject: [Int: [SchematicNodeID: String]] = [:]
    /// Per component (index), each pad of that placed part with its pin name and net (index), shared pins included in every
    /// part (not encoded).
    public var pinsByComponent: [Int: [(pad: String, name: String, net: Int)]] = [:]
    /// The navigator's nets (not encoded).
    public private(set) var netList = NetList()
    /// Net classes the sheets' directives define (`ClassName` parameters): class name to member net names, natural order (the
    /// PCB side's `netClasses` shape).
    /// ponytail: rule directives are kept on the sheet, not compiled.
    public var netClasses: [String: [String]] = [:]
    /// t21-ecoextra: the differential pairs the sheets' directives define (`DifferentialPair=True` on the nets `<name>_P` and
    /// `<name>_N`, case-insensitive, Altium's rule: bunny-brain USB0, USB1), by name in natural order; and the pair classes their
    /// `DifferentialPairClassName` names, class name to member pair names, natural order (Classes6 kind 6). Not encoded.
    public var differentialPairs: [PcbClasses.Pair] = []
    public var differentialPairClasses: [String: [String]] = [:]
    /// Component classes the project generates: class name to member physical designators, natural order. Per sheet instance
    /// with parts on a `componentClassSheets` sheet, named after the sheet symbol that placed it (a channel copy: its own symbol
    /// or Repeat name), the top sheet after its file name without extension; its members are the parts placed on that instance,
    /// not below (13 corpus boards Altium saved, DF-1430). Plus a part's `ClassName` parameter with `componentClassParameters`.
    /// ponytail: Blanket and parameter-set component class directives are not read (no corpus project has one).
    public var componentClasses: [String: [String]] = [:]
    /// The `footprintNames` this compile checked parts against, upper-cased (nil: no lookup); the ECO compare reads them. Not encoded.
    public var footprintNames: Set<String>?
    /// A simple ERC finding (editor-ux H5): what is wrong and the object it is about, on a sheet instance.
    public struct Violation: Codable, Sendable, Equatable {
        public var message: String
        public var instance: Int
        public var id: SchematicNodeID
        public var severity: Severity = .warning
        public var kind: String? = nil
        public enum Severity: String, Codable, Sendable, Hashable { case warning, error, fatal }
    }
    /// Simple ERC (editor-ux H5), by sheet instance then message.
    public var violations: [Violation] = []

    /// The nets a navigator lists, as compiled: buses and harnesses (with member nets), nets joined by a power port, other
    /// named nets; automatic names are not listed. Natural order.
    public struct NetList: Codable, Sendable, Equatable {
        /// `key` is what probe and highlight take (`netKey`); `name` adds the net's first sheet when another net has its name.
        public struct Entry: Codable, Sendable, Equatable, Hashable {
            public var name, key: String
            public init(name: String, key: String) { self.name = name; self.key = key }
        }
        public var buses: [String] = [], harnesses: [String] = []
        public var power: [Entry] = [], named: [Entry] = []
        public init() {}
    }

    /// `variant` is the selected one (nil is Base); `variants` every one the project defines, for `Component.fitting`. Each
    /// stage below is a plain function of the previous stages' values.
    /// `harnesses` are the project's harness definition files' types (type to entries), used for types no harness connector
    /// on a sheet defines, and in place of the connectors' for a locked one.
    /// `footprintNames`: names available in project and enabled installed PcbLibs; nil (no lookup) means there are neither,
    /// an empty set means libraries were given but provide no readable footprint names. A missing one is a "Missing Component Models"
    /// finding at the Type43 level.
    /// `projectName` includes the extension; `documentPaths` supplies each sheet document's full path for system strings.
    public init(sheets: [(name: String, connectivity: SheetConnectivity)], options: Options, parameters: [String: String] = [:],
                variant: Variant? = nil, variants: [Variant] = [], pcb: PCBSide? = nil, harnesses: [String: HarnessDefinition] = [:], footprintNames: Set<String>? = nil,
                projectName: String? = nil, documentPaths: [DocumentID: String] = [:]) {
        let start = ContinuousClock.now
        self.options = options
        self.variant = variant?.name
        self.variants = variants.map(\.name)
        self.pcb = pcb
        let graph = SheetInstanceGraph(sheets: sheets.map { ($0.name, $0.connectivity.sheetSymbols) }, options: options)
        self.graph = graph
        let scope = Self.effectiveScope(options.scope, sheets)
        effectiveScope = scope
        let parameters = Self.parameters(parameters, variant: variant)
        let text = sheets.map { TextResolver(projectParameters: parameters, variant: variant?.name, projectName: projectName, documentPath: documentPaths[$0.connectivity.objects.sheet.document]) }
        probeSheets = sheets.map { $0.connectivity.objects }; probeText = text
        schematicParameterNames = variant?.parameters.mapValues { Array($0.keys) } ?? [:]
        var (components, componentAt) = Self.components(graph, sheets, text: text, variant: variant)
        Self.fit(&components, variant: variant, variants: variants)
        let (harness, harnessIssues) = Self.harnessTypes(sheets, files: harnesses)
        var merged = Self.merge(graph, sheets, scope: scope, harness: harness, components: components, componentAt: componentAt)
        merged.issues = harnessIssues + merged.issues
        Self.name(&merged.nets, depths: merged.depths, graph: graph, sheets: sheets, components: components, options: options, scope: scope)
        Self.spans(&merged.nets, groupNets: merged.groupNets, graph: graph, sheets: sheets, components: components)
        let (nets, final) = Self.ordered(merged.nets)
        self.nets = nets
        (groups, netByPin, netByObject, pinsByComponent) = Self.indexes(nets, final: final, merged: merged)
        groupByObject = merged.groupByObject
        var classes: [String: Set<String>] = [:], pairNets: [String: String] = [:], pairClassNets: [String: Set<String>] = [:]
        for i in graph.instances.indices {
            let sheet = sheets[graph.sheetOf[i]].connectivity
            for (g, group) in sheet.groups.enumerated() where !group.directives.isEmpty {
                // A bus's or signal harness's class directive classes its member nets (Altium), a wire's its net.
                let members = (group.layer == .wire ? [merged.groupNets[i][g]].compactMap { $0 } : merged.memberNets[i][g]).compactMap { final[$0] }
                for d in group.directives {
                    let values = sheet.objects.parameterValues(of: d)
                    if let name = values["CLASSNAME"], !name.isEmpty { for k in members { classes[name, default: []].insert(nets[k].name) } }
                    guard values["DIFFERENTIALPAIR"]?.uppercased() == "TRUE" else { continue }
                    for k in members {
                        pairNets[nets[k].name.uppercased()] = nets[k].name
                        if let name = values["DIFFERENTIALPAIRCLASSNAME"], !name.isEmpty { pairClassNets[name, default: []].insert(nets[k].name.uppercased()) }
                    }
                }
            }
        }
        netClasses = classes.mapValues { $0.sorted(by: Self.natural) }
        var pairs: [PcbClasses.Pair] = []
        for (key, positive) in pairNets where key.hasSuffix("_P") {
            guard let negative = pairNets[String(key.dropLast(2)) + "_N"] else { continue }
            pairs.append(.init(name: String(positive.dropLast(2)), positiveNet: positive, negativeNet: negative))
        }
        differentialPairs = pairs.sorted { Self.natural($0.name, $1.name) }
        differentialPairClasses = pairClassNets.mapValues { nets in
            pairs.filter { nets.contains($0.positiveNet.uppercased()) || nets.contains($0.negativeNet.uppercased()) }.map(\.name).sorted(by: Self.natural)
        }.filter { !$0.value.isEmpty }
        var componentClasses: [String: Set<String>] = [:]
        let classSheets = options.componentClassSheets ?? []
        // B1925: a part with units on several sheets is a member of its lowest unit's sheet class only (Altium-saved boards:
        // LimeSDR IC1/IC8/IC13 and ti U28 each sit in the class of unit A's sheet, not the first sheet nor the one with most units).
        var lowest: [String: Int] = [:]
        for (k, c) in components.enumerated() where lowest[c.reference].map({ c.designator < components[$0].designator }) ?? true {
            lowest[c.reference] = k
        }
        for (k, c) in components.enumerated() {
            let instance = graph.instances[c.instance]
            if lowest[c.reference] == k, classSheets.contains(instance.sheet.lowercased()) {
                componentClasses[instance.symbol ?? (instance.sheet as NSString).deletingPathExtension, default: []].insert(c.reference)
            }
            if options.componentClassParameters == true,
               let name = c.placedParameters.first(where: { $0.key.caseInsensitiveCompare("ClassName") == .orderedSame })?.value, !name.isEmpty {
                componentClasses[name, default: []].insert(c.reference)
            }
        }
        self.componentClasses = componentClasses.mapValues { $0.sorted(by: Self.natural) }
        if let pcb { Self.link(&components, &self.nets, pcb) }
        self.components = components
        violations = Self.erc(graph, sheets, components: components, nets: self.nets, options: options)
            + Self.draftingERC(graph, sheets, nets: self.nets, scope: scope, options: options)
            + Self.connectionERC(graph, sheets, components: components, nets: self.nets, options: options)
        let available = footprintNames.map { Set($0.map { $0.uppercased() }) }
        self.footprintNames = available
        var firstInstances: [Int: Int] = [:]
        for (i, s) in graph.sheetOf.enumerated() where firstInstances[s] == nil { firstInstances[s] = i }
        // "Missing Component Models" (Type43): footprint models only (ponytail: simulation and signal integrity models are not checked).
        let modelsKind = "Missing Component Models", modelsLevel = ProjectERCOptions(levels: options.ercErrorLevels).level(for: modelsKind)
        for (s, i) in firstInstances where available != nil && modelsLevel != 0 {
            let sheet = sheets[s].connectivity, t = SheetConnectivity.tolerance
            var markers: [SchematicNoERC]?
            for (c, part) in sheet.components.enumerated() where !part.isGraphical {
                let model = part.footprintModel
                let node = model.flatMap { sheet.objects.sheet.nodes[$0.id] }
                let entity = node?.properties["MODELDATAFILEENTITY0"].flatMap { $0.isEmpty ? nil : $0 } ?? model?.modelName ?? ""
                // A part with no footprint is a BOM-only part: Altium reports nothing (native 2026-11-17, goomba PCB1).
                guard !entity.isEmpty, let available, !available.contains(entity.uppercased()) else { continue }
                // A No ERC marker on one of the part's pin ends (where a marker sits), suppressing all or naming the kind, hides it.
                if markers == nil { markers = sheet.objects.sheet.nodes.ids.compactMap { id in sheet.objects.sheet.nodes[id].flatMap { SchematicNoERC(id, $0) } }.filter(\.isActive) }
                let points = sheet.pins.filter { $0.component == c }.map(\.location)
                if markers!.contains(where: { m in (m.silencesAll || m.suppresses(modelsKind)) && points.contains { abs(m.location.x - $0.x) <= t && abs(m.location.y - $0.y) <= t } }) { continue }
                violations.append(.init(message: "Part \(part.designator) footprint \(entity) is missing from project and installed PCB libraries", instance: i, id: part.id,
                                        severity: modelsLevel == 3 ? .fatal : modelsLevel == 2 ? .error : .warning, kind: modelsKind))
            }
        }
        violations.sort { $0.instance != $1.instance ? $0.instance < $1.instance : Self.natural($0.message, $1.message) }
        let paths = Set(components.map(\.uniqueIDPath))
        unmatchedNotFitted = variants.map { $0.notFitted.subtracting(paths).count }
        issues = graph.issues + merged.issues
        // The PCB has one footprint per part: an alternate with another footprint is not on it (nor in 3D).
        let moved = components.filter { $0.alternate.map { !$0.footprint.isEmpty } ?? false }.map(\.designator).sorted(by: Self.natural)
        if let variant, !moved.isEmpty {
            issues.append("Variant \(variant.name): \(moved.count) alternate parts use another footprint (\(moved.prefix(5).joined(separator: ", "))\(moved.count > 5 ? ", ..." : "")); "
                          + "the PCB and 3D show the placed part's")
        }
        if pcb != nil { check = NetlistCheck(schematic: NetlistCheck.schematic(self), other: NetlistCheck.pcb(self)!) }
        netList = Self.netList(self.nets, groups: groups, groupNames: merged.groupNames, graph: graph, key: netKey)
        timing.mergeMS = Self.ms(since: start)
    }

    // MARK: Stages

    /// Automatic is Hierarchical with sheet entries, Flat with ports only, else Global.
    static func effectiveScope(_ scope: NetScope, _ sheets: [(name: String, connectivity: SheetConnectivity)]) -> NetScope {
        guard scope == .automatic else { return scope }
        let all = sheets.lazy.flatMap { $0.connectivity.namers }
        return all.contains { $0.kind == .sheetEntry } ? .hierarchical : all.contains { $0.kind == .port } ? .flat : .global
    }

    /// Project parameters with the selected variant's own definitions replacing same-named ones (names are case-insensitive).
    public static func parameters(_ project: [String: String], variant: Variant?) -> [String: String] {
        guard let own = variant?.projectParameters, !own.isEmpty else { return project }
        let names = Set(own.keys.map { $0.uppercased() })
        return project.filter { !names.contains($0.key.uppercased()) }.merging(own) { $1 }
    }

    /// Component instances, one per placed part per sheet instance (graphical parts such as title blocks are never
    /// netlisted): physical designators, parameters with `=Name` resolved, unique-ID paths and catalog keys. The selected
    /// variant's parameter variations (by physical designator) replace their values, a `=Name` value reading the varied
    /// parameters first; its alternate part (by path) replaces comment, library reference, footprint and catalog keys.
    /// Also each instance's part index to its component (-1: graphical).
    static func components(_ graph: SheetInstanceGraph, _ sheets: [(name: String, connectivity: SheetConnectivity)],
                           text resolvers: [TextResolver], variant: Variant?) -> (components: [Component], at: [[Int]]) {
        var components: [Component] = [], componentAt: [[Int]] = []
        for (i, instance) in graph.instances.enumerated() {
            let sheet = sheets[graph.sheetOf[i]].connectivity
            let text = resolvers[graph.sheetOf[i]]
            componentAt.append(sheet.components.map { part in
                guard !part.isGraphical else { return -1 }
                let reference = graph.designator(part.reference, on: i)
                let path = instance.path + "\\" + part.uniqueID.uppercased()
                let varied = variant?.parameters[reference.uppercased()] ?? [:]
                var componentText = text
                componentText.parameterOverrides.merge(varied) { _, varied in varied }
                func resolve(_ value: String) -> String {
                    componentText.resolve(value, owner: part.id, in: sheet.objects, document: instance.sheet) ?? value
                }
                var values: [String: String] = [:]
                for p in part.parameters where values[p.name] == nil {
                    values[p.name] = resolve(varied.first { $0.key.caseInsensitiveCompare(p.name) == .orderedSame }?.value ?? p.value)
                }
                for (name, value) in varied where !values.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { values[name] = resolve(value) }
                var component = Component(instance: i, id: part.id, uniqueIDPath: path, reference: reference,
                                          designator: reference + (SchematicComponent.partLetter(part.currentPart, of: part.partCount) ?? ""),
                                          logicalDesignator: part.designator,
                                          comment: values.first { $0.key.caseInsensitiveCompare("Comment") == .orderedSame }?.value ?? part.comment,
                                          footprint: part.footprint ?? "", libraryReference: part.libraryReference, parameters: values,
                                          catalogKeys: catalogKeys(itemGUID: part.itemGUID, revisionGUID: part.revisionGUID, library: part.sourceLibrary,
                                                                   table: part.databaseTable, item: part.designItemID),
                                          fitted: true, fitting: [])
                component.netReference = graph.netDesignator(part.reference, on: i)
                component.designItemID = part.designItemID
                component.componentDescription = part.description
                component.placedParameters = values
                if !varied.isEmpty {
                    component.placedParameters = Dictionary(part.parameters.map {
                        ($0.name, text.resolve($0.value, owner: part.id, in: sheet.objects, document: instance.sheet) ?? $0.value)
                    }, uniquingKeysWith: { first, _ in first })
                }
                // DF-79: the schematic kind alone decides BOM inclusion (owner 2026-11-28), by the PCB type table (Graphical,
                // Net Tie (No BOM), Standard (No BOM) out); the matched PCB component's Type does not (Pick Place reads that).
                let node = sheet.objects.sheet.nodes[part.id]?.properties
                component.kind = PcbComponentKind(kind: String(part.kind), version2: node?["COMPONENTKINDVERSION2"] ?? "",
                                                  version3: node?["COMPONENTKINDVERSION3"] ?? "")
                component.includedInBOM = component.kind.includedInBOM
                // The placed comment differs only when the variant varies this part's parameters.
                component.placedComment = component.comment
                if !varied.isEmpty, let base = part.parameters.first(where: { $0.name.caseInsensitiveCompare("Comment") == .orderedSame }) {
                    component.placedComment = text.resolve(base.value, owner: part.id, in: sheet.objects, document: instance.sheet) ?? base.value
                }
                component.placedPart = .init(table: part.databaseTable, designItemID: part.designItemID.isEmpty ? part.libraryReference : part.designItemID)
                component.placedFootprint = component.footprint; component.placedCatalogKeys = component.catalogKeys; component.placedLibraryReference = part.libraryReference
                component.placedFootprintPath = part.footprintModel.flatMap { sheet.objects.sheet.nodes[$0.id]?.properties["MODELDATAFILE0"] } ?? ""
                if var alternate = variant?.alternates[path], variant?.notFitted.contains(path) == false {
                    // The placed part's footprint named again is no other footprint (ODrive 48V: most of its 45).
                    if alternate.footprint.caseInsensitiveCompare(component.footprint) == .orderedSame { alternate.footprint = "" }
                    component.alternate = alternate
                    if !alternate.comment.isEmpty, !varied.keys.contains(where: { $0.caseInsensitiveCompare("Comment") == .orderedSame }) { component.comment = resolve(alternate.comment) }
                    if !alternate.footprint.isEmpty { component.footprint = alternate.footprint }
                    component.libraryReference = alternate.libraryReference.isEmpty ? alternate.designItemID : alternate.libraryReference
                    component.designItemID = alternate.designItemID
                    component.catalogKeys = alternate.catalogKeys
                }
                components.append(component)
                return components.count - 1
            })
        }
        return (components, componentAt)
    }

    /// Sheet checks and the default pin connection matrix, on compiled nets across all sheet instances.
    /// Port/sheet-entry matrix rows and drafting checks run alongside this pin pass.
    static func erc(_ graph: SheetInstanceGraph, _ sheets: [(name: String, connectivity: SheetConnectivity)], components: [Component], nets: [Net], options: Options) -> [Violation] {
        var found: [Violation] = [], first: [Int: Int] = [:], quiet: [Int: [SchematicNoERC]] = [:], unconnected = Set<SchematicNodeID>()
        let levels = ProjectERCOptions(levels: options.ercErrorLevels)
        func emit(_ rule: String?, _ message: String, _ instance: Int, _ id: SchematicNodeID) {
            let level = rule.map { levels.level(for: $0) } ?? 1
            guard level != 0 else { return }
            found.append(.init(message: message, instance: instance, id: id, severity: level == 3 ? .fatal : level == 2 ? .error : .warning, kind: rule))
        }
        for (i, s) in graph.sheetOf.enumerated() where first[s] == nil { first[s] = i }
        let matrix = ercMatrix(options)
        let t = SheetConnectivity.tolerance
        var quietPairPins: [Int: Set<SchematicNodeID>] = [:], quietAllPins: [Int: Set<SchematicNodeID>] = [:], quietSimilarPins: [Int: Set<SchematicNodeID>] = [:]
        var attachedMarkers: [Int: [(SchematicNoERC, Set<SchematicNodeID>)]] = [:]
        func nativePair(_ marker: SchematicNoERC) -> Bool {
            marker.suppressesPair(1, 4)
        }
        func suppressed(_ s: Int, _ p: SchematicPoint, _ listed: (SchematicNoERC) -> Bool) -> Bool {
            quiet[s]!.contains { abs($0.location.x - p.x) <= t && abs($0.location.y - p.y) <= t && ($0.silencesAll || listed($0)) }
        }
        func named(_ kind: String?) -> (SchematicNoERC) -> Bool { { m in kind.map { m.suppresses($0) } ?? false } }
        let kinds: [SheetConnectivity.NamerKind: (String, String?)] = [.netLabel: ("Net label", "Floating net labels"), .powerPort: ("Power port", "Floating power objects"),
                                                                       .crossSheet: ("Off-sheet connector", nil)]
        for (s, i) in first {
            let sheet = sheets[s].connectivity, nodes = sheet.objects.sheet.nodes
            quiet[s] = nodes.ids.compactMap { id in nodes[id].flatMap { SchematicNoERC(id, $0) }.flatMap { $0.isActive ? $0 : nil } }
            let attached = ercMarkers(sheet)
            attachedMarkers[s] = attached
            quietPairPins[s] = attached.filter { nativePair($0.0) }.reduce(into: []) { $0.formUnion($1.1) }
            quietAllPins[s] = attached.filter { $0.0.silencesAll }.reduce(into: []) { $0.formUnion($1.1) }
            quietSimilarPins[s] = attached.filter { $0.0.suppresses(similarObjects) }.reduce(into: []) { $0.formUnion($1.1) }
            // `wires` also lists junctions, which connect nothing alone.
            for g in sheet.groups where g.harnessEntries.isEmpty && !g.wires.contains(where: { nodes[$0]?.record != .junction }) {
                if g.namers.isEmpty, g.pins.count == 1, case let pin = sheet.pins[g.pins[0]], !sheet.components[pin.component].isGraphical {
                    unconnected.insert(pin.id)
                    // The worse of the pair, as the half matrix shows and the pair check below reads.
                    let level = pin.electrical.map { e in [matrix[e.rawValue][16], matrix[16][e.rawValue]].max { "NWEF".firstIndex(of: $0)! < "NWEF".firstIndex(of: $1)! }! } ?? "N"
                    // Altium names a matrix finding against the Unconnected column "Unconnected objects in net" (goomba, Urukul).
                    if level != "N", !suppressed(s, pin.location, named("Unconnected objects in net")) {
                        found.append(.init(message: "Unconnected pin \(sheet.components[pin.component].designator)-\(pin.designator)", instance: i, id: pin.id,
                                           severity: level == "F" ? .fatal : level == "E" ? .error : .warning, kind: "Unconnected objects in net"))
                    }
                }
                guard g.pins.isEmpty else { continue }
                for n in g.namers.map({ sheet.namers[$0] }) {
                    if let (kind, rule) = kinds[n.kind], !suppressed(s, n.location, named(rule)) { emit(rule, "\(kind) \(n.name) touches no wire or pin", i, n.id) }
                }
            }
        }
        // By physical reference: parts of one package (U1A, U1B of one placed library reference) share it, a repeated part, a
        // single part (U1) or another library's part beside them does not.
        let duplicates = Self.duplicateComponents(components)
        for c in duplicates.values.joined() { emit("Duplicate Part Designators", "Duplicate designator \(components[c].designator)", components[c].instance, components[c].id) }
        // Duplicate parts share their pins' keys, so their nets lose members: not counted here. A net on a bus or harness member is
        // part of that line, not a lone pin (assumed from a board Altium reports clean at Error level with such nets; PCB keeps them).
        let sources = sheets.map { Dictionary(uniqueKeysWithValues: $0.connectivity.namers.map { ($0.id, $0.name) }) }
        for net in nets {
            guard let m = net.members.first, Set(net.members.map { "\($0.component) \($0.id.slot)" }).count == 1, !unconnected.contains(m.id),
                  duplicates[components[m.component].reference] == nil,
                  !net.namers.contains(where: { n in sources[graph.sheetOf[n.instance]][n.id].map { $0 != n.name } ?? false }) else { continue }
            let i = components[m.component].instance, s = graph.sheetOf[i]
            // ponytail: the pin's point by a scan of its sheet's pins, once per single-pin net.
            if let p = sheets[s].connectivity.pins.first(where: { $0.id == m.id }), suppressed(s, p.location, named("Nets with only one pin")) { continue }
            emit("Nets with only one pin", "Net \(net.name) has only one pin (\(m.designator)-\(m.pin))", i, m.id)
        }
        let types = ["Input", "Input/output", "Output", "Open collector", "Passive", "HiZ", "Open emitter", "Power"]
        var pins: [Int: [SchematicNodeID: SheetConnectivity.Pin]] = [:]
        for (s, _) in first { pins[s] = Dictionary(uniqueKeysWithValues: sheets[s].connectivity.pins.map { ($0.id, $0) }) }
        // Driving sources (Type10, Type11): an IO, Output, Open Collector, HiZ, Open Emitter or Power pin, or a power port, port or
        // sheet entry on the net (ponytail: a port's I/O type is not read, an Output-only port counts as a source).
        let drivers: Set<SchematicElectricalType> = [.inputOutput, .output, .openCollector, .hiZ, .openEmitter, .power]
        let drivingNamers: Set<SheetConnectivity.NamerKind> = [.powerPort, .port, .sheetEntry]
        for net in nets {
            // A pin mapped to several pads remains one electrical endpoint.
            var seen: [Int: Set<SchematicNodeID>] = [:]
            let members = net.members.filter { seen[$0.component, default: []].insert($0.id).inserted }
            let inputs = members.filter { $0.electrical == .input }
            if !inputs.isEmpty, !members.contains(where: { $0.electrical.map(drivers.contains) == true }), !net.namers.contains(where: { drivingNamers.contains($0.kind) }) {
                // Only Input pins: floating inputs; with passive or untyped pins beside them: no driving source. Never both.
                let floating = inputs.count == members.count, kind = floating ? "Nets containing floating input pins" : "Nets with no driving source"
                let left = inputs.filter { m in
                    let s = graph.sheetOf[components[m.component].instance]
                    if attachedMarkers[s]?.contains(where: { ($0.0.silencesAll || $0.0.suppresses(kind)) && $0.1.contains(m.id) }) == true { return false }
                    return pins[s]?[m.id].map { !suppressed(s, $0.location, named(kind)) } ?? true
                }
                if let f = left.first {
                    let list = left.map { "\($0.designator)-\($0.pin)" }.joined(separator: ", ")
                    emit(kind, floating ? "Net \(net.name) contains floating input pins (\(list))" : "Net \(net.name) has no driving source (\(list))", components[f.component].instance, f.id)
                }
            }
            let byType = Dictionary(grouping: members.filter { $0.electrical != nil }, by: { $0.electrical!.rawValue })
            for a in 0..<8 {
                for b in a..<8 {
                    let levels: [Character] = ["N", "W", "E", "F"]
                    let level = levels[max(levels.firstIndex(of: matrix[a][b])!, levels.firstIndex(of: matrix[b][a])!)]
                    guard level != "N", let lefts = byType[a], let rights = byType[b] else { continue }
                    func quietPin(_ member: Member) -> Bool {
                        let instance = components[member.component].instance, s = graph.sheetOf[instance]
                        guard let pin = pins[s]?[member.id] else { return false }
                        if quietAllPins[s]?.contains(member.id) == true { return true }
                        // IO Pin vs Passive Pin is the only table pair between two pin types (the port and sheet-entry codes act in connectionERC).
                        if a == 1 && b == 4 && quietPairPins[s]?.contains(member.id) == true { return true }
                        if a == b && quietSimilarPins[s]?.contains(member.id) == true { return true }
                        return suppressed(s, pin.location, { a == 1 && b == 4 && nativePair($0) || a == b && $0.suppresses(similarObjects) })
                    }
                    let left = lefts.filter { !quietPin($0) }, right = rights.filter { !quietPin($0) }
                    guard let first = left.first, !right.isEmpty, a != b || left.count > 1 else { continue }
                    func list(_ members: [Member]) -> String { members.map { "\($0.designator)-\($0.pin)" }.joined(separator: ", ") }
                    // Altium's "Nets containing multiple similar objects" is the diagonal matrix cell, its level that cell's.
                    found.append(.init(message: a == b ? "Net \(net.name) contains multiple \(ProjectERCOptions.connectionNames[a])s (\(list(left)))"
                                           : "\(types[a]) pins [\(list(left))] conflicts with \(types[b].lowercased()) pins [\(list(right))] on net \(net.name)",
                                       instance: components[first.component].instance, id: first.id,
                                       severity: level == "F" ? .fatal : level == "E" ? .error : .warning, kind: a == b ? similarObjects : nil))
                }
            }
        }
        return found.sorted { $0.instance != $1.instance ? $0.instance < $1.instance : natural($0.message, $1.message) }
    }

    /// Ambiguous physical references; distinct units from the same placed library package are valid.
    public var duplicateDesignators: [String] { Self.duplicateComponents(components).keys.sorted(by: Self.natural) }

    private static func duplicateComponents(_ components: [Component]) -> [String: [Int]] {
        Dictionary(grouping: components.indices, by: { components[$0].reference }).filter { group in
            group.value.count > 1 && (Set(group.value.map { components[$0].designator }).count < group.value.count || group.value.contains { components[$0].designator == group.key }
                                      || Set(group.value.map { components[$0].placedLibraryReference.uppercased() }).count > 1)
        }
    }

    /// ActiveBOM catalog IDs, best first: vault item\revision, library/table\item, library\item; upper-cased.
    public static func catalogKeys(itemGUID: String, revisionGUID: String, library: String, table: String, item: String) -> [String] {
        let libraryItem = !library.isEmpty && !item.isEmpty
        return [itemGUID.isEmpty || revisionGUID.isEmpty ? nil : itemGUID + "\\" + revisionGUID,
                !libraryItem || table.isEmpty ? nil : library + "/" + table + "\\" + item,
                libraryItem ? library + "\\" + item : nil].compactMap { $0?.uppercased() }
    }

    /// Variant fitting: Not Fitted by unique-ID path in the selected variant and in each of `variants`, with each variant's
    /// alternate part (Not Fitted wins) and parameter variations.
    static func fit(_ components: inout [Component], variant: Variant?, variants: [Variant]) {
        for i in components.indices {
            let path = components[i].uniqueIDPath, reference = components[i].reference.uppercased()
            components[i].fitted = variant.map { !$0.notFitted.contains(path) } ?? true
            components[i].fitting = variants.map { !$0.notFitted.contains(path) }
            components[i].alternates = variants.map { $0.notFitted.contains(path) ? nil : $0.alternates[path] }
            components[i].parameterVariations = variants.map { $0.parameters[reference] ?? [:] }
        }
    }

    /// A harness type from a definition file (`.Harness`): its entries, and whether it is locked (`Locked;Type=...`).
    public struct HarnessDefinition: Sendable, Equatable {
        public var entries: [String], locked: Bool
        public init(entries: [String], locked: Bool = false) { self.entries = entries; self.locked = locked }
    }

    /// Harness types to member names across the project: the harness connectors' entries, then the harness definition
    /// files' (`.Harness`) for types no connector defines; a locked definition replaces the connectors'.
    /// ponytail: the locked precedence is our reading (no corpus file is locked).
    static func harnessTypes(_ sheets: [(name: String, connectivity: SheetConnectivity)], files: [String: HarnessDefinition])
        -> (types: [String: [String]], issues: [String]) {
        var harness: [String: [String]] = [:], issues: [String] = []
        for s in sheets { for (type, names) in s.connectivity.harnessTypes { harness[type.uppercased(), default: []] += names } }
        for (type, file) in files.sorted(by: { $0.key < $1.key }) where harness[type.uppercased()] == nil || file.locked {
            if let connectors = harness[type.uppercased()], Set(connectors) != Set(file.entries) {
                issues.append("Harness type \(type): the harness connectors' entries differ from its locked definition, which is used")
            }
            harness[type.uppercased()] = file.entries
        }
        for (type, names) in harness { harness[type] = Array(Set(names)).sorted(by: natural) }
        return (harness, issues)
    }

    /// What the connectivity merge gives the later stages: nets in creation order (members and namers, not yet named),
    /// each namer's sheet depth, every placed part's own pads, and per sheet-instance group its net; bus and harness
    /// member nets by group name; each bus or harness object's line name. Net indices are this stage's.
    struct Merged {
        var nets: [Net] = [], depths: [[Int]] = []
        var partPins: [(component: Int, pad: String, name: String, net: Int)] = []
        /// Per instance, per sheet group, its net (nil: a group on no net).
        var groupNets: [[Int?]] = []
        /// Per instance, per sheet group, the nets of its bus or harness members.
        var memberNets: [[[Int]]] = []
        var groupMembers: [String: [Int]] = [:]
        var groupNames: [String: (name: String, harness: Bool)] = [:]
        var groupByObject: [Int: [SchematicNodeID: String]] = [:]
        var issues: [String] = []
    }

    /// Connectivity merge: one node per sheet-instance group, plus one per bus or harness member of a group, joined by the
    /// names the net scope makes them share; every root holding a pin or a namer is a net.
    static func merge(_ graph: SheetInstanceGraph, _ sheets: [(name: String, connectivity: SheetConnectivity)], scope: NetScope,
                      harness: [String: [String]], components: [Component], componentAt: [[Int]]) -> Merged {
        let instances = graph.instances, hierarchical = scope == .hierarchical || scope == .strictHierarchical
        struct NodeKey: Hashable { var instance: Int32, group: Int32; var element: String }
        var node: [NodeKey: Int] = [:], parent: [Int] = []
        func id(_ k: NodeKey) -> Int {
            if let n = node[k] { return n }
            node[k] = parent.count; parent.append(parent.count); return parent.count - 1
        }
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        func union(_ a: Int, _ b: Int) { let (ra, rb) = (find(a), find(b)); if ra != rb { parent[ra] = rb } }
        var crossSheets: [String: [(instance: Int, node: Int)]] = [:]
        var joins: [String: Int] = [:], localByName: [String: [Int]] = [:], powerNames = Set<String>()
        func join(_ k: String, _ n: Int) { if let first = joins[k] { union(n, first) } else { joins[k] = n } }
        var named: [(node: Int, namer: Namer, depth: Int)] = []
        var result = Merged(), groupNodes: [String: [Int]] = [:]
        func addGroup(_ name: String, harness: Bool, _ n: Int) {
            groupNodes[name.uppercased(), default: []].append(n)
            if result.groupNames[name.uppercased()] == nil { result.groupNames[name.uppercased()] = (name, harness) }
        }

        for (i, instance) in instances.enumerated() {
            let sheet = sheets[graph.sheetOf[i]].connectivity
            for (g, group) in sheet.groups.enumerated() {
                let base = id(.init(instance: Int32(i), group: Int32(g), element: ""))
                /// `copy` and `port`: a Repeat entry names its own copy's net and joins that copy's port of that name.
                func attach(_ namer: SheetConnectivity.Namer, name: String, to n: Int, names: Bool, only copy: Int? = nil, port: String? = nil) {
                    let upper = name.uppercased(), local = "N\(i):" + upper
                    switch namer.kind {
                    case .netLabel:
                        join(scope == .global ? "N:" + upper : local, n); localByName[upper, default: []].append(n)
                    case .powerPort:
                        if scope == .strictHierarchical { join(local, n) } else { join("P:" + upper, n); powerNames.insert(upper) }
                    case .crossSheet:
                        // Off-sheet connectors share a sheet symbol, including its repeat copy; roots share the flat level.
                        let owner = instance.parent.map { "\($0)/\(instance.symbolID!.slot)/\(instance.repeatIndex ?? 0)" } ?? "root"
                        crossSheets[owner + ":" + upper, default: []].append((i, n))
                    case .port:
                        join(scope == .global ? "N:" + upper : local, n)
                        localByName[upper, default: []].append(n)
                        if hierarchical { join("H\(i):" + upper, n) } else { join("PORT:" + upper, n) }
                    case .sheetEntry:
                        // Every copy a Repeat symbol places shares a plain entry's net.
                        if hierarchical, let symbol = namer.symbol {
                            for child in copy.map({ [$0] }) ?? graph.copies(of: i, symbol: symbol) { join("H\(child):" + (port?.uppercased() ?? upper), n) }
                        }
                    }
                    named.append((n, .init(kind: namer.kind, name: name, instance: i, sheet: instance.sheet, id: namer.id, location: namer.location, names: names),
                                  instance.depth))
                }
                // A harness carries the members of its type; a port, sheet entry or net label on it joins each member as
                // `Name.Member` (PCB nets such as `DDS_Profile0.P2`).
                let harnessType = group.layer == .harness
                    ? group.namers.lazy.map { sheet.namers[$0].harnessType }.first { !$0.isEmpty } ?? group.harnessType : ""
                // A bus's line name: its first range net label in natural order, else its first range name (record order must not decide).
                let ranged = group.layer == .bus ? group.namers.map { sheet.namers[$0] }.filter { Self.expand($0.name) != nil } : []
                let lineName = group.layer == .bus
                    ? (ranged.contains { $0.kind == .netLabel } ? ranged.filter { $0.kind == .netLabel } : ranged).map(\.name).min { Self.natural($0, $1) || (!Self.natural($1, $0) && $0 < $1) } : harnessType
                // Rank join needs one reference range: the line's own, when every range on the bus has its width.
                // ponytail: a bus mixing widths joins by plain index (as the native tool does) and "Mismatched bus widths" reports it;
                // per-width ranks would need to know how the native tool joins such a bus.
                let reference = Set(ranged.compactMap { Self.expand($0.name)?.count }).count == 1 ? lineName.flatMap(Self.expand) : nil
                if let lineName, !lineName.isEmpty {
                    for w in group.wires + group.namers.map({ sheet.namers[$0].id }) { result.groupByObject[i, default: [:]][w] = lineName }
                }
                for n in group.namers {
                    let namer = sheet.namers[n]
                    if namer.kind == .sheetEntry, let symbol = namer.symbol, let inner = SheetInstanceGraph.repeatedEntry(namer.name),
                       case let copies = graph.copies(of: i, symbol: symbol), copies.count > 1 {
                        // `Repeat(X)` on a Repeat symbol: each copy's port X gets its own net. On a bus, the copy with index r
                        // joins the member numbered r (ENC[3..1]: ENC1 goes to M1 whatever the label's order), a missing one
                        // is an issue; on a wire, it joins and names (as a sheet entry) the net of the wire's label (else X)
                        // with r appended (ODrive Inverter: wire PWM_AH, copies on PWM_AH1..3, members of the bus PWM_AH[1..3]).
                        let members = group.layer == .bus ? lineName.flatMap(Self.expand) : nil
                        let label = group.namers.lazy.map { sheet.namers[$0] }.first { $0.kind == .netLabel }?.name ?? inner
                        for (k, child) in copies.enumerated() {
                            let r = graph.instances[child].repeatIndex ?? k + 1
                            if let members {
                                guard let member = members.first(where: { $0.0 == r }) else {
                                    result.issues.append("\(instance.sheet): \(namer.name) has no member \(r) on bus \(lineName ?? "") for \(graph.instances[child].symbol ?? "copy \(r)")")
                                    continue
                                }
                                attach(namer, name: member.1, to: id(.init(instance: Int32(i), group: Int32(g), element: "#\(member.0)")), names: true,
                                       only: child, port: inner)
                            } else {
                                let node = id(.init(instance: Int32(i), group: Int32(g), element: "R\(r)"))
                                join((scope == .global ? "N:" : "N\(i):") + (label + String(r)).uppercased(), node)
                                attach(namer, name: label + String(r), to: node, names: true, only: child, port: inner)
                            }
                        }
                    } else if group.layer == .harness, [.port, .sheetEntry, .netLabel].contains(namer.kind) {
                        var type = namer.harnessType.isEmpty ? harnessType : namer.harnessType
                        // A sheet entry's stored harness type can be stale; the child's port of the same name defines
                        // it (DM3370: entry LCD_CTRL still says USB_DRP_CTRL, its port and the PCB say LCD_CTRL).
                        if namer.kind == .sheetEntry, let symbol = namer.symbol, let child = graph.child(of: i, symbol: symbol),
                           let port = sheets[graph.sheetOf[child]].connectivity.namers.first(where: {
                               $0.kind == .port && !$0.harnessType.isEmpty && $0.name.caseInsensitiveCompare(namer.name) == .orderedSame }) {
                            type = port.harnessType
                        }
                        for member in harness[type.uppercased()] ?? [] {
                            let n = id(.init(instance: Int32(i), group: Int32(g), element: "H:" + member.uppercased()))
                            attach(namer, name: namer.name + "." + member, to: n, names: true); addGroup(type, harness: true, n)
                        }
                    } else if group.layer == .bus, let members = Self.expand(namer.name) {
                        // One width on the whole bus: join by rank, whatever the indices (entry A[0..1] on a bus labelled B[2..3]: A0 is
                        // B2) or the written direction. The lowest index is the base: an assumption, as nothing tests a
                        // reversed range against an offset one.
                        let offset = reference.map { $0.map(\.0).min()! - members.map(\.0).min()! } ?? 0
                        for (index, member) in members {
                            let n = id(.init(instance: Int32(i), group: Int32(g), element: "#\(index + offset)"))
                            attach(namer, name: member, to: n, names: true); addGroup(namer.name, harness: false, n)
                        }
                    } else { attach(namer, name: namer.name, to: base, names: true) }
                }
                for entry in group.harnessEntries {
                    let n = id(.init(instance: Int32(i), group: Int32(g), element: "H:" + entry.name.uppercased()))
                    union(id(.init(instance: Int32(i), group: Int32(entry.group), element: "")), n)
                    if !group.harnessType.isEmpty { addGroup(group.harnessType, harness: true, n) }
                }
            }
        }
        for peers in crossSheets.values {
            for peer in peers.dropFirst() { union(peers[0].node, peer.node) }
        }
        // A net label or port joins the global power net of the same name.
        for name in powerNames { for n in localByName[name] ?? [] { join("P:" + name, n) } }

        // Nets: every root holding a pin or a namer, pins first. Hidden pins alone (no wire, namer or harness entry; a hidden
        // power pin has its namer) are on no net, as in Altium 26.1.1 (azure-mt3620 Q4-4, Q5-4: no net in its project netlist).
        var netOf: [Int: Int] = [:]
        func net(_ n: Int) -> Int {
            let root = find(n)
            if let k = netOf[root] { return k }
            netOf[root] = result.nets.count; result.nets.append(.init(name: "", nameSource: "", members: [], namers: [], pcbNets: [])); result.depths.append([])
            return result.nets.count - 1
        }
        for i in instances.indices {
            let sheet = sheets[graph.sheetOf[i]].connectivity
            for (g, group) in sheet.groups.enumerated() where !group.pins.isEmpty
                && !(group.wires.isEmpty && group.namers.isEmpty && group.harnessEntries.isEmpty && group.pins.allSatisfy { sheet.pins[$0].hidden }) {
                let k = net(id(.init(instance: Int32(i), group: Int32(g), element: "")))
                for p in group.pins {
                    let pin = sheet.pins[p], c = componentAt[i][pin.component]
                    guard c >= 0 else { continue }
                    for pad in sheet.components[pin.component].pads(ofPin: pin.designator) {
                        result.nets[k].members.append(.init(component: c, designator: components[c].reference, pin: pad, pinName: pin.name, id: pin.id, electrical: pin.electrical))
                        result.partPins.append((c, pad, pin.name, k))
                    }
                }
            }
        }
        for item in named { let k = net(item.node); result.nets[k].namers.append(item.namer); result.depths[k].append(item.depth) }
        result.groupNets = instances.indices.map { i in
            sheets[graph.sheetOf[i]].connectivity.groups.indices.map { g in
                node[.init(instance: Int32(i), group: Int32(g), element: "")].flatMap { netOf[find($0)] }
            }
        }
        result.groupMembers = groupNodes.mapValues { $0.compactMap { netOf[find($0)] } }
        result.memberNets = result.groupNets.map { $0.map { _ in [] } }
        for (k, n) in node where k.element.hasPrefix("#") || k.element.hasPrefix("H:") {
            if let net = netOf[find(n)] { result.memberNets[Int(k.instance)][Int(k.group)].append(net) }
        }
        return result
    }

    /// Naming, Altium's priority: net label (or power port first with PowerPortNamesTakePriority), power port, then port
    /// and sheet entry when allowed to name nets; ties go to the highest sheet with NameNetsHierarchically, then to the
    /// first name in natural order (the rule that fits goomba, OpenRex and most of Urukul: DRCTL0 over RAMP_CTL0.DRCTL,
    /// DDS_Profile0.P2 over Profile0_P2, I2C_SCL over SCL). A name from inside a channel takes the channel designator
    /// suffix (`SheetInstanceGraph.channelName`). Otherwise `Net<designator>_<pin>` of the first member in natural order
    /// (checked on goomba's reference netlist: NetC2_1 = C2.1 among C3, C4, C5, D1, U1). Members are sorted, and a pin
    /// shared by every part (part 0, often hidden power) is drawn once per placed part: one member is kept.
    static func name(_ nets: inout [Net], depths: [[Int]], graph: SheetInstanceGraph, sheets: [(name: String, connectivity: SheetConnectivity)],
                     components: [Component], options: Options, scope: NetScope) {
        func rank(_ kind: SheetConnectivity.NamerKind) -> Int? {
            switch kind {
            case .netLabel, .crossSheet: options.powerPortNamesTakePriority ? 1 : 0
            case .powerPort: options.powerPortNamesTakePriority ? 0 : 1
            case .port: options.allowPortNetNames ? 2 : nil
            case .sheetEntry: options.allowSheetEntryNetNames ? 3 : nil
            }
        }
        for k in nets.indices {
            nets[k].members.sort { $0.designator == $1.designator ? Self.natural($0.pin, $1.pin) : Self.natural($0.designator, $1.designator) }
            var keys = Set<String>()
            nets[k].members.removeAll { !keys.insert($0.key).inserted }
            var best: (rank: Int, depth: Int, name: String, kind: String, instance: Int)?
            // A label on a sheet below the root and outside channels beats labels inside channels, whatever their order
            // (Urukul: DDS_CSN0 over CSNA); a root-sheet label alone does not. Assumed from the PCB nets of two boards.
            func inChannel(_ namer: Namer) -> Bool { graph.channelCopy(around: namer.instance) != nil }
            let outside = nets[k].namers.contains { $0.kind == .netLabel && $0.names && !$0.name.isEmpty && graph.instances[$0.instance].parent != nil && !inChannel($0) }
            for (namer, depth) in zip(nets[k].namers, depths[k]) where namer.names && !namer.name.isEmpty {
                guard let r = rank(namer.kind), !(outside && namer.kind == .netLabel && inChannel(namer)) else { continue }
                let candidate = (r, options.nameNetsHierarchically ? depth : 0, namer.name, namer.kind.rawValue, namer.instance)
                if best == nil || (candidate.0, candidate.1) < (best!.rank, best!.depth)
                    || ((candidate.0, candidate.1) == (best!.rank, best!.depth) && Self.natural(candidate.2, best!.name)) { best = candidate }
            }
            if let best {
                nets[k].name = best.name; nets[k].nameSource = best.kind
                if best.kind != SheetConnectivity.NamerKind.powerPort.rawValue, let suffixed = graph.channelName(best.name, on: best.instance) {
                    nets[k].name = suffixed
                }
                if options.appendSheetNumberToLocalNets, best.kind == SheetConnectivity.NamerKind.netLabel.rawValue, scope != .global,
                   let instance = Set(nets[k].namers.map(\.instance)).first, Set(nets[k].namers.map(\.instance)).count == 1,
                   !nets[k].namers.contains(where: { $0.kind == .powerPort || $0.kind == .port }) {
                    let sheet = sheets[graph.sheetOf[instance]].connectivity
                    nets[k].name += "_" + (sheet.objects.parameterValues(of: Self.root(of: sheet))["SHEETNUMBER"] ?? String(instance + 1))
                }
            } else if !nets[k].members.isEmpty {
                let first = nets[k].members.map { (components[$0.component].netReference ?? $0.designator, $0.pin) }
                    .min { $0.0 == $1.0 ? Self.natural($0.1, $1.1) : Self.natural($0.0, $1.0) }!
                nets[k].name = "Net\(first.0)_\(first.1)"; nets[k].nameSource = "automatic"
            }
        }
    }

    /// Sheet spans (Net Probe tiles): each group's wires, pins and namers, plus namers joining through a bus or harness member.
    static func spans(_ nets: inout [Net], groupNets: [[Int?]], graph: SheetInstanceGraph, sheets: [(name: String, connectivity: SheetConnectivity)],
                      components: [Component]) {
        var spans = Array(repeating: [Int: (objects: [SchematicNodeID], box: BoundingBox, pins: Int)](), count: nets.count)
        for i in graph.instances.indices {
            let sheet = sheets[graph.sheetOf[i]].connectivity
            for (g, group) in sheet.groups.enumerated() {
                guard let k = groupNets[i][g] else { continue }
                spans[k][i, default: ([], .empty, 0)].objects += group.wires + group.pins.map { sheet.pins[$0].id } + group.namers.map { sheet.namers[$0].id }
                spans[k][i]!.box.formUnion(group.box)
            }
        }
        for k in nets.indices {
            for namer in nets[k].namers {
                spans[k][namer.instance, default: ([], .empty, 0)].objects.append(namer.id)
                spans[k][namer.instance]!.box.add(x: namer.location.x, y: namer.location.y)
            }
            for m in nets[k].members { spans[k][components[m.component].instance, default: ([], .empty, 0)].pins += 1 }
            nets[k].sheets = spans[k].keys.sorted().map { i in
                .init(instance: i, pins: spans[k][i]!.pins, bounds: spans[k][i]!.box, objects: Array(Set(spans[k][i]!.objects)))
            }
        }
    }

    /// The nets kept (with members or a name), sorted by name, and each merge-stage index to its final one. Same-named
    /// sheet-local nets (D0 on two sheets) stay distinct.
    static func ordered(_ nets: [Net]) -> (nets: [Net], final: [Int: Int]) {
        let kept = nets.indices.filter { !(nets[$0].members.isEmpty && nets[$0].name.isEmpty) }.sorted { Self.natural(nets[$0].name, nets[$1].name) }
        var final: [Int: Int] = [:]
        for (k, old) in kept.enumerated() { final[old] = k }
        return (kept.map { nets[$0] }, final)
    }

    /// The lookups by final net index: bus and harness member nets, the net of each pin and probed object, each part's pads.
    static func indexes(_ nets: [Net], final: [Int: Int], merged: Merged)
        -> (groups: [String: [Int]], netByPin: [String: Int], netByObject: [Int: [SchematicNodeID: Int]], pins: [Int: [(pad: String, name: String, net: Int)]]) {
        var groups: [String: [Int]] = [:]
        for (key, members) in merged.groupMembers {
            groups[key] = Set(members.compactMap { final[$0] }.filter { !nets[$0].name.isEmpty })
                .sorted { nets[$0].name == nets[$1].name ? $0 < $1 : Self.natural(nets[$0].name, nets[$1].name) }
        }
        var netByPin: [String: Int] = [:], netByObject: [Int: [SchematicNodeID: Int]] = [:], pins: [Int: [(pad: String, name: String, net: Int)]] = [:]
        for p in merged.partPins {
            guard let k = final[p.net], !(pins[p.component]?.contains { $0.pad == p.pad } ?? false) else { continue }
            pins[p.component, default: []].append((p.pad, p.name, k))
        }
        for (k, n) in nets.enumerated() {
            for m in n.members { netByPin[m.key] = k }
            for span in n.sheets { for o in span.objects { netByObject[span.instance, default: [:]][o] = k } }
        }
        return (groups, netByPin, netByObject, pins)
    }

    /// PCB join: components by unique-ID path (the other parts of a multi-part component share the linked part's
    /// footprint), then each net's PCB nets by its members' pads. PCB designators can repeat (a logical SOURCEDESIGNATOR
    /// fallback, pasted parts), so pads are found by PCB component unique ID.
    static func link(_ components: inout [Component], _ nets: inout [Net], _ pcb: PCBSide) {
        var byPath: [String: PCBSide.Component] = [:]
        for c in pcb.components where !c.uniqueID.isEmpty { byPath[c.sourceUniqueID.uppercased()] = c }
        var byReference: [String: PCBSide.Component] = [:]
        for i in components.indices {
            guard let c = byPath[components[i].uniqueIDPath] else { continue }
            components[i].pcbDesignator = c.designator; components[i].pcbUniqueID = c.uniqueID
            byReference[components[i].reference] = c
        }
        for i in components.indices where components[i].pcbUniqueID == nil {
            guard let c = byReference[components[i].reference] else { continue }
            components[i].pcbDesignator = c.designator; components[i].pcbUniqueID = c.uniqueID
        }
        for k in nets.indices {
            nets[k].pcbNets = Array(Set(nets[k].members.compactMap { m in components[m.component].pcbUniqueID.flatMap { pcb.padNet[$0 + "." + m.pin] } }))
                .sorted(by: Self.natural)
        }
    }

    /// The navigator's lists: buses and harnesses with member nets, then power and other named nets; same-named nets
    /// (sheet-local ones in a hierarchical design) are listed apart, each by its key.
    static func netList(_ nets: [Net], groups: [String: [Int]], groupNames: [String: (name: String, harness: Bool)], graph: SheetInstanceGraph,
                        key: (Int) -> String) -> NetList {
        var list = NetList()
        func listed(harness: Bool) -> [String] {
            groupNames.filter { $0.value.harness == harness && groups[$0.key]?.isEmpty == false }.map(\.value.name).sorted(by: Self.natural)
        }
        list.buses = listed(harness: false); list.harnesses = listed(harness: true)
        var sameName: [String: Int] = [:]
        for n in nets { sameName[n.name.uppercased(), default: 0] += 1 }
        for (k, n) in nets.enumerated() where n.nameSource != "automatic" && !n.name.isEmpty {
            let place = n.sheets.first.map { graph.instances[$0.instance] }.map { $0.sheet + ($0.channel.map { " (\(Self.alpha($0)))" } ?? "") } ?? ""
            let entry = NetList.Entry(name: sameName[n.name.uppercased()]! > 1 ? n.name + " · " + place : n.name, key: key(k))
            if n.namers.contains(where: { $0.kind == .powerPort }) { list.power.append(entry) } else { list.named.append(entry) }
        }
        return list
    }

    enum CodingKeys: String, CodingKey { case options, effectiveScope, variant, variants, unmatchedNotFitted, instances, components, nets, netClasses, componentClasses, pcb, check, violations, issues, timing }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(options, forKey: .options); try c.encode(effectiveScope, forKey: .effectiveScope)
        try c.encodeIfPresent(variant, forKey: .variant); try c.encode(variants, forKey: .variants)
        try c.encode(unmatchedNotFitted, forKey: .unmatchedNotFitted); try c.encode(instances, forKey: .instances)
        try c.encode(components, forKey: .components); try c.encode(nets, forKey: .nets); try c.encode(netClasses, forKey: .netClasses)
        try c.encode(componentClasses, forKey: .componentClasses)
        try c.encodeIfPresent(pcb, forKey: .pcb); try c.encodeIfPresent(check, forKey: .check); try c.encode(violations, forKey: .violations)
        try c.encode(issues, forKey: .issues); try c.encode(timing, forKey: .timing)
    }

    /// The net of a pin such as `U1.3`.
    public func net(ofPin key: String) -> Net? { netByPin[key].map { nets[$0] } }

    /// The sheet instance of a channel copy: its unique-ID `path` (`SheetInstance.path`) on a sheet (by file name).
    public func instance(copy path: String, sheet: String) -> Int? {
        instances.firstIndex { $0.path == path && $0.sheet.caseInsensitiveCompare(sheet) == .orderedSame }
    }

    /// Whether `i` is an instance of a sheet (by file name), and the given instance when there is one (nil: any copy).
    func on(_ i: Int, sheet: String, instance: Int?) -> Bool {
        instance.map { $0 == i } ?? (instances[i].sheet.caseInsensitiveCompare(sheet) == .orderedSame)
    }

    /// Unlinked fallback, per PCB component of one board (`uniqueID`, source name, physical name): the indices of the parts
    /// it stands for when no part links to it by unique ID. Eligible parts are those not linked to a component of this board.
    /// The source name (SOURCEDESIGNATOR) is tried only when exactly one of these PCB components carries it and an eligible
    /// part has it as reference; else the physical name. Empty when linked or unmatched. Display names stay physical.
    public func unlinkedParts(_ pcb: [(uniqueID: String, source: String, physical: String)]) -> [[Int]] {
        let ids = Set(pcb.map(\.uniqueID).filter { !$0.isEmpty })
        let linked = Set(components.compactMap(\.pcbUniqueID).filter(ids.contains))
        let eligible = Dictionary(grouping: components.indices.filter { components[$0].pcbUniqueID.map { !ids.contains($0) } ?? true },
                                  by: { components[$0].reference.uppercased() })
        let sources = Dictionary(pcb.map { ($0.source.uppercased(), 1) }, uniquingKeysWith: +)
        return pcb.map { c in
            guard c.uniqueID.isEmpty || !linked.contains(c.uniqueID) else { return [] }
            let source = c.source.uppercased()
            if !source.isEmpty, sources[source] == 1, let parts = eligible[source] { return parts }
            return eligible[c.physical.uppercased()] ?? []
        }
    }

    /// Cross-select: the PCB component a placed part on a sheet (by file name) stands for, as its linked PCB unique ID and
    /// physical designator. `instance` names a channel copy; without it a sheet placed several times answers for its first copy.
    /// An unlinked part answers with the physical designator of the compiled board's component `unlinkedParts` matches to it.
    public func pcbComponent(ofPart id: SchematicNodeID, sheet: String, instance: Int? = nil) -> (uniqueID: String?, designator: String)? {
        guard let i = components.firstIndex(where: { $0.id == id && on($0.instance, sheet: sheet, instance: instance) }) else { return nil }
        if let linked = components[i].pcbUniqueID, !linked.isEmpty { return (linked, components[i].reference) }
        let board = pcb?.components ?? []
        let match = unlinkedParts(board.map { ($0.uniqueID, $0.sourceDesignator, $0.designator) }).firstIndex { $0.contains(i) }
        return (nil, match.map { board[$0].designator } ?? components[i].reference)
    }

    /// Cross-select: the parts on a sheet (by file name; `instance`: one channel copy, else every copy) of a PCB component,
    /// every part of a multi-part one. Matched by the linked PCB unique ID; a component no part links to (another board, an
    /// unlinked part) or without a unique ID matches through `unlinkedParts` when it is on the compiled board (by unique ID,
    /// else by a unique physical designator), otherwise by physical designator.
    public func parts(ofPCBComponent uniqueID: String?, designator: String, onSheet sheet: String, instance: Int? = nil) -> [SchematicNodeID] {
        let uniqueID = uniqueID?.isEmpty == false ? uniqueID : nil
        let linked = uniqueID.map { id in components.contains { $0.pcbUniqueID == id } } ?? false
        var seen = Set<SchematicNodeID>()
        let board = pcb?.components ?? []
        let named = board.indices.filter { board[$0].designator.caseInsensitiveCompare(designator) == .orderedSame }
        // A unique ID names the compiled board's component or none (another board); only an ID-less one is found by name.
        let index: Int? = if let uniqueID { board.firstIndex { $0.uniqueID == uniqueID } } else { named.count == 1 ? named[0] : nil }
        let candidates: [Component]
        if linked {
            candidates = components.filter { $0.pcbUniqueID == uniqueID }
        } else if let index {
            candidates = unlinkedParts(board.map { ($0.uniqueID, $0.sourceDesignator, $0.designator) })[index].map { components[$0] }
        } else {
            candidates = components.filter { $0.reference.caseInsensitiveCompare(designator) == .orderedSame }
        }
        return candidates.filter { on($0.instance, sheet: sheet, instance: instance) }.map(\.id).filter { seen.insert($0).inserted }
    }

    /// The variant's Not Fitted component bodies on a board (slots of `board.bodies`), for the 3D view: bodies of PCB
    /// components whose parts (every channel copy and part, each with its own fitting) are all Not Fitted. A component a part
    /// links to by unique ID is matched by it; any other (another board of the project, an unlinked part) by
    /// `unlinkedParts`, Not Fitted only when every part with that designator is. Empty for Base. Alternate parts are not decoded.
    public func notFittedBodies(on board: Board) -> Set<UInt32> {
        guard variant != nil else { return [] }
        var byUniqueID: [String: Bool] = [:]
        for c in components {
            if let id = c.pcbUniqueID, !id.isEmpty { byUniqueID[id] = (byUniqueID[id] ?? false) || c.fitted }
        }
        let pcb = board.components.columns, slots = board.components.ids.map { Int($0.slot) }
        let fallback = unlinkedParts(slots.map { (pcb.uniqueID[$0], pcb.sourceDesignator[$0], pcb.designator[$0]) })
        let notFitted = Set(zip(slots, fallback).filter { s, parts in
            (byUniqueID[pcb.uniqueID[s]] ?? (parts.isEmpty ? nil : parts.contains { components[$0].fitted })) == false
        }.map { UInt32($0.0) })
        let owner = board.bodies.columns.header.component
        return notFitted.isEmpty ? [] : Set(board.bodies.ids.map(\.slot).filter { notFitted.contains(owner[Int($0)]) })
    }

    static func root(of sheet: SheetConnectivity) -> SchematicNodeID {
        sheet.objects.sheet.nodes.ids.first { sheet.objects.sheet.nodes[$0]?.record == .sheet } ?? sheet.objects.sheet.nodes.ids.first { _ in true }!
    }

    public static func ms(since start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// Channel letters: A..Z, then AA, AB...
    public static func alpha(_ index: Int) -> String {
        var n = index, s = ""
        repeat { s = String(UnicodeScalar(UInt8(65 + n % 26))) + s; n = n / 26 - 1 } while n >= 0
        return s
    }

    static func busRange(_ name: String) -> (base: String, first: Int, last: Int)? {
        guard name.last == "]", let open = name.lastIndex(of: "["), open != name.startIndex, !name[..<open].contains("["),
              let dots = name.range(of: "..", range: open..<name.endIndex),
              let a = Int(name[name.index(after: open)..<dots.lowerBound].trimmingCharacters(in: .whitespaces)),
              let b = Int(name[dots.upperBound..<name.index(before: name.endIndex)].trimmingCharacters(in: .whitespaces)) else { return nil }
        return (String(name[..<open]), a, b)
    }

    /// `D[0..7]` and `D[7..0]` to their members with their numeric index; nil for a name without a supported range.
    static func expand(_ name: String) -> [(Int, String)]? {
        guard let range = busRange(name), range.first >= 0, range.last >= 0 else { return nil }
        // ponytail: bus expansion is capped at 4096 members; ERC reports wider ranges instead of allocating unbounded nets.
        guard abs(range.first - range.last) < 4096 else { return nil }
        return stride(from: range.first, through: range.last, by: range.first <= range.last ? 1 : -1).map { ($0, range.base + String($0)) }
    }

    /// Natural order (digit runs compared as numbers, letters case-insensitively), without locale lookups.
    public static func natural(_ a: String, _ b: String) -> Bool {
        var i = a.utf8.makeIterator(), j = b.utf8.makeIterator()
        var x = i.next(), y = j.next()
        func digit(_ c: UInt8?) -> Bool { c.map { $0 >= 48 && $0 <= 57 } ?? false }
        while let cx = x, let cy = y {
            if digit(cx) && digit(cy) {
                var nx: [UInt8] = [], ny: [UInt8] = []
                while digit(x) { if !(nx.isEmpty && x == 48) { nx.append(x!) }; x = i.next() }
                while digit(y) { if !(ny.isEmpty && y == 48) { ny.append(y!) }; y = j.next() }
                if nx.count != ny.count { return nx.count < ny.count }
                if nx != ny { return nx.lexicographicallyPrecedes(ny) }
                continue
            }
            let ux = cx >= 97 && cx <= 122 ? cx - 32 : cx, uy = cy >= 97 && cy <= 122 ? cy - 32 : cy
            if ux != uy { return ux < uy }
            x = i.next(); y = j.next()
        }
        return x == nil && y != nil ? true : (x == nil && y == nil ? a < b : false)
    }
}

/// The PCB's electrical facts, keyed by the board version: pad nets, net classes, primitives per net per layer.
public struct PCBSide: Sendable, Codable {
    public struct Component: Codable, Sendable {
        public var designator, uniqueID, sourceUniqueID: String
        /// Key into this PCB snapshot's component geometry maps; uses the component slot when its native ID is absent.
        public var geometryKey = ""
        /// SOURCEDESIGNATOR (logical name) for the unlinked fallback; never encoded.
        public var sourceDesignator = ""
        public var comment = "", footprint = ""
        enum CodingKeys: String, CodingKey { case designator, uniqueID, sourceUniqueID, comment, footprint }
    }
    /// The net's primitives on one layer and their bounds in ticks.
    public struct Layer: Codable, Sendable {
        public var name: String
        public var layer: PcbLayer
        /// A layer of the copper stack; multi-layer pads and vias count on every copper layer they span (as the scene draws them).
        public var copper: Bool
        /// Only the net's vias and multi-layer pads pass through this layer (no track, fill, region or pad of its own).
        public var spanOnly: Bool
        public var primitives: [PrimitiveRef]
        public var bounds: BoundingBox
        /// Negative plane copper: the net's split-plane outlines on this internal plane layer (vertices; arcs as chords). The
        /// plane is all copper inside them but the other nets' clearances, which the scene does not draw (Net Probe fills it).
        public var planes: [[ScenePoint]] = []
        enum CodingKeys: String, CodingKey { case name, layer, copper, spanOnly, primitives, bounds }
    }
    public struct Net: Codable, Sendable {
        public var name: String
        /// `U1.3` per pad on a component; free pads are only in `layers`.
        public var pads: [String]
        public var classes: [String]
        /// Copper layers in stack order, then the others by layer ID.
        public var layers: [Layer]
    }
    public var components: [Component]
    /// Sorted by name.
    public var nets: [Net]
    /// `<component geometry key>.<pad>` to its net name, for component pads with a net (designators can repeat across channels;
    /// the key is the unique ID, or a per-slot key when it is absent).
    public var padNet: [String: String]

    /// Component-owned artwork by unique ID (a reserved slot key when absent), including primitives without a net; never encoded.
    public var componentPrimitives: [String: [PrimitiveRef]] = [:]
    public var componentBounds: [String: BoundingBox] = [:]
    public var componentSide: [String: PcbLayer] = [:]
    /// ActiveBOM catalog keys by component geometry key; read-only source metadata supplied by the session.
    public var componentCatalogKeys: [String: [String]] = [:]
    enum CodingKeys: String, CodingKey { case components, nets, padNet }

    /// `netClasses` is class name to member net names (`Classes6` kind 0).
    public init(board: Board, netClasses: [String: [String]] = [:]) {
        let d = board.document
        var layerName: [PcbLayer: String] = [:], stack: [PcbLayer: Int] = [:]
        for id in board.layers.ids {
            guard let l = board.layers[id] else { continue }
            layerName[l.layer] = l.name
            if let p = l.stackPosition { stack[l.layer] = p }
        }
        let multiLayer = PcbLayer(0x0103000F)
        if stack.isEmpty { stack = [PcbLayer(0x01000001): 0, PcbLayer(0x0100FFFF): 1] }
        let copper = stack.keys.sorted { stack[$0]! < stack[$1]! }
        let polygonNet = board.polygons.columns.net
        var componentName: [UInt32: (designator: String, uniqueID: String, geometryKey: String)] = [:]
        var sides: [String: PcbLayer] = [:]
        let comments = TextResolver().componentComments(in: board)
        components = board.components.ids.compactMap { id in
            guard let c = board.components[id] else { return nil }
            // Missing native IDs must still keep each component slot's geometry separate.
            let key = c.uniqueID.isEmpty ? "\0slot:\(id.slot)" : c.uniqueID
            componentName[id.slot] = (c.designator, c.uniqueID, key)
            sides[key] = c.layer
            return .init(designator: c.designator, uniqueID: c.uniqueID, sourceUniqueID: c.sourceUniqueID, geometryKey: key, sourceDesignator: c.sourceDesignator,
                         comment: comments[id.slot] ?? "", footprint: c.pattern)
        }
        componentSide = sides
        var nets: [UInt32: Net] = [:], layers: [UInt32: [PcbLayer: (refs: [PrimitiveRef], box: BoundingBox, own: Bool, planes: [[ScenePoint]])]] = [:]
        for id in board.nets.ids { if let n = board.nets[id] { nets[id.slot] = .init(name: n.name, pads: [], classes: [], layers: []) } }
        var padNet: [String: String] = [:]
        let vias = board.vias.columns
        for (k, (_, table)) in board.primitiveTables.enumerated() {
            let kind = PrimitiveKind(rawValue: UInt8(k))!, header = table.header, bounds = PrimitiveBounds.reader(kind, of: board)
            for s in 0..<table.slotCount where table.isLive(s) {
                // As the scene: a polygon's pieces take its net.
                var net = header.net[s]
                if net == .max, header.polygon[s] != .max, Int(header.polygon[s]) < polygonNet.count { net = polygonNet[Int(header.polygon[s])] }
                let component = componentName[header.component[s]]
                guard nets[net] != nil || component != nil else { continue }
                let layer = header.layer[s], ref = PrimitiveRef(kind, UInt32(s)), box = bounds(s)
                if let component {
                    componentPrimitives[component.geometryKey, default: []].append(ref)
                    componentBounds[component.geometryKey, default: .empty].formUnion(box)
                }
                guard nets[net] != nil else { continue }
                let spanned: [PcbLayer]
                if kind == .vias, let a = copper.firstIndex(of: vias.startLayer[s]), let b = copper.firstIndex(of: vias.endLayer[s]) {
                    spanned = Array(copper[min(a, b)...max(a, b)])
                } else { spanned = layer == multiLayer && kind == .pads ? copper : [layer] }
                for l in spanned {
                    layers[net, default: [:]][l, default: ([], .empty, false, [])].refs.append(ref); layers[net]![l]!.box.formUnion(box)
                    if l == layer { layers[net]![l]!.own = true }
                }
                if kind == .pads, let component = componentName[header.component[s]], let pad = ID<Pad>(d, UInt32(s)).flatMap({ board.pads[$0] }) {
                    nets[net]!.pads.append(component.designator + "." + pad.designator); padNet[component.geometryKey + "." + pad.designator] = nets[net]!.name
                }
            }
        }
        // A net's split plane makes its plane layer its own copper (negative plane: no primitives of its own there).
        for id in board.polygons.ids {
            guard let p = board.polygons[id], p.isSplitPlane, !p.shelved, let net = p.net?.slot, nets[net] != nil, stack[p.layer] != nil else { continue }
            let outline = board.shapeOutlines[p.outline].map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
            guard outline.count >= 3 else { continue }
            var box = BoundingBox.empty
            for v in outline { box.formUnion(.init(minX: Int64(v.x), minY: Int64(v.y), maxX: Int64(v.x), maxY: Int64(v.y))) }
            layers[net, default: [:]][p.layer, default: ([], .empty, false, [])].own = true
            layers[net]![p.layer]!.box.formUnion(box); layers[net]![p.layer]!.planes.append(outline)
        }
        for (net, byLayer) in layers {
            nets[net]!.layers = byLayer.map { l, v in
                .init(name: layerName[l] ?? "0x" + String(l.rawValue, radix: 16, uppercase: true), layer: l, copper: stack[l] != nil, spanOnly: !v.own,
                      primitives: v.refs, bounds: v.box, planes: v.planes)
            }.sorted { (stack[$0.layer] ?? Int.max, $0.layer.rawValue) < (stack[$1.layer] ?? Int.max, $1.layer.rawValue) }
        }
        var classesOf: [String: [String]] = [:]
        for (name, members) in netClasses { for m in members { classesOf[m.uppercased(), default: []].append(name) } }
        self.nets = nets.values.map { n in
            var n = n
            n.pads.sort(by: CompiledProject.natural); n.classes = (classesOf[n.name.uppercased()] ?? []).sorted()
            return n
        }.sorted { CompiledProject.natural($0.name, $1.name) }
        self.padNet = padNet
    }
}
