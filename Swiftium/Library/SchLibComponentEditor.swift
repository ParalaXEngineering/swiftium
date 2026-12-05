import Foundation
import SwiftiumEditor
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorLibrary

/// SchLib Component Properties in the J5 Inspector look (QM-U4), tabbed like the Part board: General (identity and units),
/// Parameters (a table with visibility), Footprints (links and the selected link's pin mapping). Done publishes everything
/// once; Cancel and Esc keep nothing.
struct SchLibComponentEditor: View {
    let viewer: LibraryViewer
    @Bindable var draft: SchLibComponentDraft
    @State private var tab = "General"
    var body: some View {
        ModalShell(icon: "sw.symbol", subtitle: draft.summary) { Text("Component Properties") } trailing: {} content: {
            VStack(spacing: 0) {
                InspectorTabs(tabs: [("General", nil), ("Parameters", draft.parameters.count), ("Footprints", draft.footprints.count)], selection: $tab)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        switch tab {
                        case "Parameters": parameters
                        case "Footprints": footprints
                        default: general
                        }
                        if let error = draft.error {
                            Text(error).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled).padding(12)
                        }
                    }
                }
                .accessibilityElement(children: .contain).accessibilityIdentifier("component-properties-fields")
            }
            .background(Inspector.panel)
            .disabled(viewer.isMutating || viewer.reservedClose)
        } footer: {
            ModalCommitHints()
            Spacer(minLength: 8)
            Button("Cancel", role: .cancel, action: cancel).buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Button("Done") { Task { await draft.commit(viewer: viewer) } }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(viewer.isMutating).accessibilityIdentifier("component-done")
        }
        .font(.system(size: 12))
        #if os(macOS)
        .controlSize(.small)
        .onExitCommand(perform: cancel)
        #endif
        .modalSizing(ModalLayout(minSize: CGSize(width: 550, height: 550), maxWidth: 720))
    }
    private func cancel() { viewer.componentDraft = nil }

    // MARK: General

    private var general: some View {
        Group {
            InspectorSection(title: "Component") {
                InspectorLabeled(label: "Name") { field("Library reference", $draft.properties.libraryReference) }
                InspectorLabeled(label: "Design Item ID") { field("Design item ID", $draft.properties.designItemID) }
                InspectorLabeled(label: "Designator") { field("Designator prefix", $draft.properties.designator).frame(width: 120) }
                InspectorLabeled(label: "Comment") { field("Comment", $draft.properties.comment) }
                InspectorLabeled(label: "Description") { field("Description", $draft.properties.description) }
            }
            InspectorSection(title: "Units", note: "\(draft.snapshot.unitCount)") {
                InspectorTable(columns: [("Unit", nil), ("", 34)], add: draft.addUnit, remove: { if let part = draft.selectedUnit { draft.removeUnit(part) } },
                               canRemove: draft.selectedUnit != nil && draft.snapshot.unitCount > 1, addTitle: "Add Unit", removeTitle: "Remove Unit", addID: "component-add-unit") {
                    ForEach(1...draft.snapshot.unitCount, id: \.self) { part in
                        let selected = draft.selectedUnit == part
                        InspectorTableRow(index: part - 1, selected: selected) {
                            Text(LibraryProperties.partName(part)).padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
                            Button { draft.moveUnitUp(part) } label: {
                                Image(systemName: "arrow.up").font(.system(size: 10, weight: .semibold)).frame(width: 34, height: Inspector.control).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(part == 1).opacity(part == 1 ? 0 : 1).accessibilityLabel("Move \(LibraryProperties.partName(part)) Up")
                        }.contentShape(Rectangle()).onTapGesture { draft.selectedUnit = part }
                    }
                }
                Text("Removing a unit deletes its pins and graphics, including their owned parameters.").font(.system(size: 10.5)).foregroundStyle(Inspector.label)
            }
        }
    }

    // MARK: Parameters

    private var parameters: some View {
        InspectorSection(title: "Parameters", note: "\(draft.parameters.count)") {
            InspectorTable(columns: [("", 26), ("Name", 130), ("Value", nil)], add: draft.addParameter, remove: { if let slot = draft.selectedParameter { draft.removeParameter(slot) } },
                               canRemove: draft.selectedParameter != nil, addTitle: "Add Parameter", removeTitle: "Remove Parameter", addID: "component-add-parameter") {
                    if draft.parameters.isEmpty { empty("No parameters") }
                    ForEach(Array(draft.parameters.enumerated()), id: \.element.id) { n, row in
                        InspectorTableRow(index: n, selected: draft.selectedParameter == row.slot) {
                            Button { draft.selectedParameter = row.slot; draft.parameters[n].visible.toggle() } label: {
                                Image(systemName: row.visible ? "eye" : "eye.slash").font(.system(size: 10)).frame(width: 26, height: Inspector.control).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel("Visible").accessibilityValue(row.visible ? "Yes" : "No")
                            TextField("Name", text: $draft.parameters[n].name).textFieldStyle(.plain).autocorrectionDisabled().padding(.horizontal, 8).frame(width: 130)
                            TextField("Value", text: $draft.parameters[n].value).textFieldStyle(.plain).autocorrectionDisabled().padding(.horizontal, 8)
                        }.contentShape(Rectangle()).simultaneousGesture(TapGesture().onEnded { draft.selectedParameter = row.slot })
                    }
                }.font(.system(size: 12))
            Text("Comment is edited on the General tab. New parameters start hidden.").font(.system(size: 10.5)).foregroundStyle(Inspector.label)
        }
    }

    // MARK: Footprints

    private var footprints: some View {
        Group {
            InspectorSection(title: "Footprint Models", note: "\(draft.footprints.count)") {
                InspectorTable(columns: [("", 26), ("Model", 130), ("Library", nil)], add: draft.addFootprint, remove: { if let slot = draft.selectedFootprint { draft.removeFootprint(slot) } },
                               canRemove: draft.selectedFootprint != nil, addTitle: "Add Footprint", removeTitle: "Remove Footprint", addID: "component-add-footprint") {
                    if draft.footprints.isEmpty { empty("No footprint linked") }
                    ForEach(Array(draft.footprints.enumerated()), id: \.element.id) { n, row in
                        InspectorTableRow(index: n, selected: draft.selectedFootprint == row.slot) {
                            Button { draft.selectedFootprint = row.slot; draft.makeCurrent(row.slot) } label: {
                                Image(systemName: row.value.current ? "largecircle.fill.circle" : "circle").font(.system(size: 10)).frame(width: 26, height: Inspector.control).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel("Current").accessibilityValue(row.value.current ? "Yes" : "No")
                            Text(row.value.name).lineLimit(1).padding(.horizontal, 8).frame(width: 130, alignment: .leading)
                            Text(row.value.library.isEmpty ? "—" : row.value.library).lineLimit(1).truncationMode(.middle).padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
                        }.contentShape(Rectangle()).onTapGesture { draft.selectedFootprint = row.slot }
                    }
                }
            }
            if let n = draft.footprints.firstIndex(where: { $0.slot == draft.selectedFootprint }) {
                InspectorSection(title: "Selected Footprint") {
                    InspectorLabeled(label: "Model name") { field("Model name", $draft.footprints[n].value.name) }
                    InspectorLabeled(label: "Library") { field("Library", $draft.footprints[n].value.library) }
                    InspectorLabeled(label: "Description") { field("Description", $draft.footprints[n].value.description) }
                    InspectorLabeled(label: "") {
                        Toggle("Current footprint", isOn: Binding(get: { draft.footprints[n].value.current }, set: { on in
                            if on { draft.makeCurrent(draft.footprints[n].slot) } else { draft.footprints[n].value.current = false }
                        })).toggleStyle(InspectorCheckboxStyle())
                    }
                }
                pinMap(n)
            }
        }
    }
    private func pinMap(_ n: Int) -> some View {
        let pins = draft.mappingPins(draft.footprints[n])
        return InspectorSection(title: "Pin Mapping", note: "\(draft.footprints[n].mappings.count)") {
            InspectorTable(columns: [("Pin", 70), ("Pads", nil)]) {
                if pins.isEmpty { empty("No pins") }
                ForEach(Array(pins.enumerated()), id: \.element) { i, pin in
                    InspectorTableRow(index: i) {
                        Text(pin).padding(.horizontal, 8).frame(width: 70, alignment: .leading)
                        TextField("Same as pin", text: pads(n, pin)).textFieldStyle(.plain).autocorrectionDisabled().padding(.horizontal, 8)
                    }
                }
            }
            Text("Unmapped pins use the pad with their designator. Separate several pads with commas.").font(.system(size: 10.5)).foregroundStyle(Inspector.label)
        }
    }
    private func pads(_ n: Int, _ pin: String) -> Binding<String> {
        Binding(get: { draft.footprints[n].mappings.first { $0.pin == pin }?.pads.joined(separator: ", ") ?? "" }, set: { value in
            var mappings = draft.footprints[n].mappings
            let pads = value.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            let row = mappings.firstIndex { $0.pin == pin }
            if value.trimmingCharacters(in: .whitespaces).isEmpty { row.map { _ = mappings.remove(at: $0) } }
            else if let row { mappings[row].pads = pads } else { mappings.append(.init(pin: pin, pads: pads)) }
            draft.footprints[n].mappings = mappings
        })
    }

    // MARK: Pieces

    private func empty(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(Inspector.label).padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: Inspector.control, alignment: .leading)
    }
    private func field(_ title: String, _ text: Binding<String>) -> some View {
        InspectorBox { TextField(title, text: text).textFieldStyle(.plain).autocorrectionDisabled().accessibilityLabel(title) }
    }
}
