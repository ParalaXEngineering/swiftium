import Foundation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

// MARK: Outputs page (mockup ProjectTemplateOutputs)

extension ProjectTemplateViewModel {
    /// The Outputs tab's own editor model for an entry, on the job file opened as a lone-document project (what an OutJob
    /// opened alone is): no sources, variants or output folder, so it edits the job's settings and generates nothing.
    public func outputsModel(_ row: OutputRow, store: DocumentStore = .shared) async throws -> OutputsModel {
        let project = try await ProjectSession.open(document: url.appending(path: row.path), store: store)
        guard let tab = project.references.first.flatMap({ DocumentTab(project: project.url, reference: $0) }) else {
            throw CommandError.refused(reason: "Cannot open \(row.name)")
        }
        let model = OutputsModel(tab: tab, project: project)
        model.start(store: store)
        return model
    }

    /// Opens the editor model of every readable entry not open yet, the selected one first (picked again after each open), and
    /// keeps them while the tab is open (`outputJobs`), so picking a job shows its editor at once; an entry gone from the
    /// manifest has its model stopped. The browser runs it after each load.
    public func openOutputJobs(store: DocumentStore = .shared) async {
        let listed = Set(outputRows.map(\.path))
        for (path, job) in outputJobs where !listed.contains(path) { (try? job.get())?.cancel(); outputJobs[path] = nil }
        while !Task.isCancelled, !isClosed {
            let due = outputRows.filter { $0.job != nil && outputJobs[$0.path] == nil }
            guard let row = due.first(where: { $0.index == outputPage.selection }) ?? due.first else { return }
            let result: Result<OutputsModel, Error>
            do { result = .success(try await outputsModel(row, store: store)) } catch { result = .failure(error) }
            // Closed meanwhile, or another run opened it first.
            if isClosed || outputJobs[row.path] != nil { (try? result.get())?.cancel(); continue }
            outputJobs[row.path] = result
        }
    }

    /// The selected entry is readable and its editor model is not open yet (the window bar says Loading...).
    public var outputLoading: Bool { outputRows.first { $0.index == outputPage.selection }.map { $0.job != nil && outputJobs[$0.path] == nil } ?? false }

    func closeOutputJobs() {
        for job in outputJobs.values { (try? job.get())?.cancel() }
        outputJobs = [:]
    }

    /// The template is edited in place: an entry's job edits are written to its file once queued edits land (the page calls
    /// it as the job turns dirty and when its editor goes), then the page's facts are read again. `close` stops the model.
    /// Writes under the template folder's lease like the other template writers; a refused save shows as the template's
    /// `error` (set after the load, which clears it) because the editor that showed it may be gone.
    public func saveOutputJob(_ job: OutputsModel, close: Bool = false) async {
        let lease = DocumentStore.Owner.make()
        scopes.share(covering: url.path, for: lease)
        defer { scopes.release(lease) }
        if let saved = await job.saveIfDirty() {
            await load()
            if !saved { error = "Cannot save \(job.tab.file): \(job.error ?? "the save was refused")" }
        }
        if close { job.cancel() }
    }

    /// The page's state: each entry's `.OutJob` read (by manifest path) and the selection (an index in `outputs`).
    public struct OutputPage {
        public var reads: [String: ProjectTemplate.OutputRead] = [:]
        public var selection: Int?

        /// Publishes a load's read: the selection stays while its entry exists, else the first.
        mutating func read(_ reads: [String: ProjectTemplate.OutputRead], outputs: [ProjectTemplate.Resource]) {
            self.reads = reads
            if !(selection.map { outputs.indices.contains($0) } ?? false) { selection = outputs.indices.first }
        }
    }

    /// One row of the list: a manifest entry (`index` in `outputs`) and its parsed job.
    public struct OutputRow: Identifiable {
        public let index: Int, path: String, include: Bool, isDefault: Bool
        public let read: ProjectTemplate.OutputRead?
        public var id: Int { index }
        public var name: String { (path as NSString).lastPathComponent }
        /// Not read yet (the load that lists it is publishing) or unreadable.
        public var error: String? { read == nil ? "Not read" : read?.error }
        public var job: OutputJob? { read?.job }
        /// Every output of every group, in file order.
        public var outputs: [OutputJob.Output] { job?.groups.flatMap(\.outputs) ?? [] }
        /// "6 outputs".
        public var countText: String { "\(outputs.count) output\(outputs.count == 1 ? "" : "s")" }
    }

    public var outputRows: [OutputRow] {
        (template?.outputs ?? []).enumerated().map { index, entry in
            OutputRow(index: index, path: entry.path, include: entry.include, isDefault: entry.isDefault == true, read: outputPage.reads[entry.path])
        }
    }

    /// The Outputs page's summary cells. Creation copies every included job (`ProjectTemplate.createProject`).
    public var outputSummary: [(name: String, value: String)] {
        let rows = outputRows, active = rows.filter(\.include), selected = rows.first { $0.index == outputPage.selection }
        return [("Outputs", "\(active.count) active job\(active.count == 1 ? "" : "s") of \(rows.count)"),
                ("Selection", selected.map { row in row.job == nil ? "Unreadable" : "\(row.name) · \(row.countText) · \(row.outputs.count { $0.enabled }) enabled" } ?? "None"),
                ("Format", ".OutJob"),
                ("Copied at creation", "\(active.count) file\(active.count == 1 ? "" : "s")"),
                ("Modified", modified.map { RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: .now) } ?? "—")]
    }
}
