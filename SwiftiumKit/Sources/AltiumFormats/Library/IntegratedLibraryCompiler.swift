import Foundation
import AltiumContainer
import SwiftiumModel

/// IntLib compiler: SchLib and PcbLib bytes, embedded byte-exact as `0x02` + zlib, with
/// `Version.Txt`, `LibCrossRef.Txt` and `Parameters   .bin` derived from those libraries only. With an original IntLib its
/// simulation and 3D streams, unknown root streams, non-PCBLIB model entries (with their parameter records) and the empty-record
/// run before the footprint tail are carried verbatim, never parsed (owner 2026-11-26: no simulation support).
public enum IntegratedLibraryCompiler {
    public struct Source: Sendable {
        public var data: Data
        /// Written to LibCrossRef as the source path (informational: Altium writes the compiling machine's path).
        public var path: String
        /// The IntLib stream it was read from (`sources(of:)`), nil for a file.
        public var stream: String?
        public init(data: Data, path: String, stream: String? = nil) { self.data = data; self.path = path; self.stream = stream }
    }
    public struct Output: Sendable {
        public let data: Data
        /// `data` as `verify` read it back.
        public let library: IntegratedLibrary
        public let problems: [String]
    }
    /// A progress bar's steps, called on the compiling thread: the fraction (0...1, increasing) and the step's text, for reading the
    /// members, each component ("Component 3 of 6: MAX3232"), writing and verifying (`LibraryCompilation` adds 1 once published).
    public typealias ProgressHandler = @Sendable (_ fraction: Double, _ step: String) -> Void
    struct Model { let name, type: String; let path, source: String?; let record: Data }
    struct Footprint { let path, source: String; let record: Data }
    struct Component { let name, description: String; let library, parts, order: Int; let record: Data; let models: [Model] }

    /// SchLib members then PcbLib members in package order; other document kinds are problem lines, a missing member an error.
    public static func compile(libPkg url: URL, carrying original: IntegratedLibrary? = nil, progress: ProgressHandler? = nil) throws -> Output {
        let package = try ProjectDocument(contentsOf: url)
        var schematic: [Source] = [], pcb: [Source] = [], problems = package.problems.map { "\(url.lastPathComponent): \($0)" }
        for member in package.resolveDocuments(relativeTo: url.deletingLastPathComponent()) {
            guard member.kind == "schlib" || member.kind == "pcblib" else { problems.append("\(member.path): \(member.kind) document ignored"); continue }
            guard member.status == .found, let path = member.candidates.first else { throw LibraryError.missingItem("LibPkg member \(member.path) is \(member.status)") }
            let source = Source(data: try Data(contentsOf: URL(filePath: path), options: .alwaysMapped), path: path.precomposedStringWithCanonicalMapping)
            if member.kind == "schlib" { schematic.append(source) } else { pcb.append(source) }
        }
        let names = (schematic + pcb).map { URL(filePath: $0.path).lastPathComponent }
        progress?(0.05, "Reading " + (names.count > 1 ? names.dropLast().joined(separator: ", ") + " and " + names.last! : names.first ?? "no libraries"))
        let output = try compile(schematicLibraries: schematic, pcbLibraries: pcb, carrying: original, progress: progress)
        return .init(data: output.data, library: output.library, problems: problems + output.problems)
    }

    /// An IntLib's own embedded libraries as compiler sources (stream-number order; source path from LibCrossRef, else the
    /// stream path), for a recompile that carries `library` (edit in place).
    public static func sources(of library: IntegratedLibrary) throws -> (schematic: [Source], pcb: [Source]) {
        var paths: [String: String] = [:]
        for component in library.components {
            for (path, source) in [(component.symbolPath, component.sourcePath)] + component.models.compactMap({ m in m.path.map { ($0, m.sourcePath ?? "") } }) {
                let key = try IntegratedLibrary.internalPath(path).lowercased()
                if paths[key] == nil { paths[key] = source }
            }
        }
        func members(_ storage: String) throws -> [Source] {
            try library.embeddedPaths.filter { $0.lowercased().hasPrefix(storage + "/") }
                .sorted { (Int($0.split(separator: "/")[1].prefix { $0.isNumber }) ?? .max, $0) < (Int($1.split(separator: "/")[1].prefix { $0.isNumber }) ?? .max, $1) }
                .map { Source(data: try library.embeddedData(at: $0), path: paths[$0.lowercased()] ?? $0, stream: $0) }
        }
        return (try members("schlib"), try members("pcblib"))
    }

