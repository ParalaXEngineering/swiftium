import Foundation
import AltiumContainer
import SwiftiumModel

func footprintMils(_ ticks: Int64) -> String {
    let whole = ticks / 10_000, remainder = abs(ticks % 10_000)
    guard remainder != 0 else { return String(whole) }
    let digits = String(10_000+remainder).dropFirst().replacingOccurrences(of:"0+$",with:"",options:.regularExpression)
    return (ticks < 0 && whole == 0 ? "-" : "")+String(whole)+"."+digits
}
func footprintSTEPBodies(_ footprint: PcbLibraryFootprint) -> [UInt32:FootprintSTEPBody] {
    guard let stream = footprint.source.streams.first(where:{ stream in stream.records.first.map { stream.bytes[$0.lowerBound] == 12 } == true }) else { return [:] }
    var bodies: [UInt32:FootprintSTEPBody] = [:]
    let bytes = stream.bytes.withUnsafeBytes { Data($0) }
    for (slot,range) in stream.records.enumerated() {
        let raw = Data(bytes[range])
        guard raw.count >= 27 else { continue }
        let length = raw.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:23,as:UInt32.self).littleEndian) }
        guard length <= raw.count-27 else { continue }
        let p = previewProperties(Data(raw[27..<27+length]),offset:0)
        guard p["MODEL.MODELTYPE"] == "1", let id = p["MODELID"], !id.isEmpty,
              let x = previewCoordinate(p["MODEL.2D.X"]), let y = previewCoordinate(p["MODEL.2D.Y"]) else { continue }
        let placement = FootprintBodyPlacement(x:x,y:y,standoff:previewCoordinate(p["MODEL.3D.DZ"]) ?? 0,
            rotation:p["MODEL.2D.ROTATION"].flatMap(Double.init) ?? 0,rotationX:p["MODEL.3D.ROTX"].flatMap(Double.init) ?? 0,
            rotationY:p["MODEL.3D.ROTY"].flatMap(Double.init) ?? 0,rotationZ:p["MODEL.3D.ROTZ"].flatMap(Double.init) ?? 0)
        bodies[UInt32(slot)] = .init(modelID:id,name:p["MODEL.NAME"] ?? "",placement:placement)
    }
    return bodies
}

/// The candidate model IDs that occur, as ANSI (CP1252) bytes like the parser decodes values, anywhere in `bytes`.
/// No stream parsing and no minimum length: over-transfer only embeds an unused model, a missed one loses it.
func libraryModelIDs(_ candidates: some Sequence<String>,mentionedIn bytes: Data) -> Set<String> {
    Set(candidates.filter { id in id.data(using:.windowsCP1252).map { bytes.range(of:$0) != nil } == true })
}

/// MODELID of every body record (type 12) as the readers see it, decoding `UNICODE__`/`%UTF8%` twins too (previewProperties does not).
func footprintModelIDs(_ footprint: PcbLibraryFootprint?) -> Set<String> {
    guard let stream = footprint?.source.streams.first(where:{ stream in stream.records.first.map { stream.bytes[$0.lowerBound] == 12 } == true }) else { return [] }
    var ids = Set<String>()
    let bytes = stream.bytes.withUnsafeBytes { Data($0) }
    for range in stream.records {
        let raw = Data(bytes[range])
        guard raw.count >= 27 else { continue }
        let length = raw.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:23,as:UInt32.self).littleEndian) }
        let props = raw[27..<(length <= raw.count-27 ? 27+length : raw.count)]
        props.withUnsafeBytes { buffer in
            forEachProperty(buffer) { key,value in
                let (plain,encoding) = buffer.twin(key)
                if buffer.matches(plain,"MODELID") { ids.insert(buffer.string(value,encoding)) }
            }
        }
    }
    return ids
}

