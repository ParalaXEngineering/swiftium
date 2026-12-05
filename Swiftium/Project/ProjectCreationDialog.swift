import Foundation
import Observation
import ParalaXSwiftUI
import SwiftUI
import UniformTypeIdentifiers
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorWorkspace

/// The creation sheet (mockup ProjectTemplateNew): name, location, stackup and board choices, options and the plan.
struct ProjectCreationDialog: View {
    @Bindable var creation: ProjectCreation
    let model: BoardViewModel
    @State private var choosing = false

    var body: some View {
        ModalShell(icon: "folder.badge.plus", subtitle: "From \(creation.template.name)") { Text("Create Project") } trailing: {} content: {
            Form {
                Section {
                    HStack {
                        Image(systemName: "doc.badge.gearshape").foregroundStyle(Inspector.accent).accessibilityHidden(true)
                        Text("Template").fontWeight(.semibold)
                        Text(creation.template.name)
                        Text(creation.folder.deletingLastPathComponent().path == DocumentStore.locator(model.builtInTemplates.path) ? "built in" : creation.folder.path)
                            .font(.caption).foregroundStyle(Inspector.label).lineLimit(1).truncationMode(.head)
                        Spacer(minLength: 8)
                        // Back to Choose a template, in one turn: the shared sheet swaps its content instead of closing.
                        Button("Change…") { Task { model.endProjectCreation(); await model.beginNewProject() } }
                            .disabled(creation.busy).accessibilityIdentifier("template-create-change")
                    }
                }
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Name")
                        TextField("Project name", text: $creation.options.name)
                            .accessibilityLabel("Project name").accessibilityIdentifier("template-create-name")
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Location")
                            Text(creation.location.map { "\($0.lastPathComponent)  \($0.path)" } ?? "No folder chosen")
                                .font(.caption).foregroundStyle(Inspector.label).lineLimit(2).textSelection(.enabled)
                        }
                        Spacer(minLength: 8)
                        Button("Choose…") { choosing = true }
                            .accessibilityLabel("Choose location").accessibilityValue(creation.location?.path ?? "None")
                            .accessibilityIdentifier("template-create-location")
                    }
                }
                Section("Stackup") {
                    chips {
                        ForEach(Array(creation.stackups.enumerated()), id: \.offset) { index, stackup in
                            chip(stackup, selected: creation.options.stackup == stackup.path, id: "template-create-stackup-\(index)") { creation.options.stackup = stackup.path }
                        }
                        chip(nil, selected: creation.options.stackup == nil, id: "template-create-stackup-none") { creation.options.stackup = nil }
                    }
                }
                Section("Board template") {
                    chips {
                        ForEach(Array(creation.boards.enumerated()), id: \.offset) { index, board in
                            chip(board, selected: creation.options.board == board.path, id: "template-create-board-\(index)") { creation.setGenerating(false); creation.options.board = board.path }
                        }
                        chip(title: "Generate", isDefault: false, selected: creation.generateForm != nil, id: "template-create-board-generate") { creation.setGenerating(true) }
                        chip(nil, selected: creation.options.board == nil && creation.generateForm == nil, id: "template-create-board-none") { creation.setGenerating(false); creation.options.board = nil }
                    }
                    if creation.boards.isEmpty { Text("This template has no board templates.").foregroundStyle(Inspector.label) }
                    if let form = creation.generateForm { generateForm(form) }
                }
                Section("Options") {
                    #if os(macOS)
                    Toggle("Initialize a git repository", isOn: $creation.options.gitInit).accessibilityIdentifier("template-create-git")
                    #endif
                    Toggle(creation.template.schematic.sheets.first.map { "Open \($0.name)" } ?? "Open the top sheet", isOn: $creation.openTopSheet).accessibilityIdentifier("template-create-open-sheet")
                }
                Section("Will be created") {
                    VStack(alignment: .leading, spacing: 6) {
                        switch creation.plan {
                        case .success(let paths):
                            ForEach(Array(PlanGroup.groups(paths).enumerated()), id: \.offset) { _, group in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: Self.icon(group.kind)).frame(width: 18).foregroundStyle(Inspector.label)
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(group.title)
                                        if let detail = (group.kind == .board ? creation.generatedNote : nil) ?? group.detail { Text(detail).font(.caption).foregroundStyle(Inspector.label) }
                                    }
                                }
                            }
                        case .failure(let error): Text(error.localizedDescription).foregroundStyle(.red)
                        }
                    }
                    .accessibilityElement(children: .contain).accessibilityIdentifier("template-create-plan")
                }
                if creation.busy { ProgressView("Creating…") }
                if let error = creation.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            .formStyle(.grouped)
            .disabled(creation.busy)
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { model.endProjectCreation() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(creation.busy)
            Button("Create") { Task { await model.createProject(creation) } }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(!creation.canCreate || model.isLoading).accessibilityIdentifier("template-create-confirm")
        }
        .modalSizing(.form)
        .interactiveDismissDisabled(creation.busy)
        .accessibilityIdentifier("template-create-dialog")
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            do { creation.location = try result.get() } catch { creation.error = error.localizedDescription }
        }
    }

    private static func icon(_ kind: PlanGroup.Kind) -> String {
        switch kind {
        case .project: "folder"
        case .sheets: "doc.plaintext"
        case .board: "cpu"
        case .stackup: "square.3.layers.3d"
        case .rules: "checklist"
        case .vias: "circle.circle"
        case .library: "books.vertical"
        case .git: "arrow.triangle.branch"
        case .other: "doc"
        }
    }

    /// A row of chips; scrolls sideways when the entries outgrow the dialog.
    private func chips(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 8) { content() } }
    }

    /// One chip: a resource (its file name, starred when it is the template's default) or None; the selected one is filled.
    private func chip(_ resource: ProjectTemplate.Resource?, selected: Bool, id: String, select: @escaping () -> Void) -> some View {
        chip(title: resource.map { URL(filePath: $0.path).lastPathComponent } ?? "None", isDefault: resource?.isDefault == true, selected: selected, id: id, select: select)
    }

    /// The Generate board form under the chips: a Standard menu, and for a custom size Width, Height and Corner radius in the template's unit.
    @ViewBuilder private func generateForm(_ form: ProjectTemplateViewModel.BoardForm) -> some View {
        Picker("Standard", selection: Binding<BoardGenerator.Standard?> {
            form.mode == .standard ? form.standard : nil
        } set: { standard in
            creation.generateForm?.mode = standard == nil ? .size : .standard
            if let standard { creation.generateForm?.standard = standard }
        }) {
            Text("Custom size").tag(BoardGenerator.Standard?.none)
            ForEach(BoardGenerator.Standard.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
        }
        .accessibilityIdentifier("template-create-generate-standard")
        if form.mode == .size {
            let unit = form.unit.rawValue
            HStack {
                generateField("Width (\(unit))", \.width, "width"); Text("×").foregroundStyle(Inspector.label); generateField("Height (\(unit))", \.height, "height")
            }
            generateField("Corner radius (\(unit))", \.cornerRadius, "radius")
        }
    }

    private func generateField(_ label: String, _ key: WritableKeyPath<ProjectTemplateViewModel.BoardForm, String>, _ id: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(Inspector.label)
            TextField(label, text: Binding { creation.generateForm?[keyPath: key] ?? "" } set: { creation.generateForm?[keyPath: key] = $0 })
                .accessibilityLabel(label).accessibilityIdentifier("template-create-generate-" + id)
        }
    }

    private func chip(title: String, isDefault: Bool, selected: Bool, id: String, select: @escaping () -> Void) -> some View {
        Button(action: select) {
            HStack(spacing: 4) {
                Text(title)
                if isDefault { Image(systemName: "star.fill").font(.caption).foregroundStyle(selected ? .white : .yellow) }
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .foregroundStyle(selected ? .white : .primary)
            .background(Capsule().fill(selected ? Inspector.accent : Color.primary.opacity(0.07)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isDefault ? "\(title), default" : title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}
