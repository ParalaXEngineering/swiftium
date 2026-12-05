import ParalaXSwiftUI
import SwiftUI
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession

/// Q10: the part Properties modal's Variants tab. Each change is one variant edit through `editVariant`, applied at once with
/// the variant history (not the modal's draft). Alternate Part and Parameter Variations open on the modal (a sheet on a sheet).
struct PartVariantsTab: View {
    let model: BoardViewModel
    let project: URL
    let matrix: VariantMatrix
    let component: VariantMatrix.Component
    /// Commits and closes the modal (false when it stays open) before the Variant Manager tab replaces its canvas.
    let close: () async -> Bool
    @State private var failure: String?

    /// The variants where this part differs from Base: the tab's count badge.
    static func differing(_ component: VariantMatrix.Component) -> Int {
        component.fitting.indices.count { component.fitting[$0] != .fitted || !(component.parameterVariations?[$0] ?? [:]).isEmpty }
    }

    var body: some View {
        let history = model.variantHistory[project] ?? .init()
        InspectorSection(title: "Variants", note: "\(matrix.variants.count)") {
            Text("Variant changes apply immediately; Undo Variant Edit reverts them. Cancel only discards property changes.")
                .font(.system(size: 11)).foregroundStyle(Inspector.label).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("part-variants-note")
            InspectorTable(columns: [("Variant", nil), ("Fitting", 104), ("Alternate", 92), ("Parameter variations", 128), ("", 26)]) {
                ForEach(matrix.variants.indices, id: \.self) { i in row(i) }
            }
            HStack(spacing: 6) {
                Button("Undo Variant Edit") { run { await model.editVariant(nil, project: project, history: false) } }.disabled(history.undoCount == 0)
                Button("Redo") { run { await model.editVariant(nil, project: project, history: true) } }.disabled(history.redoCount == 0)
                Button("Save Variant Changes") { run { await model.saveVariants(project) } }.disabled(!history.dirty)
                Spacer(minLength: 0)
                Button("Open Variant Manager") {
                    Task {
                        guard await close() else { return }
                        model.variantViewStates[project, default: .init()].selection = component.id
                        model.open(DocumentTab(variantsOf: project))
                    }
                }.accessibilityIdentifier("part-variants-manager")
            }.buttonStyle(.bordered).padding(.top, 4)
            if let failure {
                Text(failure).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("part-variants-error")
            }
        }
        .disabled(model.isLoading)
        .accessibilityElement(children: .contain).accessibilityIdentifier("part-variants")
        .task { await model.refreshVariantHistory(project) }
        .sheet(item: Binding(get: { model.variantParameters }, set: { model.variantParameters = $0 })) { VariantParameterDialog(request: $0, model: model) }
        .sheet(item: Binding(get: { model.partPicker }, set: { model.partPicker = $0 }), onDismiss: {
            if let picker = model.partPicker { model.cancelPartPicker(picker) }
        }) { PartPickerView(picker: $0, model: model).interactiveDismissDisabled() }
    }

