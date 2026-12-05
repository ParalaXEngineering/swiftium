import AltiumContainer
import Foundation
import SwiftiumModel

extension PcbDocument {
    /// One non-plated round mounting hole (pad = hole) on Multi-Layer, centre and diameter in ticks.
    public struct NewBoardHole: Sendable, Equatable {
        public var x: Int64, y: Int64, diameter: Int64
        public init(x: Int64, y: Int64, diameter: Int64) { self.x = x; self.y = y; self.diameter = diameter }
    }

    /// One primitive of the `Templates` layer, in ticks: an outline segment (0.2 mm wide) or a stroke label (1 mm high, 0.15 mm
    /// stroke, its anchor at the lower-left before `rotation`, counter-clockwise degrees).
    public enum NewBoardGuide: Sendable, Equatable {
        case line(x1: Int64, y1: Int64, x2: Int64, y2: Int64)
        case label(x: Int64, y: Int64, rotation: Double, text: String)
    }

    /// Board6 mechanical layer roles of a generated board (Confirmed tokens): Mechanical n -> `MECHKIND` token.
    public static let newBoardMechanicalKinds: [(layer: Int, kind: String)] = [(2, "Dimensions"), (4, "Board"), (13, "3DBodyTop"), (15, "AssemblyTop")]

    /// The mechanical layer named `Templates` (enabled, no role), as a real board uses it: where connectors go.
    public static let newBoardTemplatesLayer = 7

    /// The mechanical layer named `Board` (kind Board, enabled) that holds the outline primitives, as on a real board.
    public static let newBoardOutlineLayer = 4

    /// Altium 26.1.1's stock rules a generated board adds to its four (ordinal, `RULEKIND`, kind keys), the kind keys and
    /// values exactly as Altium saves them (NETSCOPE AnyNet).
    public static let altiumStockRules: [(ordinal: UInt16, kind: String, keys: String)] =
        [(15, "ShortCircuit"), (16, "UnRoutedNet"), (9, "RoutingLayers"), (6, "PlaneConnect"), (12, "PlaneClearance"), (13, "SolderMaskExpansion"),
         (14, "PasteMaskExpansion")].map { ($0.0, $0.1, PcbNewRule.defaults[$0.1]!.keys) }

