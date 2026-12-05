import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import UniformTypeIdentifiers

/// A project template tab's Sheet Template page (start-page S4, mockup "Sheet Template"), its list column in the browser's page
/// view: the template's `.SchDot` files (the default, starred, then further ones with the kinds they serve); the selected one is
/// drawn in the shared `TemplateCanvas` with the fonts its labels use below and, when a linked image is missing, a band with Locate…; what it holds (size, orientation,
/// `=Name` fields, logo), where it came from and how many default sheets use it are the window's selection bar, with Edit in Helper,
/// Replace… or Used by, Duplicate and Remove in its cluster (`ProjectTemplateViewModel.barCommands`, which asks for the helper, the
/// importer and the image picker through `barRequest`). Edits reload the tab. The helper's Style popup is not offered (one block style).
struct ProjectTemplateSheetTemplatePage: View {
    let model: ProjectTemplateViewModel
    @State private var helper = false
    @State private var importing = false
    /// Import replaces the default instead of adding a further sheet template.
    @State private var replacing = false
    /// The missing linked image Locate… is picking a file for.
    @State private var locating: String?
    @State private var pickingImage = false

    var body: some View {
        list(model.sheetTemplateReport)
        .sheet(isPresented: $helper) { TitleBlockHelperSheet(model: model) }
        .onAppear { if EditorSettings.store.bool(forKey: "templateHelper") { helper = true } }  // debug hook -templateHelper 1
        .onChange(of: model.barRequest, initial: true) { _, request in
            switch request {
            case .sheetTemplateHelper?: helper = true
            case .importSheetTemplate?: replacing = false; importing = true
            case .replaceSheetTemplate?: replacing = true; importing = true
            case .locateImage(let name)?: locating = name; pickingImage = true
            default: return
            }
            model.barRequest = nil
        }
        // No SchDot type is declared, so any file is offered and the extension is checked by the edit.
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do { let url = try result.get(), replacing = replacing; Task { await model.importSheetTemplate(url, replacing: replacing) } } catch { model.sheetTemplateError = error.localizedDescription }
        }
        // Own host view: two importers on one view clash; `locating` is cleared only here, after the pick.
        .background {
            Color.clear.fileImporter(isPresented: $pickingImage, allowedContentTypes: [.png, .jpeg, .bmp]) { result in
                guard let name = locating else { return }
                locating = nil
                do { let url = try result.get(); Task { await model.locateLinkedImage(name, picked: url) } } catch { model.sheetTemplateError = error.localizedDescription }
            }
        }
    }

    /// Generate… writes the default (the helper owns the one title block); Import… adds a further sheet template once a default
    /// exists; Duplicate copies the selected one.
    private var addMenu: some View {
        Menu {
            Button("Generate…") { helper = true }
            Button("Import…") { replacing = false; importing = true }
            Divider()
            Button("Duplicate") { Task { await model.duplicateSheetTemplate() } }.disabled(model.sheetTemplateReport?.error != nil || model.sheetTemplateReport == nil)
        } label: { Label("Add", systemImage: "plus") }
        .fixedSize().disabled(model.stackupBusy || model.template?.isBuiltIn == true).accessibilityIdentifier("template-sheet-template-add")
    }

    private func list(_ selected: ProjectTemplate.SheetTemplateReport?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Sheet templates").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                addMenu
            }
            Text(".SchDot · Templates/ folder").font(.system(size: 11)).foregroundStyle(Inspector.label)
            if model.sheetTemplateReports.isEmpty { Text("No sheet templates.").font(.system(size: 12)).foregroundStyle(Inspector.label) }
            ForEach(model.sheetTemplateReports, id: \.path) { report in
                Button { model.sheetTemplateSelection = report.path } label: { row(report) }
                    .buttonStyle(.plain)
                    .background(report.path == selected?.path ? Inspector.tint : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityElement(children: .combine).accessibilityAddTraits(report.path == selected?.path ? .isSelected : [])
                    .accessibilityIdentifier("template-sheet-template-row-\((report.path as NSString).lastPathComponent)")
            }
            Spacer(minLength: 0)
        }
        .padding(12).background(Inspector.panel)
    }

    private func row(_ report: ProjectTemplate.SheetTemplateReport) -> some View {
        let size = report.size.map { "\($0.rawValue)" } ?? "Custom size"
        let kinds = report.kinds.map { ProjectTemplateViewModel.sheetKindName($0, root: $0.lowercased() == "top") }.joined(separator: ", ")
        let use = report.isDefault ? "" : kinds.isEmpty ? " · used by no kind" : " · used by \(kinds)" + (report.include ? "" : " (not included)")
        return HStack(spacing: 8) {
            SwiftiumIcon("sw.schematic-sheet").frame(width: 16, height: 16).foregroundStyle(Inspector.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text((report.path as NSString).lastPathComponent).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                if report.error != nil { Text("unreadable").font(.system(size: 11)).foregroundStyle(.red) }
                else { Text(size + use).font(.system(size: 11)).foregroundStyle(Inspector.label).lineLimit(2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if report.isDefault { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("Default") }
        }
        .padding(.horizontal, 8).frame(minHeight: 40).contentShape(Rectangle())
    }


}
