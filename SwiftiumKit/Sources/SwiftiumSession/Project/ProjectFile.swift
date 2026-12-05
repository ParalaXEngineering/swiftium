import AltiumContainer
import AltiumFormats
import Foundation
import Synchronization
import SwiftiumModel

/// Project membership writes are explicit, verified operations. Open sessions remain snapshots until replaced by their host.
public enum ProjectFile {
    private static let controls = Mutex<[String: ControlAuthority]>([:])
    static func control(at url: URL) -> ControlAuthority {
        let path = DocumentStore.locator(url.path)
        return controls.withLock { controls in
            if let control = controls[path] { return control }
            let control = ControlAuthority(); controls[path] = control; return control
        }
    }
    private static let controlSessions = ProjectControls()
    public static func acquireControl(at url: URL, client: String) async throws -> ControlLease {
        try await controlSessions.session(DocumentStore.locator(url.path)).acquireControl(client: client)
    }
    public static func releaseControl(_ lease: ControlLease, at url: URL) async throws {
        try await controlSessions.session(DocumentStore.locator(url.path)).releaseControl(lease)
    }
    public static func revokeControl(at url: URL) async { await controlSessions.session(DocumentStore.locator(url.path)).revokeControl() }
    static func authorizeMutation(at url: URL, as lease: ControlLease) async throws {
        try await controlSessions.session(DocumentStore.locator(url.path)).authorizeMutation(as: lease)
    }
    public static func checkParameters(_ rows: [ProjectParameter]) throws {
        _ = try ProjectDocument.newProject().replacingParameters(rows)
    }
    public static func create(at url: URL, parameters: [ProjectParameter] = ProjectParameter.defaults) async throws -> ProjectDocument {
        let document = try ProjectDocument.newProject().replacingParameters(parameters)
        try await write(document, to: url, expected: nil)
        return document
    }
    public static func add(_ file: URL, to url: URL, document: ProjectDocument, as supplied: ControlLease? = nil) async throws -> ProjectDocument {
        let lease: ControlLease
        if let supplied { lease = supplied } else { lease = try await acquireControl(at: url, client: "Project Membership") }
        do {
            try await authorizeMutation(at: url, as: lease)
            guard FileManager.default.isReadableFile(atPath: file.path), (try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { throw LibraryError.malformed("Add an existing readable file") }
            // A LibPkg compiles its SchLib/PcbLib members only (model files come through search paths).
            guard url.pathExtension.lowercased() != "libpkg" || ["schlib", "pcblib"].contains(file.pathExtension.lowercased()) else {
                throw LibraryError.unsupported("Only a SchLib or PcbLib can be added to a LibPkg")
            }
            let existing = document.resolveDocuments(relativeTo: url.deletingLastPathComponent())
            guard !existing.contains(where: { $0.candidates.contains { DocumentStore.locator($0) == DocumentStore.locator(file.path) } }) else { throw LibraryError.malformed("Document is already in project") }
            let directory = url.deletingLastPathComponent().standardizedFileURL.pathComponents
            let target = file.standardizedFileURL.pathComponents
            guard !(directory + target).contains(where: { $0.contains("\\") }) else { throw LibraryError.unsupported("Project document path components cannot contain backslashes") }
            var common = 0
            while common < min(directory.count, target.count), directory[common] == target[common] { common += 1 }
            let path = (Array(repeating: "..", count: directory.count - common) + target.dropFirst(common)).joined(separator: "\\")
            let uid = try ProjectDocument.documentUniqueID(contentsOf: file)
            let next = try document.addingDocument(path: path, uniqueID: uid)
            try await write(next, to: url, expected: document.originalData, as: lease)
            if supplied == nil { try await releaseControl(lease, at: url) }
            return next
        } catch {
            if supplied == nil { try? await releaseControl(lease, at: url) }
            throw error
        }
    }
    /// B1819: a project sheet renamed from the sidebar: its file moved to `name` (".SchDoc" added when missing) in its folder,
    /// then its `DocumentPath` rewritten; the file moves back if the project write fails. Refused: an invalid name, a file of
    /// that name there or another project document at that path. A case-only rename moves the file too. The sheet symbols
    /// naming it are the caller's (`sheetSymbolEdits`, one undo step per sheet).
    /// `renameSheet`'s checks alone (a refusal's reason is the banner): the file, its new URL, the new `DocumentPath` and
    /// whether only the case changes.
    public static func sheetRenameTarget(section: String, to name: String, in url: URL, document: ProjectDocument) throws(CommandError) -> (old: URL, new: URL, path: String, caseOnly: Bool) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix("."), !name.contains(where: { $0 == "/" || $0 == "\\" || "<>\"|?*:;".contains($0) || $0.isNewline || $0 == "\0" }) else {
            throw CommandError.refused(reason: "Choose a sheet filename without path separators or < > \" | ? * : ;")
        }
        let file = name.lowercased().hasSuffix(".schdoc") ? name : name + ".SchDoc"
        let references = document.resolveDocuments(relativeTo: url.deletingLastPathComponent())
        guard let reference = references.first(where: { $0.section.caseInsensitiveCompare(section) == .orderedSame }), reference.kind == "schdoc",
              reference.status == .found, let path = reference.candidates.first else { throw CommandError.refused(reason: "Only a sheet found on disk can be renamed") }
        let old = URL(filePath: path), new = old.deletingLastPathComponent().appending(path: file)
        // B1852: sheet symbols name a sheet by file name only, so a second sheet of that name would see its symbols renamed too.
        guard !references.contains(where: { $0.kind == "schdoc" && $0.section.caseInsensitiveCompare(section) != .orderedSame
            && $0.candidates.contains { URL(filePath: $0).lastPathComponent.caseInsensitiveCompare(old.lastPathComponent) == .orderedSame } }) else {
            throw CommandError.refused(reason: "Another sheet of the project is also named \(old.lastPathComponent): sheet symbols name a sheet by file name, so rename is refused")
        }
        let caseOnly = old.lastPathComponent.caseInsensitiveCompare(file) == .orderedSame
        guard caseOnly || !FileManager.default.fileExists(atPath: new.path) else { throw CommandError.refused(reason: "\(file) already exists in \(new.deletingLastPathComponent().path)") }
        guard caseOnly || !references.contains(where: { $0.candidates.contains { DocumentStore.locator($0) == DocumentStore.locator(new.path) } }) else {
            throw CommandError.refused(reason: "\(file) is already a document of the project")
        }
        let parts = reference.path.replacingOccurrences(of: "/", with: "\\").split(separator: "\\", omittingEmptySubsequences: false)
        let relative = (parts.dropLast() + [Substring(file)]).joined(separator: "\\")
        return (old, new, relative, caseOnly)
    }

