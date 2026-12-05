import Foundation
import ParalaXSwiftUI
import SwiftUI
import UniformTypeIdentifiers
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorWorkspace

/// Choose a template (template-workflow S1), from New Project: the built-ins, My templates (the templates folder), a summary
/// of the selection; New Template…, Open Template…, Create Project.
struct TemplateChooserSheet: View {
    @Bindable var chooser: TemplateChooser
    let model: BoardViewModel
    private enum Pick { case folder, template }
    @State private var pick: Pick?
    @State private var creatingTemplate = false

    var body: some View {
        ModalShell(icon: "folder.badge.plus", subtitle: "New Project") { Text("Choose a template") } trailing: {} content: {
            HStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        header("Built in")
                        ForEach(chooser.builtIns) { row($0) }
                        mine
                    }
                    .padding(12)
                }
                .frame(maxWidth: .infinity)
                Divider()
                aside.frame(width: 280)
            }
        } footer: {
            Button("New Template…") { creatingTemplate = true }.buttonStyle(ModalButtonStyle(prominent: false)).accessibilityIdentifier("template-chooser-new")
            Button("Open Template…") { pick = .template }.buttonStyle(ModalButtonStyle(prominent: false)).accessibilityIdentifier("template-chooser-open")
            Button("Edit Template") { if let row = chooser.selected { edit(row) } }.buttonStyle(ModalButtonStyle(prominent: false))
                .disabled(chooser.selected?.template == nil).accessibilityIdentifier("template-chooser-edit")
            Spacer(minLength: 8)
            Button("Cancel") { model.templateChooser = nil }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Button("Create Project") { Task { await model.createFromChooser() } }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(!chooser.canCreate || model.isLoading).accessibilityIdentifier("template-chooser-create")
        }
        .modalSizing(.wide)
        .accessibilityIdentifier("template-chooser")
        .fileImporter(isPresented: Binding { pick != nil } set: { if !$0 { pick = nil } }, allowedContentTypes: [.folder]) { result in
            let picked = pick; pick = nil
            guard let url = try? result.get() else { return }
            Task {
                if picked == .folder { await model.setTemplatesFolder(url); return }
                guard url.pathExtension.lowercased() == "prjtpl" else { chooser.error = "Choose a .PrjTpl template folder."; return }
                model.templateChooser = nil
                (await model.openTemplate(url))?.page = .home
            }
        }
        .sheet(isPresented: $creatingTemplate) { NewTemplateSheet(model: model, folder: chooser.folderURL) }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label).textCase(.uppercase).padding(.top, 6).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var mine: some View {
        HStack(spacing: 8) {
            header("My templates")
            Spacer(minLength: 4)
            switch chooser.folder {
            case .found(let url):
                Text(url.path).font(.system(size: 11).monospaced()).foregroundStyle(Inspector.label).lineLimit(1).truncationMode(.head)
                Button("Change…") { pick = .folder }.buttonStyle(.borderless).accessibilityIdentifier("template-chooser-change-folder")
            case .missing(let path): Text(path).font(.system(size: 11).monospaced()).foregroundStyle(.orange).lineLimit(1).truncationMode(.head)
            case .none: EmptyView()
            }
        }
        switch chooser.folder {
        case .none: band("No templates folder yet. Templates you create are saved there.", button: "Choose Folder…", color: Inspector.label)
        case .missing(let path): band("The templates folder \(path) is missing. It may be on a disconnected drive.", button: "Locate…", color: .orange)
        case .found:
            if chooser.mine.isEmpty { Text("No templates in this folder yet.").font(.system(size: 12)).foregroundStyle(Inspector.label).padding(8) }
        }
        // The folder's templates, and the last-used one when it lives elsewhere.
        ForEach(chooser.mine) { row($0) }
    }

    private func band(_ text: String, button: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Text(text).font(.system(size: 12)).foregroundStyle(color).frame(maxWidth: .infinity, alignment: .leading)
            Button(button) { pick = .folder }.controlSize(.small).accessibilityIdentifier("template-chooser-choose-folder")
        }
        .padding(10).background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private func row(_ row: ProjectTemplateCatalog.Row) -> some View {
        let selected = chooser.selection == row.url, failed = row.template == nil
        return Button { chooser.selection = row.url } label: {
            HStack(spacing: 10) {
                Image(systemName: failed ? "exclamationmark.triangle" : row.builtIn != nil ? "doc.badge.gearshape" : "doc.text")
                    .foregroundStyle(failed ? Color.red : Inspector.accent).frame(width: 30, height: 30)
                    .background(Inspector.tint, in: RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(row.name).font(.system(size: 13, weight: .semibold))
                        if chooser.isLastUsed(row) {
                            Text("Last used").font(.system(size: 10, weight: .medium)).foregroundStyle(Inspector.accent)
                                .padding(.horizontal, 6).padding(.vertical, 1).background(Inspector.tint, in: Capsule())
                        }
                    }
                    Text(row.error ?? (row.builtIn == .swiftiumDefault ? "Generated by Swiftium" : row.builtIn == .empty ? "One sheet, no board" : row.url.lastPathComponent))
                        .font(.system(size: 11)).foregroundStyle(failed ? Color.red : Inspector.label).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !failed {
                    Text(row.pages == 1 ? "1 page" : "\(row.pages) pages").frame(width: 60, alignment: .leading)
                    Text(board(row)).frame(width: 120, alignment: .leading).lineLimit(1)
                }
                Text(row.builtIn != nil ? "Built in" : row.modified.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "-").frame(width: 130, alignment: .leading)
            }
            .font(.system(size: 11)).foregroundStyle(Inspector.text)
            .padding(8).contentShape(Rectangle())
            .background(selected ? (failed ? Color.red.opacity(0.12) : Inspector.tint) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .contextMenu {
            if row.builtIn == nil, !failed { Button("Edit Template") { edit(row) } }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("template-chooser-row-\(row.name)")
    }

    private func edit(_ row: ProjectTemplateCatalog.Row) { model.templateChooser = nil; Task { (await model.openTemplate(row.url))?.page = .home } }

    private func board(_ row: ProjectTemplateCatalog.Row) -> String {
        guard let path = row.defaultBoard else { return "No board" }
        let name = URL(filePath: path).deletingPathExtension().lastPathComponent
        return row.boards.count > 1 ? "\(name) +\(row.boards.count - 1)" : name
    }

    @ViewBuilder private var aside: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let row = chooser.selected {
                Text(row.name).font(.system(size: 15, weight: .semibold))
                if let template = row.template {
                    Text(summary(template)).font(.system(size: 12)).foregroundStyle(Inspector.text).fixedSize(horizontal: false, vertical: true)
                    if !template.description.isEmpty { Text(template.description).font(.system(size: 12)).foregroundStyle(Inspector.label) }
                } else {
                    Text("Fix template.json to use this template.").font(.system(size: 12)).foregroundStyle(.red)
                }
                Text(row.url.path).font(.system(size: 10).monospaced()).foregroundStyle(Inspector.label).textSelection(.enabled).lineLimit(3)
            }
            if let error = chooser.error { Text(error).font(.system(size: 12)).foregroundStyle(.red).textSelection(.enabled) }
            if chooser.busy { ProgressView().controlSize(.small) }
            Spacer(minLength: 0)
        }
        .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Inspector.panel)
    }

    /// What Create Project writes from it, in the order of the Create Project dialog.
    private func summary(_ template: ProjectTemplate) -> String {
        let sheets = template.schematic.sheets
        let boards = template.boards.filter(\.include).count, rules = template.rules.filter(\.include).count
        return [
            "\(sheets.count == 1 ? "1 page" : "\(sheets.count) pages") (\(sheets.map(\.name).joined(separator: ", ")))",
            template.schematic.sheetTemplate.map { URL(filePath: $0).lastPathComponent } ?? "No sheet template (\(template.schematic.sheetSize.rawValue) sheets)",
            boards == 0 ? "No board" : boards == 1 ? "1 board" : "\(boards) boards",
            rules == 0 ? nil : rules == 1 ? "1 rule file" : "\(rules) rule files",
            template.vias == nil ? nil : "Via templates",
            template.library.links.isEmpty ? nil : template.library.links.count == 1 ? "1 library link" : "\(template.library.links.count) library links",
            template.library.createLocalLibrary ? "Project-local library" : nil,
        ].compactMap { $0 }.joined(separator: " · ")
    }
}

