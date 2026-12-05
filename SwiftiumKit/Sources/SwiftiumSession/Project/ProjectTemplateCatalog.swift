import Foundation

/// Choose a template's lists (template-workflow plan S1): the built-ins and every `*.PrjTpl` directly inside the templates
/// folder. Pure listing (reads manifests only); call it off the main actor.
public enum ProjectTemplateCatalog {
    public struct Row: Sendable, Equatable, Identifiable {
        public var url: URL
        public var builtIn: ProjectTemplate.BuiltIn?
        /// Nil when the manifest does not load; `error` says why.
        public var template: ProjectTemplate?
        public var error: String?
        public var modified: Date?
        public var id: URL { url }
        public var name: String { template?.name ?? url.deletingPathExtension().lastPathComponent }
        public var pages: Int { template?.schematic.sheets.count ?? 0 }
        public var boards: [ProjectTemplate.Resource] { template?.boards.filter(\.include) ?? [] }
        /// The board Create Project preselects: the default one, else the first included.
        public var defaultBoard: String? { (boards.first { $0.isDefault == true } ?? boards.first)?.path }
    }

    public static func row(_ url: URL, builtIn: ProjectTemplate.BuiltIn? = nil) -> Row {
        let manifest = url.appending(path: ProjectTemplate.manifestName)
        let modified = (try? manifest.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        do { return Row(url: url, builtIn: builtIn, template: try ProjectTemplate.load(from: url), modified: modified) }
        catch { return Row(url: url, builtIn: builtIn, error: "\(error)", modified: modified) }
    }

    /// The built-ins in `folder`, in `BuiltIn` order (a missing one is a row with its reason).
    public static func builtIns(in folder: URL) -> [Row] {
        ProjectTemplate.BuiltIn.allCases.map { row(folder.appending(path: $0.folderName), builtIn: $0) }
    }

    /// Every `*.PrjTpl` folder directly inside `folder`, by name; throws when the folder cannot be read.
    public static func templates(in folder: URL) throws -> [Row] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            .filter { $0.pathExtension.lowercased() == "prjtpl" && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { row($0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
