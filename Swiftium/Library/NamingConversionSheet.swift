import SwiftUI
import SwiftiumEditorLibrary
import SwiftiumSession

/// Settings > Naming > "Convert to Swiftium convention..." (DF-1114): the review of `CatalogSession.namingPlan` per table, then Apply
/// (`applyNaming`) and its report. Mac and iPad.
struct NamingConversionSheet: View {
    let model: LibrarySettingsModel
    let source: URL
    @Environment(\.dismiss) private var dismiss
    @State private var target: LibraryNamingTarget?
    @State private var plan: CatalogNamingPlan?
    @State private var report: CatalogNamingReport?
    @State private var applying = false
    /// The database step landed but a later step failed: Apply must not run again, only Close.
    @State private var partial = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Convert to Swiftium convention").font(.headline)
            ScrollView { content.frame(maxWidth: .infinity, alignment: .leading) }
            if applying { ProgressView("Converting the library...").controlSize(.small) }
            if let error { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                if report == nil && !partial {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(applying)
                    Button("Apply") { Task { await apply() } }.keyboardShortcut(.defaultAction)
                        .disabled(applying || plan?.isEmpty ?? true).accessibilityIdentifier("naming-convert-apply")
                } else {
                    Button(partial ? "Close" : "Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20).frame(minWidth: 480, minHeight: 420)
        .accessibilityIdentifier("naming-convert-sheet")
        .interactiveDismissDisabled(applying)
        .task { await load() }
        .onDisappear { if let release = target?.release { Task { await release() } } }
    }

    @ViewBuilder private var content: some View {
        if let report {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(report.renamed.count) columns renamed, \(report.converted) values rewritten.").font(.callout)
                if !report.skipped.isEmpty {
                    Text("Skipped (\(report.skipped.count))").font(.callout.weight(.medium))
                    ForEach(Array(report.skipped.enumerated()), id: \.offset) { _, skip in
                        Text("\(skip.table) · \(skip.column) · row \(skip.row): \(skip.old), \(skip.reason)").font(.caption.monospaced())
                    }
                }
                if report.unreviewed > 0 { Text("\(report.unreviewed) values in rows added since the review were handled by the same rule.").font(.caption) }
                Text("Close and reopen this library's open tabs to see the new names.").font(.caption).foregroundStyle(.secondary)
            }
        } else if let plan, let target {
            VStack(alignment: .leading, spacing: 10) {
                if let repaired = target.repaired { Text(repaired).font(.caption).foregroundStyle(.orange) }
                if plan.isEmpty { Text("No column needs a new name: nothing to convert.").font(.callout) }
                ForEach(Array(Set(plan.columns.map(\.table) + plan.refused.map(\.table))).sorted(), id: \.self) { table in tableView(table, plan) }
                if !target.otherDbLibs.isEmpty {
                    Text("Other DbLibs on this Local SQLite keep the old column names and will no longer open with it: " + target.otherDbLibs.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else if target.isLive {
                    Text("Other DbLib files that read this SQL Server database are not detected; they keep the old column names.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text("This cannot be undone: renaming columns ends the catalog's undo history.").font(.caption).foregroundStyle(.secondary)
            }
        } else if error == nil {
            ProgressView("Reading the library...")
        }
    }

    private func tableView(_ table: String, _ plan: CatalogNamingPlan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(table).font(.callout.weight(.medium))
            ForEach(plan.columns.filter { $0.table == table }, id: \.from) { column in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(column.from) → \(column.to)").font(.caption.monospaced())
                    if !column.conversions.isEmpty {
                        DisclosureGroup("\(column.conversions.count) values change") {
                            ForEach(column.conversions.prefix(20), id: \.row) { Text("\($0.old) → \($0.new)").font(.caption.monospaced()) }
                        }.font(.caption)
                    }
                    ForEach(column.cannotConvert, id: \.row) { Text("Cannot convert \($0.value): \($0.reason)").font(.caption).foregroundStyle(.secondary) }
                }
            }
            ForEach(plan.refused.filter { $0.table == table }, id: \.from) { Text("Not renamed \($0.from) → \($0.to): \($0.reason)").font(.caption).foregroundStyle(.orange) }
        }
    }

    private func load() async {
        do {
            let target = try await model.namingTarget(for: source)
            self.target = target
            plan = try await target.session.namingPlan(dbLib: target.dbLib)
        } catch { self.error = "\(error)" }
    }
    private func apply() async {
        guard let plan, let target else { return }
        applying = true; defer { applying = false }
        do { error = nil; report = try await target.session.applyNaming(plan) }
        catch let failed as NamingPartiallyApplied { self.error = failed.description; partial = true }
        catch { self.error = "Nothing was changed: \(error)" }
    }
}
