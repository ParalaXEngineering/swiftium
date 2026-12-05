import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// The LimeSDR-USB design (15 sheets, 8 OutJobs, PcbDoc, libraries) copied to a temp folder, its 51 MB Project Outputs left
/// out; nil (the gate recorded) without the corpus under `SWIFTIUM_QUALIFY_GATES=1`, else the test is cancelled.
enum LimeSDRCopy {
    static let project = "LimeSDR-USB_1v4.PrjPcb"
    static func make(_ name: String) throws -> URL? {
        let source = Corpus.root.appending(path: "limesdr-usb-1v4/design")
        guard FileManager.default.fileExists(atPath: source.appending(path: project).path) else {
            let reason = "LimeSDR-USB design missing: \(source.path)"
            if Corpus.qualifyingGates { Issue.record("\(reason)"); return nil }
            try Test.cancel("\(reason)")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: name + "-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for item in try FileManager.default.contentsOfDirectory(atPath: source.path) where !item.hasPrefix("Project Outputs") {
                try FileManager.default.copyItem(at: source.appending(path: item), to: folder.appending(path: item))
            }
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
        return folder
    }
}

/// Background steps that finish at their own pace, each timed from one common start (the action's start), never from the end of
/// the step awaited before it. Every wait is bounded (600 s by default); a step that never finishes reads as not done.
@MainActor final class Finishes {
    let start: ContinuousClock.Instant
    init(from start: ContinuousClock.Instant = ContinuousClock.now) { self.start = start }
    private var at: [String: ContinuousClock.Instant] = [:]
    /// Polls every millisecond until `done` or the limit.
    static func poll(seconds: Int = 600, _ done: @MainActor () -> Bool) async -> Bool {
        let clock = ContinuousClock(), deadline = clock.now + .seconds(seconds)
        while !done(), !Task.isCancelled, clock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        return done()
    }
    private var tasks: [Task<Void, Never>] = []
    /// Runs `work` unstructured; its completion is recorded when it returns true. Cancelled by `cancel()` (put it in a `defer`).
    func watch(_ name: String, _ work: @escaping @MainActor () async -> Bool) {
        tasks.append(Task { if await work() { at[name] = ContinuousClock.now } })
    }
    func cancel() { for task in tasks { task.cancel() } }
    /// Waits for every named step; on a timeout (or a cancelled caller) cancels the watchers without awaiting them: a watcher can
    /// sit in `OwnedTasks.wait(for:)`, which awaits another task's value and ignores cancellation.
    func all(_ names: [String], seconds: Int = 600) async -> Bool {
        let ok = await Self.poll(seconds: seconds) { names.allSatisfy { at[$0] != nil } }
        if !ok { cancel() }
        return ok
    }
    func elapsed(_ name: String) -> Duration { (at[name] ?? ContinuousClock.now) - start }
}

/// The LimeSDR-USB project timed headless in Debug through the app's calls: `BoardViewModel.openProject` until the project view
/// can draw (the summary's draft load is a phase after it), its hierarchy, compile and warm-up as background slices; one added project parameter through the summary's Apply (`ProjectParametersDraft.save` ->
/// `saveProjectParameters` -> `saveParameters`, mirrored call by call; `PERF doc-project-apply` with its phases);
/// `closeProject`. Measurement only: `PERF doc-project-*`, `PERF-PHASE`, `PERF-NOTE` and Debug `PERF-COUNTS` lines.
@MainActor @Suite struct LargeProjectTimingTests {
    private let clock = ContinuousClock()

