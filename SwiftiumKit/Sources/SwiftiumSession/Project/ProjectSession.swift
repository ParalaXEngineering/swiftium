import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumFileIO
import SwiftiumModel
import Synchronization

/// Project inputs of a schematic scene: parameters, file names and the selected variant's appearance (nil is Base).
public struct SchematicProjectContext: Sendable {
    public var parameters: [String: String]
    public var variant: SchematicVariantAppearance?
    public var projectName: String?
    public var documentPath: String?
    /// A channel copy's physical designators (C8A), so previews draw them as the scene does.
    public var designators: [SchematicNodeID: String] = [:]
    /// The clock the scene's `=CurrentDate`/`=CurrentTime` texts show (taken when the context is, DF-454).
    public var now = Date.now
    public init(parameters: [String: String] = [:], variant: SchematicVariantAppearance? = nil, projectName: String? = nil, documentPath: String? = nil) {
        self.parameters = parameters; self.variant = variant; self.projectName = projectName; self.documentPath = documentPath
    }
    /// The scene and preview resolver, including the project and document system strings.
    public var text: TextResolver { TextResolver(projectParameters: parameters, variant: variant?.name, now: now, projectName: projectName, documentPath: documentPath) }
    /// `now` at the resolver's (minute) resolution.
    var clock: String { now.formatted(date: .numeric, time: .omitted) + "|" + now.formatted(date: .omitted, time: .shortened) }
}

