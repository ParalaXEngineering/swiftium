import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import UniformTypeIdentifiers

/// A project template tab's Default Sheets page (mockup ProjectTemplateSheets, S6, round 2 item 10), its list column in the
/// browser's page view: the sheets in creation order under the names the created files get (`[0] TOP`, `[1] MAIN`, `[A] COVER`...; drag
/// to reorder, inline rename, + Sheet, context menu) and the selected sheet as creation writes it in the real sheet canvas
/// (`TemplateCanvas`). What creation does for the selected sheet (`ProjectTemplate.createProject`: an empty sheet or a copy of the content file, with the sheet
/// template applied) and the page's facts are the window's selection bar, with Rename, Kind, Size, Template, Content, Move and
/// Remove in its cluster (`ProjectTemplateViewModel.barCommands`). Edits go through `ProjectTemplateViewModel` (one at a time);
/// a refusal shows in red.
struct ProjectTemplateSheetsPage: View {
    @Bindable var model: ProjectTemplateViewModel
    @State private var renaming: Int?
    @State private var newName = ""
    @State private var adding = false
    @State private var contentFor: String?
    private var selection: Int { model.sheetSelection }

    var body: some View {
        if let template = model.template {
            let sheets = template.schematic.sheets, names = model.sheetFileNames
            list(sheets, names)
            .onChange(of: sheets.count) { model.sheetSelection = min(selection, max(sheets.count - 1, 0)) }
            .onChange(of: model.barRequest, initial: true) { _, request in
                switch request {
                case .renameSheet(let index)? where sheets.indices.contains(index): newName = sheets[index].name; renaming = index
                case .sheetContent(let name)?: contentFor = name
                default: return
                }
                model.barRequest = nil
            }
            .sheet(isPresented: $adding) { AddSheetSheet(model: model, isPresented: $adding) }
            .onAppear { if EditorSettings.store.bool(forKey: "templateAddSheet") { adding = true } }  // debug hook -templateAddSheet 1
            .fileImporter(isPresented: Binding { contentFor != nil } set: { if !$0 { contentFor = nil } }, allowedContentTypes: [.data]) { result in
                guard let name = contentFor else { return }
                contentFor = nil
                do {
                    let url = try result.get()
                    guard url.pathExtension.lowercased() == "schdoc" else { model.sheetError = "Choose a .SchDoc file."; return }
                    Task { await model.setSheetContent(name, url) }
                } catch { model.sheetError = error.localizedDescription }
            }
            .accessibilityIdentifier("template-sheets-page")
        }
    }

    // MARK: List

