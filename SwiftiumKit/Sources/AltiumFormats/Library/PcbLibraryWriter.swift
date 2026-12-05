import Foundation
import AltiumContainer
import SwiftiumModel

extension EditableLibraryArchive {
    func footprintStreams(id: EditableLibraryItemID,item: EditableLibraryItem,board b: Board) throws -> [String:Data?] {
        let snapshot = parsed.footprint(id), old = snapshot?.board
        if let old {
            guard b.document == old.document, b.tracks.isVersion(of:old.tracks), b.pads.isVersion(of:old.pads) else { throw LibraryError.unsupported("Footprint identity changed") }
            guard sameRows(b.components,old.components),sameRows(b.nets,old.nets),sameRows(b.layers,old.layers),sameRows(b.polygons,old.polygons),sameRows(b.shapeBasedRegions,old.shapeBasedRegions), b.layerStack == old.layerStack,b.rules == old.rules,b.maskRules == old.maskRules,b.planeRules == old.planeRules else { throw LibraryError.unsupported("Unsupported footprint table/rule edit") }
        } else {
            guard b.components.count == 0,b.nets.count == 0,b.polygons.count == 0,b.shapeBasedRegions.count == 0 else { throw LibraryError.unsupported("New footprint contains unsupported records") }
            let expected = pcbSettings!
            guard Array(b.layers.ids).map({ b.layers[$0]! }) == Array(expected.layers.ids).map({ expected.layers[$0]! }),b.layerStack == expected.layerStack,b.rules == expected.rules,b.planeRules == expected.planeRules,b.maskRules == expected.maskRules else { throw LibraryError.unsupported("New footprint must inherit this library's global layer/settings values") }
        }
        let path = item.storage+"/Data"
        let source = try snapshot.map { _ in try libraryStream(container,path) }
        var prefix = Data(), ranges: [Range<Int>] = []
        if let source {
            var cursor = LibraryCursor(source); _ = try cursor.nameBlock(); prefix = Data(source[..<cursor.offset])
            let cut = Data(source.dropFirst(cursor.offset)).withUnsafeBytes { CutStream.walk($0,framing:.binary,expected:nil) }
            guard cut.misfit == nil else { throw LibraryError.unsupported("Footprint has damaged record framing") }
            ranges = cut.records.map { $0.lowerBound+cursor.offset..<$0.upperBound+cursor.offset }
        } else { prefix = try libraryName(item.name) }
        if let original = originalItem(id), original.name != item.name { prefix = try libraryName(item.name) }
        var records: [Int:Data?] = [:], appended: [AppendedLibraryPrimitive] = []
        var shapeOwners: Set<Int> = [],maskOwners: Set<Int> = [],customMaskOwners: Set<Int> = []
        for family in ["CustomShapes","CustomMaskShapes","CornerRadiusChamfer","ExtendedPrimitiveInformation"] {
            let nested = item.storage+"/"+family+"/Data",inline = item.storage+"/"+family
            for stream in [container.stream(nested),container.stream(inline)].compactMap({ $0 }) {
            let table = try LibraryPcbAuxiliary(container,path:stream.path)
            for properties in table.properties {
                guard let index = Int(properties["PRIMITIVEINDEX"] ?? ""),ranges.indices.contains(index) else { throw LibraryError.unsupported("Owned side table has an unresolved primitive index") }
                let start = ranges[index].lowerBound
                if family == "CustomShapes" || family == "CornerRadiusChamfer" { shapeOwners.insert(start) }
                else { maskOwners.insert(start); if family == "CustomMaskShapes" { customMaskOwners.insert(start) } }
            }
            }
        }
        var wide = try container.stream(item.storage+"/WideStrings").map { _ in try libraryProperties(libraryStream(container,item.storage+"/WideStrings")) } ?? [:]
        var wideChanges: [String:String?] = [:]
        var nextWide = (wide.keys.compactMap { $0.hasPrefix("ENCODEDTEXT") ? Int32($0.dropFirst(11)) : nil }.max() ?? -1)
        func bytes<S:RowStorage>(_ table: Table<S>,_ baseline: Table<S>?,_ id: ID<S.Row>) throws -> Data? {
            guard let src = baseline?.source(of:id),let snapshot else { return nil }
            guard Int(src.stream) < snapshot.source.streams.count else { throw LibraryError.unsupported("Invalid footprint source") }
            let stream = snapshot.source.streams[Int(src.stream)]
            guard stream.path.caseInsensitiveCompare(path) == .orderedSame else { throw LibraryError.unsupported("Primitive belongs to another stream") }
            return stream.bytes.withUnsafeBytes { Data($0[src.range]) }
        }
        func copied<S>(_ row: S,_ slot: UInt32) -> CopiedLibraryPrimitive? {
            let object: LibraryObjectID?
            switch row {
            case is Track: object = .track(TrackID(b.document,slot)!)
            case is Arc: object = .arc(ArcID(b.document,slot)!)
            case is Pad: object = .pad(PadID(b.document,slot)!)
            case is Via: object = .via(ViaID(b.document,slot)!)
            case is Fill: object = .fill(FillID(b.document,slot)!)
            case is PcbText: object = .text(TextID(b.document,slot)!)
            case is Region: object = .region(RegionID(b.document,slot)!)
            default: object = nil
            }
            return object.flatMap { item.copiedPrimitives[$0] }
        }
        func copiedRow<S>(_ template: CopiedLibraryPrimitive,_ row: S) -> S? {
            let value: Any
            switch template.value {
            case let .track(r): value = r
            case let .arc(r): value = r
            case let .pad(r): value = r
            case let .via(r): value = r
            case let .fill(r): value = r
            case let .text(r): value = r
            case let .region(h,k,_,_):
                guard let r = row as? Region else { return nil }
                value = Region(header:h,kind:k,contours:r.contours,layerByte:r.layerByte)
            default: return nil
            }
            return value as? S
        }
        var appending = false
        func rows<S: RowStorage>(_ table: Table<S>,_ baseline: Table<S>?,encode: (S.Row,S.Row?,Data?) throws -> Data) throws where S.Row: Equatable {
            if let baseline {
                guard table.isVersion(of:baseline) else { throw LibraryError.unsupported("Primitive table identity changed") }
                for id in baseline.ids where table[id] == nil { records[Int(baseline.source(of:id)!.start)] = .some(nil) }
            }
            for id in table.ids {
                let row = table[id]!, template = baseline?[id] == nil ? copied(table[id]!,id.slot) : nil
                let previous = baseline?[id] ?? template.flatMap { copiedRow($0,row) }
                let raw = try bytes(table,baseline,id) ?? template?.bytes
                var changed = baseline?[id] == nil || row != previous
                if baseline?[id] != nil,let region = row as? Region, let before = previous as? Region, let old {
                    guard region.contours.upperBound <= UInt32(b.contours.count), before.contours.upperBound <= UInt32(old.contours.count) else { throw LibraryError.unsupported("Region outline reference") }
                    changed = changed || region.contours.map { Array(b.contours[$0]) } != before.contours.map { Array(old.contours[$0]) }
                }
                // An unshared stack edited in place (`LibraryEdit.replacePadStack`) leaves the pad row equal.
                if let pad = row as? Pad, let before = previous as? Pad, let old, let i = pad.stack, let j = before.stack, Int(i) < b.padStacks.count, Int(j) < old.padStacks.count {
                    changed = changed || b.padStacks[Int(i)] != old.padStacks[Int(j)]
                }
                if !changed { continue }
                if let src = baseline?.source(of:id),let pad = row as? Pad,let before = previous as? Pad {
                    let start = Int(src.start)
                    if maskOwners.contains(start),pad.mask != before.mask { throw LibraryError.unsupported("Mask side-table override blocks this inline mask edit") }
                    if shapeOwners.contains(start) || customMaskOwners.contains(start) {
                        guard pad.stack == nil || Int(pad.stack!) < b.padStacks.count else { throw LibraryError.unsupported("Invalid pad stack reference") }
                        let stackChanged = pad.stack != before.stack || pad.stackMode != before.stackMode || pad.stack.map { b.padStacks[Int($0)] } != before.stack.flatMap { old?.padStacks[Int($0)] }
                        guard pad.top == before.top,pad.middle == before.middle,pad.bottom == before.bottom,!stackChanged,pad.x == before.x,pad.y == before.y,pad.rotation == before.rotation,pad.header.layer == before.header.layer else { throw LibraryError.unsupported("Owned custom/corner shape blocks this geometry/stack edit") }
                    }
                }
                if let src = baseline?.source(of:id),let via = row as? Via,let before = previous as? Via,maskOwners.contains(Int(src.start)),via.mask != before.mask || via.header.flags != before.header.flags {
                    throw LibraryError.unsupported("Mask side-table override blocks this inline mask edit")
                }
                if let src = baseline?.source(of:id), !(row is Pad),shapeOwners.contains(Int(src.start)) || customMaskOwners.contains(Int(src.start)) { throw LibraryError.unsupported("Owned custom shape blocks this primitive edit") }
                if let primitive = row as? any PrimitiveRow {
                    guard primitive.header.net == nil,primitive.header.component == nil,primitive.header.polygon == nil else { throw LibraryError.unsupported("Library primitives cannot have board references") }
                }
                appending = baseline?[id] == nil
                let encoded = try encode(row,previous,raw)
                if let src = baseline?.source(of:id) { records[Int(src.start)] = encoded } else { appended.append(.init(bytes:encoded,slot:id.slot,auxiliary:template?.auxiliary ?? [:])) }
            }
        }
        /// `PcbRecordCodec` (C5) refusals as this writer reports them, with the same text.
        /// `pstring`: the pad designator or 8-bit text the record stores, whose refusals keep this writer's former texts.
        func codec<T>(pstring: String? = nil,_ body: () throws -> T) throws -> T {
            do { return try body() } catch PcbWriteError.unsupported(let text) {
                guard let pstring,["pstring framing",RecordEncoder.textEncodingRefusal,RecordEncoder.textLengthRefusal].contains(text) else { throw LibraryError.unsupported(text) }
                throw LibraryError.unsupported(text == "pstring framing" || pstring.contains("\0") ? "PCB Pascal string framing/value" : "PCB string requires at most 255 Windows-1252 bytes")
            }
        }
        try rows(b.tracks,old?.tracks) { r,o,raw in try codec { try PcbRecordCodec.track(r,original:o,raw:raw) } }
        try rows(b.arcs,old?.arcs) { r,o,raw in try codec { try PcbRecordCodec.arc(r,original:o,raw:raw) } }
        try rows(b.fills,old?.fills) { r,o,raw in try codec { try PcbRecordCodec.fill(r,original:o,raw:raw) } }
        try rows(b.pads,old?.pads) { r,o,raw in try codec(pstring:r.designator) { try PcbRecordCodec.pad(r,original:o,raw:raw,stacks:b.padStacks,originalStacks:old?.padStacks ?? []) } }
        try rows(b.vias,old?.vias) { r,o,raw in try codec { try PcbRecordCodec.via(r,original:o,raw:raw) } }
        var wideAssignments: [Int32:String] = [:]
        try rows(b.texts,old?.texts) { r,o,raw in
            let raw = try raw ?? codec { try PcbRecordCodec.minimalText(r.header) }
            let length = raw.withUnsafeBytes { Int($0.le(1,UInt32.self)) }
            let stored = length >= 119 ? raw.withUnsafeBytes { $0.le(120,Int32.self) } : -1
            var index = appending ? -1 : stored, wideIndex: Int32?, string: String?
            if r.text != o?.text || index < 0 {
                if index < 0 { guard length >= 119,nextWide < Int32.max else { throw LibraryError.unsupported("Text record lacks a wide-string index") }; nextWide += 1; index = nextWide; wideIndex = index }
                if let other = wideAssignments[index],other != r.text { throw LibraryError.unsupported("Conflicting shared wide-string edit") }
                wideAssignments[index] = r.text
                wideChanges["ENCODEDTEXT\(index)"] = r.text.utf16.map(String.init).joined(separator:",")
                string = r.text
            }
            return try codec(pstring:string) { try PcbRecordCodec.text(r,original:o,raw:raw,string:string,lossy:true,wideIndex:wideIndex) }
        }
        // Editing one shared index must not silently change another text that the transaction left alone.
        if let old {
            for textID in old.texts.ids {
                guard let row = b.texts[textID],let raw = try bytes(b.texts,old.texts,textID) else { continue }
                let length = raw.withUnsafeBytes { Int($0.le(1,UInt32.self)) }
                if length >= 119 { let index = raw.withUnsafeBytes { $0.le(120,Int32.self) }; if let text = wideAssignments[index],row.text != text { throw LibraryError.unsupported("Wide-string index is shared by an unedited text") } }
            }
        }
        try rows(b.regions,old?.regions) { r,o,raw in
            guard !r.contours.isEmpty,r.contours.upperBound <= UInt32(b.contours.count),r.contours.count <= Int(UInt16.max) else { throw LibraryError.unsupported("Invalid region contours") }
            // DF-72: a stored or copied record's text outline follows the move, turn or mirror (else refused).
            return try codec {
                let raw = try raw.map { try PcbRecordCodec.textOutlineCarried($0, to: Array(b.contours[r.contours.lowerBound])) }
                return try PcbRecordCodec.region(r,original:o,raw:raw,outline:b.contours[r.contours.lowerBound],holes:r.contours.dropFirst().map { b.contours[$0] })
            }
        }
        if let old {
            guard b.bodies.isVersion(of:old.bodies) else { throw LibraryError.unsupported("Body table identity changed") }
            for bodyID in old.bodies.ids where b.bodies[bodyID] == nil { records[Int(old.bodies.source(of:bodyID)!.start)] = .some(nil) }
        }
        for bodyID in b.bodies.ids {
            let row = b.bodies[bodyID]!, previous = old?.bodies[bodyID]
            let before = originalItem(id)?.stepBodies[bodyID.slot], body = item.stepBodies[bodyID.slot]
            if row == previous && body == before { continue }
            guard let body else { throw LibraryError.unsupported("Only embedded STEP bodies can be authored") }
            let raw = try bytes(b.bodies,old?.bodies,bodyID)
            let encoded = try footprintBodyRecord(row,body:body,board:b,raw:raw)
            if let src = old?.bodies.source(of:bodyID) { records[Int(src.start)] = encoded }
            else { appended.append(.init(bytes:encoded,slot:bodyID.slot)) }
        }
        var result: [String:Data?] = [:], output = prefix, ordinalMap: [Int:Int] = [:], count = 0
        for (ordinal,range) in ranges.enumerated() {
            if let replacement = records[range.lowerBound] {
                guard let replacement else { continue }; output += replacement
            } else { output += source![range] }
            ordinalMap[ordinal] = count; count += 1
        }
        for record in appended { output += record.bytes; count += 1 }
        let structural = ordinalMap.count != ranges.count || !appended.isEmpty
        if structural { try remapFootprintAuxiliary(storage:item.storage,map:ordinalMap,recordCount:ranges.count,newRecords:appended,document:b.document,changes:&result) }
        result[path] = output; result[item.storage+"/Header"] = libraryLE(UInt32(count))
        if !wideChanges.isEmpty {
            if let stream = container.stream(item.storage+"/WideStrings") { result[stream.path] = try libraryEditedBlock(Data(container.bytes(of:stream)),wideChanges) }
            else { for (key,value) in wideChanges { wide[key] = value! }; result[item.storage+"/WideStrings"] = try libraryPropertiesBlock(wide) }
        } else if snapshot == nil { result[item.storage+"/WideStrings"] = try libraryPropertiesBlock([:]) }
        if let original = originalItem(id) {
            if original.name != item.name || original.description != item.description || original.height != item.height { result[item.storage+"/Parameters"] = try libraryPcbParameters(libraryStream(container,item.storage+"/Parameters"),name:item.name,description:item.description,oldName:original.name,oldDescription:original.description,height:item.height,oldHeight:original.height) }
        } else {
            // Text outside Windows-1252 adds `UNICODE=EXISTS` and its `UNICODE__` twins after the plain keys.
            let twins = [("PATTERN",item.name),("DESCRIPTION",item.description)].compactMap { key,value in pcbUnicodeTwin(value).map { ("UNICODE__"+key,$0) } }
            result[item.storage+"/Parameters"] = try libraryCreationProperties([("PATTERN",pcbPlainText(item.name)),("HEIGHT",footprintMils(item.height)+"mil"),("DESCRIPTION",pcbPlainText(item.description)),("ITEMGUID",""),("REVISIONGUID","")]+(twins.isEmpty ? [] : [("UNICODE","EXISTS")]+twins))
        }
        return result
    }
    /// The footprint's side streams renumbered after a structural edit (`PcbSideStreams`, shared with the PcbDoc writer): ordinals
    /// are global record positions, `PrimitiveGuids` kinds are the record type (89 and 90 for regions and bodies), 85 is kept.
    private func remapFootprintAuxiliary(storage: String,map: [Int:Int],recordCount: Int,newRecords: [AppendedLibraryPrimitive],document: DocumentID,changes: inout [String:Data?]) throws {
        func codec<T>(_ body: () throws -> T) throws -> T {
            do { return try body() } catch PcbWriteError.unsupported(let text) { throw LibraryError.unsupported(text) }
        }
        let copiedPaths = Set(newRecords.flatMap { $0.auxiliary.keys })
        for relative in copiedPaths where container.stream(storage+"/"+relative) == nil {
            var out = Data(), count = 0
            for (offset,record) in newRecords.enumerated() {
                guard let data = record.auxiliary[relative] else { continue }
                var cursor = LibraryCursor(data)
                while cursor.offset < data.count {
                    let block = try cursor.propblock()
                    out += try libraryEditedBlock(Data(data[block.range]),["PRIMITIVEINDEX":String(map.count+offset)]); count += 1
                }
            }
            if relative.lowercased().hasSuffix("/data") {
                changes[storage+"/"+relative] = out
                changes[storage+"/"+String(relative.dropLast(4))+"Header"] = libraryLE(UInt32(count))
            } else { changes[storage+"/"+relative] = libraryLE(UInt32(count))+out }
        }
        let known = ["uniqueidprimitiveinformation","extendedprimitiveinformation"], inline = ["custommaskshapes","cornerradiuschamfer","customshapes","sharedunion"]
        for stream in container.streams where stream.path.lowercased().hasPrefix(storage.lowercased()+"/") {
            let relative = String(stream.path.dropFirst(storage.count+1)), leaf = relative.lowercased()
            if ["data","header","parameters","widestrings"].contains(leaf) || leaf.hasSuffix("/header") { continue }
            let family = leaf.hasSuffix("/data") ? String(leaf.dropLast(5)) : leaf
            let data = try libraryStream(container,stream.path)
            if family == "primitiveguids" {
                guard leaf.hasSuffix("/data") else { throw LibraryError.unsupported("Inline PrimitiveGuids framing is not supported") }
                let start = map.count
                let identities = Set(stride(from:0,to:data.count,by:24).map { Data(data[($0+8)..<($0+24)]) })
                let added = newRecords.enumerated().map { offset,record in
                    let kind: UInt32 = record.bytes[0] == 11 ? 89 : record.bytes[0] == 12 ? 90 : UInt32(record.bytes[0])
                    return (kind:kind,ordinal:start+offset,identity:generatedIdentities.guid(document:document,kind:record.bytes[0],slot:record.slot,existing:identities))
                }
                let out = try codec { try PcbSideStreams.guids(data,renumber:{ kind,old in
                    if kind == 85 { return old }
                    guard old < recordCount else { throw PcbWriteError.unsupported("Primitive GUID ordinal") }
                    return map[old]
                },added:added) }
                changes[stream.path] = out; changes[storage+"/PrimitiveGuids/Header"] = libraryLE(UInt32(out.count/24))
            } else if known.contains(family) || inline.contains(family) {
                let table = try LibraryPcbAuxiliary(container,path:stream.path)
                var added: [Data] = []
                for (offset,record) in newRecords.enumerated() {
                    guard let data = record.auxiliary[relative] else { continue }
                    var cursor = LibraryCursor(data)
                    while cursor.offset < data.count {
                        let block = try cursor.propblock()
                        added.append(try libraryEditedBlock(Data(data[block.range]),["PRIMITIVEINDEX":String(map.count+offset)]))
                    }
                }
                if family == "uniqueidprimitiveinformation" {
                    let existing = Set(table.properties.compactMap { $0["UNIQUEID"]?.uppercased() })
                    for (offset,record) in newRecords.enumerated() where record.bytes[0] == 2 {
                        let ordinal = map.count+offset
                        let uid = generatedIdentities.uid(document:document,kind:record.bytes[0],slot:record.slot,existing:existing)
                        added.append(try libraryPropertiesBlock(["PRIMITIVEINDEX":String(ordinal),"PRIMITIVEOBJECTID":"Pad","UNIQUEID":uid]))
                    }
                }
                let (out,count) = try codec { try PcbSideStreams.table(table.data,records:table.records,properties:table.properties,path:stream.path,renumber:{ _,index in
                    guard index >= 0,index < recordCount else { throw PcbWriteError.unsupported("Auxiliary primitive ordinal: \(stream.path)") }
                    return map[index]
                },added:added) }
                changes[stream.path] = (table.headerPath == nil ? libraryLE(UInt32(count)) : Data())+out
                if let header = table.headerPath { changes[header] = libraryLE(UInt32(count)) }
            } else { throw LibraryError.unsupported("Unknown ordinal dependency blocks structural editing: \(stream.path)") }
        }
    }
}
private struct AppendedLibraryPrimitive {
    let bytes: Data
    let slot: UInt32
    var auxiliary: [String:Data] = [:]
}

