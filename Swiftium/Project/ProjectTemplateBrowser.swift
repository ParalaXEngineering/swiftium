import SwiftUI
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession

/// A project template tab's main area (start-page S1b, mockup ProjectTemplate): Home (check result, one card per resource
/// category; the template's summary and the Units menu are the window's selection bar) or one category's page, chosen in the navigator. Include flags
/// and default stars are indicators only here; the Stackups page (S3) is `ProjectTemplateStackupsPage`, the Rules page (S5)
/// `ProjectTemplateRulesPage`, other editing pages come with S4-S6.
struct ProjectTemplateBrowser: View {
    let model: ProjectTemplateViewModel
    /// Opens a file of the template folder (the Board Templates page's "Open the PcbDoc").
    var open: (URL) -> Void = { _ in }
    /// The banner's Duplicate…: the template tab's Duplicate Template command.
    var duplicate: () -> Void = {}
    /// The window toolbar's Layer Stack page and cut-away mode (`EditorShell.tabViews`), shared with Layer Stack tabs.
    @Binding var stackPage: StackupPage
    @Binding var stackCutaway: StackupCutawayGeometry.Mode

    var body: some View {
        VStack(spacing: 0) {
            if model.template?.isBuiltIn == true {
                HStack {
                    Label("Built-in template. Duplicate it to edit.", systemImage: "lock").font(.system(size: 12))
                    Spacer()
                    Button("Duplicate…", action: duplicate).controlSize(.small).accessibilityIdentifier("template-builtin-duplicate")
                }
                .padding(.horizontal, 16).padding(.vertical, 8).background(Inspector.tint)
                .accessibilityElement(children: .contain).accessibilityIdentifier("template-builtin-banner")
            }
            content
        }
    }

    private var content: some View {
        Group {
            if model.page != .home, model.template != nil { pageShell }
            else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let error = model.error {
                            Text(error).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("template-error")
                        }
                        if let error = model.unitError {
                            Text(error).font(.system(size: 12)).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("template-units-error")
                        }
                        if let template = model.template { page(template) }
                        else if model.busy { ProgressView("Loading template…").frame(maxWidth: .infinity).padding(40) }
                    }
                    .padding().frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(Inspector.panel)
        .accessibilityIdentifier("template-browser-\(model.page.rawValue)")
        // Everything a page shows is prepared after each load, the selected item first, so picking a page or an item never waits.
        .task(id: model.revision) { await model.loadPreview() }
        .task(id: model.revision) { await model.readRules() }
        .task(id: model.revision) { await model.openOutputJobs() }
        .onChange(of: model.previews.values.map(\.revision).sorted(), initial: true) { prepareRenderers() }
    }

    /// Every page but Home: one view for the template file, the page's errors, its list in the left column and its detail on the
    /// right; switching pages changes only the column's rows and the detail, and the three canvas pages share one canvas.
    private var pageShell: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = model.error { Text(error).foregroundStyle(.red).textSelection(.enabled).padding(12).accessibilityIdentifier("template-error") }
            if let (error, id) = pageError {
                Text(error).foregroundStyle(.red).font(.system(size: 12)).textSelection(.enabled).padding(12).accessibilityIdentifier(id)
            }
            HStack(spacing: 0) {
                list.frame(width: 300).frame(maxHeight: .infinity, alignment: .top).background(Inspector.panel)
                Divider()
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var pageError: (String, String)? {
        switch model.page {
        case .sheetTemplate: model.sheetTemplateError.map { ($0, "template-sheet-template-error") }
        case .sheets: model.sheetError.map { ($0, "template-sheet-error") }
        case .vias: model.viaPage.error.map { ($0, "template-via-error") }
        case .stackups: model.stackupError.map { ($0, "template-stackup-error") }
        case .rules: model.ruleError.map { ($0, "template-rule-error") }
        case .library: model.libraryError.map { ($0, "template-library-error") }
        default: nil
        }
    }

    /// The page's list column; each owns the page's sheets, pickers and bar requests.
    @ViewBuilder private var list: some View {
        switch model.page {
        case .sheetTemplate: ProjectTemplateSheetTemplatePage(model: model)
        case .sheets: ProjectTemplateSheetsPage(model: model)
        case .boards: ProjectTemplateBoardsPage(model: model)
        case .vias: ProjectTemplateViasPage(model: model)
        case .stackups: ProjectTemplateStackupsPage(model: model)
        case .rules: ProjectTemplateRulesPage(model: model)
        case .outputs: ProjectTemplateOutputsPage(model: model)
        case .library: ProjectTemplateLibraryPage(model: model)
        case .home: EmptyView()
        }
    }

    @ViewBuilder private var detail: some View {
        switch model.page {
        case .sheetTemplate, .sheets, .boards: TemplateCanvas(model: model)
        case .vias: ProjectTemplateViaDetail(model: model, cutaway: $stackCutaway)
        case .stackups: ProjectTemplateStackupDetail(model: model, page: $stackPage, cutaway: $stackCutaway)
        case .rules: ProjectTemplateRuleDetail(model: model)
        case .outputs: ProjectTemplateOutputDetail(model: model)
        case .library: ProjectTemplateLibraryDetail(model: model)
        case .home: EmptyView()
        }
    }

    /// Starts the Metal renderer of every built canvas item ahead (`CanvasControls.preparedRenderers`), so the canvas installs
    /// the picked item's at once; a build no longer listed is dropped.
    /// ponytail: every item's renderer stays in memory while the tab is open; drop the unselected ones if large boards make it heavy.
    private func prepareRenderers() {
        let controls = model.previewControls
        let scenes = Dictionary(model.previews.values.compactMap { item in item.scene.map { (item.revision, $0) } }, uniquingKeysWith: { first, _ in first })
        controls.preparedRenderers = controls.preparedRenderers.filter { scenes[$0.key] != nil }
        for (revision, scene) in scenes where controls.preparedRenderers[revision] == nil { controls.preparedRenderers[revision] = RendererBuild(scene: scene) }
    }

    @ViewBuilder private func page(_ template: ProjectTemplate) -> some View {
        switch model.page {
        case .home:
            issues
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                sheetTemplateCard(template); libraryCard(template); viasCard; sheetsCard(template)
                stackupsCard; boardsCard; rulesCard; outputsCard
            }
        case let other: section(other, template)
        }
    }

