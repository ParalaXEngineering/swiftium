import AltiumFormats
import Foundation
import SwiftiumFileIO
import SwiftiumModel

/// Edits of a template's default sheet list (template.json v2). Like the stackup edits they change the raw manifest object
/// (unknown keys are kept) and write version 2. The first sheet is the root: kind `top`, never moved, removed or re-kinded.
extension ProjectTemplate {
    /// Adds a sheet (default role `function`; kind `mechanical` and `harness` map to their roles) at `index` (1 or more; nil appends).
    /// `content` is a `.SchDoc` copied to `Sheets/<name>.SchDoc` inside the template.
    public static func addSheet(name: String, kind: String? = nil, size: SchematicSheetSize? = nil, template: String? = nil, content: URL? = nil,
                                at index: Int? = nil, in folder: URL) async throws {
        try checkWritable(in: folder)
        try checkName(name, "Sheet name")
        try checkKind(kind)
        if let template { try checkPath(template) }
        let original = try manifestData(in: folder)
        let path = content == nil ? nil : "Sheets/\(name).SchDoc"
        let bytes = try content.map { try sheetBytes($0) }
        if let path, let bytes { try writeSheet(bytes, to: path, in: folder, replacing: false) }
        do {
            try editManifest(in: folder, reading: original) { object in
                try editSheets(&object) { sheets in
                    try requireNew(name, in: sheets)
                    let at = index ?? sheets.count
                    guard (1...sheets.count).contains(at) else { throw Failure(message: "Sheet position must be 1 to \(sheets.count) (0 is the root sheet)") }
                    var sheet: [String: Any] = ["name": name, "role": role(forKind: kind).rawValue]
                    sheet["kind"] = kind; sheet["size"] = size?.rawValue; sheet["template"] = template; sheet["content"] = path
                    sheets.insert(sheet, at: at)
                }
            }
        } catch {
            if let path { try? FileManager.default.removeItem(at: folder.appending(path: path)) }
            throw error
        }
    }

    /// The root sheet cannot be removed. ponytail: a copied content file stays in the template (an orphan), clean it by hand.
    public static func removeSheet(_ name: String, in folder: URL) throws {
        try editNamed(name, in: folder, root: false) { sheets, i in sheets.remove(at: i) }
    }

    /// Indices count the root as 0: neither index may be 0.
    public static func moveSheet(from: Int, to: Int, in folder: URL) throws {
        try editManifest(in: folder) { object in
            try editSheets(&object) { sheets in
                guard (1..<sheets.count).contains(from), (1..<sheets.count).contains(to) else { throw Failure(message: "Sheet positions must be 1 to \(sheets.count - 1) (0 is the root sheet)") }
                sheets.insert(sheets.remove(at: from), at: to)
            }
        }
    }

    /// Content at the default path `Sheets/<old>.SchDoc` moves to `Sheets/<new>.SchDoc` (refused if that exists or another
    /// sheet names it). ponytail: a case-only rename keeps the file name (case-insensitive volumes).
    public static func renameSheet(_ name: String, to new: String, in folder: URL) throws {
        try checkName(new, "Sheet name")
        var moved: (from: URL, to: URL)?
        do {
            try editNamed(name, in: folder, root: true) { sheets, i in
                let old = sheets[i]["name"] as? String ?? name
                if new.lowercased() != old.lowercased() {
                    try requireNew(new, in: sheets)
                    if sheets[i]["content"] as? String == "Sheets/\(old).SchDoc" {
                        let path = "Sheets/\(new).SchDoc", from = folder.appending(path: "Sheets/\(old).SchDoc"), to = folder.appending(path: path)
                        try requireFreeContent(path, in: sheets, except: i)
                        guard !FileManager.default.fileExists(atPath: to.path) else { throw Failure(message: "\(path) already exists in the template") }
                        if FileManager.default.fileExists(atPath: from.path) { try FileManager.default.moveItem(at: from, to: to); moved = (from, to) }
                        sheets[i]["content"] = path
                    }
                }
                sheets[i]["name"] = new
            }
        } catch {
            if let moved { try? FileManager.default.moveItem(at: moved.to, to: moved.from) }
            throw error
        }
    }

    /// Nil clears the kind. The root stays `top`.
    public static func setSheetKind(_ name: String, _ kind: String?, in folder: URL) throws {
        try checkKind(kind)
        try editNamed(name, in: folder, root: false) { sheets, i in sheets[i]["kind"] = kind }
    }

    public static func setSheetSize(_ name: String, _ size: SchematicSheetSize?, in folder: URL) throws {
        try editNamed(name, in: folder, root: true) { sheets, i in sheets[i]["size"] = size?.rawValue }
    }

    /// A per-sheet sheet template (manifest path); nil uses the schematic's.
    public static func setSheetTemplate(_ name: String, _ template: String?, in folder: URL) throws {
        try checkWritable(in: folder)
        if let template { try checkPath(template) }
        try editNamed(name, in: folder, root: true) { sheets, i in sheets[i]["template"] = template }
    }

