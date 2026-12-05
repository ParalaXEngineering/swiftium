import SwiftiumFileIO
import Foundation
import Synchronization
import AltiumFormats
import AltiumContainer
import SwiftiumModel
import SwiftiumDerived

/// What an `EditingSession` edits and saves through: a file's original snapshot and its preserving writer (a library
/// archive, a sheet).
public protocol EditingArchive: Sendable {
    associatedtype Document: Sendable
    associatedtype Edit: Command where Edit.Document == Document
    /// Refuses `next`, an edit of `current`, unless the writer can save it: the capability check before publication.
    func check(_ next: Document, from current: Document) async throws
    /// The verified bytes the writer saves `document` as.
    func savedData(_ document: Document) async throws -> Data
    /// The same, given `verified`: the bytes this document's own edit already wrote and verified (`WriterOutput`), or nil.
    func savedData(_ document: Document, verified: Data?) async throws -> Data
    /// The same, with the document the check read back from them when it read one (a board's reopen check), for `rebased`.
    func savedDocument(_ document: Document, verified: Data?) async throws -> (bytes: Data, reopened: Document?)
    /// save-base: the document an in-place save of `document` as `bytes` continues from, published in its place with no history
    /// entry (a board rebased on the saved file, so its next edit diffs against it); nil keeps `document` (libraries, sheets).
    func rebased(_ document: Document, saved bytes: Data, reopened: Document?) async throws -> Document?
    /// The bytes of `document` the full writer wrote and verified, for the session's background run after a commit, undo or redo
    /// whose version has none (`EditingSession.verifyInBackground`, plan D7); nil when the archive checks all of it at commit
    /// already (libraries, sheets: no background run).
    func backgroundVerified(_ document: Document) async throws -> Data?
    /// Refuse external asset conflicts before publishing an edit; this performs no writes.
    func checkAssets(_ document: Document, to destination: URL) async throws
    /// Publish external assets needed by the saved document, refusing destination conflicts.
    func saveAssets(_ document: Document, to destination: URL, publication: @escaping SafeWrite.Publication) async throws -> LinkedAssets
    func recoveryArchive(_ data: Data, assets: [String: Data], url: URL) async throws -> (Self, Document)
    func recoveryAssets(_ document: Document) async throws -> [String: Data]
    /// True when no recovery snapshot can be written for `document` (the writer refuses it: a PCB opened by a test with a save gate
    /// off; every gate is on by default, so the app reaches this for no document): the capture is `.clean`
    /// instead of failing, so close and quit still reach the Save / Don't Save decision.
    func recoveryUnavailable(_ document: Document) -> Bool
    func owns(_ document: Document) -> Bool
    /// `document` with what `edits` need loaded first (a library's stubs they touch), in the same transaction: no version of its own.
    func materialized(_ document: Document, for edits: [Edit]) async throws -> Document
    /// `document` after the edits with each materialized item whose content is its parsed original put back as its stub, so a
    /// no-op edit (or a change and its undoing edit) equals its base.
    func unmaterialized(_ document: Document) -> Document
}

extension EditingArchive {
    public func savedData(_ document: Document, verified: Data?) async throws -> Data { try await savedData(document) }
    public func savedDocument(_ document: Document, verified: Data?) async throws -> (bytes: Data, reopened: Document?) { (try await savedData(document, verified: verified), nil) }
    public func rebased(_ document: Document, saved bytes: Data, reopened: Document?) async throws -> Document? { nil }
    public func backgroundVerified(_ document: Document) async throws -> Data? { nil }
    public func checkAssets(_ document: Document, to destination: URL) async throws {}
    public func saveAssets(_ document: Document, to destination: URL) async throws {
        _ = try await saveAssets(document, to: destination, publication: { try $0() })
    }
    public func saveAssets(_ document: Document, to destination: URL, publication: @escaping SafeWrite.Publication) async throws -> LinkedAssets { LinkedAssets() }
    public func recoveryArchive(_ data: Data, assets: [String: Data], url: URL) async throws -> (Self, Document) { throw CommandError.refused(reason: "Recovery is unavailable for this document") }
    public func recoveryAssets(_ document: Document) async throws -> [String: Data] { [:] }
    public func recoveryUnavailable(_ document: Document) -> Bool { false }
    public func owns(_ document: Document) -> Bool { true }
    public func materialized(_ document: Document, for edits: [Edit]) async throws -> Document { document }
    public func unmaterialized(_ document: Document) -> Document { document }
}

public struct EditingState<Document: Sendable>: Sendable {
    public let document: Document
    public let version: VersionToken
    public let dirty, saving, closing: Bool
    public let sequence: UInt64
    public let undoCount, redoCount, historyBytes, trimmedHistory: Int
    /// The full writer's refusal of this version from the session's background run (`EditingSession.verifyInBackground`), nil
    /// before it ran or when it passed; a save of this version refuses with it, an undo leaves it.
    public let writerFailure: String?
    /// The session's last preflight result (`PreparedEdit`), which a preflight on this state records.
    let prepared: PreparedEdit<Document>
    /// The session's value derived from its latest asked version (`VersionMemo`): the Properties board facts.
    let memo: VersionMemo
}

/// One value derived from a version (a whole-board scan), kept for the latest version asked: shared by a session's states, so
/// the Properties listing, its previews and the Via section scan a version once. Tokens name one document within a session.
final class VersionMemo: Sendable {
    private let entry = Mutex<(version: VersionToken, value: any Sendable)?>(nil)
    func value<T: Sendable>(on version: VersionToken, _ make: () -> T) -> T {
        if let kept = entry.withLock({ $0 }), kept.version == version, let value = kept.value as? T { return value }
        let value = make()
        entry.withLock { $0 = (version, value) }
        return value
    }
}

