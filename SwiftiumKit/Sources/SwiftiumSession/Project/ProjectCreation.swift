import AltiumFormats
import Darwin
import Foundation
import SwiftiumFileIO
import SwiftiumModel

/// Create project from a template (start-page plan S2): one new folder `<parent>/<name>`, staged and published whole.
/// The project keeps no template information (D6).
extension ProjectTemplate {
    public struct CreateOptions: Sendable {
        public var name: String
        /// Manifest path of an included stackup or board; nil copies none.
        public var stackup: String?
        public var board: String?
        /// A board generated into the project as `<name>.PcbDoc` (size or standard; the chosen stackup and the template's unit and
        /// rules are applied here); exclusive with `board`. The template is not changed.
        public var generate: BoardGenerator.Options?
        public var gitInit: Bool
        public var parameters: [ProjectParameter]
        public init(name: String, stackup: String? = nil, board: String? = nil, generate: BoardGenerator.Options? = nil, gitInit: Bool = false,
                    parameters: [ProjectParameter] = ProjectParameter.defaults) {
            self.name = name; self.stackup = stackup; self.board = board; self.generate = generate; self.gitInit = gitInit; self.parameters = parameters
        }
        /// File name of the project's board: the generated `<name>.PcbDoc` or the copied template board's; nil without one.
        var boardFile: String? { generate != nil ? name + ".PcbDoc" : board.map { String($0.split(separator: "/").last ?? "") } }
    }

    /// The included stackup and board marked default; none when no included entry is marked default.
    public func defaultOptions(named name: String) -> CreateOptions {
        CreateOptions(name: name, stackup: stackups.first { $0.include && $0.isDefault == true }?.path,
                      board: boards.first { $0.include && $0.isDefault == true }?.path)
    }

    /// Name of the hidden sheet parameter that records a sheet's kind (v2).
    public static let sheetKindParameter = "SwiftiumSheetKind"
    /// `link`: a library in link mode; its step path is the manifest path, nothing is written, the project references the file.
    private enum Content: Equatable { case project, sheet(template: String?, content: String?, size: SchematicSheetSize, kind: String?), copy(String), library, git, link, generated }
    private struct Step {
        var path: String; var content: Content; var member: Bool
        var isLink: Bool { content == .link }
    }

    /// The relative paths the project folder will receive, in creation-list order (linked libraries are referenced, not received). Pure: no disk access.
    /// Pure; with the template `folder` a copied DbLib's relative database files are listed too (they are read from disk to find them).
    public func plan(_ options: CreateOptions, in folder: URL? = nil) throws -> [String] { try steps(options, in: folder).filter { !$0.isLink }.map(\.path) }

