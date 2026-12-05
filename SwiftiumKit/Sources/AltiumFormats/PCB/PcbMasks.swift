import Foundation
import SwiftiumModel

extension PcbImport {
    /// P framing, not binary primitive framing; source bytes remain untouched by the writer.
    static func maskRecords(_ source: Source?, board: inout Board, decode: ([String: String]) throws -> Void) {
        guard let stream = source?.stream else { return }
        for problem in stream.problems { board.maskIssues.append("Mask side table: \(problem)") }
        stream.bytes.withUnsafeBytes { raw in
            for (index, range) in stream.records.enumerated() {
                var values: [String: String] = [:], duplicate = false
                let p = UnsafeRawBufferPointer(rebasing: raw[range.lowerBound+4..<range.upperBound])
                let body = p.dropLast(p.last == 0 ? 1 : 0)
                let malformed = body.contains(0) || body.split(separator: UInt8(ascii: "|")).contains {
                    !$0.contains(UInt8(ascii: "=")) || $0.first == UInt8(ascii: "=")
                }
                forEachProperty(p) { key, value in
                    if values.updateValue(p.string(value), forKey: p.string(key).uppercased()) != nil { duplicate = true }
                }
                do {
                    guard !malformed else { throw PcbWriteError.unsupported("malformed property segment or embedded NUL") }
                    guard !duplicate else { throw PcbWriteError.unsupported("duplicate property") }
                    try decode(values)
                } catch { board.maskIssues.append("\(stream.path) record \(index): \(error)") }
            }
        }
    }

    static func primitiveMasks(_ source: Source?, board: inout Board) {
        var masks = board.primitiveMasks
        let tracks = board.tracks, arcs = board.arcs, regions = board.regions, fills = board.fills, pads = board.pads, vias = board.vias
        maskRecords(source, board: &board) { v in
            func refuse(_ reason: String) throws -> Never { throw PcbWriteError.unsupported(reason) }
            let keys: Set<String> = ["PRIMITIVEINDEX", "PRIMITIVEOBJECTID", "TYPE", "SOLDERMASKEXPANSIONMODE", "PASTEMASKEXPANSIONMODE", "SOLDERMASKEXPANSION_MANUAL", "PASTEMASKEXPANSION_MANUAL"]
            guard Set(v.keys).isSubset(of: keys) else { try refuse("unknown primitive mask keys: \(Set(v.keys).subtracting(keys).sorted())") }
            guard v["TYPE"] == "Mask", let slot = v["PRIMITIVEINDEX"].flatMap(UInt32.init) else { try refuse("invalid Mask type or PRIMITIVEINDEX") }
            // Pad and Via records are kept (they guard edits) but not drawn: the pad's or via's own mask fields govern its opening.
            let kind: String, live: Bool
            switch v["PRIMITIVEOBJECTID"] {
            case "Track": kind = "Track"; live = tracks.isLive(Int(slot))
            case "Arc": kind = "Arc"; live = arcs.isLive(Int(slot))
            case "Region": kind = "Region"; live = regions.isLive(Int(slot))
            case "Fill": kind = "Fill"; live = fills.isLive(Int(slot))
            case "Pad": kind = "Pad"; live = pads.isLive(Int(slot))
            case "Via": kind = "Via"; live = vias.isLive(Int(slot))
            default: try refuse("primitive mask \(v["PRIMITIVEOBJECTID"] ?? "missing kind")(\(slot)): unknown primitive kind")
            }
            guard live else { try refuse("primitive mask \(kind)(\(slot)): missing source record") }
            func mode(_ prefix: String) throws -> PCBPrimitiveMask.Mode {
                switch v[prefix+"MASKEXPANSIONMODE"] {
                case "None": return .none
                case "Rule": return .rule
                case "Manual":
                    guard let text = v[prefix+"MASKEXPANSION_MANUAL"], let ticks = Array(text.utf8).withUnsafeBytes({ $0.coord(0..<$0.count) }) else {
                        try refuse("\(prefix) manual mask expansion missing or invalid")
                    }
                    return .manual(ticks)
                default: try refuse("unknown or missing \(prefix) mask expansion mode")
                }
            }
            let ref = "\(kind)(\(slot))"
            guard masks[kind]?[slot] == nil else { try refuse("duplicate primitive mask for \(ref)") }
            masks[kind, default: [:]][slot] = try .init(solder: mode("SOLDER"), paste: mode("PASTE"))
        }
        board.primitiveMasks = masks
    }

