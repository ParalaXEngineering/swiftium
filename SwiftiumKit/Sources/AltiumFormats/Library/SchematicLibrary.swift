import Foundation
import AltiumContainer
import SwiftiumModel

public struct SchematicLibrarySymbol: Sendable {
    public let name: String
    public let schematic: Schematic
    public let fonts: [SchematicFont]
    public let streams: [SchematicSourceStream]
    public let problems: [SchematicProblem]
}
public struct SchematicLibrary: Sendable {
    public let container: CompoundFile
    public let items: [LibraryItem]
    public let properties: [String:String]
    let sourceURL: URL?
    public init(contentsOf url:URL) throws { try self.init(data:Data(contentsOf:url,options:.alwaysMapped), sourceURL: url) }
    public init(data:Data, sourceURL: URL? = nil) throws { try self.init(container:CompoundFile(data:data), sourceURL:sourceURL) }
    public init(container file: CompoundFile, sourceURL: URL? = nil) throws {
        self.sourceURL = sourceURL
        let header = try libraryProperties(libraryStream(file,"FileHeader"))
        guard header["HEADER"]?.lowercased().contains("schematic library editor binary file version 5.0") == true else { throw LibraryError.malformed("Invalid schematic library header") }
        let count = Int(header["COMPCOUNT"] ?? "0") ?? -1
        guard (0...100000).contains(count) else { throw LibraryError.malformed("Invalid library component count") }
        var mapping:[String:String] = [:]
        if file.stream("SectionKeys") != nil {
            let keys = try libraryProperties(libraryStream(file,"SectionKeys")), count = Int(keys["KEYCOUNT"] ?? "") ?? -1
            guard (0...100000).contains(count) else { throw LibraryError.malformed("Invalid schematic SectionKeys count") }
            for i in 0..<count { guard let name = keys["LIBREF\(i)"], let key = keys["SECTIONKEY\(i)"] else { throw LibraryError.malformed("Incomplete SectionKeys") }; mapping[name.lowercased()] = key }
        }
        let storages = file.streams.filter{$0.path.split(separator:"/").count == 2 && $0.path.lowercased().hasSuffix("/data")}.map{String($0.path.dropLast(5))}
        let index = libraryStorageIndex(storages)
        var used:Set<String> = [], result:[LibraryItem] = []
        for i in 0..<count {
            guard let name = header["LIBREF\(i)"] else { throw LibraryError.malformed("Missing library reference \(i)") }
            let storageKey = libraryStorageName(mapping[name.lowercased()] ?? name), matches = libraryStorageMatches(index,storageKey)
            if matches.count == 1 { used.insert(matches[0].lowercased()) }
            result.append(.init(name:name,description:header["COMPDESCR\(i)"] ?? "",storage:matches.count == 1 ? matches[0] : nil,issue:matches.count == 1 ? nil : "Listed symbol storage missing or ambiguous"))
        }
        for storage in storages where !used.contains(storage.lowercased()) {
            var cursor = LibraryCursor(try libraryStream(file,storage+"/Data")); let first = try cursor.propblock()
            let props = SchematicDocument.properties(first.payload)
            result.append(.init(name:props["LIBREFERENCE"] ?? storage,description:props["COMPONENTDESCRIPTION"] ?? "",storage:storage,issue:"Storage is absent from library directory"))
        }
        container = file; properties = header; items = result
    }
    public func preservingData() -> Data { container.data }
    /// The library's snap grid (`SnapGridSize` + `_Frac` in 10 mil units) in 1/10000 mil.
    public var snapGrid: Double? { properties["SNAPGRIDSIZE"].flatMap { Double($0) }.map { $0*100_000+(properties["SNAPGRIDSIZE_FRAC"].flatMap { Double($0) } ?? 0) } }
    public func symbol(named name:String,part:Int = 1,displayMode:Int = 0,document:DocumentID = DocumentID(), preservingRoot:Bool = false) throws -> SchematicLibrarySymbol {
        let matches = items.filter{$0.name.caseInsensitiveCompare(name) == .orderedSame}
        guard matches.count == 1 else { if matches.isEmpty { throw LibraryError.missingItem(name) }; throw LibraryError.ambiguousItem(name) }
        guard let storage = matches[0].storage else { throw LibraryError.missingItem(name) }
        let bytes = try libraryStream(container,storage+"/Data")
        let streamIndex = 0
        var streams = [SchematicSourceStream(path:storage+"/Data",data:bytes,records:[])]
        var cursor = LibraryCursor(bytes), ranges:[Range<Int>] = [], props:[[String:String]] = [], pinIndices:[Int] = []
        var issues:[SchematicProblem] = []
        while cursor.offset < bytes.count {
            let block = try cursor.propblock(); ranges.append(block.range)
            switch block.flag {
            case 0: props.append(SchematicDocument.properties(block.payload))
            case 1:
                pinIndices.append(props.count)
                do { props.append(try Self.pin(block.payload)) }
                catch { props.append([:]); issues.append(.init(stream:storage+"/Data",offset:block.range.lowerBound,message:"Unsupported binary pin: \(error); bytes retained")) }
            default: props.append([:]); issues.append(.init(stream:storage+"/Data",offset:block.range.lowerBound,message:"Unsupported record flag \(block.flag); bytes retained"))
            }
        }
        guard props.first?["RECORD"] == "1" else { throw LibraryError.malformed("Symbol lacks component root") }
        guard let declaredParts = Int(props[0]["PARTCOUNT"] ?? "2"), declaredParts >= 1,
              let modes = Int(props[0]["DISPLAYMODECOUNT"] ?? "1"), modes >= 1 else {
            throw LibraryError.malformed("Invalid symbol part/display mode count")
        }
        let parts = max(1,declaredParts-1)
        guard part >= 1,part <= parts,displayMode >= 0,displayMode < modes else { throw LibraryError.unsupported("Symbol part/display mode outside declared range") }
        if !preservingRoot { props[0]["CURRENTPARTID"] = String(part); props[0]["DISPLAYMODE"] = String(displayMode) }
        for stream in container.streams where stream.path.lowercased().hasPrefix(storage.lowercased()+"/pin") {
            let leaf = stream.path.split(separator:"/").last!.lowercased()
            if leaf == "pinfrac" || leaf == "pinwidetext" || leaf == "pinfunctiondata" || Self.pinSideFields[leaf] != nil {
                do {
                    // Each entry on its own: an opaque one (unknown flags, say) is retained and the others still apply.
                    for (index,data) in try Self.pinSideStream(libraryStream(container,stream.path)) { do {
                        guard pinIndices.indices.contains(index) else { throw LibraryError.malformed("Pin side-stream index outside binary pin list") }
                        let record = pinIndices[index]
                        if leaf == "pinfrac" {
                            guard data.count == 12 else { throw LibraryError.malformed("PinFrac length") }
                            for (offset,key) in [(0,"LOCATION.X_FRAC"),(4,"LOCATION.Y_FRAC"),(8,"PINLENGTH_FRAC")] {
                                props[record][key] = String(data.withUnsafeBytes{$0.loadUnaligned(fromByteOffset:offset,as:Int32.self).littleEndian})
                            }
                        } else if leaf == "pintextdata" {
                            props[record].merge(try Self.pinText(data)) { $1 }
                        } else {
                            var unicode = LibraryCursor(data); let text = try unicode.take(Int(unicode.u32())); try unicode.end()
                            guard text.count%2 == 0,let string = String(data:text,encoding:.utf16LittleEndian) else { throw LibraryError.malformed("Invalid pin Unicode properties") }
                            var values: [String:String] = [:]
                            for pair: Substring in string.split(separator: Character("|")) {
                                guard let eq = pair.firstIndex(of: Character("=")) else { continue }
                                // The first duplicate wins, as in `SchematicDocument.properties` (B1747).
                                let key = String(pair[..<eq]).uppercased()
                                if values[key] == nil { values[key] = String(pair[pair.index(after: eq)...]) }
                            }
                            if leaf == "pinwidetext" { for (key,value) in values { props[record][key == "DESIG" ? "DESIGNATOR" : key] = value } }
                            // ponytail: PinFunctionData is read-only: its PINDEFINEDFUNCTION* keys show in the pin
                            // properties; the stream is never re-encoded, so it is kept byte-identical (not in pinSideFields).
                            else if leaf == "pinfunctiondata" { for (key,value) in values where key.hasPrefix("PINDEFINEDFUNCTION") { props[record][key] = value } }
                            else { for key in Self.pinSideFields[leaf]! where values[key] != nil { props[record][key] = values[key] } }
                        }
                    } catch { issues.append(.init(stream:stream.path,offset:0,message:"Pin side entry \(index) not applied: \(error); original bytes retained")) } }
                } catch { issues.append(.init(stream:stream.path,offset:0,message:"Pin side stream not applied: \(error); original bytes retained")) }
            } else { issues.append(.init(stream:stream.path,offset:0,message:"\(leaf) visual/electrical side data unsupported; bytes retained")) }
        }
        var schematic = Schematic(document:document), ids:[SchematicNodeID] = []
        for i in props.indices {
            let kind = Int(props[i]["RECORD"] ?? "") ?? -1
            let node:SchematicNode
            do { node = try SchematicDocument.decode(kind:kind,p:props[i]) }
            catch { node = .init(recordKind:kind,properties:props[i]); issues.append(.init(stream:storage+"/Data",offset:ranges[i].lowerBound,message:"Record \(kind) decode failed: \(error); retained")) }
            ids.append(schematic.nodes.append(node,source:.init(stream:UInt32(streamIndex),range:ranges[i])))
        }
        schematic.drawingOrder = ids
        for i in ids.indices.dropFirst() {
            let owner = Int(props[i]["OWNERINDEX"] ?? "0") ?? -2
            if owner == -1 { continue }
            guard ids.indices.contains(owner),owner != i else { issues.append(.init(stream:storage+"/Data",offset:ranges[i].lowerBound,message:"Invalid owner \(owner)")); continue }
            var node = schematic.nodes[ids[i]]!; node.parent = ids[owner]; try schematic.nodes.update(ids[i],to:node)
        }
        for _ in try SchematicDocument.removeOwnerCycles(from: &schematic) {
            issues.append(.init(stream:storage+"/Data",offset:0,message:"Owner cycle removed; bytes retained"))
        }
        // Placement carries model links with their stored key order and encoding, including unknown model parameters.
        for i in ids.indices {
            var ancestor: SchematicNodeID? = ids[i]
            while let id = ancestor {
                if schematic.nodes[id]?.record == .implementationList {
                    schematic.copiedRecords[ids[i]] = Data(bytes[ranges[i]]); break
                }
                ancestor = schematic.nodes[id]?.parent
            }
        }
        if let storage = container.stream("Storage") { SchematicEmbeddedImages.load(Data(container.bytes(of: storage)), into: &schematic) }
        SchematicLinkedImages.load(into: &schematic, sourceURL: sourceURL)
        streams[streamIndex] = .init(path:storage+"/Data",data:bytes,records:ranges)
        let fontHeader = try SchematicDocument.decode(kind:31,p:properties)
        let fonts:[SchematicFont]
        if case let .sheet(_,_,table) = fontHeader.content { fonts = table } else { fonts = [] }
        return .init(name:matches[0].name,schematic:schematic,fonts:fonts,streams:streams,problems:issues)
    }
    static func pin(_ data:Data) throws -> [String:String] {
        var c = LibraryCursor(data)
        guard try c.u32() == 2 else { throw LibraryError.unsupported("Binary symbol record type") }
        _ = try c.u8()
        var p = ["RECORD":"2","OWNERPARTID":String(try c.i16()),"OWNERPARTDISPLAYMODE":String(try c.u8())]
        for key in ["SYMBOL_INNEREDGE","SYMBOL_OUTEREDGE","SYMBOL_INSIDE","SYMBOL_OUTSIDE"] { p[key] = String(try c.u8()) }
        p["DESCRIPTION"] = try c.pstring()
        for key in ["FORMALTYPE","ELECTRICAL","PINCONGLOMERATE"] { p[key] = String(try c.u8()) }
        for key in ["PINLENGTH","LOCATION.X","LOCATION.Y"] { p[key] = String(try c.i16()) }
        p["COLOR"] = String(try c.u32())
        for key in ["NAME","DESIGNATOR","SWAPIDGROUP","SWAPIDPART","DEFAULTVALUE"] { p[key] = c.offset < c.data.count ? try c.pstring() : "" }
        return p
    }
    /// The pin properties each side stream carries (the text-pin keys of 11 5.2), read into the binary pin's
    /// properties and written back from them; PinFrac and PinWideText have their own encoders. PinPropagationDelay is not in the
    /// corpus (one sample only): it is written like the other Unicode streams.
    static let pinSideFields: [String:[String]] = [
        "pinsymbollinewidth": ["SYMBOL_LINEWIDTH"],
        "pinpackagelength": ["PINPACKAGELENGTH","PINPACKAGELENGTH_FRAC"],
        "pinpropagationdelay": ["PINPROPAGATIONDELAY"],
        "pintextdata": ["NAME","DESIGNATOR"].flatMap { ["PIN\($0)_POSITIONCONGLOMERATE","\($0)_CUSTOMPOSITION_MARGIN","\($0)_CUSTOMPOSITION_MARGIN_FRAC","\($0)_CUSTOMFONTID","\($0)_CUSTOMCOLOR"] }
    ]
    /// The stream names as Altium spells them.
    static let pinSideNames = ["pinfrac":"PinFrac","pinwidetext":"PinWideText","pinsymbollinewidth":"PinSymbolLineWidth","pinpackagelength":"PinPackageLength",
                               "pinpropagationdelay":"PinPropagationDelay","pintextdata":"PinTextData"]
    /// `PinTextData`: name then designator, each a flags byte (0x01 custom position with a margin in ticks, 0x02
    /// relative to the component, 0x0C rotation, 0x10 custom font id and colour) as the text-pin keys.
    static func pinText(_ data: Data) throws -> [String:String] {
        var c = LibraryCursor(data), p: [String:String] = [:]
        for name in ["NAME","DESIGNATOR"] {
            let flags = try c.u8()
            guard flags & 0xE0 == 0 else { throw LibraryError.unsupported("Unknown custom pin text flags") }
            p["PIN\(name)_POSITIONCONGLOMERATE"] = String(flags)
            if flags & 1 != 0 {
                let margin = Int64(Int32(bitPattern:try c.u32()))
                p[name+"_CUSTOMPOSITION_MARGIN"] = String(margin/100_000); p[name+"_CUSTOMPOSITION_MARGIN_FRAC"] = String(margin%100_000)
            }
            if flags & 0x10 != 0 { p[name+"_CUSTOMFONTID"] = String(try c.i16()); p[name+"_CUSTOMCOLOR"] = String(try c.u32()) }
        }
        try c.end()
        return p
    }
    static func pinTextPayload(_ p: [String:String]) throws -> Data {
        var out = Data()
        for name in ["NAME","DESIGNATOR"] {
            // Reference and rotation bits are only valid with a custom position.
            guard let flags = UInt8(p["PIN\(name)_POSITIONCONGLOMERATE"] ?? "0"),flags & 0xE0 == 0,flags & 1 != 0 || flags & 0x0E == 0 else { throw LibraryError.unsupported("Custom pin text flags out of range") }
            out.append(flags)
            if flags & 1 != 0 {
                let margin = Int64(p[name+"_CUSTOMPOSITION_MARGIN"] ?? "0").map { $0 &* 100_000 &+ (Int64(p[name+"_CUSTOMPOSITION_MARGIN_FRAC"] ?? "0") ?? 0) }
                guard let margin,let stored = Int32(exactly:margin) else { throw LibraryError.unsupported("Custom pin text margin exceeds its stored range") }
                out += libraryLE(stored)
            }
            if flags & 0x10 != 0 {
                guard let font = Int16(p[name+"_CUSTOMFONTID"] ?? "1"),let color = UInt32(p[name+"_CUSTOMCOLOR"] ?? "0") else { throw LibraryError.unsupported("Custom pin text font or colour out of range") }
                out += libraryLE(font)+libraryLE(color)
            }
        }
        return out
    }
    /// A Unicode side-stream payload: byte length, then UTF-16LE `|KEY=value` properties.
    static func pinUnicodePayload(_ keys: [String],_ p: [String:String]) throws -> Data {
        let text = keys.compactMap { key in p[key].map { "|\(key)=\($0)" } }.joined()
        guard !keys.contains(where: { p[$0]?.contains("|") == true }),let bytes = text.data(using:.utf16LittleEndian) else { throw LibraryError.unsupported("Pin side text contains a delimiter") }
        return libraryLE(UInt32(bytes.count))+bytes
    }
    // Bound aggregate inflation as well as each entry before allocating output.
    static func pinSideStream(_ data:Data,maximumTotalBytes:Int = 16*1024*1024) throws -> [(Int,Data)] {
        guard maximumTotalBytes > 0, maximumTotalBytes <= 16*1024*1024 else { throw LibraryError.inflatedSizeLimit }
        var c = LibraryCursor(data); let header = try c.propblock()
        guard header.flag == 0 else { throw LibraryError.malformed("Pin side header flag") }
        var result:[(Int,Data)] = [], remaining = maximumTotalBytes
        while c.offset < data.count {
            let block = try c.propblock(); var z = LibraryCursor(block.payload)
            guard block.flag == 1, try z.u8() == 0xD0, let index = Int(try z.pstring()),index >= 0 else { throw LibraryError.malformed("Invalid pin side entry") }
            let compressed = try z.take(Int(z.u32())); try z.end()
            guard remaining > 0 else { throw LibraryError.inflatedSizeLimit }
            let inflated = try LibraryCompression.inflate(compressed,maximumBytes:min(1024*1024,remaining))
            remaining -= inflated.count
            result.append((index,inflated))
        }
        return result
    }
}
