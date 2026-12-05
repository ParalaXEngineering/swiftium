import Foundation
import SwiftiumModel

extension PcbDocument {
    /// Whether the file holds a board (`Board6`): a compound file without one is no PcbDoc (a PCB tab refuses it).
    public var containsBoard: Bool { source.stream("Board6/Data") != nil }

    /// The 3D build's input: the board, its 3D parameters and its embedded STEP models (metadata read now, payloads
    /// decompressed and checked on demand).
    public var input3D: PCB3DInput {
        let models = Result { try EmbeddedPCBModels(container: source.container) }
        // eco-place E3 P4: a placed footprint's model the board does not store yet, from its library payload.
        let placed = Dictionary(board.placedBodies.values.compactMap { $0.model.map { ($0.id, $0.payload) } }, uniquingKeysWith: { first, _ in first })
        return PCB3DInput(board: board, parameters: preview3DParameters(),
                          stepPayload: models.map { storage in { @Sendable id in
                              guard let stored = placed[id], !storage.models.contains(where: { $0.id == id }) else { return try storage.stepPayload(modelID: id) }
                              let payload = try LibraryCompression.inflate(stored, maximumBytes: 16 * 1024 * 1024)
                              guard payload.starts(with: Data("ISO-10303-21;".utf8)) else { throw LibraryError.unsupported("Embedded model is not a STEP exchange file") }
                              return payload
                          } })
    }

    /// The Board6 outline (`VX<i>`, `VY<i>`, arcs `KIND<i>` with `CX`, `CY`, `R`, `SA`, `EA`) alone, as `preview3DParameters().outline`
    /// (eco-place EC2 slots read it without the 3D decode).
    public func boardOutline() -> [ShapeVertex] {
        board6Record.map { Self.outline(previewProperties($0, offset: 4)) } ?? []
    }

    /// The Board6 record as this version has it: edited (`constraintStreams`: a layer stack edit or `settingBoardOutline`) or
    /// as opened.
    var board6Record: Data? {
        guard let stream = source.streams.first(where: { $0.path == "Board6/Data" }), let range = stream.records.first else { return nil }
        return constraintStreams[stream.path] ?? stream.bytes.withUnsafeBytes { Data($0[range]) }
    }

    static func outline(_ p: [String: String]) -> [ShapeVertex] {
        var vertices: [ShapeVertex] = []
        for i in 0..<100_000 {
            guard let x = previewCoordinate(p["VX\(i)"]), let y = previewCoordinate(p["VY\(i)"]) else { break }
            let arc = p["KIND\(i)"].flatMap(Int.init) != 0 && p["KIND\(i)"] != nil
            vertices.append(.init(x:x,y:y,isArc:arc,
                centerX:previewCoordinate(p["CX\(i)"]) ?? 0,centerY:previewCoordinate(p["CY\(i)"]) ?? 0,
                radius:previewCoordinate(p["R\(i)"]) ?? 0,startAngle:p["SA\(i)"].flatMap { Double($0.trimmingCharacters(in:.whitespaces)) } ?? .nan,
                endAngle:p["EA\(i)"].flatMap { Double($0.trimmingCharacters(in:.whitespaces)) } ?? .nan))
        }
        return vertices
    }

