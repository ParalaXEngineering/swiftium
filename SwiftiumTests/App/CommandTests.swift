import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftiumDerived
import SwiftUI
import Testing
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@MainActor @Test func popupStaysInsideTheCanvas() {
    let size = CGSize(width: 200, height: 100), canvas = CGSize(width: 800, height: 600)
    #expect(DocumentCanvas.center(of: size, at: nil, in: canvas) == CGPoint(x: 400, y: 300))
    #expect(DocumentCanvas.center(of: size, at: CGPoint(x: 10, y: 20), in: canvas) == CGPoint(x: 110, y: 70))
    #expect(DocumentCanvas.center(of: size, at: CGPoint(x: 790, y: 590), in: canvas) == CGPoint(x: 700, y: 550))
}

/// I6: a submenu's popup opens beside its menu (the letters are `LetterSequenceTests` in the package).
@MainActor @Test func submenuPopupsCascadeBesideTheirMenu() {
    // Right of the menu at the submenu's row; left of it when the canvas ends; kept inside the canvas.
    let menu = CGRect(x: 100, y: 50, width: 200, height: 300), size = CGSize(width: 150, height: 100), canvas = CGSize(width: 800, height: 400)
    #expect(DocumentCanvas.cascade(size, beside: menu, row: 40, in: canvas) == CGPoint(x: 375, y: 140))
    #expect(DocumentCanvas.cascade(size, beside: menu.offsetBy(dx: 400, dy: 0), row: 280, in: canvas) == CGPoint(x: 425, y: 350))
}

@MainActor private func waitUntil(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(predicate())
}

#if os(macOS)
/// The toolbar's Place popup moves the keyboard from a focused text field to the canvas.
@MainActor @Test func keyboardRequestTakesFocusFromATextField() {
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
    let field = NSTextField(frame: .init(x: 0, y: 0, width: 100, height: 20)), controls = CanvasControls()
    let canvas = BoardCanvasView(scene: PCBScene(objects: [], layers: [], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: DocumentID()), controls: controls)
    defer { canvas.stop() }
    window.contentView?.addSubview(field); window.contentView?.addSubview(canvas)
    #expect(window.makeFirstResponder(field) && window.firstResponder !== canvas)
    canvas.update(controls)
    #expect(window.firstResponder !== canvas)
    controls.keyboardRequest += 1; canvas.update(controls)
    #expect(window.firstResponder === canvas)
}
#endif

/// Every icon the command table names (and the shell's Place button and popup checkmark) exists: a custom symbol,
/// a legacy template image of the app or an SF Symbol of this OS. Place tools draw with the app's own icons.
/// Icons ahead of their tools (D3/D4 shapes, A6 capsule, B6 layer rail) are checked too.
@MainActor @Test func everyCommandIconResolves() {
    let drawn = ["arc-center", "arc-edge", "bezier", "ellipse", "elliptical-arc", "fill", "flip", "full-circle", "ieee-symbol",
                 "image", "layer-rail", "line", "origin", "pie", "place", "polyline", "rectangle", "round-rectangle", "select",
                 "snap", "solid-region", "string", "symbol-polygon", "text-frame", "text", "units"].map { "sw." + $0 }
    let names = EditorCommand.all.compactMap(\.icon) + drawn + ["checkmark"]
    #expect(EditorCommand.all.filter { $0.section == .place }.allSatisfy { $0.icon?.hasPrefix("sw.") == true })
    for name in Set(names) {
        #if os(macOS)
        let image = name.hasPrefix("sw.") ? NSImage(named: name) : NSImage(systemSymbolName: name, accessibilityDescription: nil)
        let template = image?.isTemplate == true
        #else
        let image = name.hasPrefix("sw.") ? UIImage(named: name) : UIImage(systemName: name)
        let template = image?.renderingMode == .alwaysTemplate
        #endif
        #expect(image != nil, "\(name) does not resolve")
        if name.hasPrefix("sw.eda-") {
            #if os(macOS)
            #expect(image?.withSymbolConfiguration(.init(pointSize: 18, weight: .regular)) != nil, "\(name) is not a symbol image")
            #else
            #expect(image?.isSymbolImage == true, "\(name) is not a symbol image")
            #endif
        } else {
            #expect(!name.hasPrefix("sw.") || template, "\(name) is not a template image")
        }
    }
}

