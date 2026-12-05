import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumFileIO
import SwiftiumModel

/// Edit of a template's schematic sheet template (start-page S4) and the title block helper's manifest keys (S5):
/// `schematic.sheetTemplate` and `schematic.titleBlock`. Like the other edits, the raw `template.json` object is changed
/// (unknown keys kept), the version becomes 2, and a manifest changed since its read is refused.
public enum SheetTemplateSource: Sendable {
    /// Writes `Templates/<fileName>.SchDot` with `SheetTemplateGenerator` and records the helper's settings in `titleBlock`.
    case generate(SheetTemplateGenerator.Options)
    /// Copies a `.SchDot` into `Templates/` (its own name unless `fileName` is given) and clears `titleBlock`.
    case importFile(URL)
}

extension ProjectTemplate {
    /// Nil clears `sheetTemplate` and `titleBlock`; the files stay on disk (as removing a rule or stackup does). Re-generating
    /// the file the manifest's `titleBlock` already owns replaces it; any other existing file is refused. Returns the manifest
    /// path of the sheet template, nil when cleared.
    @discardableResult public static func setSheetTemplate(_ source: SheetTemplateSource?, fileName: String?, in folder: URL) async throws -> String? {
        try checkWritable(in: folder)
        let original = try manifestData(in: folder), template = try decode(original)
        guard let source else {
            try editManifest(in: folder, reading: original) { object in try editSchematic(&object) { $0["sheetTemplate"] = nil; $0["titleBlock"] = nil } }
            return nil
        }
        let name: String
        switch source {
        case .generate: name = fileName ?? "TitleBlock"
        case .importFile(let url): name = fileName ?? url.deletingPathExtension().lastPathComponent
        }
        try checkName(name, "Template file name")
        let path = "Templates/\(name).SchDot", url = try templatesFile(path, in: folder)
        var created: [URL] = []
        var titleBlock: [String: Any]?, sheetSize: SchematicSheetSize?
        do {
            switch source {
            case .generate(let options):
                let replacing = template.schematic.titleBlock != nil && template.schematic.sheetTemplate == path
                guard replacing || !FileManager.default.fileExists(atPath: url.path) else { throw Failure(message: "\(path) already exists") }
                try await SheetTemplateGenerator.write(options, to: url, replacing: replacing)
                if !replacing { created.append(url) }
                sheetSize = options.size
                var block = TitleBlock(company: options.company, fields: options.fields.map(\.rawValue), size: options.size, landscape: options.landscape, font: options.font.rawValue)
                if let logo = options.logo {
                    let logoPath = "Templates/\(name)-logo." + (logo.starts(with: [0xFF, 0xD8]) ? "jpg" : logo.starts(with: [0x42, 0x4D]) ? "bmp" : "png")
                    let logoURL = folder.appending(path: logoPath), existed = FileManager.default.fileExists(atPath: logoURL.path)
                    guard !existed || template.schematic.titleBlock?.logo == logoPath else { throw Failure(message: "\(logoPath) already exists") }
                    try SafeWrite.write(logo, to: logoURL, replacing: existed)
                    if !existed { created.append(logoURL) }
                    block.logo = logoPath
                }
                titleBlock = try JSONSerialization.jsonObject(with: JSONEncoder().encode(block)) as? [String: Any]
            case .importFile(let picked):
                if try copySchDot(picked, to: url, as: path) { created.append(url) }
            }
            try editManifest(in: folder, reading: original) { object in
                try editSchematic(&object) {
                    $0["sheetTemplate"] = path; $0["titleBlock"] = titleBlock; if let size = sheetSize { $0["sheetSize"] = size.rawValue }
                    editUses(&$0) { $0.removeAll { $0["path"] as? String == path } }
                }
            }
        } catch {
            // Only files this call created.
            for file in created { try? FileManager.default.removeItem(at: file) }
            throw error
        }
        return path
    }

