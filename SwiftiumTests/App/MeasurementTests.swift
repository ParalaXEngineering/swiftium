import AltiumFormats
import CoreGraphics
import Foundation
import SwiftUI
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
@testable import SwiftiumApp
import SwiftiumEditorWorkspace
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor @Suite struct MeasurementTests {
    @Test(.isolatedSettings) func twoPadCentresMeasureInMilAndMillimetresWithoutEditing() async throws {
        var board = try await PcbLibrary(data: LibraryFixture.pcb(stackPads: true)).footprint(named: "Footprint").board
        let pads = Array(board.pads.ids)
        var first = board.pads[pads[0]]!, second = board.pads[pads[1]]!
        first.x = 0; first.y = 0; second.x = 3_000_000; second.y = 4_000_000
        try board.pads.update(pads[0], to: first); try board.pads.update(pads[1], to: second)
        let scene = PCBScene(board), controls = CanvasControls()
        controls.measurementAnchors = CanvasMeasurement.anchors(board)
        controls.retainedCamera = (scene.document, .init(center: .init(x: 1_500_000, y: 2_000_000), ticksPerPixel: 25_000), 0, 1, 0)
        controls.measurement.begin()
        var edits = 0, picks = 0
        controls.onEditBegin = { _, _, _ in edits += 1; return true }
        controls.onPick = { _, _, _ in picks += 1; return [] }
        let canvas = BoardCanvasView(scene: scene, controls: controls)
        defer { canvas.stop() }
        canvas.frame.size = .init(width: 600, height: 600)
        #if os(macOS)
        canvas.layout()
        #else
        canvas.layoutSubviews()
        #endif
        // Invert the actual canvas transform, including the platform's backing scale.
        let zero = canvas.world(.zero), one = canvas.world(.init(x: 1, y: 1))
        func click(_ p: ScenePoint, near: Double = 0) {
            let point = CGPoint(x: (p.x - zero.x) / (one.x - zero.x) + near, y: (p.y - zero.y) / (one.y - zero.y) + near)
            canvas.pointerDown(point); canvas.pointerUp(point)
        }
        click(.init(x: 0, y: 0)); click(.init(x: 3_000_000, y: 4_000_000), near: 1)
        #expect(controls.measurement.complete && controls.measurement.distance == 5_000_000)
        #expect(controls.measurement.dx == 3_000_000 && controls.measurement.dy == 4_000_000)
        for (unit, expected) in [(LengthUnit.mil, "Distance 500 mil   dX 300 mil   dY 400 mil"), (.mm, "Distance 12.7 mm   dX 7.62 mm   dY 10.16 mm")] {
            controls.measurementUnit = unit
            let objects = controls.measurementObjects(document: board.document, unit: 25_000)
            let labels = objects.compactMap { object -> String? in if case let .text(text) = object.geometry { text.text } else { nil } }
            #expect(labels == [expected])
        }
        #expect(edits == 0 && picks == 0)
        #expect(board.pads[pads[0]] == first && board.pads[pads[1]] == second)
        click(.init(x: 0, y: 0)); #expect(!controls.measurement.complete && controls.measurement.end == nil)
        #if os(macOS)
        canvas.cancelOperation(nil)
        #else
        controls.measurement.cancel()
        #endif
        #expect(!controls.measurement.active && controls.measurementObjects(document: board.document, unit: 1).isEmpty)
    }
    private func library(_ schematic: Bool = false) async throws -> (BoardViewModel, LibraryViewer, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: schematic ? "Measure.SchLib" : "Measure.PcbLib")
        try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb(stackPads: true)).write(to: file)
        let model = BoardViewModel()
        await model.openFile(file)
        let tab = try #require(model.selectedTab), viewer = try #require(model.libraryViewers[tab])
        await viewer.waitUntilLoaded()
        try await ready(viewer)
        return (model, viewer, folder)
    }
    private func ready(_ viewer: LibraryViewer) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while viewer.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!viewer.isSceneLoading && viewer.scene != nil)
    }
    @Test(.isolatedSettings) func enteringMeasureCancelsCanvasDragBeforeRelease() async throws {
        let (model, viewer, folder) = try await library()
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = CommandContext(model: model), controls = viewer.controls
        let scene = try #require(viewer.scene), pad = try #require(viewer.item?.board?.pads.ids.first(where: { _ in true }))
        let before = try #require(viewer.item?.board?.pads[pad]), undo = viewer.editState?.undoCount
        viewer.select(.pad(pad))
        controls.retainedCamera = (scene.document, .init(center: .init(x: Double(before.x), y: Double(before.y)), ticksPerPixel: 25_000), 0, 1, 0)
        let canvas = BoardCanvasView(scene: scene, controls: controls)
        defer { canvas.stop() }
        canvas.frame.size = .init(width: 600, height: 600)
        #if os(macOS)
        canvas.layout()
        #else
        canvas.layoutSubviews()
        #endif
        let zero = canvas.world(.zero), one = canvas.world(.init(x: 1, y: 1))
        let start = CGPoint(x: (Double(before.x) - zero.x) / (one.x - zero.x), y: (Double(before.y) - zero.y) / (one.y - zero.y))
        let end = CGPoint(x: start.x + 40, y: start.y + 20)
        var began = false, commits = 0
        let begin = controls.onEditBegin, finish = controls.onEditEnd
        controls.onEditBegin = { p, t, d in began = begin?(p, t, d) == true; return began }
        controls.onEditEnd = { p in commits += 1; finish?(p) }
        canvas.pointerDown(start); canvas.pointerDragged(end, delta: .init(x: 40, y: 20))
        #expect(began && !controls.editOverlay.isEmpty)
        try #require(EditorCommand.all.first { $0.id == "measure" }).run(context)
        #expect(controls.measurement.active)
        canvas.pointerUp(end)
        await viewer.editsApplied()
        #expect(commits == 0 && viewer.editState?.undoCount == undo && viewer.item?.board?.pads[pad] == before)
        #expect(controls.measurement.start == nil)
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func controlMClosesAlignAndPlaceAndRunsMeasureDirectly() async throws {
        let (model, viewer, folder) = try await library()
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = CommandContext(model: model), controls = viewer.controls
        let canvas = BoardCanvasView(scene: try #require(viewer.scene), controls: controls)
        defer { canvas.stop() }
        var letters = LetterSequence(), ran: [String] = []
        canvas.onKey = { key, point in
            let (outcome, command) = letters.press(key, EditorCommand.all, at: point) { $0.isAvailable(context) && $0.isEnabled(context) }
            if let command { ran.append(command.id); command.run(context) }
            return outcome != .ignored
        }
        for menu in ["Align", "Place"] {
            letters.open(menu); controls.measurement.cancel()
            #if os(macOS)
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0,
                                                    windowNumber: 0, context: nil, characters: "m", charactersIgnoringModifiers: "m", isARepeat: false, keyCode: 46))
            canvas.keyDown(with: event)
            #else
            canvas.measureShortcut()
            #endif
            #expect(!letters.isOpen && controls.measurement.active && viewer.tool == .select)
        }
        #expect(ran == ["measure", "measure"] && viewer.editState?.undoCount == 0)
        #expect(await model.closeAll())
    }
    /// The app's SwiftUI `KeyboardShortcut` conversion of the registry shortcuts (the registry itself is a package test).
    @Test func registryShortcutsConvertToSwiftUIKeyboardShortcuts() {
        let commands = EditorCommand.all
        #expect(commands.first { $0.id == "measure" }?.shortcut?.modifiers == .control)
        #expect(commands.first { $0.id == "project-find" }?.shortcut?.key == KeyEquivalent("f"))
        #expect(commands.first { $0.id == "project-replace" }?.shortcut?.modifiers == [.command, .shift])
    }
}
