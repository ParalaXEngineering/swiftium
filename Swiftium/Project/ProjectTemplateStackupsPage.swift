import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import UniformTypeIdentifiers

/// A project template tab's Stackups page (start-page S3, mockup ProjectTemplateStackups): the template's `.stackup` entries,
/// grouped Rigid and Flex and rigid-flex, with include boxes and the default star; the selected file in the real Layer Stack view
/// (`StackupEditor`), editable through a file backend (`StackupFileEditor`: one write of the `.stackup` per committed field,
/// no undo, a rigid-flex file read-only), its page and cut-away mode the window toolbar's;
/// what it supplies and the page's facts are the window's selection bar, with Duplicate and Import from a PcbDoc in its cluster
/// (`ProjectTemplateViewModel.barCommands`). Edits go through `ProjectTemplate` (`ProjectTemplateViewModel.editStackups`)
/// and reload the tab. The file is edited in place, so the mockup's "Open in editor" is not offered.
struct ProjectTemplateStackupsPage: View {
    @Bindable var model: ProjectTemplateViewModel
    typealias Row = ProjectTemplateViewModel.StackupRow
    /// The source the name prompt adds.
    @State private var naming: ProjectTemplate.StackupSource?
    @State private var name = ""
    @State private var importing = false
    @State private var fabPicker = false

    var body: some View {
        list(model.stackupRows)
        .alert("New Stackup", isPresented: Binding { naming != nil } set: { if !$0 { naming = nil } }) {
            TextField("Stackup name", text: $name)
            Button("Add") {
                guard let source = naming else { return }
                let chosen = name
                naming = nil
                Task { await model.addStackup(source, named: chosen) }
            }
            Button("Cancel", role: .cancel) { naming = nil }
        } message: { Text("Choose a name for the stackup file.") }
        .sheet(isPresented: $fabPicker) { FabProfilePicker(model: model) }
        .onChange(of: model.barRequest, initial: true) { _, request in
            guard request == .importStackup else { return }
            importing = true; model.barRequest = nil
        }
        .onAppear { if EditorSettings.store.bool(forKey: "templateFabPicker") { fabPicker = true } }  // debug hook -templateFabPicker 1
        // No PcbDoc type is declared, so any file is offered and the extension is checked here.
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                guard url.pathExtension.lowercased() == "pcbdoc" else { model.stackupError = "Choose a .PcbDoc file."; return }
                prompt(.pcbDoc(url), url.deletingPathExtension().lastPathComponent)
            } catch { model.stackupError = error.localizedDescription }
        }
    }

    private func prompt(_ source: ProjectTemplate.StackupSource, _ base: String) {
        name = model.uniqueStackupName(base); naming = source
    }

    private var addMenu: some View {
        Menu {
            ForEach(["2-layer", "4-layer", "6-layer"], id: \.self) { starter in Button("\(starter) starter") { prompt(.starter(starter), starter) } }
            Divider()
            Button("Fab profile…") { fabPicker = true }.accessibilityIdentifier("template-stackup-add-fab")
        } label: { Label("Stackup", systemImage: "plus") }
        .fixedSize().disabled(model.stackupBusy)
        .accessibilityLabel("Add Stackup").accessibilityIdentifier("template-stackup-add")
    }

    private var importButton: some View {
        Button("Import from a PcbDoc") { importing = true }.disabled(model.stackupBusy).accessibilityIdentifier("template-stackup-import")
    }

    // MARK: List

    private func list(_ rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Stackups").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                addMenu
            }
            Text("Stackups/ folder · \(rows.count) file\(rows.count == 1 ? "" : "s")").font(.system(size: 11)).foregroundStyle(Inspector.label)
            if rows.isEmpty {
                Text("No stackups in this template.").font(.system(size: 12)).foregroundStyle(Inspector.label).padding(.top, 8)
                importButton
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    group("Rigid", rows.filter { !$0.isFlex })
                    group("Flex and rigid-flex", rows.filter(\.isFlex))
                }
            }
        }
        .padding(12).background(Inspector.panel)
    }

    @ViewBuilder private func group(_ title: String, _ rows: [Row]) -> some View {
        if !rows.isEmpty {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(Inspector.label).padding(.top, 8).accessibilityAddTraits(.isHeader)
            ForEach(rows) { row($0) }
        }
    }

    private func row(_ row: Row) -> some View {
        let selected = model.stackupSelection == row.index
        return HStack(spacing: 8) {
            Button { Task { await model.setStackupIncluded(row.index, !row.include) } } label: {
                Image(systemName: row.include ? "checkmark.square.fill" : "square").foregroundStyle(row.include ? Inspector.accent : Inspector.label)
            }
            .buttonStyle(.plain).disabled(model.stackupBusy)
            .accessibilityLabel("Include \(row.name)").accessibilityValue(row.include ? "On" : "Off").accessibilityAddTraits(.isToggle)
            .accessibilityIdentifier("template-stackup-include-\(row.index)")
            Button { model.stackupSelection = row.index } label: {
                HStack(spacing: 8) {
                    StackupGlyph(stack: row.stack).frame(width: 22, height: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.name).font(.system(size: 12)).lineLimit(1)
                        if let error = row.error { Text(error).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2) }
                        else { Text(row.thickness).font(.system(size: 11)).foregroundStyle(Inspector.label) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).opacity(row.include ? 1 : 0.6).accessibilityAddTraits(selected ? .isSelected : [])
            Button { Task { await model.toggleDefaultStackup(row.index) } } label: {
                Image(systemName: row.isDefault ? "star.fill" : "star").foregroundStyle(row.isDefault ? Color.orange : Inspector.label)
            }
            .buttonStyle(.plain).disabled(model.stackupBusy)
            .accessibilityLabel("Make \(row.name) the default").accessibilityValue(row.isDefault ? "default" : "")
            .accessibilityIdentifier("template-stackup-default-\(row.index)")
        }
        .padding(.horizontal, 8).frame(minHeight: 40)
        .background(selected ? Inspector.tint : Inspector.track, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain).accessibilityIdentifier("template-stackup-row-\(row.index)")
    }

}

