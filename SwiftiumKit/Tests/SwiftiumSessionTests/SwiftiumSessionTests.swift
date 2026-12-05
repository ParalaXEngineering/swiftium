import Dispatch
import Testing
import SwiftiumModel
import SwiftiumSession
import Synchronization

/// Stub document until the PCB model exists.
struct Counter: Equatable, Sendable { var value = 0 }

struct Add: Command {
    var amount: Int
    func apply(to document: Counter) throws(CommandError) -> Counter {
        guard amount != 0 else { throw .refused(reason: "zero") }
        return Counter(value: document.value + amount)
    }
}

struct Value: Query {
    func run(on document: Counter) -> Int { document.value }
}

extension DocumentSession<Counter> {
    @discardableResult
    func add(_ amount: Int, label: String = "add") async throws(CommandError) -> TransactionResult {
        try await apply(Transaction(label, base: current.token, commands: [Add(amount: amount)]))
    }
}

@Test func applyPublishesNewVersion() async throws {
    let session = DocumentSession(Counter())
    let v1 = await session.current.token
    let result = try await session.add(2)
    #expect(result.version != v1)
    #expect(await session.current.token == result.version)
    #expect(try await session.run(Value()) == 2)
    #expect(await session.undoHistory == [.init(label: "add")])
}

@Test func refusedTransactionPublishesNothing() async throws {
    let session = DocumentSession(Counter())
    let v1 = await session.current.token
    let transaction = Transaction<Counter>("bad", base: v1, commands: [Add(amount: 1), Add(amount: 0)])
    await #expect(throws: CommandError.refused(reason: "zero")) { try await session.apply(transaction) }
    #expect(await session.current.token == v1)
    #expect(await session.current.document == Counter())
    #expect(await session.undoHistory.isEmpty)
}

@Test func undoRedoReturnToEarlierVersionsWithFreshTokens() async throws {
    let session = DocumentSession(Counter())
    let v1 = await session.current.token
    let v2 = try await session.add(2).version
    let v3 = try await session.add(3, label: "add 3").version

    let undone = try await session.undo()
    #expect(undone.label == "add 3")
    #expect(await session.current.document == Counter(value: 2))
    #expect(![v1, v2, v3].contains(undone.version))

    try await session.undo()
    #expect(await session.current.document == Counter())
    await #expect(throws: CommandError.nothingToUndo) { try await session.undo() }

    let redone = try await session.redo()
    #expect(redone.label == "add")
    #expect(await session.current.document == Counter(value: 2))
    try await session.redo()
    #expect(await session.current.document == Counter(value: 5))
    await #expect(throws: CommandError.nothingToRedo) { try await session.redo() }

    try await session.undo()
    try await session.add(10)
    #expect(await session.redoHistory.isEmpty)
    #expect(await session.current.document == Counter(value: 12))
}

@Test func staleBaseIsRefused() async throws {
    let session = DocumentSession(Counter())
    let v1 = await session.current.token
    let v2 = try await session.add(1).version
    let stale = Transaction<Counter>("late", base: v1, commands: [Add(amount: 1)])
    await #expect(throws: CommandError.staleVersion(base: v1, current: v2)) { try await session.apply(stale) }

    // Undo back to the v1 document publishes a fresh token, so v1 stays stale.
    let v3 = try await session.undo().version
    await #expect(throws: CommandError.staleVersion(base: v1, current: v3)) { try await session.apply(stale) }
    #expect(await session.current.document == Counter())
}

private struct SetTrackWidth: Command {
    var track: TrackID
    var width: Int64
    func apply(to board: Board) throws(CommandError) -> Board {
        var board = board
        guard var row = board.tracks[track] else { throw .invalidArgument("no \(track)") }
        row.width = width
        try board.tracks.update(track, to: row)
        return board
    }
}

@Test func boardVersionsSharePagesThroughTheSession() async throws {
    var board = Board()
    let ids = (0..<5000).map {
        board.tracks.append(Track(header: PrimitiveHeader(layer: PcbLayer(1)), startX: Int64($0), startY: 0,
                                  endX: 1, endY: 1, width: 10))
    }
    let session = DocumentSession(board)
    let v1 = await session.current
    try await session.apply(Transaction("width", base: v1.token, commands: [SetTrackWidth(track: ids[4500], width: 50)]))
    let v2 = await session.current
    #expect(v1.document.tracks[ids[4500]]?.width == 10 && v2.document.tracks[ids[4500]]?.width == 50)
    let pages = { (b: Board) in b.tracks.columns.width.pages.map { $0.withUnsafeBufferPointer { $0.baseAddress } } }
    #expect(pages(v1.document)[0] == pages(v2.document)[0] && pages(v1.document)[1] != pages(v2.document)[1])

    try await session.undo()
    #expect(await session.current.document.tracks[ids[4500]]?.width == 10)
}

