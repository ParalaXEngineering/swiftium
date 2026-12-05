import AltiumFormats
import Foundation
import SwiftiumFileIO
import SwiftiumModel

/// Import from a project (start-page plan 3.6): derives a template from an existing `.PrjPcb`. `importPlan` only reads;
/// `importProject` writes a new `<name>.PrjTpl` all or nothing (staged beside it, checked, published exclusively).
extension ProjectTemplate {
    public struct ImportPlan: Sendable, Equatable, Codable {
        public struct ImportSheet: Sendable, Equatable, Codable {
            /// The template's sheet name: the project's file name without `.SchDoc`, kept as typed (`[A] COVER`).
            public var name: String
            public var kind: String?
            public var size: SchematicSheetSize
            /// The sheet record's `TEMPLATEFILENAME` basename, nil when the sheet has none.
            public var templateFile: String?
            /// Default for "copy the content": lettered structure sheets yes, numbered functional sheets no.
            public var content: Bool
            public var url: URL
        }
        public struct ImportLibrary: Sendable, Equatable, Codable {
            public var path: String
            /// The file where the project's reference resolves; nil = not found.
            public var url: URL?
        }
        public var project: URL
        public var sheets: [ImportSheet]
        /// The `.SchDot` named by the sheets, found beside the project; nil with `sheetTemplateName` set = not found.
        public var sheetTemplate: URL?
        public var sheetTemplateName: String?
        /// The first PcbDoc of the project: the stackup and the rules are taken from it (the board itself is not copied).
        public var board: URL?
        public var outJobs: [URL]
        public var libraries: [ImportLibrary]
        /// What the import cannot do, in words (a missing sheet, sheet template or library).
        public var notes: [String]
    }