/// One open project (Architecture 7, "project actor"): the project file version, its resolved references and access
/// root, and the documents it references, whose sessions it obtains from the app-wide `DocumentStore` (one session per file,
/// shared with every other project and free document referencing it). The only place that resolves references and builds
/// project parameters; app and CLI read project-level data from here.
public actor ProjectSession {
    public nonisolated let url: URL
    public nonisolated let document: ProjectDocument
    /// The work-count key (`WorkCount.Kind.compile`) of this project's compiles, minted by the store (a tracking store tracks
    /// it) and kept by `reopened()`.
    public nonisolated let compileDocument: DocumentID
    /// The project file's variant names, parameters and problems, as the app shows them.
    public nonisolated var variantNames: [String] { document.variantNames }
    public nonisolated var parameters: [String: String] { document.parameters }
    /// Project parameters as the named variant resolves them: its own definitions replace same-named ones (Base, or a
    /// variant that does not parse: the project's).
    public nonisolated func parameters(variant name: String?) -> [String: String] {
        let own = name.flatMap { try? document.variant(named: $0) }?.parameters ?? [:]
        return CompiledProject.parameters(parameters, variant: .init(name: name ?? "", notFitted: [], projectParameters: own))
    }
    public nonisolated var problems: [String] { document.problems }
    /// The project folder, raised once per `..` level a document path climbs above it.
    public nonisolated let accessRoot: URL
    public nonisolated let references: [ProjectReference]
    /// The root can be listed and every found document opened (a sandbox may list a folder yet refuse its files).
    public nonisolated let readable: Bool
    /// The project's variants, parsed once (the Variants tab's counts and issues).
    public nonisolated let projectVariants: VariantMatrix.Parsed
    /// Every variant that parses, as each compile evaluates them all (`CompiledProject.Component.fitting`).
    nonisolated let variants: [CompiledProject.Variant]
    /// The project file's bytes as compiles name them (`CompiledSnapshot.project`): fixed at open.
    nonisolated let projectFingerprint: String

    /// Where the document sessions live, and this project as their owner (in the app also the owner of its security-scope
    /// leases).
    public nonisolated let store: DocumentStore
    public nonisolated let owner = DocumentStore.Owner.make()
    /// Closed (`close()`): terminal; requests and compiles fail, publications have ended.
    public private(set) var isClosed = false
    /// Each document path's locator in the store.
    private var locators: [String: String] = [:]
    /// Project-level derived values, whose inputs span several documents (compiled projects, sheet scenes), by key, with the
    /// input versions each is built from. Per-document values (sheet connectivity, PCB side, PCB scene, spatial index) are
    /// derived by the document sessions themselves (`DocumentSession.derive`).
    private var builds: [String: (inputs: [String], task: Task<any Sendable, any Error>)] = [:]
    /// The sheet scenes of a document's superseded version (`documentChanged`): each key's next build patches its scene from
    /// it (`sheetScene`) and drops it. ponytail: outside the scene budget, one per key, until that build or the next change.
    private var sceneBases: [String: (inputs: [String], task: Task<any Sendable, any Error>)] = [:]
    /// The sheet versions the last compile merged, for its rebuilt/cached counts.
    private var compiledTokens: [String]?
    /// Find Similar's objects of each sheet by locator, for the sheet version, compile and required Kind they were built for.
    /// ponytail: one entry per sheet, outside the scene budget; a byte limit if whole-project Any searches grow large.
    var similarCache: [String: (token: VersionToken, compile: CompiledSnapshot.ID?, kind: String?, objects: [FindSimilar.Object])] = [:]
    /// The Design Probe's last per-instance objects (`similarProbeObjects`), by compile, Kind, sheets and components: criteria
    /// changes other than those reuse them.
    var similarProbeCache: (key: String, objects: [FindSimilar.Object])?
    /// Each installed PcbLib's footprint names by path, with the file identity (path, size, modification date) they were
    /// listed from: an unchanged file is not read again.
    private var installedFootprints: [String: (identity: String, names: Set<String>)] = [:]
    /// The finished sheet scenes in `builds`, least recently used first, with their bytes (images apart) and the shared
    /// images they hold (`sceneImages`, counted once however many scenes draw them); together within `sceneLimit`.
    private var scenes = ByteLRU<String, Set<ObjectIdentifier>>(limit: .max)
    private var sceneImages: [ObjectIdentifier: (bytes: Int, scenes: Int)] = [:]
    private var sceneLimit = 64 << 20
    /// Subscribers to `publications()`.
    private var subscribers: [UUID: AsyncStream<Publication>.Continuation] = [:]
    /// The variant the publications compile for (nil is Base): view state the app sends as a command.
    public private(set) var selectedVariant: String?
    /// The schematic display theme sheet scenes are built with (view state from the app's settings, never saved).
    public private(set) var schematicTheme = SchematicTheme.altium
    public func display(_ theme: SchematicTheme) { schematicTheme = theme }
    /// The Settings mask expansions (editor-ux G2, G6) a board's pad in Rule mode takes where no rule of the board applies:
    /// Altium's 4 mil and 0 until the app sends its own (view state, never saved).
    public private(set) var maskDefaults: (solder: Int64, paste: Int64) = (40_000, 0)
    public func useMaskDefaults(solder: Int64, paste: Int64) { maskDefaults = (solder, paste) }
    private var recompile: Task<Void, Never>?
    /// Editor-ux I1, as Altium: the compile is a background matter, started once no edit came for this long (a burst of edits
    /// compiles once), at utility priority; a canvas gesture holds it (`holdCompiles`).
    static let recompileDelay = Duration.milliseconds(300)
    private var compilesHeld = false
    /// When a compile build may start: the delay after the last change (while anyone subscribes); nil at once.
    private var compileDue: ContinuousClock.Instant?
    /// The last compile published, and its variant: what edited sheets' scenes read until the next one lands (`displayed`).
    private var published: (variant: String?, snapshot: CompiledSnapshot)?
    /// The generation the last compile publication was made for: an older one means a compile is due.
    private var compiledGeneration = -1

    /// The publications end with the session, and the store forgets it as an owner (`close()` does so at once).
    deinit {
        for subscriber in subscribers.values { subscriber.finish() }
        let store = store, owner = owner
        Task { await store.release(owner) }
    }

    /// Closes the project for good: its recompile and project-level builds are cancelled, its publications end, and as an
    /// owner it leaves the store (documents no other owner references go). Work of it still in flight is refused by the store
    /// from now on, so nothing registers it again. The app calls it before releasing the project's security-scope leases.
    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        recompile?.cancel()
        for build in builds.values { build.task.cancel() }
        builds = [:]
        for request in heldRequests { request.resume() }
        heldRequests = []
        for subscriber in subscribers.values { subscriber.finish() }
        subscribers = [:]
        await store.release(owner)
    }

    /// Access changed (Grant Access): the project's open sheets whose linked images could not be read try them again in place,
    /// for every owner (a new version of the same session: scenes rebuilt, tabs reloaded with their selections).
    public func retryLinkedResources() async {
        _ = await store.refreshUnreadableImages(sheets.map { locator($0.path) })
    }

    /// Reads the project (a .PrjPcb or .LibPkg, or the first .PrjPcb inside a folder) unless `document` is given, and resolves its
    /// references, off the caller's actor. `compileDocument`: `reopened()`'s own.
    public static func open(_ url: URL, document: ProjectDocument? = nil, store: DocumentStore = .shared, compileDocument: DocumentID? = nil) async throws -> ProjectSession {
        let backups = SafeWrite.backupDirectory
        return try await Task.detached(priority: .userInitiated) {
            let compile = if let compileDocument { compileDocument } else { await store.newDocumentID() }
            var file = url
            if document == nil, (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let children = try FileManager.default.contentsOfDirectory(at: url.resolvingSymlinksInPath(), includingPropertiesForKeys: nil)
                guard let found = children.filter({ $0.pathExtension.lowercased() == "prjpcb" }).sorted(by: { $0.path < $1.path }).first else {
                    throw LibraryError.malformed("No .PrjPcb project file in \(url.lastPathComponent)")
                }
                file = found
            }
            return ProjectSession(url: file, document: try document ?? ProjectDocument(data: InterruptedSave.read(file, backups: backups)), store: store, compileDocument: compile)
        }.value
    }

    /// A lone document (SchDoc, binary or ASCII PcbDoc, SchLib, PcbLib) as a one-file project: the same document session,
    /// scenes, compile and publications as a project's. `url` is the document itself; its only reference is the file, found
    /// without listing its folder (a sandbox grant for one file does not cover the folder).
    public static func open(document file: URL, store: DocumentStore = .shared, compileDocument: DocumentID? = nil) async throws -> ProjectSession {
        let name = file.lastPathComponent
        guard ["schdoc", "pcbdoc", "schlib", "pcblib", "bomdoc", "outjob"].contains(file.pathExtension.lowercased()) else {
            throw LibraryError.unsupported("Open a project, schematic, PCB, library, BomDoc or OutJob document, not \(name)")
        }
        guard FileManager.default.isReadableFile(atPath: file.path) else { throw LibraryError.malformed("Cannot read \(name)") }
        let document = try ProjectDocument(data: Data("[Design]\n[Document1]\nDocumentPath=\(name)\n".utf8))
        let compile = if let compileDocument { compileDocument } else { await store.newDocumentID() }
        return ProjectSession(url: file, document: document, store: store, compileDocument: compile, references: [
            ProjectReference(section: "Document1", path: name, kind: file.pathExtension.lowercased(), status: .found, candidates: [file.path], issue: nil)])
    }

    /// The same project (or lone document) opened anew, the project file not read again: its references and readability are
    /// checked again (a folder granted since). It shares the store's sessions.
    public nonisolated func reopened() async throws -> ProjectSession {
        ["prjpcb", "libpkg"].contains(url.pathExtension.lowercased()) ? try await Self.open(url, document: document, store: store, compileDocument: compileDocument)
            : try await Self.open(document: url, store: store, compileDocument: compileDocument)
    }

    private init(url: URL, document: ProjectDocument, store: DocumentStore, compileDocument: DocumentID, references resolved: [ProjectReference]? = nil) {
        self.url = url
        self.compileDocument = compileDocument
        self.store = store
        self.document = document
        accessRoot = Self.accessRoot(of: document, at: url)
        let references = resolved ?? document.resolveDocuments(relativeTo: url.deletingLastPathComponent())
        self.references = references
        readable = (try? FileManager.default.contentsOfDirectory(atPath: accessRoot.path)) != nil
            && references.allSatisfy { $0.status != .found || $0.candidates.allSatisfy { FileHandle(forReadingAtPath: $0) != nil } }
        projectVariants = VariantMatrix.parse(document)
        variants = projectVariants.compactMap { try? $0.variant.get() }.map(Self.compileVariant)
        let content = Fingerprint(document.originalData)
        projectFingerprint = "\(content.count):\(String(content.hash, radix: 16))"
    }

    /// One `.Harness` file as read: its bytes' fingerprint and its definitions in file order (`[Flag;]Type=Entry,Entry,...`,
    /// `Locked` the one flag read).
    struct HarnessFile: Sendable {
        var fingerprint: String
        var types: [(type: String, entries: [String], locked: Bool)]
    }
    /// Harness files by path, parsed again only when their bytes change.
    private var harnessFiles: [String: HarnessFile] = [:]

    /// The project's harness definitions for a compile: each file read and fingerprinted off the actor (they are a few lines;
    /// no size or date shortcut), parsed again only for other bytes, type to definition, each file as `path:fingerprint` (the compile's inputs: a changed file compiles again),
    /// and conflicts. A locked definition is kept unchanged and wins over another file's; any other definition of a type
    /// defined differently elsewhere is an issue (Altium reports conflicting definitions), the first file's kept.
    func harnessDefinitions() async -> (types: [String: CompiledProject.HarnessDefinition], files: [String], issues: [String]) {
        let paths = references.filter { $0.kind == "harness" && $0.status == .found }.compactMap(\.candidates.first)
        guard !paths.isEmpty else { return ([:], [], []) }
        let cached = harnessFiles
        let read: [(String, HarnessFile)] = await Task.detached(priority: .userInitiated) {
            paths.compactMap { path -> (String, HarnessFile)? in
                guard let data = FileManager.default.contents(atPath: path) else { return nil }
                let content = Fingerprint(data), fingerprint = "\(content.count):\(String(content.hash, radix: 16))"
                if let old = cached[path], old.fingerprint == fingerprint { return (path, old) }
                var types: [(type: String, entries: [String], locked: Bool)] = []
                let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? ""
                for line in text.split(whereSeparator: \.isNewline) {
                    guard let equals = line.firstIndex(of: "=") else { continue }
                    let head = line[..<equals].split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                    guard let type = head.last, !type.isEmpty else { continue }
                    let entries = line[line.index(after: equals)...].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    types.append((type, entries, head.dropLast().contains { $0.caseInsensitiveCompare("Locked") == .orderedSame }))
                }
                return (path, HarnessFile(fingerprint: fingerprint, types: types))
            }
        }.value
        for (path, file) in read { harnessFiles[path] = file }
        // Each type's source by full path (two folders' `Types.Harness` are two files); base names only in messages.
        var types: [String: CompiledProject.HarnessDefinition] = [:], from: [String: String] = [:], issues: [String] = []
        func name(_ path: String) -> String { URL(filePath: path).lastPathComponent }
        for (path, file) in read {
            for t in file.types {
                let key = t.type.uppercased()
                // Repeated lines of one type in one file add entries, as Altium writes one line per type.
                if from[key] == path, types[key]?.locked == t.locked { types[key]!.entries += t.entries; continue }
                guard let old = types[key] else { types[key] = .init(entries: t.entries, locked: t.locked); from[key] = path; continue }
                let lockedWins = t.locked && !old.locked
                if Set(old.entries) != Set(t.entries) {
                    issues.append("Harness type \(t.type): \(name(from[key]!)) and \(name(path)) define it differently; \(name(lockedWins ? path : from[key]!))'s "
                                  + "\(lockedWins || old.locked ? "locked " : "")definition is used")
                }
                if lockedWins { types[key] = .init(entries: t.entries, locked: true); from[key] = path }
            }
        }
        return (types, read.map { "\($0.0):\($0.1.fingerprint)" }, issues)
    }

    /// A parsed variant as the compile reads it: Not Fitted paths, alternate parts (a same-footprint one keeps the placed
    /// part's footprint) and parameter variations.
    static func compileVariant(_ v: ProjectVariant) -> CompiledProject.Variant {
        .init(name: v.name, notFitted: v.notFittedPaths, alternates: v.alternates.mapValues { a in
            .init(comment: a.comment, libraryReference: a.libraryReference, designItemID: a.designItemID, sourceLibrary: a.sourceLibrary,
                  databaseTable: a.databaseTable, itemGUID: a.itemGUID, revisionGUID: a.revisionGUID, footprint: a.sameFootprint ? "" : a.footprint)
        }, parameters: v.parameterVariations, projectParameters: v.parameters)
    }

    public static func accessRoot(of document: ProjectDocument, at file: URL) -> URL {
        var root = file.deletingLastPathComponent().standardizedFileURL, climb = 0
        for section in document.sections where section.name.lowercased().hasPrefix("document") {
            var depth = 0
            for part in (section.value("DocumentPath") ?? "").split(whereSeparator: { $0 == "\\" || $0 == "/" }) where part != "." {
                depth += part == ".." ? -1 : 1
                climb = max(climb, -depth)
            }
        }
        for _ in 0..<climb { root.deleteLastPathComponent() }
        return root
    }

    /// The one project-parameter function for schematic scenes (app sheets, `render --project`, `compare-schematic-pdf`).
    /// `sheet` (a SchDoc path) scopes hierarchical variations to that file; without it only top-level ones apply. `copy` (a
    /// sheet instance's unique-ID path, `CompiledProject.SheetInstance.path`) scopes them to that one copy, as the compiled
    /// project fits parts. Throws when the named variant is missing or cannot be parsed.
    public func schematicContext(variant name: String?, sheet: String? = nil, copy: String? = nil) async throws -> SchematicProjectContext {
        try await schematicContext(variant: name, sheet: sheet, copy: copy, currentCompile: false)
    }

    private func schematicContext(variant name: String?, sheet: String?, copy: String?, currentCompile: Bool) async throws -> SchematicProjectContext {
        let projectName = url.pathExtension.lowercased() == "prjpcb" ? url.lastPathComponent : nil
        guard let name else { return .init(parameters: document.parameters, projectName: projectName, documentPath: sheet) }
        let variant = try document.variant(named: name), file = sheet.map { URL(filePath: $0).lastPathComponent.lowercased() }
        let hierarchical = variant.notFittedPaths.union(variant.alternatePaths).contains { $0.dropFirst().contains("\\") }
        // A path's instance (`\SYMBOL\SYMBOL`, as the compile fits parts) from the compiled project's sheet instance graph:
        // no sheet is opened for it (evicted ones compile from what they kept). A compile that fails (a sheet that cannot be
        // read) throws: the variant cannot be placed, and scenes show Base with that issue.
        // The variant's values as the compile resolved them, by the parts' unique IDs on this file (or copy): varied
        // parameters (they name physical designators) and an alternate part's comment.
        let varies = !variant.parameterVariations.isEmpty || !variant.alternates.isEmpty
        let compiled = (hierarchical && copy == nil || varies) && file != nil ? try await displayed(variant: name, sheet: sheet!, current: currentCompile) : nil
        let graph = hierarchical && copy == nil ? compiled?.graph : nil
        let parameters = compiled?.schematicVariantParameters(sheet: file ?? "", copy: copy) ?? [:]
        // A copy tab (`copy`) shows only its instance's variations (scene key includes the copy); the file view of a sheet
        // placed several times (copy nil) shows every instance's, with the issue below.
        func components(_ paths: Set<String>) -> Set<String> {
            Set(paths.compactMap { path in
                guard let cut = path.lastIndex(of: "\\") else { return nil }
                let leaf = String(path[path.index(after: cut)...]), prefix = String(path[..<cut])
                if let copy { return prefix.caseInsensitiveCompare(copy) == .orderedSame ? leaf : nil }
                guard !prefix.isEmpty else { return leaf }
                return file.map { graph?.sheets(atPath: prefix).contains($0) == true } == true ? leaf : nil
            })
        }
        var issues = variant.issues.filter { !$0.contains("hierarchical component identity") }
        if hierarchical, copy == nil { issues.append("Variant \(variant.name): hierarchical variations apply to every instance of their sheet file") }
        return .init(parameters: self.parameters(variant: name),
                     variant: .init(name: variant.name, notFittedUniqueIDs: components(variant.notFittedPaths),
                                    alternateUniqueIDs: components(variant.alternatePaths), parameters: parameters, issues: issues),
                     projectName: projectName, documentPath: sheet)
    }

    /// The found SchDoc files, in reference order.
    public nonisolated var sheets: [URL] {
        references.filter { $0.kind == "schdoc" && $0.status == .found }.compactMap { $0.candidates.first.map { URL(filePath: $0) } }
    }

    /// The found OutJob files, including references outside the project folder.
    public nonisolated var outputJobs: [URL] {
        references.filter { $0.kind == "outjob" && $0.status == .found }.compactMap { $0.candidates.first.map { URL(filePath: $0) } }
    }

    /// The shared session of a schematic, parsed once on first request; a failed parse is retried by the next request.
    public func schematic(at path: String) async throws -> DocumentSession<SchematicDocument> { try await sheetEditor(at: path).session }

    /// The sheet's editing session (the same versions as `schematic(at:)`): edits, undo, save and close go through it.
    public func sheetEditor(at path: String) async throws -> SheetEditingSession {
        let backing = URL(filePath: locator(path))
        return try await session(at: path, versions: { $0.session }) { data, id in
            try SheetEditingSession.open(data: data, document: id, url: URL(filePath: path), backingURL: backing)
        }
    }

    /// The shared session of a binary PCB, likewise (spatial index derived per version): the versions of `pcbEditor(at:)`.
    public func pcb(at path: String) async throws -> DocumentSession<PcbDocument> { try await pcbEditor(at: path).session }

    /// The board's editing session, one per file for every tab and window: rule, layer stack and impedance profile edits,
    /// undo, save and close go through it.
    public func pcbEditor(at path: String) async throws -> PcbEditingSession {
        // An ASCII board opened as binary would leave its failed (notCFB) load shared with the tab that opens it as ASCII (B1012).
        // A missing file keeps the store's own error.
        guard Self.isCompoundFile(path) || !FileManager.default.fileExists(atPath: path) else { throw NotABinaryBoard() }
        let backing = URL(filePath: locator(path))
        return try await session(at: path, versions: { $0.session }) { data, id in
            try await PcbEditingSession.open(data: data, document: id, url: URL(filePath: path), backingURL: backing)
        }
    }

    /// The current board of a binary PcbDoc, from its shared session: the Layer Stack and Design Rules tabs read its
    /// `layerStack`, `rules` and read-only `classes`, decoded once with the board.
    public func board(at path: String) async throws -> Board { try await pcb(at: path).current.document.board }

    /// What a PCB tab shows of a PcbDoc besides its picker: whether it has a 3D view (a binary board; ASCII boards have
    /// none) and its import problems (the count and the first ten). A compound file holding no board is refused.
    public struct PCBDocumentInfo: Sendable {
        public let has3D: Bool
        public let problemCount: Int
        public let problems: [String]
        /// The edited Board6 outline (`PcbDocument.boardOutlineEdit`), nil while it is the opened one.
        public var boardOutlineEdit: [ShapeVertex]? = nil
    }

    public func pcbInfo(at path: String) async throws -> PCBDocumentInfo {
        guard Self.isCompoundFile(path) else {
            let problems = try await asciiPcb(at: path).current.document.problems
            return .init(has3D: false, problemCount: problems.count, problems: problems.prefix(10).map(\.description))
        }
        let document = try await pcb(at: path).current.document
        guard document.containsBoard else { throw NotABinaryBoard() }
        // Only the problems: `PcbStatsQuery` also counts every primitive per layer (285 ms on the TI board, at each reload).
        return .init(has3D: true, problemCount: document.problems.count, problems: document.problems.prefix(10).map(\.description),
                     boardOutlineEdit: document.boardOutlineEdit)
    }

    struct NotABinaryBoard: Error, CustomStringConvertible { var description: String { "This file does not contain a binary PCB board." } }

    /// The 3D build's input from a binary PcbDoc's current version (built off the actor), with that version.
    public func input3D(at path: String) async throws -> (version: VersionToken, input: PCB3DInput) {
        let current = try await pcb(at: path).current
        let text = pcbTextContext(at: path), masks = maskDefaults
        return (current.token, try await cancellableDetached {
            let input = current.document.input3D
            var parameters = input.parameters; parameters.textParameters = text.parameters; parameters.boardName = text.boardName
            return PCB3DInput(board: input.board.withMaskDefaults(solder: masks.solder, paste: masks.paste), parameters: parameters, stepPayload: input.stepPayload)
        })
    }

    /// An Output Job file's groups, media and outputs (read-only; nothing is run).
    public nonisolated func outputJob(at path: String) throws -> OutputJob { try OutputJob(contentsOf: URL(filePath: path)) }

    /// A BomDoc's lines, not yet joined with compiled parts (`BomTable(bom:parts:)` joins them).
    public nonisolated func bom(at path: String) throws -> BomTable { BomTable(bom: try ActiveBom(contentsOf: URL(filePath: path)), parts: nil) }

    /// The shared session of an ASCII PcbDoc, likewise.
    public func asciiPcb(at path: String) async throws -> DocumentSession<AsciiPcbDocument> {
        try await session(at: path) { data, id in DocumentSession(try AsciiPcbDocument(data: data, document: id, sourceURL: URL(filePath: path)), historyLimit: 100) }
    }

    /// The canonical library facade shared by library viewers and editors in every window.
    public func library(at path: String) async throws -> LibraryEditingSession {
        try await store.library(at:URL(filePath:path),for:owner,project:self)
    }
    /// An editor tab owns its facade independently of the project navigator.
    public func library(at path: String, for viewer: DocumentStore.Owner, pickedURL: URL? = nil, lazily: Bool = false) async throws -> LibraryEditingSession {
        try await store.library(at:pickedURL ?? URL(filePath:path),for:viewer,lazily:lazily)
    }
    public func schematicLibrary(at path: String) async throws -> LibraryEditingSession { try await library(at:path) }
    public func pcbLibrary(at path: String) async throws -> LibraryEditingSession { try await library(at:path) }

    public func libraryItems(at path: String) async throws -> [LibraryItem] {
        let model = try await library(at:path).current.document
        return model.order.map { let item = model.items[$0]!; return LibraryItem(name:item.name,description:item.description,storage:item.storageIsPresent ? item.storage : nil,issue:item.issue) }
    }
    /// Part/display mode are view state; selection never changes the stored component root.
    public func libraryScene(at path: String,item: String,part: Int = 1,displayMode: Int = 0) async throws -> (scene: PCBScene,problems: [String]) {
        let session = try await library(at:path), model = await session.current.document
        let matches = model.order.filter { model.items[$0]!.name.caseInsensitiveCompare(item) == .orderedSame }
        guard matches.count == 1 else { throw LibraryError.missingItem(item) }
        let selected = try await session.loadedItem(matches[0])
        return (try LibraryScene.build(selected,part:part,displayMode:displayMode),selected.problems)

    }

    /// A document's session from the store, held by this project until its next eviction pass.
    private func session<D: Sendable>(at path: String, _ open: @escaping @Sendable (Data, DocumentID) async throws -> DocumentSession<D>) async throws -> DocumentSession<D> {
        try await session(at: path, versions: { $0 }, open)
    }
    private func session<S: Sendable, D: Sendable>(at path: String, versions: @escaping @Sendable (S) -> DocumentSession<D>,
                                                   _ open: @escaping @Sendable (Data, DocumentID) async throws -> S) async throws -> S {
        let compiled = sheets.contains { $0.path == path } || mainPCB?.path == path
        return try await store.session(locator(path), path: path, for: owner, project: self, compiled: compiled, versions: versions, open)
    }

    private func locator(_ path: String) -> String {
        if let known = locators[path] { return known }
        let locator = DocumentStore.locator(path)
        locators[path] = locator
        return locator
    }

    /// A snapshot's version as cache keys and compile inputs name it: the document ID it carries and its version token.
    private nonisolated static func versionKey(_ document: DocumentID, _ token: VersionToken) -> String { "\(document.rawValue).\(token)" }

    /// The serial of `session` while it is the open session of `path`; nil once it was evicted or replaced.
    private func serial(of session: any AnyObject & Sendable, at path: String) async -> Int? { await store.serial(of: session, at: locator(path)) }

    /// The serial of the open session of `path`; nil while it is not open.
    private func liveSerial(_ path: String) async -> Int? { await store.liveSerial(locator(path)) }

    /// A document of this project published a new version (any owner's edit, undo or redo, or a file read again with other
    /// bytes): its scenes follow it and, while anyone subscribes, it recompiles after a short delay (a burst of edits compiles
    /// once; a superseded compile is cancelled by the next).
    func documentChanged(_ path: String, _ token: VersionToken) {
        guard !isClosed else { return }
        generation += 1
        // The superseded version's sheet scenes (file and copies) go; the new version's are built on request, from them.
        let prefix = "sheet|\(path)|", superseded = builds.filter { $0.key.hasPrefix(prefix) }
        dropScenes { $0.hasPrefix(prefix) }
        sceneBases.merge(superseded) { $1 }
        yield(.version(path: path, token: token))
        scheduleRecompile()
    }

    private func scheduleRecompile() {
        guard !subscribers.isEmpty else { return }
        cancelCompile()
        compileDue = .now + Self.recompileDelay
        guard !compilesHeld else { return }
        let pause = recompilePause
        recompile = Task(priority: .utility) { [weak self] in
            try? await pause(Self.recompileDelay)
            if !Task.isCancelled { await self?.publishCompiled() }
        }
    }

    /// Editor-ux I1: while a canvas gesture runs (`true`) no compile starts and a due or running one is cancelled; the due one
    /// starts after the delay once released. The app sends holds and releases in order.
    public func holdCompiles(_ held: Bool) {
        guard held != compilesHeld else { return }
        compilesHeld = held
        if held { cancelCompile(); return }
        for request in heldRequests { request.resume() }
        heldRequests = []
        if compiledGeneration != generation { scheduleRecompile() }
    }
    /// Compile requests waiting for the gesture's end (`waitForCompileTurn`).
    private var heldRequests: [CheckedContinuation<Void, Never>] = []
    /// Editor-ux I1: a compile build starts (or starts again) only once no gesture holds compiles and the delay after the last
    /// change passed; true when it waited, so the request reads its inputs again.
    private func waitForCompileTurn() async throws -> Bool {
        var waited = false
        while !isClosed {
            if compilesHeld { await withCheckedContinuation { heldRequests.append($0) } }
            else if let due = compileDue, due > .now { try await Task.sleep(until: due) }
            else { break }
            waited = true
        }
        return waited
    }

    /// Cancels the scheduled compile and the running build of the selected variant's (cancelling a task does not cancel the
    /// detached build it awaits); other requests waiting on that build compile again (`snapshot`). A finished build stays cached.
    private func cancelCompile() {
        recompile?.cancel()
        builds["compiled|" + (selectedVariant?.uppercased() ?? "")]?.task.cancel()
    }

    /// What the project publishes, in order: each document's new version, then the recompiled project.
    public enum Publication: Sendable {
        /// A document published a new version (edit, undo, redo): its scenes and derived data follow it.
        case version(path: String, token: VersionToken)
        /// The compiled project for `variant` (`selectedVariant` when it was compiled) with its inputs and identity, and its
        /// variant matrix, built off the actor.
        case compiled(CompiledSnapshot, VariantMatrix, variant: String?)
        /// Compiling for `variant` failed (a sheet that cannot be read or parsed): the last compiled project published is
        /// stale until a later compile succeeds. A superseded compile (a newer edit or variant selection) publishes nothing.
        case compileFailed(any Error, variant: String?)
    }

    /// The project's publications from now on: document versions and compiled projects for `selectedVariant`. The app
    /// subscribes once per project; the stream ends when the subscriber stops iterating.
    public func publications() -> AsyncStream<Publication> {
        let (stream, continuation) = AsyncStream.makeStream(of: Publication.self)
        guard !isClosed else { continuation.finish(); return stream }
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    /// Whether anyone follows the publications (the app does from opening the project).
    public var hasSubscribers: Bool { !subscribers.isEmpty }

    private func yield(_ publication: Publication) { for subscriber in subscribers.values { subscriber.yield(publication) } }

    /// Selects the variant the publications compile for (nil is Base) and publishes its compiled project.
    public func select(variant name: String?) async {
        // The previous variant's compile (`cancelCompile` reads the selected one).
        cancelCompile()
        selectedVariant = name
        generation += 1
        // Sheet scenes of other variants are dropped (a build still running finishes for whoever waits on it).
        dropScenes { $0.hasPrefix("sheet|") && !$0.hasSuffix("|" + (name ?? "")) }
        await publishCompiled()
    }

    /// Bumped by every edit and variant selection: a publication started before the latest one is stale.
    private var generation = 0
    /// Tests: runs just before a compiled project is checked for staleness and published.
    private var beforePublishing: (@Sendable () async -> Void)?
    func onPublishing(_ hook: @escaping @Sendable () async -> Void) { beforePublishing = hook }

    /// Publishes the compiled project of the selected variant and its variant matrix, or its failure; nothing when this
    /// compile was cancelled or an edit or variant selection came after it started (an older compile finishing last never
    /// reverts a newer one). At utility priority, as every background compile (editor-ux I1).
    private func publishCompiled() async {
        let priority = TaskPriority.utility
        let variant = selectedVariant, started = generation
        let parsed = projectVariants
        let result: Result<(CompiledSnapshot, VariantMatrix), any Error>
        do {
            let snapshot = try await snapshot(variant: variant, priority: priority)
            result = .success((snapshot, try await cancellableDetached(priority: priority) { VariantMatrix(variants: parsed, compiled: snapshot.compiled) }))
        } catch { result = .failure(error) }
        await beforePublishing?()
        guard started == generation, !Task.isCancelled else { return }
        switch result {
        case let .success((snapshot, matrix)): compiledGeneration = started; published = (variant, snapshot); yield(.compiled(snapshot, matrix, variant: variant))
        case let .failure(error): if !(error is CancellationError) { compiledGeneration = started; yield(.compileFailed(error, variant: variant)) }
        }
    }

    /// A project-level derived value and the inputs it was built from: the cached build when `inputs` are unchanged, else a
    /// new build that cancels the superseded one. Another request may replace the build while this one waits (with newer
    /// or older inputs); the caller then gets the replacing build's value and inputs, and compares them with its own. A
    /// cancelled build throws `CancellationError` whatever it built, so a partial value never answers.
    func derived<T: Sendable>(_ typed: DerivedKey<T>, _ inputs: [String], priority: TaskPriority = .userInitiated,
                              _ build: @escaping @Sendable () async throws -> T) async throws -> (inputs: [String], value: T) {
        let key = typed.name
        if builds[key]?.inputs != inputs {
            builds[key]?.task.cancel()
            builds[key] = (inputs, Task.detached(priority: priority) {
                let value: T
                // A cancelled build's error (a connectivity reader that stopped) is its cancellation.
                do { value = try await build() } catch { try Task.checkCancellation(); throw error }
                try Task.checkCancellation()
                return value as any Sendable
            })
        }
        var (built, task) = builds[key]!
        while true {
            do {
                // The key's type names the value's type.
                let value = try await task.value as! T
                // Replaced meanwhile: answer from the build that is current now.
                if let newer = builds[key], newer.task != task { (built, task) = newer; continue }
                return (built, value)
            } catch {
                if let newer = builds[key], newer.task != task, !Task.isCancelled { (built, task) = newer; continue }
                if builds[key]?.task == task { builds[key] = nil }
                throw error
            }
        }
    }

    /// A sheet's scene for a variant (nil is Base) with the sheet model and import problems of the version it was built
    /// from; `key` changes with its inputs. A variant that cannot be applied gives Base with an issue.
    public struct SheetScene: Sendable {
        public let key: String
        public let schematic: Schematic
        /// The sheet session's version `schematic` is (editor-ux I1: the scene, the sheet and the token edits are based on).
        public let version: VersionToken
        public let problems: [String]
        public let scene: SemanticScene
        public let objects: SchematicObjects
        /// The same project text context for edit previews over this scene (the request's: a kept scene's names agree).
        public internal(set) var context: SchematicProjectContext
        public let issue: String?
        /// The names its text lookups asked for (`TextReads`): the project values it depends on.
        let reads: Set<String>
        /// `SchematicProjectContext.clock` it was built at (DF-454).
        let clock: String
    }

    /// Each sheet scene key's project-value token (an input) and the context projection it stands for (DF-354): a build
    /// keeps its token while the names it read keep their values, so a parameter no text reads leaves the scene (and its key)
    /// as it is; Project Properties carries both to the session it reopens (`adoptScenes`).
    private var sceneTokens: [String: SceneToken] = [:]
    private struct SceneToken: Sendable { var token: String, reads: Set<String>, projection: String, inputs: [String] }

    /// The context's parameters named in `reads` (all for nil), project name and document path, as one string.
    static func projection(_ context: SchematicProjectContext, _ reads: Set<String>?) -> String {
        let parameters = context.parameters.filter { reads?.contains($0.key.uppercased()) ?? true }.sorted { $0.key < $1.key }
        // The clock is not here (DF-454): a scene is patched across a clock change (`clockRecords`).
        return ([context.projectName ?? "", context.documentPath ?? ""] + parameters.flatMap { [$0.key, $0.value] }).map { "\($0.utf8.count):\($0)" }.joined()
    }

    private static let clockNames: Set<String> = ["CURRENTDATE", "CURRENTTIME"]

    /// The records whose own text names the clock (`=CurrentTime`, in a `+` expression too), for a patch to draw again at a new
    /// minute (DF-454). A scene is built in full when a project or variant parameter value names the clock (a text may read it
    /// through that name), or when it read the clock and no record names it. Remaining limit: a clock text on the sheet record
    /// itself (the patch refuses it, so a full build) and a clock reached any other way than a parameter value.
    private static func clockRecords(in sheet: Schematic) -> Set<SchematicNodeID> {
        Set(sheet.nodes.ids.filter { id in
            guard let node = sheet.nodes[id] else { return false }
            var texts = [node.properties["TEXT"] ?? ""]
            if case let .text(text) = node.content { texts.append(text) }
            return texts.contains { text in clockNames.contains { text.localizedCaseInsensitiveContains($0) } }
        })
    }

    /// The date `SchematicProjectContext.now` takes; a test sets it.
    var clockSource: @Sendable () -> Date = { .now }
    func setClockSource(_ source: @escaping @Sendable () -> Date) { clockSource = source }

    /// Project Properties reopened the project (same store, same sheet sessions): the finished sheet scenes of `old` for this
    /// project's sheets, with their tokens, before `old` closes. Their inputs are checked at the next request as any build's.
    public func adoptScenes(from old: ProjectSession) async {
        let (kept, tokens) = await old.finishedScenes()
        for (key, build) in kept where builds[key] == nil && sheets.contains(where: { key.hasPrefix("sheet|\($0.path)|") }) {
            guard let built = try? await build.task.value as? SheetScene, builds[key] == nil else { continue }
            builds[key] = build
            count(built.scene, as: key)
            if sceneTokens[key] == nil { sceneTokens[key] = tokens[key] }
        }
    }

    /// The sheet builds that answered a request (their inputs recorded), not one still running.
    private func finishedScenes() -> ([String: (inputs: [String], task: Task<any Sendable, any Error>)], [String: SceneToken]) {
        (builds.filter { $0.key.hasPrefix("sheet|") && sceneTokens[$0.key]?.inputs == $0.value.inputs }, sceneTokens)
    }

    /// The shared scene of a sheet, built off the actor for each sheet version and variant. `copy` (a sheet instance's
    /// unique-ID path) draws that channel copy: its physical designators and its own variant fitting; nil draws the file.
    public func sheetScene(at path: String, variant name: String?, copy: String? = nil) async throws -> SheetScene {
        try await sheetScene(at: path, variant: name, copy: copy, priority: .userInitiated)
    }

    func sheetScene(at path: String, variant name: String?, copy: String?, priority: TaskPriority, currentCompile: Bool = false) async throws -> SheetScene {
        let file = URL(filePath: path).lastPathComponent
        // A copy's designators belong to the session the compiled project read: the project's own path for the file.
        let path = copy == nil ? path : sheets.first { $0.lastPathComponent.caseInsensitiveCompare(file) == .orderedSame }?.path ?? path
        while true {
            let session = try await schematic(at: path)
            guard let serial = await serial(of: session, at: path) else { continue }
            let version = await session.current
            var designators: [SchematicNodeID: String] = [:]
            if let copy {
                // Designators do not depend on the variant: Base when the variant cannot be compiled.
                var found = try? await displayed(variant: name, sheet: path, current: currentCompile)
                if found == nil { found = try await displayed(variant: nil, sheet: path, current: currentCompile) }
                guard let compiled = found else { continue }
                guard let i = compiled.instance(copy: copy, sheet: file) else { throw LibraryError.malformed("No copy \(copy) of \(file) in this project") }
                for c in compiled.components where c.instance == i { designators[c.id] = c.reference }
            }
            // The variant context of a file reads the hierarchy of every sheet: its resolved value is an input too.
            var found: SchematicProjectContext
            let issue: String?
            do { found = try await schematicContext(variant: name, sheet: path, copy: copy, currentCompile: currentCompile); issue = nil } catch {
                found = try await schematicContext(variant: nil, sheet: path)
                issue = "Variant \(name ?? "") not applied, showing Base: \(error)"
            }
            found.now = clockSource(); found.designators = designators
            let context = found, clock = context.clock
            let fitting = context.variant.map { [$0.notFittedUniqueIDs.sorted().joined(separator: ","), $0.alternateUniqueIDs.sorted().joined(separator: ","),
                                                 $0.parameters.map { "\($0.key)=\($0.value.sorted { $0.key < $1.key })" }.sorted().joined(separator: ","),
                                                 $0.issues.joined(separator: ",")].joined(separator: ";") } ?? ""
            let key = "sheet|\(path)|\(copy ?? "")|\(name ?? "")"
            // Project Properties reopens the project over the same sheet session: a changed value of a name the scene's texts
            // read changes its key (DF-354, `sceneTokens`); a full projection's fingerprint names a context not yet read.
            let kept = sceneTokens[key].flatMap { $0.projection == Self.projection(context, $0.reads) ? $0.token : nil }
            let token = kept ?? { let f = Fingerprint(Data(Self.projection(context, nil).utf8)); return "\(f.count):\(String(f.hash, radix: 16))" }()
            let inputs = [Self.versionKey(version.document.schematic.document, version.token), name ?? "", designators.map { "\($0.key.slot)=\($0.value)" }.sorted().joined(separator: ","),
                          fitting, issue ?? "", schematicTheme.rawValue, token, clock]
            let theme = schematicTheme
            // The build of another version with the same other inputs (an edit): its scene is patched (`SchematicSceneBuilder`).
            let previous = (builds[key] ?? sceneBases[key]).flatMap { $0.inputs != inputs && $0.inputs.dropFirst().dropLast() == inputs.dropFirst().dropLast() ? $0.task : nil }
            sceneBases[key] = nil
            let (builtFrom, built): ([String], SheetScene) = try await derived(DerivedKey<SheetScene>(key), inputs, priority: priority) { [designators] in
                try Task.checkCancellation()
                let sheet = version.document.schematic, reads = TextReads()
                var prior = try? await previous?.value as? SheetScene
                // Built at another minute: the texts that read the clock are drawn again with the edit's records (DF-454). When
                // it read the clock and no record names it (read through a parameter, or its text is gone), build in full.
                let moved = prior.map { $0.clock != clock && !$0.reads.isDisjoint(with: Self.clockNames) } ?? false
                let viaParameter = (context.parameters.values + (context.variant?.parameters.values.flatMap(\.values) ?? []))
                    .contains { v in Self.clockNames.contains { v.localizedCaseInsensitiveContains($0) } }
                let stale = moved && !viaParameter ? Self.clockRecords(in: sheet) : []
                if moved && stale.isEmpty { prior = nil }
                if let prior, prior.version == version.token, !moved { return prior }
                let patch = prior.flatMap { p in SchematicSceneBuilder.changedRecords(from: p.schematic, to: sheet).map { (p, $0.union(stale)) } }
                let objects = patch.map { $0.0.objects.updating(to: sheet, touched: $0.1) } ?? SchematicObjects(sheet)
                var text = context.text
                text.reads = reads
                let scene = SchematicSceneBuilder.build(sheet, text: text, sourceName: file, variant: context.variant, designators: designators, theme: theme,
                                                        objects: objects, patching: patch.map { ($0.0.scene, $0.0.schematic, $0.1) })
                // A patched scene read the names of what it built again; those of what it copied are the previous build's.
                let allReads = reads.all.union(patch?.0.reads ?? [])
                // The clock is in the key only for a scene that reads it.
                let keyed = inputs.dropLast() + [allReads.isDisjoint(with: Self.clockNames) ? "" : clock]
                return SheetScene(key: ([key] + keyed).joined(separator: "|"), schematic: sheet, version: version.token,
                                  problems: version.document.problems.map(\.message), scene: scene, objects: objects, context: context, issue: issue,
                                  reads: allReads, clock: clock)
            }
            await checkpoint?("scene \(path)")
            // Built from this request's inputs, the version still current and its session still the open one (not evicted or
            // reopened meanwhile); else build again from the current one.
            if builtFrom == inputs, await session.current.token == version.token, await liveSerial(path) == serial {
                // Counted once finished; a scene larger than the whole limit is not kept.
                if builds[key]?.inputs == inputs {
                    count(built.scene, as: key)
                    sceneTokens[key] = .init(token: token, reads: built.reads, projection: Self.projection(context, built.reads), inputs: inputs)
                }
                var built = built
                built.context = context
                return built
            }
        }
    }

    /// Project parameters and file name, shared by PCB scenes, 3D and CLI text inspection.
    public nonisolated func pcbTextContext(at path: String) -> PCBTextContext {
        .init(parameters: parameters, boardName: URL(filePath: path).lastPathComponent)
    }

    /// The shared 2D scene of a binary or ASCII PCB; its key includes version, masks and text context.
    public func pcbScene(at path: String) async throws -> (key: String, scene: PCBScene) {
        while true {
            guard !isClosed else { throw DocumentStore.OwnerClosed() }
            let binary = Self.isCompoundFile(path)
            let ascii = binary ? nil : try await asciiPcb(at: path), board = binary ? try await pcb(at: path) : nil
            guard let serial = await serial(of: binary ? board! : ascii!, at: path) else { try Task.checkCancellation(); continue }
            guard !isClosed else { throw DocumentStore.OwnerClosed() }
            let m = maskDefaults, text = pcbTextContext(at: path)
            let (version, scene) = try await (binary ? board!.scene(maskDefaults: m, text: text) : ascii!.scene(maskDefaults: m, text: text))
            await checkpoint?("return scene \(path)")
            let latest = binary ? await board!.current.token : await ascii!.current.token
            let live = await liveSerial(path)
            guard !isClosed else { throw DocumentStore.OwnerClosed() }
            guard live == serial, latest == version, maskDefaults.solder == m.solder, maskDefaults.paste == m.paste, pcbTextContext(at: path) == text else { try Task.checkCancellation(); continue }
            // The scene's own context: a kept scene (DF-354) keeps its key.
            return (Self.versionKey(scene.document, version) + "|\(m.solder)|\(m.paste)|" + scene.textContext.key, scene)
        }
    }

    /// Picking on a binary or ASCII PCB's current version (`DocumentSession.picker`), built once per version.
    /// ponytail: two first requests of a version may both build it (7-8 ms on OpenRex); the last one is kept.
    public func pcbPicker(at path: String) async throws -> (version: VersionToken, value: PCBPicker) {
        while true {
            guard !isClosed else { throw DocumentStore.OwnerClosed() }
            let binary = Self.isCompoundFile(path)
            let ascii = binary ? nil : try await asciiPcb(at: path), board = binary ? try await pcb(at: path) : nil
            // The session that answered, as the open one now: a picker belongs to it (a reopened document is another session).
            guard let serial = await serial(of: binary ? board! : ascii!, at: path) else { continue }
            guard let pickerEpoch = await store.pickerEpoch(locator(path), serial: serial) else { continue }
            guard !isClosed else { throw DocumentStore.OwnerClosed() }
            let current = binary ? await board!.current.token : await ascii!.current.token
            // A picker built with other mask defaults (its board ends with them) is built again.
            let m = maskDefaults, text = pcbTextContext(at: path)
            if let cached = await store.picker(locator(path), serial: serial, version: current), cached.board.maskRules.suffix(2).map(\.expansion) == [m.solder, m.paste], cached.scene.textContext.agrees(with: text, over: cached.scene.textReads) {
                await checkpoint?("return cached picker \(path)")
                let latest = binary ? await board!.current.token : await ascii!.current.token
                let live = await liveSerial(path)
                guard !isClosed else { throw DocumentStore.OwnerClosed() }
                guard live == serial, latest == current, maskDefaults.solder == m.solder, maskDefaults.paste == m.paste, pcbTextContext(at: path) == text else { try Task.checkCancellation(); continue }
                return (current, cached)
            }
            let previous = await store.lastPicker(locator(path), serial: serial)
            let built = binary ? try await board!.picker(maskDefaults: m, text: text, reusing: previous) : try await ascii!.picker(maskDefaults: m, text: text)
            await checkpoint?("picker \(path)")
            let latest = binary ? await board!.current.token : await ascii!.current.token
            guard latest == built.version, maskDefaults.solder == m.solder, maskDefaults.paste == m.paste, pcbTextContext(at: path) == text else { try Task.checkCancellation(); continue }
            // Evicted or replaced while building: never install a picker of a gone session; build again from the current one.
            guard await store.install(built.value, version: built.version, at: locator(path), serial: serial, epoch: pickerEpoch) else { try Task.checkCancellation(); continue }
            await checkpoint?("return built picker \(path)")
            let accepted = binary ? await board!.current.token : await ascii!.current.token
            let live = await liveSerial(path)
            guard !isClosed else { throw DocumentStore.OwnerClosed() }
            guard live == serial, accepted == built.version, maskDefaults.solder == m.solder, maskDefaults.paste == m.paste, pcbTextContext(at: path) == text else { try Task.checkCancellation(); continue }
            return built
        }
    }

    /// Tab's connected copper (editor-ux B7, `PCBCopperConnectivity`) on the PCB's current version, by contact, never by net
    /// name; computed off the session actor. Callers drop an answer whose version is not the one they show.
    public nonisolated func connectedCopper(at path: String, from seed: Set<ObjectRef>, level: PCBCopperConnectivity.Level) async throws
        -> (version: VersionToken, value: PCBCopperConnectivity.Result) {
        let (version, picker) = try await pcbPicker(at: path)
        let result = PCBCopperConnectivity.connected(from: seed, level: level, in: picker)
        try Task.checkCancellation()
        return (version, result)
    }

    // MARK: Eviction (step 5)

    /// Drops sheet scenes whose key matches, from the builds and from the scene budget.
    private func dropScenes(where drop: (String) -> Bool) {
        for key in builds.keys where drop(key) { builds[key] = nil; sceneTokens[key] = nil }
        for key in sceneBases.keys where drop(key) { sceneBases[key] = nil }
        for key in scenes.keys where drop(key) { uncount(scenes.removeValue(forKey: key)) }
    }

    /// Counts a finished sheet scene as the most recently used and drops the least recently used past the limit; a scene
    /// larger than the whole limit is not kept.
    private func count(_ scene: PCBScene, as key: String) {
        uncount(scenes.removeValue(forKey: key))
        let images = scene.images
        scenes.insert(Set(images.keys), for: key, bytes: scene.estimatedBytes)
        for (image, bytes) in images { sceneImages[image, default: (bytes, 0)].scenes += 1 }
        while sceneBytes > sceneLimit, let (oldest, held) = scenes.popOldest() { builds[oldest] = nil; uncount(held) }
    }

    private func uncount(_ images: Set<ObjectIdentifier>?) {
        for image in images ?? [] {
            sceneImages[image]?.scenes -= 1
            if sceneImages[image]?.scenes == 0 { sceneImages[image] = nil }
        }
    }

    /// The bytes of finished sheet scenes kept (64 MB by default; tests use less); the least recently used go first.
    public func limitScenes(to bytes: Int) {
        sceneLimit = bytes
        dropScenes { $0.hasPrefix("sheet|") }
    }

    /// The bytes of finished sheet scenes kept now: each scene's own, and each image they draw once.
    public var sceneBytes: Int { scenes.bytes + sceneImages.values.reduce(0) { $0 + $1.bytes } }

    /// Whether a document's session is open (not evicted, or reopened since).
    public func isOpen(_ path: String) async -> Bool { await store.isOpen(path) }

    /// Tests: runs at the points where a concurrent request may replace what a build captured: `evict <path>` before the
    /// eviction is decided, `picker <path>` before a picker is installed, `scene <path>` before a sheet scene is returned,
    /// `compile` between capturing the compile's inputs and building it.
    private var checkpoint: (@Sendable (String) async -> Void)?
    func onCheckpoint(_ hook: @escaping @Sendable (String) async -> Void) { checkpoint = hook }
    /// How a scheduled recompile waits out `recompileDelay`; tests replace it to pass the pause deterministically.
    private var recompilePause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    func onRecompilePause(_ pause: @escaping @Sendable (Duration) async throws -> Void) { recompilePause = pause }

    /// This project's eviction pass: it keeps the documents its open tabs show (`keeping`, document paths) and releases the
    /// rest, which the store evicts when no other owner holds them: those idle for at least `idle` (nil: all at once, under
    /// memory pressure), unedited, with no transaction in flight and no client in control (`DocumentStore.evict`). What the
    /// compile needs is kept; a later request opens the document again.
    public func evict(keeping: Set<String>, idleFor idle: Duration? = nil) async {
        await store.evict(owner, keeping: keeping, idleFor: idle, checkpoint: checkpoint)
    }

    /// A document of this project was evicted: its scenes go with it.
    func documentEvicted(_ path: String) { dropScenes { $0.hasPrefix("sheet|\(path)|") } }

    /// A document of this project was read again from other bytes that cannot be parsed (damaged while evicted): its scenes
    /// go and, while anyone subscribes, the project recompiles, publishing the failure (`compileFailed`).
    func documentFailed(_ path: String) {
        guard !isClosed else { return }
        generation += 1
        dropScenes { $0.hasPrefix("sheet|\(path)|") }
        scheduleRecompile()
    }

    /// Builds, at utility priority, the scenes Net Probe tiles and new tabs ask for: every sheet whose session is open, for
    /// the variant, and the main PCB's when open. Evicted documents are not opened again for it.
    public func warmUp(variant: String?) async {
        for sheet in sheets where !Task.isCancelled {
            guard await isOpen(sheet.path) else { continue }
            _ = try? await sheetScene(at: sheet.path, variant: variant, copy: nil, priority: .utility)
        }
        if let pcb = mainPCB, await isOpen(pcb.path), !Task.isCancelled { _ = try? await pcbScene(at: pcb.path) }
    }

    /// Whether the file starts like a compound file (binary PcbDoc); false for ASCII.
    public nonisolated static func isCompoundFile(_ path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path), let head = try? handle.read(upToCount: 8) else { return false }
        return head.elementsEqual([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
    }
    /// A file's identity (path, size, modification date). Not `URL.resourceValues`: the URL caches them, so a changed file
    /// would keep its old identity.
    nonisolated static func fileIdentity(_ url: URL) throws -> String {
        // Own security-scope access (counts nest), so the settings model releasing its lease cannot cut this stat.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return "\(url.path):\(attributes[.size] ?? -1):\((attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0)"
    }
    /// An installed PcbLib's footprint names from its directory alone (no footprint parsed), off the actor; an entry the
    /// directory marks broken or without storage is left out.
    nonisolated static func footprintNames(_ url: URL) async throws -> Set<String> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let library = try await EditableLibraryArchive(data: Data(contentsOf: url, options: .mappedIfSafe), kind: .pcb, sourceURL: url, loading: .names).original
        return Set(library.order.compactMap { library.items[$0] }.filter { $0.issue == nil && $0.storageIsPresent }.map(\.name))
    }

    /// The shared scene a Net Probe tile is drawn from: its sheet copy's (for the variant) or the main PCB's.
    public func scene(for tile: NetProbe.Tile, variant: String?) async throws -> (key: String, scene: PCBScene) {
        if tile.kind == .layer {
            guard let pcb = mainPCB else { throw LibraryError.malformed("No PCB in this project") }
            return try await pcbScene(at: pcb.path)
        }
        let documents = Set(tile.schematicObjects.map(\.document))
        var checked: (snapshot: CompiledSnapshot.ID, input: CompiledSnapshot.Input)?
        let sheet: URL
        if !documents.isEmpty || tile.instance != nil {
            let snapshot = try await self.snapshot(variant: variant)
            let input: CompiledSnapshot.Input
            if let instance = tile.instance {
                guard snapshot.compiled.graph.sheetOf.indices.contains(instance) else { throw ProbeSearch.Error.staleSnapshot }
                let source = snapshot.compiled.graph.sheetOf[instance]
                guard snapshot.sheets.indices.contains(source) else { throw ProbeSearch.Error.staleSnapshot }
                input = snapshot.sheets[source]
                let placed = snapshot.compiled.instances[instance]
                let copy = placed.channel == nil ? nil : placed.path
                guard copy == tile.copy else { throw ProbeSearch.Error.staleSnapshot }
                if documents.isEmpty, placed.sheet.caseInsensitiveCompare(tile.sheet ?? "") != .orderedSame { throw ProbeSearch.Error.staleSnapshot }
            } else {
                guard documents.count == 1, let document = documents.first,
                      let source = snapshot.sheets.first(where: { $0.document == document }) else { throw ProbeSearch.Error.changedInput(tile.sheet ?? "Probe tile") }
                input = source
            }
            if tile.instance == nil, let copy = tile.copy {
                guard snapshot.compiled.instances.indices.contains(where: { index in
                    let source = snapshot.compiled.graph.sheetOf[index]
                    return snapshot.sheets[source].document == input.document && snapshot.compiled.instances[index].path == copy
                        && snapshot.compiled.instances[index].channel != nil
                }) else { throw ProbeSearch.Error.staleSnapshot }
            }
            // Explicit document identities never fall back to a same-named file.
            guard documents.isEmpty || documents == [input.document] else { throw ProbeSearch.Error.changedInput(input.path) }
            let current = try await sheetEditor(at: input.path).current
            guard current.token == input.version else { throw ProbeSearch.Error.changedInput(input.path) }
            sheet = URL(filePath: input.path); checked = (snapshot.id, input)
        } else {
            // Older decoded tiles have no object IDs or instance: only an unambiguous file name is compatible.
            let candidates = sheets.filter { $0.lastPathComponent.caseInsensitiveCompare(tile.sheet ?? "") == .orderedSame }
            guard candidates.count == 1, let source = candidates.first else { throw LibraryError.malformed("Missing or ambiguous probe sheet: \(tile.sheet ?? "")") }
            sheet = source
        }
        let built = try await sheetScene(at: sheet.path, variant: variant, copy: tile.copy)
        if let checked {
            let current = try await sheetEditor(at: checked.input.path).current
            guard current.token == checked.input.version else { throw ProbeSearch.Error.changedInput(checked.input.path) }
            guard try await self.snapshot(variant: variant).id == checked.snapshot else { throw ProbeSearch.Error.staleSnapshot }
        }
        return (built.key, built.scene)
    }

    /// The navigator's sheet tree: the compiled project's `SheetInstanceGraph` (the selected variant's compile, Base when
    /// that variant cannot be compiled), so navigation follows every sheet-symbol edit the compile sees. The app refreshes it
    /// from each published snapshot (`SchematicSheetNode.hierarchy(_:files:)`). An opened project's first compile: at utility
    /// priority, as every background compile (editor-ux I1).
    public func hierarchy() async throws -> [SchematicSheetNode] {
        let compiled: CompiledProject
        do { compiled = try await snapshot(variant: selectedVariant, priority: .utility).compiled }
        catch where selectedVariant != nil { compiled = try await snapshot(priority: .utility).compiled }
        return SchematicSheetNode.hierarchy(compiled.graph, files: sheets)
    }

    /// The project's netlist options from `[Design]`, Altium's defaults where a key is absent.
    public nonisolated var compileOptions: CompiledProject.Options {
        let design = document.sections.first { $0.name.caseInsensitiveCompare("Design") == .orderedSame }
        func flag(_ key: String, _ fallback: Bool) -> Bool { design?.value(key).map { $0.trimmingCharacters(in: .whitespaces) == "1" } ?? fallback }
        var options = CompiledProject.Options()
        options.scope = .init(hierarchyMode: Int(design?.value("HierarchyMode")?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0)
        options.allowPortNetNames = flag("AllowPortNetNames", false)
        options.allowSheetEntryNetNames = flag("AllowSheetEntryNetNames", true)
        options.appendSheetNumberToLocalNets = flag("AppendSheetNumberToLocalNets", false)
        options.powerPortNamesTakePriority = flag("PowerPortNamesTakePriority", false)
        options.nameNetsHierarchically = flag("NameNetsHierarchically", false)
        if let format = design?.value("ChannelDesignatorFormatString"), !format.isEmpty { options.channelDesignatorFormat = format }
        options.ercConnectionMatrix = document.ercOptions.matrix
        options.ercErrorLevels = document.ercOptions.levels
        // DF-1430: component classes per sheet (a document without the key generates none: unconfirmed default) and by parameter.
        var classSheets = Set<String>()
        for section in document.sections where section.name.lowercased().hasPrefix("document") && section.value("ClassGenCCAutoEnabled")?.trimmingCharacters(in: .whitespaces) == "1" {
            if let path = section.value("DocumentPath"), let name = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last { classSheets.insert(name.lowercased()) }
        }
        if !classSheets.isEmpty { options.componentClassSheets = classSheets }
        let classGen = document.sections.first { $0.name.caseInsensitiveCompare("PrjClassGen") == .orderedSame }
        if classGen?.value("CompClassManualEnabled")?.trimmingCharacters(in: .whitespaces) == "1" { options.componentClassParameters = true }
        return options
    }

    /// The first found PcbDoc: the board the compiled project is compared with.
    public nonisolated var mainPCB: URL? {
        references.first { $0.kind == "pcbdoc" && $0.status == .found }?.candidates.first.map { URL(filePath: $0) }
    }

    /// The compiled project for a variant (nil is Base): `snapshot(variant:)` without its provenance.
    public func compiled(variant name: String? = nil) async throws -> CompiledProject { try await snapshot(variant: name).compiled }

    /// Editor-ux I1: what a sheet's scene reads from the compile (a copy's designators, a variant's values) comes from the last
    /// compile published for `name` that read this sheet's document (an older version of it after an edit), so a reload never
    /// starts or waits for a compile; the app reloads its sheets when the next one lands. Else a compile, at utility priority.
    private func displayed(variant name: String?, sheet path: String, current: Bool = false) async throws -> CompiledProject {
        // Export resolves against current version tokens; interactive reloads may keep the last published compile.
        if !current, let published, published.variant?.uppercased() == name?.uppercased(), let input = published.snapshot.sheets.first(where: { $0.path == path }),
           let session = try? await schematic(at: path), await session.current.document.schematic.document == input.document { return published.snapshot.compiled }
        return try await snapshot(variant: name, priority: .utility).compiled
    }

    /// The compiled project for a variant (nil is Base) with the inputs it was built from and its identity. Each sheet's
    /// connectivity and the PCB side are derived by their document sessions per version (rebuilt only when that document
    /// changes); the project merge is redone; an unchanged project returns the cached snapshot (same identity), and a newer
    /// request cancels a superseded compile. A binary main PCB that fails to load is an issue.
    public func snapshot(variant name: String? = nil, priority: TaskPriority = .userInitiated) async throws -> CompiledSnapshot {
        guard !isClosed else { throw DocumentStore.OwnerClosed() }
        try Task.checkCancellation()
        let variant = try name.map { try document.variant(named: $0) }.map(Self.compileVariant)
        let paths = sheets.map(\.path)
        // An evicted sheet compiles from its retained connectivity and publication token, without opening it again.
        var keptSheets: [(id: DocumentID, version: VersionToken, value: SheetConnectivity)?] = []
        for path in paths {
            let k = try await store.kept(locator(path), path: path, for: owner, project: self)
            keptSheets.append(k.flatMap { k in (k.value as? SheetConnectivity).map { (k.id, k.version, $0) } })
        }
        let sessions = try await withThrowingTaskGroup(of: (Int, DocumentSession<SchematicDocument>?).self) { [keptSheets] group in
            for (i, path) in paths.enumerated() {
                group.addTask {
                    guard keptSheets[i] == nil else { return (i, nil) }
                    // A sheet that cannot be read or parsed fails the compile, named.
                    do { return (i, try await self.schematic(at: path)) } catch where !(error is CancellationError) { throw UnreadableSheet(path: path, error: error) }
                }
            }
            var sessions: [(Int, DocumentSession<SchematicDocument>?)] = []
            for try await s in group { sessions.append(s) }
            return sessions.sorted { $0.0 < $1.0 }.map(\.1)
        }
        var issues: [String] = []
        var board: DocumentSession<PcbDocument>?, keptSide: (id: DocumentID, version: VersionToken, value: PCBSide)?
        // Only a binary board is linked: opening an ASCII one as binary would also leave its failed load shared with the tab
        // that opens it as ASCII meanwhile.
        if let pcb = mainPCB, !Self.isCompoundFile(pcb.path) {
            issues.append("PCB \(pcb.lastPathComponent) not compared: ASCII boards are not linked to the schematics")
        } else if let pcb = mainPCB, let k = try await store.kept(locator(pcb.path), path: pcb.path, for: owner, project: self), let side = k.value as? PCBSide {
            keptSide = (k.id, k.version, side)
        } else if let pcb = mainPCB {
            do { board = try await self.pcb(at: pcb.path) } catch { issues.append("PCB \(pcb.lastPathComponent) not compared: \(error)") }
        }
        // Each input as the snapshot it is (an open session's serial and version, or a kept value's document ID), named by
        // that snapshot alone: the cache key never mixes a captured value with a later incarnation.
        var sheetInputs: [CompiledSnapshot.Input] = [], snapshots: [(serial: Int, version: VersionToken)?] = []
        for (i, (path, session)) in zip(paths, sessions).enumerated() {
            if let k = keptSheets[i] { sheetInputs.append(.init(path: path, document: k.id, version: k.version)); snapshots.append(nil); continue }
            // Evicted or reopened since it was opened above: compile again from what is there now.
            guard let session, let serial = await serial(of: session, at: path) else { return try await snapshot(variant: name, priority: priority) }
            let version = await session.current
            sheetInputs.append(.init(path: path, document: version.document.schematic.document, version: version.token)); snapshots.append((serial, version.token))
        }
        var boardInput: CompiledSnapshot.Input?, boardSnapshot: (serial: Int, version: VersionToken)?
        if let keptSide, let pcb = mainPCB { boardInput = .init(path: pcb.path, document: keptSide.id, version: keptSide.version) }
        else if let pcb = mainPCB, let board {
            guard let serial = await serial(of: board, at: pcb.path) else { return try await snapshot(variant: name, priority: priority) }
            let version = await board.current
            boardInput = .init(path: pcb.path, document: version.document.board.document, version: version.token); boardSnapshot = (serial, version.token)
        }
        let (harnesses, harnessFiles, harnessIssues) = await harnessDefinitions()
        issues += harnessIssues
        let pcbLibraries = references.filter { $0.kind == "pcblib" }
        var footprintNames: Set<String> = [], libraryInputs: [String] = []
        var libraryVersions: [(String, LibraryEditingSession, VersionToken)] = []
        for reference in pcbLibraries {
            guard reference.status == .found, let path = reference.candidates.first else {
                issues.append("PCB library \(reference.path) not checked: \(reference.issue ?? reference.status.rawValue)")
                libraryInputs.append("missing:\(reference.path)"); continue
            }
            do {
                let library = try await library(at: path), version = await library.current
                for id in version.document.order {
                    guard var item = version.document.items[id] else { continue }
                    // A stub (a library tab opened it lazily) is parsed once, as the eager open did: a failure sets its `issue`.
                    if !item.isLoaded { item = try await library.loadedItem(id) }
                    guard item.board != nil, item.issue == nil else {
                        issues.append("PCB library \(reference.path) footprint \(item.name) not checked: \(item.issue ?? "Missing footprint storage")")
                        continue
                    }
                    footprintNames.insert(item.name)
                }
                libraryInputs.append("\(path):\(version.document.document.rawValue):\(version.token)")
                libraryVersions.append((path, library, version.token))
            } catch is CancellationError { throw CancellationError() }
            catch {
                issues.append("PCB library \(reference.path) not checked: \(error)")
                libraryInputs.append("unreadable:\(path)")
            }
        }
        // The enabled installed PcbLibs' names (their directory only), keyed by file identity: a changed file recompiles.
        let published = await store.installedPcbLibraries
        var installedIdentities: [(url: URL, identity: String?)] = []
        for url in published.urls {
            // One access across stat and read (nests with the helpers' own and the model's).
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            installedIdentities.append((url, try? Self.fileIdentity(url)))
            do {
                let identity = try Self.fileIdentity(url)
                let names: Set<String>
                if let cached = installedFootprints[url.path], cached.identity == identity { names = cached.names }
                else { names = try await Self.footprintNames(url); installedFootprints[url.path] = (identity, names) }
                footprintNames.formUnion(names)
                libraryInputs.append("installed:\(identity)")
            } catch is CancellationError { throw CancellationError() }
            catch {
                issues.append("Installed PCB library \(url.lastPathComponent) not checked: \(error)")
                libraryInputs.append("unreadable:\(url.path)")
            }
        }
        for path in published.unavailable {
            issues.append("Installed PCB library \(path) not checked: its saved access does not resolve")
            libraryInputs.append("unavailable:\(path)")
        }
        let checkedFootprints: Set<String>? = pcbLibraries.isEmpty && published.urls.isEmpty && published.unavailable.isEmpty ? nil : footprintNames
        let tokens = sheetInputs.map(\.key), inputs = tokens + [boardInput?.key ?? "-", name?.uppercased() ?? ""] + harnessFiles + libraryInputs
        // Whether every snapshot is still what the project holds: open sessions not evicted or reopened, kept values (or
        // the same bytes reopened) of the same document ID.
        func current() async -> Bool {
            // Installed libraries republished, or a listed file changed, since this compile read them.
            guard await store.installedPcbLibraries.count == published.count else { return false }
            for (url, identity) in installedIdentities where (try? Self.fileIdentity(url)) != identity { return false }
            for (path, library, token) in libraryVersions {
                guard await store.existingLibrary(at: URL(filePath: path)) === library, await library.current.token == token else { return false }
            }
            for (i, path) in paths.enumerated() {
                if let k = keptSheets[i] { if await store.incarnationID(locator(path)) != k.id { return false } }
                else if await liveSerial(path) != snapshots[i]?.serial { return false }
            }
            guard let pcb = mainPCB else { return true }
            if let keptSide { return await store.incarnationID(locator(pcb.path)) == keptSide.id }
            guard let boardSnapshot else { return true }
            return await liveSerial(pcb.path) == boardSnapshot.serial
        }
        await checkpoint?("compile")
        let key = "compiled|" + (name?.uppercased() ?? "")
        let cached = builds[key]?.inputs == inputs
        if !cached, try await waitForCompileTurn() { return try await snapshot(variant: name, priority: priority) }
        let rebuilt = compiledTokens.map { old in zip(old, tokens).count { $0 != $1 } } ?? paths.count
        compiledTokens = tokens
        let options = compileOptions, parameters = document.parameters, variants = variants, project = projectFingerprint, compileID = compileDocument
        let projectName = url.pathExtension.lowercased() == "prjpcb" ? url.lastPathComponent : nil
        let compile: (inputs: [String], value: CompiledSnapshot)
        do { compile = try await derived(DerivedKey<CompiledSnapshot>(key), inputs, priority: priority) { [board, keptSide, keptSheets, snapshots, boardSnapshot, issues, sheetInputs, boardInput] in
            var timing = CompiledProject.Timing()
            var start = ContinuousClock.now
            let connectivity = try await withThrowingTaskGroup(of: (Int, SheetConnectivity).self) { group in
                for (i, session) in sessions.enumerated() {
                    // A superseded build (its version replaced) is never read: it skips its joining phases.
                    group.addTask {
                        guard let session else { return (i, keptSheets[i]!.value) }
                        // The snapshot's version, else this build would answer for inputs it was not made from.
                        let (version, value) = try await session.connectivity()
                        guard version == snapshots[i]?.version else { throw ReplacedInput() }
                        return (i, value)
                    }
                }
                var built: [(Int, SheetConnectivity)] = []
                for try await b in group { built.append(b) }
                return built.sorted { $0.0 < $1.0 }.map(\.1)
            }
            timing.connectivityMS = CompiledProject.ms(since: start)
            timing.rebuiltSheets = rebuilt; timing.cachedSheets = paths.count - rebuilt
            start = ContinuousClock.now
            var side = keptSide?.value
            if let board {
                let (version, value) = try await board.side()
                guard version == boardSnapshot?.version else { throw ReplacedInput() }
                side = value
            }
            timing.pcbMS = CompiledProject.ms(since: start)
            try Task.checkCancellation()
            let inputs = zip(paths, connectivity).map { (name: URL(filePath: $0).lastPathComponent, connectivity: $1) }
            var result = CompiledProject(sheets: inputs, options: options, parameters: parameters, variant: variant, variants: variants, pcb: side,
                                         harnesses: harnesses, footprintNames: checkedFootprints, projectName: projectName,
                                         documentPaths: Dictionary(zip(connectivity, paths).map { ($0.objects.sheet.document, $1) }, uniquingKeysWith: { first, _ in first }))
            WorkCount.record(.compile, compileID)
            result.issues = issues + result.issues
            timing.mergeMS = result.timing.mergeMS
            result.timing = timing
            try Task.checkCancellation()
            return CompiledSnapshot(id: .make(), sheets: sheetInputs, pcb: boardInput, project: project, harnesses: harnessFiles, variant: result.variant,
                                    compiled: result)
        } } catch is ReplacedInput { return try await snapshot(variant: name, priority: priority) }
        // Its build was cancelled for an edit or a gesture (`cancelCompile`), not this request: compile again, after the
        // gesture and the pause (`waitForCompileTurn`).
        catch is CancellationError where !Task.isCancelled { return try await snapshot(variant: name, priority: priority) }
        // Answered from a build of other versions (another request replaced this one's), or a snapshot was replaced while
        // compiling (evicted, reopened, a changed file): compile again from the current ones.
        guard compile.inputs == inputs, await current() else { return try await snapshot(variant: name, priority: priority) }
        var result = compile.value
        if cached { result.compiled.timing = .init(); result.compiled.timing.cachedSheets = paths.count }
        return result
    }
}

/// A compile input changed between its snapshot and the build that read it: the compile starts again.
private struct ReplacedInput: Error {}

/// A compile's sheet that cannot be read or parsed, by file name.
struct UnreadableSheet: Error, CustomStringConvertible {
    let path: String, error: any Error
    var description: String { "\(URL(filePath: path).lastPathComponent): \(error)" }
}

/// Runs `work` on a detached task (user-initiated priority unless given) that is cancelled with the caller: a cancelled
/// caller does not cancel a plain `Task.detached` it awaits.
public func cancellableDetached<T: Sendable>(priority: TaskPriority = .userInitiated, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let task = Task.detached(priority: priority) { try await work() }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
}

extension DocumentSession where Document == SchematicDocument {
    /// The sheet's connectivity of the current version, derived for every version once requested; a superseded build (its
    /// version replaced) skips its joining phases.
    func connectivity() async throws(CommandError) -> (version: VersionToken, value: SheetConnectivity) {
        try await derived(DerivedKey<SheetConnectivity>()) { SheetConnectivity($0.schematic, stopsWhenCancelled: true) }
    }
}

extension DocumentSession where Document == PcbDocument {
    /// The board's electrical facts of the current version, likewise.
    func side() async throws(CommandError) -> (version: VersionToken, value: PCBSide) {
        try await derived(DerivedKey<PCBSide>()) { document in
            // The board's classes, which an edit (Update PCB's class lines) changes; `source` stays the file as read (B1918).
            var side = PCBSide(board: document.board, netClasses: document.board.classes.userNetClasses)
            let identities = document.componentCatalogIdentities
            for (id, component) in zip(document.board.components.ids, side.components) where document.board.components[id]?.includedInBOM == true {
                guard let identity = identities[id.slot] else { continue }
                side.componentCatalogKeys[component.geometryKey] = CompiledProject.catalogKeys(
                    itemGUID: identity.itemGUID, revisionGUID: identity.revisionGUID, library: identity.library, table: identity.table, item: identity.item)
            }
            return side
        }
    }

    /// The 2D scene of the current version and that version, derived for every version once requested, pads in Rule mode
    /// taking `maskDefaults` where no rule applies (`ProjectSession.maskDefaults`).
    /// Retains at most two idle mask/text contexts; concurrent readers pin the contexts they are awaiting.
    /// A version that changes only rows of tracks, arcs, fills or vias patches the last scene this key built, of any version
    /// (Q-P1, `PCBScene(patching:)`); the builder holds that one scene and board until the next replaces them.
    /// A context whose scene reads none of the differing parameters keeps that scene (`agreeingPCBScene`, DF-354).
    public func scene(maskDefaults m: (solder: Int64, paste: Int64), text: PCBTextContext = .init()) async throws(CommandError) -> (version: VersionToken, value: PCBScene) {
        if let kept = await agreeingPCBScene("PCBScene \(m.solder) \(m.paste) ", text: text) { return kept }
        let last = LastBuilt<PCBScene>()
        return try await pcbScene(DerivedKey<PCBScene>("PCBScene \(m.solder) \(m.paste) \(text.key)")) { document in
            let board = document.board.withMaskDefaults(solder: m.solder, paste: m.paste)
            let scene = last.state.withLock { $0 }.flatMap { PCBScene(patching: $0.value, from: $0.board, to: board) }
                ?? PCBScene(board, stopsWhenCancelled: true, text: text)
            // A cancelled full build may be partial.
            if !Task.isCancelled { last.state.withLock { $0 = (board, scene) } }
            return scene
        }
    }

    /// Picking on the current version: its scene, board (with the mask defaults, for inspection) and spatial index (all three
    /// derived for that version). The index builds alongside the scene; a version that changes rows in place patches the last
    /// index built (`SpatialIndex(patching:)`).
    public func picker(maskDefaults m: (solder: Int64, paste: Int64), text: PCBTextContext = .init(), reusing previous: PCBPicker? = nil) async throws -> (version: VersionToken, value: PCBPicker) {
        while true {
            async let indexing = derived(DerivedKey<SpatialIndex>(), orDerive: pcbSpatialIndexBuilder())
            let (version, scene) = try await scene(maskDefaults: m, text: text)
            let (indexed, index) = try await indexing
            // A version published in between: read all three again.
            guard indexed == version, current.token == version else { try Task.checkCancellation(); continue }
            return (version, PCBPicker(scene: scene, board: current.document.board.withMaskDefaults(solder: m.solder, paste: m.paste), index: index, reusing: previous))
        }
    }
}

extension DocumentSession where Document == AsciiPcbDocument {
    /// The 2D scene of the current version, likewise; ASCII boards are read-only previews.
    public func scene(maskDefaults m: (solder: Int64, paste: Int64), text: PCBTextContext = .init()) async throws(CommandError) -> (version: VersionToken, value: PCBScene) {
        if let kept = await agreeingPCBScene("PCBScene \(m.solder) \(m.paste) ", text: text) { return kept }
        return try await pcbScene(DerivedKey<PCBScene>("PCBScene \(m.solder) \(m.paste) \(text.key)")) {
            var scene = PCBScene($0.board.withMaskDefaults(solder: m.solder, paste: m.paste), stopsWhenCancelled: true, text: text)
            scene.issues.append(.init(message: "ASCII read-only preview: unmodelled records remain preserved; typed edits and ASCII 3D are unsupported."))
            return scene
        }
    }

    /// Picking on the current version; ASCII boards are small, so the spatial index is built here.
    public func picker(maskDefaults m: (solder: Int64, paste: Int64), text: PCBTextContext = .init()) async throws -> (version: VersionToken, value: PCBPicker) {
        while true {
            let (version, scene) = try await scene(maskDefaults: m, text: text)
            guard current.token == version else { try Task.checkCancellation(); continue }
            let board = current.document.board.withMaskDefaults(solder: m.solder, paste: m.paste)
            return (version, PCBPicker(scene: scene, board: board, index: SpatialIndex(board)))
        }
    }
}

/// The last complete scene or index a PCB builder made and its board (`DocumentSession.scene`, `pcbSpatialIndexBuilder`,
/// `pcbLiveCheckBuilder`).
final class LastBuilt<Value: Sendable>: Sendable {
    let state = Mutex<(board: Board, value: Value)?>(nil)
}

/// A binary PCB session's spatial index builder (`DerivedKey<SpatialIndex>`): a version whose rows changed in place patches the
/// last index it built (`SpatialIndex(patching:)`, 16 ms instead of 1.1 s on the TI board in Debug).
func pcbSpatialIndexBuilder() -> @Sendable (PcbDocument) async throws -> SpatialIndex {
    let last = LastBuilt<SpatialIndex>()
    return { document in
        let board = document.board
        let index = last.state.withLock { $0 }.flatMap { SpatialIndex(patching: $0.value, from: $0.board, to: board) } ?? SpatialIndex(board)
        last.state.withLock { $0 = (board, index) }
        return index
    }
}
