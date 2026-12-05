import Foundation
import SwiftiumModel

extension PcbDocument {
    /// Corrupt source records refuse; features the viewer does not draw return warnings naming them, and the export leaves them
    /// out as the viewer does. Every board cutout reaches the profile through `preview3DParameters()`, the 3D viewer's board shape.
    public func validateFabrication() throws -> [String] {
        var shapeBased: [Int] = [], arrays = 0
        for stream in source.streams {
            // CustomShapes/CornerRadiusChamfer pads and PADINDEX regions export what the scene draws for them (their saved land
            // shape and region records).
            let path = stream.path.lowercased()
            if path == "embeddedboards6/data" {
                for range in stream.records {
                    let p = previewProperties(stream.bytes.withUnsafeBytes { Data($0[range]) }, offset: 4)
                    if !["TRUE", "T"].contains(p["ISVIEWPORT"]?.uppercased() ?? "") { arrays += 1 }
                }
            }
            if path == "board6/data", let record = stream.records.first {
                let p = previewProperties(stream.bytes.withUnsafeBytes { Data($0[record]) }, offset: 4)
                let xKeys = p.keys.filter { $0.hasPrefix("VX") && Int($0.dropFirst(2)) != nil }
                let yKeys = p.keys.filter { $0.hasPrefix("VY") && Int($0.dropFirst(2)) != nil }
                guard xKeys.count >= 3, xKeys.count == yKeys.count, xKeys.count <= 100_000 else {
                    throw CommandError.invalidArgument("Invalid saved fabrication board outline")
                }
                for i in 0..<xKeys.count {
                    guard previewCoordinate(p["VX\(i)"]) != nil, previewCoordinate(p["VY\(i)"]) != nil,
                          let kind = Int(p["KIND\(i)"] ?? "0"), kind == 0 || kind == 1 else {
                        throw CommandError.invalidArgument("Invalid saved fabrication board outline vertex \(i)")
                    }
                }
            }
            if path == "texts6/data" {
                for range in stream.records {
                    let bytes = stream.bytes.withUnsafeBytes { Data($0[range]) }
                    guard bytes.count >= 5 else { continue }
                    let n = bytes.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 1, as: UInt32.self).littleEndian) }
                    // Inverted, framed and offset text export what the shared scene draws (DF-181), so only the record length is checked.
                    guard n <= bytes.count-5 else { throw CommandError.invalidArgument("Invalid fabrication text record") }
                }
            }
            if path == "boardregions/data" {
                try stream.bytes.withUnsafeBytes { raw in
                    for range in stream.records where BinaryRecord(raw: raw, range: range).block(0).count < 22 {
                        throw CommandError.invalidArgument("Invalid fabrication board region")
                    }
                }
            }
            if ["regions6/data", "shapebasedregions6/data"].contains(path) {
                for (slot, range) in stream.records.enumerated() {
                    let bytes = stream.bytes.withUnsafeBytes { Data($0[range]) }
                    guard bytes.count >= 27 else { continue }
                    let length = bytes.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 23, as: UInt32.self).littleEndian) }
                    guard length <= bytes.count-27 else { throw CommandError.invalidArgument("Invalid fabrication region properties") }
                    let p = previewProperties(Data(bytes[27..<27+length]), offset: 0)
                    // Any cutout cuts the 3D board shape and the profile; its region draws on its layer as any region does.
                    if ["TRUE", "T"].contains(p["ISBOARDCUTOUT"]?.uppercased() ?? "") {
                        if path == "shapebasedregions6/data" { shapeBased.append(slot) }
                    }
                }
            }
        }
        // The profile and 3D draw Regions6 contours (Pcb3DParameters): a ShapeBasedRegions6 cutout is drawn through a matching Regions6
        // cyclic contour, in either direction (1 tick). One without it is drawn nowhere, so it is named.
        var warnings = arrays > 0 ? ["Embedded board array not drawn (\(arrays))"] : []
        if !shapeBased.isEmpty {
            let rings = preview3DParameters().cutouts.compactMap(\.first)
            var missing: [String] = []
            for slot in shapeBased {
                guard slot < board.shapeBasedRegions.slotCount, board.shapeBasedRegions.isLive(slot) else { missing.append("ShapeBasedRegions6(\(slot))"); continue }
                var outline = Array(board.shapeOutlines[board.shapeBasedRegions.columns.outline[slot]])
                // Shape records save the closing vertex as well as the ring's vertices.
                if outline.count > 1, outline.first?.x == outline.last?.x, outline.first?.y == outline.last?.y { outline.removeLast() }
                let matches = rings.indices.filter { index in
                    let ring = rings[index]
                    guard ring.count == outline.count, ring.count >= 3 else { return false }
                    return ring.indices.contains { start in
                        [1, -1].contains { direction in
                            outline.indices.allSatisfy { i in
                                let p = ring[(start + direction*i + ring.count)%ring.count], v = outline[i]
                                return abs(p.x.doubleValue - Double(v.x)) <= 1 && abs(p.y.doubleValue - Double(v.y)) <= 1
                            }
                        }
                    }
                }
                if matches.isEmpty { missing.append("ShapeBasedRegions6(\(slot))") }
            }
            if !missing.isEmpty { warnings.append("Board cutout not drawn: \(missing.joined(separator: ", ")) has no Regions6 contour") }
        }
        return warnings
    }

    /// Board6's user origin; fabrication coordinates subtract it from absolute primitive coordinates.
    public func fabricationOrigin() throws -> (x: Int64, y: Int64) {
        guard let stream = source.streams.first(where: { $0.path.lowercased() == "board6/data" }), let record = stream.records.first else {
            throw CommandError.invalidArgument("Fabrication export requires a Board6 record")
        }
        let properties = previewProperties(stream.bytes.withUnsafeBytes { Data($0[record]) }, offset: 4)
        guard let x = previewCoordinate(properties["ORIGINX"] ?? "0mil"), let y = previewCoordinate(properties["ORIGINY"] ?? "0mil") else {
            throw CommandError.invalidArgument("Invalid board origin")
        }
        return (x, y)
    }
}