    static func customMaskShapes(_ source: Source?, board: inout Board) {
        var shapes = board.customMaskShapes
        let pads = board.pads
        maskRecords(source, board: &board) { v in
            func refuse(_ reason: String) throws -> Never { throw PcbWriteError.unsupported(reason) }
            guard let slot = v["PRIMITIVEINDEX"].flatMap(UInt32.init), pads.isLive(Int(slot)) else { try refuse("custom mask has invalid or missing pad slot") }
            var groups: [Int: [String: String]] = [:]
            for (key, value) in v where key != "PRIMITIVEINDEX" {
                let parts = key.split(separator: ".", omittingEmptySubsequences: false)
                guard parts.count == 2, parts[0].hasPrefix("SPM"), let index = Int(parts[0].dropFirst(3)), index >= 0, parts[0] == "SPM\(index)",
                      ["LAYER", "SHAPE", "XSIZE", "YSIZE", "CRPCT"].contains(parts[1]) else { try refuse("custom pad mask \(slot): unknown key \(key)") }
                groups[index, default: [:]][String(parts[1])] = value
            }
            guard !groups.isEmpty, shapes[slot] == nil else { try refuse("custom pad mask \(slot): empty or duplicate record") }
            var entries: [PadStackEntry] = []
            for index in groups.keys.sorted() {
                let g = groups[index]!
                let layer: PcbLayer
                switch g["LAYER"] {
                case "TOPPASTE": layer = PcbLayer(0x01030008)
                case "BOTTOMPASTE": layer = PcbLayer(0x01030009)
                case "TOPSOLDER": layer = PcbLayer(0x0103000A)
                case "BOTTOMSOLDER": layer = PcbLayer(0x0103000B)
                default: try refuse("custom pad mask \(slot) \(g["LAYER"] ?? "missing layer"): unknown custom mask layer")
                }
                guard let x = g["XSIZE"].flatMap(Int64.init), let y = g["YSIZE"].flatMap(Int64.init), x >= 0, y >= 0 else {
                    try refuse("custom pad mask \(slot): negative or invalid custom shape size")
                }
                let shape: UInt8, radius: UInt8
                switch (g["SHAPE"], g["CRPCT"].map { UInt8($0) }) {
                case ("ROUND", nil): shape = 1; radius = 0
                case ("RECTANGLE", nil): shape = 2; radius = 0
                case ("OCTAGONAL", nil): shape = 3; radius = 0
                case ("ROUNDEDRECTANGLE", let percent??) where percent <= 100: shape = 9; radius = percent
                default: try refuse("custom pad mask \(slot): unknown shape or corner percent \(g)")
                }
                guard !entries.contains(where: { $0.layer == layer }) else { try refuse("custom pad mask \(slot): duplicate layer") }
                entries.append(.init(layer: layer, shape: shape, sizeX: x, sizeY: y, cornerRadius: radius))
            }
            shapes[slot] = entries
        }
        board.customMaskShapes = shapes
    }

    static func maskSettings(_ p: UnsafeRawBufferPointer, via: Bool) -> PCBMaskSettings? {
        guard p.count >= (via ? 67 : 103) else { return nil }
        var result = PCBMaskSettings(solder:p.coord(via ? 54 : 90),paste:via ? 0 : p.coord(86),
                                     solderMode:p[via ? 66 : 102],pasteMode:via ? 0 : p[101])
        if !via, p.count > 125 { result.fromHole = p[125] != 0 }
        if via, p.count >= 246 { result.bottomSolder = p.coord(242); result.linked = p[241] != 0 }
        if via, p.count >= 254 {
            let count = Int(p.le(246,UInt32.self)), size = Int(p.le(250,UInt32.self))
            if count == 0 || size == 9, count <= (p.count-254)/9 {
                let tail = 254 + 9*count
                if p.count > tail+4 { result.fromHole = p[tail+4] != 0 }
            }
        }
        return result
    }

