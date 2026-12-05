import Dispatch
import Testing
import SwiftiumModel
import SwiftiumSession

// Dev plan section 4 tests for P1.3.

private func add(_ amount: Int, base: VersionToken, label: String = "add") -> Transaction<Counter> {
    Transaction(label, base: base, commands: [Add(amount: amount)])
}

@Test func acquireAndRelease() async throws {
    let session = DocumentSession(Counter())
    #expect(await session.controller == nil)
    let lease = try await session.acquireControl(client: "mcp")
    #expect(lease.client == "mcp")
    #expect(await session.controller == "mcp")
    try await session.releaseControl(lease)
    #expect(await session.controller == nil)
    await #expect(throws: CommandError.notController) { try await session.releaseControl(lease) }

    // The user edits again, and a client can acquire again.
    try await session.add(1)
    _ = try await session.acquireControl(client: "cli")
    #expect(await session.controller == "cli")
}

@Test func competingAcquisitionIsRefused() async throws {
    let session = DocumentSession(Counter())
    let first = try await session.acquireControl(client: "first")
    await #expect(throws: CommandError.controlHeld(client: "first")) {
        try await session.acquireControl(client: "second")
    }
    #expect(await session.controller == "first")

    // A lease from another session is not accepted here.
    let other = DocumentSession(Counter())
    let foreign = try await other.acquireControl(client: "first")
    await #expect(throws: CommandError.notController) {
        try await session.apply(add(1, base: session.current.token), as: foreign)
    }
    try await session.apply(add(1, base: session.current.token), as: first)
}

@Test func everyLocalMutationIsRefusedWhileLeased() async throws {
    let session = DocumentSession(Counter())
    try await session.add(1)
    try await session.add(2)
    try await session.undo()
    let lease = try await session.acquireControl(client: "mcp")
    let held = CommandError.controlHeld(client: "mcp")

    await #expect(throws: held) { try await session.add(5) }
    await #expect(throws: held) { try await session.undo() }
    await #expect(throws: held) { try await session.redo() }
    #expect(await session.current.document == Counter(value: 1))

    try await session.releaseControl(lease)
    try await session.redo()
    #expect(await session.current.document == Counter(value: 3))
}

@Test func viewingIsAllowedWhileLeased() async throws {
    let session = DocumentSession(Counter())
    try await session.add(4)
    _ = try await session.acquireControl(client: "mcp")
    #expect(try await session.run(Value()) == 4)
    let view = Viewport(centerX: 100, centerY: -100, zoom: 3)
    await session.setViewport(view)
    #expect(await session.userViewport == view)
}

@Test func clientViewportIsIsolatedFromUserViewport() async throws {
    let session = DocumentSession(Counter())
    let user = Viewport(centerX: 10, centerY: 10, zoom: 2)
    await session.setViewport(user)
    let lease = try await session.acquireControl(client: "mcp")
    #expect(await session.clientViewport == user)  // starts where the user looks

    let client = Viewport(centerX: 999, centerY: 0, zoom: 8)
    try await session.setViewport(client, as: lease)
    #expect(await session.clientViewport == client)
    #expect(await session.userViewport == user)

    let moved = Viewport(centerX: -5, centerY: -5, zoom: 1)
    await session.setViewport(moved)
    #expect(await session.clientViewport == client)
    #expect(await session.userViewport == moved)

    try await session.releaseControl(lease)
    #expect(await session.clientViewport == nil)
}

@Test func revokeMidRunFailsNextCommand() async throws {
    let session = DocumentSession(Counter())
    let lease = try await session.acquireControl(client: "mcp")
    try await session.apply(add(1, base: session.current.token), as: lease)
    await session.revokeControl()
    #expect(await session.controller == nil)

    await #expect(throws: CommandError.controlRevoked) {
        try await session.apply(add(1, base: session.current.token), as: lease)
    }
    await #expect(throws: CommandError.controlRevoked) { try await session.run(Value(), as: lease) }
    await #expect(throws: CommandError.controlRevoked) { try await session.setViewport(Viewport(), as: lease) }
    #expect(await session.current.document == Counter(value: 1))

    // The user can edit at once; a new lease does not revive the old one.
    try await session.add(1)
    _ = try await session.acquireControl(client: "mcp")
    await #expect(throws: CommandError.controlRevoked) { try await session.undo(as: lease) }
}

@Test func externalTransactionIsAnUndoEntryLabelledWithClient() async throws {
    let session = DocumentSession(Counter())
    try await session.add(1, label: "local")
    let lease = try await session.acquireControl(client: "mcp")
    try await session.apply(add(2, base: session.current.token, label: "move U1"), as: lease)
    #expect(await session.undoHistory == [.init(label: "local"), .init(label: "move U1", client: "mcp")])

    // The client can undo and redo its own entry ...
    #expect(try await session.undo(as: lease).label == "move U1")
    #expect(await session.current.document == Counter(value: 1))
    try await session.redo(as: lease)
    try await session.releaseControl(lease)

    // ... and after release the user undoes it like any other entry.
    let undone = try await session.undo()
    #expect(undone.label == "move U1")
    #expect(await session.redoHistory == [.init(label: "move U1", client: "mcp")])
    #expect(await session.current.document == Counter(value: 1))
}

