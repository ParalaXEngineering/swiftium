import Foundation
import SwiftiumFileIO
import SwiftiumModel

/// A project template: a `<Name>.PrjTpl` folder with a versioned `template.json` and the native files it references
/// (start-page plan D1). Created projects keep no link to it (D6). Paths are relative, forward slashes, inside the folder.
public struct ProjectTemplate: Codable, Sendable, Equatable {
    public static let formatName = "swiftium-project-template", currentVersion = 2, manifestName = "template.json"

    public enum Role: String, Codable, Sendable, CaseIterable { case root, power, function, interfaces, mechanical }
    public struct Sheet: Codable, Sendable, Equatable {
        public var name: String
        public var role: Role
        /// A per-sheet sheet template (relative path); nil uses the schematic's.
        public var template: String?
        /// v2: `top, cover, block, harness, mechanical, revision, classes`; unknown values are kept as written.
        public var kind: String?
        /// v2: overrides the schematic's sheet size.
        public var size: SchematicSheetSize?
        /// v2: a `.SchDoc` inside the template copied as this sheet; nil creates an empty one.
        public var content: String?
        public init(name: String, role: Role, template: String? = nil, kind: String? = nil, size: SchematicSheetSize? = nil, content: String? = nil) {
            self.name = name; self.role = role; self.template = template; self.kind = kind; self.size = size; self.content = content
        }
    }
    /// v2: how the title block generator (`swiftium-title-block`) fills the sheet template; stored and round-tripped here.
    public struct TitleBlock: Codable, Sendable, Equatable {
        public var generator: String, version: Int, company: String
        public var logo: String?
        public var fields: [String]
        /// Helper settings, so it reopens as saved; nil (older manifests) reads as the helper's defaults.
        public var size: SchematicSheetSize?, landscape: Bool?, font: String?
        public init(generator: String = "swiftium-title-block", version: Int = 1, company: String, logo: String? = nil, fields: [String] = [],
                    size: SchematicSheetSize? = nil, landscape: Bool? = nil, font: String? = nil) {
            self.generator = generator; self.version = version; self.company = company; self.logo = logo; self.fields = fields
            self.size = size; self.landscape = landscape; self.font = font
        }
    }
    /// v2: a further sheet template beside the default `sheetTemplate`: creation gives it to the sheets whose kind is in `usedBy`
    /// (the root counts as `top`; a sheet's own `template` still wins); `include: false` leaves it unused.
    public struct SheetTemplateUse: Codable, Sendable, Equatable {
        public var path: String
        public var include: Bool
        public var usedBy: [String]
        public init(path: String, include: Bool = true, usedBy: [String] = []) { self.path = path; self.include = include; self.usedBy = usedBy }
    }
    public struct Schematic: Codable, Sendable, Equatable {
        /// The default sheet template (the title block helper's when `titleBlock` is set).
        public var sheetTemplate: String?
        public var sheetSize: SchematicSheetSize
        public var sheets: [Sheet]
        public var titleBlock: TitleBlock?
        /// v2: further sheet templates; absent until a second one is added (a single-template file keeps its form).
        public var sheetTemplates: [SheetTemplateUse]?
        public init(sheetTemplate: String?, sheetSize: SchematicSheetSize, sheets: [Sheet], titleBlock: TitleBlock? = nil, sheetTemplates: [SheetTemplateUse]? = nil) {
            self.sheetTemplate = sheetTemplate; self.sheetSize = sheetSize; self.sheets = sheets; self.titleBlock = titleBlock; self.sheetTemplates = sheetTemplates
        }
    }

