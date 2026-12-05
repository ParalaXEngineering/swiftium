import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Synchronization
import Testing
@testable import SwiftiumSession

private let asciiCacheBoard = Data("|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n".utf8)
private func binaryCacheBoard(startX: Int = 10) -> Data {
    func le(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    let text = "|LAYER1NAME=Top|LAYER32NAME=Bottom", props = le(text.utf8.count + 1) + Array(text.utf8) + [0]
    let payload = [UInt8(1), 12, 0] + [UInt8](repeating: 255, count: 10) + [startX, 20, 30, 40, 50].flatMap { le($0) }
    return Data(TestCFB([("Board6/Data", props), ("Tracks6/Data", [4] + le(payload.count) + payload)]).bytes)
}
@MainActor private final class PCBSceneGate {
    private(set) var calls = 0
    private var released = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func pause() async { calls += 1; guard !released else { return }; await withCheckedContinuation { waiting.append($0) } }
    func release() { released = true; let all = waiting; waiting = []; for waiter in all { waiter.resume() } }
}
@MainActor private func cacheUntil(_ condition: () async -> Bool) async throws {
    // No wall-clock verdict: the tests' .timeLimit is the hang guard.
    while !(await condition()) { try await Task.sleep(for: .milliseconds(2)) }
}
private func counterScene(_ value: Int, document: DocumentID) -> PCBScene {
    var scene = PCBScene(objects: [], semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 1, maxY: 1), document: document)
    scene.textContext = .init(parameters: ["value": String(value)], now: Date(timeIntervalSince1970: 0))
    return scene
}
private struct ShiftCachedTrack: Command {
    func apply(to document: PcbDocument) throws(CommandError) -> PcbDocument {
        var result = document
        guard let id = result.board.tracks.ids.first(where: { _ in true }), var track = result.board.tracks[id] else { throw .invalidArgument("Missing track") }
        track.startX += 10
        do { try result.board.tracks.update(id, to: track) } catch { throw .refused(reason: "\(error)") }
        return result
    }
}
private func cacheTrackStart(_ scene: PCBScene) throws -> Double {
    for object in scene.objects { if case let .track(start, _, _) = object.geometry { return start.x } }
    throw CommandError.invalidArgument("No track in returned scene")
}

@MainActor @Test(.timeLimit(.minutes(5)), arguments: [false, true], ["scene", "cached", "built"])
func pcbReturnRejectsAnEvictedIncarnationAndReadsReplacementGeometry(ascii: Bool, mode: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "Board.PcbDoc")
    try (ascii ? asciiCacheBoard : binaryCacheBoard()).write(to: file)
    let store = DocumentStore(), project = try await ProjectSession.open(document: file, store: store), gate = PCBSceneGate()
    defer { gate.release() }
    let original = try await project.pcbPicker(at: file.path).value.scene.document
    if mode != "cached" { await store.trimPCBSceneCaches() }
    await project.onCheckpoint { point in if point.hasPrefix("return ") { await gate.pause() } }
    let pending = Task { () throws -> (document: DocumentID, start: Double) in
        let scene = mode == "scene" ? try await project.pcbScene(at: file.path).scene : try await project.pcbPicker(at: file.path).value.scene
        return (scene.document, try cacheTrackStart(scene))
    }
    defer { pending.cancel() }
    try await cacheUntil { gate.calls == 1 }
    await project.evict(keeping: [])
    #expect(!(await project.isOpen(file.path)))
    let replacement = ascii ? Data(String(decoding: asciiCacheBoard, as: UTF8.self).replacingOccurrences(of: "X1=0mil", with: "X1=200mil").utf8) : binaryCacheBoard(startX: 1_000_000)
    try replacement.write(to: file, options: .atomic)
    let reopened = if ascii { try await project.asciiPcb(at: file.path).current.document.board.document } else { try await project.pcb(at: file.path).current.document.board.document }
    #expect(reopened != original)
    gate.release()
    let result = try await pending.value
    #expect(result.document == reopened && result.start == (ascii ? 2_000_000 : 1_000_000))
    #expect(gate.calls == 2)
    await project.close()
}

