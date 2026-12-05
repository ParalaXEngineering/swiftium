import Foundation
import SwiftiumModel

extension PcbImport {
    static func planeRules(_ source: Source?) -> [PCBPlaneRule] {
        guard let stream = source?.stream else { return [] }
        return stream.bytes.withUnsafeBytes { raw in
            stream.records.flatMap { range -> [PCBPlaneRule] in
                guard range.count >= 6 else { return [] }
                let p = UnsafeRawBufferPointer(rebasing:raw[range.lowerBound+6..<range.upperBound])
                var values: [String:String] = [:], coordinates: [String:Int64] = [:]
                forEachProperty(p) { key,value in
                    let name = p.string(key).uppercased()
                    values[name] = p.string(value)
                    if ["CLEARANCE","RELIEFEXPANSION","RELIEFAIRGAP","RELIEFCONDUCTORWIDTH"].contains(name.components(separatedBy:".").last!) { coordinates[name] = p.coord(value) }
                }
                guard let kind = values["RULEKIND"]?.lowercased(),["planeclearance","planeconnect"].contains(kind) else { return [] }
                let advanced = values.keys.contains { $0.hasPrefix("PAD.") || $0.hasPrefix("VIA.") }
                let scope = values["SCOPE1EXPRESSION"] ?? "All"
                // FURU: these unary rules also save DifferentNets; native output still applies them.
                let supported = ["anynet", "differentnets"].contains((values["NETSCOPE"] ?? "AnyNet").lowercased())
                    && (values["LAYERKIND"] ?? "SameLayer").lowercased() == "samelayer"
                func rule(_ prefix:String, scope:String, supported:Bool) -> PCBPlaneRule {
                    PCBPlaneRule(name:values["NAME"] ?? "",scope:scope,
                        secondScope:values["SCOPE2EXPRESSION"] ?? "All",priority:Int(values["PRIORITY"] ?? "1") ?? 0,
                        enabled:values["ENABLED"]?.uppercased() != "FALSE",isClearance:kind == "planeclearance",
                        clearance:coordinates["CLEARANCE"],style:values[prefix+"PLANECONNECTSTYLE"],expansion:coordinates[prefix+"RELIEFEXPANSION"],
                        airGap:coordinates[prefix+"RELIEFAIRGAP"],conductorWidth:coordinates[prefix+"RELIEFCONDUCTORWIDTH"],
                        entries:values[prefix+"RELIEFENTRIES"].flatMap(Int.init),supported:supported)
                }
                // An advanced PlaneConnect rule saves one setting set per object type and no plain set: one row
                // per saved set, its scope narrowed to that object type.
                guard advanced, kind == "planeconnect" else { return [rule("",scope:scope,supported:supported && !advanced)] }
                return [("PAD.","IsPad"),("VIA.","IsVia")].filter { prefix,_ in values.keys.contains { $0.hasPrefix(prefix) } }
                    .map { prefix,object in rule(prefix,scope:"(\(scope)) and \(object)",supported:supported) }
            }
        }
    }

    /// Rows of a Regions6 or ShapeBasedRegions6 stream saved with `ISBOARDCUTOUT=TRUE`.
    static func boardCutouts(_ source: Source?) -> Set<UInt32> {
        guard let stream = source?.stream else { return [] }
        var result = Set<UInt32>()
        for (slot, range) in stream.records.enumerated() {
            let bytes = stream.bytes.withUnsafeBytes { Data($0[range]) }
            guard bytes.count >= 27 else { continue }
            let length = bytes.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 23, as: UInt32.self).littleEndian) }
            guard length <= bytes.count-27, ["TRUE", "T"].contains(previewProperties(Data(bytes[27..<27+length]), offset: 0)["ISBOARDCUTOUT"]?.uppercased() ?? "") else { continue }
            result.insert(UInt32(slot))
        }
        return result
    }

    /// Only observed automatic cache-state patterns are decoded; never interpret disputed style ordinals. Other states
    /// (manual per-object connection settings) are reported and the plane rules decide. A block too short for a field
    /// leaves it 0 (cache invalid, rule-driven): Altium 26.1.1 re-saved Swiftium's 63-byte pad blocks with zeros at
    /// 96-102 (B224).
    static func planeOverrideIssues(_ source: Source?, via: Bool) -> [String] {
        guard let stream = source?.stream else { return [] }
        let unsupported = stream.bytes.withUnsafeBytes { raw in
            stream.records.contains { range in
                let p = BinaryRecord(raw:raw,range:range).block(via ? 0 : 4)
                let offsets = via ? [60,61,62,63,64,65,67] : [96,97,98,99,100,103,104]
                return offsets.contains { $0 < p.count && p[$0] > 1 }
            }
        }
        return unsupported ? ["Plane connection settings saved per object in \(stream.path) are not applied; plane rules decide"] : []
    }
}
