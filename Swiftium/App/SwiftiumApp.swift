import Foundation
import os
import SwiftiumEditorLibrary
import SwiftUI
import SwiftiumModel
import SwiftiumSession
import SwiftiumDerived
import SwiftiumRender
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic

@main
struct SwiftiumApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(CatalogApplicationDelegate.self) private var applicationDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    init() {
        for name in OldCatalogSnapshots.removeOnce() {
            Logger(subsystem: "engineering.paralax.Swiftium", category: "Catalog").info("Removed old catalog snapshot \(name, privacy: .public)")
        }
        MemoryPressureSource.start(); DisplaySettings.installAccent(); EditorSettings.applyGpuFeatures(); Board3DBuild.installLoader(); PcbViewer.installThumbnails(); PcbViewer.installCopyText()
        BoardViewModel.installProbeTiles(); OutputsModel.installRenderers(); EditorCommand.installPlatform(); SupplierModelSuggestions.install()
        SheetViewer.installPasteboard()
        #if os(macOS)
        CatalogWindows.install()
        #endif
    }

    var body: some Scene {
        WindowGroup(id: "editor") {
            EditorShell()
        }
        // Back in the app: open catalogs probe for another writer's change (the SQL catalog cache).
        .onChange(of: scenePhase) { _, phase in if phase == .active { RecentDocuments.refresh(); Task { await DocumentStore.shared.probeCatalogChanges() } } }
        .defaultSize(width: 1280, height: 800)
        .commands { EditorCommands() }
        #if os(macOS)
        Settings {
            MacSettings()
        }
        #endif
    }
}

#if os(macOS)
/// The Settings window: one icon tab per page (native toolbar style); the shown tab is remembered.
private struct MacSettings: View {
    @AppStorage(SettingsPage.key, store: EditorSettings.store) private var page = SettingsPage.libraries
    var body: some View {
        TabView(selection: $page) {
            Tab(SettingsPage.libraries.title, systemImage: SettingsPage.libraries.icon, value: .libraries) { MacLibrarySettings().frame(width: 720, height: 650) }
            Tab(SettingsPage.display.title, systemImage: SettingsPage.display.icon, value: .display) { DisplaySettingsView().frame(width: 520) }
            Tab(SettingsPage.projects.title, systemImage: SettingsPage.projects.icon, value: .projects) { ProjectSettingsView().frame(width: 580) }
            Tab(SettingsPage.editor.title, systemImage: SettingsPage.editor.icon, value: .editor) { EditorSettingsView().frame(width: 520) }
            Tab(SettingsPage.suppliers.title, systemImage: SettingsPage.suppliers.icon, value: .suppliers) { SupplierSettingsView().frame(width: 520) }
        }
    }
}

private struct MacLibrarySettings: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        LibrarySettingsView(model: .shared) { id in
            let entries = CatalogWindows.entries.filter { $0.window != nil && $0.model != nil }
            if let entry = entries.first(where: { $0.window?.isMainWindow == true }) ?? entries.last, let editor = entry.model {
                entry.window?.makeKeyAndOrderFront(nil)
                Task { await LibrarySettingsModel.shared.open(id, in: editor) }
            } else {
                LibrarySettingsModel.shared.pendingOpen = id
                openWindow(id: "editor")
            }
        }
    }
}
#endif

/// The menu bar from `EditorCommand.all`, routed to the focused window's active tab; the same commands serve the iPadOS
/// menu bar. A command the tab lacks is hidden, one that cannot run now is disabled.
struct EditorCommands: Commands {
    @FocusedValue(\.commandContext) private var context
    @AppStorage("showFrameRate", store: EditorSettings.store) private var showFrameRate = false
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            #if os(macOS)
            Button("About Swiftium") {
                // "Version 0.1.0 (<git hash>)": the bundle's version, and the hash stamped into Info.plist by the build.
                NSApp.orderFrontStandardAboutPanel(options: [.version: Bundle.main.object(forInfoDictionaryKey: "SwiftiumGitHash") as? String ?? "",
                    .credits: NSAttributedString(string: EditorCommand.licenceText,
                    attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor])])
            }
            #else
            Button("About Swiftium") { context?.about() }.disabled(context == nil)
            #endif
        }
        #if os(iOS)
        CommandGroup(replacing: .appSettings) { Button("Settings…") { context?.settings() }.keyboardShortcut(",").disabled(context == nil) }
        #endif
        CommandGroup(after: .newItem) {
            CommandItems(context: context, section: .open) { EditorCommand.pendingLaunch = .open; openWindow(id: "editor") }
        }
        CommandGroup(replacing: .saveItem) { CommandItems(context: context, section: .file) }
        CommandGroup(replacing: .undoRedo) { CommandItems(context: context, section: .history) }
        CommandGroup(after: .pasteboard) {
            CommandItems(context: context, section: .edit)
            Menu("Align") { CommandItems(context: context, section: .align) }
        }
        CommandGroup(before: .toolbar) {
            CommandItems(context: context, section: .view)
            if EditorCommand.commands(in: .grid).contains(where: { $0.isAvailable(context) }) {
                Menu(EditorCommand.Section.grid.menu) { CommandItems(context: context, section: .grid) }
            }
        }
        CommandGroup(after: .toolbar) {
            Toggle("Show Frame Rate", isOn: $showFrameRate)

        }
        CommandMenu("Place") { CommandItems(context: context, section: .place) }
        CommandMenu("Design") { CommandItems(context: context, section: .design) }
        CommandMenu("Tools") { CommandItems(context: context, section: .tools); CommandItems(context: context, section: .report) }
    }
}

