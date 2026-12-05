import AltiumFormats
import Foundation
import SwiftUI
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@MainActor @Suite struct MultiObjectEditingTests {
    private func ready(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }
    @Test func threeNetLabelsShareAPropertyDraftAndUndoRestoresEveryFont() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "S.SchDoc")
        try schematicFixture(["|RECORD=31|SYSTEMFONT=2|FONTIDCOUNT=2|SIZE1=10|FONTNAME1=Arial|SIZE2=12|FONTNAME2=Courier New|BOLD2=T",
            "|RECORD=25|TEXT=A|LOCATION.X=100|FONTID=0", "|RECORD=25|TEXT=B|LOCATION.X=200|FONTID=2", "|RECORD=25|TEXT=C|LOCATION.X=300|FONTID=1"])
            .write(to: file)
        let model = BoardViewModel(); await model.openDocument(file)
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        #expect(await ready { viewer.document != nil && viewer.canEdit && viewer.isCurrent })
        let sheet = try #require(viewer.document), ids = Set(sheet.drawingOrder.dropFirst())
        viewer.applyFindSimilar(ids, select: true, clear: true, zoom: false, mask: false)
        #expect(viewer.canToggleEditing)
        viewer.beginProperties()
        let draft = try #require(viewer.draft)
        #expect(draft.isMultiple && draft.objects.count == 3)
        #expect(draft.properties.first { $0.key == "Font" }?.mixed == true && draft.fields["Font"] == "")
        let form = LibraryEditBar(viewer: viewer, draft: draft); _ = form.body
        draft.editFont("Font", component: "size", text: "18")
        #expect(draft.error == nil)
        await viewer.applyDraft()
        #expect(await ready { viewer.draft == nil && viewer.isCurrent && viewer.undoCount == 1 })
        let changed = try #require(viewer.document)
        for id in ids {
            let font = changed.nodes[id]!.font
            let context = LibraryProperties.sheetContext(changed, selected: id, info: nil, context: .init(unit: .mil))
            #expect(context.font(font)?.size == 18)
            let originalContext = LibraryProperties.sheetContext(sheet, selected: id, info: nil, context: .init(unit: .mil))
            #expect(context.font(font)?.name == originalContext.font(sheet.nodes[id]!.font)?.name)
            #expect(context.font(font)?.bold == originalContext.font(sheet.nodes[id]!.font)?.bold)
            #expect(changed.nodes[id]?.content == sheet.nodes[id]?.content && changed.nodes[id]?.location == sheet.nodes[id]?.location)
        }
        #expect(viewer.selection == ids)
        await viewer.undo()
        #expect(await ready { viewer.isCurrent && viewer.undoCount == 0 && viewer.document?.hasSameContent(as: sheet) == true })
        #expect(await model.closeAll())
    }
    @Test func identityCountsTheKind() {
        #expect(LibraryEditBar<SheetViewer>.count(3, "Net Label") == "3 Net Labels")
        #expect(LibraryEditBar<SheetViewer>.count(2, "Bus Entry") == "2 Bus Entries" && LibraryEditBar<SheetViewer>.count(4, "Bus") == "4 Buses")
        #expect(LibraryEditBar<SheetViewer>.count(1, "Pad") == "1 Pad")
    }
    @Test(.hostedWindow) func toolbarSelectionFilterStopsPickingAKindShowsTheBadgeAndPersistsOnReopen() async throws {
        let settings = TestSettings()
        try await EditorSettings.$testStore.withValue(settings) {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appending(path: "S.SchDoc")
            try schematicFixture(["|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0", "|RECORD=25|TEXT=A|LOCATION.X=200|LOCATION.Y=100"])
                .write(to: file)
            let model = BoardViewModel(); await model.openDocument(file)
            let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
            #expect(await ready { viewer.scene != nil && CommandContext(model: model).editor === viewer })
            let editor = try #require(CommandContext(model: model).editor), wire = try #require(viewer.schematic).drawingOrder[1]
            #expect(SelectionFilterButton.badge(editor) == nil)
            _ = viewer.controls.onPick?(.init(x: 5_000_000, y: 0), 1_000, false)
            #expect(viewer.selection == [wire])
            SelectionFilterButton.binding(editor, "Wire").wrappedValue = false
            #expect(viewer.selection.isEmpty && SelectionFilterButton.badge(editor) == "1")
            _ = viewer.controls.onPick?(.init(x: 5_000_000, y: 0), 1_000, false)
            #expect(viewer.selection.isEmpty)
            if shotsEnabled {
                SelectionFilterButton.debugOpen = true
                defer { SelectionFilterButton.debugOpen = false }
                #if os(macOS)
                // The toolbar and the popover are their own windows' views: the hosting view alone has neither.
                try await windowShots(EditorShell(model: model), size: .init(width: 1100, height: 700), name: "Q11-ui-mac-filter")
                #else
                try await shot(EditorShell(model: model), size: .init(width: 1180, height: 820), name: "Q11-ui-ipad-filter")
                #endif
            }
            #expect(await model.closeAll())
            await model.openDocument(file)
            let reopened = try #require(model.selectedTab.flatMap { model.viewers[$0] })
            #expect(reopened !== viewer && !reopened.selectionFilter.allows("Wire") && SelectionFilterButton.badge(reopened) == "1")
            #expect(await model.closeAll())
        }
    }
}

#if os(macOS)
import AppKit
/// Screenshots: the window with its toolbar, then any popover open on it ("-popover"), into `shot`'s folder.
@MainActor private func windowShots(_ view: some View, size: CGSize, name: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "N6-ui-shots", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let controller = NSHostingController(rootView: view.environment(\.colorScheme, .light))
    controller.sceneBridgingOptions = [.toolbars, .title]
    let window = NSWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .aqua)
    window.setContentSize(size); window.orderFront(nil)
    defer { window.close() }
    try await Task.sleep(for: .seconds(2))
    let popovers = NSApp.windows.filter { $0 !== window && $0.isVisible && String(describing: type(of: $0)).contains("Popover") }
    for (index, shown) in ([window] + popovers).enumerated() {
        let view = try #require(shown.contentView?.superview ?? shown.contentView)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: folder.appending(path: name + (index == 0 ? "" : "-popover") + ".png"))
    }
}
#endif
import SwiftiumEditor
import SwiftiumEditorPCB
