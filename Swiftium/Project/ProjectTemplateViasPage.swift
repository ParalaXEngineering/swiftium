import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession

/// A project template tab's Vias page (start-page S6, mockup ProjectTemplateVias): the template's Altium pad via library
/// (`.PvLib`, owner 2026-11-23; through vias only) grouped Through, In pad, its pad templates listed read only, with include boxes, the default star and a compatibility dot; the selected via drawn through the
/// drawn stackup by the Layer Stack Drills page's cut-away (`StackupCutaway`, its mode the window toolbar's) and its fit on each
/// included stackup under it (a row picks the drawn stackup); its properties and the file's facts are the window's selection bar, with Edit, Duplicate, Delete in its cluster
/// (`ProjectTemplateViewModel.barCommands`). Edits go through `ProjectTemplate`
/// (`ProjectTemplateViewModel.editVias`) and reload the tab. Not built: Open in Altium, pad template editing,
/// Synchronized with, Used by, Manufacturer, Share.
struct ProjectTemplateViasPage: View {
    @Bindable var model: ProjectTemplateViewModel
    typealias Item = (index: Int, row: ViaReport.Row)
    /// The via a delete asks to confirm.
    @State private var deleting: String?

    private var unit: LengthUnit { model.unit }
    private var file: String { model.viaPage.report?.path.map { ($0 as NSString).lastPathComponent } ?? "Vias.PvLib" }

    var body: some View {
        list
        .sheet(isPresented: Binding { model.viaPage.draft != nil } set: { if !$0 { model.viaPage.draft = nil } }) {
            ProjectTemplateViaSheet(model: model)
        }
        .confirmationDialog("Delete \(deleting ?? "")?", isPresented: Binding { deleting != nil && model.viaPage.draft == nil } set: { if !$0 { deleting = nil } }) {
            Button("Delete", role: .destructive) { if let name = deleting { Task { await model.deleteVia(named: name) } }; deleting = nil }
        } message: { Text("The via is removed from \(file).") }
        .onChange(of: model.barRequest, initial: true) { _, request in
            guard case .deleteVia(let name)? = request else { return }
            deleting = name; model.barRequest = nil
        }
    }

    private var addButton: some View {
        Button { model.beginViaDraft(nil) } label: { Label("Via", systemImage: "plus") }
            .buttonStyle(.borderedProminent).disabled(model.ruleBusy)
            .accessibilityLabel("Add Via").accessibilityIdentifier("template-via-add")
    }

    // MARK: List