/// The Stackups page's detail in the browser's page view: the selected file in the real Layer Stack view, its page and cut-away
/// mode the window toolbar's.
struct ProjectTemplateStackupDetail: View {
    @Bindable var model: ProjectTemplateViewModel
    @Binding var page: StackupPage
    @Binding var cutaway: StackupCutawayGeometry.Mode

    var body: some View {
        if let row = model.stackupRows.first(where: { $0.index == model.stackupSelection }) { detail(row) }
        else { Text(model.stackupRows.isEmpty ? "No stackups in this template." : "Select a stackup.").foregroundStyle(Inspector.label) }
    }

    @ViewBuilder private func detail(_ row: ProjectTemplateViewModel.StackupRow) -> some View {
        if let stack = row.stack {
            // A fresh view and file editor per file, as a Layer Stack tab per board.
            StackupFileDetail(model: model, stack: stack, editor: model.stackupEditor(row), page: $page, cutaway: $cutaway)
                .id(row.path).accessibilityIdentifier("template-stackup-detail")
        } else {
            Text(row.error ?? "").foregroundStyle(.red).font(.system(size: 12)).textSelection(.enabled).padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).accessibilityIdentifier("template-stackup-detail")
        }
    }
}

/// The selected file in the Layer Stack view with its file editor (`ProjectTemplateViewModel.stackupEditor`), kept per file;
/// its refusal above.
private struct StackupFileDetail: View {
    @Bindable var model: ProjectTemplateViewModel
    let stack: PcbLayerStack
    @State var editor: StackupFileEditor
    @Binding var page: StackupPage
    @Binding var cutaway: StackupCutawayGeometry.Mode

    var body: some View {
        VStack(spacing: 0) {
            if let error = editor.error {
                Text(error).foregroundStyle(.red).font(.system(size: 12)).textSelection(.enabled).padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("template-stackup-edit-error")
            }
            StackupEditor(state: .success(StackupContent(stack: stack, profileRules: [], drillRules: [], isStackupFile: true)), page: $page,
                          selection: $model.stackupLayer, profile: $model.stackupProfile, editor: editor, fixedUnit: model.unit, cutawayMode: $cutaway)
        }
    }
}

/// A stack's side view for the list: one bar per copper (orange), core (green) and prepreg (light green) layer, top first.
struct StackupGlyph: View {
    let stack: PcbLayerStack?

    var body: some View {
        let bars = (stack?.layers ?? []).compactMap { layer -> UInt32? in
            layer.kind.isCopper ? 0xE9AC5F : layer.kind == .core ? 0x5DAE80 : layer.kind == .prepreg || layer.kind == .dielectric ? 0x86C9A2 : nil
        }
        Canvas { context, size in
            guard !bars.isEmpty else { return }
            let height = size.height / CGFloat(bars.count)
            for (i, color) in bars.enumerated() {
                context.fill(Path(CGRect(x: 0, y: CGFloat(i) * height, width: size.width, height: max(height - 0.5, 0.5))),
                             with: .color(Inspector.dynamic(color, color)))
            }
        }
        .accessibilityHidden(true)
    }
}