/// The grid dropdown keeps the exact current step, even when it is absent from the chosen unit's presets.
@MainActor @Test func theGridEditorKeepsAnUnchangedStep() {
    let exact = GridPresets.ticks(0.05, .mm)
    let options = EditorSettingsView.gridOptions(GridPresets.shared[.mil].map { GridPresets.ticks($0, .mil) }, exact)
    #expect(options.contains(exact))
    #expect(options.filter { $0 == exact }.count == 1)
}

/// A letter popup taller than its canvas (many grid presets) scrolls within it instead of overflowing.
@MainActor @Test func aLongLetterPopupStaysWithinTheCanvas() async throws {
    final class Size { var value = CGSize.zero }
    let size = Size()
    let items = (0..<60).map { LetterPopup.Item(id: "\($0)", letter: nil, title: "\($0) mil", icon: nil, isOn: false, enabled: true) { } }
    let view = GeometryReader { _ in
        LetterPopupView(popup: LetterPopup(title: "Snap Grid", items: items, anchor: nil)).onGeometryChange(for: CGSize.self) { $0.size } action: { size.value = $0 }
    }
    #if os(macOS)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: view)
    defer { window.contentView = nil; window.close() }
    #else
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 300))
    window.rootViewController = UIHostingController(rootView: view); window.isHidden = false
    defer { window.isHidden = true }
    #endif
    let deadline = ContinuousClock.now + .seconds(10)
    while size.value == .zero, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(size.value.height > 100 && size.value.height <= 300 && size.value.width >= 200)
}

/// Editor-ux F12: letter popups underline the accelerator's first occurrence in the title, any case; a title without it gets a
/// badge. Altium's Sheet Entry (P A) and Align Vertical Centres (A D) use badges.
@MainActor @Test func letterPopupsUnderlineTheAcceleratorInTheTitle() throws {
    func offset(_ title: String, _ letter: Character?) -> Int? { LetterPopupView.mnemonic(title, letter).map { title.distance(from: title.startIndex, to: $0.lowerBound) } }
    #expect(offset("Pad", "P") == 0 && offset("Arc (Edge)", "E") == 5 && offset("Bezier", "Z") == 2 && offset("Solid Region", "R") == 6 && offset("Flip Board", "B") == 5)
    #expect(offset("Fit", "X") == nil && offset("Parameter", nil) == nil)
    let lettered = EditorCommand.all.filter { $0.accelerator != nil && !["place.Sheet Entry", "arrange.verticalCenters"].contains($0.id) }
    #expect(!lettered.isEmpty && lettered.allSatisfy { LetterPopupView.mnemonic($0.title, $0.accelerator) != nil })
    let vertical = try #require(EditorCommand.all.first { $0.id == "arrange.verticalCenters" })
    #expect(vertical.accelerator == "D" && LetterPopupView.mnemonic(vertical.title, vertical.accelerator) == nil)
}

@MainActor @Test func gridCommandOnlyOpensForEditableLibraryTabs() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let board = folder.appendingPathComponent("Board.PcbDoc"), library = folder.appendingPathComponent("Footprint.PcbLib")
    try Data("|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n".utf8).write(to: board)
    try LibraryFixture.pcb().write(to: library)
    let model = BoardViewModel(), context = CommandContext(model: model)
    let command = try #require(EditorCommand.all.first { $0.id == "gridEditor" })
    for url in [board, library] {
        await model.openFile(url)
        if url == board { #expect(!command.isAvailable(context)) }
        else {
            #expect(command.isAvailable(context) && command.isEnabled(context))
            command.run(context)
            #expect(context.library?.editingGrid == true)
        }
    }
}

