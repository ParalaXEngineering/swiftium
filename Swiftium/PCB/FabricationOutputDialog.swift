import Foundation
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace
import UniformTypeIdentifiers
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession

struct FabricationOutputDialog: View {
    let request: FabricationOutputRequest
    @Environment(\.dismiss) private var dismiss
    @State private var document: PCBFabrication?
    @State private var error: String?
    @State private var busy = false
    @State private var exporting = false

    var body: some View {
        ModalShell(icon: "sw.fabrication-outputs", subtitle: URL(filePath: request.path).lastPathComponent) { Text("Fabrication Outputs") } trailing: {} content: {
            Form {
                LabeledContent("PCB", value: URL(filePath: request.path).lastPathComponent)
                Text("X2 Gerber layers, Excellon plated and non-plated drills and slots, and a Gerber job file. Millimetres, 4.6 precision, board origin.")
                Text("Uses saved copper pours. Text and other fidelity warnings appear after preparing.")
                Text("Unused inner-layer lands are retained. Review fabrication artwork against your OutJob policy.")
                if let warnings = document?.warnings, !warnings.isEmpty {
                    Section("Warnings (\(warnings.count))") {
                        ForEach(warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").textSelection(.enabled) }
                    }
                }
                if busy { ProgressView("Preparing fabrication outputs…") }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(busy)
            Button(document == nil ? "Export…" : "Export Anyway") { Task { await output() } }.buttonStyle(ModalButtonStyle(prominent: true))
                .disabled(busy).accessibilityIdentifier("fabrication-output-confirm")
        }
        .modalSizing(.form)
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $exporting) {
            if let document {
                DurableExportDialog(name: URL(filePath: request.path).deletingPathExtension().lastPathComponent + "-Fabrication",
                    write: { url in try await Task.detached { try document.write(to: url) }.value }, completed: { dismiss() })
            }
        }
    }

    @MainActor private func output() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            // Reuse a document whose warnings the user has already seen.
            let seen = document != nil
            if !seen { document = try await request.output() }
            exporting = seen || document?.warnings.isEmpty == true
        }
        catch { self.error = String(describing: error) }
    }
}
