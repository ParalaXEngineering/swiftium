import AltiumFormats
import Foundation
import Metal
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// Debug timings of the largest corpus SchLib and PcbLib through the app's calls, measurement only (no targets yet): File > Open of
/// the lone library (`BoardViewModel.openDocument`, the tab's `LibraryViewer` load and first scene) up to a drawable renderer
/// (`DocumentCanvas` -> `MetalBoardCanvas`: `MetalPCBRenderer(scene: shownScene, textPreparation: .interactive)`), selecting the
/// largest item, one Properties edit (a pin's name, a pad's designator) until the canvas can draw it, Save and the tab close.
/// Prints `PERF doc-<schlib|pcblib>-<action>`, `PERF-PHASE` slices, `PERF-NOTE` sizes and, in Debug, `PERF-COUNTS`. Corpus-gated:
/// cancels without the file or a Metal device, fails then under `SWIFTIUM_QUALIFY_GATES=1`. Wall times: run alone.
@MainActor @Suite struct LargeLibraryTimingTests {
    private let clock = ContinuousClock()

    private func perf(_ name: String, _ kind: PerfBaseline.Class, _ d: Duration, phase: Bool = false) {
        let line = PerfBaseline.line(name, kind, d)
        print(phase ? line.replacingOccurrences(of: "PERF ", with: "PERF-PHASE ") : line)
    }
    /// Polls every millisecond (the main actor stays free for the viewer's tasks).
    private func until(_ done: () -> Bool) async -> Bool {
        let deadline = clock.now + .seconds(600)
        while !done(), !Task.isCancelled, clock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        return done()
    }
    /// `PERF-COUNTS` of the tracked documents since the last call, then zeroed.
    private func counts(_ name: String, _ documents: [DocumentID]) {
        #if DEBUG
        var all: [String: Int] = [:]
        for document in documents { all.merge(PerfBaseline.work(document), uniquingKeysWith: +); WorkCount.reset(document) }
        print("PERF-COUNTS \(name) " + all.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        #endif
    }
    private static func size(_ item: EditableLibraryItem) -> Int {
        if let sheet = item.schematic { return sheet.nodes.count }
        guard let b = item.board else { return 0 }
        return b.tracks.count + b.arcs.count + b.pads.count + b.vias.count + b.fills.count + b.regions.count + b.texts.count + b.bodies.count
    }

    @Test(.isolatedSettings) func largeSchLibTimings() async throws {
        try await timings("schlib", "einsy-rambo/design/libraries/3Delight.SCHLIB")
    }

    @Test(.isolatedSettings) func largePcbLibTimings() async throws {
        try await timings("pcblib", "limesdr-usb-1v4/design/Libraries/LimeMicroAltiumLib_pcbLib.PcbLib")
    }

    private func timings(_ kind: String, _ relative: String) async throws {
        let source = Corpus.root.appending(path: relative), name = "doc-\(kind)"
        guard FileManager.default.fileExists(atPath: source.path), MTLCreateSystemDefaultDevice() != nil else {
            let reason = "\(relative) or Metal device missing: \(source.path)"
            if Corpus.qualifyingGates { Issue.record("\(reason)"); return }
            try Test.cancel("\(reason)")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "\(name)-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: file)
        let store = DocumentStore(recovery: RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600)))
        #if DEBUG
        await store.trackWork()
        defer { Task { await store.untrackWork() } }
        #endif
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: store)