    /// What the Sheet Template page shows for one sheet template; plain values, computed off the main actor by `readSheetTemplates`.
    public struct SheetTemplateReport: Sendable {
        public var path: String
        /// Generated: the default while the manifest has a `titleBlock` (the helper's file); otherwise imported.
        public var generated: Bool
        /// The default (`schematic.sheetTemplate`); otherwise a further one (`schematic.sheetTemplates`) or one only a sheet names.
        public var isDefault: Bool
        /// A further sheet template's `usedBy` kinds and `include`.
        public var kinds: [String] = [], include = true
        /// The file as a sheet (the page draws it, linked images loaded beside it); nil with `error` when it was not read.
        public var sheet: SwiftiumModel.Schematic?
        public var size: SchematicSheetSize?
        /// The `=Name` special strings its labels hold, in drawing order, without repeats.
        public var fields: [String] = []
        /// An embedded image (the helper's logo).
        public var hasLogo = false
        /// Linked (not embedded) images by stored name, and those not found beside the file (`linkedImages(of:beside:)`).
        public var linkedImages: [String] = [], missingImages: [String] = []
        /// The fonts its labels use, first use first, e.g. "Times New Roman 10 / 10 bold / 15 bold" (a name equal to the previous font's is left out).
        public var fonts = ""
        public var error: String?
        /// Default sheets creation gives it (`ProjectTemplate.sheetTemplate(for:)`).
        public var usedBy: Int
    }

    /// One report per `.sheetTemplate` entry: the default first, then the further ones, then those only a sheet names. A file the
    /// check reports missing, unreadable or outside the folder is not read.
    public static func readSheetTemplates(_ template: ProjectTemplate, issues: [Issue], in folder: URL) -> [SheetTemplateReport] {
        template.entries.filter { $0.category == .sheetTemplate }.map { entry in
            let path = entry.path, use = template.schematic.sheetTemplates?.first { $0.path == path }
            var report = SheetTemplateReport(path: path, generated: entry.isDefault && template.schematic.titleBlock != nil, isDefault: entry.isDefault,
                                             kinds: use?.usedBy ?? [], include: entry.include,
                                             usedBy: template.schematic.sheets.filter { template.sheetTemplate(for: $0) == path }.count)
            if let issue = issues.first(where: { $0.path == path && $0.isFileAccess }) { report.error = issue.message; return report }
            do {
                let file = try insideFolder(path, folder), sheet = try SchematicDocument(contentsOf: file).schematic
                report.sheet = sheet
                report.hasLogo = !sheet.embeddedImages.isEmpty
                let linked = linkedImages(of: sheet, beside: file)
                report.linkedImages = linked.map(\.name); report.missingImages = linked.filter { $0.url == nil }.map(\.name)
                let root = sheet.drawingOrder.first.flatMap { sheet.nodes[$0] }
                if let style = root?.properties["SHEETSTYLE"].flatMap(Int.init), SchematicSheetSize.allCases.indices.contains(style) {
                    report.size = SchematicSheetSize.allCases[style]
                }
                var used: [SchematicFont] = []
                for id in sheet.drawingOrder {
                    guard let node = sheet.nodes[id], node.record == .label, case let .text(text) = node.content else { continue }
                    if text.hasPrefix("="), !report.fields.contains(text) { report.fields.append(text) }
                    if case let .sheet(_, _, table)? = root?.content, table.indices.contains(node.font - 1), !used.contains(table[node.font - 1]) { used.append(table[node.font - 1]) }
                }
                report.fonts = used.indices.map { i in
                    let font = used[i]
                    return [i > 0 && used[i - 1].name == font.name ? nil : font.name, String(format: "%g", font.size), font.bold ? "bold" : nil, font.italic ? "italic" : nil]
                        .compactMap { $0 }.joined(separator: " ")
                }.joined(separator: " / ")
            } catch { report.error = String(describing: error) }
            return report
        }
    }

