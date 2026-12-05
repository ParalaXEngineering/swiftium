import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumEditor

struct PCBComponentChooser: View {
    let request: PCBComponentNavigationRequest
    let model: BoardViewModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ModalShell(icon: "sw.pcb-document", subtitle: "Choose a board") { Text("Show in PCB") } trailing: {} content: {
            List(request.destinations) { destination in
                Button {
                    model.choosePCBComponent(destination, request: request); dismiss()
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(destination.tab.file).font(.headline)
                        Text(destination.reference).foregroundStyle(.primary)
                        if (request.destinations.count { $0.tab == destination.tab }) > 1 { Text(destination.position).font(.caption).foregroundStyle(.secondary) }
                        if request.destinations.contains(where: { $0.tab.path != destination.tab.path && $0.tab.file == destination.tab.file }) {
                            Text(destination.tab.path).font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain)
            }
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { model.pcbNavigation = nil; dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
        }.modalSizing(.form)
    }
}
