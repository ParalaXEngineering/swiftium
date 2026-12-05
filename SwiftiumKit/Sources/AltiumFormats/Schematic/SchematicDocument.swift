import Foundation
import AltiumContainer
import SwiftiumModel

public struct SchematicProblem: Codable, Sendable {
    public var stream: String
    public var offset: Int
    public var message: String
}
public enum SchematicError: Error, Sendable { case invalidHeader, missingSheet, invalidRecord(String) }
public struct SchematicSourceStream: Sendable {
    public let path: String
    public let data: Data
    public let records: [Range<Int>]
}
/// A schematic sheet: the current content (`schematic`, edited by its session) over the snapshot it was read as (`original`,
/// its bytes and streams), which the preserving writer saves against. Unknown streams, properties and records remain in the
/// original source.
public struct SchematicDocument: Sendable {
    public var schematic: Schematic
    public let original: Schematic
    public let originalData: Data
    public let streams: [SchematicSourceStream]
    public let problems: [SchematicProblem]
    public let isASCII: Bool
    /// What the writer's checks read of `original` alone, built by the first one (copies of this document share it).
    let writerFacts = SchematicWriterFacts()
    public init(contentsOf url: URL) throws { try self.init(data: Data(contentsOf: url, options: .alwaysMapped), sourceURL: url) }
    public init(data: Data, document: DocumentID = DocumentID(), sourceURL: URL? = nil) throws {
        originalData = data
        var parsed: [(String, Data, [Range<Int>], [[String:String]])] = []
        var issues: [SchematicProblem] = []
        isASCII = ContainerKind(identifying: data.prefix(8)) != .cfb
        if !isASCII {
            let container = try CompoundFile(data: data)
            for stream in container.streams {
                let bytes = Data(container.bytes(of: stream))
                let known = ["fileheader", "additional", "objectdefinitions"].contains(stream.path.lowercased())
                if let problem = stream.problem { issues.append(.init(stream:stream.path, offset:bytes.count, message:"Damaged stream: \(problem)")) }
                guard known else { parsed.append((stream.path,bytes,[],[])); continue }
                var offset = 0, ranges: [Range<Int>] = [], props: [[String:String]] = []
                while offset < bytes.count {
                    guard bytes.count - offset >= 4 else { issues.append(.init(stream:stream.path,offset:offset,message:"Truncated record prefix")); break }
                    let word = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:offset,as:UInt32.self).littleEndian }
                    let size = Int(word & 0xFFFFFF), flag = word >> 24
                    guard size <= bytes.count-offset-4 else { issues.append(.init(stream:stream.path,offset:offset,message:"Record length exceeds stream")); break }
                    let range = offset..<offset+4+size
                    ranges.append(range)
                    if flag == 0 { props.append(Self.properties(Data(bytes[(offset+4)..<range.upperBound]))) }
                    else { props.append([:]); issues.append(.init(stream:stream.path,offset:offset,message:"Unsupported binary schematic record flag \(flag); bytes retained")) }
                    offset = range.upperBound
                }
                parsed.append((stream.path,bytes,ranges,props))
            }
        } else {
            // Continuations are joined for decoding only; the source keeps the physical file byte-for-byte.
            let lines = data.split(separator:10,omittingEmptySubsequences:false)
            var joined = Data(), start = 0, offset = 0, section = -1
            var sections: [(String,[Range<Int>],[[String:String]])] = []
            for line in lines {
                var bytes = Data(line)
                if bytes.last == 13 { bytes.removeLast() }
                let continues = bytes.suffix(2) == Data([124,62])
                if continues { bytes.removeLast(2) }
                joined.append(bytes)
                let end = min(data.count, offset+line.count+1)
                if !continues, !joined.isEmpty {
                    let p = Self.properties(joined)
                    if let header = p["HEADER"] {
                        let name = header.lowercased().contains("icon storage") ? "Storage" : (section < 0 ? "FileHeader" : "Additional")
                        sections.append((name,[],[])); section += 1
                    }
                    guard section >= 0 else { throw SchematicError.invalidHeader }
                    sections[section].1.append(start..<end); sections[section].2.append(p)
                    joined = Data(); start = end
                }
                offset = end
            }
            if !joined.isEmpty { issues.append(.init(stream:"ASCII",offset:start,message:"Unterminated continuation retained")) }
            parsed = sections.map { ($0.0,data,$0.1,$0.2) }
        }
        guard let main = parsed.first(where: { $0.0.lowercased() == "fileheader" }),
              let header = main.3.first?["HEADER"], header.lowercased().contains("schematic capture"),
              header.lowercased().contains("version 5.0") else { throw SchematicError.invalidHeader }
        WorkCount.record(.parse, document)
        var sheet = Schematic(document:document)
        var lists: [String:[SchematicNodeID]] = [:]
        var owners: [(SchematicNodeID,String,Int)] = []
        for (streamIndex, stream) in parsed.enumerated() where ["fileheader","additional","objectdefinitions"].contains(stream.0.lowercased()) {
            let name = stream.0.lowercased()
            var ids: [SchematicNodeID] = []
            for i in stream.3.indices.dropFirst() {
                let p = stream.3[i]
                let kind = Int(p["RECORD"] ?? "") ?? -1
                do {
                    let node = try Self.decode(kind:kind,p:p)
                    let id = sheet.nodes.append(node,source:SourceRecord(stream:UInt32(streamIndex),range:stream.2[i]))
                    ids.append(id)
                    if name != "objectdefinitions" { sheet.drawingOrder.append(id) }
                    if kind != 31 && kind != 129 {
                        let ownerList = Self.bool(p,"OWNERINDEXADDITIONALLIST") ? "additional" : "fileheader"
                        let index = try Self.integer(p,"OWNERINDEX",default:0)
                        owners.append((id,ownerList,index))
                    }
                } catch {
                    let id = sheet.nodes.append(.init(recordKind:kind,properties:p),source:SourceRecord(stream:UInt32(streamIndex),range:stream.2[i]))
                    ids.append(id); sheet.drawingOrder.append(id)
                    issues.append(.init(stream:stream.0,offset:stream.2[i].lowerBound,message:"Record \(kind): \(error); bytes retained"))
                }
            }
            lists[name] = ids
            if let expected = stream.3.first?["WEIGHT"].flatMap(Int.init), expected != ids.count {
                issues.append(.init(stream:stream.0,offset:0,message:"Header weight \(expected) differs from \(ids.count) records"))
            }
        }
        // Compound directory order may put a newly added Additional stream first; drawing order is always main then additional.
        sheet.drawingOrder = (lists["fileheader"] ?? []) + (lists["additional"] ?? [])
        guard let root = lists["fileheader"]?.first, sheet.nodes[root]?.recordKind == 31 else { throw SchematicError.missingSheet }
        for (id,list,index) in owners {
            let candidates = lists[list] ?? []
            if index == -1 { continue }
            guard candidates.indices.contains(index), candidates[index] != id else {
                issues.append(.init(stream:list,offset:Int(id.slot),message:"Invalid owner index \(index)")); continue
            }
            var node = sheet.nodes[id]!
            node.parent = candidates[index]
            try sheet.nodes.update(id,to:node)
        }
        for id in try Self.removeOwnerCycles(from: &sheet) {
            issues.append(.init(stream:"ownership",offset:Int(id.slot),message:"Owner cycle removed; source retained"))
        }
        if let storage = parsed.first(where: { $0.0.lowercased() == "storage" }) {
            SchematicEmbeddedImages.load(storage.1, into: &sheet)
        }
        SchematicLinkedImages.load(into: &sheet, sourceURL: sourceURL)
        schematic = sheet; original = sheet; streams = parsed.map { .init(path:$0.0,data:$0.1,records:$0.2) }; problems = issues
    }
    /// Visit each ownership edge once, removing one edge per cycle without recursion.
    static func removeOwnerCycles(from schematic: inout Schematic) throws -> [SchematicNodeID] {
        var state = [UInt8](repeating: 0, count: schematic.nodes.slotCount)
        var path: [SchematicNodeID] = [], removed: [SchematicNodeID] = []
        for id in schematic.nodes.ids where state[Int(id.slot)] == 0 {
            path.removeAll(keepingCapacity: true)
            var next: SchematicNodeID? = id
            while let current = next, state[Int(current.slot)] == 0 {
                state[Int(current.slot)] = 1
                path.append(current)
                next = schematic.nodes[current]?.parent
            }
            if let current = next, state[Int(current.slot)] == 1 {
                var node = schematic.nodes[current]!
                node.parent = nil
                try schematic.nodes.update(current,to:node)
                removed.append(current)
            }
            for current in path { state[Int(current.slot)] = 2 }
        }
        return removed
    }
    /// The bytes read (the original snapshot), whatever was edited since: `preservingData(_:)` saves an edited sheet.
    public func preservingData() -> Data { originalData }
    /// Upper-cased key -> value. A duplicate key keeps its FIRST value, as Altium 26.1.1 does (B1747);
    /// a `%UTF8%` / `UNICODE__` twin still beats its ANSI key in either order.
    static func properties(_ data: Data) -> [String:String] {
        var result: [String:String] = [:], encodings: [String:ValueEncoding] = [:]
        data.withUnsafeBytes { raw in
            forEachProperty(raw) { key,value in
                let (k,e) = raw.twin(key), name = raw.string(k).uppercased()
                if encodings[name].map({ e > $0 }) ?? true { result[name] = raw.string(value,e); encodings[name] = e }
            }
        }
        return result
    }
    private static func integer(_ p:[String:String],_ key:String,default fallback:Int = 0) throws -> Int {
        guard let value = p[key] else { return fallback }
        guard let result = Int(value.trimmingCharacters(in:.whitespaces)) else { throw SchematicError.invalidRecord("Invalid integer \(key)") }
        return result
    }
    private static func coord(_ p:[String:String],_ key:String) throws -> Int64 {
        let whole = try integer(p,key), fraction = try integer(p,key+"_FRAC")
        let (ticks,overflow) = Int64(whole).multipliedReportingOverflow(by:100000)
        let (result,carryOverflow) = ticks.addingReportingOverflow(Int64(fraction))
        guard !overflow, !carryOverflow else { throw SchematicError.invalidRecord("Coordinate overflow \(key)") }
        return result
    }
    private static func add(_ a:Int64,_ b:Int64) throws -> Int64 {
        let (value,overflow) = a.addingReportingOverflow(b)
        guard !overflow else { throw SchematicError.invalidRecord("Coordinate addition overflow") }
        return value
    }
    private static func bool(_ p:[String:String],_ key:String) -> Bool { ["T","TRUE"].contains(p[key]?.uppercased() ?? "") }
    private static func number(_ p:[String:String],_ key:String,default fallback:Double = 0) throws -> Double {
        guard let value = p[key] else { return fallback }
        guard let result = Double(value), result.isFinite else { throw SchematicError.invalidRecord("Invalid number \(key)") }; return result
    }
    private static func fontSize(_ p:[String:String],_ key:String) throws -> Double {
        let size = try number(p,key,default:10)
        guard size > 0,size <= 1000 else { throw SchematicError.invalidRecord("Font size outside display bounds") }
        return size
    }
    static func decode(kind:Int,p:[String:String]) throws -> SchematicNode {
        func point(_ x:String,_ y:String) throws -> SchematicPoint { try .init(x:coord(p,x),y:coord(p,y)) }
        var node = SchematicNode(recordKind:kind,properties:p)
        node.location = try point("LOCATION.X","LOCATION.Y")
        node.part = try integer(p,"OWNERPARTID",default:-1); node.displayMode = try integer(p,"OWNERPARTDISPLAYMODE")
        node.color = UInt32(clamping:try integer(p,"COLOR")); node.areaColor = UInt32(clamping:try integer(p,"AREACOLOR"))
        node.lineWidth = try integer(p,"LINEWIDTH",default:1); node.lineStyle = try integer(p,"LINESTYLEEXT",default:integer(p,"LINESTYLE"))
        node.orientation = try integer(p,"ORIENTATION"); node.justification = try integer(p,"JUSTIFICATION"); node.font = try integer(p,"FONTID",default:1)
        node.hidden = bool(p,"ISHIDDEN") || bool(p,"IGNOREONLOAD"); node.solid = bool(p,"ISSOLID"); node.transparent = bool(p,"TRANSPARENT"); node.mirrored = bool(p,"ISMIRRORED")
        switch kind {
        case 31:
            let count = try integer(p,"FONTIDCOUNT")
            guard (0...999).contains(count) else { throw SchematicError.invalidRecord("Invalid font count") }
            var fonts: [SchematicFont] = []
            if count > 0 { for i in 1...count { fonts.append(try .init(name:p["FONTNAME\(i)"] ?? "Times New Roman",size:fontSize(p,"SIZE\(i)"),bold:bool(p,"BOLD\(i)"),italic:bool(p,"ITALIC\(i)"),underline:bool(p,"UNDERLINE\(i)"),strikeout:bool(p,"STRIKEOUT\(i)"),rotation:Int(p["ROTATION\(i)"] ?? "") ?? 0)) } }
            let sizes: [(Int64,Int64)] = [(1150,760),(1550,1110),(2230,1570),(3150,2230),(4460,3150),(950,750),(1500,950),(2000,1500),(3200,2000),(4200,3200),(1100,850),(1400,850),(1700,1100),(990,790),(1540,990),(2060,1560),(3260,2060),(4280,3280)]
            let style = try integer(p,"SHEETSTYLE"), size = sizes.indices.contains(style) ? sizes[style] : sizes[0]
            var (w,h) = (size.0*100000,size.1*100000)
            if bool(p,"USECUSTOMSHEET") { w = try coord(p,"CUSTOMX"); h = try coord(p,"CUSTOMY") }
            else if try integer(p,"WORKSPACEORIENTATION") == 1 { swap(&w,&h) }
            guard w > 0, h > 0 else { throw SchematicError.invalidRecord("Nonpositive sheet size") }
            node.content = .sheet(width:w,height:h,fonts:fonts)
        case 1: node.content = try .component(currentPart:integer(p,"CURRENTPARTID",default:1),displayMode:integer(p,"DISPLAYMODE"),reference:p["LIBREFERENCE"] ?? "")
        case 2: node.content = try .pin(length:coord(p,"PINLENGTH"),conglomerate:integer(p,"PINCONGLOMERATE"),name:p["NAME"] ?? "",designator:p["DESIGNATOR"] ?? "")
        case 5,6,7,26,27,218,225:
            let count = try integer(p,"LOCATIONCOUNT"), extra = try integer(p,"EXTRALOCATIONCOUNT")
            guard (0...50).contains(count), extra >= 0, extra <= p.count, count <= p.count+16 else { throw SchematicError.invalidRecord("Invalid vertex count") }
            var points: [SchematicPoint] = []
            if count > 0 { for i in 1...count { points.append(try point("X\(i)","Y\(i)")) } }
            if extra > 0 { for i in 51..<(51+extra) { points.append(try point("EX\(i)","EY\(i)")) } }
            node.content = .path(points,closed:[7,225].contains(kind))
        case 13,37: node.content = try .path([node.location,point("CORNER.X","CORNER.Y")],closed:false)
        case 10,14,28,209: node.content = try .rectangle(point("CORNER.X","CORNER.Y"))
        case 15,215:
            let w = try coord(p,"XSIZE"), h = try coord(p,"YSIZE")
            guard w >= 0,h >= 0 else { throw SchematicError.invalidRecord("Negative sheet symbol size") }
            node.content = try .rectangle(.init(x:add(node.location.x,w),y:add(node.location.y,-h)))
        case 8: node.content = try .ellipse(radiusX:coord(p,"RADIUS"),radiusY:coord(p,"SECONDARYRADIUS"))
        case 9,11,12: node.content = try .arc(radiusX:coord(p,"RADIUS"),radiusY:kind == 11 ? coord(p,"SECONDARYRADIUS") : coord(p,"RADIUS"),start:number(p,"STARTANGLE"),end:number(p,"ENDANGLE",default:360))
        case 4,25,32,33,34,41,217,226: node.content = .text(p["TEXT"] ?? "")
        case 30: node.content = try .image(corner: point("CORNER.X","CORNER.Y"))
        case 29: node.content = try .junction(size:Int64(integer(p,"SIZE")))
        case 17: node.content = try .power(name:p["TEXT"] ?? "",style:integer(p,"STYLE"))
        case 18: node.content = try .port(name:p["NAME"] ?? p["TEXT"] ?? "",width:coord(p,"WIDTH"),height:p["HEIGHT"] == nil ? 1000000 : coord(p,"HEIGHT"),style:integer(p,"STYLE"))
        case 39,43...48,129: node.content = .container
        default: node.content = .unsupported
        }
        return node
    }
}

extension SchematicDocument {
    /// The same document (tables, object IDs, source bytes) with the linked images that could not be read tried again from
    /// `sourceURL`'s folder: after access to it changed. Linked images otherwise load only while parsing.
    public func reloadingLinkedImages(sourceURL: URL) -> SchematicDocument {
        var copy = self
        copy.schematic.imageProblems = [:]
        SchematicLinkedImages.load(into: &copy.schematic, sourceURL: sourceURL)
        return copy
    }
}
