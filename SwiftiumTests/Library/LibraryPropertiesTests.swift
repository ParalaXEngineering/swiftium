import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif
import ParalaXSwiftUI
import SwiftUI
import AltiumContainer
@testable import AltiumFormats
import SwiftiumDerived
import Testing
import SwiftiumModel
import SwiftiumRender
@testable import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace
@testable import SwiftiumApp

@MainActor private func propertiesEditor(_ bytes: Data = LibraryFixture.pcb(stackPads: true), defaults: UserDefaults = EditorSettings.store, schematic: Bool = false) async throws -> (LibraryViewer, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(schematic ? "Generated.SchLib" : "Generated.PcbLib"); try bytes.write(to: url)
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let editor = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes(), defaults: defaults)
    await editor.waitUntilLoaded()
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.scene == nil, editor.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(editor.error == nil && editor.scene != nil)
    await project.close()
    return (editor, url)
}

@MainActor @Test func aNewTabStartsFromTheEditorSettingsWithValidLayersAndRuleExpansions() async throws {
    let settings = TestSettings(), defaults = settings.defaults
    defer { withExtendedLifetime(settings) {} }
    defaults.set("mm", forKey: EditorSettings.unitKey); defaults.set(0.5, forKey: EditorSettings.gridKey(.mm)); defaults.set(40_000, forKey: EditorSettings.solderKey)
    let (editor, url) = try await propertiesEditor(defaults: defaults); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    #expect(editor.unit == .mm && editor.grid == GridPresets.ticks(0.5, .mm) && PropertyFormat.length(measured: editor.grid, editor.unit) == "0.5 mm")
    let pad = try #require(editor.item?.board?.pads.ids.first(where: { _ in true }))
    editor.select(.pad(pad)); editor.controls.onOpen?()
    let draft = try #require(editor.draft)
    #expect(draft.properties.first { $0.key == "Layer" }?.kind == .choice(["Top Layer", "Bottom Layer", "Multi-Layer"]))
    // The fixture pad has a hole (no paste) and a manual solder mask; back to Rule it shows the default, read-only.
    #expect(draft.properties.first { $0.key == "Paste expansion" } == nil)
    draft.fields["Solder mask"] = "Rule"; draft.refresh()
    #expect(draft.properties.first { $0.key == "Solder expansion" }.map { !$0.editable && $0.value == "0.1016 mm (Default)" } == true)
    editor.cancelEditing()
    // Settings > Editor: a field left unchanged keeps the exact value (0.1 mm shows as 3.94 mil); a removed preset stays listed.
    let shown = PropertyFormat.length(39_370, .mil)
    #expect(EditorSettingsView.LengthRow.ticks(shown, shown: shown, ticks: 39_370, .mil) == 39_370)
    #expect(EditorSettingsView.LengthRow.ticks("5", shown: shown, ticks: 39_370, .mil) == 50_000 && EditorSettingsView.LengthRow.ticks("wide", shown: shown, ticks: 7, .mil) == 7)
    #expect(EditorSettingsView.gridOptions([1, 10], 10) == [1, 10] && EditorSettingsView.gridOptions([], 10) == [10])
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .cancel })
    // A grid the library stores wins over the Settings default.
    let (stored, storedURL) = try await propertiesEditor(LibraryFixture.pcb(stackPads: true, snapGrid: "9842.519685"), defaults: defaults)
    defer { try? FileManager.default.removeItem(at: storedURL.deletingLastPathComponent()) }
    #expect(stored.grid == 9842.519685 && stored.unit == .mm)
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [stored]) { _ in .cancel })
}

