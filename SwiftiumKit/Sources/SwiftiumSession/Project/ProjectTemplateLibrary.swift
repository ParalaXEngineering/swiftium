import Foundation
import SwiftiumFileIO

/// Edits of a template's library links (start-page S7). Like the stackup edits, each changes the raw `template.json` object
/// (unknown keys kept), writes version 2 and refuses when the manifest changed since its read. A `copy` link lives at
/// `Library/<file>` inside the template; a `link` keeps the file's absolute path. A copy made from an outside file keeps that
/// location as the unmodelled key `origin`, which `setLibraryLinkMode` uses to go back to a link.
extension ProjectTemplate {
    static let libraryExtensions: Set<String> = ["schlib", "pcblib", "intlib", "dblib"]

    /// Returns the manifest path: `Library/<file>` for a copy, the absolute path for a link. A path already listed is refused.
    @discardableResult public static func addLibraryLink(_ url: URL, mode: Link.Mode, in folder: URL) throws -> String {
        try checkWritable(in: folder)
        let original = try manifestData(in: folder), template = try decode(original)
        guard libraryExtensions.contains(url.pathExtension.lowercased()) else { throw Failure(message: "A library must be a .SchLib, .PcbLib, .IntLib or .DbLib file") }
        let source = url.standardizedFileURL.path, name = url.lastPathComponent
        guard source.hasPrefix("/"), !source.contains("\0") else { throw Failure(message: "Choose a library file by its absolute path") }
        try checkName(name, "Library file name")
        let path = mode == .copy ? "Library/\(name)" : source
        guard !template.library.links.contains(where: { $0.path.lowercased() == path.lowercased() }) else { throw Failure(message: "The template already lists \(path)") }
        var created: URL?
        if mode == .copy { created = try copyLibrary(from: url, to: path, in: folder) }
        else { guard FileManager.default.fileExists(atPath: source) else { throw Failure(message: "\(source) does not exist") } }
        do {
            try editManifest(in: folder, reading: original) { object in
                try editLinks(&object) { links in
                    links.append(mode == .copy ? ["path": path, "mode": "copy", "origin": source] : ["path": path, "mode": "link"])
                }
            }
        } catch {
            if let created { try? FileManager.default.removeItem(at: created) }
            throw error
        }
        return path
    }

    /// ponytail: a copied file stays in `Library/` (an orphan), as removing a stackup or rule leaves its file.
    public static func removeLibraryLink(path: String, in folder: URL) throws {
        try editManifest(in: folder) { object in
            try editLinks(&object) { links in
                guard let i = links.firstIndex(where: { $0["path"] as? String == path }) else { throw Failure(message: "Not a library link of this template: \(path)") }
                links.remove(at: i)
            }
        }
    }

    /// link -> copy copies the file into `Library/` (the old location is kept as `origin`); copy -> link needs that location
    /// (a copy added from outside the template has it, a file made inside has none) and refuses without it. Returns the new manifest path.
    @discardableResult public static func setLibraryLinkMode(path: String, mode: Link.Mode, in folder: URL) throws -> String {
        try checkWritable(in: folder)
        var created: URL?, result = path
        do {
            try editManifest(in: folder) { object in
                try editLinks(&object) { links in
                    guard let i = links.firstIndex(where: { $0["path"] as? String == path }) else { throw Failure(message: "Not a library link of this template: \(path)") }
                    let current = (links[i]["mode"] as? String).flatMap(Link.Mode.init) ?? (path.hasPrefix("/") ? .link : .copy)
                    guard current != mode else { return }
                    if mode == .copy {
                        let source = path.hasPrefix("/") ? URL(filePath: path) : folder.appending(path: path), target = "Library/" + source.lastPathComponent
                        guard !links.contains(where: { ($0["path"] as? String)?.lowercased() == target.lowercased() }) else { throw Failure(message: "The template already lists \(target)") }
                        created = try copyLibrary(from: source, to: target, in: folder)
                        links[i] = ["path": target, "mode": "copy", "origin": source.standardizedFileURL.path]
                        result = target
                    } else {
                        guard let origin = links[i]["origin"] as? String else { throw Failure(message: "The original location of \(path) is unknown; remove it and add the file as a link") }
                        guard FileManager.default.fileExists(atPath: origin) else { throw Failure(message: "The original file \(origin) no longer exists") }
                        guard !links.contains(where: { ($0["path"] as? String)?.lowercased() == origin.lowercased() }) else { throw Failure(message: "The template already lists \(origin)") }
                        links[i] = ["path": origin, "mode": "link"]
                        result = origin
                    }
                }
            }
        } catch {
            if let created { try? FileManager.default.removeItem(at: created) }
            throw error
        }
        return result
    }

