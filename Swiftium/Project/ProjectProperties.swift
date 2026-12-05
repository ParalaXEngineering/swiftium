import Foundation
import Observation
import ParalaXSwiftUI
import SwiftUI
import UniformTypeIdentifiers
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorWorkspace

struct ProjectParameterTable: View {
    @Binding var rows: [ProjectParameter]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text("Name").frame(maxWidth: .infinity, alignment: .leading); Text("Value").frame(maxWidth: .infinity, alignment: .leading); Color.clear.frame(width: 28, height: 1) }
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        HStack {
                            TextField("Name", text: field(index, \.name)).accessibilityIdentifier("project-parameter-name-\(index)")
                            TextField("Value", text: field(index, \.value)).accessibilityIdentifier("project-parameter-value-\(index)")
                            Button { if rows.indices.contains(index) { rows.remove(at: index) } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).accessibilityLabel("Remove \(row.name)")
                        }.textFieldStyle(.roundedBorder)
                    }
                }
            }.frame(minHeight: 160, maxHeight: 320)
            Button("Add Parameter", systemImage: "plus") { rows.append(.init(name: "")) }
                .accessibilityIdentifier("project-parameter-add")
        }
    }
    private func field(_ index: Int, _ key: WritableKeyPath<ProjectParameter, String>) -> Binding<String> {
        .init(get: { rows.indices.contains(index) ? rows[index][keyPath: key] : "" },
              set: { if rows.indices.contains(index) { rows[index][keyPath: key] = $0 } })
    }
}

/// Project Properties in the J5 Inspector look (QM-U5): Parameters (a table), Error Reporting (a level per check) and the
/// Connection Matrix (a grid). Done saves everything once; Cancel keeps nothing. Undo and Redo step through saved edits.
struct ProjectProperties: View {
    @State var draft: ProjectParametersDraft
    @State private var tab: String
    @State private var selectedParameter: Int?
    @Environment(\.dismiss) private var dismiss
    /// `tab`: the page shown first (Parameters, Error Reporting, Connection Matrix).
    init(draft: ProjectParametersDraft, tab: String = "Parameters") { _draft = State(initialValue: draft); _tab = State(initialValue: tab) }
    var body: some View {
        if let model = draft.model {
            let locked = draft.busy || draft.editor == nil || model.isLoading
            ModalShell(icon: "sw.project", subtitle: draft.project.lastPathComponent) { Text("Project Properties") } trailing: {} content: {
                VStack(spacing: 0) {
                    InspectorTabs(tabs: [("Parameters", draft.rows.count), ("Error Reporting", nil), ("Connection Matrix", nil)], selection: $tab)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Group {
                                switch tab {
                                case "Error Reporting": ProjectERCOptionsView(options: $draft.options, page: .reporting)
                                case "Connection Matrix": ProjectERCOptionsView(options: $draft.options, page: .matrix)
                                default: parameters
                                }
                            }.disabled(locked)
                            if model.isLoading && !draft.busy {
                                Text("Project parameters can be viewed while loading. Wait for the current file or project update to finish before applying changes.")
                                    .font(.system(size: 11)).foregroundStyle(Inspector.label).padding(12)
                                    .accessibilityIdentifier("project-properties-wait")
                            }
                            if let error = model.error {
                                Text(error).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled).padding(12)
                            }
                            history(model)
                        }
                    }
                    .accessibilityElement(children: .contain).accessibilityIdentifier("project-properties")
                }
                .background(Inspector.panel)
            } footer: {
                ModalCommitHints()
                Spacer(minLength: 8)
                Button("Cancel", role: .cancel) { Task { await draft.cancel(); dismiss() } }.buttonStyle(ModalButtonStyle(prominent: false))
                    .keyboardShortcut(.cancelAction).disabled(draft.busy)
                Button("Done") { Task { if await draft.save() { dismiss() } } }.buttonStyle(ModalButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction).disabled(locked).accessibilityIdentifier("project-properties-done")
            }
            .font(.system(size: 12))
            #if os(macOS)
            .controlSize(.small)
            #endif
            .modalSizing(.form)
            .interactiveDismissDisabled()
            .task { await draft.load() }
            .onDisappear {
                if model.projectProperties === draft { model.projectProperties = nil }
                Task { await model.snapshotUnsavedWork() }
            }
        }
    }

    private var parameters: some View {
        InspectorSection(title: "Parameters", note: "\(draft.rows.count)") {
            InspectorTable(columns: [("Name", 160), ("Value", nil)], add: { draft.rows.append(.init(name: "")); selectedParameter = draft.rows.count - 1 },
                           remove: { if let i = selectedParameter, draft.rows.indices.contains(i) { draft.rows.remove(at: i); selectedParameter = nil } },
                           canRemove: selectedParameter.map(draft.rows.indices.contains) == true, addTitle: "Add Parameter", removeTitle: "Remove Parameter",
                           addID: "project-parameter-add", removeID: "project-parameter-remove") {
                if draft.rows.isEmpty {
                    Text("No parameters").font(.system(size: 11.5)).foregroundStyle(Inspector.label).padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, minHeight: Inspector.control, alignment: .leading)
                }
                ForEach(Array(draft.rows.indices), id: \.self) { i in
                    InspectorTableRow(index: i, selected: selectedParameter == i) {
                        TextField("Name", text: field(i, \.name)).textFieldStyle(.plain).autocorrectionDisabled().padding(.horizontal, 8).frame(width: 160)
                            .accessibilityIdentifier("project-parameter-name-\(i)")
                        TextField("Value", text: field(i, \.value), prompt: Text("—")).textFieldStyle(.plain).autocorrectionDisabled().padding(.horizontal, 8)
                            .accessibilityIdentifier("project-parameter-value-\(i)")
                    }.contentShape(Rectangle()).simultaneousGesture(TapGesture().onEnded { selectedParameter = i })
                }
            }
            Text("Sheets show a project parameter through a =Name special string.").font(.system(size: 10.5)).foregroundStyle(Inspector.label)
        }
    }
    private func field(_ index: Int, _ key: WritableKeyPath<ProjectParameter, String>) -> Binding<String> {
        .init(get: { draft.rows.indices.contains(index) ? draft.rows[index][keyPath: key] : "" },
              set: { if draft.rows.indices.contains(index) { draft.rows[index][keyPath: key] = $0 } })
    }

    /// Saved edits only: unsaved changes are Cancel's to drop.
    private func history(_ model: BoardViewModel) -> some View {
        let blocked = draft.busy || model.isLoading || draft.dirty || draft.needsSave
        return HStack(spacing: 8) {
            Button("Undo") { Task { await draft.save(history: false) } }.disabled(blocked || draft.undoCount == 0).help("Undo the last saved project edit")
            Button("Redo") { Task { await draft.save(history: true) } }.disabled(blocked || draft.redoCount == 0).help("Redo the last undone project edit")
            Spacer()
        }
        .buttonStyle(.bordered).padding(12)
    }
}