@MainActor @Test func theStatusAreaFollowsTheCursorUnitsAndGrid() async throws {
    let (editor, url) = try await propertiesEditor(LibraryFixture.pcb()); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    editor.grid = 100_000
    #expect(CursorText.cursor(editor) == "X —   Y —" && PropertyFormat.length(measured: editor.grid, editor.unit) == "10 mil")
    editor.controls.cursor = ScenePoint(x: 123_456, y: -40_000)
    #expect(CursorText.cursor(editor) == "X 10 mil   Y 0 mil")
    editor.snap = false
    #expect(CursorText.cursor(editor) == "X 12.35 mil   Y -4 mil")
    editor.unit = .mm; editor.grid = 500_000
    #expect(CursorText.cursor(editor) == "X 0.3136 mm   Y -0.1016 mm" && PropertyFormat.length(measured: editor.grid, editor.unit) == "1.27 mm")
    // Editor-ux F5: a metric step is fractional in 1/10000 mil; points snap to the nearest whole unit of its multiples.
    editor.snap = true; editor.grid = GridPresets.ticks(0.05, .mm)
    #expect(editor.snapped(.init(x: 1_000_000, y: -30_000)) == SchematicPoint(x: 1_003_937, y: -39_370) && PropertyFormat.length(measured: editor.grid, editor.unit) == "0.05 mm")
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .cancel })
}

/// Editor-ux F2: Tab puts the bar in edit mode for the selection and Tab again applies every edit as one transaction; Esc cancels;
/// the canvas is paused meanwhile and takes the keyboard back. While placing, Tab edits the object being placed, which resumes with
/// the edited values. Viewer tabs do not take Tab.
@MainActor @Test func tabEntersAndLeavesEditModeAndPlacingResumesWithTheTemplate() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Generated.PcbLib"); try LibraryFixture.pcb(stackPads: true).write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    await model.openFile(url)
    let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] }), context = CommandContext(model: model)
    await viewer.waitUntilLoaded()
    var deadline = ContinuousClock.now + .seconds(10)
    while viewer.scene == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(CanvasPointer.canvasKey("\t", delete: false) == "\t" && CanvasPointer.canvasKey("\t", delete: false, shift: true) == "⇧\t" && CanvasPointer.canvasKey("\u{19}", delete: false, shift: true) == "⇧\t")
    func tab() -> LetterSequence.Outcome {
        var letters = LetterSequence()
        let (outcome, command) = letters.press("\t", EditorCommand.all.filter { $0.isAvailable(context) }) { $0.isEnabled(context) }
        command?.run(context); return outcome
    }
    func applied() async throws {
        deadline = ContinuousClock.now + .seconds(10)
        while viewer.draft != nil, viewer.draft?.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(viewer.draft == nil)
    }
    // Nothing selected: Tab goes on to the key view loop.
    #expect(tab() == .ignored && viewer.draft == nil)
    let pads = try #require(viewer.item?.board?.pads.ids).map { $0 }, original = try #require(viewer.item?.board?.pads[pads[0]])
    viewer.select(.pad(pads[0]))
    #expect(tab() == .ran("properties"))
    let draft = try #require(viewer.draft)
    #expect(draft.object == .pad(pads[0]) && LibraryEditBar<LibraryViewer>.typed(draft.properties).first == "Designator")
    // The canvas is paused: a click selects nothing else.
    _ = viewer.controls.onPick?(.init(x: 1e9, y: 1e9), 1, false)
    #expect(viewer.selection == [.pad(pads[0])] && viewer.draft === draft)
    // Esc cancels the edits only; the canvas takes the keyboard again.
    draft.fields["Designator"] = "9"
    var keyboard = viewer.controls.keyboardRequest
    viewer.escape()
    #expect(viewer.draft == nil && viewer.selection == [.pad(pads[0])] && viewer.editState?.undoCount == 0 && viewer.controls.keyboardRequest == keyboard + 1)
    // Several fields, Tab again: one undoable transaction.
    #expect(tab() == .ran("properties"))
    viewer.draft?.fields["Designator"] = "9"; viewer.draft?.fields["Size X"] = "70"
    keyboard = viewer.controls.keyboardRequest
    #expect(tab() == .ran("properties"))
    try await applied()
    var pad = viewer.item?.board?.pads[pads[0]]
    #expect(pad?.designator == "9" && pad?.top.sizeX == 700_000 && viewer.editState?.undoCount == 1 && viewer.controls.keyboardRequest == keyboard + 1)
    await viewer.undo()
    pad = viewer.item?.board?.pads[pads[0]]
    #expect(pad == original && viewer.editState?.dirty == false)

    // Placing: Tab edits the floating pad; Tab again resumes placing it with the typed values, nothing is added yet.
    viewer.tool = .pad
    viewer.controls.onHover?(.init(x: 1_000_000, y: 3_000_000))
    #expect(tab() == .ran("properties"))
    let template = try #require(viewer.draft)
    #expect(template.object == nil && template.keys.contains("Designator"))
    template.fields["Designator"] = "A1"; template.fields["Size X"] = "80"
    #expect(tab() == .ran("properties"))
    try await applied()
    #expect(viewer.tool == .pad && viewer.editState?.undoCount == 0 && !viewer.controls.editOverlay.isEmpty)
    viewer.click(.init(x: 1_000_000, y: 3_000_000)); viewer.click(.init(x: 2_000_000, y: 3_000_000)); await viewer.editsApplied()
    let board = try #require(viewer.item?.board)
    let placed = board.pads.ids.compactMap { board.pads[$0] }.filter { $0.y == 3_000_000 }.sorted { $0.x < $1.x }
    #expect(placed.map(\.designator) == ["A1", "A2"] && placed.allSatisfy { $0.top.sizeX == 800_000 })
    await viewer.undo(); await viewer.undo()
    #expect(viewer.editState?.dirty == false)
    #expect(await model.closeAll())
}