    /// A generated binary PcbDoc, no private seed: Board6 with the origin at the board's lower-left
    /// corner `(x, y)`, a `width` x `height` rounded-rectangle outline (`cornerRadius`, arcs when > 0), the layers of `stack`
    /// (its physical rows; V9, V9 cache, V8 and legacy rows) and its impedance profiles (`impedanceKeys` and, with profiles, the
    /// stack XML `stackXML` in `V9_STACKCUSTOMDATA`), the
    /// mechanical roles above, the built-in layer sets;
    /// Rules6 with Clearance, Width, Hole Size and Board Outline Clearance (`edgeClearance`) defaults, then `altiumStockRules`; Pads6 with `holes`.
    /// `outline`: the board shape traced on Mechanical 4 `Board` as 10 mil Tracks6 edges and Arcs6 corners (first records; off by
    /// default so boards built as a first-storage base keep no Tracks6). `templates` non-nil: Mechanical 7 is named `Templates`
    /// and enabled and holds those guides (Tracks6 after the outline, Texts6 and their WideStrings6 entries, the codec's minimal
    /// forms). `mils`: Board6 `DISPLAYUNIT=1` (imperial), else 0 (metric, as a real board: display only).
    /// Ids are fixed, so the bytes are reproducible. All lengths in ticks.
    public static func newBoard(x: Int64 = 10_000_000, y: Int64 = 10_000_000, width: Int64, height: Int64, cornerRadius: Int64 = 0,
                                stack: PcbLayerStack, holes: [NewBoardHole] = [], edgeClearance: Int64 = 100_000, outline: Bool = false,
                                templates: [NewBoardGuide]? = nil, mils: Bool = false) throws -> Data {
        let rows = stack.layers.filter { $0.layerID != nil && $0.kind != .other }
        let copper = rows.filter(\.kind.isCopper)
        guard width > 0, height > 0, (0...min(width, height) / 2).contains(cornerRadius), copper.count >= 2,
              copper.first?.layerID == 0x0100_0001, copper.last?.layerID == 0x0100_FFFF else {
            throw LibraryError.unsupported("A new board needs a positive size, a corner radius up to half its short side and a Top to Bottom copper stack")
        }
        // Everything is stored as Int32 ticks: bound each input first so the sums below cannot overflow, then the far edges.
        let range = 0...Int64(Int32.max)
        guard range.contains(x), range.contains(y), range.contains(width), range.contains(height), range.contains(edgeClearance),
              x + width <= range.upperBound, y + height <= range.upperBound else {
            throw LibraryError.unsupported("The board and its edge clearance must lie within the 32-bit coordinate range, with a non-negative edge clearance")
        }
        for h in holes {
            guard range.contains(h.diameter), range.contains(h.x), range.contains(h.y),
                  h.x - h.diameter / 2 > x, h.x + h.diameter / 2 < x + width, h.y - h.diameter / 2 > y, h.y + h.diameter / 2 < y + height else {
                throw LibraryError.unsupported("A mounting hole must lie inside the board outline")
            }
            // In a corner square the hole must also fit inside the arc: centre distance + hole radius <= corner radius.
            let cx = min(max(h.x, x + cornerRadius), x + width - cornerRadius), cy = min(max(h.y, y + cornerRadius), y + height - cornerRadius)
            if cx != h.x, cy != h.y, hypot(Double(h.x - cx), Double(h.y - cy)) + Double(h.diameter) / 2 > Double(cornerRadius) {
                throw LibraryError.unsupported("A mounting hole must lie inside the board outline")
            }
        }
        func guid(_ i: Int) -> String { String(format: "{%08X-5357-4E42-8000-%012X}", i, i) }
        func mil(_ ticks: Int64) -> String { "\(Decimal(ticks) / 10000)mil" }
        func number(_ v: Double) -> String { String(format: "%.3f", v) }
        let master = guid(901), substack = guid(900), ids = Set(copper.compactMap(\.layerID))
        let mechanical = Dictionary(uniqueKeysWithValues: newBoardMechanicalKinds.map { ($0.layer, $0.kind) })

        /// Fields after `NAME`, `LAYERID`, `USEDBYPRIMS` of a stack row.
        func fields(_ layer: PcbLayerStack.Layer) -> [(String, String)] {
            let id = layer.layerID!, thickness = layer.thicknessTicks.map(mil)
            switch layer.kind {
            case .signal:
                return [("COPTHICK", thickness ?? "1.4mil"), ("COMPONENTPLACEMENT", String(layer.componentPlacement ?? (id == 0x0100_0001 ? 1 : id == 0x0100_FFFF ? 2 : 0)))]
                    + (layer.copperOrientation.map { [("COPPERORIENTATION", String($0))] } ?? [])
            case .plane:
                return [("COPTHICK", thickness ?? "1.4mil"), ("PULLBACKDISTANCE", "20mil")] + (layer.copperOrientation.map { [("COPPERORIENTATION", String($0))] } ?? [])
            case .core, .prepreg, .dielectric, .solderMask:
                let type = layer.kind == .core ? "1" : layer.kind == .prepreg ? "2" : layer.kind == .solderMask ? "3" : "0"
                return [("DIELTYPE", type), ("DIELCONST", number(layer.dielectricConstant ?? 4.2)), ("DIELHEIGHT", thickness ?? "0.4mil"),
                        ("DIELMATERIAL", layer.material ?? (layer.kind == .solderMask ? "Solder Resist" : "FR-4"))]
                    + (layer.lossTangent.map { [("DIELLOSSTANGENT", stackDecimal($0))] } ?? [])
            default:
                return []
            }
        }
        var t = "|SELECTION=FALSE|LAYER=UNKNOWN|LOCKED=FALSE|KIND=Protel_Advanced_PCB|VERSION=5.01|BOARDVERSION=5.01"
        t += "|ORIGINX=\(mil(x))|ORIGINY=\(mil(y))|DISPLAYUNIT=\(mils ? 1 : 0)"
        for n in 1...16 { t += "|PLANE\(n)NETNAME=(No Net)" }

        // Outline: counter-clockwise from the lower-left, first point repeated last as Altium saves it.
        let r = cornerRadius, (l, b, rt, tp) = (x, y, x + width, y + height)
        var vertices: [(Int64, Int64, (Int64, Int64, Double, Double)?)] = []
        if r == 0 {
            vertices = [(l, b, nil), (rt, b, nil), (rt, tp, nil), (l, tp, nil)]
        } else {
            vertices = [(l + r, b, nil), (rt - r, b, (rt - r, b + r, 270, 360)), (rt, b + r, nil), (rt, tp - r, (rt - r, tp - r, 0, 90)),
                        (rt - r, tp, nil), (l + r, tp, (l + r, tp - r, 90, 180)), (l, tp - r, nil), (l, b + r, (l + r, b + r, 180, 270))]
        }
        vertices.append((vertices[0].0, vertices[0].1, nil))
        t += "\r|RECORD=Board"
        for (i, v) in vertices.enumerated() {
            t += "|KIND\(i)=\(v.2 == nil ? 0 : 1)|VX\(i)=\(mil(v.0))|VY\(i)=\(mil(v.1))"
            if let arc = v.2 { t += "|CX\(i)=\(mil(arc.0))|CY\(i)=\(mil(arc.1))|R\(i)=\(mil(r))|SA\(i)=\(number(arc.2))|EA\(i)=\(number(arc.3))" }
            else { t += "|CX\(i)=0mil|CY\(i)=0mil|R\(i)=0mil|SA\(i)=0.000|EA\(i)=0.000" }
        }

        func row(_ prefix: String, _ i: Int, _ separator: String, _ guid: String, _ name: String, _ id: UInt32, _ fields: [(String, String)], context: Bool) -> String {
            let p = "|\(prefix)\(i)\(separator)", c = "|\(prefix)\(i)_"
            return (context ? "\(c)\(substack)CONTEXT=0\(c)\(substack)USEDBYPRIMS=FALSE" : "")
                + "\(p)ID=\(guid)\(p)NAME=\(name)\(p)LAYERID=\(id)\(p)USEDBYPRIMS=FALSE" + fields.map { "\(p)\($0.0)=\($0.1)" }.joined()
        }
        let named = templates == nil ? nil : newBoardTemplatesLayer
        func mechName(_ n: Int) -> String { n == named ? "Templates" : n == newBoardOutlineLayer ? "Board" : "Mechanical \(n)" }
        func mech(_ n: Int) -> [(String, String)] {
            mechanical[n].map { [("MECHENABLED", "TRUE"), ("MECHKIND", $0)] } ?? [("MECHENABLED", n == named ? "TRUE" : "FALSE")]
        }
        t += "\r|RECORD=Board|V9_MASTERSTACK_ID=\(master)|V9_MASTERSTACK_NAME=Master layer stack|V9_SUBSTACK0_ID=\(substack)|V9_SUBSTACK0_NAME=Board Layer Stack|V9_SUBSTACK0_TYPE=1"
        for (i, layer) in rows.enumerated() { t += row("V9_STACK_LAYER", i, "_", guid(i), layer.name, layer.layerID!, fields(layer), context: true) }
        t += row("V9_CACHE_LAYER", 0, "_", guid(800), "Multi-Layer", 0x0103_000F, [], context: false)
        for (i, layer) in rows.enumerated() { t += row("V9_CACHE_LAYER", i + 1, "_", guid(i), layer.name, layer.layerID!, fields(layer), context: true) }
        var cache = rows.count + 1
        for n in 1...30 where !ids.contains(0x0100_0001 + UInt32(n)) {
            t += row("V9_CACHE_LAYER", cache, "_", guid(1000 + n), "Mid-Layer \(n)", 0x0100_0001 + UInt32(n), [("COPTHICK", "1.4mil"), ("COMPONENTPLACEMENT", "0")], context: false)
            cache += 1
        }
        for n in 1...16 where !ids.contains(0x0101_0000 + UInt32(n)) {
            t += row("V9_CACHE_LAYER", cache, "_", guid(1100 + n), "Internal Plane \(n)", 0x0101_0000 + UInt32(n), [("COPTHICK", "1.4mil"), ("PULLBACKDISTANCE", "20mil")], context: false)
            cache += 1
        }
        for n in 1...16 {
            t += row("V9_CACHE_LAYER", cache, "_", guid(700 + n), mechName(n), 0x0102_0000 + UInt32(n), mech(n), context: false)
            cache += 1
        }
        t += try impedanceKeys(stack.impedanceProfiles, substack: substack, copper: ids, mil: mil)
        if !stack.impedanceProfiles.isEmpty {
            // Every Altium-saved board with profiles also holds the Layer Stack Manager XML.
            var packed = try libraryDeflate(Data(("?" + stackXML(stack, rows: rows, guid: guid, substack: substack)).utf8))
            packed[1] = 0xDA  // Altium's `78 DA` header: FLEVEL only, FCHECK stays valid (0x78DA % 31 == 0); inflaters ignore it.
            t += "|V9_STACKCUSTOMDATA=\(packed.base64EncodedString())"
        }
        t += "|LAYERMASTERSTACK_V8ID=\(master)|LAYERMASTERSTACK_V8NAME=Master layer stack|LAYERSUBSTACK_V8_0ID=\(substack)|LAYERSUBSTACK_V8_0NAME=Board Layer Stack"
        for (i, layer) in rows.enumerated() { t += row("LAYER_V8_", i, "", guid(i), layer.name, layer.layerID!, fields(layer), context: true) }
        for (j, n) in (1...16).enumerated() {
            t += row("LAYER_V8_", rows.count + j, "", guid(700 + n), mechName(n), 0x0102_0000 + UInt32(n), mech(n), context: false)
        }

        // Legacy table: the copper NEXT/PREV chain, the dielectric below each copper layer, mechanical 1-16 at 57-72.
        func legacy(_ id: UInt32) -> Int { id == 0x0100_0001 ? 1 : id == 0x0100_FFFF ? 32 : id >> 16 == 0x0101 ? 38 + Int(id & 0xFFFF) : Int(id & 0xFFFF) }
        let chain = copper.map { legacy($0.layerID!) }
        var names: [Int: String] = [1: "Top Layer", 32: "Bottom Layer", 33: "Top Overlay", 34: "Bottom Overlay", 35: "Top Paste", 36: "Bottom Paste",
                                    37: "Top Solder", 38: "Bottom Solder"]
        for n in 2...31 { names[n] = "Mid-Layer \(n - 1)" }
        for n in 39...54 { names[n] = "Internal Plane \(n - 38)" }
        for n in 57...72 { names[n] = mechName(n - 56) }
        for (n, name) in zip([55, 56] + Array(73...82), ["Drill Guide", "Keep-Out Layer", "Drill Drawing", "Multi-Layer", "Connections", "Background",
                                                         "DRC Error Markers", "Selections", "Visible Grid 1", "Visible Grid 2", "Pad Holes", "Via Holes"]) { names[n] = name }
        for layer in rows { if let at = [0x0103_0006: 33, 0x0103_0007: 34, 0x0103_0008: 35, 0x0103_0009: 36, 0x0103_000A: 37, 0x0103_000B: 38][layer.layerID!] { names[at] = layer.name } }
        for c in copper { names[legacy(c.layerID!)] = c.name }
        for (i, n) in names.keys.sorted().enumerated() {
            let at = chain.firstIndex(of: n)
            let below = at.flatMap { a in rows.firstIndex { $0.layerID == copper[a].layerID }.flatMap { rows.indices.contains($0 + 1) ? rows[$0 + 1] : nil } }
            let diel = below.flatMap { [.core, .prepreg, .dielectric].contains($0.kind) ? Dictionary(uniqueKeysWithValues: fields($0)) : nil }
                ?? ["DIELTYPE": "0", "DIELCONST": "4.800", "DIELHEIGHT": "12.6mil", "DIELMATERIAL": "FR-4"]
            let prev = at.map { $0 == 0 ? 0 : chain[$0 - 1] } ?? 0, next = at.map { $0 == chain.count - 1 ? 0 : chain[$0 + 1] } ?? 0
            let copperThickness = at.flatMap { copper[$0].thicknessTicks.map(mil) } ?? "1.4mil"
            if i % 20 == 19 { t += "\r|RECORD=Board" }
            t += "|LAYER\(n)NAME=\(names[n]!)|LAYER\(n)PREV=\(prev)|LAYER\(n)NEXT=\(next)"
                + "|LAYER\(n)MECHENABLED=\(mechanical[n - 56] != nil || n - 56 == named ? "TRUE" : "FALSE")" + (mechanical[n - 56].map { "|LAYER\(n)MECHKIND=\($0)" } ?? "")
                + "|LAYER\(n)COPTHICK=\(copperThickness)|LAYER\(n)DIELTYPE=\(diel["DIELTYPE"]!)|LAYER\(n)DIELCONST=\(diel["DIELCONST"]!)"
                + "|LAYER\(n)DIELHEIGHT=\(diel["DIELHEIGHT"]!)|LAYER\(n)DIELMATERIAL=\(diel["DIELMATERIAL"]!)"
        }
        t += "\r|RECORD=Board|LAYERPAIR0LOW=TOP|LAYERPAIR0HIGH=BOTTOM|LAYERPAIR0DRILLGUIDE=FALSE|LAYERPAIR0SUBSTACK_0=\(substack)"
        func token(_ id: UInt32) -> String {
            id == 0x0100_0001 ? "TopLayer" : id == 0x0100_FFFF ? "BottomLayer" : id >> 16 == 0x0101 ? "InternalPlane\(id & 0xFFFF)" : "MidLayer\((id & 0xFFFF) - 1)"
        }
        // Copper in stack order, as Altium 26.1.1 saves the sets (2026-11-16: Top, Mid 1-4, Bottom; an empty Plane set has active layer UNKNOWN).
        let order = copper.compactMap(\.layerID)
        let signal = order.filter { $0 >> 16 == 0x0100 }.map(token), planes = order.filter { $0 >> 16 == 0x0101 }.map(token)
        let sets = [("&All Layers", (["MultiLayer"] + order.map(token)).joined(separator: ","), "TRUE"), ("&Signal Layers", (["MultiLayer"] + signal).joined(separator: ","), "TRUE"),
                    ("&Plane Layers", planes.joined(separator: ","), "TRUE"), ("Work", "TopLayer,BottomLayer", "FALSE")]
        t += "|LAYERSETSCOUNT=\(sets.count)"
        for (i, set) in sets.enumerated() {
            t += "|LAYERSET\(i + 1)NAME=\(set.0)|LAYERSET\(i + 1)LAYERS=\(set.1)|LAYERSET\(i + 1)ACTIVELAYER.7=\(set.1.isEmpty ? "UNKNOWN" : "TOP")|LAYERSET\(i + 1)ISLOCKED=\(set.2)"
        }
        t += "\r|RECORD=Board|CFG2D.CURRENTLAYER=TOP|CURRENT2D3DVIEWSTATE=2D"

        // Rules6: kind 1 records, one block each; generic values, fixed unique ids.
        // Common keys in Altium's order, then the kind keys; 26.1.1 adds the generic and kind-extra keys on save (DF-370).
        let own: [(Int, String, String, String)] = [
            (0, "Clearance", "DifferentNets", "GAP=8mil|GENERICCLEARANCE=8mil|IGNOREPADTOPADCLEARANCEINFOOTPRINT=FALSE|OBJECTCLEARANCES="),
            (2, "Width", "AnyNet", "MINLIMIT=6mil|PREFEREDWIDTH=10mil|MAXLIMIT=100mil"),
            (42, "HoleSize", "AnyNet", "ABSOLUTEVALUES=TRUE|MINLIMIT=1mil|MAXLIMIT=250mil|MAXPERCENT=80.000|MINPERCENT=20.000"),
            (63, "BoardOutlineClearance", "AnyNet", "GAP=\(mil(edgeClearance))|GENERICCLEARANCE=\(mil(edgeClearance))|IGNOREPADTOPADCLEARANCEINFOOTPRINT=FALSE|OBJECTCLEARANCES="),
        ]
        let rules = try (own + Self.altiumStockRules.map { (Int($0.ordinal), $0.kind, "AnyNet", $0.keys) }).enumerated().map { i, rule in
            // The 2-byte prefix is the rule-kind ordinal. UnRoutedNet has no kind key: the text ends after the common keys.
            let text = "|SELECTION=FALSE|LAYER=UNKNOWN|LOCKED=FALSE|POLYGONOUTLINE=FALSE|USERROUTED=TRUE|KEEPOUT=FALSE|UNIONINDEX=0"
                + "|RULEKIND=\(rule.1)|NETSCOPE=\(rule.2)|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=\(rule.1)"
                + "|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=SWGENRA\(String(UnicodeScalar(65 + i)!))|DEFINEDBYLOGICALDOCUMENT=FALSE"
                + (rule.3.isEmpty ? "" : "|\(rule.3)")
            return libraryLE(UInt16(rule.0)) + (try libraryBlock(Data((text + "\0").utf8)))
        }
        func count(_ n: Int) -> Data { libraryLE(UInt32(n)) }
        var streams: [String: Data] = [
            // The 24-byte FileHeader and the 32-byte FileHeaderSix (signature, format version 5.01).
            "FileHeader": libraryLE(UInt32(19)) + Data([19]) + Data("PCB 5.0 Binary File".utf8),
            "FileHeaderSix": libraryLE(UInt32(19)) + Data([19]) + Data("PCB 6.0 Binary File".utf8) + libraryLE((5.01 as Double).bitPattern),
            "Board6/Header": count(1), "Board6/Data": try libraryBlock(Data((t + "\0").utf8)),
            "Rules6/Header": count(rules.count), "Rules6/Data": rules.reduce(Data(), +),
        ]
        if !holes.isEmpty { streams["Pads6/Header"] = count(holes.count); streams["Pads6/Data"] = try holes.map(Self.holeRecord).reduce(Data(), +) }
        var tracks: [Data] = [], arcs: [Data] = []
        if outline {
            // The Board6 vertices again: an arc vertex starts a corner arc to the next vertex, any other a straight edge (a real board: 10 mil).
            let header = PrimitiveHeader(layer: PcbLayer(0x0102_0000 + UInt32(newBoardOutlineLayer)))
            for (v, next) in zip(vertices, vertices.dropFirst()) {
                if let a = v.2 {
                    arcs.append(try PcbRecordCodec.arc(Arc(header: header, centerX: a.0, centerY: a.1, radius: r, startAngle: a.2, endAngle: a.3, width: 100_000), original: nil, raw: nil))
                } else {
                    tracks.append(try PcbRecordCodec.track(Track(header: header, startX: v.0, startY: v.1, endX: next.0, endY: next.1, width: 100_000), original: nil, raw: nil))
                }
            }
            if !arcs.isEmpty { streams["Arcs6/Header"] = count(arcs.count); streams["Arcs6/Data"] = arcs.reduce(Data(), +) }
        }
        if let templates {
            let header = PrimitiveHeader(layer: PcbLayer(0x0102_0000 + UInt32(newBoardTemplatesLayer)))
            var texts: [Data] = [], wide = Data()
            for guide in templates {
                switch guide {
                case .line(let x1, let y1, let x2, let y2):
                    guard [x1, y1, x2, y2].allSatisfy(range.contains) else { throw LibraryError.unsupported("A Templates guide must lie within the 32-bit coordinate range") }
                    tracks.append(try PcbRecordCodec.track(Track(header: header, startX: x1, startY: y1, endX: x2, endY: y2, width: 78_740), original: nil, raw: nil))
                case .label(let x, let y, let rotation, let text):
                    guard range.contains(x), range.contains(y) else { throw LibraryError.unsupported("A Templates guide must lie within the 32-bit coordinate range") }
                    let row = PcbText(header: header, x: x, y: y, height: 393_701, strokeWidth: 59_055, rotation: rotation, mirrored: false, kind: 0, font: "Arial",
                                      text: text, strokeFont: 1)
                    // Every corpus PcbDoc text has a WideStrings6 entry (@115): one each, numbered in text order.
                    let index = Int32(texts.count)
                    texts.append(try PcbRecordCodec.text(row, original: nil, raw: nil, string: text, lossy: true, wideIndex: index))
                    wide += Self.wideEntry(index, text)
                }
            }
            if !texts.isEmpty {
                streams["Texts6/Header"] = count(texts.count); streams["Texts6/Data"] = texts.reduce(Data(), +)
                streams["WideStrings6/Header"] = count(texts.count); streams["WideStrings6/Data"] = wide
            }
        }
        if !tracks.isEmpty { streams["Tracks6/Header"] = count(tracks.count); streams["Tracks6/Data"] = tracks.reduce(Data(), +) }
        // t21-ecofirst P2 (B1911): Altium's empty board's Classes6 built-ins and empty Components6, Nets6, PrimitiveParameters
        // (as Altium's empty board), so an Update PCB has its built-in classes to fill.
        streams.merge(PcbBuiltInRecords.emptyBoardStreams) { own, _ in own }
        return try CompoundFile.creating(streams: streams)
    }