struct ProjectSettingsView: View {
    @State private var rows = EditorSettings.projectParameters()
    @State private var error: String?
    /// The templates folder (template-workflow S11): nil when unset; `templatesMissing` when its bookmark no longer resolves.
    @State private var templates = try? EditorSettings.folder(forKey: EditorSettings.templatesFolderKey)
    @State private var choosingTemplates = false
    private var templatesPath: String? { templates?.path ?? EditorSettings.folderPath(forKey: EditorSettings.templatesFolderKey) }
    private var templatesMissing: Bool { templates == nil && templatesPath != nil }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Project Templates").font(.headline)
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Templates folder")
                    Text(templatesPath.map { templatesMissing ? "\($0) (missing)" : $0 } ?? "Not set: asked when you save your first template")
                        .font(.caption.monospaced()).foregroundStyle(templatesMissing ? .red : .secondary).lineLimit(2).textSelection(.enabled)
                }
                Spacer()
                Button(templatesMissing ? "Locate…" : "Choose…") { choosingTemplates = true }.accessibilityIdentifier("settings-templates-folder")
                #if os(macOS)
                Button("Reveal in Finder") { if let templates { EditorCommand.revealInFinder([templates]) } }.disabled(templates == nil)
                #endif
            }
            .fileImporter(isPresented: $choosingTemplates, allowedContentTypes: [.folder]) { result in
                do {
                    let url = try result.get()
                    try EditorSettings.setFolder(url, forKey: EditorSettings.templatesFolderKey)
                    templates = url; error = nil
                } catch { self.error = error.localizedDescription }
            }
            Text("Default Project Parameters").font(.headline)
            Text("Applied to every new project. Existing projects keep their parameters.").font(.callout).foregroundStyle(.secondary)
            ProjectParameterTable(rows: $rows)
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            HStack {
                Button("Restore Defaults") { rows = ProjectParameter.defaults }
                Spacer()
                Button("Save Defaults") {
                    do { try EditorSettings.setProjectParameters(rows); error = nil }
                    catch { self.error = String(describing: error) }
                }
            }
        }.padding()
    }
}

/// The project's ERC options: the level of each check (Error Reporting) and the pin/port connection levels (a 17 x 17 grid;
/// a cell sets both directions, as Altium applies an edited pair, and a click steps No Report, Warning, Error, Fatal).
struct ProjectERCOptionsView: View {
    enum Page { case reporting, matrix }
    @Binding var options: ProjectERCOptions
    var page: Page
    var body: some View {
        switch page {
        case .reporting: reporting
        case .matrix: matrix
        }
    }

