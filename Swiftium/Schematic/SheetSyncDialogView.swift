import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorSchematic
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorWorkspace

/// Design > Synchronize Sheet Entries and Ports: each difference with a checkbox and its direction, then Apply.
struct SheetSyncDialogView: View {
    @Bindable var dialog: SheetSyncDialog
    let model: BoardViewModel
    var body: some View {
        ModalShell(icon: "arrow.left.arrow.right.square", subtitle: URL(filePath: dialog.child).lastPathComponent) {
            Text("Synchronize Sheet Entries and Ports")
        } trailing: {} content: {
          VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Sheet entry").frame(maxWidth: .infinity, alignment: .leading)
                Text("Direction").frame(width: 150, alignment: .leading)
                Text("Port").frame(maxWidth: .infinity, alignment: .leading)
            }.font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(dialog.rows) { row in
                        HStack {
                            Toggle(isOn: Binding(get: { dialog.checked.contains(row.id) },
                                                 set: { if $0 { dialog.checked.insert(row.id) } else { dialog.checked.remove(row.id) } })) {
                                Text(row.entry.map { "\($0) (\(Self.name(row.entryType)))" } ?? "Missing").frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if dialog.hasBothDirections(row) {
                                Picker("Direction", selection: Binding(get: { dialog.direction(row) }, set: { dialog.toPort[row.id] = $0 })) {
                                    Text("Entry -> Port").tag(true)
                                    Text("Port -> Entry").tag(false)
                                }.labelsHidden().frame(width: 150)
                            } else {
                                Text(row.port == nil ? "Add port" : "Add entry").frame(width: 150, alignment: .leading)
                            }
                            if row.entry != nil, row.port == nil, case let ports = dialog.unmatchedPorts(for: row), !ports.isEmpty {
                                Picker("Port", selection: Binding(get: { dialog.pairs[row.id] ?? "" }, set: { dialog.pairs[row.id] = $0.isEmpty ? nil : $0 })) {
                                    Text("New port").tag("")
                                    ForEach(ports, id: \.self) { Text($0).tag($0) }
                                }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Text(row.port.map { "\($0) (\(Self.name(row.portType)))" } ?? "Missing").frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }.font(.caption)
                    }
                }
            }.frame(minHeight: 130)
            if let message = dialog.message { Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
          }.padding(20)
        } footer: {
            Button("Refresh") { Task { await dialog.refresh() } }.buttonStyle(ModalButtonStyle(prominent: false))
            Spacer(minLength: 8)
            Button("Cancel", role: .cancel) { model.sheetSync = nil }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Button("Apply") { Task { if await dialog.apply(), model.sheetSync === dialog { model.sheetSync = nil } } }
                .buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).disabled(!dialog.canApply)
        }
        .modalSizing(.form).disabled(dialog.busy)
        .interactiveDismissDisabled(dialog.busy)
        .task { await dialog.refresh() }
    }

    static func name(_ type: SchematicIOType?) -> String {
        switch type {
        case .unspecified?: "Unspecified"
        case .output?: "Output"
        case .input?: "Input"
        case .bidirectional?: "Bidirectional"
        case nil: "Other"
        }
    }
}