#if os(iOS)
/// The first tap selects at once and the second opens: the double tap is not failed by the single tap's recognition.
@MainActor @Test func theCanvasSingleAndDoubleTapRecognizeTogether() {
    let canvas = BoardCanvasView(scene: PCBScene(objects: [], layers: [], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: DocumentID()), controls: CanvasControls())
    defer { canvas.stop() }
    let taps = (canvas.gestureRecognizers ?? []).compactMap { $0 as? UITapGestureRecognizer }
    let single = taps.first { $0.numberOfTapsRequired == 1 }, double = taps.first { $0.numberOfTapsRequired == 2 }
    #expect(single?.delegate === canvas && double?.delegate === canvas)
    if let single, let double {
        #expect(canvas.gestureRecognizer(single, shouldRecognizeSimultaneouslyWith: double) && canvas.gestureRecognizer(double, shouldRecognizeSimultaneouslyWith: single))
    }
}
#endif

#if os(macOS)
/// Q13: the canvas status bar shows the grid step and the cursor (no snap toggles); with nothing selected the bar's cluster
/// opens the component or footprint properties.
@MainActor @Test(arguments:[false,true]) func statusPillShowsTheCursorAndTheClusterOpensLibraryProperties(schematic: Bool) async throws {
    let (_, url) = try await propertiesEditor(schematic ? LibraryFixture.schematic(unknown:false) : LibraryFixture.pcb(stackPads:true),schematic:schematic)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: url.deletingLastPathComponent().appending(path: "libraries.json")), store: DocumentStore())
    await model.openFile(url)
    let editor = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
    await editor.waitUntilLoaded()
    let loaded = ContinuousClock.now + .seconds(10)
    while editor.scene == nil || editor.isSceneLoading, ContinuousClock.now < loaded { try await Task.sleep(for: .milliseconds(10)) }
    editor.controls.cursor = .init(x: 100_000, y: 200_000)
    let context = CommandContext(model: model)
    #expect(EditorCommand.cluster(context).map(\.id) == [schematic ? "componentProperties" : "footprintProperties"])
    let host = NSHostingView(rootView: VStack {
        LibraryView(viewer: editor).frame(height: 1)
        CanvasStatusBar(viewer: editor, model: model)
        CommandCluster(commands: EditorCommand.cluster(context), context: context)
    }.frame(width: 360, height: 160))
    host.frame = .init(x: 0, y: 0, width: 360, height: 160)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    window.orderFrontRegardless()
    defer {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        editor.componentDraft = nil; editor.footprintDraft = nil
        window.contentView = nil; window.close()
    }
    // SwiftUI builds its accessibility nodes only while an assistive client requests the enhanced interface.
    let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    let previous = NSApp.legacyAccessibilityValue(enhanced) ?? false
    NSApp.setLegacyAccessibilityValue(true, forAttribute: enhanced)
    defer { NSApp.setLegacyAccessibilityValue(previous, forAttribute: enhanced) }
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(50))
    func attribute(_ element: NSObject, _ name: String, _ legacy: NSAccessibility.Attribute) -> Any? {
        // SwiftUI's nodes implement these public getters without declaring NSAccessibilityProtocol conformance.
        let getter = NSSelectorFromString(name)
        if element.responds(to: getter), let value = element.perform(getter)?.takeUnretainedValue() { return value }
        return element.legacyAccessibilityValue(legacy)
    }
    func elements(_ root: NSObject) -> [NSObject] {
        var visited = Set<ObjectIdentifier>()
        func visit(_ element: NSObject) -> [NSObject] {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return [] }
            let children = attribute(element, "accessibilityChildren", .children) as? [NSObject] ?? []
            return [element] + children.flatMap(visit)
        }
        return visit(root)
    }
    func cursor() -> NSObject? {
        elements(host).first { attribute($0, "accessibilityIdentifier", .identifier) as? String == "canvas-status" }
    }
    let deadline = ContinuousClock.now + .seconds(5)
    while cursor() == nil, ContinuousClock.now < deadline {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
    }
    let baseline = try #require(cursor())
    func text(_ element: NSObject) -> [String] {
        [("accessibilityTitle", NSAccessibility.Attribute.title), ("accessibilityValue", .value), ("accessibilityLabel", .description)].compactMap { attribute(element, $0.0, $0.1) as? String }
    }
    let pill = elements(baseline).flatMap(text).joined(separator: " ")
    #expect(pill.contains("X ") && pill.contains("Grid "))
    let texts = elements(host).flatMap(text)
    #expect(!texts.contains { $0 == "Snap to Grid" || $0 == "Show Grid" })
    do {
        let button = try #require(elements(host).first { attribute($0,"accessibilityIdentifier",.identifier) as? String == (schematic ? "cluster-componentProperties" : "cluster-footprintProperties") })
        let press = NSSelectorFromString("accessibilityPerformPress")
        try #require(button.responds(to: press))
        _ = button.perform(press)
        let presented = ContinuousClock.now + .seconds(5)
        while window.attachedSheet?.contentView.map({ elements($0).contains { attribute($0,"accessibilityIdentifier",.identifier) as? String == (schematic ? "component-properties-fields" : "footprint-properties-fields") } }) != true,
              ContinuousClock.now < presented { try await Task.sleep(for: .milliseconds(20)) }
        let sheet = try #require(window.attachedSheet)
        let content = try #require(sheet.contentView)
        #expect(elements(content).contains { attribute($0,"accessibilityIdentifier",.identifier) as? String == (schematic ? "component-properties-fields" : "footprint-properties-fields") })
        #expect(schematic ? editor.componentDraft != nil : editor.footprintDraft != nil)
        window.endSheet(sheet)
        editor.componentDraft = nil; editor.footprintDraft = nil
    }
    #expect(await model.closeAll())
}
#endif

