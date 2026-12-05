import SwiftiumModel
import SwiftiumSession
import SwiftiumDerived
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace

/// Main-area overview of the selected project, with its document tabs kept open. Derived from the opened project.
struct ProjectSummary: View {
    let project: BoardViewModel.OpenProject
    let error: String?
    let notice: (text: String, warnings: [String])?
    @Bindable var draft: ProjectParametersDraft

    var body: some View {
        Form {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
            if let notice {
                Label(notice.text, systemImage: "checkmark.circle").foregroundStyle(.green).textSelection(.enabled)
                ForEach(Array(notice.warnings.enumerated()), id: \.offset) { _, warning in
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                }
            }
            // The window title names the project; Project Properties is in the bar's cluster (one place on screen).
            Section("Project") {
                LabeledContent("File") { Text(project.url.path).textSelection(.enabled).lineLimit(3) }
            }
            Section("Documents") {
                Grid(alignment: .trailing, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("Kind").gridColumnAlignment(.leading)
                        Text("Total"); Text("Found"); Text("Missing"); Text("Ambiguous")
                    }
                    .foregroundStyle(.secondary)
                    ForEach(EditorShell.DocumentKind.allCases) { kind in
                        let rows = project.references.filter { EditorShell.DocumentKind($0.kind) == kind }
                        if !rows.isEmpty {
                            GridRow {
                                Label(kind.rawValue, icon: kind.symbol)
                                Text("\(rows.count)")
                                Text("\(rows.count { $0.status == .found })")
                                Text("\(rows.count { $0.status == .missing })")
                                Text("\(rows.count { $0.status == .ambiguous })")
                            }
                        }
                    }
                }
                .monospacedDigit()
            }
            // Variants apply to a PrjPcb only (not free documents, not a LibPkg).
            if project.isBoardProject {
                Section("Variants") {
                    LabeledContent("Base design", value: "As drawn")
                    ForEach(project.variants, id: \.self) { name in
                        let column = project.variantMatrix?.variants.first { $0.name == name }
                        LabeledContent(name, value: column.map { $0.parsed ? "\($0.notFitted) Not Fitted" : "Cannot be parsed" } ?? "Compiling…")
                    }
                }
            }
            // A lone library or a project without schematics has no Schematic section.
            if !project.session.sheets.isEmpty { Section("Schematic") {
                LabeledContent("Top sheet", value: project.sheetTree?.first?.name ?? "Loading…")
                if let failure = project.compileFailure {
                    LabeledContent("Compile", value: "Failed: \(failure)" + (project.isStale ? " (last good compile shown, stale)" : ""))
                }
                if let nets = project.compiled?.netList {
                    LabeledContent("Buses", value: "\(nets.buses.count)")
                    LabeledContent("Harnesses", value: "\(nets.harnesses.count)")
                    LabeledContent("Power ports", value: "\(nets.power.count)")
                    LabeledContent("Named nets", value: "\(nets.named.count)")
                } else if project.compileFailure == nil {
                    LabeledContent("Nets", value: "Loading…")
                }
            } }
            // Edits the project's parameter rows through the shared draft; ERC options stay in the modal.
            if project.isBoardProject, let model = draft.model {
                let locked = draft.busy || draft.editor == nil || model.isLoading
                Section("Parameters (\(draft.rows.count))") {
                    ProjectParameterTable(rows: $draft.rows).labelsHidden().disabled(locked)
                    if model.isLoading && !draft.busy {
                        Text("Project parameters can be viewed while loading. Wait for the current file or project update to finish before applying changes.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Undo") { Task { await draft.save(history: false) } }.disabled(locked || draft.undoCount == 0 || draft.dirty || draft.needsSave)
                        Button("Redo") { Task { await draft.save(history: true) } }.disabled(locked || draft.redoCount == 0 || draft.dirty || draft.needsSave)
                        Spacer()
                        if draft.dirty {
                            Button("Revert") { Task { await draft.cancel() } }.disabled(draft.busy).accessibilityIdentifier("project-summary-parameters-revert")
                            Button("Apply") { Task { await draft.save() } }.buttonStyle(.borderedProminent).disabled(locked).accessibilityIdentifier("project-summary-parameters-apply")
                        }
                    }
                }
                .buttonStyle(.bordered)
            }
            let problems = project.references.filter { $0.status != .found || $0.issue != nil }
            Section("Problems (\(problems.count + project.session.problems.count))") {
                ForEach(problems, id: \.section) { reference in
                    LabeledContent(reference.path.isEmpty ? reference.section : reference.path) {
                        Text(reference.issue ?? reference.status.rawValue.capitalized).textSelection(.enabled)
                    }
                }
                ForEach(Array(project.session.problems.enumerated()), id: \.offset) { _, problem in Text(problem).textSelection(.enabled) }
                if problems.isEmpty && project.session.problems.isEmpty { Text("No missing or problem references.").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        // On the Form: a lazy row's task would wait for it to scroll into view.
        .task(id: project.session.parameters) { await draft.load() }
        .accessibilityIdentifier("project-summary")
    }
}