    private var reporting: some View {
        Group {
            InspectorSection(title: "Violations", note: "\(ProjectERCOptions.violations.count)") {
                InspectorTable(columns: [("Check", nil), ("Report", 130)]) {
                    ForEach(Array(ProjectERCOptions.violations.enumerated()), id: \.element.key) { n, rule in
                        level(n, rule.name, Binding(get: { options.level(for: rule.name) }, set: { options.levels[rule.key] = $0 })).accessibilityIdentifier("erc-level-\(rule.key)")
                    }
                }
            }
            let others = options.levels.keys.filter { key in !ProjectERCOptions.violations.contains { $0.key.caseInsensitiveCompare(key) == .orderedSame } }
                .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
            if !others.isEmpty {
                InspectorSection(title: "Additional Error Types", note: "\(others.count)") {
                    InspectorTable(columns: [("Type", nil), ("Report", 130)]) {
                        ForEach(Array(others.enumerated()), id: \.element) { n, key in
                            level(n, key, Binding(get: { options.levels[key] ?? 0 }, set: { options.levels[key] = $0 }))
                        }
                    }
                    Text("Kept as stored; Swiftium does not check these types yet.").font(.system(size: 10.5)).foregroundStyle(Inspector.label)
                }
            }
        }
    }
    private func level(_ n: Int, _ name: String, _ value: Binding<Int>) -> some View {
        InspectorTableRow(index: n) {
            Text(name).lineLimit(1).truncationMode(.middle).padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
            InspectorPopup(title: name, options: ProjectERCOptions.levelNames, selection: Binding(get: { ProjectERCOptions.levelNames[min(max(value.wrappedValue, 0), 3)] },
                                                                                                set: { value.wrappedValue = ProjectERCOptions.levelNames.firstIndex(of: $0) ?? 0 }))
                .padding(.horizontal, 4).padding(.vertical, 3).frame(width: 130)
        }
    }

    // MARK: Connection matrix

    static let cell: CGFloat = 20
    static let letters = Array("NWEF")
    /// No Report, Warning, Error, Fatal: Altium's green, yellow, orange, red.
    static let colors: [Color] = [Color(red: 0.33, green: 0.72, blue: 0.36), Color(red: 0.98, green: 0.82, blue: 0.2),
                                  Color(red: 0.96, green: 0.55, blue: 0.16), Color(red: 0.86, green: 0.2, blue: 0.18)]
    private var matrix: some View {
        let names = ProjectERCOptions.connectionNames
        return InspectorSection(title: "Connection Matrix") {
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 1) {
                    // Column names read upwards, each over its column.
                    HStack(alignment: .bottom, spacing: 1) {
                        Color.clear.frame(width: 150, height: 1)
                        ForEach(names.indices, id: \.self) { column in
                            // Laid out flat (name from the leading edge), then turned: the name starts at the grid and reads upwards.
                            Text(names[column]).font(.system(size: 10.5)).foregroundStyle(Inspector.label).lineLimit(1).fixedSize()
                                .frame(width: 128, height: Self.cell, alignment: .leading)
                                .rotationEffect(.degrees(-90)).frame(width: Self.cell, height: 128)
                        }
                    }
                    ForEach(names.indices, id: \.self) { row in
                        HStack(spacing: 1) {
                            Text(names[row]).font(.system(size: 10.5)).foregroundStyle(Inspector.label).lineLimit(1)
                                .frame(width: 146, alignment: .trailing).padding(.trailing, 4)
                            ForEach(0...row, id: \.self) { column in cellButton(row, column, names) }
                        }
                    }
                }.padding(.vertical, 2)
            }
            HStack(spacing: 12) {
                ForEach(0..<4, id: \.self) { level in
                    HStack(spacing: 4) { RoundedRectangle(cornerRadius: 3).fill(Self.colors[level]).frame(width: 12, height: 12); Text(ProjectERCOptions.levelNames[level]) }
                }
            }.font(.system(size: 10.5)).foregroundStyle(Inspector.label)
            Text("A cell is the pair in both directions; if a file differs between the two, the worse level applies. Each tap or click steps to the next level.").font(.system(size: 10.5)).foregroundStyle(Inspector.label)
        }
    }
    private func level(_ row: Int, _ column: Int) -> Int {
        Self.letters.firstIndex(of: options.connectionLevel(row: row, column: column)) ?? 0
    }
    private func cellButton(_ row: Int, _ column: Int, _ names: [String]) -> some View {
        let value = level(row, column)
        return Button { options.setConnectionLevel(Self.letters[(value + 1) % 4], row: row, column: column) } label: {
            RoundedRectangle(cornerRadius: 3).fill(Self.colors[value]).frame(width: Self.cell, height: Self.cell)
                .overlay(Text(String(Self.letters[value])).font(.system(size: 9, weight: .semibold)).foregroundStyle(.white.opacity(0.9)))
        }
        .buttonStyle(.plain).help("\(names[row]) – \(names[column]): \(ProjectERCOptions.levelNames[value])")
        .accessibilityLabel("\(names[row]) to \(names[column])").accessibilityValue(ProjectERCOptions.levelNames[value])
        .accessibilityIdentifier("erc-matrix-\(row)-\(column)")
    }
}
