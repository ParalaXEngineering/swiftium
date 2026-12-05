import SwiftUI
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import UniformTypeIdentifiers

/// A project template tab's Rules page (start-page S5, mockup ProjectTemplateRules): the template's `.RUL` entries in priority
/// order with include boxes (drag, or Move Up / Move Down, reorders); the selected file in the real Design Rules view
/// (`ConstraintManager`, read-only, its By Object / By Rule page the window toolbar's); the merged result's facts are the window's
/// selection bar, with Export .RUL in its cluster (`ProjectTemplateViewModel.barCommands`).
/// Edits go through `ProjectTemplate` (`ProjectTemplateViewModel.editRules`) and reload the tab. The mockup's library/git
/// header, Share and toolbar search are not built (the tab chrome is the shell's).
struct ProjectTemplateRulesPage: View {
    @Bindable var model: ProjectTemplateViewModel
    typealias FileRow = ProjectTemplateViewModel.RuleFileRow
    private enum Pick { case rul, pcbDoc, folder }
    /// The source the name prompt adds.
    @State private var naming: ProjectTemplate.RuleSource?
    @State private var name = ""
    @State private var picking = false
    @State private var pick = Pick.rul
    @State private var fabPicker = false

    /// A file's colour by manifest index: its row stripe.
    static func color(_ index: Int) -> Color {
        let palette: [UInt32] = [0x0A63D6, 0x1E9E5A, 0x8E44AD, 0x0E9AA7, 0xC2185B, 0x7A5C2E]
        let c = palette[index % palette.count]
        return Inspector.dynamic(c, c)
    }

    var body: some View {
        list(model.ruleFiles)
        .alert("New Rule File", isPresented: Binding { naming != nil } set: { if !$0 { naming = nil } }) {
            TextField("Rule file name", text: $name)
            Button("Add") {
                guard let source = naming else { return }
                let chosen = name
                naming = nil
                Task { await model.addRule(source, named: chosen) }
            }
            Button("Cancel", role: .cancel) { naming = nil }
        } message: { Text("Choose a name for the rule file.") }
        .sheet(isPresented: $fabPicker) { FabProfilePicker(model: model, onRules: true) }
        .onChange(of: model.barRequest, initial: true) { _, request in
            guard request == .exportRules else { return }
            model.barRequest = nil; choose(.folder)
        }
        // One importer for the three picks; no RUL or PcbDoc type is declared, so the extension is checked here.
        .fileImporter(isPresented: $picking, allowedContentTypes: pick == .folder ? [.folder] : [.data]) { result in
            do {
                let url = try result.get(), ext = url.pathExtension.lowercased(), base = url.deletingPathExtension().lastPathComponent
                switch pick {
                case .folder: Task { await model.exportRules(into: url) }
                case .rul:
                    guard ext == "rul" else { model.ruleError = "Choose a .RUL file."; return }
                    prompt(.file(url), base)
                case .pcbDoc:
                    guard ext == "pcbdoc" else { model.ruleError = "Choose a .PcbDoc file."; return }
                    prompt(.pcbDoc(url), base)
                }
            } catch { model.ruleError = error.localizedDescription }
        }
    }

    private func prompt(_ source: ProjectTemplate.RuleSource, _ base: String) {
        name = model.uniqueRuleName(base); naming = source
    }

    private func choose(_ kind: Pick) { pick = kind; picking = true }

    private var addButton: some View {
        Button { choose(.rul) } label: { Label(".RUL File", systemImage: "plus") }
            .buttonStyle(.borderedProminent).disabled(model.ruleBusy)
            .accessibilityLabel("Add .RUL File").accessibilityIdentifier("template-rule-add")
    }

    private var fabButton: some View {
        Button { fabPicker = true } label: { Label("Fab profile", systemImage: "plus") }
            .disabled(model.ruleBusy).accessibilityIdentifier("template-rule-add-fab")
    }

    private var importButton: some View {
        Button("Import from a PcbDoc") { choose(.pcbDoc) }.disabled(model.ruleBusy).accessibilityIdentifier("template-rule-import")
    }

    // MARK: Files

    private func list(_ files: [FileRow]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Files, highest priority first").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) { ForEach(files) { row($0, count: files.count) } }
            }
            HStack { addButton; fabButton }
            importButton
        }
        .padding(12).background(Inspector.panel)
    }

    private func move(_ file: FileRow, by offset: Int, count: Int) {
        let target = file.index + offset
        guard !model.ruleBusy, (0..<count).contains(target) else { return }
        Task { await model.moveRule(file.index, to: target) }
    }

    private func row(_ file: FileRow, count: Int) -> some View {
        let selected = model.ruleSelection == file.path
        return HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").foregroundStyle(Inspector.label).frame(width: 16, height: 28).contentShape(Rectangle())
                .draggable("template-rule:\(file.index)").accessibilityHidden(true)
            Button { Task { await model.setRuleIncluded(file.index, !file.include) } } label: {
                Image(systemName: file.include ? "checkmark.square.fill" : "square").foregroundStyle(file.include ? Inspector.accent : Inspector.label)
            }
            .buttonStyle(.plain).disabled(model.ruleBusy)
            .accessibilityLabel("Include \(file.name)").accessibilityValue(file.include ? "On" : "Off").accessibilityAddTraits(.isToggle)
            .accessibilityIdentifier("template-rule-include-\(file.index)")
            Button { model.ruleSelection = file.path } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(file.name).font(.system(size: 12, weight: .semibold, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    Text(file.subtitle).font(.system(size: 11)).foregroundStyle(file.error == nil ? Inspector.label : Color.red).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            Text("\(file.index + 1)").font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(Inspector.label)
                .accessibilityLabel("Priority \(file.index + 1)")
        }
        .padding(.leading, 10).padding(.trailing, 8).frame(minHeight: 40)
        .background(selected ? Inspector.tint : Inspector.track, in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 2).fill(Self.color(file.index)).frame(width: 4).padding(.vertical, 4) }
        .opacity(file.include ? 1 : 0.55)
        .dropDestination(for: String.self) { items, _ in
            let tag = "template-rule:"
            guard let item = items.first, item.hasPrefix(tag), let from = Int(item.dropFirst(tag.count)), from != file.index, !model.ruleBusy else { return false }
            Task { await model.moveRule(from, to: file.index) }
            return true
        }
        .contextMenu {
            Button("Move Up") { move(file, by: -1, count: count) }.disabled(model.ruleBusy || file.index == 0)
            Button("Move Down") { move(file, by: 1, count: count) }.disabled(model.ruleBusy || file.index == count - 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Move Up") { move(file, by: -1, count: count) }
        .accessibilityAction(named: "Move Down") { move(file, by: 1, count: count) }
        .accessibilityIdentifier("template-rule-row-\(file.index)")
    }

}

/// The Rules page's detail in the browser's page view: the selected file in the real Design Rules view (`ConstraintManager`,
/// read-only), read ahead by `ProjectTemplateViewModel.readRules`.
struct ProjectTemplateRuleDetail: View {
    @Bindable var model: ProjectTemplateViewModel

    var body: some View {
        if let file = model.selectedRuleFile {
            if let error = file.error {
                Text(error).foregroundStyle(.red).font(.system(size: 12)).textSelection(.enabled).padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).accessibilityIdentifier("template-rule-detail")
            } else {
                ConstraintManager(state: model.ruleContent.flatMap { $0.path == file.path ? $0.state : nil }, selection: $model.ruleConstraints)
                    .id(file.path).accessibilityIdentifier("template-rule-detail")
            }
        } else {
            Text("No rule files in this template.").foregroundStyle(Inspector.label)
        }
    }
}