    private func steps(_ options: CreateOptions, in folder: URL?) throws -> [Step] {
        try Self.checkName(options.name, "Project name")
        #if !os(macOS)
        if options.gitInit { throw Failure(message: "Git init is available on macOS only") }
        #endif
        func chosen(_ path: String?, in list: [Resource], _ label: String) throws -> String? {
            guard let path else { return nil }
            guard list.contains(where: { $0.path == path && $0.include }) else { throw Failure(message: "\(path) is not an included \(label) of this template") }
            return path
        }
        let stackup = try chosen(options.stackup, in: stackups, "stackup"), board = try chosen(options.board, in: boards, "board")
        func file(_ path: String) -> String { String(path.split(separator: "/").last ?? "") }
        func copy(_ source: String, to folder: String?, member: Bool) -> Step {
            Step(path: (folder.map { $0 + "/" } ?? "") + file(source), content: .copy(source), member: member)
        }
        // Same rule as check(in:), which createProject only applies to copied files.
        if schematic.sheets.first?.role != .root || schematic.sheets.filter({ $0.role == .root }).count != 1 {
            throw Failure(message: "The root sheet must be exactly the first default sheet")
        }
        var steps = [Step(path: options.name + ".PrjPcb", content: .project, member: false)]
        var templates: [String] = []
        for (sheet, name) in zip(schematic.sheets, Self.sheetFileNames(schematic.sheets)) {
            try Self.checkName(sheet.name.trimmingCharacters(in: .whitespaces), "Sheet name")
            let template = sheetTemplate(for: sheet)
            if let template, !templates.contains(template) { templates.append(template) }
            steps.append(Step(path: name + ".SchDoc", content: .sheet(template: template.map { "Templates/" + file($0) }, content: sheet.content,
                                                                         size: sheet.size ?? schematic.sheetSize, kind: sheet.kind ?? (sheet.role == .root ? "top" : nil)), member: true))
        }
        steps += templates.map { copy($0, to: "Templates", member: false) }
        var databases = Set<String>()
        for link in library.links {
            if link.mode == .link { steps.append(Step(path: link.path, content: .link, member: true)); continue }
            steps.append(copy(link.path, to: "Libraries", member: true))
            // The DbLib's relative database goes beside it (once when two share the same file); a missing or leaving one is the Library page's note.
            // Different files with one target are kept: the duplicate-path check below refuses them.
            for database in folder.map({ databaseCopies(of: link, in: $0).copies }) ?? [] where databases.insert(database.source.lowercased() + "\n" + database.target.lowercased()).inserted {
                steps.append(Step(path: database.target, content: .copy(database.source), member: false))
            }
        }
        if library.createLocalLibrary {
            steps += ["SchLib", "PcbLib"].map { Step(path: "Libraries/\(options.name).\($0)", content: .library, member: true) }
        }
        if let generate = options.generate {
            guard board == nil else { throw Failure(message: "Choose a template board or generate one, not both") }
            _ = try BoardGenerator.resolved(generate)
            steps.append(Step(path: options.name + ".PcbDoc", content: .generated, member: true))
        }
        if let board { steps.append(copy(board, to: nil, member: true)) }
        if let stackup { steps.append(copy(stackup, to: "Stackups", member: false)) }
        steps += rules.filter(\.include).map { copy($0.path, to: "Rules", member: false) }
        steps += outputs.filter(\.include).map { copy($0.path, to: nil, member: true) }
        if let vias { steps.append(Step(path: (vias as NSString).lastPathComponent, content: .copy(vias), member: false)) }
        if options.gitInit { steps.append(Step(path: ".git/", content: .git, member: false)) }
        // Refuse rather than rename: two files, or a file and a folder, under one name (case-insensitive like APFS and NTFS).
        var seen = Set<String>()
        let folders = Set(steps.filter { !$0.isLink }.compactMap { $0.path.split(separator: "/").count > 1 || $0.content == .git ? $0.path.split(separator: "/")[0].lowercased() : nil })
        for step in steps where step.content != .git && !step.isLink {
            let key = step.path.lowercased()
            guard seen.insert(key).inserted, !folders.contains(key) else {
                throw Failure(message: "Two template files would both be created as \(step.path); rename one in the template")
            }
        }
        return steps
    }

    /// File prefixes of the fixed kinds, as the owner's reference project names its pages (`[0] TOP`, `[A] COVER` ... `[F] CLASSES`).
    public static let kindPrefixes = ["top": "0", "cover": "A", "block": "B", "harness": "C", "mechanical": "D", "revision": "E", "classes": "F"]