    public static func renameSheet(section: String, to name: String, in url: URL, document: ProjectDocument, as supplied: ControlLease? = nil) async throws -> (document: ProjectDocument, file: URL) {
        let (old, new, relative, caseOnly) = try sheetRenameTarget(section: section, to: name, in: url, document: document)
        guard old.lastPathComponent != new.lastPathComponent else { return (document, old) }
        let next = try document.renamingDocument(section: section, to: relative)
        let lease: ControlLease
        if let supplied { lease = supplied } else { lease = try await acquireControl(at: url, client: "Rename Sheet") }
        // A case-only rename goes through a hidden name: a case-insensitive volume sees the target as the file itself.
        func move(_ from: URL, _ to: URL) throws {
            guard caseOnly else { try FileManager.default.moveItem(at: from, to: to); return }
            let aside = from.deletingLastPathComponent().appending(path: "." + UUID().uuidString + ".SchDoc")
            try FileManager.default.moveItem(at: from, to: aside)
            do { try FileManager.default.moveItem(at: aside, to: to) } catch { try? FileManager.default.moveItem(at: aside, to: from); throw error }
        }
        var moved = false
        do {
            try await authorizeMutation(at: url, as: lease)
            try move(old, new); moved = true
            try await write(next, to: url, expected: document.originalData, as: lease)
            moved = false  // the project names the new file now: a failing release must not move it back
            if supplied == nil { try? await releaseControl(lease, at: url) }
            return (next, new)
        } catch {
            if moved { try? move(new, old) }
            if supplied == nil { try? await releaseControl(lease, at: url) }
            throw error
        }
    }

