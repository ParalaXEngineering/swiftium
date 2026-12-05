import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession

/// A project template tab's Outputs page (mockup ProjectTemplateOutputs): the template's `.OutJob` entries and the selected job
/// in the Outputs tab's `OutJobEditor` (its settings edited and saved in place; nothing generated); the job's and the page's
/// facts are the window's selection bar. Facts come from each file's read in the tab's load (again after each save).
struct ProjectTemplateOutputsPage: View {
    @Bindable var model: ProjectTemplateViewModel
    typealias Row = ProjectTemplateViewModel.OutputRow

    var body: some View {
        list(model.outputRows).accessibilityIdentifier("template-outputs-page")
    }

    private func list(_ rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Output jobs").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(".OutJob files of the template").font(.system(size: 11)).foregroundStyle(Inspector.label)
            if rows.isEmpty { Text("No output jobs.").font(.system(size: 12)).foregroundStyle(Inspector.label).padding(.top, 8) }
            ScrollView { VStack(alignment: .leading, spacing: 4) { ForEach(rows) { row($0) } } }
        }
        .padding(12).background(Inspector.panel)
    }

    private func row(_ row: Row) -> some View {
        let selected = model.outputPage.selection == row.index
        return Button { model.outputPage.selection = row.index } label: {
            HStack(spacing: 8) {
                Image(systemName: row.include ? "checkmark.square" : "square").foregroundStyle(Inspector.label).accessibilityLabel(row.include ? "Included" : "Not included")
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).font(.system(size: 12)).lineLimit(1)
                    if let error = row.error { Text(error).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2) }
                    else { Text(row.countText).font(.system(size: 11)).foregroundStyle(Inspector.label).lineLimit(1) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if row.isDefault { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("Default") }
            }
            .padding(.horizontal, 8).frame(minHeight: 40).contentShape(Rectangle())
            .background(selected ? Inspector.tint : Inspector.track, in: RoundedRectangle(cornerRadius: 6))
            .opacity(row.include ? 1 : 0.6)
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("template-output-row-\(row.index)")
    }

}

/// The Outputs page's detail in the browser's page view: the selected job in the Outputs tab's `OutJobEditor`.
struct ProjectTemplateOutputDetail: View {
    @Bindable var model: ProjectTemplateViewModel

    var body: some View { detail(model.outputRows.first { $0.index == model.outputPage.selection }) }

    @ViewBuilder private func detail(_ row: ProjectTemplateViewModel.OutputRow?) -> some View {
        if let row, row.job != nil {
            // Creation copies every included job into the new project.
            VStack(alignment: .leading, spacing: 0) {
                Text((row.include ? "Copied into every new project made from the template." : "Not included: new projects made from the template do not get it.")
                     + " Edits are saved to the template's file. Generation is off: a template has no sources, variants or output folder.")
                    .font(.system(size: 11)).foregroundStyle(Inspector.label).padding(.horizontal, 14).padding(.top, 8)
                    .accessibilityIdentifier("template-output-note")
                TemplateOutJobEditor(model: model, row: row)
            }
            .id(row.path).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityElement(children: .contain).accessibilityIdentifier("template-output-detail")
        } else if let row {
            Text(row.error ?? "").foregroundStyle(.red).font(.system(size: 12)).textSelection(.enabled).padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).accessibilityIdentifier("template-output-detail")
        } else {
            Text("Select an output job.").foregroundStyle(Inspector.label)
        }
    }
}

/// The Outputs tab's `OutJobEditor` on the template's file (`ProjectTemplateViewModel.outputJobs`, opened ahead and kept while
/// the tab is open): no variants, no ERC, and no generate command (those are the project window's toolbar and bar). Each new
/// dirty version is saved in place once, and again when another job or page is shown. Until the job is open the area stays
/// empty and the window bar says Loading….
private struct TemplateOutJobEditor: View {
    let model: ProjectTemplateViewModel
    let row: ProjectTemplateViewModel.OutputRow
    /// The last version a save was tried for: a refused save is not retried until the next edit.
    @State private var saved: VersionToken?

    var body: some View {
        switch model.outputJobs[row.path] {
        case .success(let job)?:
            OutJobEditor(model: job, variants: [], ercErrors: nil, canChooseFolder: false)
                .onChange(of: job.dirty && !job.busy, initial: true) { _, due in
                    guard due, job.version != saved else { return }
                    saved = job.version
                    Task { await model.saveOutputJob(job) }
                }
                .onDisappear { Task { await model.saveOutputJob(job) } }
        case .failure(let error)?:
            Text(String(describing: error)).foregroundStyle(.red).font(.system(size: 12)).textSelection(.enabled).padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case nil:
            Color.clear
        }
    }
}