/// The one edit a state's preflight last prepared and checked (`EditingState.preflight` of a board): `apply` of exactly those
/// edits on that version publishes it instead of preparing (and running the writer check) again. At most one entry, taken by
/// the next `apply`; a token names one document within a session (every publication takes a new one), so a matching base is
/// the document it was prepared from.
final class PreparedEdit<Document: Sendable>: Sendable {
    private struct Entry: Sendable { let version: VersionToken, matches: @Sendable (Any) -> Bool, document: Document, bytes: Data? }
    private let entry = Mutex<Entry?>(nil)
    /// Records `document` as `edits` applied to `version`, with the bytes its writer check verified (`WriterOutput`); nil (a
    /// refused preflight) drops the entry.
    func store<Edit: Equatable & Sendable>(_ edits: [Edit], on version: VersionToken, _ document: Document?, bytes: Data? = nil) {
        let new = document.map { Entry(version: version, matches: { ($0 as? [Edit]) == edits }, document: $0, bytes: bytes) }
        entry.withLock { $0 = new }
    }
    /// The prepared document and its verified bytes when `edits` on `version` are the recorded ones; empties the entry either way.
    func take<Edit>(_ edits: [Edit], on version: VersionToken) -> (document: Document, bytes: Data?)? {
        let taken = entry.withLock { value in let old = value; value = nil; return old }
        guard let taken, taken.version == version, taken.matches(edits) else { return nil }
        return (taken.document, taken.bytes)
    }
}

/// Where a full writer run at commit (`PcbConstraintArchive.patched`: the commit check's fallback) leaves the bytes it wrote and
/// verified, for the caller that set `capture` around one edit (`EditingSession.apply`, a Properties preflight). Each command of
/// a transaction ends with its own check on its result (or changes nothing); a check the cheap path decides `drop`s the bytes
/// an earlier command left (they are of an earlier state), so bytes exist only when the transaction's last state-changing
/// command ran the full writer. Never shared across tasks.
final class WriterOutput: Sendable {
    @TaskLocal static var capture: WriterOutput?
    private let bytes = Mutex<Data?>(nil)
    func keep(_ bytes: Data) { self.bytes.withLock { $0 = bytes } }
    func drop() { bytes.withLock { $0 = nil } }
    /// `body` with this capture set, and the bytes its last writer check left.
    static func capturing<T>(_ body: () throws -> T) rethrows -> (T, Data?) {
        let output = WriterOutput()
        let value = try $capture.withValue(output) { try body() }
        return (value, output.bytes.withLock { $0 })
    }
}
public typealias LibraryEditingState = EditingState<EditableLibrary>
extension EditingState where Document == EditableLibrary { public var library: EditableLibrary { document } }
public typealias LibraryEditingSession = EditingSession<EditableLibraryArchive>

