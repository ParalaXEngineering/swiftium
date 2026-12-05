import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace

/// Add Profile on the Impedances page, in the look of Add Layer: single-ended or differential, the target and
/// tolerance and a pair's gap. Every signal layer is on, referencing the copper directly above and below (changed later in the stack view). Add solves each width with Swiftium's estimate at the target and runs one "Add Profile"
/// transaction on a board, one write on a `.stackup` file; a refusal stays here with its reason.
struct AddProfileSheet: View {
    let stack: PcbLayerStack
    let editor: any StackupEditing
    /// The new profile's index, once it is shown.
    let added: (Int) -> Void
    @State private var kind = "Single"
    @State private var target = "50"
    @State private var tolerance = "10"
    @State private var gap = ""
    @State private var refusal: String?
    @State private var adding = false
    @Environment(\.dismiss) private var dismiss
    private let unit = EditorSettings.unit()

    private var signals: [PcbLayerStack.Layer] { stack.layers.filter { $0.kind == .signal && $0.layerID != nil } }

    var body: some View {
        ModalShell(icon: "sw.impedance-profile", subtitle: "New impedance profile") { Text("Add Profile") } trailing: {} content: {
            VStack(alignment: .leading, spacing: 0) {
                InspectorSection(title: "Profile", note: "Widths are Swiftium's estimate at the target; the saved profile is not recomputed here. A layer Swiftium cannot estimate is left out. "
                                 + (editor is StackupFileEditor ? "Remove Profile deletes it." : "Undo removes it.")) {
                    InspectorLabeled(label: "Type") {
                        InspectorSegmented(title: "Type", options: ["Single", "Differential"], selection: $kind).frame(maxWidth: 220)
                            .accessibilityIdentifier("add-profile-type")
                    }
                    InspectorLabeled(label: "Target (Ω)") { field("Target", $target, "add-profile-target") }
                    InspectorLabeled(label: "Tolerance (%)") { field("Tolerance", $tolerance, "add-profile-tolerance") }
                    if kind == "Differential" {
                        InspectorLabeled(label: "Gap (\(unit.rawValue))") { field("Gap", $gap, "add-profile-gap") }
                    }
                }
                if adding { ProgressView("Solving widths…").font(.system(size: 12)).padding(.horizontal, 12).accessibilityIdentifier("add-profile-progress") }
                if let refusal {
                    Label(refusal, systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 12).padding(.top, 4).accessibilityIdentifier("add-profile-refusal")
                }
                Spacer(minLength: 0)
            }
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
                .disabled(adding).accessibilityIdentifier("add-profile-cancel")
            Button("Add", action: add).buttonStyle(ModalButtonStyle(prominent: true)).disabled(adding).accessibilityIdentifier("add-profile-add")
        }
        .font(.system(size: 12))
        #if os(macOS)
        .controlSize(.small)
        #endif
        .modalSizing(.form)
        .interactiveDismissDisabled(adding)
        .onAppear { gap = PropertyFormat.length(78_740, unit) }  // 0.2 mm
        .onChange(of: kind) { _, new in if ["50", "100"].contains(target) { target = new == "Single" ? "50" : "100" } }
    }

    private func field(_ title: String, _ text: Binding<String>, _ id: String) -> some View {
        InspectorBox {
            TextField(title, text: text).textFieldStyle(.plain).autocorrectionDisabled().onSubmit(add).accessibilityIdentifier(id)
        }
        .frame(maxWidth: 120)
    }

    private func add() {
        guard !adding else { return }
        refusal = nil
        guard let ohm = Double(target.trimmingCharacters(in: .whitespaces)) else { refusal = "The target needs a whole number of ohms."; return }
        guard let percent = Double(tolerance.trimmingCharacters(in: .whitespaces)) else { refusal = "The tolerance needs a percentage."; return }
        let differential = kind == "Differential"
        let gapTicks = differential ? PropertyFormat.parseLength(gap, unit) : nil
        if differential, gapTicks == nil { refusal = "The gap needs a length."; return }
        // Every signal layer, each referencing the copper directly above and below; the stack view changes them later.
        let chosen = signals.map { layer -> (layer: UInt32, top: UInt32?, bottom: UInt32?) in
            let refs = PcbImpedanceDetail.defaultReferences(stack, layer: layer.layerID!)
            return (layer.layerID!, refs.top, refs.bottom)
        }
        let count = stack.impedanceProfiles.count
        adding = true
        Task {
            let done = await editor.addProfile(stack, differential: differential, target: ohm, tolerance: percent, gap: gapTicks, lines: chosen)
            adding = false
            if done { added(count); dismiss() } else {
                // The writer's reason here, not also in the window's banner.
                refusal = editor.error ?? "The profile was not added."; editor.error = nil
            }
        }
    }
}

/// The Impedances page's Add Profile sheet and Remove Profile confirmation (`StackupEditing.profileRequest`, opened by the
/// cluster's `stack.addProfile` / `stack.removeProfile`); the added profile is selected, a removal selects the first one.
struct ProfileRequests: ViewModifier {
    let editor: (any StackupEditing)?
    let stack: PcbLayerStack
    @Binding var profile: Int?

    private var removal: (profile: PcbConstraintEdit.ProfileRef, message: String)? {
        if case .remove(_, let p, let message)? = editor?.profileRequest { return (p, message) }
        return nil
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { editor?.profileRequest.flatMap { if case .add = $0 { $0 } else { nil } } }, set: { editor?.profileRequest = $0 })) { _ in
                if let editor { AddProfileSheet(stack: stack, editor: editor) { profile = $0 } }
            }
            .confirmationDialog(removal?.message ?? "", isPresented: Binding(get: { removal != nil }, set: { if !$0 { editor?.profileRequest = nil } }), titleVisibility: .visible) {
                Button("Remove Profile", role: .destructive) {
                    guard let editor, let ref = removal?.profile else { return }
                    editor.profileRequest = nil
                    Task { if await editor.confirmRemoveProfile(ref) { profile = 0 } }
                }
                .accessibilityIdentifier("remove-profile-confirm")
                Button("Cancel", role: .cancel) {}
            }
    }
}
