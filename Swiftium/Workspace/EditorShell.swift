import UniformTypeIdentifiers
import SwiftiumEditorWorkspace
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import ParalaXSwiftUI
import SwiftUI
#if os(iOS)
import UIKit
#endif
import SwiftiumEditor
import SwiftiumEditorSchematic

/// Editor-shaped root: navigator sidebar, document tabs, main area and selection bar. Commands live in the menu bar
/// (`EditorCommand`); the toolbar holds the document's settings and view (Place, Grid and Snap, Units, Display Mode, Selection
/// Filter, 2D/3D and the Layer Stack's, Constraint Manager's and BOM's views and filters, Problems), the bar's cluster its
/// frequent actions (Q13). PCB and footprint canvases have the layer rail.
struct EditorShell: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: BoardViewModel
    @State private var filePicker = EditorFilePicker()
    @State private var pcbProperties: PcbPropertiesRequest?
    @State private var imageRequest: ImagePlacementRequest?
    @State private var namingLibrary = false
    @State private var newLibraryKind = EditableLibrary.Kind.schematic
    @State private var newProjectFolder: URL?
    @State private var newProjectName = "Untitled"
    @State private var namingOutputJob = false
    @State private var newOutputJobTarget: OutputJobCreationTarget?
    @State private var namingSheet = false
    /// A sheet's Rename… from the sidebar (B1819): its project, section and proposed name (B1886: the prompt owns its text,
    /// filled from `BoardViewModel.sheetRenameProposal` on every open; a shared alert field came back empty the second time).
    @State private var sheetRename: SheetRenameRequest?
    #if DEBUG
    @State private var openedViewExport = false
    #endif
    @State private var newSheetSize = SchematicSheetSize.a4
    @State private var showingLicences = false
    /// The shell's view state shared with the commands: Layer Stack page, Constraint Manager view, canvas keys.
    @State private var shell = ShellState()
    private var keys: KeyRouter { shell.keys }
    @State private var showingLibrarySettings = false
    @AppStorage(DisplaySettings.themeKey, store: EditorSettings.store) private var schematicTheme = SchematicTheme.altium
    @AppStorage(EditorSettings.solderKey, store: EditorSettings.store) private var solderMask = EditorSettings.standardSolder
    @AppStorage(EditorSettings.pasteKey, store: EditorSettings.store) private var pasteMask = 0
    /// iPad settings sheet: the open page (Libraries when a library needs configuring).
    @State private var settingsPath: [SettingsPage] = []
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    #else
    @State private var windowScene: UIWindowScene?
    #endif
    @FocusState private var searchFocused: Bool
    @State private var columnVisibility: NavigationSplitViewVisibility
    @State private var showingProblems = false
    /// The Variants tab's selected row (a VariantMatrix component ID).
    private var variantSelection: String? { model.selectedTab.flatMap { model.variantViewStates[$0.project]?.selection } }
    /// The Layer Stack tab's selected layer: its board's constraints editor keeps it by saved identity (`stackSelection`), across
    /// versions, tab switches and other windows' edits; a row id only as the views see it.
    private var stackSelection: Binding<Int?> {
        let editor = model.selectedTab.flatMap { $0.kind == .stackup ? model.pcbConstraints(for: $0) : nil }
        return Binding { editor?.selectedLayer } set: { editor?.selectLayer($0) }
    }
    /// The Layer Stack cut-away's 3D / Section / 1:1 view (toolbar).
    @State private var stackCutaway = StackupEditor.launchCutaway
    /// The BOM tab's selected line (a BomTable.Line ID).
    private var bomSelection: BomSelection { model.bomSelection }
    /// Navigator library rows: the Add/Rename prompt and its name field, the Delete confirmation.
    @State private var itemPrompt: ItemPrompt?
    @State private var itemName = ""
    @State private var deletingItem: LibraryViewer?

    private struct ItemPrompt { let library: LibraryViewer; let adding: Bool }

    init(model: BoardViewModel = BoardViewModel(), columnVisibility: NavigationSplitViewVisibility = .all) {
        _model = State(initialValue: model); _columnVisibility = State(initialValue: columnVisibility)
    }
    /// The process's first window offers crash recovery.
    @MainActor private static var recoveryOffered = false

    var body: some View {
        let _ = Perf.event("shell.body")
        // DF-212: this body holds the frame and the rarely changing presentations; each region reads the per-action state it
        // shows (selection, active tab, edit states, keys) in its own body, so a selection, key or tab switch never runs this one.
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            ShellRegion { let _ = Perf.body("body.detail"); detail }
        }
        #if os(macOS)
        .background(ShellRegion {
            CatalogWindowBridge(model: model, edited: model.tabs.contains(where: model.isEdited) || model.variantHistory.values.contains(where: \.dirty)).frame(width: 0, height: 0)
        })
        #else
        .background(CatalogSceneBridge(scene: $windowScene).frame(width: 0, height: 0))
        #endif
        .sheet(item: $imageRequest) { ImagePlacementPicker(request: $0) }
        .modifier(ShellPickerSheets(model: model))

        .sheet(item: $model.annotation) { AnnotationDialogView(dialog: $0, model: model) }
        .sheet(item: $model.sheetSync) { SheetSyncDialogView(dialog: $0, model: model) }
        .sheet(item: $model.libraryUpdate) { LibraryUpdateReviewView(review: $0, model: model) }
        .sheet(item: $model.findSimilar) { dialog in
            if dialog.tab.kind == .library { FindSimilarView(dialog: dialog, model: model) }
            else { DesignProbeView(model: model, dialog: dialog) }
        }
        .sheet(item: $model.projectFind) { ProjectFindView(dialog: $0, model: model) }
        .sheet(item: $model.schematicOutput) { SchematicOutputDialog(request: $0) }
        .sheet(item: $model.pcbNavigation) { PCBComponentChooser(request: $0, model: model) }
        .sheet(item: $model.fabricationOutput) { FabricationOutputDialog(request: $0) }
        .sheet(item: $model.eco) { EcoSheet(request: $0) }
        .sheet(item: $model.viewExport) { ViewExportDialog(request: $0) }
        .sheet(isPresented: Binding(get: { pcbProperties != nil }, set: { if !$0 { pcbProperties = nil } })) {
            if let request = pcbProperties { PcbObjectProperties(info: request.info, preview: request.preview, draft: request.draft) }
        }
        .sheet(item: $model.projectProperties) { ProjectProperties(draft: $0) }
        // Choose a template and Create Project share one sheet: switching swaps its content (two sibling sheets swapped in one
        // turn race dismiss against present). A swipe-dismissed dialog cancels like its Cancel button.
        .sheet(item: projectModal) { projectModalContent($0) }
        .interruptedSavePrompt(model.interruptedSave)
        // A name prompt like New Library: native sizing, not the Q12 modal rule.
        .sheet(isPresented: $namingSheet) {
            ModalShell(icon: "sw.schematic-sheet", subtitle: "Added to the project folder") { Text("New Schematic Sheet") } trailing: {} content: {
                Form {
                    TextField("Sheet name", text: $newProjectName)
                    if (try? EditorSettings.template()) == nil {
                        Picker("Sheet size", selection: $newSheetSize) { ForEach(SchematicSheetSize.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    } else { Text("Uses the default template from Settings > Editor.") }
                }
                .formStyle(.grouped)
            } footer: {
                Spacer(minLength: 8)
                Button("Cancel") { namingSheet = false }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
                Button("Create") {
                    let name = newProjectName, size = newSheetSize
                    namingSheet = false
                    guard let folder = newProjectFolder else { model.error = "Cannot create sheet: no folder was chosen. Run New Schematic Sheet again."; return }
                    Task { await model.createSheet(in: folder, named: name, size: size) }
                }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
            }.frame(minWidth: 360, minHeight: 260)
        }
        .sheet(item: $sheetRename) { request in
            SheetRenamePrompt(name: request.name) { name in
                sheetRename = nil
                if let name { Task { await model.renameSheet(section: request.section, in: request.project, to: name) } }
            }
        }
        .alert("New Library", isPresented: $namingLibrary) {
            TextField("Library name", text: $newProjectName)
            Button("Create") { if let folder = newProjectFolder { Task { await model.createLibrary(in: folder, named: newProjectName, kind: newLibraryKind) } } }
            Button("Cancel", role: .cancel) { newProjectFolder = nil }
        } message: { Text("Choose a name for the library file.") }
        .alert("New Output Job", isPresented: $namingOutputJob) {
            TextField("Output job name", text: $newProjectName)
            Button("Create") {
                if let folder = newProjectFolder, let target = newOutputJobTarget {
                    let name = newProjectName
                    newOutputJobTarget = nil
                    Task { await model.createOutputJob(in: folder, named: name, for: target) }
                }
            }
            Button("Cancel", role: .cancel) { newProjectFolder = nil; newOutputJobTarget = nil }
        } message: { Text("Create a native .OutJob and attach it to the selected project.") }
        .alert("Save changes?", isPresented: Binding(get: { model.closePrompt != nil }, set: { shown in
            if !shown { model.closePrompt?.finish(.cancel); model.closePrompt = nil }
        })) {
            Button("Save") { model.closePrompt?.finish(.save); model.closePrompt = nil }
            Button("Discard", role: .destructive) { model.closePrompt?.finish(.discard); model.closePrompt = nil }
            Button("Cancel", role: .cancel) { model.closePrompt?.finish(.cancel); model.closePrompt = nil }
        } message: { Text("\(model.closePrompt?.name ?? "Catalog")\n\(model.closePrompt?.detail ?? "")") }
        .focusedSceneValue(\.commandContext, commandContext)
        .sheet(isPresented: Binding(get: { !model.recoveryCandidates.isEmpty }, set: { _ in }), onDismiss: {
            if let url = model.recoveredProjectParameters { model.showProjectProperties(url); model.recoveredProjectParameters = nil }
        }) { RecoveryView(model: model) }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { Task { await model.snapshotUnsavedWork() } }
        }
        .onChange(of: model.reveals) { if let activeLibrary { reveal(activeLibrary) } }
        .onDisappear { model.projectProperties = nil; model.closePrompt?.finish(.cancel); model.closePrompt = nil; Task { await model.snapshotUnsavedWork() } }
        .sheet(item: $model.probe) { DesignProbeView(model: model, state: $0).id($0.id) }
        .task { await startSession() }
        .task(id: model.navigatorSearchRequest) {
            guard model.navigatorSearchRequest > 0 else { return }
            columnVisibility = .all
            await Task.yield()
            searchFocused = true
        }
        .onChange(of: searchFocused) { _, focused in model.navigatorSearchFocused = focused }
        .onChange(of: schematicTheme) { _, theme in model.display(theme) }
        .onChange(of: [solderMask, pasteMask]) { model.maskDefaultsChanged() }
        #if os(iOS)
        // Swiftium > About Swiftium (the Mac shows the standard About panel with these notices).
        .sheet(isPresented: $showingLicences) {
            ModalShell(icon: "sw.info", subtitle: "Licences and notices") { Text("About Swiftium") } trailing: {} content: {
                ScrollView { Text(EditorCommand.licenceText).font(.caption).textSelection(.enabled).padding() }
            } footer: {
                Spacer(minLength: 8)
                Button("Done") { showingLicences = false }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
            }.modalSizing(.form)
        }
        // The Mac Settings window's pages as a list.
        .sheet(isPresented: $showingLibrarySettings) {
            ModalShell(icon: "gearshape", subtitle: "Libraries, display, editor, projects") { Text("Settings") } trailing: {} content: {
              // Drill-down pages keep their back button; the root list has no bar of its own.
              NavigationStack(path: $settingsPath) {
                List(SettingsPage.allCases) { page in NavigationLink(value: page) { Label(page.title, systemImage: page.icon) } }
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: SettingsPage.self) { page in
                        Group {
                            switch page {
                            case .libraries:
                                LibrarySettingsView(model: .shared) { id in
                                    showingLibrarySettings = false
                                    Task { await LibrarySettingsModel.shared.open(id, in: model) }
                                }
                            case .display: DisplaySettingsView()
                            case .editor: EditorSettingsView()
                            case .projects: ProjectSettingsView()
                            case .suppliers: SupplierSettingsView()
                            }
                        }
                        .navigationTitle(page.title)
                    }
              }
            } footer: {
                Spacer(minLength: 8)
                Button("Done") { showingLibrarySettings = false }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
            }.modalSizing(.wide)
        }
        #endif
        #if os(macOS)
        // Finder double-click and Open With (the document types in Swiftium-macOS-Info.plist): File > Open's path through FinderOpen
        // (also fed by the app delegate; waits for the window to be idle, creates a window when none exists).
        .onOpenURL { FinderOpen.receive($0) }
        .onAppear { FinderOpen.openWindow = { openWindow(id: "editor") } }
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        #endif
        // One importer (several on one view conflict): it opens projects/documents, or picks a project's folder when accessTarget is set.
        .fileImporter(isPresented: Binding { filePicker.choosingFile || model.choosingAccess || model.saveAccessFolder != nil } set: { if !$0 { filePicker.dismiss(); model.choosingAccess = false } },
                      allowedContentTypes: filePicker.choosingSheetFolder || filePicker.choosingLibraryKind != nil || filePicker.creatingOutputJobFor != nil || filePicker.duplicatingTemplate != nil || filePicker.extractingSources != nil || filePicker.projectSaveTarget != nil || filePicker.outputFolderTarget != nil || model.saveAccessFolder != nil ? [.folder] : model.accessTarget == nil && filePicker.catalogAccessTarget == nil ? [.data, .folder] : [.folder], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { cancelFileImport(); return }
                if let target = filePicker.creatingOutputJobFor { filePicker.creatingOutputJobFor = nil; newOutputJobTarget = target; newProjectFolder = url; newProjectName = "Outputs"; namingOutputJob = true; return }
                if filePicker.choosingSheetFolder {
                    filePicker.choosingSheetFolder = false
                    if model.acceptsSheetFolder(url) { nameSheet(in: url) } else if let project = model.newSheetProject { model.error = "Choose the project folder, \(project.deletingLastPathComponent().path), for the new sheet." }
                    return
                }
                if let kind = filePicker.choosingLibraryKind { filePicker.choosingLibraryKind = nil; newLibraryKind = kind; newProjectFolder = url; newProjectName = "Untitled"; namingLibrary = true; return }
                if model.saveAccessFolder != nil { model.grantSaveAccess(url); return }
                if let project = filePicker.projectSaveTarget { filePicker.projectSaveTarget = nil; model.grantProjectSaveFolder(url, for: project); return }
                if let tab = filePicker.outputFolderTarget {
                    filePicker.outputFolderTarget = nil
                    if let job = model.outputs[tab] { model.chooseOutputFolder(url, for: job) }
                    return
                }
                if let tab = filePicker.duplicatingTemplate { filePicker.duplicatingTemplate = nil; Task { await model.duplicateTemplate(tab, into: url) }; return }
                if let tab = filePicker.extractingSources { filePicker.extractingSources = nil; Task { await model.extractSources(tab, into: url) }; return }
                if let project = filePicker.addingToProject { filePicker.addingToProject = nil; Task { await model.changeProject(project, adding: url) }; return }
                if let project = model.accessTarget { Task { await model.grantAccess(url, for: project) }; return }
                if let tab = filePicker.importedCatalogTarget {
                    filePicker.importedCatalogTarget = nil
                    filePicker.catalogAccessTarget = nil
                    let saveFolder = filePicker.importedCatalogSaveFolder; filePicker.importedCatalogSaveFolder = false
                    if let catalog = model.catalogs[tab] { Task {
                        if saveFolder { await catalog.grantCatalogFolder(url) } else { await catalog.grantRoot(url) }
                    } }
                    return
                }
                Task { await model.openFile(url) }
            case .failure(let error): cancelFileImport(); model.error = error.localizedDescription
            }
        } onCancellation: { cancelFileImport() }
        .fileDialogDefaultDirectory(importDirectory)
        .fileDialogMessage(importMessage)
        .fileDialogConfirmationLabel(importConfirmation)
    }

    /// The detail column: document tabs, the main area, the error strip and the selection bar, each its own region.
    private var detail: some View {
        VStack(spacing: 0) {
            if hasDocument {
                ShellTabStrip(model: model)
                Divider()
            }
            ShellRegion {
                let _ = Perf.body("body.mainArea")
                mainArea.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.canvasKey, canvasKey)
                    .environment(\.letterPopups, keys.popups.map(letterPopup))
                    .environment(\.editorContext, commandContext)
                    .onChange(of: model.selectedTab) { keys.close() }
                    // An Outputs run needing a folder asks through the window's one importer (Q8-ui).
                    .onChange(of: activeOutputs?.askingFolder == true) { _, asking in
                        guard asking, let job = activeOutputs else { return }
                        job.askingFolder = false; chooseFile(); filePicker.outputFolderTarget = job.tab
                    }
                    #if os(iOS)
                    // iPadOS morphs a toolbar item's popover out of the toolbar's shared glass group, hiding every item
                    // while it is open; here the toolbar's popover hangs from the canvas's top trailing corner instead.
                    .overlay(alignment: .topTrailing) {
                        Color.clear.popover(isPresented: $showingProblems, arrowEdge: .top) { problemsList }
                            .frame(width: 1, height: 1).padding(.trailing, 120)
                    }
                    #endif
            }
            // A canvas tab shows its refusals and route hint in its status bar (below); the other tabs keep the error strip.
            ShellRegion { if !hasCanvas { errorStrip } }
            ShellRegion {
                let _ = Perf.body("body.barRegion")
                // The project summary has its bar too (its cluster: Project Properties, Variant Manager, exports); so has every template page.
                if hasDocument || projectSummary != nil {
                    Divider()
                    selectionBar
                    if let catalog = activeCatalog { CatalogStatusStrip(model: catalog) }
                }
            }
            ShellRegion { let _ = Perf.body("body.statusRegion"); canvasStatusBar }
        }
        .overlay(alignment: .bottom) { ShellLoadingStrip(model: model) }
        .modifier(ShellTitle(model: model))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { ShellToolbar { toolbar } }
    }

    /// A sheet, library or board tab: its status bar replaces the error strip. A 3D view keeps the bar (the cursor shows dashes).
    private var hasCanvas: Bool {
        guard let tab = model.selectedTab else { return false }
        return model.viewers[tab] != nil || model.libraryViewers[tab] != nil || model.pcbViewers[tab] != nil
    }

    @ViewBuilder private var canvasStatusBar: some View {
        if let tab = model.selectedTab {
            if let viewer = model.viewers[tab] { CanvasStatusBar(viewer: viewer, model: model) }
            else if let library = model.libraryViewers[tab] { CanvasStatusBar(viewer: library, model: model) }
            else if let pcb = model.pcbViewers[tab] { CanvasStatusBar(viewer: pcb.editor, model: model, pcb: pcb) }
        }
    }

    /// A library's or sheet's own error while its canvas shows (without a canvas the canvas shows it).
    @ViewBuilder private var errorStrip: some View {
        if model.selectedTab != nil, let notice = model.notice, model.canvasError == nil, model.error == nil {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Label(notice.text, systemImage: "checkmark.circle").foregroundStyle(.green)
                    ForEach(Array(notice.warnings.enumerated()), id: \.offset) { _, warning in
                        Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }
                .font(.caption).textSelection(.enabled)
                Spacer(minLength: 8)
                Button { model.notice = nil } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss notice")
            }
            .padding(.horizontal, 10).padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("editor-notice")
        } else if model.selectedTab != nil, let error = model.canvasError ?? model.error {
            HStack(alignment: .top) {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                Spacer(minLength: 8)
                Button { if model.canvasError != nil { model.canvasError = nil } else { model.error = nil } } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss error")
                    .accessibilityIdentifier("editor-error-dismiss")
            }
            .padding(.horizontal, 10).padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("editor-error")
        }
    }

    private var importDirectory: URL? {
        if let folder = model.saveAccessFolder { return folder }
        if let tab = filePicker.outputFolderTarget { return model.outputs[tab]?.accessFolder }
        if filePicker.choosingSheetFolder, let project = model.newSheetProject { return project.deletingLastPathComponent() }
        if let tab = filePicker.extractingSources { return URL(filePath: tab.path).deletingLastPathComponent() }
        return model.accessTarget.flatMap { model.accessNeeded[$0] }
    }
    private var importMessage: Text? {
        if let folder = model.saveAccessFolder { return Text("Swiftium needs write access to “\(folder.lastPathComponent)” to save. Choose Open to allow it; Swiftium remembers it and will not ask again for this folder.") }
        if filePicker.choosingSheetFolder, model.newSheetProject != nil { return Text("Swiftium cannot write to the project folder yet. Choose it to allow writing the new sheet there.") }
        if filePicker.duplicatingTemplate != nil { return Text("Choose the folder that receives the copy of the template.") }
        if let tab = filePicker.extractingSources { return Text("Choose the folder that receives the new “\(URL(filePath: tab.path).deletingPathExtension().lastPathComponent)” folder of extracted sources.") }
        if let tab = filePicker.outputFolderTarget, let folder = model.outputs[tab]?.accessFolder {
            return Text("Allow write access to \(folder.path), or choose a folder containing it.")
        }
        if filePicker.catalogAccessTarget != nil {
            return Text(filePicker.importedCatalogSaveFolder ? "Allow access to the folder containing catalog.sqlite for verified atomic saving." : "Allow access to the folder containing the original symbol and footprint library tree.")
        }
        guard model.accessTarget != nil else { return nil }
        return Text(model.accessIssue ?? "Allow access to the project folder to open its documents.")
    }
    private var importConfirmation: Text? {
        filePicker.outputFolderTarget != nil || model.accessTarget != nil ? Text("Allow Access") : nil
    }

    private func startSession() async {
        // Claimed before the first suspension, so a later window cannot take the recovery offer while this one starts.
        let first = !Self.recoveryOffered
        Self.recoveryOffered = true
        if !EditorSettings.isTesting { await model.store.enableRecovery(.applicationSupport) }
        // Every window, before it opens a project, so its compile footprint check reads the installed PcbLibs (publication is
        // serialized and keeps unchanged leases: a second window waits for the first publication instead of skipping it).
        await LibrarySettingsModel.shared.publishFootprintLibraries()
        let intent = EditorCommand.pendingLaunch; EditorCommand.pendingLaunch = nil
        switch intent {
        case .recent(let entry): await model.openRecent(entry)
        case .newLibrary(let kind): chooseFile(); filePicker.choosingLibraryKind = kind
        case .newSheet: newSheet()
        case .newProject: await model.beginNewProject()
        case .open: chooseFile()
        case nil: break
        }
        if let pending = LibrarySettingsModel.shared.pendingOpen {
            LibrarySettingsModel.shared.pendingOpen = nil
            await LibrarySettingsModel.shared.open(pending, in: model)
        }
        #if os(macOS)
        FinderOpen.drain(in: model)
        #endif
        #if DEBUG
        if EditorSettings.store.bool(forKey: "showLibrarySettings") { showLibrarySettings(.libraries) }
        if EditorSettings.store.bool(forKey: "showDisplaySettings") { showLibrarySettings(.display) }
        if EditorSettings.store.bool(forKey: "showEditorSettings") { showLibrarySettings(.editor) }
        await model.openScreenshotDemo()
        // Screenshots: -sidebarCollapsed '("section.projects","nets.Buses")' pre-collapses sidebar groups.
        shell.navigator.collapsed.formUnion(EditorSettings.store.stringArray(forKey: "sidebarCollapsed") ?? [])
        await model.openLaunchProject()
        // Screenshots: -sidebarSearch <text> types it in the navigator's search field.
        if let text = EditorSettings.store.string(forKey: "sidebarSearch") { shell.navigator.query = text }
        if EditorSettings.store.bool(forKey: "findSimilar") {
            for _ in 0..<100 where !model.canFindSimilar { try? await Task.sleep(for: .milliseconds(50)) }
            model.beginFindSimilar()
        }
        if let path = EditorSettings.store.string(forKey: "openCatalog") {
            // -catalogBacking <sqlite path> binds that Local SQLite to an -openCatalog .dblib (no app-made registry bookmark needed).
            if let backing = EditorSettings.store.string(forKey: "catalogBacking"), path.lowercased().hasSuffix(".dblib") {
                await model.openCatalog(URL(filePath: path), backingCatalog: URL(filePath: backing))
            } else { await model.openFile(URL(filePath: path)) }
            if let tab = model.selectedTab, let catalog = model.catalogs[tab] {
                if let table = EditorSettings.store.string(forKey: "catalogTable"), let index = catalog.summary?.tables.firstIndex(where: { $0.name == table }) { catalog.tableIndex = index }
                if let query = EditorSettings.store.string(forKey: "catalogSearch") { catalog.query = query }
                if let page = EditorSettings.store.string(forKey: "catalogPage").flatMap(CatalogBrowserPage.init(rawValue:)), page != .component { catalog.browserPage = page }
                if let root = EditorSettings.store.string(forKey: "catalogLibraryRoot") { await catalog.grantRoot(URL(filePath: root)) }
                if let row = EditorSettings.store.string(forKey: "catalogSelect").flatMap(Int64.init), let summary = catalog.summary, let table = catalog.table {
                    catalog.selection = CatalogRecordKey(catalog: summary.catalogID, schema: table.schema, table: table.name, row: row)
                }
                // -catalogComponent <key>: the component page of the record whose key cell is <key>, once the page has loaded.
                if let key = EditorSettings.store.string(forKey: "catalogComponent") {
                    let deadline = ContinuousClock.now + .seconds(5)
                    func target() -> CatalogRecordKey? { catalog.visibleRows.first { CatalogViewModel.recordKey($0) == key }?.record.key }
                    while target() == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
                    if let target = target() { catalog.openComponent(target) }
                }
            }
        }
        // Screenshots: -openTemplate <folder.PrjTpl> [-templatePage <page>] opens a project template tab on that page.
        // -templateCreate 1 [-templateCreateLocation <folder>] then opens its Create Project dialog with that location.
        if let path = EditorSettings.store.string(forKey: "openTemplate"), let template = await model.openTemplate(URL(filePath: (path as NSString).expandingTildeInPath)) {
            if let page = EditorSettings.store.string(forKey: "templatePage").flatMap(ProjectTemplateViewModel.Page.init(rawValue:)) { template.page = page }
            // -templateStackup <index> selects that Stackups page row (manifest order, 0-based).
            if template.page == .stackups, let index = EditorSettings.store.string(forKey: "templateStackup").flatMap(Int.init),
               template.stackupRows.contains(where: { $0.index == index }) { template.stackupSelection = index }
            // -templateVia <index> selects that Vias page row (file order, 0-based); -templateViaEdit 1 opens the edit sheet on the selection.
            if template.page == .vias, let index = EditorSettings.store.string(forKey: "templateVia").flatMap(Int.init),
               let row = template.viaRows.first(where: { $0.index == index }) { template.viaPage.selection = row.row.via.name }
            if template.page == .vias, EditorSettings.store.bool(forKey: "templateViaEdit"), let index = template.selectedVia?.index { template.beginViaDraft(index) }
            if EditorSettings.store.bool(forKey: "templateCreate") {
                model.beginProjectCreation(location: EditorSettings.store.string(forKey: "templateCreateLocation").map { URL(filePath: ($0 as NSString).expandingTildeInPath, directoryHint: .isDirectory) })
            }
        }
        // Screenshots: -probeNet +3V3 opens the Net Probe; -probeTap <tile title> then taps that tile.
        if let net = EditorSettings.store.string(forKey: "probeNet") { await model.debugProbe(net, tap: EditorSettings.store.string(forKey: "probeTap")) }
        // Screenshots: -probePart <reference> (or a list) opens the component Design Probe with its BomDoc and Variant cards.
        if let parts = EditorSettings.store.stringArray(forKey: "probePart") ?? EditorSettings.store.string(forKey: "probePart").map({ [$0] }) {
            await model.debugProbe(parts: parts)
        }
        // Screenshots: -highlightNet <net>, -netColor 'NET:RRGGBB' preset the net highlight and colour overrides.
        await model.debugNetHighlight()
        // Screenshots: -placeImage YES opens the Image tool's file and storage choice (I7) on the active editor; -placeImage <file>
        // takes that file as the choice (embedded, keep aspect), for a -placeScript to place.
        if let value = EditorSettings.store.string(forKey: "placeImage") {
            for _ in 0..<600 where CommandContext(model: model).editor?.canEdit != true { try? await Task.sleep(for: .milliseconds(50)) }
            if let image = try? SheetImage(contentsOf: URL(filePath: value)) { CommandContext(model: model).editor?.prepareImage(image, embedded: true, keepAspect: true) }
            else { commandContext.image() }
        }
        // Screenshots: -placeScript on a sheet tab (editor-ux H6), once it is loaded and any -select is made.
        if let script = EditorSettings.store.string(forKey: "placeScript"), let sheet = model.selectedTab.flatMap({ model.viewers[$0] }) {
            let needsSelection = EditorSettings.store.object(forKey: "select") != nil
            for _ in 0..<600 {
                let waitingForSelection = needsSelection && sheet.selection.isEmpty
                if sheet.document != nil, sheet.scene != nil, !waitingForSelection { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            // -placeRepeat n runs the script n times (profiling).
            for _ in 0..<max(EditorSettings.store.object(forKey: "placeRepeat") == nil ? 1 : EditorSettings.store.integer(forKey: "placeRepeat"), 1) { await sheet.debugPlace(script) }
        }
        // Profiling: -pcbClicks 'x,y;x,y' (mil) [-pcbClickRepeat n] [-pcbClickDelay ms] clicks on the selected PCB tab.
        if let spec = EditorSettings.store.string(forKey: "pcbClicks"), let pcb = model.selectedTab.flatMap({ model.pcbViewers[$0] }) {
            let store = EditorSettings.store
            await pcb.debugClicks(spec, repeat: store.object(forKey: "pcbClickRepeat") == nil ? 1 : store.integer(forKey: "pcbClickRepeat"),
                                  delay: store.object(forKey: "pcbClickDelay") == nil ? 300 : store.integer(forKey: "pcbClickDelay"))
        }
        // Profiling: -pcbCommit 'Field=value' [-pcbClickRepeat n] [-pcbClickDelay ms] commits the Properties edit of the -select objects, undone after each round.
        if let spec = EditorSettings.store.string(forKey: "pcbCommit") {
            let store = EditorSettings.store
            await model.debugCommit(spec, repeat: store.object(forKey: "pcbClickRepeat") == nil ? 1 : store.integer(forKey: "pcbClickRepeat"),
                                    delay: store.object(forKey: "pcbClickDelay") == nil ? 300 : store.integer(forKey: "pcbClickDelay"))
        }
        // Profiling: -tabCycle n [-tabCycleDelay ms] selects each open tab in turn.
        await model.debugTabCycle()
        // Screenshots: -properties YES opens the properties modal on the -select object of a sheet tab (editor-ux J5).
        if EditorSettings.store.bool(forKey: "properties"), let sheet = model.selectedTab.flatMap({ model.viewers[$0] }) {
            for _ in 0..<600 where sheet.draft == nil { sheet.beginProperties(); try? await Task.sleep(for: .milliseconds(50)) }
        } else if EditorSettings.store.bool(forKey: "properties") {
            // On a PCB tab: the object modal once the -select object is selected (editable for a free track, arc, via or fill).
            for _ in 0..<600 where pcbProperties == nil { pcbProperties = commandContext.pcbPropertiesRequest; try? await Task.sleep(for: .milliseconds(50)) }
        }
        // Screenshots: -showLayers YES widens the active tab's layer rail.
        if EditorSettings.store.bool(forKey: "showLayers") { commandContext.layerRail?.controls.railExpanded = true }
        // Screenshots: -openSequence P types those canvas keys (P opens the Place popup, G the Snap Grid one).
        if let keys = EditorSettings.store.string(forKey: "openSequence") { try? await Task.sleep(for: .seconds(2)); for key in keys { _ = canvasKey(String(key), at: nil) } }
        // Screenshots: -showProblems YES opens the Problems popover once the compile has ERC findings (H5).
        if EditorSettings.store.bool(forKey: "showProblems") { for _ in 0..<300 where violations.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }; showingProblems = true }
        // Screenshots: -gridEditor YES opens the grid editor (⌘G) on a library tab.
        if EditorSettings.store.bool(forKey: "gridEditor") { commandContext.library?.editingGrid = true }
        #endif
        // Launch reopens no previous documents (owner decision 2026-11-03); the first window offers crash recovery. App unit
        // tests (hosted by the app) skip it.
        guard !EditorSettings.isTesting, first else { return }
        EditorSettings.store.removeObject(forKey: "session")  // the retired saved session (editor-ux F8)
        // The help captures launch with -skipRecovery YES: a snapshot left by an earlier session never shows in a shot.
        if !UserDefaults.standard.bool(forKey: "skipRecovery") { await model.offerRecovery() }
    }

    /// One native sidebar list: collapsible Projects and Nets sections, a single scroll. Its rows are a region (DF-212): the
    /// projects, active tab and library states they read do not invalidate the shell.
    private var sidebar: some View {
        ShellRegion { let _ = Perf.body("body.sidebar"); sidebarList }
        .environment(\.defaultMinListRowHeight, Self.rowHeight)
        .font(.footnote)
        .imageScale(.small)
        .searchable(text: $shell.navigator.query, placement: .sidebar, prompt: "Search documents, items and nets")
        .searchFocused($searchFocused)
        .navigationTitle("Navigator")
        .alert(itemPrompt?.adding == true ? "Add Library Item" : "Rename Library Item", isPresented: Binding { itemPrompt != nil } set: { if !$0 { itemPrompt = nil } },
               presenting: itemPrompt) { prompt in
            TextField("Name", text: $itemName)
            Button(prompt.adding ? "Add" : "Rename") {
                let name = itemName
                Task { if prompt.adding { await prompt.library.addItem(named: name) } else { await prompt.library.renameItem(name) }; reveal(prompt.library) }
            }
            Button("Cancel", role: .cancel) { }
        } message: { _ in Text("The item belongs to this existing library file.") }
        .confirmationDialog("Delete \(deletingItem?.item?.name ?? "item") and all its geometry?", isPresented: Binding { deletingItem != nil } set: { if !$0 { deletingItem = nil } },
                            titleVisibility: .visible, presenting: deletingItem) { library in
            Button("Delete Item", role: .destructive) { Task { await library.deleteItem() } }
        }
    }

    private var sidebarList: some View {
        // Every row comes from the package builder (`NavigatorRows.swift`): ids and tags unique, one line each, three sections
        // that never appear or disappear (a header only with rows). Project and document rows share the native selection;
        // selecting a project keeps its document tabs open.
        let rows = model.navigatorRows(shell.navigator), selected = rows.selected(model.navigatorSelection)
        return ScrollViewReader { proxy in
            List(selection: Binding { rows.selected(model.navigatorSelection) } set: { model.navigatorSelection = $0 }) {
                Section { ForEach(rows.libraries) { navigatorRow($0, selected: selected) } } header: { if !rows.libraries.isEmpty { Text("Component Libraries") } }
                Section { ForEach(rows.templates) { navigatorRow($0, selected: selected) } } header: { if !rows.templates.isEmpty { Text("Project Templates") } }
                Section("Projects", isExpanded: expanded(NavigatorState.projectsSection)) { ForEach(rows.projects) { navigatorRow($0, selected: selected) } }
            }
            .listStyle(.sidebar)
            // The shown library item's row scrolls to the middle, its part rows below it (Edit Original, launch arguments, Add).
            .onChange(of: activeLibrary.flatMap { library in library.selectedItem.map { NavigatorRow.ID.child(.libraryItem(library.tab, $0)) } }) { _, row in
                // ponytail: a short wait lets a just-loaded library's rows exist first; scroll on layout if it ever falls short.
                if let row { Task { try? await Task.sleep(for: .milliseconds(150)); withAnimation { proxy.scrollTo(row, anchor: .center) } } }
            }
        }
    }

    /// A fold key of `NavigatorState.collapsed` as a Binding (the Projects section header).
    private func expanded(_ key: String) -> Binding<Bool> {
        Binding { !shell.navigator.collapsed.contains(key) } set: { if $0 { shell.navigator.collapsed.remove(key) } else { shell.navigator.collapsed.insert(key) } }
    }

    /// Makes a library's shown item row exist so it can scroll into view (Add, Rename, Edit Original): the sidebar search is
    /// cleared when it hides it, and the groups above it expand.
    private func reveal(_ library: LibraryViewer) {
        let tab = library.tab, project = tab.project.path, libraries = project + DocumentKind.libraries.rawValue
        if let id = library.selectedItem, !library.items(matching: shell.navigator.query).contains(where: { $0.id == id }) { shell.navigator.query = "" }
        shell.navigator.collapsed.subtract([NavigatorState.projectsSection, "free documents", project, libraries, "library." + tab.path])
        shell.navigator.showingAll.insert(libraries)
    }

    /// One template for every sidebar row (`NavigatorRow`): one line with the row's icon, title, detail, marks and chevron. What
    /// a click does, the context menu, the accessibility text and the `.task` load hooks go by `row.id`, `row.probe` and `row.load`.
    @ViewBuilder private func navigatorRow(_ row: NavigatorRow, selected: BoardViewModel.NavigatorSelection?) -> some View {
        if row.style == .divider {
            // A thin line between projects (a compact row hides the list's own separators).
            Divider().compactRow().selectionDisabled(true)
        } else {
            withMenu(loading(rowBody(row, selected: selected), row), row)
                .compactRow(depth: row.depth)
                .selectionDisabled(row.selection == nil)
                .disabled(!row.enabled)
                .help(row.help ?? "")
                .identified(row.accessibilityID)
        }
    }

    /// The row's line with its click: a tagged row is a native List selection; a row with `opens` or an action is a plain button.
    @ViewBuilder private func rowBody(_ row: NavigatorRow, selected: BoardViewModel.NavigatorSelection?) -> some View {
        let content = rowContent(row).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        if let selection = row.selection {
            #if os(macOS)
            // A click on a row of the shown document may set no new selection and mounts no canvas, so the canvas asks for the
            // keyboard back from the list: ⌘A, Delete and the letter keys act on it (I6). A new tab's canvas takes it on appearing.
            content.tag(selection).navigatorHighlight(selected == selection)
                .simultaneousGesture(TapGesture().onEnded { if model.selectedTab == selection.tab { CommandContext(model: model).controls?.keyboardRequest += 1 } })
            #else
            content.tag(selection)
            #endif
        } else if let action = action(for: row) {
            Button(action: action) { content }.buttonStyle(.plain)
        } else if row.style == .group, let disclosure = row.disclosure {
            // A group folds on a tap anywhere in its row, as a DisclosureGroup label did (its chevron, a child, wins the tap).
            content.onTapGesture { shell.navigator.toggle(disclosure) }
        } else {
            content
        }
    }

    /// Icon and title, then the trailing detail, status badge, net colour swatch, a library's Add button and the chevron.
    private func rowContent(_ row: NavigatorRow) -> some View {
        HStack(spacing: 4) {
            title(row)
            Spacer(minLength: 0)
            if row.style == .row, let detail = row.detail { Text(detail).foregroundStyle(.secondary).monospacedDigit().lineLimit(1) }
            if let badge = row.badge {
                Image(systemName: badge.symbol).foregroundStyle(Self.color(badge.tone)).font(.caption2).help(badge.help).accessibilityLabel(badge.label)
            }
            if let swatch = row.swatch {
                Circle().fill(Color(cgColor: swatch.cgColor)).frame(width: 10, height: 10)
                    .overlay(Circle().strokeBorder(.secondary, lineWidth: 0.5)).accessibilityLabel("Color override")
            }
            if let library = library(of: row) { addButton(library) }
            if let disclosure = row.disclosure { chevron(disclosure, name: row.title) }
        }
    }

    /// The title by style: a progress row's spinner, a heading, a group with its count inline (as a DisclosureGroup label showed
    /// it), else the icon (a variant's check in the icon slot, so names line up with "Variant Manager") and the one-line text.
    @ViewBuilder private func title(_ row: NavigatorRow) -> some View {
        let text = Text(row.title).fontWeight(row.bold ? .semibold : nil).monospaced(row.monospaced)
        Group {
            switch row.style {
            case .progress: ProgressView().controlSize(.mini); Text(row.title)
            case .heading: Text(row.title).font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
            case .group:
                Label { text + Text(row.detail.map { "  \($0)" } ?? "").foregroundStyle(.secondary) } icon: { SwiftiumIcon(row.icon ?? "folder") }
            default:
                if let icon = row.icon {
                    Label { text } icon: { SwiftiumIcon(icon) }
                } else if let checked = row.checked {
                    Label { text } icon: { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).opacity(checked ? 1 : 0) }
                } else {
                    text
                }
            }
        }
        .lineLimit(1).toned(row.tone)
        .accessibilityAddTraits(row.checked == true ? .isSelected : [])
        .modifier(RowAccessibility(row: row))
    }

    /// The spoken text a row derives from its title and count (DF-700): a table row's "N records" value, a saved net group's
    /// "title, N" label (`ConstraintManagerTests`); other groups keep the inline text "title  N" (`navigatorRowsIndentByTreeDepth`).
    private struct RowAccessibility: ViewModifier {
        let row: NavigatorRow
        @ViewBuilder func body(content: Content) -> some View {
            if case .child(.catalogTable) = row.id {
                content.accessibilityLabel(row.title).accessibilityValue("\(row.detail ?? "—") records")
            } else if row.style == .group, case .membership? = row.disclosure {
                content.accessibilityLabel("\(row.title), \(row.detail ?? "0")")
            } else {
                content
            }
        }
    }

    fileprivate static func color(_ tone: NavigatorRow.Tone) -> Color {
        switch tone {
        case .normal: .primary
        case .secondary: .secondary
        case .positive: .green
        case .warning: .orange
        case .error: .red
        case .accent: .accentColor
        }
    }

    private func chevron(_ disclosure: NavigatorRow.Disclosure, name: String) -> some View {
        let open = shell.navigator.isOpen(disclosure)
        return Button(open ? "Collapse \(name)" : "Expand \(name)", systemImage: open ? "chevron.down" : "chevron.right") { shell.navigator.toggle(disclosure) }
            .labelStyle(.iconOnly).buttonStyle(.borderless).fontWeight(.semibold).frame(width: 16)
            // The group rows' disclosure look: grey on the Mac, the label colour on iPad.
            #if os(macOS)
            .foregroundStyle(.secondary)
            #else
            .foregroundStyle(.primary)
            #endif
    }

    /// The open library a document row shows (its Add button and item menu entries).
    private func library(of row: NavigatorRow) -> LibraryViewer? {
        switch row.id {
        case .reference, .freeDocument: (row.selection ?? row.opens)?.tab.flatMap { model.libraryViewers[$0] }
        default: nil
        }
    }

    /// A document row's project reference (Remove from Project): by its row id, or for a sheet by the tab its tag names.
    private func reference(of row: NavigatorRow) -> ProjectReference? {
        switch row.id {
        case .reference(let url, let rowID): model.projects.first { $0.url == url }?.references.first { $0.rowID == rowID }
        case .sheet(let url, _):
            if let tab = (row.selection ?? row.opens)?.tab { model.projects.first { $0.url == url }?.references.first { DocumentTab(project: url, reference: $0) == tab } } else { nil }
        default: nil
        }
    }

    /// What a click on an untagged row does: opening the tab whose tag another row carries, a net probe or highlight, a variant
    /// choice, a used-by record, Retry, Show All and Grant Folder Access.
    private func action(for row: NavigatorRow) -> (() -> Void)? {
        if let opens = row.opens { return { model.navigatorSelection = opens } }
        if let probe = row.probe { return { self.probe(probe) } }
        switch row.id {
        case .access(let url): return { model.requestAccess(for: url) }
        case .variant(let url, let name): return { model.selectVariant(name, of: url) }
        case .usedBy(_, let catalog, let record): return { model.open(catalog); model.catalogs[catalog]?.reveal(record) }
        case .retryUses: return { requestUses(row.load) }
        case .more(let key): return { if shell.navigator.showingAll.remove(key) == nil { shell.navigator.showingAll.insert(key) } }
        default: return nil
        }
    }

    private func probe(_ probe: NavigatorRow.Probe) {
        switch probe {
        case .net(let name, let url): model.probe(net: name, in: url)
        case .group(let name, let url): model.probe(group: name, in: url)
        case .nets(let names, let name, let url): model.probe(nets: names, named: name, in: url)
        case .highlight(let names, let board): model.highlight(nets: names, onPCB: board)
        }
    }

    private func requestUses(_ load: NavigatorRow.Load?) {
        if case .uses(let tabs, let item, let kind, let file)? = load { for tab in tabs { model.catalogs[tab]?.requestUsers(of: item, kind: kind, file: file) } }
    }

    /// The loads a row's group needs while it is open (R1): the view starts them, the builder only reads their results.
    @ViewBuilder private func loading(_ content: some View, _ row: NavigatorRow) -> some View {
        let open = row.disclosure.map(shell.navigator.isOpen) ?? false
        switch row.load {
        case .catalog(let tab)?: content.task(id: open) { model.catalogs[tab]?.navigatorGroup(.catalog, open: open) }
        case .table(let tab, let table)?:
            content.task(id: [open ? 1 : 0, model.catalogs[tab]?.listingGeneration ?? 0]) { model.catalogs[tab]?.navigatorGroup(.table(table), open: open) }
        case .uses(let tabs, let item, _, _)? where row.style == .progress:
            // Showing an item loads its users from the open catalogs (once each, off the main actor); a failed scan waits for Retry.
            content.task(id: [item] + tabs.map { model.catalogs[$0].map { "\(ObjectIdentifier($0)) \($0.listingGeneration)" } ?? "" }) { requestUses(row.load) }
        default: content
        }
    }

    /// A context-menu entry: a title with its action, or a divider.
    private struct MenuItem: Identifiable {
        var id: String { title }
        let title: String
        var symbol: String? = nil, role: ButtonRole? = nil, disabled = false, divider = false
        let action: () -> Void
    }

    /// The rows with a context menu (`contextMenu`'s builder is not escaping: `menuItems` runs on every body pass of a visible row, so keep it cheap): project, catalog and template (Close), free document,
    /// reference, sheet, library item, probed net.
    private func hasMenu(_ row: NavigatorRow) -> Bool {
        switch row.id {
        case .project, .freeDocument, .reference, .sheet, .child(.libraryItem): true
        case .group(let key): schematicsGroup(key) != nil
        case .document(let tab): model.catalogs[tab] != nil || model.templates[tab] != nil
        case .net: if case .highlight? = row.probe { false } else { row.probe != nil }
        default: false
        }
    }

    @ViewBuilder private func withMenu(_ content: some View, _ row: NavigatorRow) -> some View {
        if hasMenu(row) {
            content.contextMenu {
                ForEach(menuItems(row)) { item in
                    if item.divider { Divider() }
                    else if let symbol = item.symbol { Button(item.title, systemImage: symbol, role: item.role, action: item.action).disabled(item.disabled) }
                    else { Button(item.title, role: item.role, action: item.action).disabled(item.disabled) }
                }
            }
        } else {
            content
        }
    }

    private func menuItems(_ row: NavigatorRow) -> [MenuItem] {
        var items: [MenuItem] = library(of: row).map { library in
            [MenuItem(title: "Add Item…", disabled: isLocked(library)) { addItem(to: library) },
             MenuItem(title: "Paste Item", disabled: !library.canPasteLibraryItem) { Task { await library.pasteLibraryItem() } }]
        } ?? []
        switch row.id {
        case .project(let url) where model.projects.first(where: { $0.url == url })?.isLibraryPackage == true:
            // A LibPkg: membership and Compile Integrated Library; no properties, variants or ECOs.
            items = [MenuItem(title: "Compile Integrated Library", disabled: !model.acceptsDocumentActions || model.isLoading) { Task { await model.compileIntegratedLibrary(url) } },
                     MenuItem(title: "-", divider: true) {},
                     MenuItem(title: "Close Project", disabled: !model.acceptsDocumentActions || model.preparingClose || model.isLoading) { Task { await model.closeProject(url) } },
                     MenuItem(title: "Add Existing to Project…") { chooseFile(); filePicker.addingToProject = url },
                     MenuItem(title: "Grant Project Save Folder…", disabled: model.isLoading) { chooseFile(); filePicker.projectSaveTarget = url }]
        case .project(let url):
            items = [MenuItem(title: "Project Properties…") { model.showProjectProperties(url) },
                     MenuItem(title: "Close Project", disabled: !model.acceptsDocumentActions || model.preparingClose || model.isLoading) { Task { await model.closeProject(url) } },
                     MenuItem(title: "Add Existing to Project…") { chooseFile(); filePicker.addingToProject = url },
                     MenuItem(title: "Grant Project Save Folder…", disabled: model.isLoading) { chooseFile(); filePicker.projectSaveTarget = url }]
            // The Design menu's Update PCB Document entries, for this project's boards (one disabled entry without a board).
            let context = commandContext
            items += [MenuItem(title: "-", divider: true) {}] + EditorCommand.design(boards: model.ecoBoards(of: url), importing: nil, project: nil).map { command in
                MenuItem(title: command.title, disabled: !command.isEnabled(context)) { command.run(context) }
            }
        case .document(let tab) where model.catalogs[tab] != nil:
            // The model's close: a DbLib refuses it during a project load, with its message.
            items = [MenuItem(title: "Close Library") { model.closeTab(tab) }]
        case .document(let tab) where model.templates[tab] != nil:
            items = [MenuItem(title: "Close Template") { model.closeTab(tab) }]
        case .freeDocument:
            if let tab = (row.selection ?? row.opens)?.tab { items.append(MenuItem(title: "Close Document") { model.closeTab(tab) }) }
        case .reference(let url, _), .sheet(let url, _):
            if let reference = reference(of: row) {
                if let name = model.sheetRenameProposal(section: reference.section, in: url) {
                    items.append(MenuItem(title: "Rename…", disabled: model.isLoading) { sheetRename = SheetRenameRequest(project: url, section: reference.section, name: name) })
                }
                items.append(MenuItem(title: "Remove from Project", disabled: model.isLoading) { Task { await model.changeProject(url, removing: reference.section) } })
            } else if case .sheet = row.id {
                // The file is not a project document: a parent's sheet symbol still names it. Adding it resolves the row.
                items.append(MenuItem(title: "Add Existing to Project…") { chooseFile(); filePicker.addingToProject = url })
            }
        case .child(.libraryItem(let tab, let id)):
            guard let library = model.libraryViewers[tab] else { break }
            // The builder's badge is the item's issue.
            let issue = row.badge != nil
            items = [MenuItem(title: "Copy Item", disabled: issue) { model.show(id, of: tab); Task { await library.copyLibraryItem() } },
                     MenuItem(title: "Duplicate Item", disabled: !library.canEdit || issue) { model.show(id, of: tab); Task { await library.duplicateLibraryItem() } },
                     MenuItem(title: "Paste Item", disabled: !library.canPasteLibraryItem) { Task { await library.pasteLibraryItem() } },
                     MenuItem(title: "-", divider: true) {},
                     MenuItem(title: "Rename…") { model.show(id, of: tab); itemName = row.title; itemPrompt = .init(library: library, adding: false) },
                     MenuItem(title: "Delete…", role: .destructive) { model.show(id, of: tab); deletingItem = library }]
        case .net:
            if let probe = row.probe { items = [MenuItem(title: "Probe Net", symbol: "scope") { self.probe(probe) }] }
        case .group(let key):
            // A project's Schematics group: New Schematic Sheet into that project (B1820), whichever project is in front.
            if let project = schematicsGroup(key) { items = [MenuItem(title: "Add Schematic…", disabled: model.isLoading) { newSheet(into: project) }] }
        default: break
        }
        return items
    }

    /// The board project whose Schematics group row has this expansion key (`NavigatorRows.projectTree`).
    private func schematicsGroup(_ key: String) -> URL? {
        model.projects.first { $0.isBoardProject && key == $0.url.path + ShellPresentation.DocumentKind.schematics.rawValue }?.url
    }

    private func isLocked(_ library: LibraryViewer) -> Bool { library.isLoading || library.reservedClose || library.isMutating }
    private func addItem(to library: LibraryViewer) { model.open(library.tab); itemName = ""; itemPrompt = .init(library: library, adding: true) }

    /// An open library tab's + (Add Item…) on its navigator row; the row's context menu offers it too.
    private func addButton(_ library: LibraryViewer) -> some View {
        Button("Add Item…", systemImage: "plus") { addItem(to: library) }
            .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(isLocked(library))
            .accessibilityValue(library.items.count == 1 ? "1 item" : "\(library.items.count) items").accessibilityIdentifier("library-add-item")
    }

    private func chooseFile() { filePicker.cancel(); model.accessTarget = nil; filePicker.choosingFile = true }
    /// The joined project's folder goes straight to the name; the picker asks without one, or for write access to it.
    private func newSheet(into project: URL? = nil) {
        model.sheetTarget = project
        if let folder = model.newSheetFolder { nameSheet(in: folder) } else { chooseFile(); filePicker.choosingSheetFolder = true }
    }
    private func nameSheet(in folder: URL) {
        newProjectFolder = folder; newProjectName = "Untitled"
        newSheetSize = EditorSettings.store.string(forKey: EditorSettings.sheetSizeKey).flatMap(SchematicSheetSize.init(rawValue:)) ?? .a4
        namingSheet = true
    }
    private func cancelFileImport() {
        if let tab = filePicker.outputFolderTarget, let job = model.outputs[tab] { job.pendingRun = nil; job.accessFolder = nil }
        filePicker.cancel(); model.accessTarget = nil; model.choosingAccess = false; model.cancelSaveAccess()
    }
    private func chooseCatalogFolder() { chooseFile(); filePicker.catalogAccessTarget = model.selectedTab; filePicker.importedCatalogTarget = model.selectedTab }

    private func chooseCatalogSaveFolder() {
        chooseFile(); filePicker.catalogAccessTarget = model.selectedTab; filePicker.importedCatalogTarget = model.selectedTab
        filePicker.importedCatalogSaveFolder = true
    }
    private var projectModal: Binding<ProjectModal?> {
        Binding(get: { model.projectCreation.map(ProjectModal.creation) ?? model.templateChooser.map(ProjectModal.chooser) },
                set: { if $0 == nil { if model.projectCreation != nil { model.endProjectCreation() } else { model.templateChooser = nil } } })
    }
    @ViewBuilder private func projectModalContent(_ modal: ProjectModal) -> some View {
        switch modal {
        case .chooser(let chooser): TemplateChooserSheet(chooser: chooser, model: model)
        case .creation(let creation): ProjectCreationDialog(creation: creation, model: model)
        }
    }
    private var commandContext: CommandContext {
        var context = CommandContext(model: model, open: chooseFile, newSheet: { newSheet() }, newProject: { Task { await model.beginNewProject() } },
                                    duplicateTemplate: { chooseFile(); filePicker.duplicatingTemplate = model.selectedTab }, newOutputJob: { target in chooseFile(); filePicker.creatingOutputJobFor = target }, newLibrary: { kind in chooseFile(); filePicker.choosingLibraryKind = kind }, image: {
            if let editor = CommandContext(model: model).editor { imageRequest = ImagePlacementRequest(editor: editor) }
        }, settings: { showLibrarySettings() }, about: { showingLicences = true }, place: {
            // The canvas takes the keyboard so the next letter picks an item, even from a focused text field.
            if keys.isOpen { keys.close() } else { CommandContext(model: model).controls?.keyboardRequest += 1; keys.open("Place") }
        }, pcbProperties: { pcbProperties = CommandContext(model: model).pcbPropertiesRequest },
                                    shell: shell)
        context.extractSources = { chooseFile(); filePicker.extractingSources = model.selectedTab }
        #if os(iOS)
        if let windowScene {
            context.closeWindow = { UIApplication.shared.requestSceneSessionDestruction(windowScene.session, options: nil) }
        }
        #endif
        return context
    }
    /// The commands the active tab shows, in table order.
    private var tabCommands: [EditorCommand] {
        let context = commandContext
        return EditorCommand.all.filter { $0.isAvailable(context) }
    }
    var gridCommand: EditorCommand? { tabCommands.first { $0.id == "gridEditor" } }
    /// `tabCommands` with Design when the key or popup can reach it (D, the Design popup): built per tab, it reads the boards' headers.
    private func keyCommands(design: Bool) -> [EditorCommand] { design ? tabCommands + EditorCommand.design(commandContext) : tabCommands }

    /// A canvas key without a modifier: the letter popup's state machine, then the command it names.
    private func canvasKey(_ key: String, at point: CGPoint?) -> Bool {
        let span = Perf.begin("shell.key"); defer { span.end() }
        FrameSpan.begin("key.frame")
        let context = commandContext
        let (consumed, command) = keys.press(key, keyCommands(design: key == "D" || keys.menu == EditorCommand.Section.design.menu), at: point) { $0.isEnabled(context) }
        command?.run(context)
        return consumed
    }

    private func letterPopup(_ menu: String) -> LetterPopup {
        let context = commandContext
        var submenus: Set<String> = []
        // A submenu is one item at its first command's place (its letter opens it), its commands in its own popup beside it.
        return LetterPopup(title: menu, items: keyCommands(design: menu == EditorCommand.Section.design.menu).filter { $0.popup == menu || $0.section.menu == menu && $0.submenu != nil }.compactMap { command in
            if command.popup != menu, let sub = command.submenu {
                guard submenus.insert(sub).inserted else { return nil }
                return .init(id: "submenu." + sub, letter: command.submenuLetter, title: sub, icon: command.icon, isOn: false, enabled: true, submenu: true,
                             opened: keys.parent == menu && keys.menu == sub) { keys.openSubmenu(sub) }
            }
            return .init(id: command.id, letter: command.accelerator, title: command.title, icon: command.icon, isOn: command.isOn?(context) == true,
                         enabled: command.isEnabled(context)) {
                keys.close(); command.run(context)
            }
        }, anchor: keys.anchor)
    }

    private var hasDocument: Bool { !model.tabs.isEmpty }

    private static let rowHeight: CGFloat = 22
    static func groupSymbol(_ title: String) -> String { ShellPresentation.groupSymbol(title) }

    typealias DocumentKind = ShellPresentation.DocumentKind

    @ViewBuilder private var mainArea: some View {
        if let template = model.selectedTab.flatMap({ model.templates[$0] }) {
            ProjectTemplateBrowser(model: template, open: { url in Task { await model.openFile(url) } },
                                   duplicate: { chooseFile(); filePicker.duplicatingTemplate = model.selectedTab },
                                   stackPage: $shell.stackPage, stackCutaway: $stackCutaway)
        } else if let catalog = activeCatalog {
            CatalogBrowser(model: catalog, grantFolder: chooseCatalogFolder, grantSaveFolder: chooseCatalogSaveFolder, configureLibrary: {
                Task {
                    do {
                        let entry = try await model.librarySettings.configure(catalog.pickedURL)
                        model.librarySettings.selection = entry.id
                    } catch { model.error = String(describing: error) }
                    showLibrarySettings(.libraries)
                }
            },editOriginalLibrary: { entry in Task { await model.editOriginalLibrary(entry) } })
            .environment(\.duplicateLibraryItem) { entry, name, description, target, access, reveal in
                try await model.duplicateLibraryItem(entry, named: name, description: description, into: target, access: access, reveal: reveal)
            }
            .environment(\.editLibraryItem) { entry in Task { await model.editOriginalLibrary(entry) } }
        } else if let tab = model.selectedTab, tab.kind == .variants, let project = model.projects.first(where: { $0.url == tab.project }) {
            VariantEditor(project: project, model: model, selectVariant: { model.selectVariant($0, of: project.url) }, state: Binding(get: { model.variantViewStates[project.url] ?? .init() },
                    set: { model.variantViewStates[project.url] = $0 }))
        } else if let tab = model.selectedTab, tab.kind == .stackup, let state = model.stackups[tab] {
            StackupEditor(state: state, page: $shell.stackPage, selection: stackSelection,
                          profile: Binding { model.stackupProfileIndex(tab) } set: { model.selectStackupProfile($0, in: tab) },
                          editor: model.pcbConstraints(for: tab), cutawayMode: $stackCutaway).id(tab)
        } else if let tab = model.selectedTab, tab.kind == .rules, let state = model.rules[tab] {
            ConstraintManager(state: state, selection: $shell.constraints,
                              editor: model.pcbConstraints(for: tab)).id(tab)
        } else if let tab = model.selectedTab, tab.kind == .bom, let state = model.boms[tab] {
            let project = model.projects.first { $0.url == tab.project }
            BomEditor(state: state, partsLoaded: project?.variantMatrix != nil, standalone: project?.isDocument == true, compileFailure: project?.compileFailure, selection: Binding(get: { bomSelection.ids }, set: { bomSelection.ids = $0 }), document: URL(filePath: tab.path), view: model.bomView,
                      makeEditModel: { model.bomEditModel(for: tab) },
                      perform: project?.isDocument == true ? nil : { model.revealBOM($0, in: tab, action: $1) }).id(tab)
        } else if let tab = model.selectedTab, tab.kind == .outjob, let state = model.outputInspections[tab] {
            OutJobInspection(state: state).id(tab)
        } else if let tab = model.selectedTab, tab.kind == .outjob, let job = model.outputs[tab] {
            let project = model.projects.first { $0.url == tab.project }
            OutJobEditor(model: job, variants: project?.variants ?? [],
                         ercErrors: project?.compiled.map { $0.violations.count { $0.severity != .warning } }).id(tab)
        } else if let tab = model.selectedTab, let viewer = model.viewers[tab] {
            DocumentCanvas(scene: viewer.scene, revision: viewer.revision, controls: viewer.controls, error: viewer.error,
                           progress: nil, opensEmpty: true)
                .modifier(EditorCanvasShell(viewer: viewer, model: model))
                .id(tab)
        } else if let tab = model.selectedTab, let library = model.libraryViewers[tab] {
            LibraryView(viewer: library).id(tab)
        } else if let tab = model.selectedTab, let pcb = model.pcbViewers[tab] {
            // drc-view: the Rule Violations sidebar at the 2D canvas's leading edge (the layer rail stays on the canvas).
            HStack(spacing: 0) {
            if pcb.showsViolations, !pcb.showing3D { RuleViolationsSidebar(pcb: pcb); Divider() }
            Group {
                if pcb.showing3D {
                    Board3DPane(build: pcb.board3D, hiddenLayers: pcb.controls.hiddenLayers, net: pcb.net3D, hiddenBodies: pcb.hiddenBodies3D, flipped: Bindable(pcb.controls).flipped)
                    // Lives as long as the 3D view, so the build keeps populating after the bare board appears;
                    // restarts once when the board finishes loading.
                    // A reload toggles isLoading; a fast one may do so between two updates, so the board revision is part of
                    // the identity too (a new board clears the 3D scene and must restart the build).
                        .task(id: [pcb.isLoading ? 1 : 0, pcb.revision]) { await pcb.build3D() }
                } else {
                    // A new version replaces the board in place, without a progress overlay.
                    DocumentCanvas(scene: pcb.board?.scene, revision: pcb.revision, controls: pcb.controls, error: pcb.error,
                                   progress: nil, opensEmpty: true)
                }
            }
            .overlay(alignment: .top) {
                if !pcb.ruleHighlight.isEmpty || !pcb.controls.violationMarkers.isEmpty, let shown = model.pcbConstraints(for: tab)?.shownRule {
                    RuleShowBar(shown: shown, marked: pcb.controls.violationMarkers.count, back: {
                        if shown.stack { model.clearRuleMatches(on: tab); model.open(DocumentTab(stackupOf: tab)) } else { model.backToRule(from: tab) }
                    }, clear: { model.clearRuleMatches(on: tab) })
                    .clearOfRail()
                }
            }
            .layerRail(pcb.panelLayers, name: pcb.name(of:), controls: pcb.controls, opacity: !pcb.showing3D, fileSets: pcb.layerSets)
            }
            .sheet(isPresented: Bindable(pcb.editor).editingGrid) { GridEditor(viewer: pcb.editor, scope: Bindable(pcb.editor).snapScope) }
            // Tab with a placement tool: the footprint editor's properties modal on the tool's next object (its template).
            .sheet(item: Binding(get: { pcb.editor.draft }, set: { if $0 == nil { pcb.editor.cancelEditing() } })) { draft in
                LibraryEditBar(viewer: pcb.editor, draft: draft).id(draft.id).interactiveDismissDisabled()
            }
            // DF-1500: Edit > Paste Special… (⌥⌘V); Done floats the paste with the options chosen.
            .sheet(item: Binding(get: { pcb.editor.pasteSpecial }, set: { if $0 == nil { pcb.editor.cancelPasteSpecial() } })) { special in
                PasteSpecialSheet(editor: pcb.editor, options: special.options)
            }
            #if DEBUG
            // Screenshots: -exportView YES opens Export View once the board has loaded (3D waits for its camera).
            .task(id: pcb.isLoading) {
                guard !pcb.isLoading, pcb.board != nil, !openedViewExport, EditorSettings.store.bool(forKey: "exportView") else { return }
                // 3D: wait (at most 3 min) for the finished scene and the canvas camera, which -ortho3D sets.
                for _ in 0..<720 where pcb.showing3D && (pcb.board3D.finishedInput == nil || !pcb.board3D.cameraInitialized) { try? await Task.sleep(for: .milliseconds(250)) }
                openedViewExport = true; model.beginViewExport()
            }
            #endif
            .id(tab)
        } else if let summary = projectSummary {
            summary
        } else if model.isLoading {
            Color.clear
        } else {
            ScrollView { VStack {
                ContentUnavailableView {
                    Label("No Document Open", systemImage: "square.dashed")
                } description: {
                    Text("Open a project (.PrjPcb) or its folder, or a single document, to start.")
                    if let error = model.error {
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    }
                } actions: {
                    Button("Open…") { chooseFile() }.buttonStyle(.borderedProminent)
                }
                RecentDocumentsList(context: commandContext)
            } }
        }
    }

    var projectSummary: ProjectSummary? {
        guard model.selectedTab == nil, let project = model.activeProject else { return nil }
        return ProjectSummary(project: project, error: model.error, notice: model.notice, draft: model.parameterDraft(project.url))
    }

    /// The bottom bar: information at a glance, the view's frequent actions at its right end (Q13 placement rule).
    @ViewBuilder private var selectionBar: some View {
        let context = commandContext
        if let tab = model.selectedTab, tab.kind == .bom {
            BomSelectionBar(model: model, tab: tab, selection: bomSelection, context: context)
        } else if let tab = model.selectedTab, tab.kind == .outjob, let job = model.outputs[tab] {
            OutputsSelectionBar(model: job, context: context)
        } else if let template = model.selectedTab.flatMap({ model.templates[$0] }) {
            // A template page's selected item and its actions (`ProjectTemplateViewModel.selectionInfo`, `barCommands`).
            SelectionBar(info: template.selectionInfo, actions: EditorCommand.cluster(context), context: context)
        } else if let catalog = activeCatalog { CatalogSelectionBar(model: catalog, context: context) }
        else if let pcb = activePcb, !pcb.showing3D, let row = pcb.focusedRow {
            // drc-view: the focused rule violation's strip replaces the selection until Close.
            ViolationStrip(pcb: pcb, row: row, context: context)
        }
        else if let summary = projectSummary {
            ProjectSelectionBar(model: model, info: ObjectInfo(kind: "Project", title: summary.project.name), actions: EditorCommand.cluster(context), context: context)
        }
        else { boardSelectionBar(context) }
    }
    func boardSelectionBar(_ context: CommandContext) -> SelectionBar {
        let tab = model.selectedTab
        let info = activeViewer?.selectionInfo ?? activePcb?.selectionInfo ?? activeLibrary?.selectionInfo ?? variantInfo ?? stackInfo ?? ruleInfo
        return SelectionBar(info: info, onScreen: Set([tab?.file, tab?.name].compactMap { $0 }), actions: EditorCommand.cluster(context), context: context)
    }

    /// The selected Variants-tab row as a selection bar object.
    private var variantInfo: ObjectInfo? {
        guard let tab = model.selectedTab, tab.kind == .variants,
              let matrix = model.projects.first(where: { $0.url == tab.project })?.variantMatrix,
              let row = matrix.components.first(where: { $0.id == variantSelection }) else { return nil }
        return matrix.info(row)
    }

    /// The Layer Stack page's selection as a selection bar object (`CommandContext.stackInfo`: the strip's facts and the cluster
    /// in one bar).
    private var stackInfo: ObjectInfo? { commandContext.stackInfo }

    /// The Constraint Manager's selected cell (By Object) or rule (By Rule) as a selection bar object.
    private var ruleInfo: ObjectInfo? {
        guard let facts = constraintFacts else { return nil }
        return shell.constraints.page == .byObject ? shell.constraints.cell.flatMap(facts.0.info) : shell.constraints.rule.flatMap { facts.0.info(rule: $0) }
    }

    private var constraintFacts: (ConstraintFacts, ConstraintsContent, DocumentTab)? {
        guard let tab = model.selectedTab, tab.kind == .rules, case .success(let content)?? = model.rules[tab] else { return nil }
        return (ConstraintFacts(content: content, unit: EditorSettings.unit()), content, tab)
    }

    private var activeCatalog: CatalogViewModel? { model.selectedTab.flatMap { model.catalogs[$0] } }
    private var activeViewer: SheetViewer? { model.selectedTab.flatMap { model.viewers[$0] } }
    private var activePcb: PcbViewer? { model.selectedTab.flatMap { model.pcbViewers[$0] } }
    private var activeLibrary: LibraryViewer? { model.selectedTab.flatMap { model.libraryViewers[$0] } }
    private var activeOutputs: OutputsModel? { model.selectedTab.flatMap { model.outputs[$0] } }

    /// The active sheet's project and its simple ERC (editor-ux H5), live with each compile.
    private var sheetProject: BoardViewModel.OpenProject? { activeViewer.flatMap { v in model.projects.first { $0.url == v.tab.project } } }
    private var violations: [CompiledProject.Violation] { sheetProject?.compiled?.violations ?? [] }

    nonisolated static func listed(_ problems: [String]) -> [String] { ShellPresentation.listed(problems) }

    /// On a sheet its project's ERC findings first (a click shows the object, selected, on its sheet), then the tab's own problems.
    private var problemsList: some View {
        let problems = Self.listed(activeCatalog?.problems ?? activeViewer?.problems ?? activePcb?.problems ?? activeLibrary?.problems ?? [])
        let project = sheetProject, compiled = project?.compiled
        return ScrollViewReader { proxy in List {
            ForEach([CompiledProject.Violation.Severity.fatal, .error, .warning], id: \.self) { severity in
                let group = violations.filter { $0.severity == severity }
                if !group.isEmpty { Section(severity.rawValue.capitalized) {
            ForEach(Array(group.enumerated()), id: \.offset) { _, v in
                Button { showingProblems = false; if let project { model.reveal(v, in: project.url) } } label: {
                    HStack {
                        Label(v.message, systemImage: v.severity == .warning ? "exclamationmark.triangle" : "xmark.octagon").font(.callout)
                            .accessibilityLabel("\(v.severity.rawValue.capitalized): \(v.message)")
                        Spacer(minLength: 8)
                        Text(compiled?.instances[v.instance].sheet ?? "").font(.caption).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
                } }
            }
            // IDs apart from the findings' offsets: rows sharing an ID in one List may be drawn as copies of one another.
            ForEach(problems, id: \.self) { Text($0).font(.callout).textSelection(.enabled) }
        }
        .frame(minWidth: 360, minHeight: 300)
        #if DEBUG
        // Screenshots: -problemsScroll YES scrolls to the tab's own problems, under the findings (I6).
        .task { if EditorSettings.store.bool(forKey: "problemsScroll"), let first = problems.first { try? await Task.sleep(for: .seconds(1)); proxy.scrollTo(first, anchor: .top) } }
        #endif
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        let _ = Perf.event("shell.toolbar")
        let commands = tabCommands
        let gridCommand = commands.first { $0.id == "gridEditor" }
        #if os(iOS)
        // ponytail: iPadOS 18 has no touch menu bar (iPadOS 26 does); one menu from the same table until the target is 26.
        if !ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 0, patchVersion: 0)) || Self.debugTouchMenu {
            ToolbarItem(placement: .primaryAction) {
                Menu("Commands", systemImage: "ellipsis.circle") {
                    let context = commandContext
                    CommandItems(context: context, section: .open)
                    CommandItems(context: context, section: .file)
                    Divider()
                    Menu("Edit") { CommandItems(context: context, section: .edit) }
                    CommandItems(context: context, section: .view)
                    Divider()
                    CommandItems(context: context, section: .design)
                    Divider()
                    CommandItems(context: context, section: .tools)
                    Divider()
                    Button("Settings…") { showLibrarySettings() }
                    Button("About Swiftium") { showingLicences = true }
                }.accessibilityIdentifier("touch-commands")
            }
        }
        #endif
        #if os(macOS)
        // iPad: the canvas capsule has Place.
        if let place = commands.first(where: { $0.id == "placeMenu" }) {
            ToolbarItem {
                Button(place.title, icon: "sw.place") { place.run(commandContext) }.help("Place an object (P)").accessibilityIdentifier("place-menu")
            }
        }
        #endif
        // Settings and view of the document (Q13 placement rule): grid, units, the symbol's display mode, the selection filter.
        if let grid = gridCommand {
            ToolbarItem { Button("Grid and Snap", icon: "sw.grid-snap") { grid.run(commandContext) }.help("Grid and Snap (⌘G)").accessibilityIdentifier("grid-settings") }
        }
        if commandContext.editor is BoardEditController {
            // A board's edit bar (batch B): Undo and Redo of its one editing session; Grid and Snap above (DF-810), no placement.
            let context = commandContext
            ToolbarItem {
                ControlGroup {
                    ForEach(["undo", "redo"], id: \.self) { id in
                        if let command = commands.first(where: { $0.id == id }) {
                            Button { EditorCommand.capsuleRun(command, context) } label: { Label(command.title, icon: command.icon ?? "square.dashed") }
                                .disabled(!EditorCommand.capsuleEnabled(command, context)).help(command.title).accessibilityIdentifier("board-\(id)")
                        }
                    }
                }
            }
        } else if let editor = commandContext.editor {
            ToolbarItem {
                Picker("Units", selection: Binding { editor.unit } set: { editor.unit = $0 }) { ForEach(LengthUnit.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).fixedSize().help("Units (Q)").accessibilityIdentifier("units")
            }
            if let library = editor as? LibraryViewer, library.isSchematic, library.modeCount > 1 {
                groupGap
                ToolbarItem {
                    Picker("Display Mode", selection: Bindable(library).displayMode) { ForEach(0..<library.modeCount, id: \.self) { Text(LibraryViewer.modeName($0)).tag($0) } }
                        .pickerStyle(.menu).fixedSize().help("Display Mode").accessibilityIdentifier("display-mode")
                }
            }
            groupGap
            ToolbarItem { SelectionFilterButton(viewer: editor) }
        }
        // A board with 3D data, or a footprint library (editor-ux F13).
        if let view3D = commandContext.view3D {
            if gridCommand != nil || commandContext.editor != nil { groupGap }
            ToolbarItem {
                Picker("View", selection: Binding { view3D } set: { commandContext.setView3D($0) }) {
                    Text("2D").tag(false)
                    Text("3D").tag(true)
                }
                .pickerStyle(.segmented).fixedSize()
                .help("2D or 3D view (2, 3)")
            }
            // A shown 3D view (PCB or footprint), beside Flip Board: the Orthographic Top View command.
            if view3D, let ortho = commands.first(where: { $0.id == "ortho3D" }) {
                ToolbarItem {
                    Toggle(isOn: Binding { ortho.isOn?(commandContext) == true } set: { _ in ortho.run(commandContext) }) { Label(ortho.title, icon: ortho.icon ?? "sw.3d-view") }
                        .disabled(!ortho.isEnabled(commandContext)).help("Orthographic Top View: look straight at the side shown, without perspective").accessibilityIdentifier("pcb-ortho3D")
                }
            }
        }
        // A PCB tab's side, beside 2D/3D and in both: the Flip Board command (V B).
        if commandContext.pcb != nil, let flip = commands.first(where: { $0.id == "flip" }) {
            ToolbarItem {
                Toggle(isOn: Binding { flip.isOn?(commandContext) == true } set: { _ in flip.run(commandContext) }) { Label("Flip Board", icon: flip.icon ?? "sw.flip") }
                    .disabled(!flip.isEnabled(commandContext)).help("Flip Board: view the board from the other side (V B)").accessibilityIdentifier("pcb-flip")
            }
        }
        // A catalog's record actions and history (the catalog.* commands, shared Undo and Redo; edits commit at once, no Save).
        // An IntLib tab keeps only the component page's Back (no record actions, no history).
        if let catalog = commandContext.catalog, catalog.summary != nil {
            if !catalog.isIntegrated, gridCommand != nil || commandContext.editor != nil || commandContext.view3D != nil || commandContext.pcb != nil { groupGap }
            let context = commandContext
            // The component pages' Back (6a, 6b), at the leading edge.
            if let back = commands.first(where: { $0.id == "component.back" }) {
                ToolbarItem(placement: .navigation) {
                    Button { back.run(context) } label: { Label("Back", icon: back.icon ?? "chevron.backward") }
                        .disabled(!back.isEnabled(context)).help("Back to Records (Cmd-[ or Esc)").accessibilityIdentifier("component-back")
                }
            }
            if !catalog.isIntegrated {
                ToolbarItem {
                    ControlGroup {
                        ForEach(["undo", "redo"], id: \.self) { id in
                            if let command = EditorCommand.all.first(where: { $0.id == id }) {
                                Button { command.run(context) } label: { Label(command.title, icon: command.icon ?? "square.dashed") }
                                    .disabled(!command.isEnabled(context)).help(command.title).accessibilityIdentifier("catalog-\(id)")
                            }
                        }
                    }
                }
            }
        }
        // A project template's Check, Duplicate and Create Project (the template.* commands) and Share (the folder).
        if commandContext.template != nil {
            let context = commandContext
            ToolbarItem {
                ControlGroup {
                    ForEach(["template.check", "template.duplicate", "template.create-project"], id: \.self) { id in
                        if let command = commands.first(where: { $0.id == id }) {
                            Button { command.run(context) } label: { Label(command.title, icon: command.icon ?? "square.dashed") }
                                .disabled(!command.isEnabled(context)).help(command.title).accessibilityIdentifier(id.replacingOccurrences(of: ".", with: "-"))
                        }
                    }
                }
            }
            if let template = model.selectedTab.flatMap({ model.templates[$0] }) {
                ToolbarItem {
                    ShareLink(item: template.pickedURL) { Label("Share", systemImage: "square.and.arrow.up") }
                        .help("Share").accessibilityIdentifier("template-share")
                }
            }
            if hasTabViews { groupGap }
        }
        Group { dbLibItems; tabViews }
        if case let count = Self.listed(activeViewer?.problems ?? activePcb?.problems ?? activeLibrary?.problems ?? []).count + violations.count, count > 0 {
            if gridCommand != nil || commandContext.editor != nil || commandContext.view3D != nil || commandContext.pcb != nil || hasTabViews { groupGap }
            ToolbarItem {
                Button("Problems (\(count))", systemImage: "exclamationmark.triangle") { showingProblems = true }
                    .labelStyle(.titleAndIcon)
                    #if os(macOS)
                    .popover(isPresented: $showingProblems) { problemsList }
                    #endif
            }
        }
        // An Outputs tab's job controls, last like 2D/3D: Structure, Inspect, Generate All / Stop, Check Before Generating.
        if let outputs = activeOutputs, outputs.job?.groups.count == 1 {
            if outputs.authoringIssue == nil {
                ToolbarItem {
                    Button("Edit Output Job Structure…", icon: "slider.horizontal.3") { outputs.modal = .structure }
                        .disabled(outputs.busy).help("Edit Output Job Structure…").accessibilityIdentifier("outputs-structure")
                }
            }
            ToolbarItem {
                Button("Inspect Native Records…", icon: "info.circle") { outputs.modal = .inspection }
                    .help("Inspect Native Records…").accessibilityIdentifier("outputs-inspect")
            }
            ToolbarItem {
                if outputs.running {
                    Button("Stop Generating", systemImage: "stop.fill") { outputs.cancelRun() }.help("Stop Generating").accessibilityIdentifier("outputs-stop")
                } else {
                    Button("Generate All", icon: "sw.run-output-job") { outputs.generate() }
                        .disabled(outputs.generatable.isEmpty || outputs.busy).help("Generate All (⌘R)").accessibilityIdentifier("outputs-generate-all")
                }
            }
            ToolbarItem {
                Toggle(isOn: Bindable(outputs).showingChecklist) { Label("Check Before Generating", icon: "sw.validate") }
                    .help("Check Before Generating").accessibilityIdentifier("outputs-checklist")
            }
        }
    }
    @ToolbarContentBuilder private var dbLibItems: some ToolbarContent {
        // A non-integrated catalog's DbLib actions and Folder Access, also while unbound (no summary yet).
        if let catalog = commandContext.catalog, !catalog.isIntegrated {
            let canSave = catalog.summary != nil || catalog.dbLibEditor != nil
            if catalog.isDbLib {
                if catalog.summary == nil, gridCommand != nil || commandContext.editor != nil || commandContext.view3D != nil || commandContext.pcb != nil { groupGap }
                ToolbarItem { DbLibHomeActions(model: catalog, grantFolder: chooseCatalogFolder) }
            }
            if canSave {
                if catalog.isDbLib { groupGap }
                ToolbarItem {
                    Menu {
                        Button("Grant Save Folder…", action: chooseCatalogSaveFolder).accessibilityIdentifier("dblib-grant-folder")
                        if catalog.summary != nil {
                            Button(catalog.libraryRoot == nil ? "Grant Library Folder…" : "Change Library Folder…", action: chooseCatalogFolder)
                        }
                    } label: { Label("Folder Access", systemImage: "folder") }
                        .help("Folder Access")
                }
            }
        }
    }
    /// The Variant Manager's variant commands, then the shared history and save (undo and redo follow the project's variant history).
    @ToolbarContentBuilder private var variantItems: some ToolbarContent {
        if let project = commandContext.variantsProject {
            let context = commandContext
            let history = model.variantHistory[project.url] ?? .init()
            let all = EditorCommand.all
            ToolbarItem {
                ControlGroup {
                    ForEach(["variant.new", "variant.rename", "variant.duplicate", "variant.delete"], id: \.self) { id in
                        if let command = all.first(where: { $0.id == id }) {
                            Button { command.run(context) } label: { Label(command.title, icon: command.icon ?? "square.dashed") }
                                .disabled(!command.isEnabled(context)).help(command.title).accessibilityIdentifier(id.replacingOccurrences(of: ".", with: "-"))
                        }
                    }
                }
            }
            groupGap
            ToolbarItem {
                ControlGroup {
                    ForEach(["undo", "redo", "save"], id: \.self) { id in
                        if let command = all.first(where: { $0.id == id }) {
                            let count = id == "undo" ? history.undoCount : history.redoCount
                            // As the capsule's: the buttons act on the history they show; a focused field's own undo stays with the menus and Cmd-Z.
                            Button {
                                if id == "save" { command.run(context) } else { Task { await model.editVariant(nil, project: project.url, history: id == "redo") } }
                            } label: { Label(command.title, icon: command.icon ?? "square.dashed") }
                                .disabled(model.isLoading || (id == "save" ? !command.isEnabled(context) : count == 0))
                                .help(command.title).accessibilityIdentifier("variants-\(id)")
                        }
                    }
                }
            }
        }
    }
    /// A Layer Stack's, Constraint Manager's or BOM's views, where 2D/3D is (Q13): page tabs and the BOM's columns (the filter is inline on the page).
    /// A template's Stackups, Vias and Rules pages show the same real views, so the same items.
    @ToolbarContentBuilder private var tabViews: some ToolbarContent {
        variantItems
        let stack = stackViews
        if stack.cutaway {
            if stack.page {
                ToolbarItem {
                    Picker("View", selection: $shell.stackPage) {
                        ForEach([(StackupEditor.Page.layers, "Layers", "square.3.layers.3d"), (.impedances, "Impedances", "waveform.path"), (.drills, "Drills", "circle.circle")], id: \.1) { page, name, symbol in
                            Image(systemName: symbol).accessibilityLabel(name).help(name).tag(page)
                        }
                    }
                    .pickerStyle(.segmented).fixedSize()
                    .help("Layers, Impedances or Drills").accessibilityIdentifier("stackup-page")
                }
                groupGap
            }
            ToolbarItem {
                Picker("Stack view", selection: $stackCutaway) {
                    ForEach([(StackupCutawayGeometry.Mode.iso, "3D", "cube"), (.section, "Section", "square.split.1x2"), (.scale, "1:1 true scale", "ruler")], id: \.1) { mode, name, symbol in
                        Image(systemName: symbol).accessibilityLabel(name).help(name).tag(mode)
                    }
                }
                .pickerStyle(.segmented).fixedSize()
                .help("Stack cut-away: 3D, Section or 1:1").accessibilityIdentifier("stack-cutaway-mode")
            }
        } else if let page = constraintsPage {
            ToolbarItem {
                Picker("View", selection: page) {
                    ForEach([(ConstraintsState.Page.byObject, "By Object", "square.stack.3d.up"), (.byRule, "By Rule", "list.bullet.rectangle")], id: \.1) { page, name, symbol in
                        Image(systemName: symbol).accessibilityLabel(name).help(name).tag(page)
                    }
                }
                .pickerStyle(.segmented).fixedSize()
                .help("By Object or By Rule").accessibilityIdentifier("constraints-page")
            }
        } else if let tab = model.selectedTab, tab.kind == .bom, case .success(let table)?? = model.boms[tab] {
            ToolbarItem { BomColumnsButton(offered: table.columns, document: URL(filePath: tab.path)) }
            #if os(iOS)
            ToolbarItem {
                let editing = model.bomView.editing
                Button(editing ? "Done" : "Select Rows", systemImage: "checkmark.circle") { model.bomView.editing = !editing }
                    .help("Select Rows").accessibilityIdentifier("bom-select-rows")
            }
            #endif
        }
    }
    /// Which Layer Stack toolbar items show: the page and cut-away pickers for a `.stackup` tab or a template's Stackups page on a
    /// readable file, the cut-away picker alone for a template's Vias page drawing its via.
    private var stackViews: (page: Bool, cutaway: Bool) {
        if let tab = model.selectedTab, tab.kind == .stackup, case .success?? = model.stackups[tab] { return (true, true) }
        guard let template = model.selectedTab.flatMap({ model.templates[$0] }) else { return (false, false) }
        if template.page == .stackups, template.stackupRows.first(where: { $0.index == template.stackupSelection })?.stack != nil { return (true, true) }
        return (false, template.page == .vias && template.viaDrawing.drawn != nil)
    }
    /// The By Object / By Rule page of a Design Rules tab, or of a template's Rules page on a readable file.
    private var constraintsPage: Binding<ConstraintsState.Page>? {
        if let tab = model.selectedTab, tab.kind == .rules, case .success?? = model.rules[tab] { return $shell.constraints.page }
        guard let template = model.selectedTab.flatMap({ model.templates[$0] }), template.page == .rules,
              let file = template.selectedRuleFile, file.error == nil else { return nil }
        return Binding { template.ruleConstraints.page } set: { template.ruleConstraints.page = $0 }
    }
    private var hasTabViews: Bool {
        if stackViews.cutaway || constraintsPage != nil { return true }
        guard let tab = model.selectedTab else { return false }
        switch tab.kind {
        case .bom: if case .success?? = model.boms[tab] { return true }
        case .variants: return true
        default: break
        }
        return false
    }
    /// Q13's fixed top-bar groups, [Place, Grid, Units] · [Display Mode] · [Selection Filter] · [2D/3D or a tab's views] · [Problems] · [Output Job], apart in
    /// every view (macOS and iPadOS 26 otherwise merge adjacent items into one capsule by what each view happens to show).
    @ToolbarContentBuilder private var groupGap: some ToolbarContent {
        if #available(macOS 26, iOS 26, *) { ToolbarSpacer(.fixed) }
    }
    #if DEBUG && os(iOS)
    /// Screenshots: -touchMenu YES shows the iPadOS 18 Commands menu on a newer simulator.
    private static let debugTouchMenu = EditorSettings.store.bool(forKey: "touchMenu")
    #elseif os(iOS)
    private static let debugTouchMenu = false
    #endif
    /// Settings, on `page` when given (else the Mac's last tab, the iPad's page list).
    private func showLibrarySettings(_ page: SettingsPage? = nil) {
        #if os(macOS)
        if let page { EditorSettings.store.set(page.rawValue, forKey: SettingsPage.key) }
        openSettings()
        #else
        settingsPath = page.map { [$0] } ?? []
        showingLibrarySettings = true
        #endif
    }

}

/// New Project's sheet content. One constant id: a switch replaces the content in the presented sheet.
private enum ProjectModal: Identifiable {
    case chooser(TemplateChooser), creation(ProjectCreation)
    var id: Int { 0 }
}

#if os(macOS)
/// The selected sidebar row draws accent background and white text whenever the window is key, whichever view holds the keyboard
/// (the canvas keeps first responder, so the native selection would be grey); grey only when another app is in front.
private struct NavigatorHighlight: ViewModifier {
    let selected: Bool
    @Environment(\.controlActiveState) private var active
    func body(content: Content) -> some View {
        let on = selected && active != .inactive
        content.foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            // hierarchical .secondary/.tertiary children and symbols adapt as in native selected rows
            .environment(\.backgroundProminence, on ? .increased : .standard)
            .listRowBackground(on ? RoundedRectangle(cornerRadius: 6).fill(Color.accentColor).padding(.horizontal, 6) : nil)
    }
}
#endif

private extension View {
    @ViewBuilder func navigatorHighlight(_ selected: Bool) -> some View {
        #if os(macOS)
        modifier(NavigatorHighlight(selected: selected))
        #else
        self
        #endif
    }

    /// Navigator density: short rows and tight insets, close to Xcode's navigator. The explicit inset replaces the sidebar's
    /// disclosure indentation, so each row states its tree depth (editor-ux Q2): project 0, groups 1, documents 2, their children 3+.
    func compactRow(depth: Int = 0) -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 8 + CGFloat(depth) * 14, bottom: 0, trailing: 8)).listRowSeparator(.hidden)
    }

    @ViewBuilder func identified(_ id: String?) -> some View {
        if let id { accessibilityIdentifier(id) } else { self }
    }

    /// A row tone's colour; `.normal` sets none, so a selected row keeps its highlight text colour.
    @ViewBuilder func toned(_ tone: NavigatorRow.Tone) -> some View {
        if tone == .normal { self } else { foregroundStyle(EditorShell.color(tone)) }
    }
}