    /// `profiles` as the V9 Board6 keys Altium saves them (Fastino, oak and Urukul): every profile row, then every
    /// line row, lines by V7 layer id in the board's `substack`, `0x01030000` for no reference layer. Only values the stack holds
    /// are written, so no solver result is made up; a line is enabled unless saved disabled. Empty without profiles.
    /// Profiles from either decode (`autoAndCustomNames`).
    static func impedanceKeys(_ profiles: [PcbLayerStack.ImpedanceProfile], substack: String, copper: Set<UInt32>, mil: (Int64) -> String) throws -> String {
        func number(_ v: Double) -> String { String(format: "%.6f", v) }
        func flag(_ v: Bool) -> String { v ? "TRUE" : "FALSE" }
        var t = ""
        for (i, profile) in profiles.enumerated() {
            guard let id = profile.id, !id.isEmpty else { throw LibraryError.unsupported("An impedance profile of the stack has no id") }
            // V9 `NAME` is the custom name (empty when none) and `DISPLAY_NAME` the automatic one with it: `D100 (MIPI)` (oak).
            let p = "|V9_IMPEDANCEPROFILE\(i)_", (auto, custom) = profile.autoAndCustomNames
            t += "\(p)ID=\(id)\(p)NAME=\(custom)\(p)DISPLAY_NAME=\(custom.isEmpty ? auto : "\(auto) (\(custom))")"
            if let v = profile.targetOhms { t += "\(p)IMPEDANCE=\(number(v))" }
            if let v = profile.isDifferential { t += "\(p)ISDIFFPAIR=\(flag(v))" }
            if let v = profile.isCoplanar { t += "\(p)ISCOPLANAR=\(flag(v))" }
            if let v = profile.tolerancePercent { t += "\(p)IMPEDANCE_TOLERANCE=\(number(v))" }
        }
        var j = 0
        for profile in profiles {
            for s in profile.solutions {
                guard let layer = s.layer?.rawValue, copper.contains(layer),
                      [s.topReference, s.bottomReference].allSatisfy({ $0.map { copper.contains($0.rawValue) } ?? true }) else {
                    throw LibraryError.unsupported("An impedance line of profile \(profile.displayName ?? profile.name ?? "") names a layer that is not a copper layer of the stack")
                }
                let p = "|V9_TRACEIMPEDANCE\(j)_"
                j += 1
                func ref(_ l: PcbLayer?) -> UInt32 { l?.rawValue ?? 0x0103_0000 }
                var keys: [(String, String?)] = [("PROFILE_ID", profile.id), ("SUBSTACK_ID", substack), ("LAYER_V7ID", "\(layer)"),
                                                 ("REF_TOP_V7ID", "\(ref(s.topReference))"), ("REF_BOT_V7ID", "\(ref(s.bottomReference))"),
                                                 ("ENABLED", flag(s.enabled ?? true)), ("TRACEWIDTH_LOCKED", s.traceWidthLocked.map(flag)),
                                                 ("TRACEGAP_LOCKED", s.traceGapLocked.map(flag))]
                // The solver's impedance: V9 `CALC_IMPEDANCE`, else the `.stackup`'s differential or single-ended Z.
                keys += [("CALC_IMPEDANCE", (s.impedance ?? (profile.isDifferential == true ? s.zDiff : s.z)).map(number)),
                         ("IMPEDANCE_ERR", s.errorPercent.map(number)), ("TRACE_WIDTH", s.widthTicks.map(mil)),
                         ("TRACE_MINWIDTH", s.minWidthTicks.map(mil)), ("TRACE_MAXWIDTH", s.maxWidthTicks.map(mil)),
                         ("ETCH_FACTOR", s.etchFactor.map(number)), ("CLEARANCE_TO_PLANE", s.clearanceToPlaneTicks.map(mil)),
                         ("DIFF_PAIR_GAP", s.gapTicks.map(mil)), ("DIFF_PAIR_MINGAP", s.minGapTicks.map(mil)), ("DIFF_PAIR_MAXGAP", s.maxGapTicks.map(mil)),
                         // V9 delay in ns/in (Fastino, Urukul: the XML's TP), else the `.stackup`'s `_ELECTRICPARAMS_TP`.
                         ("PROPAGATION_SPEED", s.propagationSpeed ?? s.delayPsPerInch.map { number($0 / 1000) }), ("USESOLDERMASK", s.useSolderMask.map(flag)),
                         ("SOLDERMASK_THICKNESS_BETWEEN_TRACES", s.maskThicknessBetweenTracesTicks.map(mil)),
                         ("SOLDERMASK_THICKNESS_ON_TOP_OF_TRACES", s.maskThicknessOnTracesTicks.map(mil))]
                t += keys.compactMap { key, value in value.map { "\(p)\(key)=\($0)" } }.joined()
            }
        }
        return t
    }

