import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession

/// A project template tab's Board Templates page (mockup ProjectTemplateBoards): the template's PcbDoc entries grouped By size
/// and By standard, and the selected board's PcbDoc in the real board canvas with its layer rail (`TemplateCanvas`; its facts and
/// Open the PcbDoc are the window's selection bar). "+ Board" opens Generate Board (`GenerateBoardSheet`), which writes a new
/// `Boards/<name>.PcbDoc` (`ProjectTemplateViewModel.addBoard`). Facts come from each file's read in the tab's load.
struct ProjectTemplateBoardsPage: View {
    @Bindable var model: ProjectTemplateViewModel
    typealias Row = ProjectTemplateViewModel.BoardRow
    @State private var generating = false

    var body: some View {
        // ponytail: Duplicate is not offered; Generate Board covers a new file.
        list(model.boardRows)
        .sheet(isPresented: $generating) { GenerateBoardSheet(model: model, isPresented: $generating) }
        .accessibilityIdentifier("template-boards-page")
    }

    // MARK: List

    private func list(_ rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Board templates").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Text("PcbDocs · Boards/ folder").font(.system(size: 11)).foregroundStyle(Inspector.label)
                }
                Spacer()
                Button { generating = true } label: { Label("Board", systemImage: "plus") }
                    .disabled(model.stackupBusy).accessibilityLabel("Generate Board").accessibilityIdentifier("template-board-add")
            }
            if rows.isEmpty { Text("No board templates.").font(.system(size: 12)).foregroundStyle(Inspector.label).padding(.top, 8) }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    group("By size", rows.filter { $0.standard == nil })
                    group("By standard", rows.filter { $0.standard != nil })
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
        let selected = model.boardPage.selection == row.index
        return Button { model.boardPage.selection = row.index } label: {
            HStack(spacing: 8) {
                Image(systemName: row.include ? "checkmark.square" : "square").foregroundStyle(Inspector.label).accessibilityLabel(row.include ? "Included" : "Not included")
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).font(.system(size: 12)).lineLimit(1)
                    if let error = row.error { Text(error).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2) }
                    else { Text(row.listTitle + (row.standard == nil ? (row.read?.cornerRadius ?? 0) > 0 ? " · R\(ProjectTemplateViewModel.length(row.read?.cornerRadius ?? 0, row.unit))" : " · rect." : ""))
                        .font(.system(size: 11)).foregroundStyle(Inspector.label).lineLimit(1) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if row.isDefault { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("Default") }
            }
            .padding(.horizontal, 8).frame(minHeight: 40).contentShape(Rectangle())
            .background(selected ? Inspector.tint : Inspector.track, in: RoundedRectangle(cornerRadius: 6))
            .opacity(row.include ? 1 : 0.6)
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("template-board-row-\(row.index)")
    }


}

/// Generate Board (the Board Templates list's "+ Board"): size or standard, holes, edge margin, the Templates layer, the fab profile
/// and the file name, with what it will write; Create writes the board (`ProjectTemplateViewModel.addBoard`) and closes, a refusal
/// stays here.
struct GenerateBoardSheet: View {
    @Bindable var model: ProjectTemplateViewModel
    @Binding var isPresented: Bool