/// A part of the shell built in its own body (DF-212): the observed state it reads invalidates this region, never
/// `EditorShell.body`. Its closure is new with each shell body, so the region is rebuilt whenever the shell is.
private struct ShellRegion<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

/// The shell's toolbar built in its own body (DF-212), like `ShellRegion`.
private struct ShellToolbar<Content: ToolbarContent>: ToolbarContent {
    @ToolbarContentBuilder let content: () -> Content
    var body: some ToolbarContent { content() }
}

/// The document loading strip: reads the state in its own body so a load invalidates only the strip, and overlays the bar so nothing below moves.
private struct ShellLoadingStrip: View {
    let model: BoardViewModel
    var body: some View {
        if let status = model.loadingStatus { StatusBar(progress: status).accessibilityIdentifier("loading-status") }
    }
}

/// The active project's bottom bar (no tab selected): the shell's cluster (built in the shell region, as every bar's; its
/// "Compiling…" follows `isCompiling`, start and end only), and a LibPkg's Compile Integrated Library progress, read in its own
/// body so a compile step redraws only the bar.
private struct ProjectSelectionBar: View {
    let model: BoardViewModel
    let info: ObjectInfo
    let actions: [EditorCommand]
    let context: CommandContext
    var body: some View {
        SelectionBar(info: info, actions: actions, context: context, progress: model.compileProgress)
    }
}