/// One authoritative document version/history/save lifecycle (a library or a sheet), shared by viewers and editors.
public actor EditingSession<Archive: EditingArchive> {
    private var archive: Archive
    private var fileArchive: Archive?
    /// Undo can revisit either source archive; each version keeps its own preserving writer.
    private func archive(for document: Archive.Document) -> Archive {
        if let fileArchive, fileArchive.owns(document) { return fileArchive }
        return archive
    }
    private var recovery: RecoveryStore?
    private var recoveryWatcher: Task<Void, Never>?
    /// Versions, history and lease: viewers and derived data (sheet connectivity, scenes) read it; edits go through `apply`.
    nonisolated let session: DocumentSession<Archive.Document>
    /// Keep the picked URL for security-scoped I/O; the store separately canonicalises file identity.
    public let url: URL
    /// Fixed file identity; atomic replacement targets this path while picked grants remain separate.
    public let backingURL: URL
    private var diskBytes: Data
    /// An IntLib's embedded library (`EmbeddedLibrary`): `diskBytes` are the library's, an in-place save writes the IntLib.
    private var embedded: EmbeddedLibrary.Target?
    func embed(_ target: EmbeddedLibrary.Target) { embedded = target }
    private var saving = false
    /// Linked image files this session's saves created beside the sheet (unique names, see `SheetImage.template`): deleted once a
    /// saved document no longer references them. Files that already existed are never owned.
    private var ownedAssets: Set<URL> = []
    private var actions = 0
    private var recoveryWaiters: [CheckedContinuation<Void, Never>] = []
    private func finishAction() {
        actions -= 1
        if actions == 0 { let waiters = recoveryWaiters; recoveryWaiters = []; for waiter in waiters { waiter.resume() } }
    }
    private var closing: UUID?
    private var finished = false
    /// The close completed (`completeClose`); a store drops such an editor and opens a fresh one.
    var isClosed: Bool { finished }
    private var sequence: UInt64 = 0
    private var subscribers: [UUID:AsyncStream<EditingState<Archive.Document>>.Continuation] = [:]
    private nonisolated let prepared = PreparedEdit<Archive.Document>()
    private nonisolated let memo = VersionMemo()
    /// The bytes the edit that published `version` wrote and verified (`WriterOutput`): a save, save check or recovery capture of
    /// that version reuses them instead of running the writer again (`savedData(_:verified:)`). One entry, replaced by the next
    /// published edit.
    private var verified: (version: VersionToken, bytes: Data)?
    /// Whether the entry is empty (tests). It is dropped as soon as the current version is not the one it describes, and after an in-place save.
    var hasVerifiedBytes: Bool { verified != nil }
    private func dropStaleVerified(_ version: VersionToken) { if verified?.version != version { verified = nil } }
    private func verifiedBytes(_ version: VersionToken) -> Data? { verified?.version == version ? verified?.bytes : nil }
    /// The background writer run (plan D7, 1e): after a commit, undo or redo whose dirty version has no verified bytes, the full
    /// writer and its verification run off the actor (`Archive.backgroundVerified`), one run at a time, the latest version wanted
    /// winning (an older run's result is dropped). The bytes of a version still current become its `verified` entry (its save
    /// skips the writer); a refusal is published as the state's `writerFailure` at once, and that version's save, save check and
    /// recovery capture refuse with it instead of running the writer again (`savedData(_:_:_:)`, DF-1110).
    private var backgroundWanted: (version: VersionToken, document: Archive.Document)?
    private var backgroundRunning = false
    private var backgroundWaiters: [CheckedContinuation<Void, Never>] = []
    private var writerFailure: (version: VersionToken, error: any Error)?
    /// Debug: the `WorkCount` id the background run's work counts on (`WorkCount.redirect`), apart from the action that started it.
    public nonisolated let backgroundWork = DocumentID()
    private func verifyInBackground() async {
        let current = await session.current
        guard verifiedBytes(current.token) == nil, await session.isDirty else { return }
        backgroundWanted = (current.token, current.document)
        guard !backgroundRunning else { return }
        backgroundRunning = true
        Task { [weak self] in await self?.runBackgroundWriter() }
    }
    private func runBackgroundWriter() async {
        while let (version, document) = backgroundWanted {
            backgroundWanted = nil
            let archive = archive(for: document), work = backgroundWork
            let result: Result<Data?, any Error> = await Task.detached(priority: .utility) {
                func run() async -> Result<Data?, any Error> { do { return .success(try await archive.backgroundVerified(document)) } catch { return .failure(error) } }
                #if DEBUG
                return await WorkCount.$redirect.withValue(work) { await run() }
                #else
                return await run()
                #endif
            }.value
            guard await session.current.token == version else { continue }
            switch result {
            case .success(let bytes):
                if let bytes, verified?.version != version { verified = (version, bytes) }
                if writerFailure?.version == version { writerFailure = nil }
            case .failure(let error): writerFailure = (version, error); await announce()
            }
        }
        backgroundRunning = false
        let waiters = backgroundWaiters; backgroundWaiters = []; for waiter in waiters { waiter.resume() }
    }
    /// Returns once no background writer run is wanted or running: a save waits for the current version's bytes instead of
    /// running the writer again; tests read the run's counts after it.
    public func awaitBackgroundWriter() async { while backgroundRunning { await withCheckedContinuation { backgroundWaiters.append($0) } } }
    /// The bytes a save, save check or recovery capture writes for `document` (version `version`), after the background run: that
    /// run's refusal when it failed (DF-1110: the writer would refuse the same way; it does not run again, nothing is written),
    /// else `Archive.savedData` over the run's verified bytes (the writer runs there when the version has none).
    private func savedData(_ archive: Archive, _ document: Archive.Document, _ version: VersionToken) async throws -> Data {
        try await savedDocument(archive, document, version).bytes
    }
    /// The same, with the document the check read back (`Archive.savedDocument`), for the save's rebase.
    private func savedDocument(_ archive: Archive, _ document: Archive.Document, _ version: VersionToken) async throws -> (bytes: Data, reopened: Archive.Document?) {
        await awaitBackgroundWriter()
        if let failure = writerFailure, failure.version == version { throw failure.error }
        return try await archive.savedDocument(document, verified: verifiedBytes(version))
    }
    /// `diskBytes` are the file's bytes as read, owned (never a mapping a later writer could change under the in-place check).
    init(archive: Archive,session: DocumentSession<Archive.Document>,url: URL,backingURL: URL,diskBytes: Data) {
        self.archive = archive; self.session = session; self.url = url; self.backingURL = backingURL; self.diskBytes = diskBytes
    }
    deinit { recoveryWatcher?.cancel(); for continuation in subscribers.values { continuation.finish() } }
    public func enableRecovery(_ store: RecoveryStore) async {
        guard recovery == nil else { return }
        recovery = store
        await store.track(backingURL.path) { [weak self] in
            guard let self else { return .unavailable }
            return try await self.recoverySnapshot()
        }
        let versions = await session.publications()
        recoveryWatcher = Task { [weak self] in
            for await _ in versions { await self?.recoveryChanged() }
        }
        // Existing launch snapshots stay untouched until the owner chooses Recover or Discard.
        if await session.isDirty { await store.changed(backingURL.path, dirty: true) }
    }
    private func recoveryChanged() async { if let recovery { await recovery.changed(backingURL.path, dirty: await session.isDirty) } }
    private func recoverySnapshot() async throws -> RecoveryStore.Capture {
        while actions > 0 { await withCheckedContinuation { recoveryWaiters.append($0) } }
        await session.waitForPendingCommits()
        await awaitBackgroundWriter()
        let state = await state()
        guard state.dirty else { return .clean }
        let baseline = diskBytes, archive = archive(for: state.document)
        // The writer cannot save this version (reached only when a test opens the board with a gate off): report clean so the flush removes an older snapshot, which would drop this edit.
        if archive.recoveryUnavailable(state.document) { return .clean }
        let content = try await savedData(archive, state.document, state.version)
        let bookmark = try? SecurityScopedAccess.platform.bookmark(url, writable: true)
        return .snapshot(.init(path: backingURL.path, date: Date(), baseline: baseline, content: content, bookmark: bookmark, assets: try await archive.recoveryAssets(state.document)))
    }
    public func recover(from store: RecoveryStore, as lease: ControlLease? = nil) async throws {
        try checkAvailable(); guard actions == 0, !(await session.isDirty) else { throw CommandError.refused(reason: "Recover requires a clean, idle session") }
        actions += 1; defer { finishAction() }
        let snapshot = try await store.snapshot(path: backingURL.path, baseline: diskBytes)
        let originalArchive = archive(for: await session.current.document)
        let (recoveredArchive, document) = try await originalArchive.recoveryArchive(snapshot.content, assets: snapshot.assets ?? [:], url: url)
        let previousArchive = archive, previousFileArchive = fileArchive
        fileArchive = originalArchive; archive = recoveredArchive
        do { try await session.restoreRecovery(document, as: lease) }
        catch { archive = previousArchive; fileArchive = previousFileArchive; throw error }
        await session.recordOperation("recover", as: lease)
        await enableRecovery(store); await store.acceptRecovery(backingURL.path); await announce()
    }
    public func isCurrentProjectVersion(_ version: VersionToken) async -> Bool where Archive == ProjectParameterArchive {
        guard await session.current.token == version else { return false }
        return (try? Data(contentsOf: backingURL)) == diskBytes
    }
    func adoptSavedProject(_ document: ProjectDocument) async throws where Archive == ProjectParameterArchive {
        try checkAvailable()
        guard actions == 0, try Data(contentsOf: backingURL) == document.originalData else { throw CommandError.refused(reason: "Project changed during membership refresh") }
        actions += 1; defer { finishAction() }
        try await session.replaceClean(document)
        diskBytes = document.originalData
        await announce()
    }
    public var current: DocumentSession<Archive.Document>.Version { get async { await session.current } }
    public func state() async -> EditingState<Archive.Document> {
        while true {
            let captured = sequence, status = await session.status()
            guard captured == sequence else { continue }
            return .init(document:status.version.document,version:status.version.token,dirty:status.dirty,saving:saving,closing:closing != nil,sequence:captured,undoCount:status.undo,redoCount:status.redo,historyBytes:status.bytes,trimmedHistory:status.trimmed,
                         writerFailure:writerFailure.flatMap { $0.version == status.version.token ? String(describing: $0.error) : nil },prepared:prepared,memo:memo)
        }
    }
    public func versionPublications() async -> AsyncStream<DocumentSession<Archive.Document>.Version> { await session.publications() }
    /// Subscribe before reading the initial state. Save/close metadata can change without a new geometry version.
    public func publications() -> AsyncStream<EditingState<Archive.Document>> {
        let (stream,continuation) = AsyncStream.makeStream(of:EditingState<Archive.Document>.self,bufferingPolicy:.bufferingNewest(1))
        let id = UUID(); subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        return stream
    }
    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }
    private func announce() async {
        sequence += 1
        let captured = sequence, value = await state()
        guard captured == sequence else { return }
        for continuation in subscribers.values { continuation.yield(value) }
        await recoveryChanged()
    }
    public func acquireControl(client: String) async throws -> ControlLease { try checkAvailable(); actions += 1; defer { finishAction() }; return try await session.acquireControl(client:client) }
    public func releaseControl(_ lease: ControlLease) async throws { try await session.releaseControl(lease) }
    public func apply(_ edits: [Archive.Edit],base: VersionToken,label: String = "Edit",as lease: ControlLease? = nil) async throws -> TransactionResult {
        try await apply(edits, base: base, label: label, as: lease, controlledBy: nil)
    }
    func apply(_ edits: [Archive.Edit], base: VersionToken, label: String, as lease: ControlLease? = nil,
               controlledBy project: ControlLease?, preparing: (@Sendable () async -> Void)? = nil) async throws -> TransactionResult {
        try checkAvailable(); actions += 1; defer { finishAction() }
        let current = await session.current, destination = backingURL
        let archive = archive(for: current.document)
        guard current.token == base else { throw CommandError.staleVersion(base:base,current:current.token) }
        // Prepared and checked off the actor (editor-ux I1); the commit below validates once more only what the session itself
        // validates (a sheet's writer check runs there alone). A preflight of exactly these edits on this version already prepared it.
        let prepared = prepared.take(edits, on: base)
        let (proposed, bytes) = try await Task.detached(priority:.userInitiated) {
            let start = prepared == nil ? try await archive.materialized(current.document, for: edits) : current.document
            var (proposed, bytes) = try prepared.map { ($0.document, $0.bytes) }
                ?? WriterOutput.capturing { try Transaction(label,base:base,commands:edits).apply(to:start) }
            proposed = archive.unmaterialized(proposed)
            do { try await archive.check(proposed,from:current.document); try await archive.checkAssets(proposed,to:destination) } catch { throw CommandError.refused(reason:String(describing:error)) }
            return (proposed, bytes)
        }.value
        await preparing?()
        let transaction = Transaction(label,base:base,commands:[Publication(document:proposed)])
        let result: TransactionResult
        if let project { result = try await session.apply(transaction, controlledBy: project) }
        else if let lease { result = try await session.apply(transaction,as:lease) } else { result = try await session.apply(transaction) }
        // An edit equal to its base publishes nothing (the result names the base), so its bytes name no version.
        if result.version != base, let bytes { verified = (result.version, bytes) } else { dropStaleVerified(result.version) }
        if result.version != base { await verifyInBackground() }
        await announce(); return result
    }
    /// Pour R2c: publishes `proposed` (prepared and checked by the caller from the version `base`) into the top undo step
    /// (`DocumentSession.apply(joining:)`), with the archive's check and the background writer run of `apply`. Session-internal:
    /// only a follow-up the session derives itself (a repour's delta B) takes this path, never a user's edit. `joining` false
    /// (pour R2d, the Repour Selected / Repour All commands): a step of its own, as an edit.
    func applyJoining(_ proposed: Archive.Document, base: VersionToken, label: String, as lease: ControlLease? = nil, joining: Bool = true) async throws -> TransactionResult {
        try checkAvailable(); actions += 1; defer { finishAction() }
        let current = await session.current
        guard current.token == base else { throw CommandError.staleVersion(base: base, current: current.token) }
        let archive = archive(for: current.document)
        do { try await archive.check(proposed, from: current.document) } catch { throw CommandError.refused(reason: String(describing: error)) }
        let transaction = Transaction(label, base: base, commands: [Publication(document: proposed)])
        let result: TransactionResult
        if joining { result = try await session.apply(joining: transaction, as: lease) }
        else if let lease { result = try await session.apply(transaction, as: lease) } else { result = try await session.apply(transaction) }
        dropStaleVerified(result.version)
        if result.version != base { await verifyInBackground() }
        await announce(); return result
    }

    public func undo(as lease: ControlLease? = nil) async throws -> TransactionResult {
        try checkAvailable(); actions += 1; defer { finishAction() }
        let result: TransactionResult
        if let lease { result = try await session.undo(as:lease) } else { result = try await session.undo() }
        dropStaleVerified(result.version); await verifyInBackground(); await announce(); return result
    }
    public func redo(as lease: ControlLease? = nil) async throws -> TransactionResult {
        try checkAvailable(); actions += 1; defer { finishAction() }
        let result: TransactionResult
        if let lease { result = try await session.redo(as:lease) } else { result = try await session.redo() }
        dropStaleVerified(result.version); await verifyInBackground(); await announce(); return result
    }
    public func discard(base: VersionToken? = nil,as lease: ControlLease? = nil) async throws -> TransactionResult {
        try checkAvailable(); actions += 1; defer { finishAction() }; let result = try await session.discard(base:base,as:lease)
        dropStaleVerified(result.version); await announce(); return result
    }
    public func capability(_ edits: [Archive.Edit],base: VersionToken) async -> String? {
        let current = await session.current
        guard current.token == base else { return "The document changed; reload the draft" }
        do {
            let archive = archive(for: current.document)
            var next = try await archive.materialized(current.document, for: edits); for edit in edits { next = try edit.apply(to:next) }
            next = archive.unmaterialized(next)
            try session.validated(next,from:current.document); try await archive.check(next,from:current.document); try await archive.checkAssets(next,to:backingURL); return nil
        } catch { return String(describing:error) }
    }
    /// Check the existing destination and serialize without publishing any bytes.
    public func preflightSave(as lease: ControlLease? = nil) async throws {
        try checkAvailable()
        try await session.authorizeMutation(as: lease)
        guard DocumentStore.locator(url.path) == backingURL.path else { throw CommandError.refused(reason: "The file target changed since open") }
        let file = embedded?.container.intLib ?? backingURL
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let mode = attributes[.posixPermissions] as? NSNumber, mode.uint16Value & 0o222 != 0,
              FileManager.default.isWritableFile(atPath: file.path) else { throw CommandError.refused(reason: "The file is read-only") }
        try InterruptedSave.checked(file, backups: SafeWrite.backupDirectory) { _ in () }
        if let embedded { _ = try EmbeddedLibrary.accepted(Data(contentsOf: file), embedded, library: diskBytes) }
        else { guard try Data(contentsOf: backingURL) == diskBytes else { throw CommandError.refused(reason: "The file changed on disk") } }
        let current = await session.current, captured = current.document
        try await archive(for: captured).checkAssets(captured, to: backingURL)
        _ = try await savedData(archive(for: captured), captured, current.token)
    }

    public func save(as lease: ControlLease? = nil) async throws { try await save(to:url,as:lease) }
    /// Export to a new destination or replace the current picked file. An unrelated existing destination is refused.
    public func save(to destination: URL,as lease: ControlLease? = nil) async throws { try await save(to:destination,as:lease,closing:nil) }
    func save(as lease: ControlLease? = nil, checkpoint: @escaping @Sendable () async -> Void) async throws { try await save(to:url,as:lease,closing:nil,checkpoint:checkpoint) }
    private func save(to pickedDestination: URL,as lease: ControlLease?,closing token: UUID?,checkpoint: (@Sendable () async -> Void)? = nil) async throws {
        let destination = URL(filePath:DocumentStore.locator(pickedDestination.path))
        let backingURL = backingURL, pickedURL = url
        let samePickedPath = pickedDestination.standardizedFileURL == pickedURL.standardizedFileURL
        let inPlace = destination == backingURL
        guard !samePickedPath || inPlace else { throw CommandError.refused(reason:"The picked file now points to a different file; reopen or export a new copy") }
        if inPlace { guard DocumentStore.locator(pickedURL.path) == backingURL.path else { throw CommandError.refused(reason:"The picked file's target changed since open") } }
        if token == nil { try checkAvailable() } else if closing != token || saving { throw CommandError.refused(reason:"Stale close reservation") }; guard actions == 0 else { throw CommandError.refused(reason:"A command is pending") }
        saving = true
        var created: [URL] = [], staged: Data?
        let projectWrite = archive is ProjectParameterArchive
        if projectWrite { await ProjectFile.acquireWrite(at: destination) }
        do {
        try await session.authorizeMutation(as:lease,closing:token)
        await announce()
        let current = await session.current, captured = current.document
        let archive = archive(for: captured)
        // An embedded library's in-place save checks and replaces its IntLib (`target`), never the cache file.
        let embedded = inPlace ? embedded : nil, target = embedded?.container.intLib ?? destination
        let mode: UInt16?
        if inPlace {
            let attributes = try FileManager.default.attributesOfItem(atPath:target.path)
            guard let value = attributes[.posixPermissions] as? NSNumber,value.uint16Value & 0o222 != 0,FileManager.default.isWritableFile(atPath:target.path) else { throw CommandError.refused(reason:"The file is read-only; export a new copy to retain this work") }
            mode = value.uint16Value
        } else { mode = nil }
        // A torn file with a pending decision (failed save and rollback) is that decision, not "changed on disk".
        if inPlace { try InterruptedSave.checked(target, backups: SafeWrite.backupDirectory) { _ in () } }
        let expected = try embedded.map { try EmbeddedLibrary.accepted(Data(contentsOf: target), $0, library: diskBytes) } ?? diskBytes
        if inPlace { guard try Data(contentsOf:target) == expected else { throw CommandError.refused(reason:"The file changed on disk; save a copy or reopen") } }
        else if FileManager.default.fileExists(atPath:destination.path) { throw CommandError.refused(reason:"Export destination already exists") }
        // The background run's bytes of this version (or its refusal), waiting for a running one; else the writer runs here
        // (never a file the full writer and the reopen check did not pass).
        let (bytes, reopened) = try await savedDocument(archive, captured, current.token)
        staged = bytes
        let written: Data
        if let stream = embedded?.container.stream {
            written = try await Task.detached(priority: .userInitiated) { try EmbeddedLibrary.recompiled(expected, stream: stream, library: bytes) }.value
        } else { written = bytes }
        let publication: SafeWrite.Publication = { publish in
            if let lease { try lease.withPublication(publish) } else { try publish() }
        }
        let assets = try await archive.saveAssets(captured, to: destination, publication: publication)
        created = assets.created
        try Task.checkCancellation()
        let session = session
        // saveStaged rereads the staged file and checks it equals the verified bytes.
        // The destination checks repeat inside the coordination: the verification below runs before it is taken.
        let finalPublication: SafeWrite.Publication = { publish in
            guard DocumentStore.locator(pickedDestination.path) == destination.path else { throw CommandError.refused(reason:"Save destination target changed during save") }
            if inPlace { guard DocumentStore.locator(pickedURL.path) == backingURL.path else { throw CommandError.refused(reason:"The picked file's target changed during save") } }
            if inPlace {
                guard try Data(contentsOf:target) == expected else { throw CommandError.refused(reason:"The file changed during save") }
                let currentMode = try FileManager.default.attributesOfItem(atPath:target.path)[.posixPermissions] as? NSNumber
                guard currentMode?.uint16Value == mode else { throw CommandError.refused(reason:"The file's permissions changed during save") }
            }
            else if FileManager.default.fileExists(atPath:destination.path) { throw CommandError.refused(reason:"Export destination appeared during save") }
            try publication(publish)
        }
        try await InterruptedSave.mapping { try await saveStaged(written,to:target,posixMode:mode,replacing:inPlace,publication:finalPublication) { _ in
            await checkpoint?()
            try Task.checkCancellation()
            guard DocumentStore.locator(pickedDestination.path) == destination.path else { throw CommandError.refused(reason:"Save destination target changed during save") }
            if inPlace { guard DocumentStore.locator(pickedURL.path) == backingURL.path else { throw CommandError.refused(reason:"The picked file's target changed during save") } }
            if inPlace {
                guard try Data(contentsOf:target) == expected else { throw CommandError.refused(reason:"The file changed during save") }
                let currentMode = try FileManager.default.attributesOfItem(atPath:target.path)[.posixPermissions] as? NSNumber
                guard currentMode?.uint16Value == mode else { throw CommandError.refused(reason:"The file's permissions changed during save") }
            }
            else if FileManager.default.fileExists(atPath:destination.path) { throw CommandError.refused(reason:"Export destination appeared during save") }
            try await session.authorizeMutation(as:lease,closing:token)
            try Task.checkCancellation()
        } }
        created = []
        if inPlace {
            ownedAssets.formUnion(assets.created.filter(SheetImage.hasUniqueName))
            for stale in ownedAssets.subtracting(assets.referenced) { try? FileManager.default.removeItem(at: stale); ownedAssets.remove(stale) }
        } else {
            // A copy beside this document now shares the files it references: they are no longer this session's to delete.
            ownedAssets.subtract(assets.referenced)
        }
        if inPlace {
            // save-base: the saved version continues from the bytes just written (`Archive.rebased`). The file is written: a
            // failed rebase keeps the saved version as it is (its next edits still diff against its own source).
            // A save that closes the tab drops the document: no rebase.
            let next = token != nil ? nil : try? await archive.rebased(captured, saved: bytes, reopened: reopened)
            diskBytes = bytes; try await session.markSaved(captured, rebased: next, at: current.token); verified = nil
            if let intLib = embedded?.container.intLib {
                self.embedded?.fingerprint = EmbeddedLibrary.wrote(written, to: intLib)
                // The cache file follows (recovery's baseline, a later reopen); the IntLib is the document.
                try? bytes.write(to: backingURL, options: .atomic)
                await DocumentStore.shared.announceChange(of: intLib)
            }
        }
        await session.recordOperation("save",as:lease)
        if projectWrite { await ProjectFile.releaseWrite(at: destination) }
        saving = false; await announce()
        } catch {
            // Keep the images when the new sheet bytes may have reached the destination (a failure after publication).
            if (try? Data(contentsOf: destination)) != staged { for file in created { try? FileManager.default.removeItem(at: file) } }
            if projectWrite { await ProjectFile.releaseWrite(at: destination) }
            saving = false; await announce(); throw error
        }
    }
    public func reserveClose() async throws -> UUID {
        try checkAvailable(); guard actions == 0 else { throw CommandError.refused(reason:"A command is pending") }
        let pending = UUID(); closing = pending
        do { let token = try await session.reserveClose(); closing = token; await announce(); return token }
        catch { if closing == pending { closing = nil }; throw error }
    }
    public func cancelClose(_ token: UUID) async { if closing == token { await session.cancelClose(token); closing = nil; await announce() } }
    public func discardClose(_ token: UUID) async throws -> TransactionResult {
        guard closing == token else { throw CommandError.refused(reason:"Stale close reservation") }; let result = try await session.discardReserved(token); await announce(); return result
    }
    public func completeClose(_ token: UUID) async throws {
        guard closing == token,!(await session.isDirty) else { throw CommandError.refused(reason:"The document is dirty or the close reservation is stale") }
        await session.completeClose(token)
        closing = nil; finished = true
        for continuation in subscribers.values { continuation.finish() }; subscribers.removeAll()
    }
    public func saveClose(_ token: UUID) async throws {
        guard closing == token else { throw CommandError.refused(reason:"Stale close reservation") }
        try await save(to:url,as:nil,closing:token)
    }
    func retire() async -> Bool {
        if finished { return true }
        guard !saving,actions == 0,closing == nil else { return false }
        let retired = await session.retire()
        if retired { for continuation in subscribers.values { continuation.finish() }; subscribers.removeAll() }
        return retired
    }
    private func checkAvailable() throws {
        guard !finished,!saving,closing == nil else { throw CommandError.refused(reason:"The document is closed, saving or closing") }
    }
}
extension EditingSession: EvictableSession {}

