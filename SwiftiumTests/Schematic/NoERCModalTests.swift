import Foundation
import SwiftUI
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

/// Q1-ui: the No ERC Properties modal edits every Q1 field through the shared session.
@MainActor @Suite struct NoERCModalTests {
    @MainActor private final class Box { var done: Bool? }
    /// `operation` within `seconds`, else an issue: a hung await fails the test rather than holding the test host.
    private func within(_ what: String, _ seconds: Int = 20, _ operation: @escaping @MainActor () async -> Bool) async -> Bool {
        let box = Box(); Task { box.done = await operation() }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while box.done == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        if box.done == nil { Issue.record("\(what) did not finish within \(seconds) s") }
        return box.done ?? false
    }
    private static let sheet = "|RECORD=31|SYSTEMFONT=1|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial"
    private func ready(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }
    /// A generated sheet with one No ERC (all violations, Thin Cross), open with it selected and its Properties draft begun.
    private func openMarker(_ folder: URL, extra: String = "") async throws -> (BoardViewModel, SheetViewer, Schematic, SchematicNodeID, LibraryPrimitiveDraft) {
        let file = folder.appending(path: "S.SchDoc")
        try schematicFixture([Self.sheet, "|RECORD=22|LOCATION.X=100|LOCATION.Y=100|COLOR=255|ISACTIVE=T|SUPPRESSALL=T|SYMBOL=Thin Cross" + extra]).write(to: file)
        let model = BoardViewModel(); _ = await within("open") { await model.openDocument(file); return true }
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        #expect(await ready { viewer.document != nil && viewer.canEdit && viewer.isCurrent })
        let sheet = try #require(viewer.document), id = try #require(sheet.drawingOrder.last)
        viewer.applyFindSimilar([id], select: true, clear: true, zoom: false, mask: false)
        viewer.beginProperties()
        return (model, viewer, sheet, id, try #require(viewer.draft))
    }
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    /// The checklist's tick, as the modal's binding applies it.
    private func tick(_ draft: LibraryPrimitiveDraft, _ key: String, _ value: String) throws {
        let p = try #require(draft.properties.first { $0.key == key })
        let option = try #require(p.options.first { $0.value.caseInsensitiveCompare(value) == .orderedSame })
        draft.edit(key, InspectorChecklist.toggled(Set(InspectorChecklist.values(draft.fields[key] ?? "")), option.value, on: true, options: p.options)); draft.refresh()
        #expect(draft.error == nil)
    }

    @Test func specificViolationReachesTheDocumentAndUndoRestoresIt() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, sheet, id, draft) = try await openMarker(folder)
        _ = LibraryEditBar(viewer: viewer, draft: draft).body
        #expect(draft.fields["Suppress"] == "All violations")
        draft.edit("Suppress", "Specific violations"); draft.refresh()
        let violations = try #require(draft.properties.first { $0.key == "Suppressed violations" })
        let name = try #require(violations.options.first { $0.value.caseInsensitiveCompare("Nets with only one pin") == .orderedSame })
        #expect(name.group == "Nets" && name.checkedBySwiftium)
        #expect(violations.options.contains { !$0.checkedBySwiftium } && Set(violations.options.map(\.group)) == ["Buses", "Components", "Documents", "Harnesses", "Nets", "Others", "Parameters", "Swiftium check"])
        try tick(draft, "Suppressed violations", name.value)
        try tick(draft, "Connection pairs", "SEU_UNC")
        _ = await within("apply") { await viewer.applyDraft(); return true }
        #expect(await ready { viewer.draft == nil && viewer.isCurrent && viewer.undoCount == 1 })
        let marker = try #require(viewer.document?.nodes[id])
        #expect(marker.properties["SUPPRESSALL"] == "F")
        #expect(marker.properties["ERRORKINDSETTOSUPPRESS"] == "\"\(name.value)\"")
        #expect(marker.properties["CONNECTIONPAIRSTOSUPPRESS"] == "SEU_UNC")
        _ = await within("undo") { await viewer.undo(); return true }
        #expect(await ready { viewer.isCurrent && viewer.undoCount == 0 && viewer.document?.hasSameContent(as: sheet) == true })
        #expect(await within("close") { await model.closeAll() })
    }

    @Test func symbolPickerChangesSymbol() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, _, id, draft) = try await openMarker(folder)
        guard case let .choice(options)? = draft.properties.first(where: { $0.key == "Symbol" })?.kind else { Issue.record("Symbol is not a choice"); return }
        #expect(options == ["Thin Cross", "Small Cross", "Checkbox", "Thick Cross", "Triangle"])
        for option in options { #expect(!InspectorTiles.glyph(option, CGSize(width: 30, height: 20)).isEmpty, "\(option)") }
        draft.edit("Symbol", "Triangle"); draft.refresh()
        _ = await within("apply") { await viewer.applyDraft(); return true }
        #expect(await ready { viewer.draft == nil && viewer.isCurrent && viewer.undoCount == 1 })
        #expect(viewer.document?.nodes[id]?.properties["SYMBOL"] == "Triangle")
        _ = await within("undo") { await viewer.undo(); return true }
        #expect(await ready { viewer.isCurrent && viewer.undoCount == 0 })
        #expect(await within("close") { await model.closeAll() })
    }

    /// Every editable key on the board (QM-U2), in the brief's sections; More holds read-only facts only.
    @Test func layoutPlacesEveryEditableKey() {
        let properties = LibraryProperties.fields(.init(.node(.altiumDefault(.noERC))), LibraryPrimitiveDraft.context(.mil))
        let blocks = InspectorLayout.resolve("No ERC", properties)
        #expect(blocks.map(\.title).prefix(3) == ["Properties", "Suppressed Violations", "Location"])
        let more = Set(blocks.filter { $0.title == "More" }.flatMap(\.rows).flatMap(\.keys))
        #expect(properties.filter { $0.editable && more.contains($0.key) }.isEmpty, "\(more)")
        #expect(Set(blocks.flatMap(\.rows).flatMap(\.keys)).isSuperset(of: ["Symbol", "Color", "Active", "Suppress", "Suppressed violations", "Connection pairs", "X", "Y", "Orientation"]))
    }

    /// A multi-selection whose lists differ: indeterminate values; the first tick starts from every value any marker has.
    @Test func mixedListsStartFromEveryValue() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "S.SchDoc")
        try schematicFixture([Self.sheet, "|RECORD=22|LOCATION.X=100|LOCATION.Y=100|SUPPRESSALL=F|CONNECTIONPAIRSTOSUPPRESS=SEU_UNC",
                              "|RECORD=22|LOCATION.X=200|LOCATION.Y=100|SUPPRESSALL=F|CONNECTIONPAIRSTOSUPPRESS=SEU_UNC,PNB_PNR"]).write(to: file)
        let model = BoardViewModel(); _ = await within("open") { await model.openDocument(file); return true }
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        #expect(await ready { viewer.document != nil && viewer.canEdit && viewer.isCurrent })
        let sheet = try #require(viewer.document), ids = Set(sheet.drawingOrder.dropFirst())
        viewer.applyFindSimilar(ids, select: true, clear: true, zoom: false, mask: false)
        viewer.beginProperties()
        let draft = try #require(viewer.draft)
        #expect(draft.isMultiple && draft.properties.first { $0.key == "Connection pairs" }?.mixed == true)
        #expect(Set(draft.values("Connection pairs").map { Set(InspectorChecklist.values($0)) }) == [["SEU_UNC"], ["SEU_UNC", "PNB_PNR"]])
        _ = LibraryEditBar(viewer: viewer, draft: draft).body
        viewer.cancelEditing()
        #expect(await within("close") { await model.closeAll() })
    }

    /// Screenshots (SWIFTIUM_SHOTS=1): All violations, then Specific with the checklists.
    @Test(.hostedWindow, .enabled(if: shotsEnabled)) func noERCModalScreenshots() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, _, _, draft) = try await openMarker(folder, extra: "|ERRORKINDSETTOSUPPRESS=\"Nets with no driving source\",\"Legacy check\"")
        for state in ["all", "specific"] {
            if state == "specific" {
                draft.edit("Suppress", "Specific violations"); draft.refresh()
                try tick(draft, "Suppressed violations", "Nets with only one pin")
                try tick(draft, "Connection pairs", "SEU_UNC")
            }
            let modal = LibraryEditBar(viewer: viewer, draft: draft)
            #if os(macOS)
            // A taller window for Specific: the checklist below the preview in the shot.
            let window = try await modalWindow(modal, size: CGSize(width: 1200, height: state == "all" ? 800 : 1400))
            try modalShot(window, name: "Q1-ui-mac-" + state)
            closeModalWindow(window)
            #else
            let window = try await modalWindow(modal)
            try modalShot(window, name: "Q1-ui-ipad-" + state)
            await closeModalWindow(window)
            #endif
        }
        viewer.cancelEditing()
        #expect(await within("close") { await model.closeAll() })
    }
}
