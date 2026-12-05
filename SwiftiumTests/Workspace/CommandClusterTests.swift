import AltiumFormats
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorLibrary
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
import SwiftiumEditor
import SwiftiumEditorSchematic
@testable import SwiftiumApp
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Q13: the selection bar's bottom-right cluster per view and selection, the capsule's remaining commands, the canvas status pill
/// and the toolbar's Units.
@MainActor @Suite(.serialized) struct CommandClusterTests {
    private func until(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done(), sourceLocation: sourceLocation)
    }
    private func ids(_ context: CommandContext) -> [String] { EditorCommand.cluster(context).map(\.id) }
    private func command(_ id: String, _ context: CommandContext) throws -> EditorCommand { try #require(EditorCommand.cluster(context).first { $0.id == id }) }

    /// A project sheet with a one-pin part and a wire, in a project with two variants.
    private func partProject() async throws -> (model: BoardViewModel, viewer: SheetViewer, folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=RES|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=100|LOCATION.Y=100",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1|LOCATION.X=100|LOCATION.Y=210", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k|LOCATION.X=100|LOCATION.Y=90",
            "|RECORD=14|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200",
            "|RECORD=2|OWNERINDEX=1|LOCATION.X=200|LOCATION.Y=150|PINLENGTH=30|NAME=A|DESIGNATOR=1|ELECTRICAL=4",
            "|RECORD=27|LOCATIONCOUNT=2|X1=230|Y1=150|X2=400|Y2=150"]).write(to: folder.appending(path: "S.SchDoc"))
        let file = folder.appending(path: "P.PrjPcb")
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Low-cost").creatingVariant("Full").originalData.write(to: file)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(file)
        let tab = try #require(model.sheetTab(named: "S.SchDoc", in: file)); model.open(tab)
        let viewer = try #require(model.viewers[tab])
        try await until { viewer.schematic != nil && viewer.scene != nil && viewer.canEdit && model.projects.first?.variantMatrix != nil }
        return (model, viewer, folder)
    }

    private func libraries() async throws -> (model: BoardViewModel, folder: URL, pcb: LibraryViewer, sch: LibraryViewer, schTab: DocumentTab) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pcbURL = folder.appending(path: "Generated.PcbLib"), schURL = folder.appending(path: "Generated.SchLib")
        try LibraryFixture.pcb(stackPads: true).write(to: pcbURL); try LibraryFixture.schematic().write(to: schURL)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openFile(pcbURL)
        let pcb = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
        await model.openFile(schURL)
        let schTab = try #require(model.selectedTab), sch = try #require(model.libraryViewers[schTab])
        for viewer in [pcb, sch] { await viewer.waitUntilLoaded() }
        try await until { pcb.scene != nil && sch.scene != nil && !pcb.isSceneLoading && !sch.isSceneLoading }
        return (model, folder, pcb, sch, schTab)
    }

    /// The status bar's text: grid step, cursor and zoom.
    @Test(.isolatedSettings) func statusPillShowsGridCursorAndZoom() async throws {
        let (model, folder, pcb, _, _) = try await libraries(); defer { try? FileManager.default.removeItem(at: folder) }
        pcb.grid = 100_000; pcb.controls.cursor = ScenePoint(x: 123_456, y: -40_000)
        #expect(CursorText.cursor(pcb) == "X 10 mil   Y 0 mil")
        pcb.controls.cursor = nil
        #expect(CursorText.cursor(pcb) == "X —   Y —")
        #expect(await model.closeAll())
    }

    /// Screenshots (SWIFTIUM_SHOTS=1) of the shell with a selection per view: sheet part, SchLib pin, PcbLib pad, PCB component.
    /// On the Mac the window's toolbar has Units and the bar the cluster.
    @Test(.isolatedSettings, .hostedWindow) func shellShowsTheClusterPerView() async throws {
        let (model, viewer, folder) = try await partProject(); defer { try? FileManager.default.removeItem(at: folder) }
        viewer.select(try #require(SchematicObjects(try #require(viewer.schematic)).components.first?.id))
        try await until { model.partVariants() != nil }
        try await shell(model, name: "sheet", expect: ["cluster-info", "cluster-partVariants", "canvas-status", "units"])
        #if os(macOS)
        try await shell(model, name: "sheet-1200", width: 1200, expect: ["cluster-info", "canvas-status"])
        #else
        try await shell(model, name: "sheet-landscape", landscape: true, expect: ["cluster-info"])
        #endif
        #expect(await model.closeAll())

        let (libraries, libraryFolder, pcb, sch, schTab) = try await libraries(); defer { try? FileManager.default.removeItem(at: libraryFolder) }
        let symbol = try #require(sch.item?.schematic)
        sch.select(.node(try #require(symbol.nodes.ids.first { symbol.nodes[$0]?.record == .pin })))
        try await shell(libraries, name: "schlib", expect: ["cluster-choice.Electrical type", "cluster-place.Pin", "display-mode"])
        libraries.selectedTab = pcb.tab
        pcb.select(.pad(try #require(pcb.item?.board?.pads.ids.first(where: { _ in true }))))
        try await shell(libraries, name: "pcblib", expect: ["cluster-choice.Shape", "canvas-status"])
        _ = schTab
        #expect(await libraries.closeAll())

        let boardFolder = try writeCrossSelectProject(); defer { try? FileManager.default.removeItem(at: boardFolder) }
        let board = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: boardFolder.appending(path: "libraries.json")), store: DocumentStore())
        await board.openProject(boardFolder.appending(path: "P.PrjPcb"))
        let pcbTab = try #require(board.projects.first?.references.compactMap { DocumentTab(project: boardFolder.appending(path: "P.PrjPcb"), reference: $0) }.first { $0.kind == .pcb })
        board.open(pcbTab)
        let viewerPCB = try #require(board.pcbViewers[pcbTab])
        try await until { viewerPCB.model != nil && board.projects[0].compiled != nil }
        viewerPCB.mirror((uniqueID: "PCBU1", designator: "U1"))
        try await until { CommandContext(model: board).pcbComponent != nil }
        try await shell(board, name: "pcb", expect: ["cluster-properties", "cluster-showInSchematic"])
        #expect(await board.closeAll())
    }

    /// QF: the project summary (no tab open) shows the bar with its cluster (Project Properties, Variant Manager, exports); a
    /// part on a read-only (ASCII) sheet keeps Variants, which opens the Variant Manager on that part. Screenshots QF-summary and
    /// QF-ascii (SWIFTIUM_SHOTS=1).
    @Test(.isolatedSettings, .hostedWindow) func summaryAndReadOnlySheetKeepTheirClusters() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let records = ["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=RES|LOCATION.X=100|LOCATION.Y=100",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1|LOCATION.X=100|LOCATION.Y=210", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k|LOCATION.X=100|LOCATION.Y=90",
            "|RECORD=14|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200"]
        let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count - 1)\n" + records.joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: folder.appending(path: "S.SchDoc"))
        let file = folder.appending(path: "P.PrjPcb")
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Low-cost").creatingVariant("Full").originalData.write(to: file)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(file)
        let context = CommandContext(model: model)
        let summary = ["projectProperties", "variantManager"]
        try await until { model.selectedTab == nil && model.tabs.isEmpty && ids(context) == summary }
        #expect(EditorCommand.cluster(context).map(\.label) == ["Properties", "Variants"])
        try await shell(model, name: "QF-summary", expect: Set(summary.map { "cluster-" + $0 }))
        try command("projectProperties", context).run(context)
        #expect(model.projectProperties != nil)
        model.projectProperties = nil
        // The ASCII sheet: read only, no part Properties modal; Variants opens the manager on the part.
        let tab = try #require(model.sheetTab(named: "S.SchDoc", in: file)); model.open(tab)
        let viewer = try #require(model.viewers[tab])
        try await until { viewer.document != nil && viewer.scene != nil && model.projects.first?.variantMatrix != nil }
        #expect(!viewer.isEditable && context.part == nil)
        viewer.select(try #require(SchematicObjects(try #require(viewer.schematic)).components.first?.id))
        try await until { model.partVariants() != nil && ids(context).contains("partVariants") }
        let component = try #require(model.partVariants()?.component)
        try await shell(model, name: "QF-ascii", expect: ["cluster-partVariants"])
        let variants = try command("partVariants", context)
        #expect(variants.isEnabled(context))
        variants.run(context)
        #expect(model.selectedTab == DocumentTab(variantsOf: file) && model.variantViewStates[file]?.selection == component.id)
        #expect(await model.closeAll())
    }

    /// status-1119: a board tab has the status bar; a refusal set on the board editor shows in its message slot and clears itself
    /// after the delay, while a window error stays.
    @Test(.isolatedSettings, .hostedWindow) func boardStatusBarShowsAndClearsARefusal() async throws {
        let folder = try writeCrossSelectProject(); defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(folder.appending(path: "P.PrjPcb"))
        let tab = try #require(model.projects.first?.references.compactMap { DocumentTab(project: folder.appending(path: "P.PrjPcb"), reference: $0) }.first { $0.kind == .pcb })
        model.open(tab)
        let pcb = try #require(model.pcbViewers[tab])
        try await until { pcb.model != nil }
        let previous = CanvasStatusTiming.minimum; CanvasStatusTiming.minimum = .seconds(6); defer { CanvasStatusTiming.minimum = previous }
        pcb.editor.error = "Refused for the test."
        try await shell(model, name: "board-status", expect: ["canvas-status", "editor-error"]) {
            try await self.until { model.canvasError == nil }
            model.error = "Window error."
            try await Task.sleep(for: .seconds(1))
            #expect(model.error == "Window error.")
        }
        #expect(await model.closeAll())
    }

    /// DF-1270: a refusal stays 8 s, plus 0.3 s per word over the first 10, at most 20 s.
    @Test func refusalDelayScalesWithTheWords() {
        let words = { (n: Int) in Array(repeating: "word", count: n).joined(separator: " ") }
        #expect(CanvasStatusTiming.delay(for: "Refused.") == .seconds(8))
        #expect(CanvasStatusTiming.delay(for: words(40)) == .seconds(17))
        #expect(CanvasStatusTiming.delay(for: words(200)) == .seconds(20))
    }

    #if os(macOS)
    private func shell(_ model: BoardViewModel, name: String, width: CGFloat = 1440, expect expected: Set<String>, during: (() async throws -> Void)? = nil) async throws {
        try clusterHas(model, expected)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 900), styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: EditorShell(model: model))
        window.contentView = host; window.orderFrontRegardless()
        defer { if let sheet = window.attachedSheet { window.endSheet(sheet) }; window.contentView = nil; window.close() }
        let root = try #require(host.superview)
        let deadline = ContinuousClock.now + .seconds(10)
        var found = Set<String>()
        while !expected.isSubset(of: found), ContinuousClock.now < deadline {
            found = identifiers(in: root); try await Task.sleep(for: .milliseconds(100))
        }
        #expect(expected.isSubset(of: found), "\(name): \(expected.subtracting(found))")
        try await during?()
        guard shotsEnabled else { return }
        try await Task.sleep(for: .seconds(1))
        root.layoutSubtreeIfNeeded()
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        try write(rep.representation(using: .png, properties: [:]), "Q13-ui-mac-" + name)
    }

    /// The accessibility identifiers under `root` (SwiftUI builds them only while the enhanced interface is requested).
    private func identifiers(in root: NSView) -> Set<String> {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.legacyAccessibilityValue(enhanced) ?? false
        NSApp.setLegacyAccessibilityValue(true, forAttribute: enhanced)
        defer { NSApp.setLegacyAccessibilityValue(previous, forAttribute: enhanced) }
        root.layoutSubtreeIfNeeded()
        func attribute(_ element: NSObject, _ name: String, _ legacy: NSAccessibility.Attribute) -> Any? {
            let getter = NSSelectorFromString(name)
            if element.responds(to: getter), let value = element.perform(getter)?.takeUnretainedValue() { return value }
            return element.legacyAccessibilityValue(legacy)
        }
        var visited = Set<ObjectIdentifier>(), ids = Set<String>()
        func visit(_ element: NSObject) {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return }
            if let id = attribute(element, "accessibilityIdentifier", .identifier) as? String, !id.isEmpty { ids.insert(id) }
            (attribute(element, "accessibilityChildren", .children) as? [NSObject] ?? []).forEach(visit)
        }
        visit(root)
        return ids
    }
    #else
    /// iPad: hosted SwiftUI accessibility is unavailable (iOS 27), so the shot is the check.
    /// `landscape`: the window takes the screen's landscape size, as a rotation does (portrait is the simulator's own).
    private func shell(_ model: BoardViewModel, name: String, landscape: Bool = false, expect expected: Set<String>, during: (() async throws -> Void)? = nil) async throws {
        try clusterHas(model, expected)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        let screen = scene.coordinateSpace.bounds.size
        window.frame = landscape ? CGRect(x: 0, y: 0, width: max(screen.width, screen.height), height: min(screen.width, screen.height)) : scene.coordinateSpace.bounds
        window.rootViewController = UIHostingController(rootView: EditorShell(model: model))
        window.makeKeyAndVisible()
        defer { window.rootViewController?.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await Task.sleep(for: .seconds(2))
        try await during?()
        guard shotsEnabled else { return }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        try write(image.pngData(), "Q13-ui-ipad-" + name)
    }
    #endif

    /// The registry gives the cluster the expected entries (the Mac also finds them rendered).
    private func clusterHas(_ model: BoardViewModel, _ expected: Set<String>) throws {
        let shown = Set(EditorCommand.cluster(CommandContext(model: model)).map { "cluster-" + $0.id })
        let wanted = expected.filter { $0.hasPrefix("cluster-") }
        #expect(wanted.isSubset(of: shown), "\(wanted.subtracting(shown))")
    }

    private func write(_ png: Data?, _ name: String) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Q13-ui-shots", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #require(png).write(to: folder.appending(path: name + ".png"))
    }
}