    public static func compile(schematicLibraries: [Source], pcbLibraries: [Source], carrying original: IntegratedLibrary? = nil,
                               progress: ProgressHandler? = nil) throws -> Output {
        var problems: [String] = []
        // Footprints: first PcbLib holding a name wins (case-insensitive, as Altium resolves model names).
        var footprints: [String: Footprint] = [:]
        for (index, source) in pcbLibraries.enumerated() {
            let library = try PcbLibrary(data: source.data)
            for item in library.items {
                let name = item.name.precomposedStringWithCanonicalMapping
                guard let storage = item.storage else { problems.append("\(source.path): footprint \(name) has no storage; skipped"); continue }
                guard footprints[name.lowercased()] == nil else { continue }
                let props = try libraryProperties(libraryStream(library.container, storage + "/Parameters"))
                var height = props["HEIGHT"]?.trimmingCharacters(in: .whitespaces) ?? "0"
                if height.lowercased().hasSuffix("mil") { height = String(height.dropLast(3)) }
                let bytes = try libraryStream(library.container, storage + "/Data")
                var cursor = LibraryCursor(bytes); _ = try cursor.nameBlock()
                let body = Data(bytes.dropFirst(cursor.offset))
                let walked = body.withUnsafeBytes { CutStream.walk($0, framing: .binary, expected: nil) }
                guard walked.misfit == nil else { throw LibraryError.malformed("\(source.path): footprint \(name) records do not frame; pad count unknown") }
                var fields = [("Height", height), ("Pad Count", String(walked.records.filter { body[$0.lowerBound] == 2 }.count))]
                if let description = props["DESCRIPTION"], !description.isEmpty { fields.append(("Description", description)) }
                footprints[name.lowercased()] = .init(path: ":\\PCBLib\\\(index).pcblib", source: source.path, record: try record(fields, "footprint \(name)"))
            }
        }
        // Carried from the original: non-PCBLIB entries and their records per LibRef, the empty-record run, the other streams.
        var carried: [String: (models: [Model], fields: [(String, String)])] = [:], empty = 0
        var streams: [String: Data] = [:]
        if let original {
            var cursor = LibraryCursor(try LibraryCompression.envelope(libraryStream(original.container, "Parameters   .bin"))), records: [Data] = []
            while cursor.offset < cursor.data.count { records.append(try cursor.take(Int(try cursor.u32()))) }
            var at = 0
            for component in original.components {
                guard at + component.models.count < records.count else { throw LibraryError.malformed("Original IntLib has fewer parameter records than model entries") }
                let props = SchematicDocument.properties(records[at])
                let models = component.models.indices.filter { component.models[$0].type.uppercased() != "PCBLIB" }.map { j in
                    let m = component.models[j]
                    return Model(name: m.name, type: m.type, path: m.path, source: m.sourcePath, record: records[at + 1 + j])
                }
                let fields = [("Simulation", props["SIMULATION"]), ("Signal Integrity", props["SIGNAL INTEGRITY"])].compactMap { key, value in value.map { (key, $0) } }
                if carried[component.name.lowercased()] == nil { carried[component.name.lowercased()] = (models, fields) }
                at += 1 + component.models.count
            }
            while at < records.count, records[at] == Data([0]) { empty += 1; at += 1 }
            for stream in original.container.streams {
                let top = stream.path.split(separator: "/").first.map { $0.lowercased() } ?? ""
                guard !["version.txt", "libcrossref.txt", "parameters   .bin", "schlib", "pcblib"].contains(top) else { continue }
                guard stream.problem == nil else { throw LibraryError.malformed("Damaged stream \(stream.path) in the original IntLib") }
                streams[stream.path] = Data(original.container.bytes(of: stream))
            }
        }
        var components: [Component] = []
        let symbolLibraries = try schematicLibraries.map { try SchematicLibrary(data: $0.data) }
        func directoryCount(_ library: SchematicLibrary) -> Int { Int(library.properties["COMPCOUNT"] ?? "0") ?? 0 }
        let total = symbolLibraries.reduce(0) { $0 + min(directoryCount($1), $1.items.count) }
        for (index, source) in schematicLibraries.enumerated() {
            let library = symbolLibraries[index], listed = directoryCount(library)
            for (i, item) in library.items.enumerated() {
                guard i < listed else { problems.append("\(source.path): \(item.name) is not in the library directory; skipped"); continue }
                progress?(0.1 + 0.75 * Double(components.count) / Double(total), "Component \(components.count + 1) of \(total): \(item.name)")
                guard let storage = item.storage else { throw LibraryError.missingItem("\(source.path): symbol \(item.name) has no storage") }
                // NFC so a decomposed name (macOS input) sorts, matches and is written as its precomposed form.
                let name = item.name.precomposedStringWithCanonicalMapping
                components.append(try component(name, item.description.precomposedStringWithCanonicalMapping, storage, header: library.properties["PARTCOUNT\(i)"], library: library,
                                                index: index, order: components.count, footprints: footprints, carried: carried[name.lowercased()], problems: &problems))
            }
        }
        components.sort { wordOrder($0.name, $1.name) || (!wordOrder($1.name, $0.name) && $0.order < $1.order) }
        progress?(0.85, "Writing LibCrossRef, Parameters and libraries")

        var crossref = libraryLE(UInt32(components.count)), parameters = Data()
        func append(_ payload: Data) { parameters += libraryLE(UInt32(payload.count)) + payload }
        var tail: [String: String] = [:]
        for component in components {
            crossref += try name(component.name, "component name") + name(":\\SchLib\\\(component.library).schlib", "path")
                + libraryLE(UInt32(component.parts)) + name(component.description, "description of \(component.name)")
                + name(schematicLibraries[component.library].path, "source path of \(component.name)") + libraryLE(UInt32(component.models.count))
            append(component.record)
            for model in component.models {
                crossref += try name(model.name, "model name of \(component.name)") + name(model.type, "model type of \(component.name)") + libraryLE(UInt32(model.path == nil ? 0 : 1))
                if let path = model.path { crossref += try name(path, "model path of \(component.name)") + name(model.source ?? "", "model source path of \(component.name)") }
                append(model.record)
                if model.type == "PCBLIB", tail[model.name.lowercased()] == nil { tail[model.name.lowercased()] = model.name }
            }
        }
        for _ in 0..<empty { append(Data([0])) }
        for footprint in tail.values.sorted(by: wordOrder) { append(footprints[footprint.lowercased()]!.record) }

        func wrapped(_ data: Data) throws -> Data { Data([2]) + (try libraryDeflate(data, maximumBytes: 256*1024*1024)) }
        streams["Version.Txt"] = Data([0, 2, 0, 0, 0])
        streams["LibCrossRef.Txt"] = try wrapped(crossref)
        streams["Parameters   .bin"] = try wrapped(parameters)
        for (i, source) in schematicLibraries.enumerated() { streams["SchLib/\(i).schlib"] = try wrapped(source.data) }
        for (i, source) in pcbLibraries.enumerated() { streams["PCBLib/\(i).pcblib"] = try wrapped(source.data) }
        let data = try CompoundFile.creating(streams: streams)
        progress?(0.95, "Verifying: reopening the new IntLib")
        return .init(data: data, library: try verify(data, components: components.count), problems: problems)
    }