    /// The edits renaming `old` to `new` (file names) in every sheet symbol file name of `sheet` that names it (by its last path
    /// component, case-insensitively, as `SheetInstanceGraph` resolves them; each `;` part on its own, a folder kept).
    public static func sheetSymbolEdits(in sheet: Schematic, renaming old: String, to new: String) -> [SchematicEdit] {
        sheet.drawingOrder.compactMap { id -> SchematicEdit? in
            guard var node = sheet.nodes[id], node.record == .sheetFileName, case let .text(text) = node.content else { return nil }
            var changed = false
            let parts = text.split(separator: ";", omittingEmptySubsequences: false).map { part -> String in
                let trimmed = part.trimmingCharacters(in: .whitespaces)
                let folder = trimmed.lastIndex { $0 == "\\" || $0 == "/" }.map { trimmed[...$0] } ?? ""
                guard trimmed.dropFirst(folder.count).caseInsensitiveCompare(old) == .orderedSame else { return String(part) }
                changed = true; return folder + new
            }
            guard changed else { return nil }
            let renamed = parts.joined(separator: ";")
            node.content = .text(renamed); node.properties["TEXT"] = renamed
            return .replace(id, node)
        }
    }

    public static func remove(section: String, from url: URL, document: ProjectDocument, as supplied: ControlLease? = nil) async throws -> ProjectDocument {
        let lease: ControlLease
        if let supplied { lease = supplied } else { lease = try await acquireControl(at: url, client: "Project Membership") }
        do {
            try await authorizeMutation(at: url, as: lease)
            let next = try document.removingDocument(section: section)
            try await write(next, to: url, expected: document.originalData, as: lease)
            if supplied == nil { try await releaseControl(lease, at: url) }
            return next
        } catch {
            if supplied == nil { try? await releaseControl(lease, at: url) }
            throw error
        }
    }
    static func write(_ document: ProjectDocument, to picked: URL, expected: Data?, as lease: ControlLease? = nil, checkpoint: (@Sendable () async -> Void)? = nil) async throws {
        // `create` makes a PrjPcb; membership changes also write a LibPkg.
        guard picked.pathExtension.lowercased() == "prjpcb" || expected != nil && picked.pathExtension.lowercased() == "libpkg" else { throw LibraryError.malformed("Project filename must end in .PrjPcb") }
        let destination = URL(filePath: DocumentStore.locator(picked.path))
        await writes.acquire(destination.path)
        do {
            try await writeLocked(document, picked: picked, destination: destination, expected: expected, as: lease, checkpoint: checkpoint)
            await writes.release(destination.path)
        } catch {
            await writes.release(destination.path)
            throw error
        }
    }
    static func queuedWrites(for url: URL) async -> Int { await writes.queued(DocumentStore.locator(url.path)) }
    static func acquireWrite(at destination: URL) async { await writes.acquire(destination.path) }
    static func releaseWrite(at destination: URL) async { await writes.release(destination.path) }
    private static let writes = ProjectWrites()
    private static func writeLocked(_ document: ProjectDocument, picked: URL, destination: URL, expected: Data?, as lease: ControlLease? = nil, checkpoint: (@Sendable () async -> Void)?) async throws {
        let mode: UInt16?
        if expected != nil {
            mode = (try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber)?.uint16Value
            guard let mode, mode & 0o222 != 0, FileManager.default.isWritableFile(atPath: destination.path) else { throw LibraryError.unsupported("Project is read-only") }
        } else { mode = nil }
        @Sendable func check() throws {
            try Task.checkCancellation()
            guard DocumentStore.locator(picked.path) == destination.path else { throw LibraryError.malformed("Project target changed") }
            if let expected {
                guard try Data(contentsOf: destination) == expected else { throw LibraryError.malformed("Project changed on disk; reopen before changing membership") }
                let current = (try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber)?.uint16Value
                guard current == mode else { throw LibraryError.malformed("Project permissions changed") }
            } else if FileManager.default.fileExists(atPath: destination.path) { throw LibraryError.malformed("Project destination already exists") }
        }
        try check()
        let bytes = document.preservingData()
        guard try ProjectDocument(data: bytes).preservingData() == bytes else { throw LibraryError.malformed("Project verification failed") }
        // The last check runs inside the publication, coordinated with cooperating writers (`SafeWrite`'s commit).
        try await InterruptedSave.mapping { try await saveStaged(bytes, to: destination, posixMode: mode, replacing: expected != nil, publication: { publish in
            try check()
            if let lease { try lease.withPublication(publish) } else { try publish() }
        }) { _ in try check(); if let lease { try await authorizeMutation(at: destination, as: lease) }; await checkpoint?(); try check(); if let lease { try await authorizeMutation(at: destination, as: lease) } } }
    }
}