    /// Copies `file` to `Sheets/<stored name>.SchDoc` (replacing an earlier copy, refused if another sheet uses that file); nil
    /// makes the sheet empty again (the file stays). ponytail: the file is written before the manifest commit, so a refused
    /// manifest edit leaves the new bytes in place.
    public static func setSheetContent(_ name: String, _ file: URL?, in folder: URL) throws {
        try checkWritable(in: folder)
        let bytes = try file.map { try sheetBytes($0) }
        try editNamed(name, in: folder, root: true) { sheets, i in
            guard let bytes else { sheets[i]["content"] = nil; return }
            let path = "Sheets/\(sheets[i]["name"] as? String ?? name).SchDoc"
            try requireFreeContent(path, in: sheets, except: i)
            try writeSheet(bytes, to: path, in: folder, replacing: true)
            sheets[i]["content"] = path
        }
    }

    /// A kind is free text without `|` or NUL (it becomes a sheet parameter); `top` belongs to the root alone.
    private static func checkKind(_ kind: String?) throws {
        guard let kind else { return }
        guard !kind.isEmpty, !kind.contains("|"), !kind.contains("\0") else { throw Failure(message: "Sheet kind \"\(kind)\" must not be empty or contain | or NUL") }
        guard kind.lowercased() != "top" else { throw Failure(message: "Only the root sheet has kind top") }
    }

    private static func requireFreeContent(_ path: String, in sheets: [[String: Any]], except i: Int) throws {
        guard !sheets.indices.contains(where: { $0 != i && (sheets[$0]["content"] as? String)?.lowercased() == path.lowercased() }) else {
            throw Failure(message: "\(path) is the content of another sheet")
        }
    }

    /// The sheet as creation would write it, for the Default Sheets preview: its content `.SchDoc` (through the template-folder
    /// containment check) or a new sheet of its size, then its sheet template (`sheetTemplate(for:)`, as creation picks it) applied
    /// with the same `SchematicEdit.template` as `SheetFile.create`. Nothing is written.
    public static func previewSheet(_ sheet: Sheet, in template: ProjectTemplate, folder: URL) throws -> SwiftiumModel.Schematic {
        var document = try sheet.content.map { try SchematicDocument(data: readRegularFile(insideFolder($0, folder), as: $0)) } ?? SchematicDocument.newSheet(size: sheet.size ?? template.schematic.sheetSize)
        if let path = template.sheetTemplate(for: sheet) { document = try SchematicEdit.template(contentsOf: insideFolder(path, folder)).apply(to: document) }
        return document.schematic
    }

    private static func role(forKind kind: String?) -> Role { kind == "mechanical" ? .mechanical : kind == "harness" ? .interfaces : .function }

    private static func sheetBytes(_ file: URL) throws -> Data {
        guard file.pathExtension.lowercased() == "schdoc" else { throw Failure(message: "Sheet content must be a .SchDoc file") }
        let data = try readRegularFile(file, as: file.lastPathComponent)
        do { _ = try SchematicDocument(data: data) } catch { throw Failure(message: "\(file.lastPathComponent) is not a readable SchDoc: \(error)") }
        return data
    }

    private static func writeSheet(_ data: Data, to path: String, in folder: URL, replacing: Bool) throws {
        let url = folder.appending(path: path), root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path + "/").hasPrefix(root) else { throw Failure(message: "Sheets resolves outside the template folder") }
        try SafeWrite.write(data, to: url, replacing: replacing)
    }

    private static func requireNew(_ name: String, in sheets: [[String: Any]]) throws {
        guard !sheets.contains(where: { ($0["name"] as? String)?.lowercased() == name.lowercased() }) else { throw Failure(message: "The template already has a sheet named \(name)") }
    }

    /// Runs `edit` on the sheet called `name` (case-insensitive); `root: false` refuses the first sheet.
    private static func editNamed(_ name: String, in folder: URL, root: Bool, _ edit: (inout [[String: Any]], Int) throws -> Void) throws {
        try editManifest(in: folder) { object in
            try editSheets(&object) { sheets in
                guard let i = sheets.firstIndex(where: { ($0["name"] as? String)?.lowercased() == name.lowercased() }) else { throw Failure(message: "Not a sheet of this template: \(name)") }
                guard root || i > 0 else { throw Failure(message: "The root sheet cannot be removed or given another kind") }
                try edit(&sheets, i)
            }
        }
    }

    /// Hands the raw sheet list to `edit` and writes it back as version 2.
    private static func editSheets(_ object: inout [String: Any], _ edit: (inout [[String: Any]]) throws -> Void) throws {
        guard var schematic = object["schematic"] as? [String: Any], var sheets = schematic["sheets"] as? [[String: Any]] else { throw Failure(message: "template.json has no sheets list") }
        guard !sheets.isEmpty else { throw Failure(message: "template.json has no root sheet") }
        try edit(&sheets)
        schematic["sheets"] = sheets
        object["schematic"] = schematic
        object["version"] = currentVersion
    }
}