/// The preview well renders the objects the canvas draws at the well's size, fitted with a margin, never beyond 4x real size;
/// nothing drawn, no preview.
@MainActor @Test func propertyPreviewRendersTheDrawnObjects() throws {
    #expect(PropertyScenePreview.bounds([]) == nil)
    let shape = PadShape(shape: 2, sizeX: 600_000, sizeY: 1_100_000)
    let pad = Pad(header: PrimitiveHeader(layer: PcbLayer(0x0100_0001)), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 300_000, rotation: 0, plated: true, stackMode: 0)
    let objects = try LibraryScene.preview(.pad(pad), kind: .pcb).objects
    let image = try #require(PropertyScenePreview.image(objects, paper: nil, opacity: 0.75, width: 912, height: 440, scale: 2))
    #expect(image.width == 912 && image.height == 440)
    #expect(PropertyScenePreview.style(paper: nil, opacity: 0.75).background == PCBRenderStyle(palette: DisplaySettings.palette).background)
    let paper = SchematicTheme.altium.paper
    #expect(PropertyScenePreview.style(paper: paper, opacity: 0.75).background == paper.rgba)
    let symbol = try LibraryScene.preview(.node(.altiumDefault(.rectangle)), kind: .schematic).objects
    #expect(PropertyScenePreview.image(symbol, paper: paper, opacity: 0.75, width: 912, height: 440, scale: 2) != nil)
}