    /// Reads `data` back: the component count, every symbol and model path names a stream, every embedded SchLib and PcbLib reopens.
    @discardableResult
    public static func verify(_ data: Data, components: Int) throws -> IntegratedLibrary {
        let library = try IntegratedLibrary(data: data)
        guard library.components.count == components else { throw LibraryError.malformed("IntLib read back \(library.components.count) components, expected \(components)") }
        for component in library.components {
            for path in [component.symbolPath] + component.models.compactMap(\.path) {
                guard library.container.stream(try IntegratedLibrary.internalPath(path)) != nil else { throw LibraryError.missingItem("IntLib read back: \(component.name) names missing stream \(path)") }
            }
        }
        for path in library.embeddedPaths {
            switch path.split(separator: "/").first?.lowercased() {
            case "schlib": _ = try library.schematicLibrary(at: path)
            case "pcblib": _ = try library.pcbLibrary(at: path)
            default: break
            }
        }
        return library
    }

    /// One symbol's LibCrossRef entry and parameter records, from its own records (records 1, 2, 41, 45).
    static func component(_ libRef: String, _ description: String, _ storage: String, header: String?, library: SchematicLibrary, index: Int, order: Int,
                          footprints: [String: Footprint], carried: (models: [Model], fields: [(String, String)])?, problems: inout [String]) throws -> Component {
        var cursor = LibraryCursor(try libraryStream(library.container, storage + "/Data")), records: [[String: String]] = [], pins = 0
        while cursor.offset < cursor.data.count {
            let block = try cursor.propblock()
            // An undecodable binary pin still counts as a pin of the default display mode.
            let p = block.flag == 1 ? (try? SchematicLibrary.pin(block.payload)) ?? ["RECORD": "2"] : block.flag == 0 ? SchematicDocument.properties(block.payload) : [:]
            if p["RECORD"] == "2", (p["OWNERPARTDISPLAYMODE"] ?? "0") == "0" { pins += 1 }
            records.append(p)
        }
        guard let root = records.first, root["RECORD"] == "1" else { throw LibraryError.malformed("Symbol \(libRef) lacks its component record") }
        let kinds = ["Standard", "Mechanical", "Graphical", "Net Tie (In BOM)", "Net Tie", "Standard (No BOM)", "Jumper"]
        guard let kind = Int(root["COMPONENTKIND"] ?? "0"), kinds.indices.contains(kind) else { throw LibraryError.unsupported("Symbol \(libRef) has component kind \(root["COMPONENTKIND"] ?? "")") }
        guard let declared = Int(header ?? root["PARTCOUNT"] ?? "2") else { throw LibraryError.malformed("Symbol \(libRef) part count") }
        var fields: [String: (String, String)] = [:]
        for p in records where p["RECORD"] == "41" && (p["OWNERINDEX"] ?? "0") == "0" {
            if let key = p["NAME"], !key.isEmpty { fields[key.lowercased()] = (key, p["TEXT"] ?? "") }
        }
        for (key, value) in carried?.fields ?? [] { fields[key.lowercased()] = (key, value) }
        let implementations = records.filter { $0["RECORD"] == "45" }.map { (name: ($0["MODELNAME"] ?? "").precomposedStringWithCanonicalMapping, type: ($0["MODELTYPE"] ?? "").uppercased(), current: ["T", "TRUE"].contains(($0["ISCURRENT"] ?? "").uppercased())) }
        let current = implementations.first { $0.type == "PCBLIB" && $0.current } ?? implementations.first { $0.type == "PCBLIB" }
        let allPins = Int(root["ALLPINCOUNT"] ?? "") ?? 0
        var builtIn = [("Library Reference", libRef), ("Designator", libRef), ("Component Kind", kinds[kind]), ("Component Type", kinds[kind]),
                       ("Pin Count", String(allPins > 0 ? allPins : pins))]
        if !description.isEmpty { builtIn.append(("Description", description)) }
        if let current { builtIn.append(("Footprint", current.name)) }
        for (key, value) in builtIn { fields[key.lowercased()] = (key, value) }

        var models: [Model] = [], left = carried?.models ?? []
        for implementation in implementations {
            if implementation.type == "PCBLIB" {
                let key = implementation.name.lowercased()
                guard let footprint = footprints[key] else { problems.append("\(libRef): footprint \(implementation.name) is in no PcbLib; no model entry"); continue }
                guard !models.contains(where: { $0.type == "PCBLIB" && $0.name.lowercased() == key }) else { continue }
                models.append(.init(name: implementation.name, type: "PCBLIB", path: footprint.path, source: footprint.source, record: footprint.record))
            } else if let i = left.firstIndex(where: { $0.type.uppercased() == implementation.type && $0.name.lowercased() == implementation.name.lowercased() }) {
                models.append(left.remove(at: i))
            } else { problems.append("\(libRef): \(implementation.type) model \(implementation.name) skipped (models other than PCBLIB are only carried from an IntLib)") }
        }
        // ponytail: carried entries no implementation names (e.g. an empty SIM name) go last; Altium's own order there is unknown.
        models += left
        return .init(name: libRef, description: description, library: index, parts: max(1, declared - 1), order: order,
                     record: try record(Array(fields.values), "component \(libRef)"), models: models)
    }