/// Derived data of a `Counter`: its value as text.
struct Doubled: Sendable { var text: String }
struct DoubledText: Query {
    func run(on document: Doubled) -> String { document.text }
}

@Test func derivedDataFollowsEveryPublishedVersion() async throws {
    let session = DocumentSession(Counter(value: 1))
    await #expect(throws: CommandError.invalidArgument("Doubled is not derived for this session")) {
        try await session.run(derived: DoubledText())
    }
    await session.derive(DerivedKey<Doubled>()) { Doubled(text: "\($0.value * 2)") }
    #expect(try await session.run(derived: DoubledText()) == "2")
    try await session.add(4)
    #expect(try await session.run(derived: DoubledText()) == "10")
    try await session.undo()
    #expect(try await session.run(derived: DoubledText()) == "2")
    // Viewing: allowed while a client holds control.
    _ = try await session.acquireControl(client: "mcp")
    #expect(try await session.run(derived: DoubledText()) == "2")
}

/// Editor-ux I1: a later version's derived value is built once asked, not on publication (a burst of edits builds nothing).
@Test func derivedValuesOfLaterVersionsBuildOnceAsked() async throws {
    let session = DocumentSession(Counter(value: 1)), builds = Mutex(0)
    await session.derive(DerivedKey<Doubled>()) { builds.withLock { $0 += 1 }; return Doubled(text: "\($0.value * 2)") }
    #expect(try await session.run(derived: DoubledText()) == "2")
    for n in 1...3 { try await session.add(n) }
    try await Task.sleep(for: .milliseconds(100))
    #expect(builds.withLock { $0 } == 1)
    #expect(try await session.run(derived: DoubledText()) == "14" && builds.withLock { $0 } == 2)
}

/// An edit, undo or redo published while an edit is prepared makes that edit stale.
@Test(.blocksAThread, arguments: ["edit", "undo", "redo"])
func publicationDuringPreparationMakesTheEditStale(_ competitor: String) async throws {
    let session = DocumentSession(Counter())
    try await session.add(1)
    try await session.add(2)
    try await session.undo()
    let base = await session.current.token
    let gate = Gate()
    let edit = Task { try await session.apply(Transaction("slow", base: base, commands: [Paused(gate: gate)])) }
    await gate.waitUntilPaused()

    switch competitor {
    case "edit": try await session.add(5)
    case "undo": try await session.undo()
    default: try await session.redo()
    }
    let current = await session.current
    let undo = await session.undoHistory
    let redo = await session.redoHistory
    gate.open.signal()

    await #expect(throws: CommandError.staleVersion(base: base, current: current.token)) { try await edit.value }
    #expect(await session.current.token == current.token)
    #expect(await session.current.document == current.document)
    #expect(await session.undoHistory == undo)
    #expect(await session.redoHistory == redo)
}

/// A derived query waiting on a build whose version is superseded (an edit or an undo
/// published while the build is paused) answers from the version current when it returns.
@Test(.blocksAThread, arguments: ["edit", "undo"])
func derivedQueryAnswersFromTheCurrentVersion(_ competitor: String) async throws {
    let session = DocumentSession(Counter(value: 1))
    if competitor == "undo" { try await session.add(4) }
    let paused = await session.current.document.value
    let gate = Gate()
    await session.derive(DerivedKey<Doubled>()) { document in
        if document.value == paused { hold(gate) }
        return Doubled(text: "\(document.value * 2)")
    }
    await gate.waitUntilPaused()
    let query = Task { try await session.run(derived: DoubledText()) }
    // Let the query reach its wait on the paused build before the competing publication.
    try await Task.sleep(for: .milliseconds(100))
    if competitor == "edit" { try await session.add(4) } else { try await session.undo() }
    let current = await session.current
    gate.open.signal()

    #expect(try await query.value == "\(current.document.value * 2)")
    let now = await session.current.token
    #expect(current.document.value != paused && now == current.token)
}