    /// The sheet template creation gives `sheet`: its own `template`, else the first included further template whose `usedBy`
    /// holds the sheet's kind (case-insensitive; the root counts as `top`), else the default.
    public func sheetTemplate(for sheet: Sheet) -> String? {
        let kind = (sheet.kind ?? (sheet.role == .root ? "top" : nil))?.lowercased()
        return sheet.template ?? kind.flatMap { kind in schematic.sheetTemplates?.first { $0.include && $0.usedBy.contains { $0.lowercased() == kind } }?.path } ?? schematic.sheetTemplate
    }
    public struct Link: Codable, Sendable, Equatable {
        public var path: String
        /// v2: a library inside the template is copied (default), any other is linked (v1 behaviour); stored only.
        public var mode: Mode?
        public enum Mode: String, Codable, Sendable { case link, copy }
        public init(path: String, mode: Mode? = nil) { self.path = path; self.mode = mode }
    }
    public struct Library: Codable, Sendable, Equatable {
        public var links: [Link]
        public var createLocalLibrary: Bool
    }
    /// A file the created project may receive. List order is meaningful (rules: priority, first wins).
    public struct Resource: Codable, Sendable, Equatable {
        public var path: String
        public var include: Bool
        public var isDefault: Bool?
        /// v2 provenance tags (the fab and the profile the file was made for).
        public var fab: String?, profile: String?
        public init(path: String, include: Bool = true, isDefault: Bool? = nil, fab: String? = nil, profile: String? = nil) {
            self.path = path; self.include = include; self.isDefault = isDefault; self.fab = fab; self.profile = profile
        }
        private enum CodingKeys: String, CodingKey { case path, include, isDefault = "default", fab, profile }
    }

    public var format: String
    public var version: Int
    public var name: String
    public var revision: Int
    public var description: String
    public var schematic: Schematic
    public var library: Library
    public var stackups: [Resource]
    public var boards: [Resource]
    /// The via templates: a native `.PvLib` (owner 2026-11-23; an older template's `vias.json` is converted at its first via edit).
    public var vias: String?
    /// Swiftium-only via values the `.PvLib` has no field for (`ViaSettings`).
    public var viaSettings: ViaSettings?
    public var rules: [Resource]
    public var outputs: [Resource]
    /// v2: the template-wide length unit (`mm` or `mil`) its pages show and its generated boards display; nil (absent) reads as mm.
    public var unit: LengthUnit?
    /// Set only in a built-in template folder (`ensureBuiltIns`): the mark makes it read-only and tells the regeneration which revision it is.
    public var builtIn: BuiltInMark?
    public struct BuiltInMark: Codable, Sendable, Equatable { public var name: String, revision: Int }
    public var isBuiltIn: Bool { builtIn != nil }

    public struct Failure: Error, LocalizedError, CustomStringConvertible, Sendable {
        public let message: String
        public var description: String { message }
        public var errorDescription: String? { message }
    }

    /// One referenced file, in the template's resource categories.
    public enum Category: String, Codable, Sendable, CaseIterable { case sheetTemplate, library, stackups, boards, vias, rules, outputs }
    public struct Entry: Codable, Sendable, Hashable {
        public var category: Category
        public var path: String
        public var include: Bool
        public var isDefault: Bool
    }
    public var entries: [Entry] {
        var rows: [Entry] = []
        var templates = schematic.sheetTemplate.map { [($0, true)] } ?? []
        for use in schematic.sheetTemplates ?? [] where !templates.contains(where: { $0.0 == use.path }) { templates.append((use.path, use.include)) }
        for path in schematic.sheets.compactMap(\.template) where !templates.contains(where: { $0.0 == path }) { templates.append((path, true)) }
        rows += templates.map { Entry(category: .sheetTemplate, path: $0.0, include: $0.1, isDefault: $0.0 == schematic.sheetTemplate) }
        rows += library.links.map { Entry(category: .library, path: $0.path, include: true, isDefault: false) }
        for (category, list) in [(Category.stackups, stackups), (.boards, boards)] {
            rows += list.map { Entry(category: category, path: $0.path, include: $0.include, isDefault: $0.isDefault == true) }
        }
        if let vias { rows.append(Entry(category: .vias, path: vias, include: true, isDefault: false)) }
        for (category, list) in [(Category.rules, rules), (.outputs, outputs)] {
            rows += list.map { Entry(category: category, path: $0.path, include: $0.include, isDefault: $0.isDefault == true) }
        }
        return rows
    }

    public struct Issue: Codable, Sendable, Equatable {
        public enum Severity: String, Codable, Sendable { case error, warning, info }
        public var severity: Severity
        /// The referenced path the issue is about, nil for structural issues.
        public var path: String?
        public var message: String
        /// The referenced file is missing, resolves outside the folder, or is unreadable or not a regular file (`check`'s
        /// first checks): a caller must not open it.
        public var isFileAccess: Bool { severity == .error && ["Missing: ", "Resolves outside the template folder: ", "Unreadable: "].contains { message.hasPrefix($0) } }
    }