    private var list: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(file).font(.system(size: 13, weight: .semibold, design: .monospaced)).accessibilityAddTraits(.isHeader)
                    Text("Via templates · \(file)").font(.system(size: 11)).foregroundStyle(Inspector.label)
                }
                Spacer()
                addButton
            }
            if model.viaPage.report?.path == nil {
                Text("No via templates in this template.").font(.system(size: 12)).foregroundStyle(Inspector.label).padding(.top, 8)
                Spacer()
            } else if let error = model.viaPage.report?.error {
                Text(error).foregroundStyle(.red).font(.system(size: 12)).textSelection(.enabled).padding(.top, 8)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.viaGroups, id: \.title) { group in
                            Text(group.title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(Inspector.label)
                                .padding(.top, 8).accessibilityAddTraits(.isHeader)
                            ForEach(group.rows, id: \.index) { row($0) }
                        }
                        if let pads = model.viaPage.report?.pads, !pads.isEmpty {
                            Text("PADS (READ ONLY)").font(.system(size: 10, weight: .semibold)).foregroundStyle(Inspector.label)
                                .padding(.top, 8).accessibilityAddTraits(.isHeader)
                            ForEach(Array(pads.enumerated()), id: \.offset) { _, pad in
                                Text(pad.name).font(.system(size: 12, design: .monospaced)).foregroundStyle(Inspector.label).padding(.leading, 26)
                            }
                        }
                    }
                }
            }
        }
        .padding(12).background(Inspector.panel)
    }

    private func row(_ item: Item) -> some View {
        let via = item.row.via, selected = model.viaPage.selection == via.name, status = model.viaStatus(item.row)
        let flag = status == .incompatible ? "incompatible" : status == .warning ? "warning" : nil
        return HStack(spacing: 8) {
            Button { Task { await model.setViaIncluded(named: via.name, !via.include) } } label: {
                Image(systemName: via.include ? "checkmark.square.fill" : "square").foregroundStyle(via.include ? Inspector.accent : Inspector.label)
            }
            .buttonStyle(.plain).disabled(model.ruleBusy)
            .accessibilityLabel("Include \(via.name)").accessibilityValue(via.include ? "On" : "Off").accessibilityAddTraits(.isToggle)
            .accessibilityIdentifier("template-via-include-\(item.index)")
            Button { model.viaPage.selection = via.name } label: {
                HStack(spacing: 8) {
                    ViaGlyph().frame(width: 20, height: 20)
                    Text(via.name).font(.system(size: 12, weight: selected ? .semibold : .regular)).lineLimit(1)
                    if let flag { Circle().fill(flag == "incompatible" ? Color.red : Color.orange).frame(width: 6, height: 6) }
                    Spacer(minLength: 4)
                    Text(ProjectTemplateViewModel.viaSizes(via, unit)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Inspector.label).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).opacity(via.include ? 1 : 0.6)
            .accessibilityLabel([via.name, ProjectTemplateViewModel.viaSizes(via, unit), flag].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button { Task { await model.toggleDefaultVia(named: via.name) } } label: {
                Image(systemName: via.isDefault ? "star.fill" : "star").foregroundStyle(via.isDefault ? Color.orange : Inspector.label)
            }
            .buttonStyle(.plain).disabled(model.ruleBusy)
            .accessibilityLabel("Make \(via.name) the default").accessibilityValue(via.isDefault ? "default" : "")
            .accessibilityIdentifier("template-via-default-\(item.index)")
        }
        .padding(.horizontal, 8).frame(minHeight: 36)
        .background(selected ? Inspector.field : Inspector.track, in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) { if selected { Rectangle().fill(Inspector.accent).frame(width: 3).padding(.vertical, 4) } }
        .contextMenu {
            Button("Duplicate") { Task { await model.duplicateVia(named: via.name) } }.disabled(model.ruleBusy)
            Button("Delete", role: .destructive) { deleting = via.name }.disabled(model.ruleBusy)
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("template-via-row-\(item.index)")
    }
}

/// The Vias page's detail in the browser's page view: the selected via drawn through the drawn stackup (`StackupCutaway`, its
/// mode the window toolbar's) and its fit on each included stackup under it (a row picks the drawn stackup).
struct ProjectTemplateViaDetail: View {
    @Bindable var model: ProjectTemplateViewModel
    @Binding var cutaway: StackupCutawayGeometry.Mode
    /// The cut-away's tapped layer (view state only).
    @State private var layer: PcbLayerStack.Layer.ID?

    private var unit: LengthUnit { model.unit }
    private var file: String { model.viaPage.report?.path.map { ($0 as NSString).lastPathComponent } ?? "Vias.PvLib" }

    var body: some View {
        if model.viaPage.report?.path == nil {
            VStack(spacing: 12) {
                Text("No via templates in this template.").foregroundStyle(Inspector.label)
                Button { model.beginViaDraft(nil) } label: { Label("Via", systemImage: "plus") }.buttonStyle(.borderedProminent).disabled(model.ruleBusy)
            }
        } else if model.selectedVia != nil {
            VStack(spacing: 0) {
                drawing
                Divider()
                ScrollView { VStack(alignment: .leading, spacing: 4) { fitList }.padding(12).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 180)
            }
        } else {
            Text(model.viaRows.isEmpty ? "No vias in \(file)." : "Select a via.").foregroundStyle(Inspector.label)
        }
    }

    @ViewBuilder private var drawing: some View {
        let drawn = model.viaDrawing
        if let section = drawn.drawn {
            StackupCutaway(stack: section.stack, selection: $layer, mode: $cutaway, unit: unit, via: section.via)
                .accessibilityIdentifier("template-via-drawing")
        } else {
            Text(drawn.message ?? "").foregroundStyle(Inspector.label).font(.system(size: 12)).multilineTextAlignment(.center).padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("template-via-drawing")
        }
    }

    @ViewBuilder private var fitList: some View {
        Text("Compatible with the template's stackups").font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
        let fits = model.viaFits
        if fits.isEmpty { Text("No included stackups in this template.").font(.system(size: 12)).foregroundStyle(Inspector.label) }
        ForEach(Array(fits.enumerated()), id: \.element.id) { n, fit in
            Button { model.viaPage.stackup = fit.path } label: {
                HStack(alignment: .top, spacing: 8) {
                    Circle().fill(fit.error != nil || fit.status == .incompatible ? Color.red : fit.status == .warning ? Color.orange : Color.green)
                        .frame(width: 8, height: 8).padding(.top, 4)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(fit.text(unit)).font(.system(size: 12, design: .monospaced))
                        if let error = fit.error { Text(error).font(.system(size: 11)).foregroundStyle(.red) }
                        else if fit.status != .ok, let message = fit.compatibility?.message { Text(message).font(.system(size: 11)).foregroundStyle(Inspector.label) }
                    }
                    Spacer(minLength: 0)
                }
                .padding(6).contentShape(Rectangle())
                .background(fit.path == model.viaDrawnStackup ? Inspector.tint : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .accessibilityLabel([fit.text(unit), fit.error ?? fit.compatibility?.status.rawValue, fit.compatibility?.message].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(fit.path == model.viaDrawnStackup ? .isSelected : [])
            .accessibilityIdentifier("template-via-compat-\(n)")
        }
    }
}

/// Two concentric circles: a pad around its drill.
private struct ViaGlyph: View {
    var body: some View {
        ZStack {
            Circle().fill(Inspector.dynamic(0xC0783A, 0xD8904C))
            Circle().fill(Inspector.field).padding(5)
        }
        .accessibilityHidden(true)
    }
}

/// The edit sheet (Edit, + Via): the via's fields with lengths in the template's unit, the live annular ring, Save through the Session
/// (a refusal stays here in red), Cancel, and Delete for a saved via.
struct ProjectTemplateViaSheet: View {
    @Bindable var model: ProjectTemplateViewModel
    @State private var confirmingDelete = false
    private var unit: LengthUnit { model.unit }

    private var draft: Binding<ProjectTemplateViewModel.ViaDraft> {
        Binding { model.viaPage.draft ?? .init(original: nil, via: ViaTemplate(name: "", drill: 0, pad: 0), unit: unit) } set: { model.viaPage.draft = $0 }
    }

    var body: some View {
        let original = model.viaPage.draft?.original, busy = model.ruleBusy
        ModalShell(icon: "sw.via", subtitle: "Via template · \(model.viaPage.report?.path.map { ($0 as NSString).lastPathComponent } ?? "Vias.PvLib")") {
            Text(original.map { "Edit \($0)" } ?? "New Via")
        } trailing: {} content: {
            Form {
                Section {
                    LabeledContent("Name", value: draft.wrappedValue.namePreview(unit)).monospacedDigit().textSelection(.enabled)
                        .accessibilityIdentifier("template-via-form-name")
                    TextField("Description", text: draft.description, prompt: Text("Optional")).accessibilityIdentifier("template-via-form-description")
                    TextField("Drill", text: draft.drill, prompt: Text(unit.rawValue))
                    TextField("Pad", text: draft.pad, prompt: Text(unit.rawValue))
                    LabeledContent("Annular ring", value: draft.wrappedValue.annularRing(unit)).monospacedDigit()
                }
                Section("Layers") {
                    Picker("Tenting", selection: draft.via.tenting) {
                        Text("None").tag(ViaTemplate.Tenting.none); Text("Top").tag(ViaTemplate.Tenting.top)
                        Text("Bottom").tag(ViaTemplate.Tenting.bottom); Text("Both").tag(ViaTemplate.Tenting.both)
                    }
                    Toggle("Remove unused pads", isOn: draft.via.removeUnusedPads)
                    TextField("Plane anti-pad", text: draft.clearance, prompt: Text("Rule default"))
                }
                Section("Via in pad") {
                    Toggle("Via in pad", isOn: draft.via.inPad)
                    Picker("IPC-4761", selection: draft.via.ipc4761) {
                        ForEach(ViaTemplate.ipc4761Types, id: \.self) { Text($0 == "none" ? "None" : "Type \($0)").tag($0) }
                    }
                }
                if let error = model.viaPage.draft?.error {
                    Text(error).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("template-via-form-error")
                }
            }
            .formStyle(.grouped)
            .disabled(busy)
        } footer: {
            if let original {
                Button("Delete", role: .destructive) { confirmingDelete = true }.buttonStyle(ModalButtonStyle(prominent: false)).disabled(busy)
                    .accessibilityIdentifier("template-via-form-delete")
                    .confirmationDialog("Delete \(original)?", isPresented: $confirmingDelete) {
                        Button("Delete", role: .destructive) { Task { await model.deleteVia(named: original) } }
                    } message: { Text("The via is removed from the template's via list.") }
            }
            Spacer(minLength: 8)
            Button("Cancel") { model.viaPage.draft = nil }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(busy)
            Button("Save") { Task { await model.saveViaDraft() } }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(busy).accessibilityIdentifier("template-via-form-save")
        }
        .modalSizing(.form)
        .interactiveDismissDisabled(busy)
        .accessibilityIdentifier("template-via-form")
    }
}