    public static func setCreateLocalLibrary(_ on: Bool, in folder: URL) throws {
        try editManifest(in: folder) { object in
            guard var library = object["library"] as? [String: Any] else { throw Failure(message: "template.json has no library") }
            library["createLocalLibrary"] = on
            object["library"] = library
            object["version"] = currentVersion
        }
    }

    /// One row of the Library page.
    public struct LibraryLinkStatus: Sendable, Equatable, Codable {
        public var path: String
        /// The effective mode: a missing one reads as copy inside the template, link for an absolute path.
        public var mode: Link.Mode
        public var found: Bool
        /// Why a copy-mode `.DbLib`'s relative database is not copied along ("database file not found", "database path leaves the project folder"); nil when none or all go.
        public var note: String?
    }

    /// Found or missing per link, in list order (a file is looked up where creation reads it).
    public func libraryStatus(in folder: URL) -> [LibraryLinkStatus] {
        library.links.map { link in
            let mode = link.mode ?? (link.path.hasPrefix("/") ? .link : .copy)
            let url = link.path.hasPrefix("/") ? URL(filePath: link.path) : folder.appending(path: link.path)
            let found = FileManager.default.fileExists(atPath: url.path)
            let note = found ? databaseCopies(of: link, in: folder).note : nil
            return LibraryLinkStatus(path: link.path, mode: mode, found: found, note: note)
        }
    }

    /// The files a copy-mode `.DbLib` takes along (its relative database files): template-relative source and project-relative target
    /// (the DbLib's own relative path kept, `\` or `/`), plus a note for the first database that cannot go along: "database path leaves
    /// the project folder" (target outside the new project) or "database file not found" (no regular file inside the template).
    func databaseCopies(of link: Link, in folder: URL) -> (copies: [(source: String, target: String)], note: String?) {
        let mode = link.mode ?? (link.path.hasPrefix("/") ? .link : .copy)
        guard mode == .copy, link.path.lowercased().hasSuffix(".dblib") else { return ([], nil) }
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        func normalized(_ parts: [String]) -> [String]? {
            var out: [String] = []
            for part in parts where !part.isEmpty && part != "." {
                if part == ".." { if out.popLast() == nil { return nil } } else { out.append(part) }
            }
            return out
        }
        let beside = link.path.split(separator: "/").dropLast().map(String.init)
        var copies: [(source: String, target: String)] = [], note: String?
        for value in Self.relativeDatabases(folder.appending(path: link.path)) {
            let parts = value.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
            guard let target = normalized(["Libraries"] + parts), !target.isEmpty else { note = note ?? "database path leaves the project folder"; continue }
            guard let source = normalized(beside + parts), !source.isEmpty,
                  case let url = folder.appending(path: source.joined(separator: "/")).resolvingSymlinksInPath().standardizedFileURL,
                  url.path.hasPrefix(root), (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { note = note ?? "database file not found"; continue }
            copies.append((source.joined(separator: "/"), target.joined(separator: "/")))
        }
        return (copies, note)
    }

    /// ponytail: a file-based database (`Data Source` / `DBQ` ending .mdb .accdb .xls .xlsx .db .sqlite) with a relative path;
    /// an SQL Server address is no path. The connection text is only read here, never kept or printed; only the paths leave.
    private static func relativeDatabases(_ url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url), data.count <= 1 << 20,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252),
              let regex = try? NSRegularExpression(pattern: #"(?i)\b(?:data source|dbq)\s*=\s*"?([^;"\r\n]+)"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let r = Range(match.range(at: 1), in: text) else { return nil }
            let value = text[r].trimmingCharacters(in: .whitespaces)
            let absolute = value.hasPrefix("/") || value.hasPrefix("\\") || value.range(of: #"^[A-Za-z]:"#, options: .regularExpression) != nil
            return !absolute && ["mdb", "accdb", "xls", "xlsx", "db", "sqlite"].contains((value as NSString).pathExtension.lowercased()) ? value : nil
        }
    }

    /// Reads `source` as a regular file and writes it exclusively at the manifest `path` inside the folder; returns the new file.
    private static func copyLibrary(from source: URL, to path: String, in folder: URL) throws -> URL {
        let data = try readRegularFile(source, as: source.lastPathComponent)
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/", url = folder.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path + "/").hasPrefix(root) else { throw Failure(message: "Library resolves outside the template folder") }
        guard !FileManager.default.fileExists(atPath: url.path) else { throw Failure(message: "\(path) already exists") }
        try SafeWrite.write(data, to: url, replacing: false)
        return url
    }

    private static func editLinks(_ object: inout [String: Any], _ edit: (inout [[String: Any]]) throws -> Void) throws {
        guard var library = object["library"] as? [String: Any], var links = library["links"] as? [[String: Any]] else { throw Failure(message: "template.json has no library links") }
        try edit(&links)
        library["links"] = links
        object["library"] = library
        object["version"] = currentVersion
    }
}