/// A DbLib / catalog tab's bottom status strip (owner 2026-11-15): the running work (supplier asks, the on-device model, a read) with a spinner,
/// and whether Apple Intelligence is in use. Reads the catalog in its own body, so progress invalidates only the strip.
private struct CatalogStatusStrip: View {
    let model: CatalogViewModel
    var body: some View {
        // An IntLib asks no supplier and no model: no Apple Intelligence state there.
        let ai = model.isIntegrated ? "" : SupplierModelSuggestions.unavailable == nil ? (SupplierModelSuggestions.enabled ? "Apple Intelligence on" : "Apple Intelligence off (Settings > Suppliers)") : "Apple Intelligence unavailable"
        StatusBar(trailing: ai, progress: model.activity).accessibilityIdentifier("catalog-status")
    }
}

/// The window (Mac) and navigation (iPad) title, which follows the active tab and its project: read here, not in the shell.
private struct ShellTitle: ViewModifier {
    let model: BoardViewModel
    func body(content: Content) -> some View { content.navigationTitle(model.windowTitle) }
}

/// The variant parameter and part picker sheets; while the active sheet's part Properties modal is open it presents these itself
/// (Q10 Variants tab). The active tab's draft is read here, not in the shell.
private struct ShellPickerSheets: ViewModifier {
    let model: BoardViewModel
    private var draftOpen: Bool { model.selectedTab.flatMap { model.viewers[$0] }?.draft != nil }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { draftOpen ? nil : model.variantParameters }, set: { model.variantParameters = $0 })) { request in
                VariantParameterDialog(request: request, model: model)
            }
            .sheet(item: Binding(get: { draftOpen ? nil : model.partPicker }, set: { model.partPicker = $0 }), onDismiss: {
                if let picker = model.partPicker { model.cancelPartPicker(picker) }
            }) { PartPickerView(picker: $0, model: model).interactiveDismissDisabled() }
    }
}