    /// The created sheet file names without `.SchDoc`, in list order: `[<prefix>] <name>`, a fixed kind's letter (the root `[0]`), any
    /// other sheet `[1]`, `[2]`... by its place among those. A name already starting with `[...]` (an imported project's) is kept.
    public static func sheetFileNames(_ sheets: [Sheet]) -> [String] {
        var design = 0
        return sheets.map { sheet in
            let name = sheet.name.trimmingCharacters(in: .whitespaces)
            var prefix = (sheet.kind ?? (sheet.role == .root ? "top" : nil)).flatMap { kindPrefixes[$0.lowercased()] }
            if prefix == nil { design += 1; prefix = String(design) }
            return name.range(of: #"^\[[^\]]+\]"#, options: .regularExpression) != nil ? name : "[\(prefix!)] \(name)"
        }
    }

    /// Windows-compatible single file name, as `SheetFile.create` and `LibraryFile.create` require; also no leading dot.
    public static func checkName(_ name: String, _ label: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let base = name.split(separator: ".", omittingEmptySubsequences: false)[0].trimmingCharacters(in: .whitespaces).uppercased()
        let devices = ["CON", "PRN", "AUX", "NUL"] + ["COM", "LPT"].flatMap { prefix in (1...9).map { prefix + String($0) } + ["¹", "²", "³"].map { prefix + $0 } }
        guard !trimmed.isEmpty, trimmed == name, !name.hasPrefix("."), !name.hasSuffix("."), !devices.contains(base),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || "<>:\"/\\|?*".unicodeScalars.contains($0) }) else {
            throw Failure(message: "\(label) \"\(name)\" must be a Windows-compatible file name: not empty, no leading dot or trailing dot or spaces, none of < > : \" / \\ | ? * or control characters, not a device name")
        }
    }

    /// What `createProject` wrote: the new `.PrjPcb` and the relative paths created, from the manifest snapshot it used.
    public struct Created: Sendable, Equatable {
        public let project: URL
        public let paths: [String]
    }

    /// Creates `<parent>/<name>` from the template. All or nothing: the folder is filled in a sibling stage, verified and
    /// published exclusively; a failure leaves no destination and removes the stage, or names the stage it could not remove.
    public static func createProject(from templateFolder: URL, in parent: URL, options: CreateOptions) async throws -> Created {
        let template = try load(from: templateFolder), steps = try template.steps(options, in: templateFolder)
        let root = templateFolder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard !(parent.resolvingSymlinksInPath().standardizedFileURL.path + "/").hasPrefix(root) else {
            throw Failure(message: "Choose a location outside the template folder")
        }
        let sources = Set(steps.compactMap { if case .copy(let source) = $0.content { source } else if case .sheet(_, let content?, _, _) = $0.content { content } else { nil } })
        // Only files this project copies block it (for example, an unchosen missing board does not); check() also refuses
        // symlinks escaping the template folder.
        if let issue = await template.check(in: templateFolder).first(where: { $0.severity == .error && $0.path.map(sources.contains) == true }) {
            throw Failure(message: "Template check failed: \(issue.message)")
        }
        let destination = parent.appending(path: options.name)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw Failure(message: "\(options.name) already exists in \(parent.lastPathComponent)") }
        let stage = parent.appending(path: ".swiftium-project-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        do {
            try await fill(stage, template: template, from: templateFolder, root: root, steps: steps, options: options)
            try SafeWrite.publishDirectory(stage, to: destination)
        } catch {
            if FileManager.default.fileExists(atPath: stage.path) {
                do { try FileManager.default.removeItem(at: stage) } catch let cleanup {
                    throw Failure(message: "\(error.localizedDescription); the incomplete project folder could not be removed: \(stage.path) (\(cleanup.localizedDescription))")
                }
            }
            throw error
        }
        return Created(project: destination.appending(path: options.name + ".PrjPcb"), paths: steps.filter { !$0.isLink }.map(\.path))
    }

    private static func fill(_ stage: URL, template: ProjectTemplate, from templateFolder: URL, root: String, steps: [Step], options: CreateOptions) async throws {
        // Sheets last: their sheet template is copied into the stage first and applied from there (a relative filename).
        let written = steps.filter { !$0.isLink }
        for step in written.filter({ if case .sheet = $0.content { false } else { true } }) + written.filter({ if case .sheet = $0.content { true } else { false } }) {
            try Task.checkCancellation()
            let url = stage.appending(path: step.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            switch step.content {
            case .project, .git, .link: continue
            // Resolved again right before reading (a link swapped since check()), then written as a fresh, durable file.
            case .copy(let source):
                let resolved = templateFolder.appending(path: source).resolvingSymlinksInPath().standardizedFileURL
                guard resolved.path.hasPrefix(root) else { throw Failure(message: "Resolves outside the template folder: \(source)") }
                var bytes = try readRegularFile(resolved, as: source)
                // An output job's template placeholders are bound to this project (its board, `[Project]` for a BOM).
                // ponytail: a job Swiftium cannot parse is copied as is (placeholders kept), as before.
                if url.pathExtension.lowercased() == "outjob", let job = try? OutputJobText(data: bytes),
                   let bound = try? job.bindingTemplateSources(board: options.boardFile) {
                    bytes = bound.originalData
                }
                try SafeWrite.write(bytes, to: url, replacing: false)
                // A sheet template's linked images found beside it go beside its copy: the sheets created from it read them there.
                // ponytail: copied by base name (how the reader falls back), not listed in `plan`; a name two templates share is copied once.
                if step.path.hasPrefix("Templates/"), url.pathExtension.lowercased() == "schdot",
                   let sheet = try? SchematicDocument(data: Data(contentsOf: url)).schematic {
                    for image in linkedImages(of: sheet, beside: resolved) {
                        guard let found = image.url, found.path.hasPrefix(root) else { continue }
                        let target = url.deletingLastPathComponent().appending(path: found.lastPathComponent)
                        if !FileManager.default.fileExists(atPath: target.path) { try SafeWrite.write(try readRegularFile(found, as: image.name), to: target, replacing: false) }
                    }
                }
            case .sheet(let sheetTemplate, let content, let size, let kind):
                // The sheet's own file is a plain copy of a template's SchDoc (read like `.copy`), then the sheet template and kind apply.
                var bytes: Data?
                if let content {
                    let resolved = templateFolder.appending(path: content).resolvingSymlinksInPath().standardizedFileURL
                    guard resolved.path.hasPrefix(root) else { throw Failure(message: "Resolves outside the template folder: \(content)") }
                    bytes = try readRegularFile(resolved, as: content)
                }
                // The hidden parameter `SwiftiumSheetKind` is how the editor and generators find a sheet's kind.
                try await SheetFile.create(at: url, size: size, template: sheetTemplate.map { stage.appending(path: $0) }, projectFolder: stage, content: bytes,
                                           parameters: kind.map { [Self.sheetKindParameter: $0] } ?? [:])
            case .library: try await LibraryFile.create(at: url)
            case .generated:
                guard var generate = options.generate else { continue }
                generate.unit = template.unit ?? .mm
                if let path = options.stackup {
                    let resolved = templateFolder.appending(path: path).resolvingSymlinksInPath().standardizedFileURL
                    guard resolved.path.hasPrefix(root) else { throw Failure(message: "Resolves outside the template folder: \(path)") }
                    generate.stackup = try StackupFile.read(resolved)
                }
                try await BoardGenerator.write(generate, to: url)
            }
        }
        try await importRules(into: stage, template: template, options: options)
        var project = try ProjectDocument.newProject().replacingParameters(options.parameters)
        for step in steps where step.member {
            if step.isLink {
                // The project references the file where it is: a path relative to the project folder (the stage is its sibling).
                let target = step.path.hasPrefix("/") ? URL(filePath: step.path) : templateFolder.appending(path: step.path)
                project = try project.addingDocument(path: relativePath(from: stage, to: target), uniqueID: (try? ProjectDocument.documentUniqueID(contentsOf: target)) ?? "")
            } else {
                project = try project.addingDocument(path: step.path, uniqueID: ProjectDocument.documentUniqueID(contentsOf: stage.appending(path: step.path)))
            }
        }
        let bytes = project.preservingData(), projectName = options.name + ".PrjPcb"
        try SafeWrite.write(bytes, to: stage.appending(path: projectName), replacing: false)
        if options.gitInit { try gitInit(in: stage) }
        let references = try ProjectDocument(data: Data(contentsOf: stage.appending(path: projectName))).resolveDocuments(relativeTo: stage)
        // A linked library may be missing today (the Library page says so); only the written files must resolve.
        let members = steps.filter(\.member)
        guard references.count == members.count, zip(members, references).allSatisfy({ $0.isLink || $1.status == .found }),
              written.allSatisfy({ FileManager.default.fileExists(atPath: stage.appending(path: $0.path).path) }) else {
            throw Failure(message: "Project verification failed")
        }
    }

    /// `target` as a path from folder `from` (forward slashes, `..` up); symlinks resolved on both.
    private static func relativePath(from: URL, to target: URL) -> String {
        let a = from.resolvingSymlinksInPath().standardizedFileURL.pathComponents, b = target.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let common = zip(a, b).prefix { $0 == $1 }.count
        return (Array(repeating: "..", count: a.count - common) + b[common...]).joined(separator: "/")
    }

    /// A chosen board gets the included rule files, merged as the Rules page shows them and imported in merge mode (as
    /// `rules import`; missing classes are no failure), and the included via templates of a `.PvLib` (DF-475): appended to the
    /// board's `PadViaLibraryCache` in library order (`PcbViaTemplates.applying`), then the board-wide RoutingVias rule put in
    /// template mode with them, the default via first (`PcbViaTemplates.templateModeEdits`). A `vias.json` applies nothing.
    /// Reads the staged copies, writes the board back into the stage once, through the constraint save and its reopen check.
    private static func importRules(into stage: URL, template: ProjectTemplate, options: CreateOptions) async throws {
        let included = template.rules.filter(\.include)
        guard let name = options.boardFile else { return }
        var doing = "Applying the template via templates to"
        do {
            var vias: [ViaTemplate] = [], library: PadViaLibrary?
            if let path = template.vias, !path.lowercased().hasSuffix(".json") {
                let file = try ViaTemplateFile.read(Data(contentsOf: stage.appending(path: (path as NSString).lastPathComponent)), path: path, settings: template.viaSettings)
                vias = file.vias.filter(\.include)
                vias = vias.filter(\.isDefault) + vias.filter { !$0.isDefault }
                library = file.library
            }
            guard !included.isEmpty || !vias.isEmpty else { return }
            let url = stage.appending(path: name)
            var bytes = try Data(contentsOf: url)
            if let library, !vias.isEmpty { bytes = try PcbViaTemplates.applying(Set(vias.compactMap(\.id)), from: library, to: bytes) }
            doing = "Importing the template rules into"
            var document = try await PcbDocument(data: bytes)
            if !included.isEmpty {
                let merge = try RuleMerge(try included.map { entry in
                    let file = String(entry.path.split(separator: "/").last ?? "")
                    return .init(name: file, file: try RuleFile(data: Data(contentsOf: stage.appending(path: "Rules/" + file))))
                })
                document = try document.applying([merge.importEdit(onto: document.board, replace: false)])
            }
            doing = "Applying the template via templates to"
            document = try document.applying(PcbViaTemplates.templateModeEdits(document, vias: vias.compactMap(\.id)))
            doing = "Importing the template rules into"
            try SafeWrite.write(try await PcbConstraintArchive(document: document.board.document).savedData(document), to: url)
        } catch {
            throw Failure(message: "\(doing) \(name) failed: \(String(describing: error))")
        }
    }

    /// Reads a regular file without following a final-component link (a link swapped in after the containment recheck).
    /// `O_NONBLOCK` keeps a FIFO swapped in from blocking the open before `fstat` refuses it.
    static func readRegularFile(_ url: URL, as source: String) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw Failure(message: errno == ELOOP ? "Resolves outside the template folder: \(source)" : "Cannot read \(source): \(String(cString: strerror(errno)))")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure(message: "Resolves outside the template folder: \(source)") }
        return try handle.readToEnd() ?? Data()
    }

    /// Only a fixed PATH, HOME and the C locale: no inherited `GIT_DIR`, `GIT_WORK_TREE` or other `GIT_*` setting.
    static func gitEnvironment(_ inherited: [String: String]) -> [String: String] {
        ["PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C"].merging(inherited.filter { $0.key == "HOME" }) { kept, _ in kept }
    }

    /// `/usr/bin/git` is the xcode-select shim, and `xcrun` refuses to run inside the App Sandbox: prefer the real binary behind it.
    static func gitExecutable(fileManager: FileManager = .default) -> String {
        let selected = (try? fileManager.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link")).map { $0 + "/usr/bin/git" }
        let candidates = [selected, "/Library/Developer/CommandLineTools/usr/bin/git",
                          "/Applications/Xcode.app/Contents/Developer/usr/bin/git"].compactMap { $0 }
        return candidates.first { fileManager.isExecutableFile(atPath: $0) } ?? "/usr/bin/git"
    }

    private static func gitInit(in folder: URL) throws {
        #if os(macOS)
        let git = Process(), errors = Pipe()
        git.executableURL = URL(filePath: gitExecutable())
        git.arguments = ["init", "--quiet", folder.path]
        git.currentDirectoryURL = folder
        git.environment = gitEnvironment(ProcessInfo.processInfo.environment)
        git.standardOutput = FileHandle.nullDevice
        git.standardError = errors
        do { try git.run() } catch { throw Failure(message: "Git init failed: \(error.localizedDescription)") }
        // ponytail: blocks one cooperative thread for the few milliseconds git init takes; use a termination handler if it grows.
        let output = errors.fileHandleForReading.readDataToEndOfFile()
        git.waitUntilExit()
        guard git.terminationStatus == 0 else {
            let line = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).first.map(String.init) ?? "exit \(git.terminationStatus)"
            throw Failure(message: "Git init failed: \(line)")
        }
        #else
        throw Failure(message: "Git init is available on macOS only")
        #endif
    }
}
