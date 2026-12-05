import Foundation
import SwiftiumEditor
import ParalaXSwiftUI
import SwiftUI
import SwiftiumSession
import SwiftiumEditorWorkspace
#if os(iOS)
import UIKit
#endif

extension BoardViewModel {
    func offerRecovery() async {
        guard let recovery = await store.recovery else { return }
        do {
            let candidates = try await recovery.candidates()
            for candidate in candidates {
                guard let bookmark = candidate.bookmark else { continue }
                var stale = false
                #if os(macOS)
                let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
                #else
                let options: URL.BookmarkResolutionOptions = []
                #endif
                if let url = try? URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale), url.startAccessingSecurityScopedResource() {
                    projectScopes.hold(url, for: recoveryOwner)
                }
            }
            recoveryCandidates = try await recovery.candidates()
            let failures = await recovery.failures
            if !failures.isEmpty {
                self.error = "Cannot read recovery snapshots: " + failures.keys.sorted().map { "\($0): \(failures[$0]!)" }.joined(separator: "\n")
            }
        } catch { self.error = "Cannot read recovery snapshots: \(error)" }
    }
    func decideRecovery(_ candidate: RecoveryCandidate, recover: Bool) async {
        guard let recovery = await store.recovery else { return }
        do {
            if recover {
                let url = URL(filePath: candidate.path)
                if url.pathExtension.lowercased() == "prjpcb" {
                    await openFile(url)
                    guard let editor = await projectParameterEditor(for: url) else { return }
                    try await editor.recover(from: recovery)
                    // Parameter edits save through the existing dialog; the recovered draft remains dirty on failure.
                    recoveredProjectParameters = url
                } else {
                    try await store.recover(at: url)
                    await openFile(url)
                }
            } else { try await recovery.discard(path: candidate.path) }
            recoveryCandidates.removeAll { $0.path == candidate.path }
            if recoveryCandidates.isEmpty { projectScopes.release(recoveryOwner) }
        } catch { self.error = "Cannot recover \(URL(filePath: candidate.path).lastPathComponent): \(error)" }
    }
    func snapshotUnsavedWork() async {
        #if os(iOS)
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save recovery", expirationHandler: nil)
        defer { if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) } }
        #endif
        do { try await store.snapshotUnsavedWork() }
        catch { self.error = "Cannot snapshot unsaved work: \(error)" }
    }
}

struct RecoveryView: View {
    @Bindable var model: BoardViewModel
    @State private var working = false
    var body: some View {
        ModalShell(icon: "sw.history-marker", subtitle: "\(model.recoveryCandidates.count) unsaved snapshot(s)") { Text("Recover Unsaved Work") } trailing: {} content: {
          VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                ForEach(model.recoveryCandidates) { candidate in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(URL(filePath: candidate.path).lastPathComponent).font(.headline)
                        Text(candidate.path).font(.caption).textSelection(.enabled)
                        Text(candidate.date, style: .date)
                        if candidate.damaged { Text("This recovery snapshot is damaged. Discard keeps its bytes in a .damaged file.") }
                        if candidate.externalChange {
                            Text("The file changed or is unavailable since this snapshot. Recovery will refuse to overwrite it. Restore the original file and relaunch to recover, or discard the snapshot.")
                        }
                        HStack {
                            Button("Recover") { decide(candidate, recover: true) }.disabled(candidate.damaged).accessibilityIdentifier("recover-work")
                            Button("Discard", role: .destructive) { decide(candidate, recover: false) }.accessibilityIdentifier("discard-recovery")
                        }.disabled(working)
                    }.padding(.vertical, 8)
                }
            }
            if let error = model.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
          }.padding(24)
        } footer: {
            Text("Recover or discard each snapshot to continue.")
            Spacer(minLength: 0)
        }
        .modalSizing(.form)
        .interactiveDismissDisabled()
    }
    private func decide(_ candidate: RecoveryCandidate, recover: Bool) {
        working = true
        Task { await model.decideRecovery(candidate, recover: recover); working = false }
    }
}