@MainActor @Test(.timeLimit(.minutes(5)), arguments: [false, true], ["scene", "cached", "built"])
func closedOwnerEndsSuspendedPCBReturnWithoutReopening(ascii: Bool, mode: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "Board.PcbDoc")
    try (ascii ? asciiCacheBoard : binaryCacheBoard()).write(to: file)
    let store = DocumentStore(), project = try await ProjectSession.open(document: file, store: store), gate = PCBSceneGate()
    defer { gate.release() }
    _ = try await project.pcbPicker(at: file.path)
    if mode != "cached" { await store.trimPCBSceneCaches() }
    await project.onCheckpoint { point in if point.hasPrefix("return ") { await gate.pause() } }
    let pending = Task {
        if mode == "scene" { _ = try await project.pcbScene(at: file.path) }
        else { _ = try await project.pcbPicker(at: file.path) }
    }
    defer { pending.cancel() }
    try await cacheUntil { gate.calls == 1 }
    await project.close(); gate.release()
    await #expect(throws: DocumentStore.OwnerClosed.self) { try await pending.value }
    #expect(gate.calls == 1)
    #expect(!(await project.isOpen(file.path)))
    #expect(await store.liveSerial(DocumentStore.locator(file.path)) == nil)
}

@Test func twoProjectsKeepTheirReturnedPCBContextsWhileTheSharedSessionCacheIsTrimmed() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let board = folder.appending(path: "Shared.PcbDoc")
    try binaryCacheBoard().write(to: board)
    let a = folder.appending(path: "A.PrjPcb"), b = folder.appending(path: "B.PrjPcb")
    for (url, value) in [(a, "A"), (b, "B")] {
        try Data("[Design]\n[Document1]\nDocumentPath=Shared.PcbDoc\n[Parameter1]\nName=Revision\nValue=\(value)\n".utf8).write(to: url)
    }
    let store = DocumentStore(), firstProject = try await ProjectSession.open(a, store: store), secondProject = try await ProjectSession.open(b, store: store)
    await secondProject.useMaskDefaults(solder: 60_000, paste: 0)
    let first = try await firstProject.pcbPicker(at: board.path), second = try await secondProject.pcbPicker(at: board.path)
    let shared = try await firstProject.pcb(at: board.path)
    #expect(try await secondProject.pcb(at: board.path) === shared)
    for value in 0..<4 { _ = try await shared.scene(maskDefaults: (Int64(value), 0), text: .init(parameters: ["temporary": String(value)])) }
    await store.trimPCBSceneCaches()
    #expect(await shared.pcbSceneCacheState.builders == 0)
    #expect(await store.retainedPCBPickerCount == 0)
    #expect(first.value.scene.textContext.parameters["REVISION"] == "A" && second.value.scene.textContext.parameters["REVISION"] == "B")
    #expect(first.value.board.maskRules.suffix(2).map(\.expansion) == [40_000, 0] && second.value.board.maskRules.suffix(2).map(\.expansion) == [60_000, 0])
    #expect(first.value.scene.document == second.value.scene.document)
    await firstProject.close()
    #expect(!(await shared.isRetired))
    let refreshed = try await secondProject.pcbPicker(at: board.path)
    #expect(refreshed.value.scene.textContext == second.value.scene.textContext && refreshed.version == second.version)
    await secondProject.close()
}

