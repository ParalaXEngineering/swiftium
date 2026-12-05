import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumSession

/// Scripts edit recovered sessions; this verb lists, discards or exports private recovery copies.
func recoveryCommand(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args, options: ["--directory", "--action", "--output"], fileRequired: false)
    guard let directory = arguments.options["--directory"] else { throw CommandError.invalidArgument("recovery requires --directory") }
    let store = RecoveryStore(directory: URL(filePath: directory))
    switch arguments.options["--action"] ?? "list" {
    case "list":
        print(try jsonLine(await store.candidates()))
        for (path, error) in await store.failures.sorted(by: { $0.key < $1.key }) {
            FileHandle.standardError.write(Data("Cannot read recovery snapshot \(path): \(error)\n".utf8))
        }
    case "discard":
        guard let file = arguments.path else { throw CommandError.invalidArgument("discard requires a document path") }
        try await store.discard(path: file.path)
        print(try jsonLine(["discarded": file.path]))
    case "recover":
        guard let file = arguments.path, let path = arguments.options["--output"] else { throw CommandError.invalidArgument("recover requires a file and --output for a new copy; editing scripts also support --recover") }
        let output = URL(filePath: path), documents = DocumentStore()
        switch file.pathExtension.lowercased() {
        case "prjpcb":
            let editor = ProjectParameterEditingSession.openProject(at: file, document: try ProjectDocument(data: Data(contentsOf: file)))
            try await recoveryCopy(editor, store: store, output: output)
        case "schdoc":
            let project = try await ProjectSession.open(document: file, store: documents)
            do { try await recoveryCopy(project.sheetEditor(at: file.path), store: store, output: output); await project.close() }
            catch { await project.close(); throw error }
        case "schlib", "pcblib":
            let owner = DocumentStore.Owner.make()
            do { try await recoveryCopy(documents.library(at: file, for: owner), store: store, output: output); await documents.releaseLibraryOwner(owner) }
            catch { await documents.releaseLibraryOwner(owner); throw error }
        default: throw CommandError.invalidArgument("Use catalog-script --recover for a catalog")
        }
    default: throw CommandError.invalidArgument("Expected recovery action list, recover or discard")
    }
}
/// DF-134: the user's decision for a file an interrupted file-only save left different from its backup (opens refuse until then).
func recoverSaveCommand(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args, flags: ["--restore-backup", "--keep-file"])
    let restore = arguments.flags.contains("--restore-backup")
    guard restore != arguments.flags.contains("--keep-file") else { throw CommandError.invalidArgument("recover-save requires --restore-backup or --keep-file") }
    let resolved = try await InterruptedSave.resolve(at: arguments.file, restore ? .restoreBackup : .keepFile)
    print(try jsonLine(RecoverSaveResult(path: arguments.file.path, resolved: resolved, choice: restore ? "restoreBackup" : "keepFile")))
}
/// Every CLI read of a file the in-place writer can write goes through this: a pending decision refuses with the way out.
func checkedProject(_ url: URL) async throws -> ProjectDocument {
    do { return try ProjectDocument(data: await InterruptedSave.checkedData(at: url)) }
    catch let pending as InterruptedSave {
        throw CommandError.refused(reason: "\(pending.description) Run: swiftium recover-save \(url.path) --restore-backup|--keep-file")
    }
}
private struct RecoverSaveResult: Encodable { let path: String; let resolved: Bool; let choice: String }
private struct RecoveryCopyResult: Encodable { let dirty: Bool; let undoCount: Int; let output: String }
private func recoveryCopy<A: EditingArchive>(_ editor: EditingSession<A>, store: RecoveryStore, output: URL) async throws {
    let backing = await editor.backingURL
    guard DocumentStore.locator(output.path) != backing.path else { throw CommandError.invalidArgument("--output must be a new copy, not the source document") }
    let lease = try await editor.acquireControl(client: "swiftium recovery")
    do {
        try await editor.recover(from: store, as: lease)
        try await editor.save(to: output, as: lease)
        let state = await editor.state()
        print(try jsonLine(RecoveryCopyResult(dirty: state.dirty, undoCount: state.undoCount, output: output.path)))
        try await editor.releaseControl(lease)
    } catch { try? await editor.releaseControl(lease); throw error }
}