    private func perf(_ name: String, _ kind: PerfBaseline.Class, _ d: Duration, phase: Bool = false) {
        let line = PerfBaseline.line(name, kind, d)
        print(phase ? line.replacingOccurrences(of: "PERF ", with: "PERF-PHASE ") : line)
    }
    /// The project's sheets' counts summed (a ProjectDocument has no DocumentID).
    @discardableResult private func counts(_ name: String, _ documents: [DocumentID]) -> [String: Int] {
        #if DEBUG
        var sum: [String: Int] = [:]
        for document in documents { sum.merge(PerfBaseline.work(document), uniquingKeysWith: +); WorkCount.reset(document) }
        print("PERF-COUNTS \(name) " + sum.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        return sum
        #else
        return [:]
        #endif
    }
    @MainActor final class Mark { var at = ContinuousClock.now }

    @Test(.isolatedSettings) func largeProjectTimings() async throws {
        guard let folder = try LimeSDRCopy.make("doc-project") else { return }
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: LimeSDRCopy.project)
        let store = DocumentStore(recovery: RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600)))
        #if DEBUG
        await store.trackWork()
        defer { Task { await store.untrackWork() } }
        #endif
        let model = BoardViewModel(scopes: SecurityScopes(stopAccess: { _ in }), store: store)

        // Open: what the project view needs before it draws (the session, its subscription and parameter editor). The summary
        // starts its draft load in a `.task` and draws meanwhile, so it is a phase after the total, not part of it. The
        // hierarchy, compile (nets, parts, variants) and warm-up of every open sheet's scene run in the background, each
        // timed from the open start.
        let opening = Finishes()
        defer { opening.cancel() }
        opening.watch("hierarchy") { await Finishes.poll { model.projects.first?.sheetTree != nil || model.projects.first?.compileFailure != nil } }
        opening.watch("compile") { await Finishes.poll { model.projects.first?.snapshot != nil || model.projects.first?.compileFailure != nil } }
        opening.watch("warmup") {
            guard await Finishes.poll({ model.projects.first?.snapshot != nil || model.projects.first?.compileFailure != nil }) else { return false }
            await model.background.wait(for: "warm-up " + url.path)
            return true
        }
        var start = opening.start
        await model.openProject(url)
        let project = try #require(model.projects.first { $0.url == url }, "\(model.error ?? "")")
        perf("doc-project-open", .loading, clock.now - start)
        // Every LimeSDR title block shows =CurrentTime (a template text: a new minute draws the sheet in full, DF-454), so both
        // sessions read one pinned date: an Apply in the next minute must not count 15 sheet scene builds. Pinned before the
        // compile publishes (the warm-up, the only sheet scene request here, starts at the publish).
        let pinned = Date.now
        await project.session.setClockSource { pinned }
        try #require(model.projects.first?.snapshot == nil, "the compile published before the clock was pinned")
        let mark = clock.now
        let draft = model.parameterDraft(url)
        await draft.load()
        perf("doc-project-open.summary-draft", .loading, clock.now - mark, phase: true)
        try #require(draft.editor != nil)
        print("PERF-NOTE doc-project-open summary-draft is outside the total")
        try #require(await opening.all(["hierarchy", "compile", "warmup"]), "background open steps did not finish")
        for name in ["hierarchy", "compile", "warmup"] { perf("doc-project-open.background.\(name)", .loading, opening.elapsed(name), phase: true) }
        // The warm-up builds the main PCB's scene too when the compile opened the board.
        print("PERF-NOTE doc-project-open warm-up pcbOpen=\(await project.session.isOpen(folder.appending(path: "PCB/LimeSDR-USB_1v4.PcbDoc").path))")
        let compiled = try #require(model.projects.first?.compiled, "\(model.projects.first?.compileFailure ?? "")")
        print("PERF-NOTE doc-project input sheets=\(project.session.sheets.count) references=\(project.references.count) outputJobs=\(project.session.outputJobs.count) components=\(compiled.components.count) parameters=\(draft.rows.count)")
        var documents = [project.session.compileDocument]
        for sheet in project.session.sheets { documents.append(try await project.session.sheetEditor(at: sheet.path).state().sheet.document) }
        #if DEBUG
        // The store tracked each sheet's ID and the compile's when it minted them (`trackWork`): the open's counts include the
        // sheets' parses and the compile.
        counts("doc-project-open", documents)
        // The open board's counts restart here and are read once, at the background check below (never between: a read and its reset are two locks).
        let boardPath = folder.appending(path: "PCB/LimeSDR-USB_1v4.PcbDoc").path
        try #require(await project.session.isOpen(boardPath), "the LimeSDR board is not open: the DF-354 gate needs its scene counts")
        let board = try await project.session.pcb(at: boardPath).current.document.board.document
        WorkCount.reset(board)
        #endif

        // Apply: the summary's Apply of one added parameter (one user action: apply, save, swap, refresh) (`ProjectParametersDraft.save`: `saveProjectParameters`, then
        // the draft's private `refresh`), mirrored call by call, its slices timed apart: the
        // transaction (its archive check re-reads the written project), the save, the project session opened over the saved
        // document and swapped in. The draft's `refresh` follows, as `save()` runs it after a success (the summary's
        // `.task(id: project.session.parameters)` also runs `load()` once the session changes, concurrently, excluded).
        draft.rows.append(ProjectParameter(name: "DocPerf", value: "1"))
        let editor = try #require(draft.editor), rows = draft.rows, options = draft.options, base = draft.base, old = project.session.store
        let marks = (edited: Mark(), written: Mark(), reopened: Mark())
        // The new session's compile and warm-up are waited for by identity: the snapshot of the compile before the Apply is still
        // shown (the swap keeps it) until the new session publishes another. Watchers start before the action.
        let before = model.projects.first?.snapshot?.id
        let again = Finishes()
        defer { again.cancel() }
        again.watch("compile") { await Finishes.poll { model.projects.first?.snapshot?.id != before } }
        again.watch("warmup") {
            guard await Finishes.poll({ model.projects.first?.snapshot?.id != before }) else { return false }
            await model.background.wait(for: "warm-up " + url.path)
            return true
        }
        start = again.start
        // As `ProjectParametersDraft.save`: the state read before the save is part of the Apply.
        _ = await editor.parameterState()
        let stateRead = clock.now
        // As `saveProjectParameters`: loading, so the parameter editor's publication does not swap the session itself meanwhile.
        model.isLoading = true; model.error = nil
        await model.changeProjectWhileLoading(url, updating: {
            let lease = try await editor.acquireControl(client: "Project Parameters")
            _ = try await editor.apply([.properties(rows, options)], base: base, label: "Project Parameters", as: lease)
            marks.edited.at = ContinuousClock.now
            try await editor.save(as: lease)
            try await editor.releaseControl(lease)
            marks.written.at = ContinuousClock.now
            let session = try await ProjectSession.open(url, document: await editor.current.document, store: old)
            marks.reopened.at = ContinuousClock.now
            // The open's pinned date (above), before the swap adopts the scenes and the warm-up asks for them.
            await session.setClockSource { pinned }
            return session
        })
        model.isLoading = false
        let swapped = clock.now
        try #require(model.error == nil, "\(model.error ?? "")")
        // `ProjectParametersDraft.refresh` (private), call by call through the draft's public fields.
        let state = await editor.parameterState()
        draft.rows = state.rows; draft.saved = draft.rows; draft.base = state.version
        draft.options = state.options; draft.savedOptions = draft.options
        draft.undoCount = state.undoCount; draft.redoCount = state.redoCount; draft.needsSave = state.dirty
        let refreshed = clock.now
        // The counts and the checks below are outside every timed span.
        perf("doc-project-apply", .interactive, refreshed - start)
        perf("doc-project-apply.state", .interactive, stateRead - start, phase: true)
        perf("doc-project-apply.apply", .interactive, marks.edited.at - stateRead, phase: true)
        perf("doc-project-apply.writer", .interactive, marks.written.at - marks.edited.at, phase: true)
        perf("doc-project-apply.reopen", .interactive, marks.reopened.at - marks.written.at, phase: true)
        perf("doc-project-apply.swap", .interactive, swapped - marks.reopened.at, phase: true)
        perf("doc-project-apply.refresh", .interactive, refreshed - swapped, phase: true)
        counts("doc-project-apply", documents)
        try #require(!draft.dirty && draft.saved.contains { $0.name == "DocPerf" && $0.value == "1" })
        try #require(try String(decoding: Data(contentsOf: url), as: UTF8.self).contains("DocPerf"))
        // The new session compiles again (merge only: boards, libraries and sheet scenes carried over, DF-354; the PCB scene
        // is kept when no board text reads the added parameter), timed from the Apply's start.
        try #require(await again.all(["compile", "warmup"]), "background apply steps did not finish")
        for name in ["compile", "warmup"] { perf("doc-project-apply.background.\(name)", .loading, again.elapsed(name), phase: true) }
        // The new session's compile ID (the store minted and tracked it at the reopen) is listed only now: its compile, however
        // early it finished, counts here, not in the Apply's.
        documents.append(try #require(model.projects.first?.session.compileDocument))
        // Gated (DF-354): sheets, compile and the open board, counted from the Apply's start (one read): no board scene build is listed.
        #if DEBUG
        PerfBaseline.check("doc-project-apply.background", .loading, again.elapsed("warmup"), counts("doc-project-apply.background", documents + [board]))
        #endif

        // Close.
        let session = try #require(model.projects.first?.session)
        start = clock.now
        await model.closeProject(url)
        perf("doc-project-close", .loading, clock.now - start)
        counts("doc-project-close", documents)
        #expect(model.projects.isEmpty)
        #expect(await session.isClosed)
    }
}