    /// Bounded preview-only decoding from our/22. It never changes imported rows or saved bytes.
    public func preview3DParameters() -> PCB3DParameters {
        var result = PCB3DParameters()
        result.issues = previewImportApproximations(problems, board: board)
        if let record = board6Record {
            let p = previewProperties(record, offset: 4)
            result.outline = Self.outline(p)
            // shortcut: single legacy stack only; flex/partition and V9-only stacks need their own physical stack decoder.
            var layer = 1, visited: Set<Int> = [], total: Int64 = 0, valid = true
            while layer != 0 {
                guard (1...82).contains(layer), visited.insert(layer).inserted,
                      let copper = previewCoordinate(p["LAYER\(layer)COPTHICK"]), copper >= 0,
                      let next = p["LAYER\(layer)NEXT"].flatMap(Int.init) else { valid = false; break }
                let dielectric: Int64
                if next == 0 { dielectric = 0 }
                else if let value = previewCoordinate(p["LAYER\(layer)DIELHEIGHT"]), value >= 0 { dielectric = value }
                else { valid = false; break }
                let (sum, overflow) = total.addingReportingOverflow(copper)
                let (sum2, overflow2) = sum.addingReportingOverflow(dielectric)
                guard !overflow, !overflow2 else { valid = false; break }
                total = sum2; layer = next
            }
            if valid, visited.contains(32), total > 0 { result.thicknessTicks = total }
            result.issues.append("Thickness uses the legacy single-stack copper/dielectric chain; flex partitions and newer stack caches are unverified.")
            result.stack = board.layerStack.layers.compactMap { row in
                let kinds: [PcbLayerStack.Kind: PCB3DParameters.StackLayer.Kind] = [.signal: .signal, .plane: .plane, .core: .core, .prepreg: .prepreg,
                    .dielectric: .dielectric, .solderMask: .solderMask, .overlay: .overlay, .paste: .paste]
                guard let id = row.layerID, let kind = kinds[row.kind] else { return nil }
                return .init(name: row.name, layer: PcbLayer(id), kind: kind, thicknessTicks: row.thicknessTicks)
            }
        }
        if let stream = source.streams.first(where: { $0.path == "ComponentBodies6/Data" }) {
            // DF-1495: a moved body's record may have grown; the moved bytes are cut again (a move refuses bytes it cannot cut).
            let bytes = dependentStreams[stream.path] ?? stream.bytes.withUnsafeBytes { Data($0) }
            result.bodies = PCB3DParameters.bodies(stream.records(in: bytes) ?? [], in: bytes, issues: &result.issues)
        }
        // eco-place E3 P4: bodies placed with a footprint, from their placed records, until the save writes them.
        for (slot, placed) in board.placedBodies where board.bodies.isLive(Int(slot)) {
            if let body = PCB3DParameters.bodies([0..<placed.record.count], in: placed.record, issues: &result.issues)[0] { result.bodies[slot] = body }
        }
        // Regions6 retains the tessellated outline of shape-based cutouts, including curved slots.
        for path in ["Regions6/Data", "BoardRegions/Data"] {
            // Compound-file stream names compare case-insensitively, as the fabrication preflight reads them.
            guard let index = source.streams.firstIndex(where: { $0.path.lowercased() == path.lowercased() }) else { continue }
            let stream = source.streams[index]
            let records = stream.bytes.withUnsafeBytes { raw in stream.records.filter { range in
                let payload = BinaryRecord(raw: raw, range: range).block(0)
                guard payload.count >= 22 else { return false }
                if path == "BoardRegions/Data" { return payload.le(14, UInt16.self) > 0 }
                let length = Int(payload.le(18, UInt32.self))
                guard length <= payload.count - 22 else { return false }
                let p = Values(UnsafeRawBufferPointer(rebasing: payload[22..<22+length]), ["ISBOARDCUTOUT"])
                return p[0].map { p.p.bool($0.range) } == true
            } }
            guard !records.isEmpty else { continue }
            let selected = CutStream(path: stream.path, framing: stream.framing, bytes: stream.bytes, head: stream.head,
                                     records: records, problems: [], headerCount: nil)
            let regions = PcbImport.outlined(Source(index: UInt32(index), stream: selected), type: 11, shapeBased: false,
                keys: ["ISBOARDCUTOUT"], RegionColumns.self, board.document) { header, byte, values, outline, holes, _ in
                Region(header: header, kind: values[1].map { values.p.bool($0.range) } == true ? 1 : 0, contours: outline..<holes.upperBound, layerByte: byte)
            }
            for id in regions.table.ids {
                let region = regions.table[id]!
                let rings = region.contours.map { Array(regions.contours[$0]) }
                // BoardRegions describes physical material, even when its saved ISBOARDCUTOUT flag is TRUE (OpenRex).
                if path == "BoardRegions/Data" { result.cutouts += rings.dropFirst().map { [$0] } }
                else { result.cutouts.append(rings) }
            }
            result.issues += regions.problems.map { "Board cutout: \($0)" }
        }
        return result
    }
}