extension BoardViewModel {
    /// An open library, catalog, sheet, output job or board (its PCB, Layer Stack and Constraint Manager tabs) with unsaved changes.
    fileprivate func isEdited(_ tab: DocumentTab) -> Bool {
        libraryViewers[tab]?.editState?.dirty == true || catalogs[tab]?.dbLibState?.dirty == true || viewers[tab]?.edited == true || (tab.kind == .variants && variantHistory[tab.project]?.dirty == true) || outputs[tab]?.dirty == true
            || pcbConstraints(for: tab)?.dirty == true
    }
}

/// The project document tabs, their own view (DF-212): the tab list, the selected tab and their edit states are read here.
private struct ShellTabStrip: View {
    let model: BoardViewModel
    /// The tab chip under the pointer: an edited tab's dot turns into its close button (Mac).
    @State private var hoveredTab: DocumentTab?

    var body: some View {
        let _ = Perf.body("body.tabStrip")
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(model.tabs) { tab in
                    tabChip(tab, selected: model.selectedTab == tab, select: { model.selectedTab = tab }, close: { model.closeTab(tab) })
                }
            }
            .padding(.horizontal).padding(.vertical, 6)
        }
        .frame(minHeight: 40)
        .accessibilityIdentifier("document-tabs")
    }

    /// A document tab chip; an edited one shows the native dot in place of its close button until the pointer is over it.
    private func tabChip(_ tab: DocumentTab, selected: Bool, select: @escaping () -> Void, close: @escaping () -> Void) -> some View {
        let edited = model.isEdited(tab)
        return HStack(spacing: 6) {
            Button(action: select) {
                Label(tab.name, icon: tab.kind.symbol).lineLimit(1).fontWeight(selected ? .semibold : .regular)
            }
            .buttonStyle(.plain)
            Button(edited ? "Close \(tab.name), edited" : "Close \(tab.name)", systemImage: edited && hoveredTab != tab ? "circle.fill" : "xmark", action: close)
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                .imageScale(edited && hoveredTab != tab ? .small : .medium)
        }
        .onHover { if $0 { hoveredTab = tab } else if hoveredTab == tab { hoveredTab = nil } }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(selected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A document tab's 2D canvas with its loading and failure states. A new document gets a new canvas (the camera is retained);
/// a newer scene of the same document replaces the drawn one in place once its renderer is ready (editor-ux F7). `opensEmpty`
/// (document tabs): the canvas mounts at once, takes the keyboard once and adopts the first scene when it comes, so the open
/// draws once and then only the canvas changes. `keepsCanvas` (the template pages' preview): one canvas for every item, mounted
/// even with no scene; another document's scene replaces the drawn one in it once its renderer is built, then is fitted.
struct DocumentCanvas: View {
    let scene: PCBScene?
    let revision: Int
    let controls: CanvasControls
    let error: String?
    let progress: String?
    var opensEmpty = false
    var keepsCanvas = false
    @AppStorage("showFrameRate", store: EditorSettings.store) private var showFrameRate = false

    var body: some View {
        let _ = Perf.body("body.canvas")
        ZStack {
            if opensEmpty, scene != nil || error == nil {
                MetalBoardCanvas(scene: scene, controls: controls, revision: revision).id(controls.canvasMount(for: scene?.document))
            } else if keepsCanvas, scene != nil || error == nil {
                MetalBoardCanvas(scene: scene, controls: controls, revision: revision)
            } else if let scene {
                MetalBoardCanvas(scene: scene, controls: controls, revision: revision).id(scene.document)
            } else if let error {
                ContentUnavailableView {
                    Label("Cannot Open Document", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error).textSelection(.enabled)
                }
            }
            if let progress {
                ProgressView(progress)
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .overlay(alignment: .topLeading) {
            if showFrameRate, scene != nil { FrameRateHUD(stats: controls.frames).padding(8) }
        }
        .modifier(LetterPopupOverlay(shown: scene != nil))
        #if os(iOS)
        .overlay(alignment: .bottom) { if scene != nil { CommandCapsule().clearOfRail() } }
        #endif
        .overlay(alignment: .bottomLeading) {
            if let error = controls.error {
                Label("Canvas unavailable: \(error)", systemImage: "exclamationmark.triangle")
                    .font(.caption).lineLimit(2).padding(8).accessibilityIdentifier("render-error")
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8)).padding()
            }
        }
    }
}

/// The open letter popups over a 2D or 3D canvas (`shown`): the menu's top-left corner under the Mac pointer, an open submenu
/// beside it at its row (I6).
struct LetterPopupOverlay: ViewModifier {
    var shown = true
    @Environment(\.letterPopups) private var popups
    @Environment(\.canvasTrailingInset) private var inset
    @State private var sizes = [CGSize.zero, .zero]
    /// The open submenu's row top in its menu.
    @State private var row: CGFloat = 0
    func body(content: Content) -> some View {
        content.overlay {
            if shown, let menu = popups.first {
                GeometryReader { geometry in
                    // The rail is drawn above the canvas overlays: a popup stays left of it.
                    let canvas = CGSize(width: geometry.size.width - inset, height: geometry.size.height)
                    let center = DocumentCanvas.center(of: sizes[0], at: menu.anchor, in: canvas)
                    LetterPopupView(popup: menu) { row = $0 }
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { sizes[0] = $0 }
                        .position(center)
                    if popups.count > 1 {
                        LetterPopupView(popup: popups[1])
                            .onGeometryChange(for: CGSize.self) { $0.size } action: { sizes[1] = $0 }
                            .position(DocumentCanvas.cascade(sizes[1], beside: CGRect(x: center.x - sizes[0].width / 2, y: center.y - sizes[0].height / 2,
                                                                                     width: sizes[0].width, height: sizes[0].height), row: row, in: canvas))
                    }
                }
            }
        }
    }
}

#if os(iOS)
/// iPad: the floating Liquid Glass capsule at the bottom centre of the canvas, the touch counterpart of the menu bar's editing
/// commands (`EditorCommand.capsule`), run on the same window context.
struct CommandCapsule: View {
    @Environment(\.editorContext) private var context

    var body: some View {
        let _ = Perf.body("body.capsule")
        let commands = EditorCommand.capsule(context)
        if !commands.isEmpty {
            let bar = HStack(spacing: 2) {
                ForEach(commands) { command in
                    let on = command.isOn?(context) == true
                    Button { EditorCommand.capsuleRun(command, context) } label: {
                        SwiftiumIcon(command.icon ?? "questionmark").font(.title3).frame(width: 44, height: 44)
                            .background(on ? Color.accentColor.opacity(0.2) : .clear, in: Circle())
                    }
                    .buttonStyle(.plain).foregroundStyle(on ? Color.accentColor : .primary)
                    .disabled(!EditorCommand.capsuleEnabled(command, context))
                    .accessibilityLabel(command.title).accessibilityAddTraits(on ? .isSelected : []).accessibilityIdentifier("capsule-" + command.id)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            // A narrow window (Slide Over, a split view third) scrolls the capsule sideways instead of clipping its ends.
            ViewThatFits(in: .horizontal) {
                glass(bar)
                glass(ScrollView(.horizontal, showsIndicators: false) { bar }.scrollBounceBehavior(.basedOnSize).clipShape(.capsule)).padding(.horizontal, 8)
            }
            .padding(.bottom, 14)
            .accessibilityElement(children: .contain).accessibilityIdentifier("command-capsule")
        }
    }

    @ViewBuilder private func glass(_ content: some View) -> some View {
        if #available(iOS 26, *) { content.glassEffect(.regular.interactive(), in: .capsule) }
        else { content.background(.regularMaterial, in: Capsule()).shadow(radius: 8, y: 2) }
    }
}
#endif

/// Altium's letter popup: the menu's items, the accelerator letter underlined in the title (editor-ux F12, a Windows menu
/// mnemonic), or a badge after a title that lacks it; the next letter or a click runs one.
struct LetterPopupView: View {
    let popup: LetterPopup
    /// The top of the row whose submenu is open, in the popup.
    var openedRow: (CGFloat) -> Void = { _ in }

    /// The mnemonic: the letter's first occurrence in the title, any case; nil when the title lacks it (a badge shows it).
    static func mnemonic(_ title: String, _ letter: Character?) -> Range<String.Index>? {
        letter.flatMap { title.range(of: String($0), options: .caseInsensitive) }
    }
    private func title(_ item: LetterPopup.Item) -> Text {
        var text = AttributedString(item.title)
        if let letter = item.letter, let range = text.range(of: String(letter), options: .caseInsensitive) { text[range].underlineStyle = .single }
        return Text(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(popup.title).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 4)
            // Scrolls when taller than the canvas (a long list of grid presets).
            ViewThatFits(in: .vertical) { items; ScrollView { items } }
        }
        .font(.callout)
        .padding(4).frame(minWidth: 200).fixedSize(horizontal: true, vertical: false)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
        .shadow(radius: 8, y: 2)
        .coordinateSpace(.named("letter-popup"))
        .accessibilityElement(children: .contain).accessibilityIdentifier("letter-popup")
    }

    private var items: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(popup.items) { item in
                Button(action: item.run) {
                    HStack(spacing: 8) {
                        // Native menu state column: the checkmark leads the row of an item that is on.
                        Image(systemName: "checkmark").font(.caption.weight(.semibold)).opacity(item.isOn ? 1 : 0).accessibilityHidden(true)
                        Group { if let icon = item.icon { SwiftiumIcon(icon) } }.frame(width: 20)
                        title(item).lineLimit(1)
                        if let letter = item.letter, Self.mnemonic(item.title, letter) == nil {
                            Text(String(letter)).font(.caption.monospaced().weight(.semibold)).padding(.horizontal, 4)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 3))
                        }
                        Spacer(minLength: 0)
                        if item.submenu { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true) }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4).contentShape(Rectangle())
                    .background(item.opened ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain).disabled(!item.enabled)
                .onGeometryChange(for: CGFloat?.self) { item.opened ? $0.frame(in: .named("letter-popup")).minY : nil } action: { if let y = $0 { openedRow(y) } }
                .accessibilityLabel(item.letter.map { "\(item.title), \($0)" } ?? item.title).accessibilityAddTraits(item.isOn ? .isSelected : [])
            }
        }
    }
}