@MainActor @Test func propertyModalDimensionGuidesUseActualShapesAnglesAndAnchors() throws {
    let context = LibraryPrimitiveDraft.context(.mil)
    let header = PrimitiveHeader(layer: PcbLayer(0x0100_0001))
    let shape = PadShape(shape: 2, sizeX: 600_000, sizeY: 1_100_000)
    let padValue = Pad(header: header, designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0)
    let cases: [LibraryPrimitive] = [
        .track(.init(header: header, startX: 0, startY: 0, endX: 100_000, endY: 0, width: 60_000)),
        .arc(.init(header: header, centerX: 0, centerY: 0, radius: 100_000, startAngle: 30, endAngle: 120, width: 60_000)),
        .pad(padValue), .via(.altiumDefault()),
        .text(.init(header: header, x: 0, y: 0, height: 500_000, strokeWidth: 60_000, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "Text")),
        .node(.altiumDefault(.line)), .node(.altiumDefault(.arc)), .node(.altiumDefault(.rectangle)), .node(.altiumDefault(.roundRectangle)), .node(.altiumDefault(.label))
    ]
    for primitive in cases {
        let object = LibraryObject(primitive), guide = PropertyDimensionGuide(object, context)
        #expect(!LibraryProperties.dimensionGuide(object).isEmpty && !guide.values.isEmpty)
        let renderer = ImageRenderer(content: PropertyDimensionDiagram(object: object, context: context).frame(width: 620, height: 205))
        #expect(renderer.cgImage != nil, "\(guide.kind) guide renders")
    }
    for mode: UInt8 in [0, 1, 2] {
        var pad = padValue; pad.stackMode = mode
        let guide = PropertyDimensionGuide(.init(.pad(pad)), context)
        #expect(guide.values["Size X"] == "60 mil" && guide.values["Size Y"] == "110 mil")
        let renderer = ImageRenderer(content: PropertyDimensionDiagram(object: .init(.pad(pad)), context: context).frame(width: 620, height: 205))
        #expect(renderer.cgImage != nil)
    }
    var node = SchematicNode.altiumDefault(.label); node.orientation = 1; node.justification = 8
    let text = PropertyDimensionGuide(.init(.node(node)), context)
    #expect(text.angle == 90 && text.justification == 8)
    var pad = padValue; pad.top.shape = 9; pad.holeSize = 0
    let rounded = PropertyDimensionGuide(.init(.pad(pad)), context)
    #expect(rounded.rounded && !rounded.hole && rounded.shape == 9)
    // Screenshots: a rectangle's guide in a note-sized well (11 pt labels clear of the guide lines).
    if shotsEnabled {
        let renderer = ImageRenderer(content: PropertyDimensionDiagram(object: .init(.node(.altiumDefault(.rectangle))), context: context)
            .frame(width: 460, height: 150).background(Color.white))
        renderer.scale = 2
        let folder = FileManager.default.temporaryDirectory.appending(path: "QV-C-shots", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(macOS)
        let png = renderer.nsImage?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
        #else
        let png = renderer.uiImage?.pngData()
        #endif
        try #require(png).write(to: folder.appending(path: "QV-C-\(shotPlatform)-dimension-diagram-after.png"))
    }
}

#if os(iOS)
@MainActor @Test func propertyModalPresentsOverCanvasAndDismissesOnCancelAndConfirm() async throws {
    let (editor, url) = try await propertiesEditor()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let id = try #require(editor.item?.board?.pads.ids.first(where: { _ in true }))
    let host = UIHostingController(rootView: Color.clear.modifier(EditorCanvasShell(viewer: editor)))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 900, height: 700))
    window.rootViewController = host; window.isHidden = false
    defer { host.dismiss(animated: false); window.isHidden = true }
    func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(condition())
    }
    editor.select(.pad(id)); editor.beginProperties()
    try await wait { host.presentedViewController != nil }
    editor.draft?.fields["Designator"] = "Cancelled"
    editor.cancelEditing()
    try await wait { host.presentedViewController == nil }
    #expect(editor.editState?.undoCount == 0 && editor.item?.board?.pads[id]?.designator != "Cancelled")
    editor.beginProperties()
    try await wait { host.presentedViewController != nil }
    editor.draft?.fields["Designator"] = "9"
    await editor.applyDraft()
    try await wait { host.presentedViewController == nil }
    #expect(editor.editState?.undoCount == 1 && editor.item?.board?.pads[id]?.designator == "9")
    await editor.undo()
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .cancel })
}
#endif