func libraryPcbParameters(_ data: Data,name: String,description: String,oldName: String,oldDescription: String,height: Int64,oldHeight: Int64) throws -> Data {
    var edits: [String:String?] = [:]
    if height != oldHeight { edits["HEIGHT"] = footprintMils(height)+"mil" }
    // An edited value drops its old twin; text outside Windows-1252 writes its plain form and a new twin.
    for (key,value,old) in [("PATTERN",name,oldName),("DESCRIPTION",description,oldDescription)] where value != old {
        edits[key] = pcbPlainText(value); edits["UNICODE__"+key] = .some(pcbUnicodeTwin(value))
    }
    var cursor = LibraryCursor(data); let payload = try cursor.propblock().payload
    let unicodeKeys = payload.split(separator:124).compactMap { token -> String? in
        guard let eq = token.firstIndex(of:61) else { return nil }
        let key = String(decoding:token[..<eq],as:UTF8.self).uppercased()
        return key.hasPrefix("UNICODE__") ? key : nil
    }
    if edits.contains(where: { $0.key.hasPrefix("UNICODE__") && $0.value != nil }) {
        if !(try libraryProperties(data)["UNICODE"] ?? "").uppercased().contains("EXISTS") { edits["UNICODE"] = "EXISTS" }
    } else if unicodeKeys.allSatisfy({ edits.keys.contains($0) }) { edits["UNICODE"] = .some(nil) }
    return try libraryEditedBlock(data,edits)
}
