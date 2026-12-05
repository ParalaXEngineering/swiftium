import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditor
import SwiftiumSession

/// DF-134: the window's question after an interrupted save left a file different from its backup: restore the backup or keep
/// the file. No default action: Return never picks one of the two.
struct InterruptedSaveSheet: View {
    let prompt: InterruptedSavePrompt
    let request: InterruptedSavePrompt.Request

    var body: some View {
        let save = request.save
        ModalShell(icon: "sw.history-marker", subtitle: save.file.lastPathComponent) { Text("Interrupted Save") } trailing: {} content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("The last save of this file was interrupted (Swiftium quit or the save failed), and the file now differs from the copy kept before that save. The file may be damaged, or another app may have changed it since.")
                    Text(details(save))
                    if request.isSave { Text("After you choose, save again.") }
                    Text("Restore Backup replaces the file with the version from before the interrupted save. Keep File keeps the file as it is and deletes the backup.")
                        .foregroundStyle(Inspector.label)
                    if let error = prompt.error {
                        Text(error).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("interrupted-save-error")
                    }
                }
                .font(.body).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
        } footer: {
            if prompt.isResolving { ProgressView().controlSize(.small).accessibilityLabel("Applying your choice") }
            Spacer(minLength: 8)
            Button("Cancel", role: .cancel) { prompt.cancel() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
                .accessibilityHint("Leaves the file and its backup unchanged.").accessibilityIdentifier("interrupted-save-cancel")
            Button("Keep File") { choose(.keepFile) }.buttonStyle(ModalButtonStyle(prominent: false))
                .accessibilityHint("Keeps the file as it is and deletes the backup.").accessibilityIdentifier("interrupted-save-keep")
            Button("Restore Backup") { choose(.restoreBackup) }.buttonStyle(ModalButtonStyle(prominent: false))
                .accessibilityHint("Replaces the file with the version from before the interrupted save.").accessibilityIdentifier("interrupted-save-restore")
        }
        .disabled(prompt.isResolving)
        .frame(minWidth: 420, idealWidth: 500, minHeight: 320, idealHeight: 380)
        .interactiveDismissDisabled(prompt.isResolving)
        .accessibilityElement(children: .contain).accessibilityIdentifier("interrupted-save-sheet")
    }

    private func details(_ save: InterruptedSave) -> String {
        var text = "The file is \(save.fileSize.formatted()) bytes; the backup is \(save.backupSize.formatted()) bytes."
        if let began = save.savedAt { text += " The save began \(began.formatted(date: .abbreviated, time: .standard))." }
        return text
    }
    private func choose(_ choice: InterruptedSave.Choice) { Task { await prompt.choose(choice) } }
}

extension View {
    /// Presents the window's interrupted-save question (DF-134); a swipe away cancels it like Cancel.
    func interruptedSavePrompt(_ prompt: InterruptedSavePrompt) -> some View {
        sheet(item: Binding(get: { prompt.request }, set: { if $0 == nil { prompt.cancel() } })) { InterruptedSaveSheet(prompt: prompt, request: $0) }
    }
}
