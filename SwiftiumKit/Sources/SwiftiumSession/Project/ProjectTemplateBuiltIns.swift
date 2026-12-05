import Foundation
import SwiftiumFileIO
import SwiftiumModel

extension ProjectTemplate {
    /// The built-in templates (template-workflow plan 3.1): generated into `Application Support/Swiftium/Templates/`,
    /// regenerated when missing or older than `revision`, read-only (manifest key `builtIn`), never listed as user templates.
    /// Empty is the former Starter; an old `Starter.PrjTpl` keeps opening.
    public enum BuiltIn: String, CaseIterable, Sendable {
        case swiftiumDefault = "Swiftium Default", empty = "Empty"
        public var folderName: String { rawValue + ".PrjTpl" }
        /// Bump when the content changes: `ensureBuiltIns` then replaces the folders of older revisions.
        public var revision: Int { self == .swiftiumDefault ? 5 : 2 }
        /// Swiftium Default's output job (`OutputJobText.defaultJob`); created projects receive it as `Default.OutJob`.
        public static let defaultOutputJob = "Outputs/Default.OutJob"
        public var template: ProjectTemplate {
            var template = starter(named: rawValue)
            guard self == .swiftiumDefault else { return template }
            // The reference project's page names and order (the root, the design page [1], then the fixed pages); every fixed page
            // carries generated content (`Sheets/<name>.SchDoc`).
            template.schematic.sheets = [("TOP", Role.root, "top"), ("MAIN", .function, nil), ("COVER", .function, "cover"), ("BLOC", .function, "block"),
                                         ("HARNESS", .interfaces, "harness"), ("MECHANICAL", .mechanical, "mechanical"), ("REVISION", .function, "revision"),
                                         ("CLASSES", .function, "classes")]
                .map { name, role, kind in Sheet(name: name, role: role, kind: kind, content: kind == nil ? nil : "Sheets/\(name).SchDoc") }
            template.outputs = [Resource(path: Self.defaultOutputJob)]
            return template
        }
    }

    /// Writes the generated content of `template`'s sheets that name a `content` file into `folder`.
    private static func writeSheetContent(of template: ProjectTemplate, in folder: URL) throws {
        let pages = sheetFileNames(template.schematic.sheets)
        for sheet in template.schematic.sheets {
            guard let kind = sheet.kind, let path = sheet.content else { continue }
            let url = folder.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try SafeWrite.write(try SheetContentGenerator.data(kind: kind, pages: pages, size: sheet.size ?? template.schematic.sheetSize), to: url, replacing: false)
        }
    }

    /// Builds a built-in in a new stage beside `parent`'s `destination` (manifest, then for Swiftium Default the sheet template and
    /// the 80x60 board with the Eurocircuits 6C profile), checks it, and marks it `builtIn` last so the read-only guard never
    /// blocks the generator. The caller publishes or deletes the stage.
    private static func stageBuiltIn(_ builtIn: BuiltIn, beside destination: URL) async throws -> URL {
        let stage = destination.deletingLastPathComponent().appending(path: ".swiftium-template-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        do {
            try SafeWrite.write(try builtIn.template.encoded(), to: stage.appending(path: manifestName), replacing: false)
            if builtIn == .swiftiumDefault {
                try writeSheetContent(of: builtIn.template, in: stage)
                let job = stage.appending(path: BuiltIn.defaultOutputJob)
                try FileManager.default.createDirectory(at: job.deletingLastPathComponent(), withIntermediateDirectories: true)
                try SafeWrite.write(try OutputJobText.defaultJob(named: job.lastPathComponent).originalData, to: job, replacing: false)
                try await setSheetTemplate(.generate(SheetTemplateGenerator.Options(company: "", logo: nil)), fileName: builtIn.rawValue, in: stage)
                try await addBoard(BoardGenerator.Options(width: 80, height: 60, cornerRadius: 2, holeDiameter: 3.2, holeInset: 4), named: "80x60",
                                   fab: (try FabProfile.named("eurocircuits-6C", layers: 4), 4, 1.55), to: stage)
                // ponytail: no public "set default board" API yet, so the raw key is set here.
                try editManifest(in: stage) { object in
                    var boards = object["boards"] as? [[String: Any]] ?? []
                    for i in boards.indices { boards[i]["default"] = i == 0 }
                    object["boards"] = boards
                }
            }
            if let issue = await check(folder: stage).first(where: { $0.severity == .error }) { throw Failure(message: "Built-in \(builtIn.rawValue): \(issue.message)") }
            try editManifest(in: stage) { $0["builtIn"] = ["name": builtIn.rawValue, "revision": builtIn.revision] }
            _ = try load(from: stage)
        } catch { try? FileManager.default.removeItem(at: stage); throw error }
        return stage
    }

    /// Writes a built-in into a new `.PrjTpl` folder (staged beside it, published exclusively), as `writeStarter` does.
    public static func writeBuiltIn(_ builtIn: BuiltIn, to destination: URL) async throws {
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw Failure(message: "\(destination.lastPathComponent) already exists") }
        let stage = try await stageBuiltIn(builtIn, beside: destination)
        defer { try? FileManager.default.removeItem(at: stage) }
        try SafeWrite.publishDirectory(stage, to: destination)
    }

    /// Writes every missing built-in into `folder` (created when needed) and replaces one whose `builtIn.revision` is older than
    /// the app's (old folder moved aside, new one published, old one deleted; put back when publishing fails). A folder without the
    /// `builtIn` mark is not ours and is left alone. Another process publishing one meanwhile is fine.
    public static func ensureBuiltIns(in folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for builtIn in BuiltIn.allCases {
            let url = folder.appending(path: builtIn.folderName)
            do {
                if !FileManager.default.fileExists(atPath: url.path) { try await writeBuiltIn(builtIn, to: url) }
                else if let mark = (try? load(from: url))?.builtIn, mark.revision < builtIn.revision { try await replaceBuiltIn(builtIn, at: url) }
            } catch { if !FileManager.default.fileExists(atPath: url.path) { throw error } }
        }
    }

    private static func replaceBuiltIn(_ builtIn: BuiltIn, at url: URL) async throws {
        let stage = try await stageBuiltIn(builtIn, beside: url)
        defer { try? FileManager.default.removeItem(at: stage) }
        let aside = url.deletingLastPathComponent().appending(path: ".swiftium-old-" + UUID().uuidString)
        // Already gone: another window replaced it meanwhile, done.
        do { try FileManager.default.moveItem(at: url, to: aside) } catch { if !FileManager.default.fileExists(atPath: url.path) { return }; throw error }
        do { try SafeWrite.publishDirectory(stage, to: url) }
        catch {
            // The restore fails when another window created the destination meanwhile: then drop the moved-aside copy.
            do { try FileManager.default.moveItem(at: aside, to: url) } catch { try? FileManager.default.removeItem(at: aside) }
            throw error
        }
        try? FileManager.default.removeItem(at: aside)
    }
}
