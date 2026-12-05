import Foundation
import AltiumContainer
import SwiftiumModel

extension EditableLibraryArchive {
    /// Source identities determine the ordinal mapping independently of the stream writer.
    func verifyPcbAuxiliary(id: EditableLibraryItemID,item: EditableLibraryItem,file: CompoundFile) throws {
        let current = item.board!,baseline = parsed.footprint(id)?.board
        let before = try parsed.footprint(id).map { _ in try pcbLayout(container,storage:item.storage) } ?? []
        let after = try pcbLayout(file,storage:item.storage)
        var removed: Set<Int> = [],fresh: [(kind: UInt8,slot: UInt32)] = []
        func rows<S:RowStorage>(_ next: Table<S>,_ old: Table<S>?,kind: UInt8) {
            if let old { for id in old.ids where next[id] == nil { removed.insert(Int(old.source(of:id)!.start)) } }
            for id in next.ids where old?[id] == nil { fresh.append((kind,id.slot)) }
        }
        rows(current.tracks,baseline?.tracks,kind:4); rows(current.arcs,baseline?.arcs,kind:1)
        rows(current.fills,baseline?.fills,kind:6); rows(current.pads,baseline?.pads,kind:2); rows(current.vias,baseline?.vias,kind:3)
        rows(current.texts,baseline?.texts,kind:5); rows(current.regions,baseline?.regions,kind:11); rows(current.bodies,baseline?.bodies,kind:12)
        var map: [Int:Int] = [:],next = 0
        for (index,record) in before.enumerated() where !removed.contains(record.start) {
            guard after.indices.contains(next),after[next].kind == record.kind else { throw LibraryError.malformed("Saved primitive ordinal/kind mapping differs") }
            map[index] = next; next += 1
        }
        guard after.count == next+fresh.count else { throw LibraryError.malformed("Saved structural primitive count differs") }
        for (offset,record) in fresh.enumerated() { guard after[next+offset].kind == record.kind else { throw LibraryError.malformed("Saved generated primitive order/kind differs") } }
        let oldPaths = pcbAuxiliaryPaths(container,storage:item.storage),newPaths = pcbAuxiliaryPaths(file,storage:item.storage)
        func object(_ kind: UInt8, _ slot: UInt32) -> LibraryObjectID? {
            switch kind {
            case 1: return .arc(ArcID(current.document, slot)!)
            case 2: return .pad(PadID(current.document, slot)!)
            case 3: return .via(ViaID(current.document, slot)!)
            case 4: return .track(TrackID(current.document, slot)!)
            case 5: return .text(TextID(current.document, slot)!)
            case 6: return .fill(FillID(current.document, slot)!)
            case 11: return .region(RegionID(current.document, slot)!)
            default: return nil
            }
        }
        var copied: [String:[(Int,Data)]] = [:]
        for (offset, primitive) in fresh.enumerated() {
            guard let object = object(primitive.kind, primitive.slot), let template = item.copiedPrimitives[object] else { continue }
            for (relative, bytes) in template.auxiliary {
                var cursor = LibraryCursor(bytes)
                while cursor.offset < bytes.count {
                    let block = try cursor.propblock()
                    guard block.flag == 0 else { throw LibraryError.malformed("Copied auxiliary block framing differs") }
                    copied[item.storage + "/" + relative, default: []].append((next + offset, Data(bytes[block.range])))
                }
            }
        }
        guard Set(oldPaths).union(copied.keys) == Set(newPaths) else { throw LibraryError.malformed("Saved auxiliary table set differs") }
        let structural = !removed.isEmpty || !fresh.isEmpty
        for path in Set(oldPaths).union(copied.keys).sorted() {
            let originalData = try container.stream(path).map { _ in try libraryStream(container,path) },savedData = try libraryStream(file,path)
            if !structural {
                guard originalData == savedData else { throw LibraryError.malformed("Untouched auxiliary stream differs: \(path)") }
                if path.lowercased().hasSuffix("/data") {
                    let header = String(path.dropLast(4))+"Header"
                    guard try libraryStream(container,header) == libraryStream(file,header) else { throw LibraryError.malformed("Untouched auxiliary Header differs") }
                }
                continue
            }
            if path.lowercased().hasSuffix("/primitiveguids/data") {
                try verifyGUIDs(path:path,before:before,after:after,map:map,fresh:fresh,document:current.document,file:file)
                continue
            }
            let original = try container.stream(path).map { _ in try LibraryPcbAuxiliary(container,path:path) },saved = try LibraryPcbAuxiliary(file,path:path)
            var retained: [(Int,Range<Int>,[String:String])] = []
            for (range,properties) in zip(original?.records ?? [],original?.properties ?? []) {
                guard let index = Int(properties["PRIMITIVEINDEX"] ?? ""),before.indices.contains(index) else { throw LibraryError.malformed("Original auxiliary ordinal is unresolved") }
                try verifyObjectKind(properties,kind:before[index].kind)
                if let target = map[index] { retained.append((target,range,properties)) }
            }
            let isUID = path.lowercased().contains("/uniqueidprimitiveinformation")
            let newPads = fresh.enumerated().filter { $0.element.kind == 2 }
            guard saved.records.count == retained.count+(copied[path]?.count ?? 0)+(isUID ? newPads.count : 0) else { throw LibraryError.malformed("Saved auxiliary retained/generated count differs") }
            for (offset,entry) in retained.enumerated() {
                let properties = saved.properties[offset]
                guard Int(properties["PRIMITIVEINDEX"] ?? "") == entry.0,after.indices.contains(entry.0) else { throw LibraryError.malformed("Saved auxiliary ordinal differs") }
                try verifyObjectKind(properties,kind:after[entry.0].kind)
                let old = Data(original!.data[entry.1]),new = Data(saved.data[saved.records[offset]])
                guard preservedPropertyRecord(old,new,excluding:["PRIMITIVEINDEX"]) else { throw LibraryError.malformed("Saved auxiliary opaque fields differ: \(path)") }
                if entry.2["PRIMITIVEINDEX"] == String(entry.0),old != new { throw LibraryError.malformed("Unchanged auxiliary entry bytes differ") }
            }
            for (offset, entry) in (copied[path] ?? []).enumerated() {
                let savedOffset = retained.count + offset, properties = saved.properties[savedOffset]
                guard Int(properties["PRIMITIVEINDEX"] ?? "") == entry.0, after.indices.contains(entry.0),
                      preservedPropertyRecord(entry.1, Data(saved.data[saved.records[savedOffset]]), excluding: ["PRIMITIVEINDEX"]) else {
                    throw LibraryError.malformed("Copied auxiliary fields or ordinal differ: \(path)")
                }
                try verifyObjectKind(properties, kind: after[entry.0].kind)
            }
            if isUID {
                for (entryOffset,pad) in newPads.enumerated() {
                    let properties = saved.properties[retained.count+(copied[path]?.count ?? 0)+entryOffset],ordinal = next+pad.offset
                    let uid = generatedIdentities.reservedUID(document:current.document,kind:2,slot:pad.element.slot)
                    guard let uid,properties == ["PRIMITIVEINDEX":String(ordinal),"PRIMITIVEOBJECTID":"Pad","UNIQUEID":uid],after[ordinal].kind == 2 else { throw LibraryError.malformed("Generated pad UID differs from its reserved identity") }
                }
            }
        }
    }
    private func verifyGUIDs(path: String,before: [LibraryPrimitiveLayout],after: [LibraryPrimitiveLayout],map: [Int:Int],fresh: [(kind: UInt8,slot: UInt32)],document: DocumentID,file: CompoundFile) throws {
        let old = try libraryStream(container,path),new = try libraryStream(file,path)
        guard old.count%24 == 0,new.count%24 == 0 else { throw LibraryError.malformed("GUID table framing differs") }
        let header = String(path.dropLast(4))+"Header"
        guard try auxiliaryCount(container,header) == old.count/24,try auxiliaryCount(file,header) == new.count/24 else { throw LibraryError.malformed("GUID table Header count differs") }
        var retained: [Data] = [],roots = 0
        for at in stride(from:0,to:old.count,by:24) {
            var record = Data(old[at..<at+24])
            let kind = readU32(record,0),index = Int(readU32(record,4))
            if kind == 85 {
                guard index == 0 else { throw LibraryError.malformed("Footprint GUID ordinal differs") }; roots += 1; retained.append(record); continue
            }
            guard before.indices.contains(index),guidKind(before[index].kind) == kind else { throw LibraryError.malformed("Original GUID ordinal/kind is unresolved") }
            if let target = map[index] { record.replaceSubrange(4..<8,with:libraryLE(UInt32(target))); retained.append(record) }
        }
        guard roots == 1,new.count/24 == retained.count+fresh.count else { throw LibraryError.malformed("Saved GUID root/retained/generated count differs") }
        for (index,record) in retained.enumerated() { guard Data(new[index*24..<index*24+24]) == record else { throw LibraryError.malformed("Retained GUID opaque bytes or ordinal differ") } }
        for (offset,primitive) in fresh.enumerated() {
            let record = Data(new[(retained.count+offset)*24..<(retained.count+offset+1)*24]),ordinal = map.count+offset
            let identity = generatedIdentities.reservedGUID(document:document,kind:primitive.kind,slot:primitive.slot)
            guard let identity,readU32(record,0) == guidKind(after[ordinal].kind),Int(readU32(record,4)) == ordinal,Data(record[8..<24]) == identity else { throw LibraryError.malformed("Generated GUID kind/ordinal/reserved identity differs") }
        }
        for at in stride(from:0,to:new.count,by:24) {
            let kind = readU32(new,at),ordinal = Int(readU32(new,at+4))
            guard kind == 85 ? ordinal == 0 : (after.indices.contains(ordinal) && guidKind(after[ordinal].kind) == kind) else { throw LibraryError.malformed("Saved GUID references the wrong primitive kind") }
        }
    }
    func verifySchematicAuxiliary(id: EditableLibraryItemID,item: EditableLibraryItem,file: CompoundFile) throws {
        let current = item.schematic!,snapshot = parsed.symbol(id),old = snapshot?.schematic
        func binary(_ sheet: Schematic,_ sources: [SchematicSourceStream]?,new: Bool) -> [SchematicNodeID] {
            sheet.drawingOrder.filter { nodeID in
                if let source = old?.nodes.source(of:nodeID),let snapshot { return snapshot.streams[Int(source.stream)].data[source.range.lowerBound+3] == 1 }
                if new { return sheet.nodes[nodeID]?.record == .pin }
                guard let source = sheet.nodes.source(of:nodeID),let sources else { return false }
                return sources[Int(source.stream)].data[source.range.lowerBound+3] == 1
            }
        }
        let oldPins = old.map { binary($0,snapshot?.streams,new:false) } ?? [],newPins = binary(current,nil,new:true)
        let positions = Dictionary(uniqueKeysWithValues:newPins.enumerated().map { ($0.element,$0.offset) })
        let binarySet = Set(newPins)
        let expectedPositions = current.drawingOrder.enumerated().compactMap { binarySet.contains($0.element) ? $0.offset : nil }
        var cursor = LibraryCursor(try libraryStream(file,item.storage+"/Data")),actualPositions: [Int] = [],ordinal = 0
        while cursor.offset < cursor.data.count { let block = try cursor.propblock(); if block.flag == 1 { actualPositions.append(ordinal) }; ordinal += 1 }
        guard actualPositions == expectedPositions else { throw LibraryError.malformed("Saved binary/text pin flags differ from the indexed identities") }
        let prefix = item.storage.lowercased()+"/pin"
        let paths = container.streams.filter { $0.path.lowercased().hasPrefix(prefix) }.map(\.path)
        let staged = file.streams.filter { $0.path.lowercased().hasPrefix(prefix) }.map(\.path)
        // The pin properties each written side stream carries.
        func fields(_ family: String) -> Set<String>? {
            switch family {
            case "pinfrac": ["LOCATION.X","LOCATION.X_FRAC","LOCATION.Y","LOCATION.Y_FRAC","PINLENGTH","PINLENGTH_FRAC"]
            case "pinwidetext": ["NAME","DESIGNATOR"]
            default: SchematicLibrary.pinSideFields[family].map(Set.init)
            }
        }
        for path in Set(staged).subtracting(paths) {
            guard fields(path.split(separator:"/").last!.lowercased()) != nil else { throw LibraryError.malformed("Unexpected generated pin side stream") }
        }
        guard Set(paths).isSubset(of:Set(staged)) else { throw LibraryError.malformed("Saved pin side stream is missing") }
        for path in staged {
            let source = container.stream(path).map { Data(container.bytes(of:$0)) },savedData = try libraryStream(file,path)
            if oldPins == newPins,source == savedData { continue }
            let saved = try libraryPinSideEntries(savedData),original = try source.map(libraryPinSideEntries)
            let weight = try libraryProperties(saved.0)["WEIGHT"].flatMap(Int.init)
            guard weight == saved.1.count else { throw LibraryError.malformed("Saved pin side Header count differs") }
            if let original { guard preservedPropertyRecord(original.0,saved.0,excluding:["WEIGHT"]) else { throw LibraryError.malformed("Saved pin side Header opaque fields differ") } }
            var actual: [Int:LibraryPinSideEntry] = [:]
            for entry in saved.1 {
                guard newPins.indices.contains(entry.index),actual.updateValue(entry,forKey:entry.index) == nil else { throw LibraryError.malformed("Saved pin side index is duplicated or unresolved") }
            }
            let family = path.split(separator:"/").last!.lowercased(),written = fields(family),mutable = written != nil
            // Only written (edited or generated) entries are decoded; a retained untouched entry is compared as bytes, so an
            // opaque entry on another pin (an unknown flag, say) does not block the edit.
            func decodes(_ entry: LibraryPinSideEntry) throws {
                if family == "pinfrac" { guard try LibraryCompression.inflate(entry.compressed,maximumBytes:1024).count == 12 else { throw LibraryError.malformed("Saved PinFrac payload length differs") } }
                else if family == "pintextdata" { _ = try SchematicLibrary.pinText(LibraryCompression.inflate(entry.compressed,maximumBytes:1024)) }
                else { _ = try widePinText(entry.compressed) }
            }
            var retained: Set<Int> = []
            for entry in original?.1 ?? [] {
                guard oldPins.indices.contains(entry.index) else { throw LibraryError.malformed("Original pin side index is unresolved") }
                let pinID = oldPins[entry.index]
                guard let target = positions[pinID] else { continue }
                guard let savedEntry = actual[target] else { throw LibraryError.malformed("Retained pin side entry is missing") }
                retained.insert(target)
                var changed: Set<String> = []
                if mutable,let a = old?.nodes[pinID],let b = current.nodes[pinID] { changed = Set(libraryDiff(try symbolProperties(a),try symbolProperties(b)).keys) }
                let edited = !changed.isDisjoint(with:written ?? [])
                if !mutable || !edited {
                    guard entry.compressed == savedEntry.compressed,entry.index != target || entry.raw == savedEntry.raw else { throw LibraryError.malformed("Retained compressed pin payload or untouched entry bytes differ: \(path)") }
                } else if family == "pinfrac" {
                    guard try LibraryCompression.inflate(entry.compressed,maximumBytes:1024).count == 12,try LibraryCompression.inflate(savedEntry.compressed,maximumBytes:1024).count == 12 else { throw LibraryError.malformed("Edited PinFrac payload is not the supported exact layout") }
                } else if family == "pintextdata" { try decodes(savedEntry) }
                else {
                    // The re-encoded custom text is checked by its decoded values (the saved record's properties).
                    let a = try widePinText(entry.compressed),b = try widePinText(savedEntry.compressed)
                    let keys = Set(changed.intersection(written!).map { $0 == "DESIGNATOR" ? "DESIG" : $0 })
                    guard propertyTextTokens(a,excluding:keys) == propertyTextTokens(b,excluding:keys) else { throw LibraryError.malformed("Pin side-text opaque fields differ: \(path)") }
                }
            }
            if !mutable { guard Set(actual.keys) == retained else { throw LibraryError.malformed("Opaque pin side entry count differs") } }
            else {
                for index in Set(actual.keys).subtracting(retained) {
                    let pinID = newPins[index],node = current.nodes[pinID]!
                    guard node.record == .pin else { throw LibraryError.malformed("Generated pin side entry belongs to an opaque record") }
                    try decodes(actual[index]!)
                    if let before = old?.nodes[pinID] {
                        let changed = Set(libraryDiff(try symbolProperties(before),try symbolProperties(node)).keys)
                        guard !changed.isDisjoint(with:written!) else { throw LibraryError.malformed("Unexpected pin side entry on an unchanged pin") }
                    }
                    if family == "pinwidetext" {
                        let text = try widePinText(actual[index]!.compressed)
                        guard case let .pin(_,_,name,number) = node.content else { throw LibraryError.malformed("Generated wide text is not a pin") }
                        var fields: [String:String] = [:]
                        for token in text.split(separator:"|") {
                            let pair = token.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
                            guard pair.count == 2 else { throw LibraryError.malformed("Generated wide-text property framing differs") }
                            fields[pair[0].uppercased()] = String(pair[1])
                        }
                        guard !fields.isEmpty,fields.allSatisfy({ $0.key == "NAME" ? $0.value == name : ($0.key == "DESIG" && $0.value == number) }) else { throw LibraryError.malformed("Generated pin wide-text fields differ") }
                    }
                }
            }
        }
    }
}
private struct LibraryPrimitiveLayout { let start: Int; let kind: UInt8 }
private func pcbLayout(_ file: CompoundFile,storage: String) throws -> [LibraryPrimitiveLayout] {
    let data = try libraryStream(file,storage+"/Data")
    var cursor = LibraryCursor(data); _ = try cursor.nameBlock(); let prefix = cursor.offset
    let walked = Data(data.dropFirst(prefix)).withUnsafeBytes { CutStream.walk($0,framing:.binary,expected:nil) }
    guard walked.misfit == nil,try auxiliaryCount(file,storage+"/Header") == walked.records.count else { throw LibraryError.malformed("Saved footprint record framing/count differs") }
    return walked.records.map { .init(start:$0.lowerBound+prefix,kind:data[$0.lowerBound+prefix]) }
}
/// Footprint side tables the writer remaps (lower-cased family names).
let pcbAuxiliaryFamilies: Set<String> = ["primitiveguids","uniqueidprimitiveinformation","extendedprimitiveinformation","custommaskshapes","customshapes","cornerradiuschamfer","sharedunion"]
private func pcbAuxiliaryPaths(_ file: CompoundFile,storage: String) -> [String] {
    let prefix = storage.lowercased()+"/",families = pcbAuxiliaryFamilies
    return file.streams.compactMap { stream in
        guard stream.path.lowercased().hasPrefix(prefix) else { return nil }
        let relative = String(stream.path.lowercased().dropFirst(prefix.count)),family = relative.hasSuffix("/data") ? String(relative.dropLast(5)) : relative
        return families.contains(family) ? stream.path : nil
    }
}
private func auxiliaryCount(_ file: CompoundFile,_ path: String) throws -> Int {
    let bytes = try libraryStream(file,path)
    guard bytes.count == 4 else { throw LibraryError.malformed("Auxiliary Header size differs") }
    return Int(readU32(bytes,0))
}
private func readU32(_ data: Data,_ at: Int) -> UInt32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:at,as:UInt32.self).littleEndian } }
private func guidKind(_ kind: UInt8) -> UInt32 { kind == 11 ? 89 : (kind == 12 ? 90 : UInt32(kind)) }
private func verifyObjectKind(_ properties: [String:String],kind: UInt8) throws {
    let names: [String:UInt8] = ["ARC":1,"PAD":2,"VIA":3,"TRACK":4,"TEXT":5,"FILL":6,"REGION":11,"COMPONENTBODY":12]
    if let name = properties["PRIMITIVEOBJECTID"]?.uppercased(),let expected = names[name],expected != kind { throw LibraryError.malformed("Auxiliary primitive object kind differs") }
}
/// Compare opaque property bytes independently; only the named reference tokens may change.
func preservedPropertyRecord(_ a: Data,_ b: Data,excluding keys: Set<String>) -> Bool {
    func payload(_ record: Data) -> (Data,Int)? {
        var cursor = LibraryCursor(record)
        guard let block = try? cursor.propblock(),block.flag == 0,cursor.offset == record.count else { return nil }
        var bytes = block.payload,zeros = 0
        while bytes.last == 0 { bytes.removeLast(); zeros += 1 }
        return (bytes,zeros)
    }
    guard let a = payload(a),let b = payload(b),a.1 == b.1 else { return false }
    func tokens(_ bytes: Data) -> [Data] {
        // Empty tokens carry nothing (an edit appends its tokens after a stored trailing `|`).
        bytes.split(separator:124).compactMap { token in
            if let eq = token.firstIndex(of:61) {
                var key = String(decoding:token[..<eq],as:UTF8.self).uppercased()
                if key.hasPrefix("%UTF8%") { key = String(key.dropFirst(6)) }
                if key.hasPrefix("UNICODE__") { key = String(key.dropFirst(9)) }
                if keys.contains(key) { return nil }
            }
            return Data(token)
        }
    }
    return tokens(a.0) == tokens(b.0)
}
private func widePinText(_ compressed: Data) throws -> String {
    var cursor = LibraryCursor(try LibraryCompression.inflate(compressed,maximumBytes:1024*1024))
    let bytes = try cursor.take(Int(cursor.u32())); try cursor.end()
    guard let text = String(data:bytes,encoding:.utf16LittleEndian) else { throw LibraryError.malformed("Pin wide-text UTF16 differs") }
    return text
}
private func propertyTextTokens(_ text: String,excluding keys: Set<String>) -> [Data] {
    text.split(separator:"|",omittingEmptySubsequences:false).compactMap { token in
        if let key = token.split(separator:"=",maxSplits:1).first,keys.contains(key.uppercased()) { return nil }
        return String(token).data(using:.utf16LittleEndian)
    }
}
