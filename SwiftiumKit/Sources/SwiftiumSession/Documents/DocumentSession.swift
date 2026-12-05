import Foundation
import Synchronization
import SwiftiumModel
import SwiftiumDerived

/// One open document (Architecture 5.2, 8): owns which immutable version is current and
/// the undo history. Undo returns to the previous version; it never runs a reverse command.
///
/// The document has one controller at a time (dev plan section 4): the local user, or the
/// external client holding the lease. Methods without a lease act for the local user; those
/// taking `as lease:` act for the client and are logged. Headless callers (CLI on a file,
/// tests) acquire the lease themselves; nothing is shown.
public actor DocumentSession<Document: Sendable> {
    public struct Version: Sendable {
        public let token: VersionToken
        public let document: Document
        /// When the session published this version: taken as it becomes current, before any
        /// derived build for it starts (gate G1 times publication with it).
        public let published: ContinuousClock.Instant
    }

    /// Label of one undo or redo step; `client` names the external client that made it.
    public struct HistoryEntry: Hashable, Codable, Sendable {
        public var label: String
        public var client: String?
        public init(label: String, client: String? = nil) {
            self.label = label
            self.client = client
        }
    }

    public private(set) var current: Version
    private var undoStack: [(entry: HistoryEntry, document: Document, cost: Int)] = []
    private var redoStack: [(entry: HistoryEntry, document: Document, cost: Int)] = []
    private var lastToken: UInt64 = 1
    /// The first version's token (`lastToken`'s start): the document the session was opened with. Every later publish, an undo
    /// back to it included, has a new token.
    public nonisolated static var openedVersion: VersionToken { VersionToken(1) }
    /// Pour R2c: whether a joined commit (`apply(joining:)`) may land: only with no redo, where the top undo step's result is the
    /// current version (after an undo, or a redo with more to redo, it would join a step it did not start from and drop the redo).
    var joinable: Bool { redoStack.isEmpty }

    private let control: ControlAuthority
    private var lease: ControlLease? { control.lease }
    public private(set) var userViewport = Viewport()
    /// The lease holder's own viewport; the UI may follow it. Nil when no client holds control.
    public private(set) var clientViewport: Viewport?
    /// The last `logLimit` external commands and their results, oldest first. Results are the JSON a client received, so
    /// an unbounded log grew with every query of a long MCP session; only tests read it.
    public static var logLimit: Int { 1000 }
    public private(set) var log: [SessionLogEntry] = [] {
        didSet { if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) } }
    }

    /// Builders of the derived data kept for every published version, by `DerivedKey` name. A name, not
    /// `ObjectIdentifier`: metadata identity differs between module copies, and a name keeps the key
    /// stable and the failure explicit (the cast below).
    private var builders: [String: @Sendable (Document) async throws -> any Sendable] = [:]
    /// The derived data of the current version, built or being built, by key, with the version it
    /// is built from.
    private var derived: [String: (version: VersionToken, build: Task<DerivedResult<any Sendable>, Never>)] = [:]
    private var idlePCBScenes = ByteLRU<String, Bool>(limit: 2)
    private var pcbSceneUsers: [String: Int] = [:]
    private var discardPCBScenesWhenIdle: Set<String> = []
    private var pcbSceneBuilds = 0
    var pcbSceneCacheState: (idleContexts: Int, activeContexts: Int, waiters: Int, builders: Int, results: Int, builds: Int) {
        return (idlePCBScenes.count, pcbSceneUsers.count, pcbSceneUsers.values.reduce(0, +),
                builders.keys.count { $0.hasPrefix("PCBScene ") }, derived.keys.count { $0.hasPrefix("PCBScene ") }, pcbSceneBuilds)
    }
    /// Subscribers to `publications()`.
    private var subscribers: [UUID: AsyncStream<Version>.Continuation] = [:]

    private let validate: @Sendable (Document, Document) throws(CommandError) -> Void
    private let changes: @Sendable (Document, Document) -> ChangeSet
    private let equal: (@Sendable (Document, Document) -> Bool)?
    /// `isDirty`'s test against the saved version: whether two versions save the same file (`equal` unless the init gives it; a
    /// PCB's `repoured` rounds publish but save nothing, DF-1541).
    private let sameFile: (@Sendable (Document, Document) -> Bool)?
    private var saved: Document?
    private let historyCost: @Sendable (Document, Document) -> Int
    public let historyLimit: Int
    public var historyBytes: Int { saturatingAdd(undoStack.reduce(0) { saturatingAdd($0, $1.cost) }, redoStack.reduce(0) { saturatingAdd($0, $1.cost) }) }
    private func saturatingAdd(_ a: Int, _ b: Int) -> Int { let sum = a.addingReportingOverflow(b); return sum.overflow ? Int.max : sum.partialValue }
    public private(set) var trimmedHistory = 0
    private var dirtyCache: Bool?
    public var isDirty: Bool {
        if let dirtyCache { return dirtyCache }
        let value = saved.flatMap { saved in sameFile.map { !$0(current.document, saved) } } ?? edited
        dirtyCache = value; return value
    }
    public var hasPendingCommits: Bool { pendingCommits > 0 }
    /// The validation every transaction meets (a sheet's writer check), for capability queries.
    public nonisolated func validated(_ next: Document, from current: Document) throws(CommandError) { try validate(current, next) }

    public init(_ document: Document, historyLimit: Int = .max,
                historyCost: @escaping @Sendable (Document, Document) -> Int = { _, _ in 0 },
                validate: @escaping @Sendable (Document, Document) throws(CommandError) -> Void = { _, _ in },
                changes: @escaping @Sendable (Document, Document) -> ChangeSet = { _, _ in .init() },
                equal: (@Sendable (Document, Document) -> Bool)? = nil, sameFile: (@Sendable (Document, Document) -> Bool)? = nil,
                control: ControlAuthority = .init()) {
        self.control = control
        self.historyLimit = max(0, historyLimit); self.historyCost = historyCost; self.validate = validate; self.changes = changes
        self.equal = equal; self.sameFile = sameFile ?? equal; saved = equal == nil ? nil : document
        current = Version(token: VersionToken(lastToken), document: document, published: .now)
    }

    deinit { for subscriber in subscribers.values { subscriber.finish() } }

    /// Every version published from now on (edit, undo, redo), the newest kept while a
    /// subscriber is busy. Ends when the subscriber stops iterating or the session goes away.
    public func publications() -> AsyncStream<Version> {
        let (stream, continuation) = AsyncStream.makeStream(of: Version.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    /// Most recent last.
    public var undoHistory: [HistoryEntry] { undoStack.map(\.entry) }
    public var redoHistory: [HistoryEntry] { redoStack.map(\.entry) }

    /// The external client in control, or nil when the local user is.
    public var controller: String? { lease?.client }

    /// Transactions being prepared or published; a session with one in flight is never retired.
    private var pendingCommits = 0
    private var commitWaiters: [CheckedContinuation<Void, Never>] = []
    func waitForPendingCommits() async {
        while pendingCommits > 0 { await withCheckedContinuation { commitWaiters.append($0) } }
    }
    private func finishCommit() {
        pendingCommits -= 1
        if pendingCommits == 0 { let waiters = commitWaiters; commitWaiters = []; for waiter in waiters { waiter.resume() } }
    }
    private var closeReservation: UUID?
    /// Retired by its project (evicted): it answers queries still, but refuses every edit and lease from then on.
    public private(set) var isRetired = false

    /// An edit, undo or redo was ever published (a `refresh` is none: it only re-reads what the file refers to).
    private var edited = false

    /// Retires the session if it can be dropped and read again: never edited (no edit, undo or redo ever published), no
    /// transaction in flight, no client in control. Atomic: an edit starting later is refused.
    public func retire() -> Bool {
        guard !isRetired else { return true }
        guard !isDirty, pendingCommits == 0, lease == nil, closeReservation == nil else { return false }
        isRetired = true
        return true
    }

    /// A separately saved project membership change replaces a clean baseline, never pending edits or an active lease.
    func replaceClean(_ document: Document, as lease: ControlLease? = nil) throws(CommandError) {
        try checkControl(lease)
        guard !isDirty, pendingCommits == 0, closeReservation == nil else { throw .refused(reason: "Reload requires a clean, idle document") }
        undoStack = []; redoStack = []; saved = document
        publish(document)
    }

    /// Publishes `refresh` of the current version (and of every undo and redo step) as a new version, without a history entry
    /// and without counting as an edit: for what the document reads from outside its file (linked images once access
    /// changed). Its tables and object IDs stay. Skipped (false) while a transaction is prepared or a client is in control
    /// (it would make their base stale), for a retired session, and when it changes content (that is an edit). The saved
    /// version is refreshed too, so a discard keeps what was re-read.
    @discardableResult
    public func refresh(_ refresh: @Sendable (Document) -> Document) -> Bool {
        guard !isRetired, closeReservation == nil, pendingCommits == 0, lease == nil else { return false }
        // Every refreshed version keeps its own content, or the refresh would rewrite the history or the saved version.
        let same = { (old: Document, new: Document) in self.equal?(old, new) ?? true }
        let next = refresh(current.document), base = saved.map(refresh)
        var undo = undoStack, redo = redoStack
        for i in undo.indices { undo[i].document = refresh(undo[i].document) }
        for i in redo.indices { redo[i].document = refresh(redo[i].document) }
        guard same(current.document, next), saved.map({ same($0, base!) }) ?? true,
              zip(undoStack, undo).allSatisfy({ same($0.document, $1.document) }), zip(redoStack, redo).allSatisfy({ same($0.document, $1.document) })
        else { return false }
        undoStack = undo; redoStack = redo; saved = base
        publish(next)
        return true
    }

    // MARK: Local user

    /// Applies a transaction based on the current version and publishes the result.
    @discardableResult
    public func apply(_ transaction: Transaction<Document>) async throws(CommandError) -> TransactionResult {
        try checkControl(nil)
        return try await commit(transaction, lease: nil)
    }

    /// Pour R2c: applies `transaction` (its base current, as `apply`) into the top undo step instead of a new one, so one undo
    /// reverts that step's edit and this together and one redo replays both; a new step when the history is empty. For a
    /// follow-up the session derives from the step (a repour's delta B), never for a user edit. Refused as stale while a redo
    /// stands (`joinable`): it would join a step it did not start from and drop the redo.
    @discardableResult
    public func apply(joining transaction: Transaction<Document>, as lease: ControlLease? = nil) async throws(CommandError) -> TransactionResult {
        guard let lease else { try checkControl(nil); return try await commit(transaction, lease: nil, joining: true) }
        return try await external(lease, transaction.label) { () async throws(CommandError) in try await commit(transaction, lease: lease, joining: true) }
    }

    func apply(_ transaction: Transaction<Document>, controlledBy project: ControlLease) async throws(CommandError) -> TransactionResult {
        try checkControl(nil)
        return try await commit(transaction, lease: nil, controlledBy: project)
    }

    @discardableResult
    public func undo(onlyIf allowed: @Sendable (Document) -> Bool = { _ in true }) throws(CommandError) -> TransactionResult {
        try checkControl(nil)
        let result = try control.withMutation(nil) { () throws(CommandError) in try step(from: &undoStack, to: &redoStack, ifEmpty: .nothingToUndo, onlyIf: allowed) }
        trimHistory(); return result
    }

    @discardableResult
    public func redo() throws(CommandError) -> TransactionResult {
        try checkControl(nil)
        let result = try control.withMutation(nil) { () throws(CommandError) in try step(from: &redoStack, to: &undoStack, ifEmpty: .nothingToRedo) }
        trimHistory(); return result
    }

    /// Viewing is always allowed, also while a client holds control.
    public func run<Q: Query>(_ query: Q) throws(CommandError) -> Q.Output where Q.Document == Document {
        try query.run(on: current.document)
    }

    public func setViewport(_ viewport: Viewport) { userViewport = viewport }

    // MARK: Derived data (Architecture 4)

    /// Keeps `T` for every published version from now on: `build` runs on a background task for the current version now, and
    /// for each later version once asked (editor-ux I1: a burst of edits, or a gesture, builds nothing until a compile asks); a
    /// publication cancels the build of the version it replaces. Deriving a key again replaces its builder.
    public func derive<T: Sendable>(_ key: DerivedKey<T>, _ build: @escaping @Sendable (Document) async throws -> T) {
        builders[key.name] = { try await build($0) }
        startBuild(key.name)
    }

    /// The build of `key` for the version current now, waited for: `.ready` or `.failed` for that version, or
    /// `.superseded` when a newer version (or a new builder) replaced it meanwhile, whose build the caller may ask for
    /// again. `build` is registered first (as `derive`) when nothing is derived under `key` yet. Cancelling the caller
    /// stops only its wait: the build is shared and goes on for the other callers (only a newer version cancels it).
    public func result<T: Sendable>(_ key: DerivedKey<T>, orDerive build: @escaping @Sendable (Document) async throws -> T) async -> DerivedResult<T> {
        if builders[key.name] == nil { derive(key, build) }
        return await result(key.name, as: T.self)
    }

    /// `T` of the current version and that version, waiting through superseded builds; a failed build throws.
    public func derived<T: Sendable>(
        _ key: DerivedKey<T>, orDerive build: @escaping @Sendable (Document) async throws -> T
    ) async throws(CommandError) -> (version: VersionToken, value: T) {
        if builders[key.name] == nil { derive(key, build) }
        return try await value(key.name, as: T.self)
    }

    /// Stops `name`'s build and forgets its builder and value: a waiter answers `.superseded` (then not derived), a later
    /// `orDerive` ask registers it again.
    func dropDerived(_ name: String) { builders[name] = nil; derived.removeValue(forKey: name)?.build.cancel() }

    /// Pins a PCB context through every version retry; only idle contexts participate in the two-slot LRU.
    func pcbScene(_ key: DerivedKey<PCBScene>, orDerive build: @escaping @Sendable (Document) async throws -> PCBScene) async throws(CommandError) -> (version: VersionToken, value: PCBScene) {
        precondition(key.name.hasPrefix("PCBScene "))
        guard !Task.isCancelled else { throw .refused(reason: "PCBScene no longer wanted") }
        pcbSceneUsers[key.name, default: 0] += 1
        idlePCBScenes.removeValue(forKey: key.name)
        defer {
            if pcbSceneUsers[key.name, default: 1] > 1 { pcbSceneUsers[key.name]! -= 1 }
            else {
                pcbSceneUsers[key.name] = nil
                if discardPCBScenesWhenIdle.remove(key.name) != nil { removePCBScene(key.name) }
                else { for dropped in idlePCBScenes.insert(true, for: key.name, bytes: 1) { removePCBScene(dropped) } }
            }
        }
        return try await derived(key, orDerive: build)
    }
    /// DF-354: the current version's scene of another kept context of these mask defaults (`prefix`) whose texts read none of the
    /// parameters that differ from `text`: a project parameter no board text reads keeps that scene, with its own context (so its
    /// key and the viewers showing it stay). Nil when `prefix + text.key` is kept itself or none agrees.
    func agreeingPCBScene(_ prefix: String, text: PCBTextContext) async -> (version: VersionToken, value: PCBScene)? {
        guard builders[prefix + text.key] == nil else { return nil }
        func agrees(_ scene: PCBScene) -> Bool { scene.textContext.agrees(with: text, over: scene.textReads) }
        for name in derived.keys.sorted() where name.hasPrefix(prefix) {
            // Its last scene, of any version, first: only a context that agreed is asked for the current version (a patch after an
            // edit), and checked again, as that version's texts may read more. Checked after each wait: a dropped context is
            // skipped, never derived again here (its builder is gone).
            // The wait is cancellation-aware (`wait(for:)`): a cancelled caller stops the search, never waits out a large build.
            guard let last = derived[name]?.build else { continue }
            let waited = await wait(for: last)
            if Task.isCancelled { return nil }
            guard case let .ready(value, _) = waited, let scene = value as? PCBScene, agrees(scene),
                  builders[name] != nil,
                  let built = try? await pcbScene(DerivedKey<PCBScene>(name), orDerive: { _ in throw CancellationError() }), agrees(built.value) else { continue }
            return built
        }
        return nil
    }
    private func removePCBScene(_ key: String) {
        precondition(pcbSceneUsers[key] == nil)
        idlePCBScenes.removeValue(forKey: key)
        builders[key] = nil; derived.removeValue(forKey: key)?.build.cancel()
        discardPCBScenesWhenIdle.remove(key)
    }
    /// Releases cached PCB scenes without touching documents/history. Active readers finish before their entries drop.
    public func trimPCBSceneContexts() {
        discardPCBScenesWhenIdle.formUnion(pcbSceneUsers.keys)
        for key in idlePCBScenes.keys { removePCBScene(key) }
    }

    /// Runs a query on derived data of the current version, waiting for its build. Viewing,
    /// so always allowed. Fails when the query's document type is not derived here. A version
    /// published while waiting (edit, undo, redo) supersedes the build: the query then waits
    /// for the new current version's build, so it never answers from a stale version.
    public func run<Q: Query>(derived query: Q) async throws(CommandError) -> Q.Output where Q.Document: Sendable {
        try query.run(on: try await value(DerivedKey<Q.Document>().name, as: Q.Document.self).value)
    }

    private func value<T: Sendable>(_ key: String, as type: T.Type) async throws(CommandError) -> (version: VersionToken, value: T) {
        while true {
            switch await result(key, as: type) {
            case let .ready(value, version): return (version, value)
            case let .failed(error, _): throw error as? CommandError ?? .refused(reason: "\(T.self) failed: \(error)")
            // A cancelled caller stops here: it never starts the newer version's build (editor-ux I1: a cancelled compile's
            // connectivity reader would rebuild during a gesture).
            case .superseded: if Task.isCancelled { throw .refused(reason: "\(T.self) no longer wanted") }
            }
        }
    }

    private var derivedWaiters: [UUID: CheckedContinuation<DerivedResult<any Sendable>, Never>] = [:]
    /// Callers parked in `wait(for:)` (tests wait on it instead of sleeping).
    var derivedWaitCount: Int { derivedWaiters.count }
    private func finishDerivedWait(_ id: UUID, _ result: DerivedResult<any Sendable>) {
        derivedWaiters.removeValue(forKey: id)?.resume(returning: result)
    }
    private func wait(for build: Task<DerivedResult<any Sendable>, Never>) async -> DerivedResult<any Sendable> {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: .superseded); return }
                derivedWaiters[id] = continuation
                Task { self.finishDerivedWait(id, await build.value) }
            }
        } onCancel: {
            Task { await self.finishDerivedWait(id, .superseded) }
        }
    }

    private func result<T: Sendable>(_ key: String, as type: T.Type) async -> DerivedResult<T> {
        if builders[key] != nil, derived[key]?.version != current.token { startBuild(key) }
        guard let (version, build) = derived[key] else {
            return .failed(CommandError.invalidArgument("\(T.self) is not derived for this session"), revision: current.token)
        }
        let result = await wait(for: build)
        if Task.isCancelled { return .superseded }
        // A version published (or the builder replaced) while waiting: this answer is for a version no longer current.
        guard version == current.token, derived[key]?.build == build else { return .superseded }
        switch result {
        case let .ready(value, revision):
            guard let value = value as? T else {
                return .failed(CommandError.invalidArgument("\(T.self) is derived from another copy of its module"), revision: revision)
            }
            return .ready(value, revision: revision)
        case let .failed(error, revision): return .failed(error, revision: revision)
        case .superseded: return .superseded
        }
    }

    /// Starts the current version's build of `key`, cancelling a superseded one still running. A cancelled build answers
    /// `.superseded` whatever it returned (a partial value is never ready).
    private func startBuild(_ key: String) {
        guard let build = builders[key] else { return }
        if key.hasPrefix("PCBScene ") { pcbSceneBuilds &+= 1 }
        let document = current.document, version = current.token
        derived[key]?.build.cancel()
        derived[key] = (version, Task.detached(priority: .utility) {
            do {
                let value = try await build(document)
                return Task.isCancelled ? .superseded : .ready(value, revision: version)
            } catch {
                return Task.isCancelled ? .superseded : .failed(error, revision: version)
            }
        })
    }

    /// Takes control back from the client; its next command fails with `controlRevoked`.
    public func revokeControl() {
        control.end(error: .controlRevoked)
        clientViewport = nil
    }

    // MARK: External client

    public func acquireControl(client: String) throws(CommandError) -> ControlLease {
        do throws(CommandError) {
            if isRetired { throw Self.closed }
            let lease = try control.acquire(client: client)
            let result = try encoded(lease)
            clientViewport = userViewport
            log.append(SessionLogEntry(client: client, action: "acquire", version: current.token, result: result))
            return lease
        } catch {
            log.append(SessionLogEntry(client: client, action: "acquire", error: error))
            throw error
        }
    }

    public func releaseControl(_ lease: ControlLease) async throws(CommandError) {
        try await external(lease, "release") { () throws(CommandError) in
            try control.release(lease); clientViewport = nil
        }
    }

    @discardableResult
    public func apply(
        _ transaction: Transaction<Document>, as lease: ControlLease
    ) async throws(CommandError) -> TransactionResult {
        try await external(lease, transaction.label) { () async throws(CommandError) in
            try await commit(transaction, lease: lease)
        }
    }

    @discardableResult
    public func undo(as lease: ControlLease, onlyIf allowed: @Sendable (Document) -> Bool = { _ in true }) async throws(CommandError) -> TransactionResult {
        try await external(lease, "undo") { () throws(CommandError) in
            let result = try control.withMutation(lease) { () throws(CommandError) in try step(from: &undoStack, to: &redoStack, ifEmpty: .nothingToUndo, onlyIf: allowed) }
            trimHistory(); return result
        }
    }

    @discardableResult
    public func redo(as lease: ControlLease) async throws(CommandError) -> TransactionResult {
        try await external(lease, "redo") { () throws(CommandError) in
            let result = try control.withMutation(lease) { () throws(CommandError) in try step(from: &redoStack, to: &undoStack, ifEmpty: .nothingToRedo) }
            trimHistory(); return result
        }
    }

    public func run<Q: Query>(
        _ query: Q, as lease: ControlLease
    ) async throws(CommandError) -> Q.Output where Q.Document == Document {
        try await external(lease, "query \(Q.self)") { () throws(CommandError) in try query.run(on: current.document) }
    }

    /// Moves the client's own viewport, never the user's.
    public func setViewport(_ viewport: Viewport, as lease: ControlLease) async throws(CommandError) {
        try await external(lease, "viewport") { clientViewport = viewport }
    }

    // MARK: Private

    /// Throws unless `lease` (nil for the local user) is the current controller.
    private func checkControl(_ lease: ControlLease?) throws(CommandError) {
        guard !isRetired, closeReservation == nil else { throw Self.closed }
        try control.check(lease)
    }

    /// Runs one client command after checking its lease, and logs the command and its result.
    private func external<T>(
        _ lease: ControlLease, _ action: String, _ body: () async throws(CommandError) -> T
    ) async throws(CommandError) -> T {
        do throws(CommandError) {
            try checkControl(lease)
            let value = try await body()
            let result = try encoded(value)
            log.append(SessionLogEntry(client: lease.client, action: action, version: current.token, result: result))
            return value
        } catch {
            log.append(SessionLogEntry(client: lease.client, action: action, error: error))
            throw error
        }
    }

    /// The log payload of a returned value: nil for none, refused when it has no JSON form
    /// (for example a query returning NaN), so success is never logged without its result.
    private func encoded(_ value: Any) throws(CommandError) -> String? {
        guard let value = value as? any Encodable else { return nil }
        do { return try SessionLogEntry.json(value) } catch {
            throw .refused(reason: "result is not encodable as JSON")
        }
    }

    /// Prepares the next document on a worker task (Architecture 8), so viewing and
    /// `revokeControl()` stay served meanwhile, then publishes it only if `lease` (nil for the
    /// local user) still controls the document and the base version is still current.
    private func commit(
        _ transaction: Transaction<Document>, lease: ControlLease?, controlledBy project: ControlLease? = nil, joining: Bool = false
    ) async throws(CommandError) -> TransactionResult {
        guard !isRetired else { throw Self.closed }
        pendingCommits += 1
        defer { finishCommit() }
        let base = current
        guard transaction.base == base.token else {
            throw .staleVersion(base: transaction.base, current: base.token)
        }
        // The validation (a sheet's writer check), equality, changes and history cost run there too (editor-ux I1): the actor
        // keeps answering viewers meanwhile.
        let (validate, equal, changes, historyCost) = (validate, equal, changes, historyCost)
        let prepared = await Task.detached {
            Result { () throws(CommandError) -> (document: Document, same: Bool, difference: ChangeSet, cost: Int) in
                let document = try transaction.apply(to: base.document)
                try validate(base.document, document)
                if let equal, equal(base.document, document) { return (document, true, .init(), 0) }
                return (document, false, changes(base.document, document), historyCost(base.document, document))
            }
        }.value
        let (document, same, difference, cost) = try prepared.get()
        try checkControl(lease)
        guard current.token == base.token, !joining || joinable else {
            throw .staleVersion(base: transaction.base, current: current.token)
        }
        func publication() -> TransactionResult {
            if same { return TransactionResult(label: transaction.label, version: current.token) }
            var entry = HistoryEntry(label: transaction.label, client: lease?.client)
            // The joined step keeps its label and the document before it; only its cost grows to cover this publication too.
            if joining, let top = undoStack.popLast() { entry = top.entry; undoStack.append((entry, top.document, historyCost(top.document, document))) }
            else { undoStack.append((entry, base.document, cost)) }
            redoStack.removeAll()
            trimHistory()
            edited = true
            publish(document)
            return TransactionResult(label: entry.label, version: current.token, changes: difference)
        }
        // Revocation and the final publication share this lock; no actor hop can reopen the authorization window.
        return try control.withMutation(lease) { () throws(CommandError) in
            if let project {
                return try project.publication.error.withLock { error throws(CommandError) in
                    if let error { throw error }
                    return publication()
                }
            }
            return publication()
        }
    }

    /// An edit of a retired session: its project opens the document again on the next request.
    static var closed: CommandError { .refused(reason: "the document was closed; open it again") }

    private func step(
        from source: inout [(entry: HistoryEntry, document: Document, cost: Int)],
        to target: inout [(entry: HistoryEntry, document: Document, cost: Int)], ifEmpty error: CommandError,
        onlyIf allowed: (Document) -> Bool = { _ in true }
    ) throws(CommandError) -> TransactionResult {
        guard !isRetired, closeReservation == nil else { throw Self.closed }
        // Decided before popping, inside the actor: a refused step publishes nothing and leaves both stacks intact.
        if let target = source.last?.document, !allowed(target) { throw .refused(reason: "the history step is not allowed") }
        guard let (entry, document, _) = source.popLast() else { throw error }
        let difference = changes(current.document, document)
        target.append((entry, current.document, historyCost(current.document, document)))
        edited = true
        publish(document)
        return TransactionResult(label: entry.label, version: current.token, changes: difference)
    }


    private func trimHistory() {
        while !undoStack.isEmpty && undoStack.count > historyLimit { undoStack.removeFirst(); trimmedHistory += 1 }
    }
    func recordOperation(_ action: String, as lease: ControlLease?, error: CommandError? = nil) {
        guard let lease else { return }
        if let error { log.append(SessionLogEntry(client: lease.client, action: action, error: error)) }
        else { log.append(SessionLogEntry(client: lease.client, action: action, version: current.token, result: "true")) }
    }
    func status() -> (version: Version, dirty: Bool, undo: Int, redo: Int, trimmed: Int, bytes: Int, pending: Bool, controlled: Bool) {
        (current, isDirty, undoStack.count, redoStack.count, trimmedHistory, historyBytes, pendingCommits > 0, lease != nil)
    }
    func authorizeMutation(as lease: ControlLease? = nil, closing reservation: UUID? = nil) throws(CommandError) {
        if let reservation, closeReservation == reservation, !isRetired { return }
        try checkControl(lease)
    }
    func publication(as lease: ControlLease?) -> SafeWrite.Publication {
        let control = control
        return { publish in try control.withPublication(lease, publish) }
    }
    func reserveClose() throws(CommandError) -> UUID {
        guard !isRetired, closeReservation == nil, pendingCommits == 0, lease == nil else { throw .refused(reason: "catalog has a pending command, save, lease or close") }
        let token = UUID(); closeReservation = token; return token
    }
    /// A version committed outside this session's history (a catalog's database write or re-read): published as the new current one.
    func republish(_ document: Document) -> VersionToken {
        if !isRetired { publish(document) }
        return current.token
    }
    func cancelClose(_ token: UUID) { if closeReservation == token { closeReservation = nil } }
    func completeClose(_ token: UUID) {
        precondition(closeReservation == token)
        isRetired = true; closeReservation = nil
    }
    func discardReserved(_ token: UUID) throws(CommandError) -> TransactionResult {
        guard closeReservation == token, !isRetired else { throw Self.closed }
        return try discardContent(base: nil)
    }
    /// `document` (version `version`) is what the file now holds. save-base: `rebased` (the same content read back from the saved
    /// bytes, `EditingArchive.rebased`) replaces it as the saved and, while `version` is still current, the current version,
    /// published with no history entry; undo steps back to the versions before the save, each with its own baseline.
    func markSaved(_ document: Document, rebased: Document? = nil, at version: VersionToken? = nil) throws(CommandError) {
        guard !isRetired else { throw Self.closed }
        if let rebased, current.token == version { saved = rebased; publish(rebased) } else { saved = document; dirtyCache = nil }
    }
    /// Recovery is one Undo step back to the freshly read file. Only the owning session calls this after verified decoding.
    func restoreRecovery(_ document: Document, as lease: ControlLease? = nil) throws(CommandError) {
        try checkControl(lease)
        guard !isDirty, pendingCommits == 0, undoStack.isEmpty, redoStack.isEmpty else { throw .refused(reason: "Recovery requires a fresh session") }
        undoStack.append((.init(label: "Recover Unsaved Work", client: lease?.client), current.document, historyCost(current.document, document)))
        edited = true; publish(document)
    }
    public func discard(base: VersionToken? = nil, as lease: ControlLease? = nil) throws(CommandError) -> TransactionResult {
        try checkControl(lease)
        return try control.withMutation(lease) { () throws(CommandError) in try discardContent(base: base) }
    }
    private func discardContent(base: VersionToken?) throws(CommandError) -> TransactionResult {
        if let base, base != current.token { throw .staleVersion(base: base, current: current.token) }
        guard pendingCommits == 0 else { throw .refused(reason: "a command is pending") }
        guard let saved else { throw .refused(reason: "this session has no saved-content policy") }
        let difference = changes(current.document, saved)
        undoStack.removeAll(); redoStack.removeAll(); edited = false
        publish(saved)
        return .init(label: "Discard", version: current.token, changes: difference)
    }

    private func publish(_ document: Document) {
        dirtyCache = nil
        lastToken += 1
        current = Version(token: VersionToken(lastToken), document: document, published: .now)
        for key in builders.keys { derived[key]?.build.cancel() }
        for subscriber in subscribers.values { subscriber.yield(current) }
    }
}