    private func row(_ i: Int) -> some View {
        let variant = matrix.variants[i].name, fitting = component.fitting[i]
        let alternate = component.alternates?[i] ?? nil, parameters = component.parameterVariations?[i] ?? [:]
        return InspectorTableRow(index: i) {
            Text(variant).lineLimit(1).padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
            InspectorPopup(title: "Fitting in " + variant, options: ["Fitted", "Not Fitted"], selection: Binding(get: { fitting.label }, set: { choice in
                guard choice != fitting.label else { return }
                let edit: VariantEdit = choice == "Fitted" ? .fit(variant, designator: component.reference, path: component.uniqueID)
                    : .unfit(variant, designator: component.reference, path: component.uniqueID)
                run { await model.editVariant(edit, project: project) }
            })).padding(.horizontal, 4).padding(.vertical, 3).frame(width: 104).accessibilityIdentifier("part-variant-fitting-" + variant)
            Text(alternate ?? "—").foregroundStyle(alternate == nil ? Inspector.label : Inspector.text).lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 8).frame(width: 92, alignment: .leading)
            Text(parameters.isEmpty ? "—" : parameters.keys.sorted().joined(separator: ", ")).foregroundStyle(parameters.isEmpty ? Inspector.label : Inspector.text)
                .lineLimit(1).truncationMode(.tail).padding(.horizontal, 8).frame(width: 128, alignment: .leading)
                .help(parameters.sorted { $0.key < $1.key }.map { $0.key + " = " + $0.value }.joined(separator: "\n"))
            Menu {
                Button("Alternate Part…") {
                    failure = nil
                    model.chooseAlternate(project: project, variant: variant, component: component) { failure = model.takeVariantFailure($0) }
                }
                Button("Parameter Variations…") { failure = nil; model.variantParameters = .init(project: project, variant: variant, component: component) }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 11)).foregroundStyle(Inspector.label).frame(width: 26, height: Inspector.control).contentShape(Rectangle())
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).frame(width: 26)
                .accessibilityLabel(variant + " variant actions").accessibilityIdentifier("part-variant-actions-" + variant)
        }.accessibilityElement(children: .contain).accessibilityIdentifier("part-variant-row-" + variant)
    }
    /// One variant operation; its failure stays in the tab (the modal and its draft stay open for a retry).
    private func run(_ operation: @escaping @MainActor () async -> Bool) {
        failure = nil
        Task { failure = model.takeVariantFailure(await operation()) }
    }
}

struct VariantPartActions: View {
    let model: BoardViewModel
    let project: URL
    let variant: String
    let component: VariantMatrix.Component
    var body: some View {
        Button("Fitted") { run(.fit(variant, designator: component.reference, path: component.uniqueID)) }
        Button("Not Fitted") { run(.unfit(variant, designator: component.reference, path: component.uniqueID)) }
            .accessibilityIdentifier("variant-not-fitted")
        Button("Alternate Part…") { model.chooseAlternate(project: project, variant: variant, component: component) }
        Button("Parameter Variations…") { model.variantParameters = .init(project: project, variant: variant, component: component) }
        Divider()
        Button("Undo Variant Edit") { Task { await model.editVariant(nil, project: project, history: false) } }
            .disabled((model.variantHistory[project]?.undoCount ?? 0) == 0)
        Button("Redo Variant Edit") { Task { await model.editVariant(nil, project: project, history: true) } }
            .disabled((model.variantHistory[project]?.redoCount ?? 0) == 0)
        Button("Save Variant Changes") { Task { await model.saveVariants(project) } }.disabled(model.variantHistory[project]?.dirty != true)
    }
    private func run(_ edit: VariantEdit) { Task { await model.editVariant(edit, project: project) } }
}

struct VariantParameterDialog: View {
    let request: VariantParameterRequest
    let model: BoardViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [ProjectParameter] = []
    @State private var base: VersionToken?
    @State private var failure: String?
    var body: some View {
        ModalShell(icon: "sw.variant", subtitle: request.component.designator + " · " + request.variant) { Text("Parameter Variations") } trailing: {} content: {
            VStack {
                ProjectParameterTable(rows: $rows)
                if let failure { Text(failure).font(.callout).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("variant-parameters-error") }
            }.padding().frame(maxHeight: .infinity, alignment: .top)
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Button("Apply") {
                failure = nil
                Task {
                    let applied = await model.editVariant(.parameters(request.variant, designator: request.component.reference, values: rows, path: request.component.uniqueID), project: request.project, base: base)
                    // A retry applies the typed rows on the current version.
                    if applied { dismiss() } else { failure = model.takeVariantFailure(false); base = await draft()?.version ?? base }
                }
            }.buttonStyle(ModalButtonStyle(prominent: true)).disabled(model.isLoading || base == nil)
        }.modalSizing(.form)
            .task {
                guard let draft = await draft() else { return }
                rows = draft.rows; base = draft.version
            }
    }
    private func draft() async -> (rows: [ProjectParameter], version: VersionToken)? {
        guard let editor = await model.projectParameterEditor(for: request.project),
              let draft = try? await editor.variantParameterDraft(request.variant, designator: request.component.reference) else { return nil }
        return (draft.rows, draft.version)
    }
}