        let flag = Flag()
        // Unstructured: a load that ignores cancellation must not hang the test; every exit cancels it and waits only a bound.
        let opening = Task { await model.openDocument(file); flag.done = true }
        do { try await measure(kind, name, file, model, flag) } catch { await settle(opening, flag); throw error }
        await settle(opening, flag)
    }

    @MainActor private final class Flag { var done = false }

    /// Cancels the open and waits for it up to 30 s (cancellation-aware); records an Issue when it is still running.
    private func settle(_ opening: Task<Void, Never>, _ flag: Flag) async {
        opening.cancel()
        let deadline = clock.now + .seconds(30)
        while !flag.done, clock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        if !flag.done { Issue.record("openDocument still running 30 s after cancel") }
    }

    private func measure(_ kind: String, _ name: String, _ file: URL, _ model: BoardViewModel, _ flag: Flag) async throws {
        // Open: File > Open of a lone library (`openDocument`: the one-file project session and its tab, whose `LibraryViewer`
        // loads the library session and builds the first item's scene off the main actor), then the canvas's renderer. The 3D
        // pane builds only when shown; the navigator lists `viewer.items` (no extra load).
        var start = clock.now
        try #require(await until { !model.libraryViewers.isEmpty || model.error != nil }, "\(model.error ?? "")")
        let viewer = try #require(model.libraryViewers.values.first, "\(model.error ?? "")")
        perf("\(name)-open.project", .loading, clock.now - start, phase: true)
        var mark = clock.now
        try #require(await until { !viewer.isLoading }, "library never loaded")
        perf("\(name)-open.library", .loading, clock.now - mark, phase: true)
        mark = clock.now
        try #require(await until { viewer.scene != nil && !viewer.isSceneLoading || viewer.error != nil }, "first scene never built")
        try #require(viewer.error == nil, "\(viewer.error ?? "")")
        perf("\(name)-open.scene", .loading, clock.now - mark, phase: true)
        mark = clock.now
        let first = try #require(viewer.scene)
        var drawn = try await Task.detached { try MetalPCBRenderer(scene: first, textPreparation: .interactive) }.value
        perf("\(name)-open.renderer", .loading, clock.now - mark, phase: true)
        perf("\(name)-open", .loading, clock.now - start)
        try #require(await until { flag.done }, "openDocument never returned")
        let tab = try #require(model.selectedTab)

        // Repeats, each on its own, not part of the total: what `open.library` parses (the tab's lazy open: the compound file
        // and directory, names only), then what an eager open (the CLI, recovery) parses (the compound file, then every item in turn).
        let data = try Data(contentsOf: file)
        mark = clock.now
        _ = try await EditableLibraryArchive(data: data, kind: kind == "schlib" ? .schematic : .pcb, sourceURL: file, loading: .names)
        perf("\(name)-open.library.names-repeat", .loading, clock.now - mark, phase: true)
        mark = clock.now
        let eager = try await EditableLibraryArchive(data: data, kind: kind == "schlib" ? .schematic : .pcb, sourceURL: file)
        perf("\(name)-open.library.archive-repeat", .loading, clock.now - mark, phase: true)
        mark = clock.now
        if kind == "schlib" {
            let parsed = try SchematicLibrary(data: data, sourceURL: file)
            perf("\(name)-open.library.container-repeat", .loading, clock.now - mark, phase: true)
            mark = clock.now
            for item in parsed.items { _ = try? parsed.symbol(named: item.name, preservingRoot: true) }
        } else {
            let parsed = try PcbLibrary(data: data)
            perf("\(name)-open.library.container-repeat", .loading, clock.now - mark, phase: true)
            mark = clock.now
            for item in parsed.items { _ = try? await parsed.footprint(named: item.name) }
        }
        perf("\(name)-open.library.items-repeat", .loading, clock.now - mark, phase: true)

        // The tab lists stubs: sizes come from the eager repeat (untimed), so the tab's own parse of the largest item stays timed.
        let state = try #require(viewer.editState), library = state.library
        let items = eager.original.order.map { eager.original.items[$0]! }
        var documents = [library.document]
        // An item's scene work records against its own board's / symbol schematic's ID (not the library's), tracked along the
        // library's (`WorkCount.track(_:along:)`) when the item is parsed: list it to print its counts.
        func list(_ item: EditableLibraryItem?) {
            if let id = item?.board?.document ?? item?.schematic?.document, !documents.contains(id) { documents.append(id) }
        }
        // The store tracked the library's ID when it minted it (`trackWork`): the open's counts include the lazy parse and the
        // first item's scene.
        list(viewer.item)
        counts("\(name)-open", documents)
        #if DEBUG
        defer { for document in documents { WorkCount.untrack(document) } }
        #endif
        if kind == "schlib" {
            let pins = items.reduce(0) { n, item in n + (item.schematic.map { s in s.nodes.ids.filter { if case .pin = s.nodes[$0]?.content { true } else { false } }.count } ?? 0) }
            print("PERF-NOTE \(name) bytes=\(try Data(contentsOf: file).count) parts=\(items.count) records=\(items.reduce(0) { $0 + Self.size($1) }) pins=\(pins)")
        } else {
            var models: [String: Int] = [:]
            for item in items { for body in item.stepBodies.values { models[body.modelID] = body.step?.count ?? 0 } }
            func total(_ table: (Board) -> Int) -> Int { items.reduce(0) { $0 + ($1.board.map(table) ?? 0) } }
            print("PERF-NOTE \(name) bytes=\(try Data(contentsOf: file).count) footprints=\(items.count) pads=\(total { $0.pads.count }) tracks=\(total { $0.tracks.count })"
                + " arcs=\(total { $0.arcs.count }) regions=\(total { $0.regions.count }) texts=\(total { $0.texts.count }) bodies=\(total { $0.bodies.count })"
                + " stepBodies=\(items.reduce(0) { $0 + $1.stepBodies.count }) stepModels=\(models.count) stepModelBytes=\(models.values.reduce(0, +))")
        }

        // Select the largest item (a navigator row): its scene, then the canvas's renderer (`MetalBoardCanvas.show` patches the
        // installed renderer, whatever its scene). Already shown: another item first, untimed, whose renderer is built and
        // installed as the canvas does, so the timed build patches that one.
        let largestItem = try #require(items.max { Self.size($0) < Self.size($1) })
        let largest = try #require(viewer.items.first { $0.value.name == largestItem.name })
        if viewer.selectedItem == largest.id, let other = viewer.items.first(where: { $0.id != largest.id }) {
            viewer.selectedItem = other.id
            try #require(await until { !viewer.isSceneLoading }, "other item's scene never built")
            let otherScene = try #require(viewer.scene, "\(viewer.error ?? "")")
            drawn = try await Task.detached { [drawn] in try MetalPCBRenderer(scene: otherScene, textPreparation: .interactive, patching: drawn) }.value
        }
        print("PERF-NOTE \(name)-select-largest item=\(largest.value.name) primitives=\(Self.size(largestItem))")
        var revision = viewer.revision
        start = clock.now
        viewer.selectedItem = largest.id
        try #require(await until { viewer.revision > revision && !viewer.isSceneLoading || viewer.error != nil }, "largest item's scene never built")
        try #require(viewer.error == nil, "\(viewer.error ?? "")")
        perf("\(name)-select-largest.scene", .interactive, clock.now - start, phase: true)
        mark = clock.now
        var shown = try #require(viewer.scene), previous = drawn
        drawn = try await Task.detached { [shown, previous] in try MetalPCBRenderer(scene: shown, textPreparation: .interactive, patching: previous) }.value
        perf("\(name)-select-largest.renderer", .interactive, clock.now - mark, phase: true)
        perf("\(name)-select-largest", .interactive, clock.now - start)
        list(viewer.item)
        counts("\(name)-select-largest", documents)

        // Edit: double-click the object (`beginProperties`, its draft), type a value, Done (`applyDraft`: apply,
        // whose check refuses before publication; the new state starts the scene rebuild), until the patched renderer can draw the new version.
        let item = try #require(viewer.item)
        let object: LibraryObjectID, key: String
        if kind == "schlib" {
            let sheet = try #require(item.schematic)
            let pin = try #require(sheet.nodes.ids.first { if case .pin = sheet.nodes[$0]?.content, (sheet.nodes[$0]?.part ?? 0) <= viewer.part { true } else { false } })
            object = .node(pin); key = "Name"
        } else {
            object = .pad(try #require(item.board?.pads.ids.first { _ in true })); key = "Designator"
        }
        viewer.select(object)
        mark = clock.now
        viewer.beginProperties()
        let draft = try #require(viewer.draft, "\(viewer.error ?? "")")
        perf("\(name)-edit.properties", .interactive, clock.now - mark, phase: true)
        try #require(draft.keys.contains(key), "\(draft.keys)")
        let value = (draft.fields[key] ?? "") + "X"
        draft.fields[key] = value
        // The commit's own checks (materialize, apply, writer check: `capability`, which runs them without publishing),
        // measured on their own (not part of the total).
        let edits = try draft.commands(), session = try #require(viewer.session)
        mark = clock.now
        try #require(await session.capability(edits, base: draft.base) == nil)
        perf("\(name)-edit.preflight-repeat", .interactive, clock.now - mark, phase: true)
        counts("\(name)-edit.preflight-repeat", documents)
        revision = viewer.revision
        start = clock.now
        await viewer.applyDraft()
        try #require(viewer.draft == nil && viewer.error == nil, "\(viewer.error ?? draft.error ?? "")")
        perf("\(name)-edit.commit", .interactive, clock.now - start, phase: true)
        mark = clock.now
        try #require(await until { viewer.revision > revision && !viewer.isSceneLoading || viewer.error != nil }, "edited scene never built")
        try #require(viewer.error == nil, "\(viewer.error ?? "")")
        perf("\(name)-edit.scene", .interactive, clock.now - mark, phase: true)
        mark = clock.now
        shown = try #require(viewer.scene); previous = drawn
        drawn = try await Task.detached { [shown, previous] in try MetalPCBRenderer(scene: shown, textPreparation: .interactive, patching: previous) }.value
        perf("\(name)-edit.renderer", .interactive, clock.now - mark, phase: true)
        perf("\(name)-edit", .interactive, clock.now - start)
        print("PERF-NOTE \(name)-edit renderer reusedGroups=\(drawn.reusedGroups) builtGroups=\(drawn.builtGroups)")
        counts("\(name)-edit", documents)
        let edited = try #require(viewer.item)
        if kind == "schlib", case let .node(pin) = object, case let .pin(_, _, pinName, _)? = edited.schematic?.nodes[pin]?.content {
            #expect(pinName == value)
        } else if case let .pad(pad) = object {
            #expect(edited.board?.pads[pad]?.designator == value)
        } else { Issue.record("edited \(object) not found") }
        #expect(viewer.editState?.dirty == true)
        let editedName = edited.name

        // Save (File > Save: `LibraryViewer.save`, the whole-library writer, staged write and verify), then a repeat of the
        // writer alone (`preflightSave`: serialize and compare the disk bytes, nothing written; not part of the total).
        start = clock.now
        try #require(await viewer.save(), "\(viewer.error ?? "")")
        perf("\(name)-save", .loading, clock.now - start)
        counts("\(name)-save", documents)
        #expect(viewer.editState?.dirty == false)
        // The saved copy, reopened (untimed): the edited pin name / pad designator is in the file.
        let reopened = try await EditableLibraryArchive(data: Data(contentsOf: file), kind: kind == "schlib" ? .schematic : .pcb, sourceURL: file).original
        let again = try #require(reopened.order.compactMap { reopened.items[$0] }.first { $0.name == editedName }, "item \(editedName) missing after save")
        if kind == "schlib" {
            let sheet = try #require(again.schematic)
            #expect(sheet.nodes.ids.contains { if case let .pin(_, _, pinName, _)? = sheet.nodes[$0]?.content { pinName == value } else { false } }, "pin \(value) not saved")
        } else {
            let board = try #require(again.board)
            #expect(board.pads.ids.contains { board.pads[$0]?.designator == value }, "pad \(value) not saved")
        }
        mark = clock.now
        try await session.preflightSave()
        perf("\(name)-save.writer-repeat", .loading, clock.now - mark, phase: true)
        counts("\(name)-save.writer-repeat", documents)

        // Close: the tab's close (`closeTab`: the window's close preparation for this library, then the tab and its one-file
        // project go; the project session's own close runs in a task the tab does not wait for, excluded).
        start = clock.now
        await model.closeTab(tab)?.value
        perf("\(name)-close", .loading, clock.now - start)
        counts("\(name)-close", documents)
        #expect(!model.tabs.contains(tab) && model.projects.isEmpty)
    }
}