/// The typed name of a value derived from a document (`DocumentSession.derive`): its value type and a name, by default the
/// type's fully qualified name, so one session can keep several values of a type under different names.
public struct DerivedKey<Value: Sendable>: Hashable, Sendable {
    public let name: String
    public init(_ name: String? = nil) { self.name = name ?? String(reflecting: Value.self) }
}

/// The answer of a derived build (a document's derived value, a project's compile): the value built for a revision, the
/// error it failed with for that revision, or `superseded` when a newer revision replaced it before it answered. A cancelled
/// build is always superseded, never a partial or empty value presented as ready.
public enum DerivedResult<Value: Sendable>: Sendable {
    case ready(Value, revision: VersionToken)
    case failed(any Error, revision: VersionToken)
    case superseded
}

/// Shared control for sessions that edit the same canonical file through different workflows.
public final class ControlAuthority: Sendable {
    private struct State: Sendable { var lease: ControlLease?; var revoked: Set<UUID> = [] }
    private let state = Mutex(State())
    public init() {}
    fileprivate var lease: ControlLease? { state.withLock { $0.lease } }
    fileprivate func acquire(client: String) throws(CommandError) -> ControlLease {
        try state.withLock { state throws(CommandError) in
            if let held = state.lease { throw .controlHeld(client: held.client) }
            let lease = ControlLease(id: UUID(), client: client)
            state.lease = lease; return lease
        }
    }
    fileprivate func check(_ lease: ControlLease?) throws(CommandError) { try withMutation(lease) {} }
    fileprivate func withMutation<T>(_ lease: ControlLease?, _ body: () throws(CommandError) -> T) throws(CommandError) -> T {
        try state.withLock { state throws(CommandError) in
            if let lease {
                guard state.lease == lease else { throw state.revoked.contains(lease.id) ? .controlRevoked : .notController }
            } else if let held = state.lease { throw .controlHeld(client: held.client) }
            return try body()
        }
    }
    fileprivate func release(_ lease: ControlLease) throws(CommandError) {
        try state.withLock { state throws(CommandError) in
            guard state.lease == lease else { throw state.revoked.contains(lease.id) ? .controlRevoked : .notController }
            lease.publication.error.withLock { $0 = .notController }; state.lease = nil
        }
    }
    fileprivate func withPublication(_ lease: ControlLease?, _ body: () throws -> Void) throws {
        try state.withLock { state in
            if let lease {
                guard state.lease == lease else { throw state.revoked.contains(lease.id) ? CommandError.controlRevoked : CommandError.notController }
                try lease.withPublication(body)
            } else {
                if let held = state.lease { throw CommandError.controlHeld(client: held.client) }
                try body()
            }
        }
    }
    fileprivate func end(error: CommandError) {
        state.withLock { state in
            if let lease = state.lease {
                lease.publication.error.withLock { $0 = error }
                if error == .controlRevoked { state.revoked.insert(lease.id) }
            }
            state.lease = nil
        }
    }
}

