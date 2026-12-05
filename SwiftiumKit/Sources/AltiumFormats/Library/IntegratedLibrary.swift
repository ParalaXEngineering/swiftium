import Foundation
import SwiftiumModel
import AltiumContainer

public struct IntegratedExtraction: Sendable {
    public struct File: Sendable { public let name, stream: String; public let data: Data }
    public let files: [File]
    public let libPkgName, libPkg: String
}
/// Keeps every original stream. Embedded sources are inflated into memory only, on explicit request.
public struct IntegratedLibrary: Sendable {
    public let container: CompoundFile
    public let components: [IntegratedComponent]
    /// `Parameters   .bin` records in stream order (each component's record, then one per model entry, then the
    /// footprint tail), keys uppercased.
    public let parameters: [[String:String]]
    /// Per record of `parameters`, its keys as written (case and order kept, a `%UTF8%` twin once): the records table's column titles.
    public let parameterNames: [[String]]
    public let embeddedPaths: [String]
    public init(contentsOf url:URL) throws { try self.init(data:Data(contentsOf:url,options:.alwaysMapped)) }
    public init(data:Data) throws {
        let file = try CompoundFile(data:data)
        let version = try LibraryCompression.envelope(libraryStream(file,"Version.Txt"))
        guard version == Data([2,0,0,0]) else { throw LibraryError.unsupported("Integrated library version") }
        var cursor = LibraryCursor(try LibraryCompression.envelope(libraryStream(file,"LibCrossRef.Txt")))
        let count = Int(try cursor.u32())
        guard count <= cursor.data.count/29 else { throw LibraryError.malformed("Integrated component count exceeds stream") }
        var items:[IntegratedComponent] = []
        for _ in 0..<count {
            let name = try cursor.nameBlock(utf8:true), path = try cursor.nameBlock(utf8:true), parts = try cursor.u32()
            _ = try Self.internalPath(path)
            let description = try cursor.nameBlock(utf8:true), source = try cursor.nameBlock(utf8:true), models = Int(try cursor.u32())
            guard models <= (cursor.data.count-cursor.offset)/14 else { throw LibraryError.malformed("Integrated model count exceeds stream") }
            var links:[IntegratedModel] = []
            for _ in 0..<models {
                let name = try cursor.nameBlock(utf8:true), type = try cursor.nameBlock(utf8:true), hasData = try cursor.u32()
                guard hasData <= 1 else { throw LibraryError.malformed("Invalid HasData") }
                let path = hasData == 1 ? try cursor.nameBlock(utf8:true) : nil
                let source = hasData == 1 ? try cursor.nameBlock(utf8:true) : nil
                if let path { _ = try Self.internalPath(path) }
                links.append(.init(name:name,type:type,path:path,sourcePath:source))
            }
            items.append(.init(name:name,symbolPath:path,description:description,sourcePath:source,partCount:parts,models:links))
        }
        try cursor.end()
        var parameterCursor = LibraryCursor(try LibraryCompression.envelope(libraryStream(file,"Parameters   .bin")))
        var props:[[String:String]] = [], names:[[String]] = []
        while parameterCursor.offset < parameterCursor.data.count {
            let size = Int(try parameterCursor.u32()), bytes = try parameterCursor.take(size)
            guard bytes.last == 0 else { throw LibraryError.malformed("Parameter record missing terminator") }
            let record = SchematicDocument.properties(bytes)
            var seen = Set<String>()
            props.append(record)
            names.append(String(decoding: bytes.dropLast(), as: UTF8.self).split(separator: "|").compactMap { pair in
                var key = String(pair.prefix { $0 != "=" })
                if key.hasPrefix("%UTF8%") { key.removeFirst(6) }
                return record[key.uppercased()] != nil && seen.insert(key.uppercased()).inserted ? key : nil
            })
        }
        embeddedPaths = file.streams.filter { $0.path.contains("/") }.map(\.path).sorted()
        components = items; parameters = props; parameterNames = names; container = file
    }
    public static func internalPath(_ path:String) throws -> String {
        let normalized = path.hasPrefix(":\\") ? String(path.dropFirst(2)).replacingOccurrences(of:"\\",with:"/") : path
        let parts = normalized.split(separator:"/",omittingEmptySubsequences:false)
        guard parts.count == 2, parts.allSatisfy({!$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(":") && !$0.contains("\\") && !$0.contains("\0")}) else { throw LibraryError.malformed("Unsafe integrated-library path") }
        return normalized
    }
    public func embeddedData(at path:String,maximumBytes:Int = 256*1024*1024) throws -> Data {
        let normalized = try Self.internalPath(path)
        return try LibraryCompression.envelope(libraryStream(container,normalized),maximumBytes:maximumBytes)
    }
    /// Altium "Extract Sources": every SchLib, PCBLib, PCB3DLib, MDL and CKT stream with its output
    /// file name and unwrapped bytes, in storage then stream-number order, plus a minimal LibPkg listing the libraries.
    /// Names are the basename of the LibCrossRef source path, else `<base>_<storage>_<stream>`; case-insensitive clashes get ` (n)`.
    public func extraction(baseName:String) throws -> IntegratedExtraction {
        let storages = ["schlib","pcblib","pcb3dlib","mdl","ckt"]
        var sources:[String:String] = [:]
        func note(_ path:String?,_ source:String?) {
            guard let path, let source, let key = try? Self.internalPath(path).lowercased(), sources[key] == nil else { return }
            sources[key] = source
        }
        for component in components {
            note(component.symbolPath,component.sourcePath)
            for model in component.models { note(model.path,model.sourcePath) }
        }
        let streams = embeddedPaths.compactMap { path -> (rank:Int, number:Int, path:String)? in
            let parts = path.split(separator:"/")
            guard parts.count == 2, let rank = storages.firstIndex(of:parts[0].lowercased()) else { return nil }
            return (rank, Int(parts[1].prefix { $0.isASCII && $0.isNumber }) ?? .max, path)
        }.sorted { ($0.rank,$0.number,$0.path) < ($1.rank,$1.number,$1.path) }
        let libPkgName = baseName + ".LibPkg"
        var used:Set<String> = [libPkgName.lowercased()], files:[IntegratedExtraction.File] = []
        var libPkg = "[Design]\nVersion=1.0\n", documents = 0
        for stream in streams {
            let parts = stream.path.split(separator:"/")
            let base = sources[stream.path.lowercased()]?.split(omittingEmptySubsequences:false) { $0 == "\\" || $0 == "/" }.last
            let safe = base.map { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(":") && !$0.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } } ?? false
            let wanted = String((safe ? String(base!) : "\(baseName)_\(parts[0])_\(parts[1])").unicodeScalars.map { $0.value < 32 || $0.value == 127 ? Character("_") : Character($0) })
            let dot = wanted.lastIndex(of:"."), stem = dot.map { String(wanted[..<$0]) } ?? wanted, ext = dot.map { String(wanted[$0...]) } ?? ""
            var name = wanted, n = 1
            while used.contains(name.lowercased()) { n += 1; name = "\(stem) (\(n))\(ext)" }
            used.insert(name.lowercased())
            files.append(.init(name:name,stream:stream.path,data:try embeddedData(at:stream.path)))
            // ponytail: MDL/CKT stay out of the LibPkg (Altium finds them through search paths); list them when recompile needs it.
            if stream.rank < 3 { documents += 1; libPkg += "\n[Document\(documents)]\nDocumentPath=\(name)\n" }
        }
        return .init(files:files,libPkgName:libPkgName,libPkg:libPkg)
    }
    public func schematicLibrary(at path:String) throws -> SchematicLibrary { try .init(data:embeddedData(at:path)) }
    public func pcbLibrary(at path:String) throws -> PcbLibrary { try .init(data:embeddedData(at:path)) }
    public func preservingData() -> Data { container.data }
}
