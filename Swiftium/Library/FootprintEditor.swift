import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumSTEP
import UniformTypeIdentifiers
import SwiftiumEditorLibrary

/// Footprint Properties in the J5 Inspector look (QM-U4): the footprint's name, description and height, its linked STEP models
/// as a table, and the selected model's placement. Done publishes everything once; Cancel and Esc keep nothing.
struct FootprintEditor: View {
    let viewer: LibraryViewer
    @Bindable var draft: FootprintDraft
    @State private var importing = false
    @State private var measuring = false
    var body: some View {
        ModalShell(icon: "sw.footprint", subtitle: draft.summary) { Text("Footprint Properties") } trailing: {} content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    InspectorSection(title: "Footprint") {
                        InspectorLabeled(label: "Name") { field("Name", $draft.name) }
                        InspectorLabeled(label: "Description") { field("Description", $draft.description) }
                        InspectorLabeled(label: "Height") { field("Height", $draft.height, length: true).frame(width: 120) }
                    }
                    bodies
                    if let slot = draft.bodySlot, draft.placements[slot] != nil { placement(slot) }
                    if let error = draft.error {
                        Text(error).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled).padding(12)
                    }
                }
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("footprint-properties-fields")
            .background(Inspector.panel)
            .disabled(viewer.isMutating || viewer.reservedClose || draft.committing)
        } footer: {
            if measuring { ProgressView().controlSize(.small); Text("Reading STEP model…").font(.system(size: 11)).foregroundStyle(Inspector.label) }
            ModalCommitHints()
            Spacer(minLength: 8)
            Button("Cancel", role: .cancel, action: cancel).buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Button("Done") {
                Task {
                    // A body whose X/Y tilt changed is re-measured from its model off the main actor first; Done waits as for Link STEP.
                    await draft.commit(viewer: viewer) { edit, step in
                        measuring = true; defer { measuring = false }
                        return await Task.detached { STEPModelLoader.outlining(edit, step: step) }.value
                    }
                }
            }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(viewer.isMutating || measuring || draft.committing).accessibilityIdentifier("footprint-done")
        }
        .font(.system(size: 12))
        #if os(macOS)
        .controlSize(.small)
        .onExitCommand(perform: cancel)
        #endif
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "step") ?? .data, UTType(filenameExtension: "stp") ?? .data]) { result in
            do {
                let url = try result.get(), scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let edit = try FootprintAuthoring.linkSTEP(contentsOf: url)
                // The model's footprint outline is measured off the main actor; a STEP the reader refuses links with the square.
                // Done waits for it, so the link is never dropped by a commit that ran first.
                measuring = true
                Task {
                    let measured = await Task.detached { STEPModelLoader.outlining(edit) }.value
                    draft.link(measured); measuring = false
                }
            } catch { draft.error = String(describing: error) }
        }
        .modalSizing(.form)
    }
    private func cancel() { viewer.footprintDraft = nil }
    private var bodies: some View {
        let slots = draft.bodies.keys.sorted()
        return InspectorSection(title: "3D Bodies", note: "\(slots.count)") {
            InspectorTable(columns: [("STEP model", nil), ("Standoff", 96)], add: { if !measuring { importing = true } }, remove: { if let slot = draft.bodySlot { draft.removeBody(slot) } },
                           canRemove: draft.bodySlot != nil, addTitle: "Link STEP File…", removeTitle: "Remove Body", addID: "footprint-link-step") {
                if slots.isEmpty {
                    Text("No STEP model linked").font(.system(size: 11.5)).foregroundStyle(Inspector.label).padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, minHeight: Inspector.control, alignment: .leading)
                }
                ForEach(Array(slots.enumerated()), id: \.element) { n, slot in
                    let body = draft.bodies[slot]!
                    InspectorTableRow(index: n, selected: draft.bodySlot == slot) {
                        Text(body.name.isEmpty ? "Body \(slot)" : body.name).lineLimit(1).truncationMode(.middle).padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
                        Text(draft.placements[slot]?.standoff ?? "—").lineLimit(1).padding(.horizontal, 8).frame(width: 96, alignment: .leading)
                    }.contentShape(Rectangle()).onTapGesture { draft.bodySlot = slot }
                        .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
                }
            }
        }
    }
    private func placement(_ slot: UInt32) -> some View {
        func value(_ path: WritableKeyPath<FootprintDraft.Placement, String>) -> Binding<String> {
            Binding(get: { draft.placements[slot]?[keyPath: path] ?? "" }, set: { draft.placements[slot]?[keyPath: path] = $0 })
        }
        return InspectorSection(title: "Placement") {
            InspectorLabeled(label: "Position") {
                field("X", value(\.x), prefix: "X", length: true)
                field("Y", value(\.y), prefix: "Y", length: true)
            }
            InspectorLabeled(label: "Standoff") { field("Standoff", value(\.standoff), length: true).frame(width: 120) }
            InspectorLabeled(label: "Rotation") { field("Rotation", value(\.rotation), suffix: "°", numeric: true).frame(width: 120) }
            InspectorLabeled(label: "3D rotation") {
                field("3D X rotation", value(\.rotationX), prefix: "X", suffix: "°", numeric: true)
                field("3D Y rotation", value(\.rotationY), prefix: "Y", suffix: "°", numeric: true)
                field("3D Z rotation", value(\.rotationZ), prefix: "Z", suffix: "°", numeric: true)
            }
        }
    }
    /// A field as the other modals' Location rows: the value leading, its unit (`length`: the draft's) grey on the right.
    @ViewBuilder private func field(_ title: String, _ text: Binding<String>, prefix: String? = nil, suffix: String? = nil, numeric: Bool = false,
                                    length: Bool = false) -> some View {
        InspectorBox(prefix: prefix, suffix: length ? draft.unit.rawValue : suffix) {
            let box = TextField(title, text: length ? Self.unitless(text, draft.unit) : text).textFieldStyle(.plain).autocorrectionDisabled().accessibilityLabel(title)
            if numeric || length { box.numericKeyboard() } else { box }
        }
    }
    /// `text` ("12.5 mil") without its unit; typing keeps a unit the user names (mil or mm), else adds the field's, so unchanged
    /// text stays the shown text (and the stored exact value).
    static func unitless(_ text: Binding<String>, _ unit: LengthUnit) -> Binding<String> {
        let suffix = " " + unit.rawValue
        return Binding(get: { text.wrappedValue.hasSuffix(suffix) ? String(text.wrappedValue.dropLast(suffix.count)) : text.wrappedValue }, set: { value in
            let named = LengthUnit.allCases.contains { value.trimmingCharacters(in: .whitespaces).lowercased().hasSuffix($0.rawValue) }
            text.wrappedValue = value + (named || value.isEmpty ? "" : suffix)
        })
    }
}
