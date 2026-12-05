import AltiumFormats
import Foundation
import SwiftiumFileIO
import SwiftiumModel

/// Edits of a template's rule-file list (start-page S5 GUI) and the Rules page's report. Like the stackup edits, each edit
/// changes the raw `template.json` object (unknown keys kept) and refuses when the manifest changed since its read. The list
/// order is the priority: the first file wins a rule name.
extension ProjectTemplate {
    public enum RuleSource: Sendable, Equatable {
        /// An external Export Rules `.RUL` file; its bytes are kept.
        case file(URL)
        /// Every Rules6 record of a binary PcbDoc (`RuleFile.export(fromPcbDoc:)`).
        case pcbDoc(URL)
    }

    public static func setRuleFileIncluded(_ path: String, _ include: Bool, in folder: URL) throws {
        try editManifest(in: folder) { object in
            var list = try ruleList(object)
            list[try ruleIndex(path, in: list)]["include"] = include
            object["rules"] = list
        }
    }

    /// Moves the entry to `index` of the list (0 = highest priority).
    public static func moveRuleFile(_ path: String, to index: Int, in folder: URL) throws {
        try editManifest(in: folder) { object in
            var list = try ruleList(object)
            let from = try ruleIndex(path, in: list)
            guard list.indices.contains(index) else { throw Failure(message: "Position \(index) is outside the \(list.count) rule files") }
            list.insert(list.remove(at: from), at: index)
            object["rules"] = list
        }
    }

    /// Writes `Rules/<name>.RUL` exclusively, then appends it, included, at the end of the list (lowest priority) only if the
    /// manifest still holds the bytes read at the start. Returns its manifest path.
    @discardableResult public static func addRuleFile(_ source: RuleSource, named name: String, to folder: URL) async throws -> String {
        try checkWritable(in: folder)
        let original = try manifestData(in: folder), template = try decode(original)
        try checkName(name, "Rule file name")
        let path = "Rules/\(name).RUL"
        guard !template.rules.contains(where: { $0.path.lowercased() == path.lowercased() }) else { throw Failure(message: "The template already lists \(path)") }
        let file: RuleFile
        switch source {
        case .file(let url): file = try RuleFile.read(url)
        case .pcbDoc(let board): file = try await RuleFile.export(fromPcbDoc: board)
        }
        try await addRuleFile(file, path: path, original: original, to: folder)
        return path
    }

    /// Writes `file` at the manifest `path` exclusively, then lists it, included, with `tags`, last (or `first`: highest
    /// priority), only if the manifest still holds `original`.
    static func addRuleFile(_ file: RuleFile, path: String, original: Data, tags: [String: String] = [:], first: Bool = false, to folder: URL) async throws {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/", url = folder.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path + "/").hasPrefix(root) else {
            throw Failure(message: "Rules resolves outside the template folder")
        }
        // Never replace a file already there (listed or not); the cleanup below then removes only a file this call created.
        guard !FileManager.default.fileExists(atPath: url.path) else { throw Failure(message: "\(path) already exists") }
        try await RuleFile.write(file, to: url)
        do {
            try editManifest(in: folder, reading: original) { object in
                var list = try ruleList(object)
                list.insert((["path": path, "include": true] as [String: Any]).merging(tags.mapValues { $0 as Any }) { $1 }, at: first ? 0 : list.count)
                object["rules"] = list
            }
        } catch {
            // Only our file: never remove one that was replaced meanwhile.
            if (try? Data(contentsOf: url)) == file.data { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    private static func ruleList(_ object: [String: Any]) throws -> [[String: Any]] {
        guard let list = object["rules"] as? [[String: Any]] else { throw Failure(message: "template.json has no rules list") }
        return list
    }

    private static func ruleIndex(_ path: String, in list: [[String: Any]]) throws -> Int {
        guard let index = list.firstIndex(where: { $0["path"] as? String == path }) else { throw Failure(message: "Not a rule file of this template: \(path)") }
        return index
    }

    /// What the Rules page and `template rules list` show; plain values, computed off the main actor by `readRules`.
    public struct RuleReport: Sendable {
        public struct File: Sendable {
            public var path: String, include: Bool
            /// The file's rule count; nil with `error` when it was not read.
            public var ruleCount: Int?
            public var error: String?
        }
        /// One row per manifest entry, in list order.
        public var files: [File] = []
        /// Every readable file as a source, in list order; excluded files are disabled sources.
        public var merge: RuleMerge?
        public var mergeError: String?
        /// The manifest path of the default included board; nil = no default board (no class check).
        public var board: String?
        /// The required classes the board has no class of; nil when not checked.
        public var missingClasses: [RuleMerge.ClassName]?
        public var boardError: String?
        /// The newest modification date of the readable listed rule files.
        public var modified: Date?
    }

    /// Reads every rule file (a file the check reports missing, unreadable or outside the folder is not read), merges them and
    /// checks the merged rules' classes against the default included board.
    public static func readRules(_ template: ProjectTemplate, issues: [Issue], in folder: URL) async -> RuleReport {
        var report = RuleReport(), sources: [RuleMerge.Source] = []
        for entry in template.rules {
            var row = RuleReport.File(path: entry.path, include: entry.include)
            if let issue = issues.first(where: { $0.path == entry.path && $0.isFileAccess }) { row.error = issue.message } else {
                let url = folder.appending(path: entry.path)
                do {
                    let file = try RuleFile.read(url)
                    row.ruleCount = file.rules.rules.count
                    sources.append(.init(name: url.lastPathComponent, file: file, enabled: entry.include))
                    if let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                        report.modified = max(report.modified ?? date, date)
                    }
                } catch { row.error = String(describing: error) }
            }
            report.files.append(row)
        }
        do { report.merge = try RuleMerge(sources) } catch { report.mergeError = String(describing: error) }
        guard let entry = template.boards.first(where: { $0.isDefault == true && $0.include }) else { return report }
        report.board = entry.path
        if let issue = issues.first(where: { $0.path == entry.path && $0.isFileAccess }) { report.boardError = issue.message; return report }
        guard let merge = report.merge else { return report }  // merge failed: no class check ran, stays nil
        guard !merge.requiredClasses.isEmpty else { report.missingClasses = []; return report }
        do {
            let board = try await PcbDocument(contentsOf: folder.appending(path: entry.path)).board
            report.missingClasses = merge.missingClasses(on: board)
        } catch { report.boardError = String(describing: error) }
        return report
    }
}