@MainActor @Test func compactGridDialogAppliesCustomStepsAndEditsPresets() throws {
    let settings = TestSettings(), presets = GridPresets(store: settings.defaults)
    var grid = 100_000.0
    let dialog = GridSettings(unit: .constant(.mm), grid: Binding(get: { grid }, set: { grid = $0 }), snap: .constant(true), showGrid: .constant(true), schematic: false, store: settings.defaults, presets: presets)
    #expect(dialog.setStep("0.2mm"))
    #expect(grid == GridPresets.ticks(0.2, .mm))
    #expect(!dialog.setStep("0") && !dialog.setStep("300mm"))
    #expect(grid == GridPresets.ticks(0.2, .mm))
    #expect(dialog.setPreset("0.2mm"))
    let index = try #require(presets[.mm].firstIndex(of: 0.2))
    #expect(dialog.setPreset("0.3mm", at: index))
    #expect(presets[.mm][index] == 0.3)
    #expect(!dialog.setPreset("0.3mm"))
    presets.remove(at: index, .mm)
    #expect(GridPresets(store: settings.defaults)[.mm] == GridPresets.standard[.mm])
}

#if os(iOS)
@MainActor private final class SceneCommandCapture {
    var context: CommandContext?
}

private struct SceneCommandProbe: View {
    @FocusedValue(\.commandContext) private var context
    let capture: SceneCommandCapture
    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .onChange(of: context?.closeWindow != nil, initial: true) { capture.context = context }
    }
}

/// B38: on the iOS 27 iPad simulator, SpringBoard's re-layout of a prominent scene can abort backboardd (Metal texture
/// validation in the render server), which kills the host and can end the run; a killed run also leaves its
/// prominent scene restored at the next launch. So on that simulator this test runs in its own invocation
/// (`SWIFTIUM_SCENE_TESTS=1`, gui-handoff.md) and is reported as skipped in the full run; devices and other runtimes run it.
#if targetEnvironment(simulator)
let b38Simulator = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27
#else
let b38Simulator = false
#endif
let sceneTestsEnabled = !b38Simulator || ProcessInfo.processInfo.environment["SWIFTIUM_SCENE_TESTS"] == "1"