/// One table section as menu items for `context`: hidden when the tab lacks them, disabled when they cannot run.
/// `noWindow` runs instead when no editor window is focused. Design is built for `context` (`EditorCommand.design`), then the table's Design commands.
struct CommandItems: View {
    let context: CommandContext?
    let section: EditorCommand.Section
    var noWindow: (@MainActor () -> Void)?
    @AppStorage(RecentDocuments.key, store: EditorSettings.store) private var recentData = Data()

    var body: some View {
        let _ = Perf.body("body.commandItems")
        let _ = recentData
        let commands = ((section == .design ? EditorCommand.design(context) : []) + EditorCommand.commands(in: section)).filter { $0.isAvailable(context) }
        ForEach(commands.filter { $0.submenu == nil }) { item($0) }
        // Altium's submenus (Place > Harness, Directives, Drawing Tools), after the menu's own items.
        ForEach(commands.compactMap(\.submenu).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }, id: \.self) { name in
            Menu(name) { ForEach(commands.filter { $0.submenu == name }) { item($0) } }
        }
    }
    @ViewBuilder private func item(_ command: EditorCommand) -> some View {
        if command.id == "recent-clear" { Divider() }
        if let isOn = command.isOn {
            Toggle(isOn: Binding { isOn(context) } set: { _ in command.run(context) }) {
                Label(command.title, icon: command.icon ?? "square.dashed")
            }
                .keyboardShortcut(command.shortcut).disabled(!command.isEnabled(context))
        } else {
            Button {
                if context == nil, let noWindow, command.id != "recent-clear", !command.id.hasPrefix("recent-remove:") {
                    if command.id.hasPrefix("recent-open:") { command.run(nil) }
                    if command.id == "new-schlib" { EditorCommand.pendingLaunch = .newLibrary(.schematic) }
                    if command.id == "new-pcblib" { EditorCommand.pendingLaunch = .newLibrary(.pcb) }
                    if command.id == "new-project" { EditorCommand.pendingLaunch = .newProject }
                    if command.id == "new-sheet" { EditorCommand.pendingLaunch = .newSheet }
                    noWindow()
                } else { command.run(context) }
            } label: { Label(command.title, icon: command.icon ?? "square.dashed") }
                .keyboardShortcut(command.shortcut).disabled(!command.isEnabled(context))
        }
    }
}

extension SheetViewer {
    /// DF-60: schematic Copy and Cut go through the system pasteboard, so another Swiftium process (Universal Clipboard included) pastes them.
    /// B1832: the same item carries a vector PDF and a PNG of the selection for other apps (Word, Pages, Mail). B1891: board
    /// Copy and Cut put the same two of the copied objects (`CoreGraphicsPCBRenderer.pcbClip`, the view's side, layers, palette).
    static func installPasteboard() {
        let type = SchematicSelection.pasteboardType
        @Sendable func picture(_ clip: (pdf: Data, png: Data)?) -> [String: Data] {
            clip.map { [UTType.pdf.identifier: $0.pdf, UTType.png.identifier: $0.png] } ?? [:]
        }
        let render: @Sendable (SemanticScene) -> [String: Data] = { picture(try? CoreGraphicsPCBRenderer.schematicClip($0)) }
        let boardRender: @Sendable (PCBScene, PCBViewState, PCBPalette, Double) -> [String: Data] = { scene, view, palette, opacity in
            var style = PCBRenderStyle(palette: palette); style.opacity = opacity
            return picture(try? CoreGraphicsPCBRenderer.pcbClip(scene, view: view, style: style))
        }
        #if os(macOS)
        let board = NSPasteboard.general, kind = NSPasteboard.PasteboardType(type)
        let write: @MainActor ([String: Data]) -> Void = { Self.write($0, to: board) }
        systemPasteboard = .init(write: write, read: { board.data(forType: kind) },
            holdsSelection: { board.availableType(from: [kind]) != nil }, changeCount: { board.changeCount }, render: render)
        #else
        let board = UIPasteboard.general
        let write: @MainActor ([String: Data]) -> Void = { board.items = [$0] }
        systemPasteboard = .init(write: write, read: { board.data(forPasteboardType: type) },
            holdsSelection: { board.contains(pasteboardTypes: [type]) }, changeCount: { board.changeCount }, render: render)
        #endif
        BoardEditController.systemPasteboard = .init(write: write, render: boardRender)
    }

    #if os(macOS)
    /// One item of `items`' types on `board`, in `pasteboardOrder` (B1890: Swiftium, PNG, PDF).
    static func write(_ items: [String: Data], to board: NSPasteboard) {
        let types = pasteboardOrder.filter { items[$0] != nil }.map { NSPasteboard.PasteboardType($0) }
        board.declareTypes(types, owner: nil)
        for t in types { _ = board.setData(items[t.rawValue], forType: t) }
    }
    #endif
}

/// Forwards the platform's low-memory signal (iOS memory warning, macOS memory-pressure source) as
/// `MemoryPressure.notification`, which the view models (and any cache or renderer) observe.
@MainActor enum MemoryPressureSource {
    #if os(macOS)
    private static var source: DispatchSourceMemoryPressure?
    #else
    private static var observer: (any NSObjectProtocol)?
    #endif

    static func start() {
        #if os(macOS)
        guard source == nil else { return }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { NotificationCenter.default.post(name: MemoryPressure.notification, object: nil) }
        pressure.resume()
        source = pressure
        #else
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            NotificationCenter.default.post(name: MemoryPressure.notification, object: nil)
        }
        #endif
    }
}