@MainActor @Test(.timeLimit(.minutes(5)), arguments: [false, true]) func projectPCBSceneRetriesAContextChangedWhileAwaitingItsBuild(ascii: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "B.PcbDoc")
    try (ascii ? asciiCacheBoard : binaryCacheBoard()).write(to: file)
    let project = try await ProjectSession.open(document: file, store: DocumentStore()), gate = PCBSceneGate()
    defer { gate.release() }
    let text = project.pcbTextContext(at: file.path), key = DerivedKey<PCBScene>("PCBScene 40000 0 \(text.key)")
    let binary = ascii ? nil : try await project.pcb(at: file.path), plain = ascii ? try await project.asciiPcb(at: file.path) : nil
    if let plain {
        await plain.derive(key) { value in
            await gate.pause()
            var scene = PCBScene(value.board.withMaskDefaults(solder: 40_000, paste: 0), text: text)
            scene.issues.append(.init(message: "Old-context builder")); return scene
        }
    } else {
        await binary!.derive(key) { value in
            await gate.pause()
            var scene = PCBScene(value.board.withMaskDefaults(solder: 40_000, paste: 0), text: text)
            scene.issues.append(.init(message: "Old-context builder")); return scene
        }
    }
    let pending = Task { try await project.pcbScene(at: file.path) }; defer { pending.cancel() }
    try await cacheUntil {
        let state = if let binary { await binary.pcbSceneCacheState } else { await plain!.pcbSceneCacheState }
        return gate.calls == 1 && state.waiters == 1
    }
    await project.useMaskDefaults(solder: 80_000, paste: 1_000); gate.release()
    let result = try await pending.value
    #expect(result.key.contains("|80000|1000|") && !result.scene.issues.contains { $0.message == "Old-context builder" })
    if ascii { #expect(result.scene.issues.contains { $0.message.contains("ASCII read-only preview") }) }
    await project.close()
}

@Test(arguments: [false, true]) func pcbSceneContextsRetainTwoIdleEntriesTouchHitsAndRebuildEvictions(ascii: Bool) async throws {
    let binary = ascii ? nil : DocumentSession(try await PcbDocument(data: binaryCacheBoard()))
    let plain = ascii ? DocumentSession(try AsciiPcbDocument(data: asciiCacheBoard)) : nil
    let read: @Sendable (Int) async throws -> (version: VersionToken, value: PCBScene) = { index in
        let text = PCBTextContext(parameters: ["index": String(index)], now: Date(timeIntervalSince1970: 0))
        return try await (binary != nil ? binary!.scene(maskDefaults: (Int64(index), 0), text: text) : plain!.scene(maskDefaults: (Int64(index), 0), text: text))
    }
    let state = { @Sendable in if let binary { return await binary.pcbSceneCacheState }; return await plain!.pcbSceneCacheState }
    let first = try await read(0), second = try await read(1), identities = first.value.objects.map(\.identity)
    #expect(await state().builds == 2)
    _ = try await read(0); _ = try await read(2); _ = try await read(0)
    #expect(await state().builds == 3)
    _ = try await read(1)
    #expect(await state().builds == 4)
    for index in 3..<9 { _ = try await read(index) }
    let cached = await state()
    #expect(cached.idleContexts == 2 && cached.activeContexts == 0 && cached.builders == 2 && cached.results == 2)
    #expect(first.value.textContext.parameters == ["index": "0"] && second.value.textContext.parameters == ["index": "1"])
    #expect(first.value.objects.map(\.identity) == identities)
    if let binary { await binary.trimPCBSceneContexts() } else { await plain!.trimPCBSceneContexts() }
    let trimmed = await state()
    #expect(trimmed.idleContexts == 0 && trimmed.builders == 0 && trimmed.results == 0)
    _ = try await read(0)
    #expect(await state().builds == cached.builds + 1)
}

