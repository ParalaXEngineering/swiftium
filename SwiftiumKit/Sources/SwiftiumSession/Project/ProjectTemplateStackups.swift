import AltiumFormats
import Foundation
import SwiftiumFileIO

/// Edits of a template's stackup list (start-page S3). Each edit changes the raw `template.json` object, so keys this version
/// does not model (also inside an entry) are kept, and refuses when the manifest changed between its read and the write.
extension ProjectTemplate {
    public enum StackupSource: Sendable, Equatable {
        /// The stack of a binary PcbDoc (`StackupFile.extract(fromPcbDoc:)`).
        case pcbDoc(URL)
        /// A name from `StackupFile.starterProfiles()`.
        case starter(String)
        /// The manifest path of a stackup already in this template (Duplicate).
        case copy(String)
    }

    /// Excluding the default entry also clears its default (a default must be included).
    public static func setStackupIncluded(_ path: String, _ include: Bool, in folder: URL) throws {
        try editManifest(in: folder) { object in
            var list = try stackupList(object), index = try stackupIndex(path, in: list)
            list[index]["include"] = include
            if !include { list[index]["default"] = nil }
            object["stackups"] = list
        }
    }

    /// Nil clears every default; otherwise exactly that entry, which must be included, becomes the default.
    public static func setDefaultStackup(_ path: String?, in folder: URL) throws {
        try editManifest(in: folder) { object in
            var list = try stackupList(object)
            let index = try path.map { try stackupIndex($0, in: list) }
            if let index, list[index]["include"] as? Bool != true { throw Failure(message: "Include \(path ?? "") before making it the default stackup") }
            for i in list.indices { if i == index { list[i]["default"] = true } else { list[i].removeValue(forKey: "default") } }
            object["stackups"] = list
        }
    }

    /// Writes `Stackups/<name>.stackup` exclusively, then appends it to the manifest, included, only if the manifest still
    /// holds the bytes read at the start (a change during the extraction or copy is refused). Returns its manifest path.
    @discardableResult public static func addStackup(_ source: StackupSource, named name: String, to folder: URL) async throws -> String {
        try checkWritable(in: folder)
        let original = try manifestData(in: folder), template = try decode(original)
        try checkName(name, "Stackup name")
        let path = "Stackups/\(name).stackup"
        func listed(_ paths: [String]) -> Bool { paths.contains { $0.lowercased() == path.lowercased() } }
        guard !listed(template.stackups.map(\.path)) else { throw Failure(message: "The template already lists \(path)") }
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let file: StackupFile
        switch source {
        case .pcbDoc(let board): file = try await StackupFile.extract(fromPcbDoc: board)
        case .starter(let starter):
            let starters = try StackupFile.starterProfiles()
            guard let found = starters.first(where: { $0.name == starter }) else {
                throw Failure(message: "Unknown starter stackup \"\(starter)\"; use \(starters.map(\.name).joined(separator: ", "))")
            }
            file = found.file
        case .copy(let original):
            guard template.stackups.contains(where: { $0.path == original }) else { throw Failure(message: "Not a stackup of this template: \(original)") }
            let resolved = folder.appending(path: original).resolvingSymlinksInPath().standardizedFileURL
            guard resolved.path.hasPrefix(root) else { throw Failure(message: "Resolves outside the template folder: \(original)") }
            // The same bytes: a lossless copy, like a file duplicate (document and layer ids included).
            file = StackupFile(text: try StackupText(data: readRegularFile(resolved, as: original)))
        }
        try await addStackupFile(file, path: path, original: original, to: folder)
        return path
    }

    /// Writes `file` at the manifest `path` exclusively, then appends its entry, included, with `tags` (and `default` when
    /// `makeDefault`), only if the manifest still holds `original`.
    static func addStackupFile(_ file: StackupFile, path: String, original: Data, tags: [String: String] = [:], makeDefault: Bool = false, to folder: URL) async throws {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/", url = folder.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path + "/").hasPrefix(root) else {
            throw Failure(message: "Stackups resolves outside the template folder")
        }
        try await StackupFile.write(file, to: url)
        do {
            try editManifest(in: folder, reading: original) { object in
                var list = try stackupList(object)
                var entry = (["path": path, "include": true] as [String: Any]).merging(tags.mapValues { $0 as Any }) { $1 }
                if makeDefault { entry["default"] = true }
                list.append(entry)
                object["stackups"] = list
            }
        } catch {
            // Only our file: never remove one that was replaced meanwhile.
            if (try? Data(contentsOf: url)) == file.text.data { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    private static func stackupList(_ object: [String: Any]) throws -> [[String: Any]] {
        guard let list = object["stackups"] as? [[String: Any]] else { throw Failure(message: "template.json has no stackups list") }
        return list
    }

    private static func stackupIndex(_ path: String, in list: [[String: Any]]) throws -> Int {
        guard let index = list.firstIndex(where: { $0["path"] as? String == path }) else { throw Failure(message: "Not a stackup of this template: \(path)") }
        return index
    }

    /// The one read-only guard: every manifest edit (and the via file edit) starts here; a built-in is never written.
    static func checkWritable(in folder: URL) throws { try checkWritable(manifestData(in: folder)) }
    static func checkWritable(_ manifest: Data) throws {
        if try decode(manifest).isBuiltIn { throw Failure(message: "Built-in template: duplicate it to edit") }
    }

    /// Re-reads the manifest (or takes the bytes a caller `reading` read earlier), edits its raw object, validates the result
    /// with `decode` and replaces it only if the file still holds those bytes (checked before staging and again at publication).
    static func editManifest(in folder: URL, reading: Data? = nil, _ edit: (inout [String: Any]) throws -> Void) throws {
        let manifest = folder.appending(path: manifestName), original = try reading ?? manifestData(in: folder)
        try checkWritable(original)
        guard var object = try JSONSerialization.jsonObject(with: original) as? [String: Any] else { throw Failure(message: "template.json is not a JSON object") }
        try edit(&object)
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
        _ = try decode(bytes)
        let unchanged: @Sendable () throws -> Void = {
            guard try Data(contentsOf: manifest) == original else { throw Failure(message: "template.json changed on disk; reload the template") }
        }
        try unchanged()
        let stage = try SafeWrite.Stage(bytes, to: manifest, replacing: true)
        defer { stage.remove() }
        try stage.commit { publish in try unchanged(); try publish() }
    }
}