    static func maskRules(_ source: Source?) -> [PCBMaskRule] {
        guard let stream = source?.stream else { return [] }
        return stream.bytes.withUnsafeBytes { raw in
            stream.records.compactMap { range in
                guard range.count >= 6 else { return nil }
                let p = UnsafeRawBufferPointer(rebasing:raw[range.lowerBound+6..<range.upperBound])
                var values: [String:String] = [:], expansion: Int64?
                forEachProperty(p) { key,value in
                    values[p.string(key).uppercased()] = p.string(value)
                    if p.matches(key,"EXPANSION") { expansion = p.coord(value) }
                }
                guard let kind = values["RULEKIND"]?.lowercased(), ["soldermaskexpansion","pastemaskexpansion"].contains(kind) else { return nil }
                let unsupported = ["USESEPARATEEXPANSIONS","USEPERCENTS","USEPASTE","PERCENT","PERCENTS","THPADUSETOPPASTE","THPADUSEBOTTOMPASTE","FROMHOLEEDGE"].contains { key in
                    guard let value = values[key]?.uppercased() else { return false }
                    return value != "FALSE" && value != "0" && value != "0.000"
                }
                return PCBMaskRule(paste:kind == "pastemaskexpansion",name:values["NAME"] ?? "",
                    scope:values["SCOPE1EXPRESSION"] ?? "All",secondScope:values["SCOPE2EXPRESSION"] ?? "All",
                    priority:Int(values["PRIORITY"] ?? "1") ?? 0,expansion:unsupported ? nil : expansion,
                    enabled:values["ENABLED"]?.uppercased() != "FALSE",tentTop:values["ISTENTINGTOP"]?.uppercased() == "TRUE",
                    tentBottom:values["ISTENTINGBOTTOM"]?.uppercased() == "TRUE",fromHole:values["SOLDERMASKFROMHOLE"]?.uppercased() == "TRUE")
            }
        }
    }
}

extension RecordEncoder {
    mutating func mask(_ value: PCBMaskSettings?, original: PCBMaskSettings?, via: Bool) throws {
        guard let value, let original else {
            guard value == original else { throw PcbWriteError.unsupported("mask field presence") }; return
        }
        guard (value.fromHole == nil) == (original.fromHole == nil),
              (value.bottomSolder == nil) == (original.bottomSolder == nil),
              (value.linked == nil) == (original.linked == nil) else { throw PcbWriteError.unsupported("mask field presence") }
        // A pad's solder cache @121 mirrors @90 (all but 14 corpus pads): it follows a changed value when it held the
        // stored one, else stays as saved.
        if !via, value.solder != original.solder, bytes.withUnsafeBytes({ (payload >= 4 ? Int($0.le(payload - 4, UInt32.self)) : $0.count - payload) >= 125
                && Int64($0.le(payload + 121, Int32.self)) == original.solder }) {
            try coord(value.solder,at:121)
        }
        try coord(value.solder,at:via ? 54 : 90)
        integer(value.solderMode,at:via ? 66 : 102)
        if !via { try coord(value.paste,at:86); integer(value.pasteMode,at:101) }
        else if value.paste != original.paste || value.pasteMode != original.pasteMode { throw PcbWriteError.unsupported("via paste") }
        if let bottom = value.bottomSolder { try coord(bottom,at:242) }
        if let linked = value.linked { boolean(linked,at:241) }
        if let fromHole = value.fromHole {
            let offset = via ? bytes.withUnsafeBytes { 258 + 9*Int($0.le(payload+246,UInt32.self)) } : 125
            boolean(fromHole,at:offset)
        }
    }
}