/// Proof that an external client holds control of one session. Only the session creates it,
/// so it is Encodable for the log but never Decodable.
public struct ControlLease: Hashable, Encodable, Sendable {
    let id: UUID
    public let client: String
    fileprivate let publication = PublicationControl()
    private enum CodingKeys: String, CodingKey { case id, client }
    public static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.client == b.client }
    public func hash(into hasher: inout Hasher) { hasher.combine(id); hasher.combine(client) }
    func withPublication(_ body: () throws -> Void) throws {
        try publication.error.withLock { error in
            if let error { throw error }
            try body()
        }
    }
}
private final class PublicationControl: Sendable {
    let error = Mutex<CommandError?>(nil)
}

/// A camera on the document: centre in ticks and a zoom factor.
// ponytail: placeholder until the view state of task P3.4 replaces it.
public struct Viewport: Hashable, Codable, Sendable {
    public var centerX: Int64
    public var centerY: Int64
    public var zoom: Double

    public init(centerX: Int64 = 0, centerY: Int64 = 0, zoom: Double = 1) {
        self.centerX = centerX
        self.centerY = centerY
        self.zoom = zoom
    }
}

/// One external command and its result: the version current afterwards and the value
/// returned to the client, or the error.
public struct SessionLogEntry: Hashable, Codable, Sendable {
    public var client: String
    public var action: String
    public var version: VersionToken?
    /// JSON (sorted keys) of the returned value: query output, transaction result or lease.
    /// Nil when the command returns nothing or failed.
    public var result: String?
    public var error: CommandError?

    public init(
        client: String, action: String, version: VersionToken? = nil, result: String? = nil,
        error: CommandError? = nil
    ) {
        self.client = client
        self.action = action
        self.version = version
        self.result = result
        self.error = error
    }

    /// The `result` form of a value.
    public static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