/// Editor-ux I1: a cancelled reader of a build its version superseded stops there: it starts no build of the newer version.
@Test(.blocksAThread) func aCancelledReaderStartsNoNewerBuild() async throws {
    let session = DocumentSession(Counter(value: 1)), builds = Mutex(0), gate = Gate()
    await session.derive(DerivedKey<Doubled>()) { document in
        builds.withLock { $0 += 1 }
        if document.value == 1 { hold(gate) }
        return Doubled(text: "\(document.value)")
    }
    await gate.waitUntilPaused()
    let reader = Task { try await session.run(derived: DoubledText()) }
    try await Task.sleep(for: .milliseconds(100))
    reader.cancel()
    try await session.add(1)
    gate.open.signal()
    await #expect(throws: CommandError.self) { try await reader.value }
    try await Task.sleep(for: .milliseconds(100))
    #expect(builds.withLock { $0 } == 1)
}

/// Blocks the calling build until the test opens `gate`.
private func hold(_ gate: Gate) {
    gate.started.signal()
    gate.open.wait()
}

/// A version's publication instant is taken as it becomes current: a derived build started
/// afterwards, even one that blocks, is not part of it.
@Test(.blocksAThread) func versionsRecordWhenTheyBecameCurrent() async throws {
    let before = ContinuousClock.now
    let session = DocumentSession(Counter(value: 1))
    let created = ContinuousClock.now
    let gate = Gate()
    await session.derive(DerivedKey<Doubled>()) { document in
        if document.value == 1 { hold(gate) }
        return Doubled(text: "\(document.value)")
    }
    await gate.waitUntilPaused()
    try await Task.sleep(for: .milliseconds(50))
    let v1 = await session.current
    #expect(before <= v1.published && v1.published <= created)

    let beforeEdit = ContinuousClock.now
    try await session.add(1)
    let v2 = await session.current
    #expect(v2.published >= beforeEdit && v2.published - v1.published >= .milliseconds(50))
    gate.open.signal()
    #expect(try await session.run(derived: DoubledText()) == "2")
}

/// Subscribers get every published version; keyed derived values follow it, and a superseded build is cancelled.
@Test(.blocksAThread) func publicationsAndKeyedDerivedValuesFollowEachVersion() async throws {
    let session = DocumentSession(Counter(value: 1))
    var versions = await session.publications().makeAsyncIterator()
    let gate = Gate(), sawCancel = Mutex(false)
    await session.derive(DerivedKey<Doubled>("held")) { document in
        if document.value == 1 { hold(gate); sawCancel.withLock { $0 = Task.isCancelled }; gate.started.signal() }
        return Doubled(text: "\(document.value)")
    }
    await gate.waitUntilPaused()
    #expect(try await session.derived(DerivedKey<Doubled>("triple")) { Doubled(text: "\($0.value * 3)") }.value.text == "3")
    try await session.add(1)
    gate.open.signal()
    #expect(await versions.next()?.document.value == 2)
    let (version, held) = try await session.derived(DerivedKey<Doubled>("held")) { _ in Doubled(text: "unused") }
    let current = await session.current.token
    #expect(held.text == "2" && version == current)
    #expect(try await session.derived(DerivedKey<Doubled>("triple")) { _ in Doubled(text: "unused") }.value.text == "6")
    await gate.waitUntilPaused()  // the superseded build has finished
    #expect(sawCancel.withLock { $0 })
}

/// A derived build answers `.ready` or `.failed` for the revision it was built from, or `.superseded` once a newer version
/// replaced it: a cancelled build's partial value never answers as ready.
@Test(.blocksAThread) func derivedResultsAreReadyFailedOrSuperseded() async throws {
    let session = DocumentSession(Counter(value: 1))
    let gate = Gate(), key = DerivedKey<Doubled>("partial")
    await session.derive(key) { document in
        // Version 1 is held, then cancelled by the next version: it returns what it has, a partial value.
        if document.value == 1 { hold(gate); return Doubled(text: "partial") }
        return Doubled(text: "\(document.value * 2)")
    }
    await gate.waitUntilPaused()
    let waiting = Task { await session.result(key) { _ in Doubled(text: "unused") } }
    try await Task.sleep(for: .milliseconds(100))
    try await session.add(1)
    gate.open.signal()
    guard case .superseded = await waiting.value else { Issue.record("a superseded build answered"); return }
    let current = await session.current.token
    guard case let .ready(value, revision) = await session.result(key, orDerive: { _ in Doubled(text: "unused") }) else {
        Issue.record("no ready value"); return
    }
    #expect(value.text == "4" && revision == current)

    struct Broken: Error {}
    let failing = DerivedKey<Doubled>("failing")
    guard case let .failed(error, failedAt) = await session.result(failing, orDerive: { _ in throw Broken() }) else {
        Issue.record("no failure"); return
    }
    #expect(error is Broken && failedAt == current)
    await #expect(throws: CommandError.self) { try await session.derived(failing) { _ in Doubled(text: "unused") } }
}