/// New Template (template-workflow S2): a name, the built-in it starts from and the folder it is saved in (remembered as the
/// templates folder unless unticked). Create writes `<folder>/<Name>.PrjTpl` and opens it on Home.
struct NewTemplateSheet: View {
    let model: BoardViewModel
    @State var folder: URL?
    @State private var name = ""
    @State private var start = ProjectTemplate.BuiltIn.swiftiumDefault
    @State private var remember = true
    @State private var choosing = false
    @State private var busy = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var issue: String? {
        guard let folder, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return BoardViewModel.templateNameIssue(name, in: folder)
    }
    private var canCreate: Bool { !busy && folder != nil && !name.trimmingCharacters(in: .whitespaces).isEmpty && issue == nil }

    var body: some View {
        ModalShell(icon: "doc.badge.plus", subtitle: "A folder with template.json and its files") { Text("New Template") } trailing: {} content: {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Name")
                        TextField("Template name", text: $name).accessibilityIdentifier("new-template-name")
                        if let issue { Text(issue).font(.caption).foregroundStyle(.red) }
                    }
                    Picker("Start from", selection: $start) {
                        ForEach(ProjectTemplate.BuiltIn.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).accessibilityIdentifier("new-template-start")
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Save in")
                            Text(folder?.path ?? "No folder chosen").font(.caption.monospaced()).foregroundStyle(Inspector.label).lineLimit(2).textSelection(.enabled)
                        }
                        Spacer(minLength: 8)
                        Button("Choose…") { choosing = true }.accessibilityIdentifier("new-template-folder")
                    }
                    Toggle("Remembered as the templates folder (Settings > Projects)", isOn: $remember).accessibilityIdentifier("new-template-remember")
                }
                Section("Will be created") {
                    let template = start.template
                    let rows = [("folder", "\(folder?.lastPathComponent ?? "<folder>")/\(name.isEmpty ? "<Name>" : name).PrjTpl/"), ("doc.text", "template.json"),
                                ("doc.plaintext", "\(template.schematic.sheets.count == 1 ? "1 sheet" : "\(template.schematic.sheets.count) pages"): \(template.schematic.sheets.map(\.name).joined(separator: ", "))"),
                                ("rectangle.split.3x1", template.schematic.sheetTemplate ?? "(no sheet template)"),
                                ("square.3.layers.3d", template.stackups.first?.path ?? "(no stackup)"),
                                ("checklist", template.rules.first?.path ?? "(no rules)"),
                                ("cpu", template.boards.first?.path ?? "(no board)")]
                    ForEach(rows, id: \.1) { icon, text in
                        Label(text, systemImage: icon).font(.system(size: 12).monospaced()).foregroundStyle(text.hasPrefix("(") ? Inspector.label : Inspector.text)
                    }
                }
                if busy { ProgressView("Creating…") }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            .formStyle(.grouped)
            .disabled(busy)
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(busy)
            Button("Create") {
                guard let folder else { return }
                busy = true
                Task {
                    error = await model.newTemplate(name: name, from: start, in: folder, remember: remember)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
            .buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).disabled(!canCreate).accessibilityIdentifier("new-template-create")
        }
        .modalSizing(.form)
        .interactiveDismissDisabled(busy)
        .accessibilityIdentifier("new-template-dialog")
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            do { folder = try result.get() } catch { self.error = error.localizedDescription }
        }
    }
}
