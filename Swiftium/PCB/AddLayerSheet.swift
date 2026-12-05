import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace

/// Add Layer Above / Below (PE6 from the Layers cluster), in the Inspector look of the app's small edit sheets: the new copper
/// layer's kind and an optional name. Add runs one "Add Layer" transaction on a board, one write on a `.stackup` file (a
/// dielectric goes below the new layer, a copy of the one it is placed on), selects the new layer and closes; a refusal stays
/// here with the writer's reason.
struct AddLayerSheet: View {
    let request: PcbConstraintsModel.AddLayerRequest
    let editor: any StackupEditing
    /// The new layer's row, once it is shown.
    let added: (PcbLayerStack.Layer.ID) -> Void
    @State private var kind: String
    @State private var name = ""
    @State private var refusal: String?
    @State private var adding = false
    @Environment(\.dismiss) private var dismiss

    init(request: PcbConstraintsModel.AddLayerRequest, editor: any StackupEditing, added: @escaping (PcbLayerStack.Layer.ID) -> Void) {
        self.request = request; self.editor = editor; self.added = added
        _kind = State(initialValue: request.signal ? "Signal" : "Plane")
    }

    /// The kinds with a free id (30 Mid-Layers, 16 Internal Planes).
    private var kinds: [String] { [request.signal ? "Signal" : nil, request.plane ? "Plane" : nil].compactMap { $0 } }

    var body: some View {
        ModalShell(icon: "sw.layer-rail", subtitle: "New copper layer") { Text(request.title) } trailing: {} content: {
            VStack(alignment: .leading, spacing: 0) {
                InspectorSection(title: "New copper layer", note: "A dielectric goes below it, a copy of the one it is placed on. "
                                 + (editor is StackupFileEditor ? "Delete Layer removes both." : "Undo removes both.")) {
                    InspectorLabeled(label: "Kind") {
                        InspectorSegmented(title: "Kind", options: kinds, selection: $kind).frame(maxWidth: 220).accessibilityIdentifier("add-layer-kind")
                    }
                    InspectorLabeled(label: "Name") {
                        InspectorBox {
                            TextField("Name", text: $name, prompt: Text("The board's saved name for its id")).textFieldStyle(.plain).autocorrectionDisabled()
                                .onSubmit(add).accessibilityIdentifier("add-layer-name")
                        }
                    }
                }
                if adding {
                    ProgressView(editor.layerWork ?? "Adding the layer…").font(.system(size: 12)).padding(.horizontal, 12).accessibilityIdentifier("add-layer-progress")
                }
                if let refusal {
                    Label(refusal, systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 12).padding(.top, 4).accessibilityIdentifier("add-layer-refusal")
                }
                Spacer(minLength: 0)
            }
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
                .disabled(!editor.canCancelAddLayer(adding: adding)).accessibilityIdentifier("add-layer-cancel")
            Button("Add", action: add).buttonStyle(ModalButtonStyle(prominent: true)).disabled(adding || kinds.isEmpty).accessibilityIdentifier("add-layer-add")
        }
        .font(.system(size: 12))
        #if os(macOS)
        .controlSize(.small)
        #endif
        .modalSizing(.form)
        .interactiveDismissDisabled(!editor.canCancelAddLayer(adding: adding))
    }

    private func add() {
        guard !adding else { return }
        adding = true; refusal = nil
        let typed = name.trimmingCharacters(in: .whitespaces)
        Task {
            let layer = await editor.addStackLayer(request.layer, below: request.below, plane: kind == "Plane", name: typed.isEmpty ? nil : typed)
            adding = false
            if let layer { added(layer); dismiss() } else {
                // The writer's reason here, not also in the window's banner.
                refusal = editor.error ?? "The layer was not added."; editor.error = nil
            }
        }
    }
}