@Test func logHoldsEveryExternalCommandAndResult() async throws {
    let session = DocumentSession(Counter())
    let lease = try await session.acquireControl(client: "mcp")
    let v1 = await session.current.token
    let added = try await session.apply(add(2, base: v1, label: "add 2"), as: lease)
    let v2 = added.version
    await #expect(throws: CommandError.staleVersion(base: v1, current: v2)) {
        try await session.apply(add(3, base: v1, label: "add 3"), as: lease)
    }
    let value = try await session.run(Value(), as: lease)
    #expect(value == 2)
    try await session.setViewport(Viewport(zoom: 4), as: lease)
    let undone = try await session.undo(as: lease)
    let v3 = undone.version
    await #expect(throws: CommandError.controlHeld(client: "mcp")) {
        try await session.acquireControl(client: "intruder")
    }
    try await session.releaseControl(lease)
    await #expect(throws: CommandError.notController) { try await session.redo(as: lease) }

    let held = CommandError.controlHeld(client: "mcp")
    let log = await session.log
    #expect(log == [
        SessionLogEntry(client: "mcp", action: "acquire", version: v1, result: try SessionLogEntry.json(lease)),
        SessionLogEntry(client: "mcp", action: "add 2", version: v2, result: try SessionLogEntry.json(added)),
        SessionLogEntry(client: "mcp", action: "add 3", error: .staleVersion(base: v1, current: v2)),
        SessionLogEntry(client: "mcp", action: "query Value", version: v2, result: try SessionLogEntry.json(value)),
        SessionLogEntry(client: "mcp", action: "viewport", version: v2),
        SessionLogEntry(client: "mcp", action: "undo", version: v3, result: try SessionLogEntry.json(undone)),
        SessionLogEntry(client: "intruder", action: "acquire", error: held),
        SessionLogEntry(client: "mcp", action: "release", version: v3),
        SessionLogEntry(client: "mcp", action: "redo", error: .notController),
    ])
    // The payloads are the JSON of what the client received.
    #expect(log[1].result == #"{"changes":{"added":[],"categories":[],"changed":[],"removed":[]},"label":"add 2","version":\#(v2.rawValue)}"#)
    #expect(log[3].result == "2")
    #expect(log[0].result?.contains(#""client":"mcp""#) == true)
}

@Test func logKeepsTheLastEntries() async throws {
    let session = DocumentSession(Counter())
    for _ in 0..<(DocumentSession<Counter>.logLimit / 2 + 10) {
        try await session.releaseControl(session.acquireControl(client: "mcp"))
    }
    let log = await session.log
    #expect(log.count == DocumentSession<Counter>.logLimit)
    #expect(log.last?.action == "release")
}

struct NaN: Query {
    func run(on document: Counter) -> Double { .nan }
}

struct Unencodable: Codable, Sendable {
    func encode(to encoder: any Encoder) throws {
        throw EncodingError.invalidValue(self, .init(codingPath: [], debugDescription: "test"))
    }
}

struct Broken: Query {
    func run(on document: Counter) -> Unencodable { Unencodable() }
}

@Test func unencodableQueryOutputIsRefusedAndLogged() async throws {
    let session = DocumentSession(Counter())
    let lease = try await session.acquireControl(client: "mcp")
    let refused = CommandError.refused(reason: "result is not encodable as JSON")
    await #expect(throws: refused) { try await session.run(NaN(), as: lease) }
    await #expect(throws: refused) { try await session.run(Broken(), as: lease) }
    #expect(await session.log.dropFirst() == [
        SessionLogEntry(client: "mcp", action: "query NaN", error: refused),
        SessionLogEntry(client: "mcp", action: "query Broken", error: refused),
    ])
}

/// Holds a command's preparation until the test opens it (Architecture 8: the actor stays free).
final class Gate: Sendable {
    let started = DispatchSemaphore(value: 0)
    let open = DispatchSemaphore(value: 0)

    /// Waits on a GCD thread, not the cooperative pool, until preparation is paused. A hang guard (B1872): a command refused
    /// before its preparation (stale, closed) never pauses, so after 5 minutes the wait records an issue and returns.
    func waitUntilPaused() async {
        let paused = await withCheckedContinuation { done in
            DispatchQueue.global().async { done.resume(returning: self.started.wait(timeout: .now() + 300) == .success) }
        }
        if !paused { Issue.record("the gated command never started its preparation") }
    }
}

struct Paused: Command {
    let gate: Gate
    func apply(to document: Counter) -> Counter {
        gate.started.signal()
        gate.open.wait()
        return Counter(value: document.value + 1)
    }
}

@Test(.blocksAThread) func revokeDuringPreparationRefusesTheEdit() async throws {
    let session = DocumentSession(Counter())
    let lease = try await session.acquireControl(client: "mcp")
    let v1 = await session.current.token
    let gate = Gate()
    let edit = Task { try await session.apply(Transaction("slow", base: v1, commands: [Paused(gate: gate)]), as: lease) }
    await gate.waitUntilPaused()

    // Viewing and taking back control return while the edit is being prepared.
    #expect(try await session.run(Value()) == 0)
    await session.setViewport(Viewport(zoom: 2))
    await session.revokeControl()
    gate.open.signal()

    await #expect(throws: CommandError.controlRevoked) { try await edit.value }
    #expect(await session.current.token == v1)
    #expect(await session.current.document == Counter())
    #expect(await session.undoHistory.isEmpty)
}

@Test(.blocksAThread) func acquisitionDuringLocalPreparationRefusesTheEdit() async throws {
    let session = DocumentSession(Counter())
    let v1 = await session.current.token
    let gate = Gate()
    let edit = Task { try await session.apply(Transaction("slow", base: v1, commands: [Paused(gate: gate)])) }
    await gate.waitUntilPaused()

    _ = try await session.acquireControl(client: "mcp")
    gate.open.signal()

    await #expect(throws: CommandError.controlHeld(client: "mcp")) { try await edit.value }
    #expect(await session.current.token == v1)
    #expect(await session.undoHistory.isEmpty)
}