    /// A stack decimal as plain text without exponent (`plainDecimal` reads it): whole numbers without a fraction, else Swift's
    /// shortest form. The Board6 Df and every XML number, so both save one text.
    static func stackDecimal(_ v: Double) -> String {
        if v == v.rounded(), abs(v) < 1e15 { return String(Int64(v)) }
        let s = String(v)
        return s.contains("e") ? String(format: "%.15f", v).replacing(#/0+$/#, with: "") : s
    }

    /// The Layer Stack Manager document of a generated board with profiles, element for element as Altium 26.1.1 saved
    /// it for our 4-layer starter: `rows` without pastes, `Layer@Id` the row's V9 GUID
    /// (`guid(i)`), `Stack@Id` the V9 `substack`, the profiles by their V9 id with their enabled lines. Values from the same rows
    /// and lines (and defaults) as the Board6 keys: thickness and width as the shortest mm text that reads back to the same ticks,
    /// gap, mask heights and clearance in mil, as Altium writes them; lines as `transmissionLine` writes them. Other ids are fixed (`guid(902...)`), so the bytes stay reproducible. CRLF, no leading `?`.
    static func stackXML(_ stack: PcbLayerStack, rows: [PcbLayerStack.Layer], guid: (Int) -> String, substack: String) -> String {
        let esc = xmlEscaped, mm = xmlMillimetres, number = stackDecimal
        func id(_ i: Int) -> String { impedanceID(guid(i)) }
        let raw = Dictionary(stack.raw.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        func attributes(_ list: [(String, String?)]) -> String { xmlAttributes(list) }
        let copper = rows.filter(\.kind.isCopper)
        func rowID(_ layer: PcbLayer?) -> String? { layer.flatMap { l in rows.firstIndex { $0.layerID == l.rawValue }.map(id) } }
        let placement = "Altium.LayerStackManager.LayerSchema.ComponentPlacement, Altium.LayerStackManager.Abstractions, Version=1.0.0.0, Culture=neutral, PublicKeyToken=51600b9dd346ed18"
        var x = "<StackupDocument SerializerVersion=\"1.1.0.0\" Version=\"2.1.0.0\" Id=\"\(id(902))\" RevisionId=\"\(id(903))\" RevisionDate=\"2026-11-27T00:00:00.0000000Z\" xmlns=\"http://altium.com/ns/LayerStackManager\">\r\n"
            + "  <FeatureSet>\r\n    <Feature Id=\"c8939e8a-fd0e-4d52-8860-b7a98f452016\">Standard Stackup</Feature>\r\n"
            + "    <Feature Id=\"e3df2b86-5f1b-49ca-b266-d1ae57f0ba6f\">Impedance Calculator</Feature>\r\n  </FeatureSet>\r\n  <TypeExtensions />\r\n"
            + "  <Stackup Type=\"Standard\" RoughnessType=\"NoRoughness\" RoughnessFactorSR=\"0um\" RoughnessFactorRF=\"1%\" RealisticRatio=\"True\" CopperResistance=\"17.24nohm\" ViaPlatingThickness=\"0.6mil\" AmbientTemperature=\"20C\" TemperatureRise=\"50C\">\r\n"
            + "    <Stacks>\r\n      <Stack Id=\"\(impedanceID(substack))\" Name=\"Board Layer Stack\" TemplateId=\"\(id(904))\">\r\n        <Layers>\r\n"
        for (i, r) in rows.enumerated() where r.kind != .paste {
            var p: [(name: String, type: String, value: String)] = []
            switch r.kind {
            case .signal, .plane:
                // The Board6 rows' defaults (`fields`); Altium's orientation default for a stack that has none (Fastino): upper half 0.
                let ticks = r.thicknessTicks ?? 14_000, c = copper.firstIndex { $0.layerID == r.layerID } ?? 0
                p.append(("Thickness", "LengthValue", mm(ticks)))
                if r.kind == .signal {
                    // The outer layers as Altium's enum, the inner `0` as the `.stackup`'s String.
                    switch r.componentPlacement ?? (r.layerID == 0x0100_0001 ? 1 : r.layerID == 0x0100_FFFF ? 2 : 0) {
                    case 1: p.append(("ComponentPlacement", placement, "BodyUp"))
                    case 2: p.append(("ComponentPlacement", placement, "BodyDown"))
                    case let n: p.append(("ComponentPlacement", "String", "\(n)"))
                    }
                } else {
                    p.append(("PullbackDistance", "LengthValue", "0.508mm"))  // Board6 `PULLBACKDISTANCE=20mil`
                }
                p.append(("CopperOrientation", "Int32", "\(r.copperOrientation ?? (c < copper.count / 2 ? 0 : 1))"))
                // The `.stackup` row's `$LSM$Weight` (`2oz`) in grams (Urukul: 2oz = 56.69905g).
                // ponytail: else the nearest half ounce (35 um per oz) as the corpus saves 0.5, 1 and 2 oz; Altium's rule for other thicknesses is unknown.
                let saved = r.raw.first { $0.key.uppercased() == "$LSM$WEIGHT" }.flatMap { p in
                    let v = p.value.trimmingCharacters(in: .whitespaces).lowercased()
                    return v.hasSuffix("oz") ? plainDecimal(String(v.dropLast(2))) : nil
                }
                var grams = (saved ?? Decimal(max(1, (Double(ticks) * 2.54e-6 / 0.035 * 2).rounded())) / 2) * Decimal(string: "28.349523125")!, rounded = Decimal()
                NSDecimalRound(&rounded, &grams, 5, .plain)
                p.append(("Weight", "MassValue", "\(rounded)g"))
            case .core, .prepreg, .dielectric, .solderMask:
                p.append(("Thickness", "LengthValue", mm(r.thicknessTicks ?? 4_000)))
                // Board6's `%.3f` DIELCONST value in Altium's short text (`4.4`), so the stack edit check finds them equal.
                p.append(("DielectricConstant", "String", number(Double(String(format: "%.3f", r.dielectricConstant ?? 4.2))!)))
                p.append(("Material", "String", r.material ?? (r.kind == .solderMask ? "Solder Resist" : "FR-4")))
                if let df = r.lossTangent { p.append(("LossTangent", "String", number(df))) }
            default: break
            }
            x += "          <Layer Id=\"\(id(i))\" TypeId=\"\(BoardStackEditor.typeIDs[r.kind]!)\" Name=\"\(esc(r.name))\" IsShared=\"True\">\r\n"
            x += p.isEmpty ? "            <Properties />\r\n"
                : "            <Properties>\r\n" + p.map { "              <Property Name=\"\($0.name)\" Type=\"\($0.type)\">\(esc($0.value))</Property>\r\n" }.joined() + "            </Properties>\r\n"
            x += "          </Layer>\r\n"
        }
        x += "        </Layers>\r\n        <ViaSpans>\r\n"
            + "          <ViaSpan Id=\"\(id(905))\" AutoName=\"Thru 1:\(copper.count)\" Type=\"ThruVia\" StartLayerId=\"\(rowID(copper.first.map { PcbLayer($0.layerID!) }) ?? "")\" StopLayerId=\"\(rowID(copper.last.map { PcbLayer($0.layerID!) }) ?? "")\" />\r\n"
            + "        </ViaSpans>\r\n        <DrillSpans />\r\n      </Stack>\r\n    </Stacks>\r\n    <ImpedanceProfiles>\r\n"
        for profile in stack.impedanceProfiles {
            let (auto, custom) = profile.autoAndCustomNames, differential = profile.isDifferential == true
            x += "      <ImpedanceProfile" + attributes([("Id", profile.id.map(impedanceID)), ("AutoName", auto), ("CustomName", custom.isEmpty ? nil : custom),
                                                       ("Type", differential ? "Differential" : "Single"), ("Impedance", profile.targetOhms.map { "\(number($0))ohm" }),
                                                       ("Tolerance", profile.tolerancePercent.map { "\(number($0))%" })]) + ">\r\n"
            // The V8 family Altium imports has no disabled lines (StackupText): the XML lists the enabled ones.
            let lines = profile.solutions.filter { $0.enabled != false }.map {
                transmissionLine($0, differential: differential, substack: substack, rowID: rowID, raw: raw, indent: "          ", eol: "\r\n")
            }
            x += lines.isEmpty ? "        <TransmissionLines />\r\n" : "        <TransmissionLines>\r\n" + lines.joined() + "        </TransmissionLines>\r\n"
            x += "      </ImpedanceProfile>\r\n"
        }
        return x + "    </ImpedanceProfiles>\r\n    <Branches>\r\n      <Branch Id=\"\(id(906))\" Name=\"Board\" Description=\"\">\r\n        <Sections>\r\n"
            + "          <BranchSection Id=\"\(id(907))\" Name=\"Branch Section-1\">\r\n            <Stacks>\r\n"
            + "              <BranchSectionStack Id=\"\(id(908))\" LayerStackId=\"\(impedanceID(substack))\" Description=\"Board Layer Stack\" MaterialUsage=\"Common\" Source=\"Design\" IsLeftIntrusionsLinked=\"True\" IntrusionLeftBottom=\"0m\" IntrusionLeftTop=\"0m\" IsRightIntrusionsLinked=\"True\" IntrusionRightBottom=\"0m\" IntrusionRightTop=\"0m\" />\r\n"
            + "            </Stacks>\r\n          </BranchSection>\r\n        </Sections>\r\n      </Branch>\r\n    </Branches>\r\n  </Stackup>\r\n</StackupDocument>"
    }

    /// One `TransmissionLine` element of a profile at `indent`, each line ending in `eol`: Altium's attribute order,
    /// `rowID` the XML `Layer@Id` of a copper layer, width in mm, gap, mask heights and clearance in mil. `ElectricParameters`
    /// only from saved results (`L`, `C` from the `.stackup` keys in `raw`), else Altium's empty `<ElectricParameters />` of a
    /// line not updated yet.
    static func transmissionLine(_ s: PcbLayerStack.TraceSolution, differential: Bool, substack: String, rowID: (PcbLayer?) -> String?,
                                 raw: [String: String], indent: String, eol: String) -> String {
        let mm = xmlMillimetres, number = stackDecimal
        func mil(_ ticks: Int64) -> String { "\(Decimal(ticks) / 10000)mil" }
        let line = indent + "<TransmissionLine" + xmlAttributes([
            ("LayerId", rowID(s.layer)), ("StackId", impedanceID(substack)), ("IsDifferential", differential ? "True" : nil), ("TLTypeName", s.structureName),
            ("CalcMode", "TraceWidth"), ("TopRefLayerId", rowID(s.topReference)), ("BottomRefLayerId", rowID(s.bottomReference)),
            ("TraceWidth", s.widthTicks.map(mm)), ("EtchFactor", s.etchFactor.map(number)), ("TraceGap", s.gapTicks.map(mil)),
            ("ImpedanceError", s.errorPercent.map { "\(number($0))%" }), ("UseSolderMask", s.useSolderMask == true ? "True" : "False"),
            ("CoatedHeight1", s.maskThicknessOnTracesTicks.map(mil)), ("CoatedHeight2", s.maskThicknessBetweenTracesTicks.map(mil)),
            ("ClearanceToPlane", s.clearanceToPlaneTicks.map(mil))])
        // Altium's attributes: Z single-ended, Ze and Zo differential (no Zdif), then TP, L, C.
        let v8 = "TRACEIMPEDANCE_V8_\(s.id)_ELECTRICPARAMS_"
        let electric = xmlAttributes((differential ? [("Ze", s.zEven.map { "\(number($0))ohm" }), ("Zo", s.zOdd.map { "\(number($0))ohm" })] : [("Z", s.z.map { "\(number($0))ohm" })])
                                     + [("TP", s.delayPsPerInch.map { "\(number($0 / 25.4))ns/m" }), ("L", raw[v8 + "L"]), ("C", raw[v8 + "C"])])
        return line + ">" + eol + indent + "  <ElectricParameters\(electric) />" + eol + indent + "</TransmissionLine>" + eol
    }

    static func xmlEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func xmlAttributes(_ list: [(String, String?)]) -> String { list.compactMap { k, v in v.map { " \(k)=\"\(xmlEscaped($0))\"" } }.joined() }

    /// The shortest mm text that reads back to `ticks` (`0.3616969921875mm`), as Altium writes thicknesses and widths.
    static func xmlMillimetres(_ ticks: Int64) -> String {
        let exact = Decimal(ticks) * Decimal(string: "0.00000254")!
        for digits in 0...7 {
            var value = exact, rounded = Decimal()
            NSDecimalRound(&rounded, &value, digits, .plain)
            if impedanceLength("\(rounded)mm") == ticks { return "\(rounded)mm" }
        }
        return "\(exact)mm"
    }

    /// A Pads6 record: empty designator, the usual sub-blocks 2-4, a 114-byte geometry block (Multi-Layer, round,
    /// pad = hole, not plated, simple stack, default relief values, rule-driven masks) and an empty sub-block 6.
    static func holeRecord(_ hole: NewBoardHole) throws -> Data {
        guard hole.diameter > 0 else { throw LibraryError.unsupported("A hole needs a positive diameter") }
        var main = Data(count: 114)
        main[0] = 74
        main.replaceSubrange(1..<3, with: libraryLE(UInt16(0x000C)))
        main.replaceSubrange(3..<13, with: Data(repeating: 255, count: 10))
        func put<T: FixedWidthInteger>(_ value: T, _ at: Int) { main.replaceSubrange(at..<at + MemoryLayout<T>.size, with: libraryLE(value)) }
        for (at, v) in [(13, hole.x), (17, hole.y), (21, hole.diameter), (25, hole.diameter), (29, hole.diameter), (33, hole.diameter),
                        (37, hole.diameter), (41, hole.diameter), (45, hole.diameter)] { put(Int32(clamping: v), at) }
        main[49] = 1; main[50] = 1; main[51] = 1
        put(Int32(100_000), 68); put(Int16(4), 72); put(Int32(100_000), 74); put(Int32(200_000), 78); put(Int32(200_000), 82)
        main[101] = 1; main[102] = 1
        func block(_ bytes: [UInt8]) -> Data { libraryLE(UInt32(bytes.count)) + Data(bytes) }
        return Data([2]) + block([0]) + block([0]) + block([4, 124, 38, 124, 48]) + block([0]) + libraryLE(UInt32(114)) + main + libraryLE(UInt32(0))
    }
}
