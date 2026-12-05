import ParalaXSwiftUI
import SwiftUI
import SwiftiumDerived
import UniformTypeIdentifiers
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace

/// The ECO popup (eco-sync-plan EC6, eco-view): every line by kind or by component with its tag, old and new
/// value and state (ready, blocked with its reason, waiting on another line), and one button that applies everything ready as
/// one undo step. No per-line choice, no validate step. It only draws `EcoModel.list`.
struct EcoSheet: View {
    let request: EcoRequest
    @Environment(\.dismiss) private var dismiss
    /// Disclosure state by grouping and section title; a section absent here starts as `Section.expanded` says.
    @State private var expanded: [String: Bool] = [:]
    /// The Export list save panel and the list it saves (taken when the button is pressed).
    @State private var exported: EcoListFile?
    private var model: EcoModel { request.model }

    var body: some View {
        ModalShell(icon: "sw.pcb-document", subtitle: request.board) { Text("Update \(request.board) from \(request.project)") } trailing: {} content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) { stateContent }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        } footer: {
            Spacer(minLength: 8)
            Button(model.state == .done ? "Close" : "Cancel") { model.cancel(); dismiss() }
                .buttonStyle(ModalButtonStyle(prominent: model.state == .done)).keyboardShortcut(.cancelAction)
                .disabled(model.state == .applying).accessibilityIdentifier("eco-cancel")
            if model.state != .done {
                Button("Apply \(model.applicableCount) of \(model.list.total)") { model.apply() }.buttonStyle(ModalButtonStyle(prominent: true))
                    .disabled(!model.canApply).accessibilityIdentifier("eco-apply")
            }
        }
        .font(.system(size: 12))
        #if os(macOS)
        .controlSize(.small)
        #endif
        .modalSizing(.form)
        .interactiveDismissDisabled(model.state == .applying)
        .onDisappear { model.cancel() }
        .fileExporter(isPresented: Binding { exported != nil } set: { if !$0 { exported = nil } }, document: exported, contentType: .commaSeparatedText,
                      defaultFilename: "ECO " + (request.board as NSString).deletingPathExtension) { _ in exported = nil }
    }

    @ViewBuilder private var stateContent: some View {
        switch model.state {
        case .evaluating:
            ProgressView("Comparing the schematic with the board…").accessibilityIdentifier("eco-progress")
        case .applying:
            ProgressView("Applying…")
        case .done:
            Label("The board is updated. Undo reverts it in one step.", systemImage: "checkmark.circle").accessibilityIdentifier("eco-done")
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("eco-failure")
        case .ready:
            if model.reevaluated { Text("The board changed; the list is new.").foregroundStyle(.secondary) }
            let list = model.list
            if list.blocked == 0 { Label("Everything can be applied", systemImage: "checkmark.circle").accessibilityIdentifier("eco-clean") }
            if !list.rows.isEmpty {
                toolbar
                VStack(alignment: .leading, spacing: 8) { ForEach(model.sections) { section($0) } }.accessibilityIdentifier("eco-changes")
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Picker("Group by", selection: Bindable(model).grouping) {
                Text("By kind").tag(EcoChangeList.Grouping.kind)
                Text("By component").tag(EcoChangeList.Grouping.component)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityIdentifier("eco-grouping")
            Spacer(minLength: 8)
            Toggle("Show only blocked", isOn: Bindable(model).onlyBlocked)
                #if os(macOS)
                .toggleStyle(.checkbox)
                #endif
                .accessibilityIdentifier("eco-only-blocked")
            // The whole list (every row, whatever the filter) as CSV, for the owner to send.
            Button("Export List\u{2026}") { exported = EcoListFile(text: model.list.csv) }.accessibilityIdentifier("eco-export")
        }
    }

    private func section(_ section: EcoChangeList.Section) -> some View {
        let key = model.grouping.rawValue + "/" + section.id
        return DisclosureGroup(isExpanded: Binding { expanded[key] ?? section.expanded } set: { expanded[key] = $0 }) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(section.rows) { row in
                    Divider()
                    self.row(row).opacity(section.isInfo ? 0.55 : 1)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(section.title).fontWeight(.semibold)
                Text("\(section.count)").foregroundStyle(.secondary).monospacedDigit()
                Spacer(minLength: 8)
                if let flag = section.flag { Text(flag).font(.system(size: 11, weight: .medium)).foregroundStyle(.red) }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
        .accessibilityIdentifier("eco-section-\(section.title)")
    }

    private func row(_ row: EcoChangeList.Row) -> some View {
        let tone = Self.color(row.tone)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(row.tag.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(tone)
                    .padding(.horizontal, 6).padding(.vertical, 2).frame(minWidth: 62)
                    .background(tone.opacity(row.tone == .info ? 0.08 : 0.15), in: RoundedRectangle(cornerRadius: 4))
                if let subject = row.subject { Text(subject).frame(minWidth: 90, alignment: .leading) }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let old = row.old { Text(old).strikethrough(color: .red).foregroundStyle(.secondary) }
                    if row.old != nil, row.new != nil { Text("\u{2192}").foregroundStyle(.secondary) }
                    if let new = row.new { Text(new).fontWeight(.semibold).foregroundStyle(row.tone == .info ? Color.secondary : Color.green) }
                }
                Spacer(minLength: 4)
                mark(row.state).frame(width: 16)
            }
            .font(.system(size: 12, design: .monospaced))
            if let note = row.note {
                Text(note).font(.system(size: 11.5)).foregroundStyle(row.isWaiting ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 72)
            }
        }
        .padding(.vertical, 6).textSelection(.enabled)
    }

    @ViewBuilder private func mark(_ state: EcoChangeList.State) -> some View {
        switch state {
        case .ready: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Ready")
        case .blocked: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).accessibilityLabel("Blocked")
        case .waiting, .info: EmptyView()
        }
    }

    private static func color(_ tone: EcoChangeList.Tone) -> Color {
        switch tone { case .add: .green; case .change: .orange; case .remove: .red; case .info: .secondary }
    }
}

/// The ECO list as a CSV file for the Export list save panel (`EcoChangeList.csv`); written only.
private struct EcoListFile: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]
    let text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
}