    @ViewBuilder private func section(_ page: ProjectTemplateViewModel.Page, _ template: ProjectTemplate) -> some View {
        card(page.title, icon: page.icon) {
            switch page {
            case .sheets: sheets(template)
            default: resources(page)
            }
        }
    }

    private var issues: some View {
        card("Template check", icon: "checkmark.shield") {
            if let issues = model.issues, !issues.isEmpty {
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    Label(issue.message, systemImage: issue.severity == .error ? "xmark.octagon" : issue.severity == .warning ? "exclamationmark.triangle" : "info.circle")
                        .foregroundStyle(issue.severity == .error ? Color.red : Inspector.text).font(.system(size: 12)).textSelection(.enabled)
                }
            } else if model.issues != nil {
                Label("No problems: every referenced file is found", systemImage: "checkmark.circle").foregroundStyle(.green).font(.system(size: 12))
            } else { empty("Not checked") }
        }
        .accessibilityIdentifier("template-issues")
    }

    /// `tag` is a small right-aligned note (file name); `action` a header button with id `template-home-<id>-action`.
    private func card<Content: View>(_ title: String, icon: String, id: String? = nil, tag: String? = nil, action: (title: String, run: () -> Void)? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                SwiftiumIcon(icon).frame(width: 16, height: 16).foregroundStyle(Inspector.accent)
                    .frame(width: 30, height: 30).background(Inspector.tint, in: RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
                Text(title).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if let tag { Text(tag).font(.system(size: 11)).foregroundStyle(Inspector.label).lineLimit(1).truncationMode(.middle) }
                if let action, let id { Button(action.title, action: action.run).controlSize(.small).accessibilityIdentifier("template-home-\(id)-action") }
            }
            content()
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Inspector.field, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    private func empty(_ text: String) -> some View { Text(text).font(.system(size: 12)).foregroundStyle(Inspector.label) }

    @ViewBuilder private func sheets(_ template: ProjectTemplate) -> some View {
        if template.schematic.sheets.isEmpty { empty("No default sheets.") }
        let names = model.sheetFileNames
        ForEach(Array(template.schematic.sheets.enumerated()), id: \.offset) { index, sheet in
            HStack(spacing: 8) {
                Text("\(index + 1)").foregroundStyle(Inspector.label).frame(width: 18, alignment: .trailing)
                Image(systemName: "doc").foregroundStyle(Inspector.accent).accessibilityHidden(true)
                Text(names[index]).frame(maxWidth: .infinity, alignment: .leading)
                Text(sheet.role.rawValue.capitalized).padding(.horizontal, 8).padding(.vertical, 2).background(Inspector.track, in: Capsule())
                Text(template.sheetTemplate(for: sheet).map { ($0 as NSString).lastPathComponent } ?? template.schematic.sheetSize.rawValue)
                    .foregroundStyle(Inspector.label)
            }
            .font(.system(size: 12)).padding(.horizontal, 8).frame(minHeight: 28)
            .background(index == 0 ? Inspector.tint : Inspector.track, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private func resources(_ page: ProjectTemplateViewModel.Page) -> some View {
        let rows = page.category.map { model.entries($0) } ?? []
        if rows.isEmpty { empty("None in this template.") } else { fileRows(rows) }
    }

    private func fileRows(_ rows: [ProjectTemplate.Entry]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(rows, id: \.self) { entry in
                HStack(spacing: 8) {
                    if entry.category != .sheetTemplate && entry.category != .library && entry.category != .vias {
                        Image(systemName: entry.include ? "checkmark.square" : "square").foregroundStyle(Inspector.label)
                            .accessibilityLabel(entry.include ? "Included" : "Not included")
                    }
                    Text(entry.path).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1).truncationMode(.middle)
                    if entry.isDefault {
                        Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("Default")
                    }
                    if let status = model.status(entry.path) {
                        Text(status.text).foregroundStyle(status.ok ? Color.green : Color.red).lineLimit(1)
                    }
                }
                .font(.system(size: 12)).padding(.horizontal, 8).frame(minHeight: 26)
                .background(Inspector.track, in: RoundedRectangle(cornerRadius: 6))
                .opacity(entry.include ? 1 : 0.55)
                .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: Home cards (mockup ProjectTemplate)

    private func row<Content: View>(dimmed: Bool = false, tinted: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .font(.system(size: 12)).padding(.horizontal, 8).frame(minHeight: 28)
            .background(tinted ? Inspector.tint : Inspector.track, in: RoundedRectangle(cornerRadius: 6))
            .opacity(dimmed ? 0.55 : 1).accessibilityElement(children: .combine)
    }

    private func star(_ on: Bool) -> some View { Image(systemName: "star.fill").foregroundStyle(.orange).opacity(on ? 1 : 0).accessibilityLabel(on ? "Default" : "") }

    private func foundText(_ path: String) -> some View {
        Group { if let status = model.status(path) { Text(status.text).foregroundStyle(status.ok ? Color.green : Color.red).lineLimit(1) } }
    }

    private func sheetTemplateCard(_ template: ProjectTemplate) -> some View {
        card("Sheet template", icon: "sw.schematic-sheet", id: "sheet-template") {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow { Text("File").foregroundStyle(Inspector.label); Text(template.schematic.sheetTemplate.map { ($0 as NSString).lastPathComponent } ?? "None: plain sheet") }
                GridRow { Text("Sheet size").foregroundStyle(Inspector.label); Text(template.schematic.sheetSize.rawValue) }
                if let report = model.sheetTemplateReports.first(where: \.isDefault) { GridRow { Text("Made by").foregroundStyle(Inspector.label); Text(report.generated ? "Generated" : "Imported") } }
            }.font(.system(size: 12))
        }
    }

    private func libraryCard(_ template: ProjectTemplate) -> some View {
        card("Library", icon: "sw.sql-database", id: "library") {
            if template.library.links.isEmpty { empty("No library links.") }
            ForEach(template.library.links, id: \.path) { link in
                let kind = (link.path as NSString).pathExtension.lowercased()
                row {
                    SwiftiumIcon(kind == "dblib" ? "sw.sql-database" : kind == "pcblib" ? "sw.library-footprint" : "sw.library-symbol").frame(width: 14, height: 14).foregroundStyle(Inspector.accent)
                    Text((link.path as NSString).lastPathComponent).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1).truncationMode(.middle)
                    // A DbLib is never connected from the template: only its file is checked.
                    if kind == "dblib" { Text("connection not checked").foregroundStyle(Inspector.label).lineLimit(1) } else { foundText(link.path) }
                }
            }
            Label("Create a library local to the project", systemImage: template.library.createLocalLibrary ? "checkmark.square" : "square").font(.system(size: 12))
        }
    }

    private var viasCard: some View {
        let report = model.viaPage.report
        return card("Vias", icon: "sw.via", id: "vias", tag: report?.path.map { ($0 as NSString).lastPathComponent }) {
            if let error = report?.error { Text(error).font(.system(size: 12)).foregroundStyle(.red).textSelection(.enabled) }
            else if model.viaRows.isEmpty { empty("No via templates.") }
            ForEach(model.viaRows, id: \.index) { item in
                let via = item.row.via
                row(dimmed: !via.include) {
                    SwiftiumIcon("sw.via").frame(width: 14, height: 14).foregroundStyle(Inspector.accent)
                    Text(via.name).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
                    Text(ProjectTemplateViewModel.viaSizes(via, model.unit)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Inspector.label).lineLimit(1)
                    star(via.isDefault)
                }
            }
        }
    }

    private func sheetsCard(_ template: ProjectTemplate) -> some View {
        card("Default sheets", icon: "doc.on.doc", id: "sheets", action: ("Edit", { model.page = .sheets })) {
            if template.schematic.sheets.isEmpty { empty("No default sheets.") }
            let names = model.sheetFileNames
            ForEach(Array(template.schematic.sheets.enumerated()), id: \.offset) { index, sheet in
                row(tinted: index == 0) {
                    Text("\(index + 1)").foregroundStyle(Inspector.label).frame(width: 18, alignment: .trailing)
                    Text(names[index]).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
                    Text(sheet.role.rawValue.capitalized).padding(.horizontal, 8).padding(.vertical, 2).background(Inspector.track, in: Capsule())
                    Text(template.sheetTemplate(for: sheet).map { ($0 as NSString).lastPathComponent } ?? template.schematic.sheetSize.rawValue)
                        .foregroundStyle(Inspector.label).lineLimit(1)
                }
            }
            // ponytail: "+ Add sheet" comes with the Default Sheets page (phase 2).
        }
    }

    private var stackupsCard: some View {
        let rows = model.stackupRows
        return card("Stackups", icon: "sw.stackup", id: "stackups", tag: "\(rows.count) file\(rows.count == 1 ? "" : "s")") {
            if rows.isEmpty { empty("No stackups in this template.") }
            ForEach(rows) { item in
                row(dimmed: !item.include) {
                    StackupGlyph(stack: item.stack).frame(width: 16, height: 16)
                    Text(item.name).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
                    if let error = item.stack == nil ? item.error : nil { Text(error).foregroundStyle(.red).lineLimit(1) }
                    else { Text(item.subtitle).foregroundStyle(Inspector.label).lineLimit(1) }
                    star(item.isDefault)
                }
            }
        }
    }

    private var boardsCard: some View {
        card("Board templates", icon: "sw.board-outline", id: "boards", action: ("Manage", { model.page = .boards })) {
            let rows = model.entries(.boards)
            if rows.isEmpty { empty("No board templates.") }
            ForEach(rows, id: \.self) { entry in
                row(dimmed: !entry.include) {
                    Image(systemName: entry.include ? "checkmark.square" : "square").foregroundStyle(Inspector.label).accessibilityLabel(entry.include ? "Included" : "Not included")
                    Text(((entry.path as NSString).lastPathComponent as NSString).deletingPathExtension).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
                    foundText(entry.path)
                    star(entry.isDefault)
                }
            }
            // ponytail: board sizes and hole text come with the Boards page.
        }
    }

    private var rulesCard: some View {
        card("Rules", icon: "sw.design-rule", id: "rules", action: ("Add", { model.page = .rules })) {
            if model.ruleFiles.isEmpty { empty("No rule files.") }
            ForEach(model.ruleFiles) { file in
                row(dimmed: !file.include) {
                    Text(file.name).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1).truncationMode(.middle)
                    Text(file.subtitle).foregroundStyle(file.error == nil ? Inspector.label : Color.red).lineLimit(1)
                }
            }
            HStack {
                if let problem = model.ruleIncomplete { Text(problem).foregroundStyle(Color.red).lineLimit(1) }
                else { Text("\(model.mergedRuleCount) rules · \(model.duplicateCount) duplicates").foregroundStyle(Inspector.label) }
                Spacer()
                Button("Show rules") { model.page = .rules }.buttonStyle(.borderless).accessibilityIdentifier("template-home-rules-result")
            }.font(.system(size: 12))
        }
    }

    @ViewBuilder private var outputsCard: some View {
        let rows = model.entries(.outputs)
        card("Outputs", icon: "sw.run-output-job", id: "outputs") { if rows.isEmpty { empty("None in this template.") } else { fileRows(rows) } }
    }
}

/// The real document canvas (`DocumentCanvas`, as a sheet or board tab draws it) of the Sheet Template, Default Sheets and Board
/// Templates pages: the selected item's scene from `ProjectTemplateViewModel.previews`. Read-only: no editor is attached, so a
/// click picks nothing and a drag pans; zoom and fit are the canvas's (pinch, scroll) and the View menu's. A board adds the layer
/// rail on its scene's layers (Mechanical 4 `Board`, the Templates layer...), with the file's layer names. One canvas for the
/// three pages and all their items (`keepsCanvas`), never unmounted between them: an item's message (none, unreadable) covers
/// it, an item not built yet shows the canvas background (never the previous item), and the window bar says Loading….
struct TemplateCanvas: View {
    let model: ProjectTemplateViewModel

    var body: some View {
        let board = model.page == .boards, controls = model.previewControls, report = model.page == .sheetTemplate ? model.sheetTemplateReport : nil
        VStack(alignment: .leading, spacing: 0) {
            if let report, report.error == nil {
                ForEach(report.missingImages, id: \.self) { name in
                    HStack {
                        Text("Logo file missing: \(name). Sheets show an empty frame until it is found beside the sheet template.").font(.system(size: 12))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Locate…") { model.barRequest = .locateImage(name) }.disabled(model.stackupBusy || model.template?.isBuiltIn == true)
                            .accessibilityIdentifier("template-sheet-template-locate")
                    }
                    .padding(10).background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 10)).padding([.horizontal, .top], 10)
                    .accessibilityElement(children: .contain).accessibilityIdentifier("template-sheet-template-missing-logo")
                }
            }
            ZStack(alignment: .trailing) {
                DocumentCanvas(scene: model.previewScene, revision: model.previewRevision, controls: controls, error: nil, progress: nil, keepsCanvas: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).environment(\.canvasTrailingInset, board ? LayerRail.reserved(controls) : 0)
                    .accessibilityIdentifier("template-preview-canvas")
                if model.previewDrawsAnotherItem(installed: controls.installedRevision) {
                    let bg = controls.palette.background
                    Color(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z)).allowsHitTesting(false)
                }
                if board, let scene = model.previewScene {
                    LayerRail(layers: scene.layers.compactMap(\.pcb), name: { model.previewLayerNames[$0] ?? LayerRail.standardName($0) }, controls: controls)
                }
                if let message { message.frame(maxWidth: .infinity, maxHeight: .infinity).background(Inspector.panel) }
            }
            if let report, report.error == nil, !report.fonts.isEmpty {
                Text("Fonts: \(report.fonts)").font(.system(size: 11.5)).foregroundStyle(Inspector.label).padding(.horizontal, 12).padding(.vertical, 6)
                    .accessibilityIdentifier("template-sheet-template-fonts")
            }
        }
        .onChange(of: model.previewKey?.item) { controls.measurement.cancel() }
    }

    /// What covers the canvas when the page's selection has nothing to draw.
    private var message: AnyView? {
        switch model.page {
        case .sheetTemplate:
            guard let report = model.sheetTemplateReport else {
                return AnyView(VStack(spacing: 8) {
                    Text("No sheet template.").font(.system(size: 14, weight: .semibold))
                    Text("Sheets are created plain.").foregroundStyle(Inspector.label)
                    HStack {
                        Button("Generate…") { model.barRequest = .sheetTemplateHelper }.buttonStyle(.borderedProminent).disabled(model.stackupBusy)
                            .accessibilityIdentifier("template-sheet-template-generate")
                        Button("Import…") { model.barRequest = .importSheetTemplate }.disabled(model.stackupBusy).accessibilityIdentifier("template-sheet-template-import")
                    }
                })
            }
            if let error = report.error {
                return AnyView(Text("\((report.path as NSString).lastPathComponent) cannot be read: \(error). Replace it or remove it.")
                    .foregroundStyle(.red).font(.system(size: 12)).textSelection(.enabled).padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).accessibilityIdentifier("template-sheet-template-unreadable"))
            }
        case .sheets:
            if !(model.template.map { $0.schematic.sheets.indices.contains(model.sheetSelection) } ?? false) {
                return AnyView(Text("No default sheets.").foregroundStyle(Inspector.label))
            }
        case .boards:
            guard let row = model.boardRows.first(where: { $0.index == model.boardPage.selection }) else {
                return AnyView(Text("Select a board template.").foregroundStyle(Inspector.label))
            }
            if !row.isReadable {
                return AnyView(Text(row.error ?? "").foregroundStyle(.red).font(.system(size: 12)).textSelection(.enabled).padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).accessibilityIdentifier("template-board-detail"))
            }
        default: break
        }
        if let error = model.previewError {
            return AnyView(Text(error).foregroundStyle(.red).font(.system(size: 12)).textSelection(.enabled).padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).accessibilityIdentifier("template-preview-error"))
        }
        return nil
    }
}
