import Foundation
import SwiftiumModel

/// A complete, immutable output set. No source document bytes are changed.
public struct PCBFabrication: Sendable {
    public struct File: Sendable {
        public let name, function, polarity: String
        public let data: Data
        public let layer: GerberLayerID?
        init(name: String, function: String, polarity: String, data: Data, layer: GerberLayerID? = nil) {
            self.name = name; self.function = function; self.polarity = polarity; self.data = data; self.layer = layer
        }
    }
    public struct DrillTool: Codable, Sendable, Equatable {
        public let file: String
        public let diameterMM: Double
        public let hits: Int
        public init(file: String, diameterMM: Double, hits: Int) { self.file = file; self.diameterMM = diameterMM; self.hits = hits }
    }
    public let files: [File]
    public let drills: [DrillTool]
    /// Mutable so the session can add import warnings about streams the generator never reads.
    public var warnings: [String]

    /// `includeUnconnectedMidLayerPads: false` drops inner pad/via lands without local same-net copper, as Altium's
    /// Gerber output option `IncludeUnconnectedMidLayerPads=False` does; outer lands, masks, paste and drills are unchanged.
    /// `cutouts` subtract from the non-zero Board6 union; strict profiles retain exact arcs.
    public init(board: Board, outline: [ShapeVertex], cutouts: [[[ContourPoint]]] = [], origin: ScenePoint, name: String, creationDate: Date = Date(), text: PCBTextContext = .init(),
                includeUnconnectedMidLayerPads: Bool = true) throws {
        guard !name.isEmpty, name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "-_".unicodeScalars.contains($0) }),
              origin.x.isFinite, origin.y.isFinite, abs(origin.x) <= 0x1p50, abs(origin.y) <= 0x1p50 else {
            throw CommandError.invalidArgument("Invalid fabrication name or origin")
        }
        let scene = PCBScene(board, includeUnconnectedMidLayerPads: includeUnconnectedMidLayerPads, artwork: true, negativePlaneArtwork: true, stopsWhenCancelled: true, text: text)
        try Task.checkCancellation()
        guard board.pads.ids.allSatisfy({ board.pads[$0]!.holeSize >= 0 }), board.vias.ids.allSatisfy({ board.vias[$0]!.holeSize >= 0 }) else {
            throw CommandError.invalidArgument("Negative fabrication hole size")
        }
        // The files hold what the scene draws: scene issues (including the board's corrupt mask/plane side-table records,
        // which reach them through the mask and plane resolvers) are warnings, never refusals. These are not warned:
        // viewer-only notes, cutout regions (not artwork), and the counted `omitted` lines below.
        let silent = ["Prototype: negative planes", "Region kind 1 ", "Region kind 2 not drawn",
                      "Zero-width line not drawn"]
        let tables: [PrimitiveKind: any PrimitiveTable] = [.tracks: board.tracks, .arcs: board.arcs, .fills: board.fills, .pads: board.pads,
            .vias: board.vias, .regions: board.regions, .shapeBasedRegions: board.shapeBasedRegions, .texts: board.texts]
        let names = Dictionary(board.layers.ids.compactMap { board.layers[$0] }.map { ($0.layer, $0.name) }, uniquingKeysWith: { a, _ in a })
        // Objects left out by a rule that native Gerbers confirm only on `evidenced` layers.
        func omitted(_ prefix: String, evidenced: Set<UInt32>, _ what: String) -> [String] {
            var counts: [PcbLayer: Int] = [:]
            for issue in scene.issues where issue.message.hasPrefix(prefix) {
                guard let ref = issue.object?.pcb, let table = tables[ref.kind], Int(ref.slot) < table.slotCount else { continue }
                let layer = table.header.layer[Int(ref.slot)]
                if !evidenced.contains(layer.rawValue) { counts[layer, default: 0] += 1 }
            }
            let list = counts.keys.sorted { $0.rawValue < $1.rawValue }.map { "\(names[$0].flatMap { $0.isEmpty ? nil : $0 } ?? String(format: "layer 0x%08X", $0.rawValue)) (\(counts[$0]!))" }
            return list.isEmpty ? [] : ["\(counts.values.reduce(0, +)) \(what) not drawn on \(list.joined(separator: ", "))"]
        }
        warnings = (board.copperLayers.count > 2 ? [includeUnconnectedMidLayerPads
                ? "Inner pad and via lands in the design's saved removed-land maps are removed; other unused inner lands are kept."
                : "Inner pad and via lands in the design's saved removed-land maps or without local same-net copper contact are removed."] : [])
            + Set(scene.issues.map(\.message).filter { message in !silent.contains { message.hasPrefix($0) } }).sorted()
            + omitted("Zero-width line not drawn", evidenced: [0x01030008], "zero-width lines")
            + omitted("Region kind 2 not drawn", evidenced: [0x0103000A, 0x0103000B], "kind-2 regions")
            + (scene.objects.contains { $0.layer == PcbLayer(0x0103000E) }
                ? ["Drill drawing artwork, including generated .LEGEND tables and drill notes, is not exported; NC drill files are exported separately."] : [])
            + (cutouts.isEmpty ? [] : ["Board cutouts subtract from the board shape; strict profiles retain independent closed contours."])
        var files: [File] = [], tools: [DrillTool] = []
        var profileIssues: [String] = []
        let rings = PCB3DScene.cutoutRings(cutouts, issues: &profileIssues)
        let copper = board.copperLayers
        let grouped = Dictionary(grouping: scene.objects.filter { object in
            if case .dimension = object.identity { return true }
            guard let ref = object.identity.pcb else { return false }
            return tables[ref.kind].map { Int(ref.slot) < $0.slotCount } ?? false
        }, by: { $0.layer.rawValue })
        let auxiliary = (6...11).map { PcbLayer(0x01030000 + UInt32($0)) }
        // The metadata catalogue and writer share mechanical eligibility, including retained empty artwork.
        let mechanical = GerberLayers.available(in: board).filter { $0.group == .mechanical }.compactMap { layer -> PcbLayer? in
            if case let .pcb(raw) = layer.id { return PcbLayer(raw) }; return nil
        }
        for layer in copper + auxiliary + mechanical {
            try Task.checkCancellation()
            let index = copper.firstIndex(of: layer), raw = layer.rawValue
            let function: String, suffix: String, negative: Bool
            if let index {
                let side = index == 0 ? "Top" : index == copper.count-1 ? "Bot" : "Inr"
                negative = raw >> 16 == 0x0101
                function = "Copper,L\(index+1),\(side),\(negative ? "Plane" : "Signal")"
                suffix = "L\(index+1)"
            } else {
                negative = raw == 0x0103000A || raw == 0x0103000B
                switch raw {
                case 0x01030006: function = "Legend,Top"; suffix = "TopLegend"
                case 0x01030007: function = "Legend,Bot"; suffix = "BottomLegend"
                case 0x01030008: function = "Paste,Top"; suffix = "TopPaste"
                case 0x01030009: function = "Paste,Bot"; suffix = "BottomPaste"
                case 0x0103000A: function = "Soldermask,Top"; suffix = "TopMask"
                case 0x0103000B: function = "Soldermask,Bot"; suffix = "BottomMask"
                default: function = "OtherDrawing,Mechanical\(raw & 0xFFFF)"; suffix = "Mechanical\(raw & 0xFFFF)"
                }
            }
            var writer = GerberWriter(function: function, negative: negative, origin: origin)
            if negative, index != nil {
                // The pullback borders the board outline and each cutout ring; an absent value is 0.
                var pullback = board.layers.ids.compactMap({ board.layers[$0] }).first(where: { $0.layer == layer })?.planePullback ?? 0
                if pullback < 0 {
                    warnings.append("Plane pullback on \(names[layer] ?? String(format: "layer 0x%08X", raw)) is invalid (\(pullback)); 0 used")
                    pullback = 0
                }
                if pullback > 0 {
                    // The same rings as the profile (short and inner rings are not cut).
                    for ring in rings {
                        for i in ring.indices {
                            let a = ring[i], b = ring[(i + 1) % ring.count]
                            try writer.track(a, b, width: Double(pullback) * 2, function: "Other,PlaneClearance")
                        }
                    }
                    for i in outline.indices {
                        let a = outline[i], b = outline[(i + 1) % outline.count]
                        if a.isArc {
                            let start = a.startAngle * .pi / 180
                            let forward = hypot(Double(a.x - a.centerX) - Double(a.radius) * cos(start), Double(a.y - a.centerY) - Double(a.radius) * sin(start)) <= 2
                            try writer.arc(center: .init(x: Double(a.centerX), y: Double(a.centerY)), radius: Double(a.radius), start: a.startAngle, end: a.endAngle, width: Double(pullback) * 2, function: "Other,PlaneClearance", clockwise: !forward)
                        } else {
                            try writer.track(.init(x: Double(a.x), y: Double(a.y)), .init(x: Double(b.x), y: Double(b.y)), width: Double(pullback) * 2, function: "Other,PlaneClearance")
                        }
                    }
                }
            }
            let objects = grouped[raw] ?? []
            let inversions = scene.textKnockouts.keys.sorted { $0.slot < $1.slot }.filter { board.texts.header.layer[Int($0.slot)].rawValue == raw }
                .compactMap { scene.textKnockouts[$0] }
            let knockoutFunction = index != nil ? "NonConductor" : raw >> 16 == 0x0102 ? "Other,Drawing" : "Material"
            for inversion in inversions { try writer.region([inversion.rectangle],function:knockoutFunction) }
            var cleared = false
            // Objects the viewer could not clip against the glyphs stay whole there, so they follow the clear glyphs here.
            let whole = { (o: PCBSceneObject) in o.identity.pcb.map(scene.unclippedByKnockout.contains) == true }
            for object in scene.unclippedByKnockout.isEmpty ? objects : objects.filter({ !whole($0) }) + objects.filter(whole) {
                if object.identity.pcb.flatMap({ scene.textKnockouts[$0] }) != nil { continue }
                var aperture: Bool
                switch object.geometry { case .track, .arc, .pad: aperture = true; case let .text(line): aperture = line.kind == 0; default: aperture = false }
                if whole(object) { aperture = true }
                if aperture, !cleared {
                    try writer.knockout(inversions.flatMap(\.glyphs),function:knockoutFunction); cleared = true
                }
                try Task.checkCancellation()
                let apertureFunction: String
                if negative, index != nil {
                    apertureFunction = "Other,PlaneClearance"
                } else if index != nil {
                    switch object.identity.kind {
                    case .vias: apertureFunction = "ViaPad"
                    case .pads:
                        let slot = Int(object.identity.pcb!.slot)
                        if board.pads.columns.holeSize[slot] > 0, !board.pads.columns.plated[slot] { apertureFunction = "WasherPad" }
                        else { apertureFunction = object.multiLayer ? "ComponentPad" : "SMDPad,CuDef" }
                    case .texts: apertureFunction = "NonConductor"
                    default: apertureFunction = "Conductor"
                    }
                } else { apertureFunction = index == nil && raw >> 16 == 0x0102 ? "Other,Drawing" : "Material" }
                try writer.draw(object.geometry, function: apertureFunction)
            }
            if !cleared { try writer.knockout(inversions.flatMap(\.glyphs),function:knockoutFunction) }
            files.append(.init(name: name + "-" + suffix + ".gbr", function: function, polarity: negative ? "Negative" : "Positive", data: writer.data, layer: .pcb(raw)))
        }
        // Board6 edges start at their vertex.
        guard outline.count >= 3 else { throw CommandError.invalidArgument("Fabrication export requires a saved board outline") }
        var vertices = outline
        if vertices.first?.x == vertices.last?.x, vertices.first?.y == vertices.last?.y { vertices.removeLast() }
        let points = try PCB3DScene.outlinePoints(vertices)
        // A Board6 outline the 3D board shape rejects (split, emptied, crossing) is written as saved, with the 3D viewer's issue.
        var shape: [[ScenePoint]] = []
        do { shape = try PCB3DScene.boardShape(points, cutouts: rings) } catch { profileIssues.append("Board outline rejected: \(error).") }
        warnings += profileIssues
        // Preserve exact arcs and the existing program whenever the strict source path is valid.
        let strict = shape.isEmpty || (try? SceneTriangulation.triangulate([points] + rings)) != nil
        var profile = GerberWriter(function: "Profile,NP", origin: origin)
        var profileBounds = SceneBounds.empty
        if strict {
            for (i, v) in vertices.enumerated() {
                let a = ScenePoint(x: Double(v.x), y: Double(v.y)), next = vertices[(i+1)%vertices.count]
                let b = ScenePoint(x: Double(next.x), y: Double(next.y))
                if v.isArc {
                    let arc = SceneGeometry.arc(center: .init(x: Double(v.centerX), y: Double(v.centerY)), radius: Double(v.radius), startAngle: v.startAngle, endAngle: v.endAngle, width: 0)
                    for point in arc.boundsCorners { profileBounds.include(point) }
                    let start = v.startAngle * .pi/180
                    let forward = hypot(a.x-Double(v.centerX)-Double(v.radius)*cos(start), a.y-Double(v.centerY)-Double(v.radius)*sin(start)) <= 2
                    try profile.arc(center: .init(x: Double(v.centerX), y: Double(v.centerY)), radius: Double(v.radius), start: v.startAngle, end: v.endAngle,
                                    width: 1/0.00000254*0.001, function: "Profile", clockwise: !forward)
                } else { profileBounds.include(a); profileBounds.include(b); try profile.track(a, b, width: 1/0.00000254*0.001, function: "Profile") }
            }
            for ring in rings {
                for (i, a) in ring.enumerated() { try profile.track(a, ring[(i+1)%ring.count], width: 1/0.00000254*0.001, function: "Profile") }
            }
        } else {
            for ring in shape {
                for (i, a) in ring.enumerated() {
                    profileBounds.include(a)
                    try profile.track(a, ring[(i+1)%ring.count], width: 1/0.00000254*0.001, function: "Profile")
                }
            }
        }
        files.append(.init(name: name + "-Profile.gbr", function: "Profile,NP", polarity: "Positive", data: profile.data, layer: .profile))
        let drilled = try Self.drillFiles(board, origin: origin, name: name)
        files += drilled.files; tools += drilled.tools; warnings += drilled.warnings
        struct Job: Encodable {
            struct HeaderValue: Encodable {
                struct Software: Encodable { let Vendor = "Swiftium", Application = "Swiftium", Version = "1" }
                let GenerationSoftware = Software()
                let CreationDate: String
            }
            struct Attribute: Encodable { let Path, FileFunction, FilePolarity, FileFormat: String }
            struct Specs: Encodable {
                struct SizeValue: Encodable { let X, Y: Double }
                let Size: SizeValue
                let LayerNumber: Int
            }
            let Header: HeaderValue
            let GeneralSpecs: Specs
            let FilesAttributes: [Attribute]
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let job = Job(Header: .init(CreationDate: ISO8601DateFormatter().string(from: creationDate)), GeneralSpecs: .init(Size: .init(X: profileBounds.width*0.00000254, Y: profileBounds.height*0.00000254), LayerNumber: copper.count),
                      FilesAttributes: files.map { .init(Path: $0.name, FileFunction: $0.function, FilePolarity: $0.polarity, FileFormat: $0.name.hasSuffix(".drl") ? "NC" : "Gerber") })
        files.append(.init(name: name + ".gbrjob", function: "job", polarity: "Positive", data: try encoder.encode(job) + Data([10])))
        self.files = files; drills = tools
    }

    /// The NC drill tools a full export lists in `drills`, without building the films (fabrication drawing drill table).
    /// Each tool comes with its hit centres in board ticks (a slot's centre).
    public static func drillTools(_ board: Board, origin: ScenePoint) throws -> [(tool: DrillTool, centers: [ScenePoint])] {
        let drilled = try drillFiles(board, origin: origin, name: "Board")
        return Array(zip(drilled.tools, drilled.centers)).map { (tool: $0.0, centers: $0.1) }
    }
    /// One drilled hole in board ticks: a round hole has equal ends, a slot runs between its two end centres.
    public struct DrillHole: Sendable, Equatable {
        public let start, end: ScenePoint
        public let diameter: Double
        /// Drilled through every copper layer (not blind or buried).
        public let through: Bool
    }
    /// Every hole the NC drill files drill (same filtering and merging), for the STEP board body, with the drill files' warnings.
    /// `pads` keeps a pad's hole (`free`: the pad has no component; `mechanical`: the pad is on a mechanical layer, which the drill
    /// files never drill); vias are always kept.
    public static func drillHoles(_ board: Board, pads: (_ free: Bool, _ mechanical: Bool) -> Bool = { !$1 }) throws -> (holes: [DrillHole], warnings: [String]) {
        let drilled = try drillFiles(board, origin: .init(x: 0, y: 0), name: "Board", pads: pads)
        return (drilled.holes, drilled.warnings)
    }
    private static func drillFiles(_ board: Board, origin: ScenePoint, name: String, pads keep: (_ free: Bool, _ mechanical: Bool) -> Bool = { !$1 }) throws -> (files: [File], tools: [DrillTool], warnings: [String], centers: [[ScenePoint]], holes: [DrillHole]) {
        struct Group: Hashable { let plated: Bool; let first, last: Int; let slot: Bool }
        struct Hit { let center: ScenePoint; let diameter, length, rotation: Double }
        var groups: [Group: [Hit]] = [:]
        let copper = board.copperLayers
        var undrilled: [String] = [], seen: Set<String> = []
        // A slot shorter than its width is the round hole the scene draws (its size is the larger of the two).
        func add(_ center: ScenePoint, diameter: Int64, length: Int64, rotation: Double, plated: Bool, first: Int, last: Int, shape: UInt8, ref: String) {
            guard diameter > 0, shape == 0 || shape == 2, SceneAngle.rotation(rotation) != nil else { undrilled.append(ref); return }
            // Coincident identical holes drill once, as the 3D view merges them: keyed by effective geometry
            // (a round hole has no rotation or stored length; a slot is its diameter and unordered endpoints).
            let isSlot = shape == 2 && length > diameter
            var geometry = "\(center.x),\(center.y)"
            if isSlot {
                let d = Double(length - diameter) / 2, r = rotation * .pi / 180
                let ends = [(center.x - d * cos(r), center.y - d * sin(r)), (center.x + d * cos(r), center.y + d * sin(r))].sorted { $0 < $1 }
                geometry = ends.map { "\($0.0.rounded()),\($0.1.rounded())" }.joined(separator: ";")
            }
            guard seen.insert("\(geometry),\(diameter),\(isSlot),\(first),\(last),\(plated)").inserted else { return }
            groups[.init(plated: plated, first: first, last: last, slot: shape == 2 && length > diameter), default: []]
                .append(.init(center: center, diameter: Double(diameter), length: Double(max(length, diameter)), rotation: rotation))
        }
        for id in board.pads.ids {
            let pad = board.pads[id]!
            guard pad.holeSize > 0 else { continue }
            if !keep(pad.header.component.flatMap { board.components[$0] } == nil, PCBPadDrill.isMechanical(pad.header.layer)) { continue }
            let stack = pad.stack.flatMap { Int($0) < board.padStacks.count ? board.padStacks[Int($0)] : nil }
            add(.init(x: Double(pad.x), y: Double(pad.y)), diameter: pad.holeSize, length: stack?.slotLength ?? pad.holeSize,
                rotation: pad.rotation+(stack?.slotRotation ?? 0), plated: pad.plated, first: 1, last: copper.count, shape: stack?.holeShape ?? 0, ref: "Pad(\(id.slot))")
        }
        for id in board.vias.ids {
            let via = board.vias[id]!
            guard via.holeSize > 0 else { continue }
            // A span outside the copper stack drills through the whole stack, as the 3D view draws it.
            let span = PCBPadDrill.viaSpan(via) { copper.firstIndex(of: $0).map { $0 + 1 } }
            add(.init(x: Double(via.x), y: Double(via.y)), diameter: via.holeSize, length: via.holeSize, rotation: 0,
                plated: true, first: span?.lowerBound ?? 1, last: span?.upperBound ?? copper.count, shape: 0, ref: "Via(\(id.slot))")
        }
        var files: [File] = [], tools: [DrillTool] = [], centers: [[ScenePoint]] = [], holes: [DrillHole] = []
        for group in groups.keys.sorted(by: { a, b in
            if a.plated != b.plated { return a.plated }; if a.first != b.first { return a.first < b.first }; if a.last != b.last { return a.last < b.last }; return !a.slot && b.slot
        }) {
            let filename = "\(name)-\(group.plated ? "PTH" : "NPTH")-L\(group.first)-L\(group.last)\(group.slot ? "-slots" : "").drl"
            let hits = groups[group]!, sizes = Set(hits.map(\.diameter)).sorted()
            let writer = GerberWriter(function: "", origin: origin)
            var text = "M48\n;FILE_FORMAT=4:6\n;TYPE=\(group.plated ? "PLATED" : "NON_PLATED")\n;LAYER_PAIR=\(group.first),\(group.last)\nMETRIC,LZ\n"
            for (i, diameter) in sizes.enumerated() { text += "T\(i+1)C\(try GerberWriter.length(diameter))\n" }
            text += "%\nG90\nG05\n"
            for (i, diameter) in sizes.enumerated() {
                text += "T\(i+1)\n"
                let selected = hits.filter { $0.diameter == diameter }
                let through = group.first == 1 && group.last == copper.count
                for hit in selected {
                    if group.slot {
                        let distance = (hit.length-hit.diameter)/2, angle = hit.rotation * .pi/180
                        let a = ScenePoint(x: hit.center.x-distance*cos(angle), y: hit.center.y-distance*sin(angle))
                        let b = ScenePoint(x: hit.center.x+distance*cos(angle), y: hit.center.y+distance*sin(angle))
                        text += try writer.coordinate(a, padded: true) + "G85" + writer.coordinate(b, padded: true) + "\nG05\n"
                        holes.append(.init(start: a, end: b, diameter: hit.diameter, through: through))
                    } else {
                        text += try writer.coordinate(hit.center, padded: true) + "\n"
                        holes.append(.init(start: hit.center, end: hit.center, diameter: hit.diameter, through: through))
                    }
                }
                tools.append(.init(file: filename, diameterMM: diameter*0.00000254, hits: selected.count)); centers.append(selected.map(\.center))
            }
            text += "M30\n"
            let span = group.first == 1 && group.last == copper.count ? (group.plated ? "PTH" : "NPTH") : group.first == 1 || group.last == copper.count ? "Blind" : "Buried"
            files.append(.init(name: filename, function: "\(group.plated ? "Plated" : "NonPlated"),\(group.first),\(group.last),\(span),\(group.slot ? "Rout" : "Drill")", polarity: "Positive", data: Data(text.utf8)))
        }
        return (files, tools, undrilled.isEmpty ? [] : ["Holes not drilled (square or invalid hole shape): \(undrilled.joined(separator: ", "))"], centers, holes)
    }
}
