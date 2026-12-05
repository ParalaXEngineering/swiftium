import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession

struct ProjectFindView: View {
    @Bindable var dialog: ProjectFindDialog
    let model: BoardViewModel
    @FocusState private var finding: Bool
    var body: some View {
        ModalShell(icon: "sw.search", subtitle: dialog.path != nil && dialog.currentSheet ? "Current sheet" : "Whole project") {
            Text(dialog.replacing ? "Replace in Project" : "Find in Project")
        } trailing: {} content: {
          VStack(alignment: .leading, spacing: 12) {
            TextField("Find", text: $dialog.text).focused($finding).accessibilityIdentifier("project-find-text")
            if dialog.replacing { TextField("Replace with", text: $dialog.replacement) }
            HStack {
                Toggle("Match case", isOn: $dialog.matchCase); Toggle("Whole word", isOn: $dialog.wholeWord)
            }
            if dialog.path != nil {
                Picker("Scope", selection: $dialog.currentSheet) { Text("Project").tag(false); Text("Current sheet").tag(true) }.pickerStyle(.segmented)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130))], alignment: .leading) {
                ForEach(ProjectTextKind.allCases, id: \.self) { kind in
                    Toggle(kind.title, isOn: Binding(get: { dialog.kinds.contains(kind) }, set: { if $0 { dialog.kinds.insert(kind) } else { dialog.kinds.remove(kind) } }))
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(dialog.matches.enumerated()), id: \.offset) { _, match in
                        Button { model.reveal(match, in: dialog.session.url); model.projectFind = nil } label: {
                            VStack(alignment: .leading) {
                                Text("\(URL(filePath: match.path).lastPathComponent) · \(match.kind.title) · \(match.occurrences) matches").font(.caption).foregroundStyle(.secondary)
                                Text(match.value).lineLimit(3)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                    }
                }
            }.frame(minHeight: 100)
            if let plan = dialog.plan { ProjectChangesView(plan: plan) }
            if let message = dialog.message { Text(message).font(.caption).textSelection(.enabled) }
          }.padding(20)
        } footer: {
            Spacer(minLength: 8)
            Button("Close", role: .cancel) { model.projectFind = nil }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            if dialog.replacing { Button("Replace All") { model.applyProjectFind(dialog) }.buttonStyle(ModalButtonStyle(prominent: false)).disabled(!dialog.canApply) }
            Button(dialog.replacing ? "Preview" : "Find") { Task { await dialog.refresh() } }.buttonStyle(ModalButtonStyle(prominent: true))
                .keyboardShortcut(.defaultAction).disabled(dialog.text.isEmpty)
        }.modalSizing(.form).disabled(dialog.busy).interactiveDismissDisabled(dialog.busy)
        .task { finding = true }
    }
}

private struct ProjectChangesView: View {
    let plan: ProjectTextPlan
    var body: some View {
        VStack(alignment: .leading) {
            Text("Preview · \(plan.changes.count) change\(plan.changes.count == 1 ? "" : "s") in \(plan.paths.count) sheet\(plan.paths.count == 1 ? "" : "s")").font(.caption).bold()
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(Array(plan.changes.enumerated()), id: \.offset) { _, change in
                        Text("\(URL(filePath: change.path).lastPathComponent) · \(change.name): \(change.before ?? "(absent)") → \(change.after ?? "(removed)")").font(.caption).textSelection(.enabled)
                    }
                }
            }.frame(maxHeight: 100)
        }
    }
}

private extension ProjectTextKind {
    var title: String {
        switch self {
        case .text: "Text"
        case .designator: "Designators"
        case .comment: "Comments"
        case .parameter: "Parameter values"
        case .netLabel: "Net labels"
        case .port: "Ports"
        case .powerPort: "Power ports"
        }
    }
}