    /// The generated starter: one root sheet, A4, a local library, no other resources (later phases add generated files).
    public static func starter(named name: String = "Starter") -> ProjectTemplate {
        ProjectTemplate(format: formatName, version: currentVersion, name: name, revision: 1, description: "",
                        schematic: .init(sheetTemplate: nil, sheetSize: .a4, sheets: [.init(name: "Top", role: .root)]),
                        library: .init(links: [], createLocalLibrary: true), stackups: [], boards: [], vias: nil, rules: [], outputs: [])
    }

    public static func decode(_ data: Data) throws -> ProjectTemplate {
        struct Header: Decodable { var format: String?; var version: Int? }
        let header: Header
        do { header = try JSONDecoder().decode(Header.self, from: data) } catch { throw Failure(message: "template.json is not a JSON object: \(error)") }
        guard header.format == formatName else { throw Failure(message: "Not a Swiftium project template (format \(header.format.map { "\"\($0)\"" } ?? "missing"))") }
        guard let version = header.version, version >= 1 else { throw Failure(message: "Project template version is missing or invalid") }
        guard version <= currentVersion else { throw Failure(message: "Project template version \(version) is newer than this Swiftium supports (\(currentVersion))") }
        let template: ProjectTemplate
        do { template = try JSONDecoder().decode(ProjectTemplate.self, from: data) } catch { throw Failure(message: "Malformed template.json: \(error)") }
        for entry in template.entries where !template.isLinked(entry) { try checkPath(entry.path) }
        for path in template.schematic.sheets.compactMap(\.content) + [template.schematic.titleBlock?.logo].compactMap({ $0 }) { try checkPath(path) }
        return template
    }

    /// The one place an absolute path is allowed: a `library.links[]` entry in `link` mode (the file stays where it is, never read or copied here).
    func isLinked(_ entry: Entry) -> Bool {
        entry.category == .library && entry.path.hasPrefix("/") && !entry.path.contains("\0")
            && library.links.contains { $0.mode == .link && $0.path == entry.path }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self) + Data("\n".utf8)
    }

    public static func load(from folder: URL) throws -> ProjectTemplate { try decode(manifestData(in: folder)) }

    static func manifestData(in folder: URL) throws -> Data {
        let manifest = folder.appending(path: manifestName)
        let size = (try? manifest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= 1 << 20 else { throw Failure(message: "template.json is larger than 1 MiB") }
        do { return try Data(contentsOf: manifest) } catch { throw Failure(message: "Cannot read \(manifestName) in \(folder.lastPathComponent): \(error.localizedDescription)") }
    }

    /// Trust boundary: relative, forward slashes, no `.`/`..`/empty components, so a manifest never names a file outside.
    static func checkPath(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0"),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw Failure(message: "Template path \"\(path)\" must be relative, use forward slashes and stay inside the template folder")
        }
    }

    public static func check(folder: URL) async -> [Issue] {
        do { return try await load(from: folder).check(in: folder) }
        catch { return [Issue(severity: .error, path: manifestName, message: "\(error)")] }
    }

    /// Referenced files (found, readable, inside the folder after symlinks), defaults, sheets and library links. A DbLib is
    /// parsed but never connected: its connection is reported as not checked.
    public func check(in folder: URL) async -> [Issue] {
        var issues: [Issue] = []
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        var seen = Set<String>()
        // Sheet content files (v2) are checked like any referenced file; they have no category.
        let files: [(path: String, category: Category?)] = entries.map { ($0.path, $0.category) } + schematic.sheets.compactMap(\.content).map { ($0, nil) }
        for entry in files where seen.insert(entry.path).inserted {
            if let category = entry.category, isLinked(.init(category: category, path: entry.path, include: true, isDefault: false)) {
                let found = FileManager.default.fileExists(atPath: entry.path)
                issues.append(.init(severity: found ? .info : .error, path: entry.path, message: found ? "Library linked: \(entry.path)" : "Missing linked file: \(entry.path)")); continue
            }
            let url = folder.appending(path: entry.path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                issues.append(.init(severity: .error, path: entry.path, message: "Missing: \(entry.path)")); continue
            }
            guard url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root) else {
                issues.append(.init(severity: .error, path: entry.path, message: "Resolves outside the template folder: \(entry.path)")); continue
            }
            guard FileManager.default.isReadableFile(atPath: url.path), (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                issues.append(.init(severity: .error, path: entry.path, message: "Unreadable: \(entry.path)")); continue
            }
            guard entry.category == .library else { continue }
            if url.pathExtension.lowercased() == "dblib" {
                do {
                    _ = try await DatabaseLibrary.definition(at: url)
                    issues.append(.init(severity: .info, path: entry.path, message: "Database library found; connection not checked: \(entry.path)"))
                } catch { issues.append(.init(severity: .error, path: entry.path, message: "Unreadable database library \(entry.path): \(error)")) }
            } else { issues.append(.init(severity: .info, path: entry.path, message: "Library found: \(entry.path)")) }
        }
        // Independent of the per-path loop: the same path may also be listed in another category.
        if let path = vias, !issues.contains(where: { $0.path == path && $0.isFileAccess }) { issues += ViaTemplateFile.issues(reading: folder.appending(path: path), path: path, settings: viaSettings) }
        for (label, list) in [("stackup", stackups), ("board", boards), ("rules", rules), ("outputs", outputs)] {
            if list.filter({ $0.isDefault == true }).count > 1 { issues.append(.init(severity: .error, message: "More than one default \(label)")) }
            for resource in list where resource.isDefault == true && !resource.include {
                issues.append(.init(severity: .error, path: resource.path, message: "Default \(label) is not included: \(resource.path)"))
            }
        }
        var names = Set<String>()
        for sheet in schematic.sheets {
            let name = sheet.name.trimmingCharacters(in: .whitespaces)
            if name.isEmpty { issues.append(.init(severity: .error, message: "A default sheet has no name")) }
            else if name.contains(where: { "/\\:".contains($0) || $0.isNewline }) { issues.append(.init(severity: .error, message: "Sheet name cannot contain path separators: \(name)")) }
            else if !names.insert(name.lowercased()).inserted { issues.append(.init(severity: .error, message: "Duplicate sheet name: \(name)")) }
        }
        if schematic.sheets.first?.role != .root || schematic.sheets.filter({ $0.role == .root }).count != 1 {
            issues.append(.init(severity: .error, message: "The root sheet must be exactly the first default sheet"))
        }
        return issues
    }

    /// Writes the starter template into a new `.PrjTpl` folder (staged beside it, published exclusively).
    public static func writeStarter(to destination: URL) throws {
        try publish(to: destination) { stage in
            try SafeWrite.write(try starter().encoded(), to: stage.appending(path: manifestName), replacing: false)
        }
    }

    /// Sets the template-wide unit through the raw manifest (unknown keys kept; refused on a built-in like every edit).
    public static func setUnit(_ unit: LengthUnit, in folder: URL) throws {
        try editManifest(in: folder) { object in
            object["unit"] = unit.rawValue
            object["version"] = currentVersion
        }
    }

    /// Copies a template folder; the copy's name becomes the destination's base name. Only `name` changes in the manifest:
    /// keys this version does not model are kept.
    public static func duplicate(from source: URL, to destination: URL) throws {
        _ = try load(from: source)
        guard !(destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path + "/")
                .hasPrefix(source.resolvingSymlinksInPath().standardizedFileURL.path + "/") else {
            throw Failure(message: "Choose a destination outside the template folder")
        }
        try publish(to: destination) { stage in
            try FileManager.default.removeItem(at: stage)
            try FileManager.default.copyItem(at: source, to: stage)
            let manifest = stage.appending(path: manifestName)
            guard var object = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any] else { throw Failure(message: "template.json is not a JSON object") }
            object["name"] = destination.deletingPathExtension().lastPathComponent
            object["builtIn"] = nil
            try SafeWrite.write(try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8), to: manifest)
        }
    }

    private static func publish(to destination: URL, fill: (URL) throws -> Void) throws {
        guard destination.pathExtension.lowercased() == "prjtpl" else { throw Failure(message: "Template folder name must end in .PrjTpl") }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw Failure(message: "\(destination.lastPathComponent) already exists") }
        let stage = destination.deletingLastPathComponent().appending(path: ".swiftium-template-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: stage) }
        try fill(stage)
        _ = try load(from: stage)
        try SafeWrite.publishDirectory(stage, to: destination)
    }
}

/// template.json `unit`: the raw values `mil` and `mm`.
extension LengthUnit: Codable {}