@MainActor @Test func inspectorGroupsWireTextFramePadAndPartWithoutLosingFields() async throws {
    let (editor, url) = try await propertiesEditor()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let padID = try #require(editor.item?.board?.pads.ids.first(where: { _ in true }))
    let pad = try #require(editor.item?.board?.pads[padID])
    var context = LibraryPrimitiveDraft.context(.mil); context.editingComponent = true
    var wire = SchematicNode.altiumDefault(.wire)
    wire.content = .path([.init(x: 0, y: 0), .init(x: 1_000_000, y: 0)], closed: false)
    let part = SchematicNode(recordKind: SchematicRecord.component.rawValue, content: .component(currentPart: 1, displayMode: 0, reference: "R"))
    let cases: [(LibraryPrimitive, [[String]], Bool)] = [
        (.node(wire), [["library-point-Vertices-0-0-X", "library-point-Vertices-0-0-Y"], ["library-point-Vertices-0-1-X", "library-point-Vertices-0-1-Y"]], true),
        // Editor-ux J5: the Text Frame board places Position (X1, Y1), Size (W, H) and Corner 2 (QM a5: no editable key in More).
        (.node(.altiumDefault(.textFrame)), [["library-field-X1", "library-field-Y1"], ["library-field-Width", "library-field-Height"]], true),
        (.pad(pad), [["library-field-X", "library-field-Y"], ["library-field-Size X", "library-field-Size Y"]], false),
        (.node(part), [["library-field-X", "library-field-Y"]], false)
    ]
    for (value, pairs, hasWidth) in cases {
        let draft = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: value, unit: .mil, context: context)
        // The board's rows (More starts collapsed on a designed board) and nothing lost (`inspectorLayoutPlacesEveryKeyOnce`).
        let blocks = InspectorLayout.resolve(InspectorLayout.board(draft.original), draft.properties)
        let rows = blocks.filter { $0.title != "More" }.flatMap(\.rows)
        #if os(macOS)
        let view = Color.clear.modifier(EditorCanvasShell(viewer: editor))
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 440, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.legacyAccessibilityValue(enhanced) ?? false
        NSApp.setLegacyAccessibilityValue(true, forAttribute: enhanced)
        defer {
            editor.cancelEditing()
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.contentView = nil; window.close()
            NSApp.setLegacyAccessibilityValue(previous, forAttribute: enhanced)
        }
        func attribute(_ element: NSObject, _ name: String, _ legacy: NSAccessibility.Attribute) -> Any? {
            let getter = NSSelectorFromString(name)
            if element.responds(to: getter), let result = element.perform(getter)?.takeUnretainedValue() { return result }
            return element.legacyAccessibilityValue(legacy)
        }
        func elements(_ root: NSObject) -> [NSObject] {
            var visited = Set<ObjectIdentifier>()
            func visit(_ element: NSObject) -> [NSObject] {
                guard visited.insert(ObjectIdentifier(element)).inserted else { return [] }
                let children = (attribute(element, "accessibilityChildren", .children) as? [NSObject] ?? [])
                    + ((element as? NSView)?.subviews.map { $0 as NSObject } ?? [])
                return [element] + children.flatMap(visit)
            }
            return visit(root)
        }
        func identifier(_ element: NSObject) -> String? { attribute(element, "accessibilityIdentifier", .identifier) as? String }
        func isSegment(_ element: NSObject, _ option: String) -> Bool {
            let role = attribute(element, "accessibilityRole", .role) as? String
            let labels = [("accessibilityLabel", NSAccessibility.Attribute.description), ("accessibilityTitle", .title)]
                .compactMap { attribute(element, $0.0, $0.1) as? String }
            return role == NSAccessibility.Role.radioButton.rawValue && labels.contains(option)
        }
        editor.draft = draft
        let deadline = ContinuousClock.now + .seconds(5)
        while window.attachedSheet == nil, ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20))
        }
        let sheet = try #require(window.attachedSheet)
        let content = try #require(sheet.contentView)
        // Wait for the sheet controls, then check their rendered grouping on Mac.
        let controlsReady = ContinuousClock.now + .seconds(15)
        let pointModeIDs = pairs.contains { $0.contains { $0.hasPrefix("library-point-") } } ? ["library-point-text-mode-Vertices"] : []
        let required = Set(pairs.flatMap { $0 } + pointModeIDs + ["library-apply", "library-properties-fields", "property-dimension-guide"])
        let widthOptions = ["Smallest", "Small", "Medium", "Large"]
        func ready() -> Bool {
            let controls = elements(content)
            guard required.isSubset(of: Set(controls.compactMap(identifier))) else { return false }
            guard hasWidth else { return true }
            guard let width = controls.first(where: { identifier($0) == "library-field-Line width" }) else { return false }
            let segments = elements(width)
            return widthOptions.allSatisfy { option in segments.contains { isSegment($0, option) } }
        }
        while !ready(), ContinuousClock.now < controlsReady {
            try await Task.sleep(for: .milliseconds(20))
        }
        let controls = elements(content)
        let ids = Set(controls.compactMap(identifier))
        #expect(!ids.contains("library-lock"))
        #expect(required.isSubset(of: ids), "Missing IDs: \(required.subtracting(ids).sorted()); rendered IDs: \(ids.sorted())")
        for row in rows where row.keys.count == 2 { #expect(ids.contains("library-row-" + row.keys[0])) }
        for pair in pairs {
            // Both controls must belong to one rendered row, not merely exist somewhere in the inspector.
            let rowID = pair[0].contains("library-point-") ? "library-row-Vertices" : pair[0].replacingOccurrences(of: "library-field-", with: "library-row-")
            let row = try #require(controls.first { identifier($0) == rowID })
            let children = Set(elements(row).compactMap(identifier))
            #expect(children.contains(pair[0]) && children.contains(pair[1]))
        }
        if hasWidth {
            let width = try #require(controls.first { identifier($0) == "library-field-Line width" })
            let segments = elements(width)
            for option in widthOptions {
                #expect(segments.contains { isSegment($0, option) }, "Rendered width segment: \(option)")
            }
        }
        if !pointModeIDs.isEmpty {
            let toggle = try #require(controls.first { identifier($0) == "library-point-text-mode-Vertices" })
            let press = NSSelectorFromString("accessibilityPerformPress")
            try #require(toggle.responds(to: press))
            _ = toggle.perform(press)
            let textReady = ContinuousClock.now + .seconds(5)
            while !elements(content).contains(where: { identifier($0) == "library-point-text-Vertices" }), ContinuousClock.now < textReady {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(elements(content).contains { identifier($0) == "library-point-text-Vertices" })
        }
        #else
        // UIKit focus/selection overlays share process-wide accessibility state with other UI tests.
        // Check the exact models these rows render; the Mac branch retains the rendered-control assertions.
        for pair in pairs {
            if pair[0].hasPrefix("library-point-") {
                let property = try #require(draft.properties.first { $0.key == "Vertices" })
                #expect(property.kind == .points)
                let points = try #require(InspectorPointText(property.value))
                #expect(points.contours.count == 1 && points.contours[0].count == pairs.count)
                for row in points.contours[0].indices {
                    #expect(!points.coordinate(0, row, 0).isEmpty && !points.coordinate(0, row, 1).isEmpty)
                }
            } else {
                let keys = pair.map { $0.replacingOccurrences(of: "library-field-", with: "") }
                let row = try #require(rows.first { $0.keys == keys })
                #expect(!row.label.isEmpty)
            }
        }
        if hasWidth {
            let width = try #require(draft.properties.first { $0.key == "Line width" })
            guard case let .choice(options) = width.kind else { Issue.record("Expected width choices"); return }
            #expect(options == ["Smallest", "Small", "Medium", "Large"])
            #expect(LibraryEditBar<LibraryViewer>.segmented(options))
        }
        // QM-S2: pads carry Altium's Locked flag; schematic primitives here do not.
        if case .pad = value { #expect(draft.keys.contains("Locked")) } else { #expect(!draft.keys.contains("Locked")) }
        #endif
    }
}

#if os(iOS)
/// Owner 2026-11-06: the iPad Properties modal opens without a focused field (the first focus costs the Tab about 600 ms).
@MainActor @Test func theIOSPropertiesModalDoesNotAutofocus() {
    #expect(!LibraryEditBar<LibraryViewer>.autofocuses)
}
#endif

#if DEBUG
/// B210: a TextField writes its binding back on focus (macOS autofocuses the first typed field, iOS when the user taps one); for a
/// mixed multi-selection field ("") that write-back must not mark the key, or Done sets it to "" on every selected object.
@MainActor @Test func mixedFieldFocusWriteBackLeavesValuesAlone() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "Generated.PcbLib"); try LibraryFixture.pcb(stackPads: true).write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    let host = try ShellWorkHost(model); defer { host.close() }
    await model.openFile(url)
    let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
    await viewer.waitUntilLoaded()
    #expect(try await timingWait { viewer.scene != nil && !viewer.isSceneLoading })
    let board = try #require(viewer.item?.board), ids = Array(board.pads.ids)
    #expect(ids.count >= 2)
    let before = ids.map { board.pads[$0] }
    viewer.select(.pad(ids[0])); viewer.select(.pad(ids[1]), extending: true)
    let properties = try #require(EditorCommand.all.first { $0.id == "properties" })
    properties.run(CommandContext(model: model))
    #expect(try await timingWait { viewer.draft != nil })
    let draft = try #require(viewer.draft)
    let first = try #require(LibraryPrimitiveDraft.typed(draft.properties).first)
    #expect(draft.properties.first { $0.key == first }?.mixed == true, "first typed field \(first) must be mixed")
    try await host.settle()
    await viewer.applyDraft()
    try await host.settle()
    #expect(viewer.draft == nil, "apply refused: \(viewer.draft?.error ?? "")")
    let after = ids.compactMap { viewer.item?.board?.pads[$0] }
    #expect(after == before.compactMap { $0 }, "mixed field \(first) changed by the focus write-back")
    #expect(await model.closeAll())
}
#endif