/// Publishes the document `apply` prepared and checked (its base token is checked by the commit).
private struct Publication<Document: Sendable>: Command {
    let document: Document
    func apply(to current: Document) -> Document { document }
}

extension EditableLibraryArchive: EditingArchive {
    public typealias Edit = LibraryEdit
    public func check(_ next: EditableLibrary, from current: EditableLibrary) async throws {
        let next = try await loadedForImages(next)
        try await verify(preservingFile(next),against:next,only:current.changedItems(comparedTo:next))
    }
    public func checkAssets(_ library: EditableLibrary, to destination: URL) async throws {
        try await SheetFile.saveLinkedAssets(linkedImages(library), to: destination, publish: false)
    }
    public func saveAssets(_ library: EditableLibrary, to destination: URL, publication: @escaping SafeWrite.Publication) async throws -> LinkedAssets {
        // An export to another folder takes the stubs' linked images too (they are next to the source file already otherwise).
        let library = library.kind == .schematic && !savesBesideSource(destination) ? try await loaded(library) : library
        return try await SheetFile.saveLinkedAssets(linkedImages(library), to: destination, publication: publication)
    }
    private func linkedImages(_ library: EditableLibrary) throws -> Schematic {
        var images = Schematic()
        for id in library.order {
            guard let sheet = library.items[id]?.schematic else { continue }
            var available = sheet
            available.drawingOrder = sheet.drawingOrder.filter { id in
                guard let node = sheet.nodes[id], node.record == .image,
                      !["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""), let name = node.properties["FILENAME"] else { return false }
                return sheet.imageAssets[name] != nil
            }
            try images.importImages(from: available)
            for id in available.drawingOrder { images.drawingOrder.append(images.nodes.append(sheet.nodes[id]!)) }
        }
        return images
    }
    public func materialized(_ library: EditableLibrary, for edits: [LibraryEdit]) async throws -> EditableLibrary {
        var library = try await loaded(library, items: edits.compactMap(\.itemID))
        // DF-75: a track a drag derives from one owning side-table entries (`insertObject(like:)`) saves with a clone of them
        // (Altium gives the pieces the source's properties): the source's copied template is registered where the archive is.
        var derived: [EditableLibraryItemID: Set<TrackID>] = [:]
        for case let .insertObject(id, _, _, like?) in edits where library.items[id]?.copiedPrimitives[.track(like)] == nil { derived[id, default: []].insert(like) }
        for (id, likes) in derived {
            guard var item = library.items[id] else { continue }
            let captured = try selectionSource(item: id, in: library, objects: likes.map(LibraryObjectID.track))
            for like in likes {
                guard var template = captured.copiedPrimitives[.track(like)] else { continue }
                // SharedUnion membership is not cloned (the derived track does not join the union); only mask entries are.
                template.auxiliary = template.auxiliary.filter { !$0.key.lowercased().hasPrefix("sharedunion") }
                guard !template.auxiliary.isEmpty else { continue }
                guard template.auxiliary.keys.allSatisfy({ $0.lowercased().hasPrefix("extendedprimitiveinformation") }) else {
                    throw CommandError.refused(reason: "A track with custom mask or shape side-table geometry cannot gain connecting tracks")
                }
                item.copiedPrimitives[.track(like)] = template
            }
            try library.items.update(id, to: item)
        }
        return library
    }
    public func savedData(_ library: EditableLibrary) async throws -> Data {
        let library = try await loadedForImages(library)
        let file = try preservingFile(library); try await verify(file,against:library); return file.data
    }
    public func owns(_ document: EditableLibrary) -> Bool { document.document == original.document }
    public func unmaterialized(_ library: EditableLibrary) -> EditableLibrary { restubbed(library) }
    public func recoveryAssets(_ library: EditableLibrary) async throws -> [String: Data] {
        // A SchLib's stubs may link images too: parse them (once, cached) so the snapshot restores them.
        let library = library.kind == .schematic ? try await loaded(library) : library
        var assets: [String: Data] = [:]
        for id in library.order {
            guard let sheet = library.items[id]?.schematic else { continue }
            for nodeID in sheet.drawingOrder {
                guard let node = sheet.nodes[nodeID], node.record == .image,
                      !["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""), let name = node.properties["FILENAME"],
                      let bytes = sheet.imageAssets[name] else { continue }
                assets[name] = bytes
            }
        }
        return assets
    }
    public func recoveryArchive(_ data: Data, assets: [String: Data], url: URL) async throws -> (Self, EditableLibrary) {
        let archive = try await Self(data: data, kind: original.kind, sourceURL: url)
        var model = archive.original
        for id in model.order {
            guard var item = model.items[id], var sheet = item.schematic else { continue }
            for nodeID in sheet.drawingOrder {
                guard let node = sheet.nodes[nodeID], node.record == .image,
                      !["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""), let name = node.properties["FILENAME"],
                      let bytes = assets[name] else { continue }
                sheet.imageAssets[name] = bytes; sheet.imageProblems[name] = nil
            }
            item.schematic = sheet; try model.items.update(id, to: item)
        }
        _ = try await archive.savedData(model)
        return (archive, model)
    }
}

extension EditingSession where Archive == EditableLibraryArchive {
    static func open(data: Data,url: URL,backingURL: URL,loading: EditableLibraryArchive.Loading = .items, document: DocumentID = DocumentID()) async throws -> LibraryEditingSession {
        let kind: EditableLibrary.Kind
        switch url.pathExtension.lowercased() { case "schlib": kind = .schematic; case "pcblib": kind = .pcb; default: throw LibraryError.unsupported("Only existing SchLib/PcbLib files are editable") }
        let archive = try await EditableLibraryArchive(data:data,kind:kind,sourceURL:url,loading:loading,document:document)
        let session = DocumentSession(archive.original,historyLimit:100, historyCost: { $0.historyCost(comparedTo:$1) },validate: { (old,next) throws(CommandError) in try next.validate(unchangedFrom:old) },changes: { $0.changes(to:$1) },equal: { $0.hasSameContent(as:$1) })
        let editing = LibraryEditingSession(archive:archive,session:session,url:url,backingURL:backingURL,diskBytes:archive.container.data)
        if let container = EmbeddedLibrary.container(of: backingURL) {
            await editing.embed(.init(container: container, fingerprint: CatalogReferenceResolver.fingerprint(try Data(contentsOf: container.intLib))))
        }
        return editing
    }
    /// Item `id` of the current version with its content: a never-loaded item parsed on demand (once), nothing published.
    public func loadedItem(_ id: EditableLibraryItemID) async throws -> EditableLibraryItem {
        let model = await session.current.document, archive = archive(for: model)
        guard let item = model.items[id] else { throw CommandError.invalidArgument("Missing library item") }
        if item.isLoaded { return item }
        return try await Task.detached(priority: .userInitiated) { try await archive.loadedItem(id) }.value
    }
    /// eco-place E3 P4: item `id`'s 3D bodies as the opened library stores them (`PcbLibrary.placementBodies`; unsaved body edits
    /// are not seen); none for an item not read from it.
    public func placementBodies(_ id: EditableLibraryItemID) async throws -> [PlacedBody] {
        try archive(for: await session.current.document).placementBodies(id)
    }
    /// The current version with its items among `ids` (all when nil) loaded: a whole-library search or export reads this.
    public func loadedLibrary(items ids: [EditableLibraryItemID]? = nil) async throws -> EditableLibrary {
        let model = await session.current.document, archive = archive(for: model)
        return try await Task.detached(priority: .userInitiated) { try await archive.loaded(model, items: ids) }.value
    }
    public func copyItem(_ id: EditableLibraryItemID) async throws -> LibraryItemCopy {
        let current = await session.current, archive = archive(for: current.document)
        return try await archive.copyItem(id,in:archive.loaded(current.document,items:[id]))
    }
    public func copiedItemDraft(_ copy: LibraryItemCopy,named name: String? = nil,description: String? = nil) async throws -> EditableLibraryItem {
        let fresh = try await copy.freshCopy(), current = await session.current
        return try archive(for: current.document).copiedItem(fresh,in:current.document,named:name,description:description)
    }
    public func selection(item: EditableLibraryItemID,objects: [LibraryObjectID]) async throws -> LibrarySelection {
        let current = await session.current, archive = archive(for: current.document), model = try await archive.loaded(current.document,items:[item])
        return try LibrarySelection(library:model,item:item,objects:objects,source:archive.selectionSource(item:item,in:model,objects:objects))
    }
    func archiveNewItem(named name: String,in model: EditableLibrary) throws -> EditableLibraryItem { try archive(for: model).newItem(named:name,in:model) }
    /// The STEP model of footprint `id`'s body `slot` in the current version (nil when it has none or it cannot be read), for
    /// re-measuring its outline after an X/Y tilt change.
    public func stepPayload(_ id: EditableLibraryItemID,slot: UInt32) async -> Data? {
        let model = await session.current.document, archive = archive(for: model)
        return (try? await archive.loaded(model,items:[id]))?.items[id].flatMap { archive.stepPayload($0,slot:slot) }
    }
    /// The 3D view's input for a footprint as `board` shows it (editor-ux F13): its bodies and the library's embedded models on
    /// a board around it (a PcbLib has none).
    public func input3D(_ id: EditableLibraryItemID,board: Board) async -> PCB3DInput {
        let model = await session.current.document, archive = archive(for: model), item = (try? await archive.loaded(model,items:[id]))?.items[id]
        return archive.input3D(id,board:board,parameters:.footprintBoard(around:PCBScene(board).bounds),item:item)
    }
}

extension PCB3DParameters {
    /// A footprint's board in 3D: Altium's default two copper layers on a 1.6 mm board, reaching a fifth of the footprint's
    /// size (at least 1 mm) beyond its artwork `bounds`.
    static func footprintBoard(around bounds: SceneBounds) -> Self {
        let b = bounds.isEmpty ? SceneBounds(minX:0,minY:0,maxX:0,maxY:0) : bounds, m = max(max(b.width,b.height)*0.2,393_701)
        func mm(_ value: Double) -> Int64 { Int64((value*393_700.787).rounded()) }
        let outline = [(b.minX-m,b.minY-m),(b.maxX+m,b.minY-m),(b.maxX+m,b.maxY+m),(b.minX-m,b.maxY+m)].map {
            ShapeVertex(x:Int64($0.0.rounded()),y:Int64($0.1.rounded()))
        }
        return .init(outline:outline,thicknessTicks:mm(1.6),stack:[
            .init(name:"Top Overlay",layer:PcbLayer(0x0103_0006),kind:.overlay,thicknessTicks:nil),
            .init(name:"Top Solder",layer:PcbLayer(0x0103_000A),kind:.solderMask,thicknessTicks:mm(0.02)),
            .init(name:"Top Layer",layer:PcbLayer(0x0100_0001),kind:.signal,thicknessTicks:mm(0.035)),
            .init(name:"Dielectric 1",layer:PcbLayer(0x0104_0001),kind:.core,thicknessTicks:mm(1.49)),
            .init(name:"Bottom Layer",layer:PcbLayer(0x0100_FFFF),kind:.signal,thicknessTicks:mm(0.035)),
            .init(name:"Bottom Solder",layer:PcbLayer(0x0103_000B),kind:.solderMask,thicknessTicks:mm(0.02)),
            .init(name:"Bottom Overlay",layer:PcbLayer(0x0103_0007),kind:.overlay,thicknessTicks:nil)])
    }
}