@MainActor @Test(.hostedWindow, .enabled(if: sceneTestsEnabled, "B38: on the iOS 27 simulator run alone with SWIFTIUM_SCENE_TESTS=1"))
func foregroundScenesCloseThroughShellContext() async throws {
    let app = UIApplication.shared
    let first = try #require(app.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    if b38Simulator {
        try #require(first.coordinateSpace.bounds.size == first.screen.bounds.size && app.openSessions.count == 1,
                     "A killed run left its prominent scene restored (B38): uninstall the app from the simulator first")
    }
    let previous = first.windows.first { $0.isKeyWindow }
    let sessions = Set(app.connectedScenes.map { $0.session.persistentIdentifier })
    func restoreScene() async throws {
        for scene in app.connectedScenes where !sessions.contains(scene.session.persistentIdentifier) {
            app.requestSceneSessionDestruction(scene.session, options: nil)
        }
        app.requestSceneSessionActivation(first.session, userActivity: nil, options: nil)
        previous?.makeKey()
        try await waitUntil {
            first.activationState == .foregroundActive && (previous == nil || previous?.isKeyWindow == true)
                && app.connectedScenes.allSatisfy { sessions.contains($0.session.persistentIdentifier) }
        }
    }
    do {
        let options = UIWindowScene.ActivationRequestOptions()
        // A prominent auxiliary scene keeps its requesting scene onscreen even without tiled windowing.
        options.requestingScene = first; options.placement = .prominent()
        var activationError: String?
        app.requestSceneSessionActivation(nil, userActivity: nil, options: options) { activationError = $0.localizedDescription }
        func newScene() -> UIWindowScene? {
            app.connectedScenes.compactMap { $0 as? UIWindowScene }.first { !sessions.contains($0.session.persistentIdentifier) }
        }
        try await waitUntil { newScene() != nil || activationError != nil }
        try #require(activationError == nil, Comment(rawValue: activationError ?? ""))
        let second = try #require(newScene())
        func foreground(_ scene: UIWindowScene) -> Bool { scene.activationState == .foregroundActive || scene.activationState == .foregroundInactive }
        try await waitUntil { foreground(first) && foreground(second) }
        try #require(foreground(first) && foreground(second), "Two foreground scenes are required")

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = LibraryFixture.pcb(), store = DocumentStore()
        var models: [BoardViewModel] = [], viewers: [LibraryViewer] = [], windows: [UIWindow] = [], captures: [SceneCommandCapture] = []
        defer {
            for model in models { model.closePrompt?.finish(.cancel); model.closePrompt = nil }
            for window in windows { window.isHidden = true; window.rootViewController = nil }
        }
        for (i, scene) in [first, second].enumerated() {
            let url = folder.appending(path: "Scene\(i).PcbLib"); try original.write(to: url)
            let model = BoardViewModel(scopes: SecurityScopes(), store: store)
            await model.openFile(url)
            let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
            await viewer.waitUntilLoaded(); await viewer.renameItem("Edited\(i)")
            try await waitUntil { viewer.editState?.dirty == true && !viewer.isMutating }
            let capture = SceneCommandCapture(), window = UIWindow(windowScene: scene)
            window.frame = scene.coordinateSpace.bounds
            window.rootViewController = UIHostingController(rootView: VStack {
                EditorShell(model: model)
                SceneCommandProbe(capture: capture)
            })
            models.append(model); viewers.append(viewer); captures.append(capture); windows.append(window)
            window.makeKeyAndVisible()
            try await waitUntil { capture.context?.model === model && capture.context?.closeWindow != nil }
            try #require(capture.context?.model === model && capture.context?.closeWindow != nil)
        }
        let context = try #require(captures[1].context)
        let closeWindow = try #require(EditorCommand.all.first { $0.id == "closeWindow" })
        try await waitUntil { foreground(first) && foreground(second) }
        try #require(foreground(first) && foreground(second), "Both shells must be in foreground scenes")
        closeWindow.run(context)
        try await waitUntil { models[1].closePrompt != nil }
        #expect(models[0].closePrompt == nil && app.connectedScenes.contains(first) && app.connectedScenes.contains(second))
        closeWindow.run(context)
        #expect(await models[1].closeAll() == false)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!models[1].acceptsDocumentActions && models[1].preparingClose)
        models[1].closePrompt?.finish(.save); models[1].closePrompt = nil
        try await waitUntil { !app.connectedScenes.contains(second) }
        #expect(app.connectedScenes.contains(first) && !app.connectedScenes.contains(second))
        #expect(models[1].tabs.isEmpty && models[0].tabs.count == 1 && viewers[0].editState?.dirty == true)
        #expect(try Data(contentsOf: folder.appending(path: "Scene0.PcbLib")) == original)
        #expect(try Data(contentsOf: folder.appending(path: "Scene1.PcbLib")) != original)
        await viewers[0].undo()
        #expect(await models[0].closeAll())
    } catch {
        try await restoreScene()
        throw error
    }
    try await restoreScene()
}
#endif

@MainActor @Test func pcbViewerToolbarOmitsGridAndSnapAndLibraryOpensIt() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let board = folder.appending(path: "Board.PcbDoc"), library = folder.appending(path: "Footprint.PcbLib")
    try Data("|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n".utf8).write(to: board)
    try LibraryFixture.pcb().write(to: library)
    let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
    await model.openFile(board)
    #expect(model.selectedTab.flatMap { model.pcbViewers[$0] } != nil)
    #expect(EditorShell(model: model).gridCommand == nil)
    await model.openFile(library)
    let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
    await viewer.waitUntilLoaded()
    let grid = try #require(EditorShell(model: model).gridCommand)
    grid.run(CommandContext(model: model))
    #expect(viewer.editingGrid)
    #expect(await model.closeAll())
}

@MainActor @Test func gridStepReadsRoundedAndUneditedApplyKeepsTheExactGrid() {
    let noisy = 2.54 * LengthUnit.mm.ticks
    #expect(GridSettings.stepText(noisy, .mm) == "2.54" && GridSettings.stepText(100_000, .mil) == "10" && GridSettings.stepText(25_400, .mil) == "2.54")
    var grid = noisy
    let dialog = GridSettings(unit: .constant(.mm), grid: Binding(get: { grid }, set: { grid = $0 }), snap: .constant(true), showGrid: .constant(true), schematic: true, store: TestSettings().defaults)
    #expect(dialog.setStep("2.54") && grid == noisy)
}
