import Foundation
import AltiumContainer
import SwiftiumModel

public struct PcbLibraryFootprint: Sendable {
    public let name: String
    public let board: Board
    public let source: PcbRecordCut
    public let problems: [RecordProblem]
}
public struct PcbLibrary: Sendable {
    public let container: CompoundFile
    public let items: [LibraryItem]
    let settingsRange: Range<Int>
    let settingsData: Data
    private let containerProblems: [RecordProblem]
    /// The library's view configuration current layer (`CFG2D.CURRENTLAYER` in Library/Data), for an editor's initial layer.
    public var currentLayer: PcbLayer? { PcbLayer(current: settingsData, record: 0..<settingsData.count) }
    /// The library's snap grid (`SNAPGRIDSIZE` in Library/Data, a bare 1/10000 mil decimal).
    public var snapGrid: Double? { (try? libraryProperties(settingsData))?["SNAPGRIDSIZE"].flatMap { Double($0.trimmingCharacters(in:.whitespaces)) } }
    public init(contentsOf url:URL) throws { try self.init(data:Data(contentsOf:url,options:.alwaysMapped)) }
    public init(data:Data) throws { try self.init(container:CompoundFile(data:data)) }
    public init(container file: CompoundFile) throws {
        containerProblems = file.streams.compactMap { stream in
            stream.problem.map { .init(path:stream.path,range:0..<stream.size,reason:.damagedStream($0)) }
        }
        var header = LibraryCursor(try libraryStream(file,"FileHeader"))
        let length = Int(try header.u32()), version = try header.pstring()
        guard length == version.utf8.count, ["PCB 5.0 Binary Library File","PCB 6.0 Binary Library File"].contains(version) else { throw LibraryError.malformed("Invalid PCB library header") }
        var directory = LibraryCursor(try libraryStream(file,"Library/Data"))
        let block = try directory.propblock(); settingsRange = block.range; settingsData = Data(directory.data[block.range])
        guard block.flag == 0 else { throw LibraryError.malformed("Binary PCB library settings") }
        let count = Int(try directory.u32())
        guard count <= (directory.data.count-directory.offset)/5 else { throw LibraryError.malformed("Footprint count exceeds stream") }
        var names:[String] = []
        for _ in 0..<count { names.append(try directory.nameBlock()) }; try directory.end()
        var mapping:[String:String] = [:]
        if file.stream("SectionKeys") != nil {
            var cursor = LibraryCursor(try libraryStream(file,"SectionKeys")); let count = Int(try cursor.u32())
            guard count <= (cursor.data.count-cursor.offset)/10 else { throw LibraryError.malformed("SectionKeys count exceeds stream") }
            for _ in 0..<count { let name = try cursor.nameBlock(), storage = try cursor.nameBlock(); mapping[name.lowercased()] = storage }
            try cursor.end()
        }
        var storages: [String] = []
        for stream in file.streams {
            let path = stream.path
            guard path.lowercased().hasSuffix("/data"), path.split(separator:"/").count == 2,
                  !path.lowercased().hasPrefix("library/"), file.stream(String(path.dropLast(4))+"Parameters") != nil else { continue }
            storages.append(String(path.dropLast(5)))
        }
        let index = libraryStorageIndex(storages)
        var used:Set<String> = [], result:[LibraryItem] = []
        for name in names {
            let key = libraryStorageName(mapping[name.lowercased()] ?? name)
            let matches = libraryStorageMatches(index,key)
            if matches.count == 1 {
                let storage = matches[0], props = try libraryProperties(libraryStream(file,storage+"/Parameters"))
                used.insert(storage.lowercased())
                result.append(.init(name:props["PATTERN"] ?? name,description:props["DESCRIPTION"] ?? "",storage:storage,issue:nil))
            } else { result.append(.init(name:name,description:"",storage:nil,issue:matches.isEmpty ? "Listed footprint storage missing" : "Ambiguous footprint storage")) }
        }
        for storage in storages where !used.contains(storage.lowercased()) {
            let props = try libraryProperties(libraryStream(file,storage+"/Parameters"))
            result.append(.init(name:props["PATTERN"] ?? storage,description:props["DESCRIPTION"] ?? "",storage:storage,issue:"Storage is absent from library directory"))
        }
        container = file; items = result
    }
    public func preservingData() -> Data { container.data }
    public func footprint(named name:String,document:DocumentID = DocumentID()) async throws -> PcbLibraryFootprint {
        let matches = items.indices.filter{items[$0].name.caseInsensitiveCompare(name) == .orderedSame}
        guard matches.count == 1 else { if matches.isEmpty { throw LibraryError.missingItem(name) }; throw LibraryError.ambiguousItem(name) }
        return try await footprint(at:matches[0],document:document)
    }
    /// The footprint of `items[index]` (two items of one name are each read by their own index).
    public func footprint(at index:Int,document:DocumentID = DocumentID()) async throws -> PcbLibraryFootprint {
        guard items.indices.contains(index), let storage = items[index].storage else { throw LibraryError.missingItem(items.indices.contains(index) ? items[index].name : "#\(index)") }
        let bytes = try libraryStream(container,storage+"/Data")
        var cursor = LibraryCursor(bytes); _ = try cursor.nameBlock(); let prefixEnd = cursor.offset
        let walked = Data(bytes.dropFirst(prefixEnd)).withUnsafeBytes { CutStream.walk($0,framing:.binary,expected:nil) }
        var groups:[UInt8:[Range<Int>]] = [:]
        for range in walked.records {
            let original = range.lowerBound+prefixEnd..<range.upperBound+prefixEnd
            groups[bytes[original.lowerBound],default:[]].append(original)
        }
        var streams: [CutStream] = []
        var aliases:[String:Int] = [:]
        let kinds:[UInt8:String] = [1:"Arcs6",2:"Pads6",3:"Vias6",4:"Tracks6",5:"Texts6",6:"Fills6",11:"Regions6",12:"ComponentBodies6"]
        var framingProblems:[RecordProblem] = []
        if let (offset,reason) = walked.misfit { framingProblems.append(.init(path:storage+"/Data",range:offset+prefixEnd..<bytes.count,reason:reason)) }
        let header = try libraryStream(container,storage+"/Header")
        guard header.count == 4 else { throw LibraryError.malformed("Invalid footprint record count") }
        let expected = Int(header.withUnsafeBytes{$0.loadUnaligned(as:UInt32.self).littleEndian})
        if expected != walked.records.count { framingProblems.append(.init(path:storage+"/Data",range:prefixEnd..<bytes.count,reason:.badValue("Header count \(expected) != \(walked.records.count)"))) }
        for kind in groups.keys.sorted() {
            guard let canonical = kinds[kind] else { continue }
            aliases[canonical+"/Data"] = streams.count
            streams.append(.init(path:storage+"/Data",framing:.binary,bytes:bytes,head:0..<prefixEnd,records:groups[kind]!,problems:[],headerCount:nil))
        }
        aliases["Board6/Data"] = streams.count
        streams.append(.init(path:"Library/Data",framing:.props,bytes:settingsData,head:0..<0,records:[0..<settingsData.count],problems:framingProblems,headerCount:nil))
        var strings:[Int32:String] = [:]
        if container.stream(storage+"/WideStrings") != nil {
            let properties = try libraryProperties(libraryStream(container,storage+"/WideStrings"))
            for (key,value) in properties where key.hasPrefix("ENCODEDTEXT") {
                guard let index = Int32(key.dropFirst(11)) else { throw LibraryError.malformed("Invalid library wide-string index") }
                let units = try (value.isEmpty ? [] : value.split(separator:",",omittingEmptySubsequences:false)).map { part -> UInt16 in
                    guard let unit = UInt16(part.trimmingCharacters(in:.whitespaces)) else { throw LibraryError.malformed("Invalid library UTF16 character list") }; return unit
                }
                strings[index] = String(decoding:units,as:UTF16.self)
            }
        }
        for family in ["ExtendedPrimitiveInformation","CustomMaskShapes","CustomShapes","CornerRadiusChamfer"] {
            let nested = storage+"/"+family+"/Data", inline = storage+"/"+family
            for source in [container.stream(nested),container.stream(inline)].compactMap({ $0 }) {
            do {
                let table = try LibraryPcbAuxiliary(container,path:source.path)
                if aliases[family+"/Data"] == nil || !table.records.isEmpty { aliases[family+"/Data"] = streams.count }
                streams.append(.init(path:source.path,framing:.props,bytes:table.data,head:0..<0,records:table.records,problems:[],headerCount:nil))
            } catch {
                streams.append(.init(path:source.path,framing:.opaque,bytes:try libraryStream(container,source.path),head:0..<0,records:[],problems:[.init(path:source.path,range:0..<source.size,reason:.badValue("Unsupported side table: \(error)"))],headerCount:nil))
            }
            }
        }
        let cut = PcbRecordCut(streams:streams,of:container)
        let imported = await PcbImport(cut,document:document,aliases:aliases,textStrings:strings)
        // t21-ecofirst: each pad's own record, which a placement clones on a board with no pad of its stack form (`Board.padRecords`).
        var board = imported.board
        for id in board.pads.ids {
            guard let src = board.pads.source(of:id), !src.isGenerated, let row = board.pads[id] else { continue }
            board.padRecords[id.slot] = PadRecord(bytes:cut.streams[Int(src.stream)].bytes.withUnsafeBytes { Data($0[src.range]) },row:row)
        }
        // B1929: each framed or inverted text's own record too (its box bytes, which no unboxed board text gives).
        for id in board.texts.ids {
            guard let src = board.texts.source(of:id), !src.isGenerated, let row = board.texts[id], row.frame != nil || row.inverted != nil else { continue }
            board.textRecords[id.slot] = TextRecord(bytes:cut.streams[Int(src.stream)].bytes.withUnsafeBytes { Data($0[src.range]) },row:row)
        }
        return .init(name:items[index].name,board:board,source:cut,problems:containerProblems+imported.problems)
    }
}