    private func list(_ sheets: [ProjectTemplate.Sheet], _ names: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Default sheets").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Text("Created in this order · drag to reorder").font(.system(size: 11)).foregroundStyle(Inspector.label)
                }
                Spacer()
                Button { adding = true } label: { Label("Sheet", systemImage: "plus") }
                    .disabled(model.ruleBusy).accessibilityLabel("Add Sheet").accessibilityIdentifier("template-sheet-add")
            }
            if sheets.isEmpty { Text("No default sheets.").font(.system(size: 12)).foregroundStyle(Inspector.label).padding(.top, 8) }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) { ForEach(Array(sheets.enumerated()), id: \.offset) { index, sheet in row(index, sheet, name: names[index], count: sheets.count) } }
            }
            Text("The kind is written into each created sheet as a hidden parameter (SwiftiumSheetKind); nothing acts on it yet.")
                .font(.system(size: 11)).foregroundStyle(Inspector.label)
        }
        .padding(12).background(Inspector.panel)
    }

    private func move(_ index: Int, by offset: Int, count: Int) {
        let target = index + offset
        guard !model.ruleBusy, index > 0, (1..<count).contains(target) else { return }
        Task { await model.moveSheet(from: index, to: target) }
    }

    private func commitRename(_ sheet: ProjectTemplate.Sheet) {
        let new = newName.trimmingCharacters(in: .whitespaces)
        renaming = nil
        guard !new.isEmpty, new != sheet.name else { return }
        Task { await model.renameSheet(sheet.name, to: new) }
    }

    private func row(_ index: Int, _ sheet: ProjectTemplate.Sheet, name: String, count: Int) -> some View {
        let root = index == 0, busy = model.ruleBusy, content = model.sheetContent(sheet), selected = selection == index
        return HStack(spacing: 8) {
            Group {
                if root { Image(systemName: "lock").accessibilityLabel("Root sheet") }
                else { Image(systemName: "line.3.horizontal").draggable("template-sheet:\(index)").accessibilityHidden(true) }
            }
            .foregroundStyle(Inspector.label).frame(width: 16, height: 28).contentShape(Rectangle())
            Text("\(index + 1)").foregroundStyle(Inspector.label).frame(width: 20, alignment: .trailing)
            VStack(alignment: .leading, spacing: 1) {
                if renaming == index {
                    TextField("Name", text: $newName).textFieldStyle(.roundedBorder).onSubmit { commitRename(sheet) }
                        .accessibilityIdentifier("template-sheet-rename-field")
                } else { Text(name).lineLimit(1).onTapGesture(count: 2) { newName = sheet.name; renaming = index } }
                if let content, content.missing { Text("\(content.name) missing").font(.system(size: 11)).foregroundStyle(.red).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            chip(ProjectTemplateViewModel.sheetKindName(sheet.kind, root: root), icon: root ? "lock" : nil)
        }
        .font(.system(size: 12)).padding(.horizontal, 8).frame(minHeight: 40)
        .background(content?.missing == true ? Color.red.opacity(0.12) : selected ? Inspector.tint : Inspector.track, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle()).onTapGesture { model.sheetSelection = index }
        .accessibilityElement(children: .contain).accessibilityAddTraits(selected ? .isSelected : [])
        .dropDestination(for: String.self) { items, _ in
            let tag = "template-sheet:"
            guard !root, let item = items.first, item.hasPrefix(tag), let from = Int(item.dropFirst(tag.count)), from != index, !busy else { return false }
            Task { await model.moveSheet(from: from, to: index) }
            return true
        }
        .contextMenu {
            Button("Rename") { newName = sheet.name; renaming = index }
            Button("Move Up") { move(index, by: -1, count: count) }.disabled(busy || index <= 1)
            Button("Move Down") { move(index, by: 1, count: count) }.disabled(busy || root || index == count - 1)
            Divider()
            Button("Remove", role: .destructive) { Task { await model.removeSheet(sheet.name) } }.disabled(busy || root)
        }
        .accessibilityAction(named: "Move Up") { move(index, by: -1, count: count) }
        .accessibilityAction(named: "Move Down") { move(index, by: 1, count: count) }
        .accessibilityIdentifier("template-sheet-row-\(index)")
    }

    @ViewBuilder private func chip(_ text: String, icon: String? = nil) -> some View {
        HStack(spacing: 4) { if let icon { Image(systemName: icon).accessibilityHidden(true) }; Text(text).lineLimit(1) }
            .font(.system(size: 11)).padding(.horizontal, 8).padding(.vertical, 2).background(Inspector.track, in: Capsule())
    }
}

/// + Sheet: name, kind, size, template and content of a new sheet (added last), one Add through the Session; a refusal stays here.
struct AddSheetSheet: View {
    let model: ProjectTemplateViewModel
    @Binding var isPresented: Bool
    @State private var name = ""
    @State private var kind: String?
    @State private var size: SchematicSheetSize?
    @State private var template: String?
    @State private var content: URL?
    @State private var picking = false

    var body: some View {
        let busy = model.ruleBusy
        ModalShell(icon: "doc.on.doc", subtitle: "Default Sheets of \(model.name)") {
            Text("Add Sheet")
        } trailing: {} content: {
            Form {
                TextField("Name", text: $name).accessibilityIdentifier("template-sheet-form-name")
                Picker("Kind", selection: $kind) { ForEach(ProjectTemplateViewModel.sheetKinds, id: \.title) { Text($0.title).tag($0.id) } }
                Picker("Size", selection: $size) {
                    Text("Inherit").tag(SchematicSheetSize?.none)
                    ForEach(SchematicSheetSize.allCases, id: \.self) { Text($0.rawValue).tag(SchematicSheetSize?.some($0)) }
                }
                Picker("Template", selection: $template) {
                    Text("Inherit").tag(String?.none)
                    ForEach(model.sheetTemplateChoices, id: \.self) { Text(($0 as NSString).lastPathComponent).tag(String?.some($0)) }
                }
                LabeledContent("Content") {
                    HStack {
                        Text(content?.lastPathComponent ?? "Empty").foregroundStyle(Inspector.label)
                        Button("Copy a .SchDoc…") { picking = true }
                        if content != nil { Button("Clear") { content = nil } }
                    }
                }
                if let error = model.sheetError {
                    Text(error).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("template-sheet-form-error")
                }
            }
            .formStyle(.grouped).disabled(busy)
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { isPresented = false }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(busy)
            Button("Add") {
                Task {
                    await model.addSheet(name: name.trimmingCharacters(in: .whitespaces), kind: kind, size: size, template: template, content: content)
                    if model.sheetError == nil { isPresented = false }
                }
            }
            .buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
            .disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty).accessibilityIdentifier("template-sheet-form-add")
        }
        .modalSizing(.form)
        .interactiveDismissDisabled(busy)
        .onAppear { model.sheetError = nil }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            if let url = try? result.get() {
                if url.pathExtension.lowercased() == "schdoc" { content = url } else { model.sheetError = "Choose a .SchDoc file." }
            }
        }
        .accessibilityIdentifier("template-sheet-form")
    }
}