extension EditableLibraryArchive {
    /// The STEP model of `item`'s body `slot`: its own bytes, else the embedded payload of the library it was read or copied from.
    public func stepPayload(_ item: EditableLibraryItem,slot: UInt32) -> Data? {
        guard let body = item.stepBodies[slot] else { return nil }
        if let step = body.step { return step }
        let container = copySources.source(for:item)?.archive.container ?? container
        return try? EmbeddedPCBModels(container:container,storage:"Library/Models").stepPayload(modelID:body.modelID)
    }
    /// Carry embedded models when an item crosses libraries; each copied model has its own identity.
    func copySTEPAssets(_ original: EditableLibraryItem) throws -> EditableLibraryItem {
        var item = original
        let models = try EmbeddedPCBModels(container:container,storage:"Library/Models")
        for (slot,var body) in item.stepBodies {
            if body.step == nil { body.step = try models.stepPayload(modelID:body.modelID) }
            body.modelID = "{"+UUID().uuidString+"}"
            if body.name.isEmpty { body.name = models.models.first { $0.id == original.stepBodies[slot]?.modelID }?.name ?? "Model.step" }
            item.stepBodies[slot] = body
        }
        return item
    }
    func appendSTEPModels(_ model: EditableLibrary,changes: inout [String:Data?]) throws {
        guard model.kind == .pcb else { return }
        let embedded = try EmbeddedPCBModels(container:container,storage:"Library/Models")
        var known = Set(embedded.models.map(\.id)), count = embedded.models.count
        var metadata = try container.stream("Library/Models/Data").map { _ in try libraryStream(container,"Library/Models/Data") } ?? Data()
        var added: [String:Data] = [:]
        for id in model.order {
            for body in model.items[id]!.stepBodies.sorted(by:{$0.key < $1.key}).map(\.value) {
                guard let step = body.step else { continue }
                if known.contains(body.modelID) {
                    let previous = try added[body.modelID] ?? embedded.stepPayload(modelID:body.modelID)
                    guard previous == step else { throw LibraryError.unsupported("Conflicting embedded model identity") }
                    continue
                }
                var checksum: UInt32 = 0
                for (i,b) in step.enumerated() { checksum = checksum &+ UInt32(b) &* UInt32(truncatingIfNeeded:max(1,i)) }
                let p = body.placement
                let pairs = [("EMBED","TRUE"),("MODELSOURCE","Undefined"),("ID",body.modelID),
                    ("ROTX",String(format:"%.3f",locale:Locale(identifier:"en_US_POSIX"),p.rotationX)),
                    ("ROTY",String(format:"%.3f",locale:Locale(identifier:"en_US_POSIX"),p.rotationY)),
                    ("ROTZ",String(format:"%.3f",locale:Locale(identifier:"en_US_POSIX"),p.rotationZ)),
                    ("DZ",String(p.standoff)),("CHECKSUM",String(Int32(bitPattern:checksum))),("NAME",body.name)]
                guard pairs.allSatisfy({ !$0.1.contains(where:{ "|\0".contains($0) }) }), let payload = (pairs.map { $0+"="+$1 }.joined(separator:"|")+"\0").data(using:.windowsCP1252) else { throw LibraryError.unsupported("STEP model metadata encoding") }
                metadata += try libraryBlock(payload)
                changes["Library/Models/\(count)"] = try libraryDeflate(step)
                count += 1; known.insert(body.modelID); added[body.modelID] = step
            }
            // B130: a pasted body record footprintSTEPBodies cannot decode keeps its MODELID; carry that source model and its metadata block as-is.
            let item = model.items[id]!
            guard let copy = copySources.source(for:item) else { continue }
            let source = try EmbeddedPCBModels(container:copy.archive.container,storage:"Library/Models")
            var referenced = footprintModelIDs(copy.archive.parsed.footprint(copy.id))
            for (path,bytes) in changes where path.hasPrefix(item.storage+"/") {
                guard let bytes else { continue }
                referenced.formUnion(libraryModelIDs(source.models.map(\.id),mentionedIn:bytes))
            }
            referenced.formIntersection(source.models.map(\.id))
            guard !referenced.isEmpty else { continue }
            var cursor = LibraryCursor(try libraryStream(copy.archive.container,"Library/Models/Data"))
            for entry in source.models {
                let block = try cursor.propblock()
                guard referenced.remove(entry.id) != nil else { continue }
                let payload = try source.payload(modelID:entry.id)
                if known.contains(entry.id) {
                    guard try (added[entry.id] ?? embedded.payload(modelID:entry.id)) == payload else { throw LibraryError.unsupported("Conflicting embedded model identity") }
                    continue
                }
                metadata += cursor.data[block.range]
                changes["Library/Models/\(count)"] = try libraryStream(copy.archive.container,entry.streamPath)
                count += 1; known.insert(entry.id); added[entry.id] = payload
            }
        }
        if count != embedded.models.count { changes["Library/Models/Data"] = metadata; changes["Library/Models/Header"] = libraryLE(UInt32(count)) }
    }
}
func footprintBodyRecord(_ row: ComponentBody,body: FootprintSTEPBody,board: Board,raw: Data?) throws -> Data {
    try body.placement.validate()
    let p = body.placement
    var checksum: UInt32 = 0
    if let step = body.step { for (i,b) in step.enumerated() { checksum = checksum &+ UInt32(b) &* UInt32(truncatingIfNeeded:max(1,i)) } }
    let fields = [("MODELID",body.modelID),("MODEL.CHECKSUM",String(checksum)),("MODEL.EMBED","TRUE"),("MODEL.NAME",body.name),
        ("MODEL.2D.X",footprintMils(p.x)+"mil"),("MODEL.2D.Y",footprintMils(p.y)+"mil"),("MODEL.2D.ROTATION",String(p.rotation)),
        ("MODEL.3D.ROTX",String(p.rotationX)),("MODEL.3D.ROTY",String(p.rotationY)),("MODEL.3D.ROTZ",String(p.rotationZ)),("MODEL.3D.DZ",footprintMils(p.standoff)+"mil"),
        ("STANDOFFHEIGHT",footprintMils(row.standoffHeight)+"mil"),("OVERALLHEIGHT",footprintMils(row.overallHeight)+"mil")]
    if var raw {
        let n = raw.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:23,as:UInt32.self).littleEndian) }
        guard n <= raw.count-27 else { throw LibraryError.malformed("Component body property length") }
        var edits = Dictionary(uniqueKeysWithValues:fields.map { ($0.0,Optional($0.1)) })
        // Existing models keep their checksum when only their placement is edited.
        if body.step == nil { edits["MODEL.CHECKSUM"] = nil }
        let bytes = try libraryPropertyEdits(Data(raw[27..<27+n]),edits)
        raw.replaceSubrange(23..<27+n,with:libraryLE(UInt32(bytes.count))+bytes)
        // The outline points follow the properties; a moved contour replaces them (holes and any tail after them stay as stored).
        let at = 27+bytes.count
        guard raw.count >= at+4 else { throw LibraryError.malformed("Component body outline") }
        let count = raw.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:at,as:UInt32.self).littleEndian) }
        guard raw.count >= at+4+16*count else { throw LibraryError.malformed("Component body outline") }
        if row.contours.count == 1, row.contours.upperBound <= UInt32(board.contours.count) {
            let outline = Array(board.contours[row.contours.lowerBound])
            let stored = raw.withUnsafeBytes { b in (0..<count).map { i in
                ContourPoint(x:FractionalCoord(exactly:Double(bitPattern:b.loadUnaligned(fromByteOffset:at+4+16*i,as:UInt64.self).littleEndian)) ?? FractionalCoord(0),
                             y:FractionalCoord(exactly:Double(bitPattern:b.loadUnaligned(fromByteOffset:at+12+16*i,as:UInt64.self).littleEndian)) ?? FractionalCoord(0)) } }
            if stored != outline {
                var points = libraryLE(UInt32(outline.count))
                for point in outline {
                    guard FractionalCoord(exactly:point.x.doubleValue) == point.x,FractionalCoord(exactly:point.y.doubleValue) == point.y else { throw LibraryError.unsupported("Fractional body point cannot be represented exactly") }
                    points += libraryLE(point.x.doubleValue.bitPattern)+libraryLE(point.y.doubleValue.bitPattern)
                }
                raw.replaceSubrange(at..<at+4+16*count,with:points)
            }
        }
        raw.replaceSubrange(1..<5,with:libraryLE(UInt32(raw.count-5)))
        return raw
    }
    guard row.contours.count == 1, row.contours.upperBound <= UInt32(board.contours.count),body.step != nil else { throw LibraryError.unsupported("New STEP body requires an outline and embedded payload") }
    let leading = [("V7_LAYER","MECHANICAL1"),("NAME"," "),("KIND","0"),("SUBPOLYINDEX","-1"),("UNIONINDEX","0"),("ARCRESOLUTION","0.5mil"),("ISSHAPEBASED","FALSE"),("CAVITYHEIGHT","0mil")]
    let middle = [("BODYPROJECTION","0"),("ARCRESOLUTION","0.5mil"),("BODYCOLOR3D","8421504"),("BODYOPACITY3D","1.000"),("IDENTIFIER",""),("TEXTURE",""),("TEXTURECENTERX","0mil"),("TEXTURECENTERY","0mil"),("TEXTURESIZEX","0mil"),("TEXTURESIZEY","0mil"),("TEXTUREROTATION","0")]
    let ordered = leading + Array(fields.suffix(2)) + middle + Array(fields.dropLast(2)) + [("MODEL.SNAPCOUNT","0"),("MODEL.MODELTYPE","1"),("MODEL.MODELSOURCE","Undefined")]
    let props = try libraryCreationProperties(ordered)
    var payload = Data([57])+libraryLE(UInt16(12))+Data(repeating:255,count:10)+Data(count:5)+props
    let outline = board.contours[row.contours.lowerBound]
    payload += libraryLE(UInt32(outline.count))
    for point in outline { payload += libraryLE(point.x.doubleValue.bitPattern)+libraryLE(point.y.doubleValue.bitPattern) }
    return Data([12])+libraryLE(UInt32(payload.count))+payload
}
