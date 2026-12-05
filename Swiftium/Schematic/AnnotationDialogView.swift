import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorSchematic
import SwiftiumSession
import SwiftiumEditorWorkspace

struct AnnotationDialogView: View {
    @Bindable var dialog: AnnotationDialog
    let model: BoardViewModel
    var body: some View {
        ModalShell(icon: "sw.annotate", subtitle: dialog.currentSheet ? "Current sheet" : "All sheets in project") {
            Text(dialog.resetOnly ? "Reset Annotation" : "Annotate")
        } trailing: {} content: {
          VStack(alignment: .leading, spacing: 12) {
            Picker("Processing order", selection: $dialog.order) {
                ForEach(AnnotationOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Scope", selection: $dialog.currentSheet) {
                Text("All sheets in project").tag(false)
                Text("Current sheet").tag(true)
            }
            .pickerStyle(.segmented)
            // In the body, not the footer: four capsules do not fit the form's narrowest width.
            HStack {
                Button("Reset All") { Task { await dialog.resetAll() } }
                Button("Update Changes List") { Task { await dialog.update() } }
            }.buttonStyle(ModalButtonStyle(prominent: false))
            HStack { Text("Current").frame(maxWidth: .infinity, alignment: .leading); Text("New").frame(maxWidth: .infinity, alignment: .leading); Text("Sheet").frame(maxWidth: .infinity, alignment: .leading) }
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(Array((dialog.plan?.changes ?? []).enumerated()), id: \.offset) { _, change in
                        HStack {
                            Text(change.current).frame(maxWidth: .infinity, alignment: .leading)
                            Text(change.proposed).frame(maxWidth: .infinity, alignment: .leading)
                            Text(URL(filePath: change.path).lastPathComponent).frame(maxWidth: .infinity, alignment: .leading)
                        }.font(.caption).textSelection(.enabled)
                    }
                }
            }.frame(minHeight: 130)
            if let message = dialog.message { Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).accessibilityIdentifier("annotation-message") }
          }.padding(20)
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel", role: .cancel) { model.annotation = nil }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Button("Accept") { model.acceptAnnotation(dialog) }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).disabled(!dialog.canAccept)
        }
        .modalSizing(.form).disabled(dialog.busy)
        .interactiveDismissDisabled(dialog.busy)
        .task { await dialog.refresh() }
    }
}