    /// Parameter record payload: `Key=Value` joined by `|`, keys in word-sort order, Windows-1252 after NFC,
    /// NUL. A value outside Windows-1252 is Altium's `%UTF8%` twin before the plain pair:
    /// `%UTF8%Key=<UTF-8>|||Key=<code page, ? for the rest>` (keys in the code page, as the reader decodes them). A key outside
    /// Windows-1252 is refused.
    static func record(_ fields: [(String, String)], _ item: String) throws -> Data {
        var payload = Data()
        for (key, value) in fields.sorted(by: { wordOrder($0.0, $1.0) }) {
            guard !key.contains(where: { "=|\0".contains($0) }), !value.contains(where: { "|\0".contains($0) }) else { throw LibraryError.unsupported("\(item): parameter \(key) holds a separator") }
            if !payload.isEmpty { payload.append(UInt8(ascii: "|")) }
            let value = value.precomposedStringWithCanonicalMapping
            guard let name = "\(key.precomposedStringWithCanonicalMapping)=".data(using: .windowsCP1252, allowLossyConversion: false) else {
                throw LibraryError.unsupported("\(item) parameter name is not Windows-1252 text: \(key)")
            }
            if let data = value.data(using: .windowsCP1252, allowLossyConversion: false) { payload += name + data; continue }
            payload += Data("%UTF8%".utf8) + name + Data(value.utf8) + Data("|||".utf8) + name + (value.data(using: .windowsCP1252, allowLossyConversion: true) ?? Data())
        }
        return payload + [0]
    }
    /// `pstring-block`: Windows-1252 after NFC, else UTF-8 (owner 2026-11-27; the reader decodes UTF-8 first, so 1252 bytes that
    /// would read back as other UTF-8 text are written as UTF-8 too). 255 bytes at most, refused (never truncated) beyond.
    static func name(_ value: String, _ item: String) throws -> Data {
        let value = value.precomposedStringWithCanonicalMapping
        var data = value.data(using: .windowsCP1252, allowLossyConversion: false) ?? Data(value.utf8)
        if let read = String(data: data, encoding: .utf8), read != value { data = Data(value.utf8) }
        guard data.count <= 255 else { throw LibraryError.unsupported("\(item) is over 255 bytes: \(value)") }
        return libraryLE(UInt32(data.count + 1)) + [UInt8(data.count)] + data
    }
    /// Windows word sort: case-insensitive, `-` and `'` ignored (a hyphenated name after the plain one),
    /// other punctuation before digits before letters.
    /// ponytail: punctuation and non-ASCII letters compare by code point, not by the Windows table; exact for the corpus names.
    static func wordOrder(_ a: String, _ b: String) -> Bool {
        func key(_ s: String) -> [UInt32] {
            s.lowercased().unicodeScalars.compactMap { c -> UInt32? in
                guard c != "-", c != "'" else { return nil }
                let rank: UInt32 = c.properties.isAlphabetic ? 3 : ("0"..."9").contains(c) ? 2 : 1
                return rank << 24 | c.value
            }
        }
        let (ka, kb) = (key(a), key(b))
        if ka != kb { return ka.lexicographicallyPrecedes(kb) }
        let (ha, hb) = (a.filter { $0 == "-" || $0 == "'" }.count, b.filter { $0 == "-" || $0 == "'" }.count)
        return ha != hb ? ha < hb : a < b
    }
}
