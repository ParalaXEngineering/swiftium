import Foundation
import AltiumContainer
import SwiftiumModel

// eco-place E3 P4 (eco-sync-plan "Writer", bodies row): a placed footprint brings its 3D bodies as Altium's Update PCB does: the
// library ComponentBodies record placed by the component transform, and the embedded model it names copied once per board.
extension PcbLibrary {
    /// `footprint`'s body records as a placement starts from (origin (0, 0), top side): each live row with its outline, its record
    /// and the library's embedded model it names (its Models/Data block and stored payload); a model the library does not embed
    /// (linked, or missing) is not carried. Read once per footprint, placed per component (`ComponentPlacement.placed(_:bottom:)`).
    public func placementBodies(_ footprint: PcbLibraryFootprint) throws -> [PlacedBody] {
        let table = footprint.board.bodies
        guard table.count > 0 else { return [] }
        var bodies = try table.ids.map { id in
            let row = table[id]!
            guard let src = table.source(of: id), !src.isGenerated, row.contours.count == 1 else { throw LibraryError.unsupported("Footprint body without its record or with holes") }
            let record = footprint.source.streams[Int(src.stream)].bytes.withUnsafeBytes { Data($0[src.range]) }
            guard record.count >= 27 else { throw LibraryError.malformed("Footprint body record") }
            let length = record.withUnsafeBytes { Int($0.le(23, UInt32.self)) }
            guard length <= record.count - 27 else { throw LibraryError.malformed("Footprint body property length") }
            let modelID = previewProperties(Data(record[27..<27 + length]), offset: 0)["MODELID"]
            return (PlacedBody(row: row, outline: Array(footprint.board.contours[row.contours.lowerBound]), record: record, model: nil), modelID)
        }
        // Only the named models' payloads are read (the first entry of an ID, as `EmbeddedPCBModels` reads it).
        let wanted = Set(bodies.compactMap(\.1))
        let embedded = try EmbeddedPCBModels(container: container, storage: "Library/Models")
        var models: [String: PlacedBody.Model] = [:]
        if !wanted.isEmpty, !embedded.models.isEmpty {
            var cursor = LibraryCursor(try libraryStream(container, "Library/Models/Data"))
            for entry in embedded.models {
                let range = try cursor.propblock().range
                guard wanted.contains(entry.id), models[entry.id] == nil else { continue }
                models[entry.id] = .init(id: entry.id, block: Data(cursor.data[range]), payload: try libraryStream(container, entry.streamPath))
            }
        }
        for i in bodies.indices { bodies[i].0.model = bodies[i].1.flatMap { models[$0] } }
        return bodies.map(\.0)
    }
}

extension EditableLibraryArchive {
    /// The bodies of footprint item `id` as read from this library (`PcbLibrary.placementBodies`); none for an item it did not parse.
    public func placementBodies(_ id: EditableLibraryItemID) throws -> [PlacedBody] {
        guard let pcbSource, let footprint = parsed.footprint(id) else { return [] }
        return try pcbSource.placementBodies(footprint)
    }
}

extension PcbDocument {
    /// pcb-paste C2: stored body `id` as a canvas copy carries it (no model: a same-board paste reuses the stored one by MODELID):
    /// its row, outline and record as this version saves it: the copy a component move rewrote (`dependentStreams`), else the
    /// opened one, its plain outline points set to the row's (a move writes them from the row at save). Refuses a body with holes
    /// or without a stored record.
    public func bodyRecord(_ id: ComponentBodyID) throws(CommandError) -> PlacedBody {
        guard let row = board.bodies[id], let src = board.bodies.source(of: id), !src.isGenerated, row.contours.count == 1, row.contours.upperBound <= UInt32(board.contours.count) else {
            throw .refused(reason: "This 3D body cannot be copied on the canvas yet (no stored record, or holes).")
        }
        let stream = source.streams[Int(src.stream)], outline = board.contours[row.contours.lowerBound]
        // DF-1495: the moved record where the move left it (its record may have grown).
        let bytes = dependentStreams[stream.path] ?? stream.bytes
        guard let range = stream.record(src.range, in: bytes) else { throw .refused(reason: "This 3D body's moved record cannot be read back.") }
        var e = RecordEncoder(bytes: bytes.withUnsafeBytes { Data($0[range]) })
        do { try PcbRecordCodec.outlines(&e, plain: outline, shape: nil, holes: []) } catch { throw .refused(reason: "3D body outline: \(error)") }
        return PlacedBody(row: row, outline: Array(outline), record: e.bytes, model: nil)
    }
}

extension ComponentPlacement {
    /// pcb-paste C2: the translation by (`dx`, `dy`) ticks (a pasted component's bodies, `placed(_:bottom:)`).
    public static func translation(dx: Int64, dy: Int64) throws(CommandError) -> ComponentPlacement { try ComponentPlacement(x: 0, y: 0, dx: dx, dy: dy, degrees: 0) }

    /// A footprint body (`PcbLibrary.placementBodies`) placed by this transform on the side `bottom` names: its record through the
    /// move and flip body rewrite (`placedBody`, outline points too), its row's layer and layer byte, its outline, and its model's
    /// ROTZ the placed record's MODEL.3D.ROTZ (Altium stores the placed rotation in a board's Models/Data block).
    public func placed(_ body: PlacedBody, bottom: Bool) throws(CommandError) -> PlacedBody {
        var out = body
        out.record = try placedBody(body.record, shape: false, bottom: bottom, plainOutline: true)
        out.row.header.layer = try layer(body.row.header.layer)
        if out.row.layerByte != nil { out.row.layerByte = out.record[5] }
        out.outline = []
        for p in body.outline { out.outline.append(try point(p)) }
        let length = out.record.withUnsafeBytes { Int($0.le(23, UInt32.self)) }
        if var model = out.model, let rotation = previewProperties(Data(out.record[27..<27 + length]), offset: 0)["MODEL.3D.ROTZ"].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }) {
            do { model.block = try PcbDocument.editedRecord(model.block, set: [("ROTZ", String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), rotation))]) }
            catch { throw .refused(reason: "footprint body model block: \(error)") }
            out.model = model
        }
        return out
    }
}