extension PCB3DParameters {
    /// The 3D metadata of component body records (a PcbDoc's `ComponentBodies6`, a footprint's body records) in `bytes`, by
    /// body slot: model kind, embedded model ID, placement, colour, opacity and projection.
    static func bodies(_ records: [Range<Int>], in bytes: Data, issues: inout [String]) -> [UInt32: Body] {
        var bodies: [UInt32: Body] = [:]
        for (slot, range) in records.enumerated() {
            let data = Data(bytes[range])
            guard data.count >= 27 else { continue }
            let length = data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:23,as:UInt32.self).littleEndian) }
            guard length <= data.count - 27 else { continue }
            let p = previewProperties(Data(data[27..<27+length]), offset:0)
            var placement: PCB3DParameters.Body.Placement?
            func angle(_ key: String) -> Double? {
                guard let text = p[key] else { return 0 }
                guard let value = Double(text.trimmingCharacters(in:.whitespaces)), value.isFinite, abs(value) <= 360_000 else { return nil }
                return value
            }
            if let x = previewCoordinate(p["MODEL.2D.X"]), let y = previewCoordinate(p["MODEL.2D.Y"]),
               let z = previewCoordinate(p["MODEL.3D.DZ"] ?? "0mil"), let r = angle("MODEL.2D.ROTATION"),
               let rx = angle("MODEL.3D.ROTX"), let ry = angle("MODEL.3D.ROTY"), let rz = angle("MODEL.3D.ROTZ") {
                placement = .init(xTicks:x,yTicks:y,zTicks:z,rotation:r,rotationX:rx,rotationY:ry,rotationZ:rz)
            }
            let opacity = p["BODYOPACITY3D"].map { Double($0.trimmingCharacters(in:.whitespaces)) ?? .nan } ?? 1
            let validOpacity = opacity.isFinite && (0...1).contains(opacity)
            if !validOpacity { issues.append("Body \(slot): invalid opacity; opaque fallback used.") }
            let override = p["BODYOVERRIDECOLOR"]?.trimmingCharacters(in:.whitespaces).uppercased()
            if let override, !["TRUE","FALSE","T","F"].contains(override) {
                issues.append("Body \(slot): invalid colour override; model colours used.")
            }
            bodies[UInt32(slot)] = .init(modelType:p["MODEL.MODELTYPE"].flatMap(Int.init),
                projection:p["BODYPROJECTION"].flatMap(Int.init),colorBGR:p["BODYCOLOR3D"].flatMap(UInt32.init),
                overrideColor:["TRUE","T"].contains(override ?? ""),opacity:validOpacity ? opacity : 1,modelID:p["MODELID"],placement:placement)
        }
        return bodies
    }
}

extension EditableLibraryArchive {
    /// The 3D build's input for footprint `id` as `board` shows it now (editor-ux F13): `parameters` (the caller's board around
    /// it) with the footprint's saved body metadata (the editor does not edit bodies, so their slots still match) and the
    /// library's embedded models (`Library/Models`). A footprint added in the editor has no saved bodies.
    public func input3D(_ id: EditableLibraryItemID, board: Board, parameters: PCB3DParameters,item: EditableLibraryItem? = nil) -> PCB3DInput {
        if let item, let copy = copySources.source(for: item) {
            return copy.archive.input3D(copy.id, board: board, parameters: parameters, item: item)
        }
        var parameters = parameters
        parameters.issues += previewImportApproximations(parsed.footprint(id)?.problems ?? [], board: board)
        if let source = parsed.footprint(id)?.source, let stream = source.streams.first(where: { s in s.records.first.map { s.bytes[s.bytes.startIndex + $0.lowerBound] } == 12 }) {
            parameters.bodies = PCB3DParameters.bodies(stream.records, in: stream.bytes.withUnsafeBytes { Data($0) }, issues: &parameters.issues)
        }
        parameters.bodies = parameters.bodies.filter { slot,_ in ComponentBodyID(board.document,slot).map { board.bodies[$0] != nil } ?? false }
        var payloads: [String:Data] = [:]
        for (slot,body) in item?.stepBodies ?? [:] {
            let p = body.placement
            var metadata = parameters.bodies[slot] ?? .init(modelType:1,projection:0)
            metadata.modelType = 1; metadata.modelID = body.modelID
            metadata.placement = .init(xTicks:p.x,yTicks:p.y,zTicks:p.standoff,rotation:p.rotation,rotationX:p.rotationX,rotationY:p.rotationY,rotationZ:p.rotationZ)
            parameters.bodies[slot] = metadata
            if let step = body.step { payloads[body.modelID] = step }
        }
        let authored = payloads
        let models = Result { try EmbeddedPCBModels(container: container, storage: "Library/Models") }
        return PCB3DInput(board: board, parameters: parameters, stepPayload: models.map { storage in { @Sendable id in if let step = authored[id] { return step }; return try storage.stepPayload(modelID: id) } })
    }
}

private func previewImportApproximations(_ problems: [RecordProblem], board: Board) -> [String] {
    let current = Set(board.vias.ids.compactMap { board.vias[$0]?.diameterApproximation })
    let approximations = problems.filter { if case let .approximation(message) = $0.reason { current.contains(message) } else { false } }
    return approximations.prefix(10).map(\.description)
        + (approximations.count > 10 ? ["\(approximations.count - 10) more import approximations"] : [])
        + current.sorted().filter { message in !approximations.contains { $0.description.contains(message) } }
}

func previewProperties(_ data: Data, offset: Int) -> [String:String] {
    guard offset <= data.count else { return [:] }
    return data.withUnsafeBytes { raw in
        var result: [String:String] = [:]
        let bytes = UnsafeRawBufferPointer(rebasing:raw[offset...])
        forEachProperty(bytes) { key,value in
            let name = bytes.string(key).uppercased()
            if result[name] == nil { result[name] = bytes.string(value) }
        }
        return result
    }
}
func previewCoordinate(_ text: String?) -> Int64? {
    guard let text else { return nil }
    let data = Data(text.utf8)
    return data.withUnsafeBytes { $0.coord(0..<$0.count) }
}