    /// A sheet's linked (not embedded) images: the stored name and the file it resolves to beside `file` as the sheet reader
    /// resolves it (`SchematicLinkedImages.resolve`: the relative path, else the base name), nil when missing.
    static func linkedImages(of sheet: SwiftiumModel.Schematic, beside file: URL) -> [(name: String, url: URL?)] {
        let folder = file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        var seen = Set<String>()
        return sheet.drawingOrder.compactMap { id in
            guard let node = sheet.nodes[id], node.record == .image, !["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""),
                  let name = node.properties["FILENAME"], seen.insert(name).inserted else { return nil }
            return (name, try? SchematicLinkedImages.resolve(name, relativeTo: folder))
        }
    }

    /// Adds a further sheet template (`usedBy` empty): `picked` (a `.SchDot`) is copied to `Templates/<its name>` as `.importFile` does.
    @discardableResult public static func addSheetTemplate(importing picked: URL, in folder: URL) throws -> String {
        try checkWritable(in: folder)
        let original = try manifestData(in: folder), name = picked.deletingPathExtension().lastPathComponent
        try checkName(name, "Template file name")
        let path = "Templates/\(name).SchDot", url = try templatesFile(path, in: folder)
        let created = try copySchDot(picked, to: url, as: path)
        do { try addUse(path, in: folder, reading: original) } catch { if created { try? FileManager.default.removeItem(at: url) }; throw error }
        return path
    }

    /// Copies one of the template's sheet templates to `Templates/<name> copy.SchDot` (`copy 2`, `copy 3`... when taken) and adds
    /// the copy as a further sheet template: not the default, no kinds. Returns its manifest path.
    @discardableResult public static func duplicateSheetTemplate(_ path: String, in folder: URL) throws -> String {
        try checkWritable(in: folder)
        let original = try manifestData(in: folder), template = try decode(original)
        guard template.entries.contains(where: { $0.category == .sheetTemplate && $0.path == path }) else { throw Failure(message: "Not a sheet template of this template: \(path)") }
        let data = try readRegularFile(insideFolder(path, folder), as: path)
        let base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension, taken = Set(template.entries.map { $0.path.lowercased() })
        var copy = "Templates/\(base) copy.SchDot", number = 1
        while taken.contains(copy.lowercased()) || FileManager.default.fileExists(atPath: folder.appending(path: copy).path) { number += 1; copy = "Templates/\(base) copy \(number).SchDot" }
        let url = try templatesFile(copy, in: folder)
        try SafeWrite.write(data, to: url, replacing: false)
        do { try addUse(copy, in: folder, reading: original) } catch { try? FileManager.default.removeItem(at: url); throw error }
        return copy
    }

    /// A further sheet template's kinds (`usedBy`) and `include`; nil keeps the stored value. Kinds are free text without `|` or NUL.
    public static func setSheetTemplateUse(_ path: String, usedBy: [String]?, include: Bool?, in folder: URL) throws {
        for kind in usedBy ?? [] where kind.isEmpty || kind.contains("|") || kind.contains("\0") { throw Failure(message: "Sheet kind \"\(kind)\" must not be empty or contain | or NUL") }
        try editUse(path, in: folder) { uses, i in
            if let usedBy { uses[i]["usedBy"] = usedBy }
            if let include { uses[i]["include"] = include }
        }
    }

    /// Removes a further sheet template; its file stays, as the default's removal (`setSheetTemplate(nil, ...)`) leaves it.
    public static func removeSheetTemplate(_ path: String, in folder: URL) throws { try editUse(path, in: folder) { uses, i in uses.remove(at: i) } }

    /// Locate for a missing linked image: copies `picked` beside the sheet template at `path` under the image's base name, where
    /// the sheet reader and creation find it; the `.SchDot` is not rewritten (the link stays a link). Refused when it is not missing.
    public static func locateLinkedImage(_ name: String, for path: String, from picked: URL, in folder: URL) throws {
        try checkWritable(in: folder)
        let file = try insideFolder(path, folder), sheet = try SchematicDocument(data: readRegularFile(file, as: path)).schematic
        guard let image = linkedImages(of: sheet, beside: file).first(where: { $0.name == name }) else { throw Failure(message: "\(path) links no image \(name)") }
        guard image.url == nil else { throw Failure(message: "\(name) is not missing") }
        let base = String(name.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last ?? "")
        try checkName(base, "Image file name")
        // The sheet reader's limits for a linked image; the size is checked before the file is read.
        guard ((try? picked.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) <= 16 << 20 else { throw Failure(message: "\(picked.lastPathComponent) is larger than 16 MB") }
        let data = try readRegularFile(picked, as: picked.lastPathComponent)
        guard data.count <= 16 << 20 else { throw Failure(message: "\(picked.lastPathComponent) is larger than 16 MB") }
        do { _ = try SceneImagePixels.shared(encoded: data, byteBudget: 64 << 20) } catch { throw Failure(message: "\(picked.lastPathComponent) is not a readable image: \(error)") }
        try SafeWrite.write(data, to: file.deletingLastPathComponent().appending(path: base), replacing: false)
    }

    /// `path` inside the template folder after symlinks, or refused.
    static func insideFolder(_ path: String, _ folder: URL) throws -> URL {
        let resolved = folder.appending(path: path).resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(folder.resolvingSymlinksInPath().standardizedFileURL.path + "/") else { throw Failure(message: "Resolves outside the template folder: \(path)") }
        return resolved
    }

    /// The URL of `Templates/<file>`, its folder created and checked inside the template folder.
    private static func templatesFile(_ path: String, in folder: URL) throws -> URL {
        let url = folder.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path + "/").hasPrefix(folder.resolvingSymlinksInPath().standardizedFileURL.path + "/") else {
            throw Failure(message: "Templates resolves outside the template folder")
        }
        return url
    }

    /// Copies a picked `.SchDot` (must parse) to `url`; the same bytes already there are accepted, others refused. True when it wrote the file.
    private static func copySchDot(_ picked: URL, to url: URL, as path: String) throws -> Bool {
        guard picked.pathExtension.lowercased() == "schdot" else { throw Failure(message: "A sheet template must be a .SchDot file") }
        let data = try readRegularFile(picked, as: picked.lastPathComponent)
        _ = try SchematicDocument(data: data)
        if FileManager.default.fileExists(atPath: url.path) {
            guard try readRegularFile(url, as: path) == data else { throw Failure(message: "\(path) already exists with other content") }
            return false
        }
        try SafeWrite.write(data, to: url, replacing: false)
        return true
    }

    private static func addUse(_ path: String, in folder: URL, reading original: Data) throws {
        try editManifest(in: folder, reading: original) { object in
            try editSchematic(&object) { schematic in
                guard (schematic["sheetTemplate"] as? String)?.lowercased() != path.lowercased() else { throw Failure(message: "\(path) is already the default sheet template") }
                try editUses(&schematic) { uses in
                    guard !uses.contains(where: { ($0["path"] as? String)?.lowercased() == path.lowercased() }) else { throw Failure(message: "\(path) is already a sheet template of this template") }
                    uses.append(["path": path, "include": true, "usedBy": [String]()])
                }
            }
        }
    }

    private static func editUse(_ path: String, in folder: URL, _ edit: (inout [[String: Any]], Int) throws -> Void) throws {
        try editManifest(in: folder) { object in
            try editSchematic(&object) { schematic in
                try editUses(&schematic) { uses in
                    guard let i = uses.firstIndex(where: { $0["path"] as? String == path }) else { throw Failure(message: "Not a further sheet template of this template: \(path)") }
                    try edit(&uses, i)
                }
            }
        }
    }

    /// The raw `sheetTemplates` list; an empty one is removed, so a single-template manifest keeps its form.
    private static func editUses(_ schematic: inout [String: Any], _ edit: (inout [[String: Any]]) throws -> Void) rethrows {
        var uses = schematic["sheetTemplates"] as? [[String: Any]] ?? []
        try edit(&uses)
        schematic["sheetTemplates"] = uses.isEmpty ? nil : uses
    }

    private static func editSchematic(_ object: inout [String: Any], _ edit: (inout [String: Any]) throws -> Void) throws {
        guard var schematic = object["schematic"] as? [String: Any] else { throw Failure(message: "template.json has no schematic") }
        try edit(&schematic)
        object["schematic"] = schematic
        object["version"] = currentVersion
    }
}
