import Foundation
import SwiftUI
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

/// QM-U3: the Properties modal's kind toggle converts the draft's object within its family, previews it and commits one
/// `convert`; while placing it switches the tool; a PcbLib arc has its own family.
@MainActor @Suite struct ShapeKindToggleTests {
    @MainActor private final class Box { var done: Bool? }
    /// `operation` within `seconds`, else an issue: a hung await fails the test rather than holding the test host.
    private func within(_ what: String, _ seconds: Int = 20, _ operation: @escaping @MainActor () async -> Bool) async -> Bool {
        let box = Box(); Task { box.done = await operation() }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while box.done == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        if box.done == nil { Issue.record("\(what) did not finish within \(seconds) s") }
        return box.done ?? false
    }
    private func ready(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    private static let records = ["|RECORD=31|SYSTEMFONT=1|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial",
        "|RECORD=14|LOCATION.X=100|LOCATION.Y=100|CORNER.X=300|CORNER.Y=200|LINEWIDTH=1|COLOR=128|AREACOLOR=11599871|ISSOLID=T|OWNERPARTID=-1",
        "|RECORD=12|LOCATION.X=500|LOCATION.Y=150|RADIUS=50|STARTANGLE=30|ENDANGLE=120|LINEWIDTH=1|COLOR=128|OWNERPARTID=-1",
        "|RECORD=6|LOCATIONCOUNT=3|X1=100|Y1=300|X2=200|Y2=350|X3=300|Y3=300|LINEWIDTH=1|COLOR=128|OWNERPARTID=-1"]
    /// A generated sheet with a rectangle, an arc and a polyline, its record at `index` selected and its draft begun.
    private func open(_ folder: URL, selecting index: Int) async throws -> (BoardViewModel, SheetViewer, LibraryPrimitiveDraft) {
        let file = folder.appending(path: "S.SchDoc")
        try schematicFixture(Self.records).write(to: file)
        let model = BoardViewModel(); _ = await within("open") { await model.openDocument(file); return true }
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        #expect(await ready { viewer.document != nil && viewer.canEdit && viewer.isCurrent })
        let id = try #require(viewer.document?.drawingOrder[index])
        viewer.applyFindSimilar([id], select: true, clear: true, zoom: false, mask: false)
        viewer.beginProperties()
        return (model, viewer, try #require(viewer.draft))
    }

    /// A generated PcbLib with one inserted arc, selected, its draft begun.
    private func pcbArcEditor() async throws -> (LibraryViewer, URL) {
        let arc = Arc(header: PrimitiveHeader(layer: PcbLayer(0x0100_0001)), centerX: 0, centerY: 0, radius: 100_000, startAngle: 0, endAngle: 90, width: 10_000)
        return try await libraryEditor(schematic: false, inserting: .arc(arc))
    }
    /// A generated library with `primitive` inserted, selected, its draft begun.
    private func libraryEditor(schematic: Bool, inserting primitive: LibraryPrimitive) async throws -> (LibraryViewer, URL) {
        let folder = try temporaryFolder()
        let url = folder.appendingPathComponent(schematic ? "Generated.SchLib" : "Generated.PcbLib")
        try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb(stackPads: true)).write(to: url)
        let project = try await ProjectSession.open(document: url)
        let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
        let editor = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes(), defaults: EditorSettings.store)
        await editor.waitUntilLoaded()
        #expect(await ready { editor.scene != nil || editor.error != nil })
        await project.close()
        let item = try #require(editor.selectedItem)
        #expect(await editor.perform([.insertObject(item, primitive)], label: "Insert"))
        editor.beginProperties()
        return (editor, url)
    }

    /// Screenshots (SWIFTIUM_SHOTS=1): the toggle on a rectangle, an arc, a path and a PcbLib arc.
    @Test(.hostedWindow, .enabled(if: shotsEnabled)) func kindToggleScreenshots() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        for (index, state) in [(1, "rectangle"), (2, "arc"), (3, "path")] {
            let (model, viewer, draft) = try await open(folder, selecting: index)
            if state == "arc" { LibraryEditBar(viewer: viewer, draft: draft).pick("Full Circle") }
            try await shoot(LibraryEditBar(viewer: viewer, draft: draft), state)
            viewer.cancelEditing()
            #expect(await within("close") { await model.closeAll() })
        }
        let (editor, url) = try await pcbArcEditor(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await shoot(LibraryEditBar(viewer: editor, draft: try #require(editor.draft)), "pcbarc")
        editor.cancelEditing()
    }
    private func shoot(_ modal: some View, _ state: String) async throws {
        #if os(macOS)
        let window = try await modalWindow(modal, size: CGSize(width: 1200, height: 800))
        try modalShot(window, name: "QM-U3-mac-" + state)
        closeModalWindow(window)
        #else
        let window = try await modalWindow(modal)
        try modalShot(window, name: "QM-U3-ipad-" + state)
        await closeModalWindow(window)
        #endif
    }
}