@MainActor @Test(.timeLimit(.minutes(5))) func activePCBContextsSurvivePressureAndVersionReplacementWithoutLosingNormalDerivations() async throws {
    let session = DocumentSession(Counter(value: 1)), document = DocumentID(), gates = (0..<4).map { _ in PCBSceneGate() }
    let normalBuilds = Mutex(0), normal = DerivedKey<Int>("ordinary persistent value")
    _ = try await session.derived(normal) { value in normalBuilds.withLock { $0 += 1 }; return value.value }
    let tasks = (0..<4).map { index in Task {
        try await session.pcbScene(DerivedKey<PCBScene>("PCBScene context \(index)")) { value in await gates[index].pause(); return counterScene(value.value, document: document) }
    } }
    defer { for gate in gates { gate.release() }; for task in tasks { task.cancel() } }
    try await cacheUntil { let state = await session.pcbSceneCacheState; return gates.allSatisfy { $0.calls == 1 } && state.waiters == 4 }
    let active = await session.pcbSceneCacheState
    #expect(active.activeContexts == 4 && active.builders == 4 && active.results == 4)
    await session.trimPCBSceneContexts()
    try await session.add(1)
    let latest = await session.current.token
    for gate in gates { gate.release() }
    for task in tasks {
        let result = try await task.value
        #expect(result.version == latest && result.value.textContext.parameters["value"] == "2")
    }
    let finished = await session.pcbSceneCacheState
    #expect(finished.activeContexts == 0 && finished.waiters == 0 && finished.builders == 0 && finished.results == 0)
    #expect(finished.builds == 8)
    #expect(try await session.derived(normal) { _ in 999 }.value == 2)
    #expect(normalBuilds.withLock { $0 } == 2)
    #expect(await session.undoHistory.count == 1)
}

@MainActor @Test(.timeLimit(.minutes(5))) func cancelledPCBContextWaiterLeavesItsSharedBuildAndPressurePrunesAfterLastReader() async throws {
    let session = DocumentSession(Counter(value: 1)), document = DocumentID(), gate = PCBSceneGate(), key = DerivedKey<PCBScene>("PCBScene shared context")
    let unwanted = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await session.pcbScene(DerivedKey<PCBScene>("PCBScene never requested")) { value in counterScene(value.value, document: document) }
    }
    await #expect(throws: CommandError.self) { try await unwanted.value }
    #expect(await session.pcbSceneCacheState.builds == 0)
    let a = Task { try await session.pcbScene(key) { value in await gate.pause(); return counterScene(value.value, document: document) } }
    defer { gate.release(); a.cancel() }
    try await cacheUntil { gate.calls == 1 }
    let b = Task { try await session.pcbScene(key) { _ in counterScene(999, document: document) } }
    defer { b.cancel() }
    try await cacheUntil { await session.pcbSceneCacheState.waiters == 2 }
    a.cancel(); await #expect(throws: CommandError.self) { try await a.value }
    #expect(await session.pcbSceneCacheState.waiters == 1)
    await session.trimPCBSceneContexts(); gate.release()
    #expect(try await b.value.value.textContext.parameters["value"] == "1")
    let state = await session.pcbSceneCacheState
    #expect(state.builds == 1 && state.builders == 0 && state.results == 0 && state.waiters == 0)
}

@MainActor @Test(.timeLimit(.minutes(5))) func cancelledAgreeingSearchEndsPromptlyAndLeavesTheHeldCandidateBuild() async throws {
    let session = DocumentSession(Counter(value: 1)), document = DocumentID(), gate = PCBSceneGate(), held = DerivedKey<PCBScene>("PCBScene 0 0 held")
    defer { gate.release() }
    await session.derive(held) { value in await gate.pause(); return counterScene(value.value, document: document) }
    try await cacheUntil { gate.calls == 1 }
    let search = Task { await session.agreeingPCBScene("PCBScene 0 0 ", text: .init(parameters: ["other": "1"])) }
    try await cacheUntil { await session.derivedWaitCount == 1 } // the search is parked on the held build
    search.cancel()
    #expect(await search.value == nil)
    #expect(gate.calls == 1)
    gate.release()
    #expect(try await session.pcbScene(held) { _ in throw CancellationError() }.value.textContext.parameters["value"] == "1")
    #expect(await session.pcbSceneCacheState.builds == 1)
}

