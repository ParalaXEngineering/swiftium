import Foundation
import Observation
import SwiftiumSession

/// DF-134: the window's opens and saves refused by an interrupted save (`InterruptedSave`), asked one file at a time. The user
/// restores the backup or keeps the file (`choose`), then the refused opens run again; a refused save is saved again by the
/// user. Cancel changes nothing: the file stays closed or unsaved.
@MainActor @Observable public final class InterruptedSavePrompt {
    public struct Request: Identifiable {
        public let id = UUID()
        /// The latest report for the file (a later one replaces a stale one).
        public internal(set) var save: InterruptedSave
        /// URLs whose security scope the refused call had started (a picked file): started again around `resolve`.
        var access: [URL]
        /// The refused opens, run again once decided; none for a save.
        var retries: [@MainActor () async -> Void]
        /// Only saves were refused: the user saves again.
        public var isSave: Bool { retries.isEmpty }
    }
    /// The first file waiting for a decision (one sheet at a time).
    public var request: Request? { requests.first }
    public private(set) var isResolving = false
    /// Why the last choice was refused (the file changed since, or the restore failed).
    public private(set) var error: String?
    private var requests: [Request] = []
    @ObservationIgnored private let scopes: SecurityScopes

    public init(scopes: SecurityScopes = .shared) { self.scopes = scopes }

    /// Asks about `error` when it is an interrupted save, else does nothing. `retry`: the open to run again once decided (nil
    /// for a save); `access`: URLs whose security scope that open started and has released since. A file already asked
    /// about takes the new report and gathers the retries.
    public func offer(_ error: any Error, access: [URL] = [], retry: (@MainActor () async -> Void)? = nil) {
        guard let save = InterruptedSave(error) else { return }
        let index = requests.firstIndex { $0.save.file.standardizedFileURL == save.file.standardizedFileURL } ?? {
            requests.append(Request(save: save, access: [], retries: [])); return requests.count - 1
        }()
        if requests[index].save != save { requests[index].save = save; if index == 0 { self.error = nil } }
        requests[index].access += access
        if let retry { requests[index].retries.append(retry) }
    }

    /// Applies `choice` to the asked file, with its security scopes held, then runs its refused opens again. A refusal (the
    /// file changed since it was reported) keeps the prompt and shows why.
    public func choose(_ choice: InterruptedSave.Choice) async {
        guard let asked = requests.first, !isResolving else { return }
        isResolving = true
        let owner = DocumentStore.Owner.make()
        scopes.share(covering: asked.save.file.path, for: owner)
        for url in asked.access where SecurityScopedAccess.platform.start(url) { scopes.hold(url, for: owner) }
        let result = await Result { try await asked.save.resolve(choice) }
        var stillPending = true
        if case .failure(let failure) = result {
            error = readableError(String(describing: failure))
            // The file may have changed since the report: take the fresh report, or drop the request when nothing is pending.
            // Scopes are still held for the inspection.
            do {
                if let fresh = try await InterruptedSave.pending(at: asked.save.file) {
                    if let index = requests.firstIndex(where: { $0.id == asked.id }), requests[index].save != fresh { requests[index].save = fresh }
                } else { stillPending = false }
            } catch {} // the inspection failed too: keep asking
        }
        scopes.release(owner)
        isResolving = false
        if case .failure = result, stillPending { return }
        // Offers made meanwhile joined this request (appended only): its latest retries run.
        let done = requests.removeFirst()
        error = nil
        for retry in done.retries { await retry() }
    }

    /// Cancel: nothing changes; the next file waiting is asked.
    public func cancel() {
        guard !isResolving, !requests.isEmpty else { return }
        requests.removeFirst(); error = nil
    }
}