    /// Pure read: no file is written. Sheets keep the project's order.
    public static func importPlan(from prjPcb: URL) throws -> ImportPlan {
        guard prjPcb.pathExtension.lowercased() == "prjpcb" else { throw Failure(message: "Choose a .PrjPcb project") }
        let folder = prjPcb.deletingLastPathComponent(), project = try ProjectDocument(contentsOf: prjPcb)
        var plan = ImportPlan(project: prjPcb, sheets: [], outJobs: [], libraries: [], notes: [])
        var sheetFolders: [URL] = []
        for reference in project.resolveDocuments(relativeTo: folder) {
            let found = reference.status == .found || reference.status == .ambiguous ? reference.candidates.first.map { URL(filePath: $0) } : nil
            switch reference.kind {
            case "schdoc":
                guard let found else { plan.notes.append("Sheet not found: \(reference.path)"); continue }
                let name = found.deletingPathExtension().lastPathComponent, record = try sheetRecord(found)
                let root = plan.sheets.isEmpty
                plan.sheets.append(.init(name: name, kind: root ? "top" : guessKind(name), size: record.size, templateFile: record.template,
                                         content: !root && name.range(of: #"^\[[A-Za-z]\]"#, options: .regularExpression) != nil, url: found))
                sheetFolders.append(found.deletingLastPathComponent())
            case "pcbdoc": if plan.board == nil { plan.board = found }
            case "outjob": if let found { plan.outJobs.append(found) }
            case "schlib", "pcblib", "intlib", "dblib":
                plan.libraries.append(.init(path: reference.path, url: found))
                if found == nil { plan.notes.append("Library not found: \(reference.path)") }
            default: break
            }
        }
        guard !plan.sheets.isEmpty else { throw Failure(message: "\(prjPcb.lastPathComponent) lists no readable sheet") }
        plan.sheetTemplateName = plan.sheets.compactMap(\.templateFile).first
        if let name = plan.sheetTemplateName {
            // Beside the project, in the sheets' folders or in a Templates folder next to them.
            for directory in ([folder] + sheetFolders + [folder.appending(path: "Templates")]) where plan.sheetTemplate == nil {
                plan.sheetTemplate = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
                    .first { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
            }
            if plan.sheetTemplate == nil { plan.notes.append("Sheet template not found: \(name); the template gets none") }
        }
        if plan.board == nil { plan.notes.append("The project has no PcbDoc: no stackup or rules") }
        return plan
    }

    /// Writes `<parent>/<name>.PrjTpl` and returns it. `contentSheets` are sheet names whose `.SchDoc` is copied as content
    /// (components only exist there); every other sheet is created empty. The first sheet is the root.
    @discardableResult public static func importProject(_ plan: ImportPlan, contentSheets: Set<String>, name: String, to parent: URL) async throws -> URL {
        try checkName(name, "Template name")
        let destination = parent.appending(path: name + ".PrjTpl")
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw Failure(message: "\(destination.lastPathComponent) already exists") }
        guard let first = plan.sheets.first else { throw Failure(message: "The plan has no sheet") }
        let names = Set(plan.sheets.map(\.name))
        guard contentSheets.isSubset(of: names) else { throw Failure(message: "Not a sheet of the project: \(contentSheets.subtracting(names).sorted().joined(separator: ", "))") }
        let stage = parent.appending(path: ".swiftium-template-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: stage) }
        func write(_ data: Data, _ path: String) throws {
            let url = stage.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try SafeWrite.write(data, to: url, replacing: false)
        }
        var template = ProjectTemplate.starter(named: name)
        template.description = "Imported from \(plan.project.lastPathComponent)"
        template.schematic.sheetSize = first.size
        if let url = plan.sheetTemplate {
            let data = try readRegularFile(url, as: url.lastPathComponent)
            _ = try SchematicDocument(data: data)
            try checkName(url.lastPathComponent, "Sheet template file name")
            try write(data, "Templates/" + url.lastPathComponent)
            template.schematic.sheetTemplate = "Templates/" + url.lastPathComponent
        }
        template.schematic.sheets = try plan.sheets.enumerated().map { index, sheet in
            try checkName(sheet.name, "Sheet name")
            var entry = Sheet(name: sheet.name, role: index == 0 ? .root : Self.importRole(sheet.kind), kind: sheet.kind, size: sheet.size == first.size ? nil : sheet.size)
            if contentSheets.contains(sheet.name) {
                let data = try readRegularFile(sheet.url, as: sheet.url.lastPathComponent)
                _ = try SchematicDocument(data: data)
                try write(data, "Sheets/\(sheet.name).SchDoc")
                entry.content = "Sheets/\(sheet.name).SchDoc"
            }
            return entry
        }
        if let board = plan.board {
            let base = board.deletingPathExtension().lastPathComponent
            do {
                try await StackupFile.write(try await StackupFile.extract(fromPcbDoc: board), to: stage.appending(path: "Stackups/" + base + ".stackup").creatingParent())
                try await RuleFile.write(try await RuleFile.export(fromPcbDoc: board), to: stage.appending(path: "Rules/" + base + ".RUL").creatingParent())
            } catch { throw Failure(message: "Reading the stackup and rules of \(board.lastPathComponent) failed: \(error)") }
            template.stackups = [.init(path: "Stackups/\(base).stackup", isDefault: true)]
            template.rules = [.init(path: "Rules/\(base).RUL")]
        }
        for job in plan.outJobs {
            try checkName(job.lastPathComponent, "Output job file name")
            try write(try readRegularFile(job, as: job.lastPathComponent), "Outputs/" + job.lastPathComponent)
            template.outputs.append(.init(path: "Outputs/" + job.lastPathComponent))
        }
        template.library.links = plan.libraries.compactMap { $0.url.map { Link(path: $0.standardizedFileURL.path, mode: .link) } }
        try write(try template.encoded(), manifestName)
        _ = try load(from: stage)
        if let issue = await check(folder: stage).first(where: { $0.severity == .error }) { throw Failure(message: "The imported template fails its check: \(issue.message)") }
        try SafeWrite.publishDirectory(stage, to: destination)
        return destination
    }

    /// The kind of a sheet named like the owner's `[A] COVER`: the name after the prefix, when it is a known kind.
    private static func guessKind(_ name: String) -> String? {
        let bare = name.replacingOccurrences(of: #"^\[[^\]]*\]\s*"#, with: "", options: .regularExpression).lowercased()
        return ["cover": "cover", "bloc": "block", "block": "block", "harness": "harness", "mechanical": "mechanical", "revision": "revision", "classes": "classes"][bare]
    }

    private static func importRole(_ kind: String?) -> Role { kind == "mechanical" ? .mechanical : kind == "harness" ? .interfaces : .function }

    /// Size and `TEMPLATEFILENAME` basename of a sheet's record.
    private static func sheetRecord(_ url: URL) throws -> (size: SchematicSheetSize, template: String?) {
        let sheet = try SchematicDocument(contentsOf: url).schematic
        guard let root = sheet.drawingOrder.first.flatMap({ sheet.nodes[$0] }) else { return (.a4, nil) }
        let style = root.properties["SHEETSTYLE"].flatMap(Int.init) ?? 0
        let file = root.properties["TEMPLATEFILENAME"]?.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init)
        return (SchematicSheetSize.allCases.indices.contains(style) ? SchematicSheetSize.allCases[style] : .a4, file?.isEmpty == false ? file : nil)
    }
}

private extension URL {
    /// Creates the parent folder and returns self (for the writers that do not).
    func creatingParent() throws -> URL {
        try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
        return self
    }
}