    var body: some View {
        let busy = model.stackupBusy
        ModalShell(icon: "sw.board-outline", subtitle: "Board Templates of \(model.name)") {
            Text("Generate Board")
        } trailing: {} content: {
            ScrollView { form }
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { isPresented = false }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(busy)
            Button("Create template") {
                Task {
                    await model.addBoard()
                    if model.boardPage.error == nil { isPresented = false }
                }
            }
            .buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).disabled(busy).accessibilityIdentifier("template-board-create")
        }
        .modalSizing(.form)
        .interactiveDismissDisabled(busy)
        .onAppear { model.boardPage.error = nil }
    }

    private var form: some View {
        let form = model.boardPage.form, standard = form.mode == .standard
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Mode", selection: $model.boardPage.form.mode) {
                ForEach(ProjectTemplateViewModel.BoardForm.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("template-board-mode")
            if standard {
                Picker("Standard", selection: $model.boardPage.form.standard) {
                    ForEach(BoardGenerator.Standard.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("template-board-standard")
            } else {
                HStack { field("Width (\(form.unit.rawValue))", $model.boardPage.form.width, "width"); Text("×").foregroundStyle(Inspector.label); field("Height", $model.boardPage.form.height, "height") }
                field("Corner radius (\(form.unit.rawValue))", $model.boardPage.form.cornerRadius, "radius")
            }
            if !standard {
                Picker("Mounting holes", selection: Binding { model.boardPage.form.holePreset } set: { model.boardPage.form.setHolePreset($0) }) {
                    ForEach(ProjectTemplateViewModel.BoardForm.holePresetNames, id: \.self) { Text($0).tag($0) }
                }
                .accessibilityIdentifier("template-board-hole-preset")
                if form.holePreset != "None" {
                    HStack { field("Holes Ø (\(form.unit.rawValue))", $model.boardPage.form.holeDiameter, "hole-diameter"); field("Inset (\(form.unit.rawValue))", $model.boardPage.form.holeInset, "hole-inset") }
                }
            }
            field("Edge margin (\(form.unit.rawValue))", $model.boardPage.form.edgeMargin, "margin")
            Toggle("Templates layer", isOn: $model.boardPage.form.templatesLayer).accessibilityIdentifier("template-board-templates-layer")
            fabBlock(form)
            field("File name", $model.boardPage.form.name, "name", prompt: model.uniqueBoardName(model.boardPage.form.defaultName))
            willWrite
            if let error = model.boardPage.error {
                Text(error).font(.system(size: 12)).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("template-board-error")
            }
            Text("Uses the template's default stackup, else the 4-layer starter.").font(.system(size: 11)).foregroundStyle(Inspector.label)
        }
        .padding(12)
        .accessibilityElement(children: .contain).accessibilityIdentifier("template-board-form")
    }

    /// The Fab profile block (S8): fab, class, layers, thickness and the amber thickness warning.
    @ViewBuilder private func fabBlock(_ form: ProjectTemplateViewModel.BoardForm) -> some View {
        Divider()
        Text("FAB PROFILE").font(.system(size: 10, weight: .semibold)).foregroundStyle(Inspector.label).accessibilityAddTraits(.isHeader)
        Picker("Fab", selection: Binding { form.fab } set: { model.boardPage.form.setFab($0) }) {
            Text("None").tag(FabProfile.Fab?.none)
            ForEach(FabProfile.Fab.allCases, id: \.self) { Text($0.display).tag(Optional($0)) }
        }
        .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("template-board-fab")
        if form.fab == nil {
            Text("Generated defaults, no fab rules.").font(.system(size: 11)).foregroundStyle(Inspector.label)
        } else {
            Picker("Class", selection: $model.boardPage.form.fabClass) { ForEach(form.classes, id: \.self) { Text($0).tag($0) } }
                .accessibilityIdentifier("template-board-fab-class").disabled(form.fab == .jlcpcb)
            let counts = form.fab.map(FabProfile.layerCounts) ?? []
            Picker("Layers", selection: Binding { form.layers } set: {
                model.boardPage.form.layers = $0
                let offered = model.boardPage.form.thicknesses
                if let t = offered.first, !offered.contains(where: { abs($0 - model.boardPage.form.thickness) < 0.001 }) { model.boardPage.form.thickness = t }
            }) {
                ForEach(counts, id: \.self) { Text("\($0)").tag($0) }
            }
            .layerCountStyle(counts.count).accessibilityIdentifier("template-board-fab-layers")
            Picker("Thickness", selection: $model.boardPage.form.thickness) {
                ForEach(form.thicknesses, id: \.self) { Text(ProjectTemplateViewModel.length($0, form.unit)).tag($0) }
            }
            .accessibilityIdentifier("template-board-fab-thickness")
            if form.buildUps.count > 1 {
                Picker("Build-up", selection: Binding { form.effectiveBuildUp ?? form.buildUps[0].name } set: { model.boardPage.form.buildUp = $0 }) {
                    ForEach(form.buildUps, id: \.name) { Text(buildUpLabel($0, form.unit)).tag($0.name) }
                }
                .accessibilityIdentifier("template-board-fab-buildup")
            }
            if form.profile == nil { Text("\(form.fab?.display ?? "") has no \(form.layers)-layer build-up.").font(.system(size: 11)).foregroundStyle(.orange) }
            if let warning = form.thicknessWarning {
                Text(warning).font(.system(size: 11)).foregroundStyle(.orange).accessibilityIdentifier("template-board-fab-warning")
            }
        }
    }

    /// The "Will write" list: the board file and each fab item, new or exists; recomputed when the fab fields change.
    private var willWrite: some View {
        VStack(alignment: .leading, spacing: 3) {
            Divider()
            Text("WILL WRITE").font(.system(size: 10, weight: .semibold)).foregroundStyle(Inspector.label).accessibilityAddTraits(.isHeader)
            ForEach(model.willWrite) { item in
                HStack(spacing: 4) {
                    Text(item.text).font(.system(size: 11, design: .monospaced)).lineLimit(2)
                    if let state = item.state { Text(state).font(.system(size: 10)).foregroundStyle(state == "new" ? Color.green : Inspector.label) }
                }
            }
            if let error = model.boardPage.planError { Text(error).font(.system(size: 11)).foregroundStyle(.red) }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("template-board-will-write")
        .task(id: model.boardPage.form.planKey + "\(model.stackupRows.count)/\(model.ruleFiles.count)") { await model.refreshFabPlan() }
    }

    private func field(_ title: String, _ text: Binding<String>, _ id: String, prompt: String = "") -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11)).foregroundStyle(Inspector.label)
            TextField(title, text: text, prompt: Text(prompt)).labelsHidden().textFieldStyle(.roundedBorder).accessibilityLabel(title)
                .accessibilityIdentifier("template-board-\(id)")
        }
    }
}