// Hold the per-file lease across staging awaits; actor isolation alone is reentrant.
// Other processes: coordinated writers wait for the final check and rename; ponytail: uncoordinated ones can still race them.
private actor ProjectWrites {
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    func acquire(_ path: String) async {
        if waiting[path] == nil { waiting[path] = []; return }
        await withCheckedContinuation { waiting[path, default: []].append($0) }
    }
    func queued(_ path: String) -> Int { waiting[path]?.count ?? 0 }
    func release(_ path: String) {
        if waiting[path]?.isEmpty == false { waiting[path]!.removeFirst().resume() }
        else { waiting[path] = nil }
    }
}

// One control scope per canonical project, including sessions opened through different stores.
// ponytail: process-local control; disk conflict checks still guard other processes.
private actor ProjectControls {
    private var sessions: [String: DocumentSession<Bool>] = [:]
    func session(_ path: String) -> DocumentSession<Bool> {
        if let session = sessions[path] { return session }
        let session = DocumentSession(false, control: ProjectFile.control(at: URL(filePath: path))); sessions[path] = session; return session
    }
}

extension ProjectSession {
    /// A sheet of the project (but `renamed`) holding sheet symbols that name `old`, with the edits renaming them to `new`.
    public struct SymbolParent: Sendable {
        public let file: String
        let editor: SheetEditingSession
        let edits: [SchematicEdit]
        public let dirty: Bool
    }
    /// B1819: the project's sheets (but `renamed`) with a sheet symbol naming `old` (file name); a sheet that cannot be read throws.
    public func symbolParents(naming old: String, to new: String, excluding renamed: URL) async throws -> [SymbolParent] {
        var parents: [SymbolParent] = []
        for sheet in references where sheet.kind == "schdoc" && sheet.status == .found {
            guard let file = sheet.candidates.first, DocumentStore.locator(file) != DocumentStore.locator(renamed.path) else { continue }
            let editor = try await sheetEditor(at: file), version = await editor.current
            let edits = ProjectFile.sheetSymbolEdits(in: version.document.schematic, renaming: old, to: new)
            if !edits.isEmpty { parents.append(SymbolParent(file: URL(filePath: file).lastPathComponent, editor: editor, edits: edits, dirty: await editor.state().dirty)) }
        }
        return parents
    }
    /// Applies each parent's symbol edits and saves it (no undo step is kept for the user: the file is clean, rename back = Rename
    /// again). A failure undoes and saves the parents done so far and rethrows.
    public static func saveRenamedSymbols(_ parents: [SymbolParent]) async throws {
        var done: [SymbolParent] = []
        do {
            for parent in parents {
                _ = try await parent.editor.apply(parent.edits, base: await parent.editor.current.token, label: "Rename Sheet")
                done.append(parent)
                try await parent.editor.save()
            }
        } catch {
            await rollBackSymbols(done)
            throw error
        }
    }
    /// Reverts and saves the parents (their last step is the symbol rename).
    public static func rollBackSymbols(_ parents: [SymbolParent]) async {
        for parent in parents.reversed() { _ = try? await parent.editor.undo(); try? await parent.editor.save() }
    }
}