@MainActor @Test(.timeLimit(.minutes(5)), arguments: [false, true]) func pcbPressureDropsIdleScenesAndPickersWithoutReopeningOrDiscardingHistory(ascii: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let board = folder.appending(path: "A.PcbDoc"), other = folder.appending(path: "B.PcbDoc")
    let data = ascii ? asciiCacheBoard : binaryCacheBoard()
    try data.write(to: board); try data.write(to: other)
    let file = folder.appending(path: "P.PrjPcb")
    try Data("[Design]\n[Document1]\nDocumentPath=A.PcbDoc\n[Document2]\nDocumentPath=B.PcbDoc\n".utf8).write(to: file)
    let store = DocumentStore(), project = try await ProjectSession.open(file, store: store)
    let first = try await project.pcbPicker(at: board.path)
    let binary = ascii ? nil : try await project.pcb(at: board.path), plain = ascii ? try await project.asciiPcb(at: board.path) : nil
    if let binary { _ = try await binary.apply(Transaction("Shift", base: await binary.current.token, commands: [ShiftCachedTrack()])) }
    let shown = try await project.pcbPicker(at: board.path)
    if ascii { _ = try await project.asciiPcb(at: other.path) } else { _ = try await project.pcb(at: other.path) }
    await project.evict(keeping: [board.path])
    #expect(!(await project.isOpen(other.path)))
    let serial = await store.liveSerial(DocumentStore.locator(board.path))
    let history = if let binary { await binary.undoHistory.map(\.label) } else { await plain!.undoHistory.map(\.label) }
    let token = if let binary { await binary.current.token } else { await plain!.current.token }
    #expect(await store.retainedPCBPickerCount == 1)
    await store.trimPCBSceneCaches()
    let state = if let binary { await binary.pcbSceneCacheState } else { await plain!.pcbSceneCacheState }
    #expect(state.builders == 0 && state.results == 0)
    #expect(await store.retainedPCBPickerCount == 0)
    #expect(await store.liveSerial(DocumentStore.locator(board.path)) == serial)
    #expect(!(await project.isOpen(other.path)))
    if let binary {
        let current = await binary.current.token, labels = await binary.undoHistory.map(\.label), retired = await binary.isRetired
        #expect(current == token && labels == history && !retired)
    } else {
        let current = await plain!.current.token, labels = await plain!.undoHistory.map(\.label), retired = await plain!.isRetired
        #expect(current == token && labels == history && !retired)
    }
    #expect(first.value.scene.document == shown.value.scene.document && first.value.scene.objects.count == shown.value.scene.objects.count)
    let gate = PCBSceneGate(); defer { gate.release() }
    await project.useMaskDefaults(solder: 80_000, paste: 0)
    await project.onCheckpoint { point in if point.hasPrefix("picker ") { await gate.pause() } }
    let pending = Task { try await project.pcbPicker(at: board.path) }; defer { pending.cancel() }
    try await cacheUntil { gate.calls == 1 }
    await store.trimPCBSceneCaches(); gate.release()
    let finished = try await pending.value
    #expect(gate.calls == 1 && finished.value.board.maskRules.suffix(2).map(\.expansion) == [80_000, 0])
    #expect(await store.retainedPCBPickerCount == 0)
    let fresh = PCBSceneGate(); defer { fresh.release() }
    await project.onCheckpoint { point in if point.hasPrefix("picker ") { await fresh.pause() } }
    await project.useMaskDefaults(solder: 90_000, paste: 0)
    let changing = Task { try await project.pcbPicker(at: board.path) }; defer { changing.cancel() }
    try await cacheUntil { fresh.calls == 1 }
    if let binary { _ = try await binary.apply(Transaction("Shift again", base: await binary.current.token, commands: [ShiftCachedTrack()])) }
    await project.useMaskDefaults(solder: 100_000, paste: 5_000); fresh.release()
    let current = try await changing.value
    let latest = if let binary { await binary.current.token } else { await plain!.current.token }
    #expect(fresh.calls == 2 && current.version == latest && current.value.board.maskRules.suffix(2).map(\.expansion) == [100_000, 5_000])
    #expect(await store.retainedPCBPickerCount == 1)
    #expect(try Data(contentsOf: board) == data)
    await project.close()
}
