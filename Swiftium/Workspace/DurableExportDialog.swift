import Foundation
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import UniformTypeIdentifiers
import SwiftiumSession

/// Keep the picked folder's grant alive until the shared writer finishes.
struct DurableExportDialog: View {
    @State var name: String
    let write: @Sendable (URL) async throws -> Void
    let completed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        ModalShell(icon: "sw.export", subtitle: "Choose a folder") { Text("Save Output") } trailing: {} content: {
            Form {
                TextField("Name", text: $name)
                Text("Choose a destination folder. Existing files are kept; choose a new name to export again.")
                if busy { ProgressView("Saving…") }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }.disabled(busy)
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(busy)
            Button("Choose Folder…") { choosing = true }.buttonStyle(ModalButtonStyle(prominent: true))
                .disabled(busy || name.isEmpty || name == "." || name == ".." || name.contains("/") || name.contains(":"))
        }
        .modalSizing(.form)
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            Task { @MainActor in
                do {
                    let folder = try result.get(), granted = folder.startAccessingSecurityScopedResource()
                    defer { if granted { folder.stopAccessingSecurityScopedResource() } }
                    busy = true; error = nil
                    defer { busy = false }
                    try await write(folder.appending(path: name))
                    dismiss(); completed()
                } catch { self.error = String(describing: error) }
            }
        }
    }
}