/// View > Show Frame Rate: fps over the last second, frame time and draw calls, refreshed twice a second from unobserved samples.
struct FrameRateHUD: View {
    let stats: FrameStats

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let s = stats.summary
            Text(String(format: "%3d fps\n%.1f ms avg · %.1f worst\n%d draws · %@", s.fps, s.average, s.worst, s.drawCalls, s.backend))
                .font(.caption2.monospaced()).foregroundStyle(.white)
                .padding(6).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
        }
        .allowsHitTesting(false)
        .accessibilityIdentifier("frame-rate")
    }
}

/// DF-1500: a board's Paste Special modal, plain Paste's defaults (pcb-editing "Board edit controller", paste).
private struct PasteSpecialSheet: View {
    let editor: BoardEditController
    @State var options: BoardEditController.PasteOptions
    var body: some View {
        ModalShell(icon: "doc.on.clipboard", subtitle: "PCB") { Text("Paste Special") } trailing: {} content: {
            Form {
                Toggle("Keep net names", isOn: $options.keepNets).accessibilityIdentifier("paste-special-keep-nets")
                Toggle("Duplicate designators", isOn: $options.duplicateDesignators).accessibilityIdentifier("paste-special-duplicate-designators")
                Toggle("Paste on current layer", isOn: $options.currentLayer).accessibilityIdentifier("paste-special-current-layer")
            }.formStyle(.grouped)
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { editor.cancelPasteSpecial() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Button("Done") { editor.pasteSpecial?.options = options; editor.donePasteSpecial() }
                .buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).accessibilityIdentifier("paste-special-done")
        }
        #if os(macOS)
        .frame(width: 330, height: 260)
        #endif
    }
}

private struct SheetRenameRequest: Identifiable {
    let id = UUID(), project: URL, section: String, name: String
}

/// Rename Sheet (B1819): a fresh view per request, so its field always starts at the sheet's current name (B1886).
private struct SheetRenamePrompt: View {
    @State var name: String
    let done: (String?) -> Void
    var body: some View {
        ModalShell(icon: "sw.schematic-sheet", subtitle: "File, project entry and sheet symbols") { Text("Rename Sheet") } trailing: {} content: {
            Form { TextField("Sheet name", text: $name) }.formStyle(.grouped)
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { done(nil) }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Button("Rename") { done(name) }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
        }.frame(minWidth: 360, minHeight: 200)
    }
}
