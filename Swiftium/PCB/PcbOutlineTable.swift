import SwiftiumEditorPCB
import SwiftiumEditorLibrary
import SwiftiumSession
import SwiftUI

/// A region's Outline as the boards' vertex table (#, X, Y, Segment) with a + / − bar and the arc / line buttons at its right;
/// the raw text stays one toggle away (arcs' centres and directions are edited there, and it is the fallback for text the table
/// cannot read). A row's tap selects it: + adds after it (else the last), − removes it (else the last), arc and line act on it.
/// Every edit is the draft's text; a read-only outline is the same table as text.
struct PcbOutlineTable: View {
    @Binding var text: String
    let unit: LengthUnit
    let locale: Locale
    let editable: Bool
    @FocusState private var focusedCell: Int?
    @State private var rawText = false
    @State private var selected: Int?
    @State private var kept: PcbOutlineText?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !rawText, let parsed = current {
                let rows = parsed.vertices.count, chosen = selected.map { min($0, rows - 1) }
                InspectorTable(columns: [("#", 34), ("X", nil), ("Y", nil), ("Segment", 120)],
                               add: editable ? { change { $0.insert(after: chosen ?? rows - 1); selected = (chosen ?? rows - 1) + 1 } } : nil,
                               remove: editable ? { change { $0.remove(vertex: chosen ?? rows - 1) }; selected = nil } : nil,
                               canRemove: parsed.canRemove, addTitle: "Add vertex", removeTitle: "Remove vertex",
                               addID: "pcb-outline-add", removeID: "pcb-outline-remove",
                               trailing: editable ? AnyView(HStack(spacing: 0) {
                                   Inspector.separator.frame(width: 1, height: 12)
                                   segmentButton("arrow.triangle.turn.up.right.diamond", "Make segment an arc", id: "pcb-outline-arc", chosen) { $0.makeArc(vertex: $1) }
                                   Inspector.separator.frame(width: 1, height: 12)
                                   segmentButton("line.diagonal", "Make segment a line", id: "pcb-outline-line", chosen) { $0.makeLine(vertex: $1) }
                               }) : nil) {
                    ForEach(0..<rows, id: \.self) { row in
                        InspectorTableRow(index: row, selected: chosen == row) {
                            Text("\(row + 1)").opacity(0.7).padding(.horizontal, 8).frame(width: 34, alignment: .leading)
                            coordinate(parsed, row, 0)
                            coordinate(parsed, row, 1)
                            Text(parsed.segment(row, locale: locale)).lineLimit(1).padding(.horizontal, 8).frame(width: 120, alignment: .leading)
                        }
                        .contentShape(Rectangle()).simultaneousGesture(TapGesture().onEnded { selected = row })
                        .accessibilityAddTraits(chosen == row ? .isSelected : [])
                        .accessibilityIdentifier("pcb-outline-row-\(row + 1)")
                    }
                }
            } else {
                TextField("Outline", text: $text, axis: .vertical).textFieldStyle(.plain).font(.system(size: 12).monospacedDigit())
                    .disabled(!editable)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(Inspector.field, in: RoundedRectangle(cornerRadius: 5)).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Inspector.fieldBorder))
                    .accessibilityLabel("Outline: vertices separated by semicolons").accessibilityIdentifier("pcb-outline-text")
            }
            if editable {
                Toggle("Edit coordinate text", isOn: $rawText).toggleStyle(InspectorCheckboxStyle()).accessibilityIdentifier("pcb-outline-text-mode")
            }
        }
        .onChange(of: focusedCell) { _, cell in if let cell { selected = cell / 2 } }
        .accessibilityElement(children: .contain).accessibilityIdentifier("pcb-field-Outline")
    }
    /// The outline the text reads as; while a cell holds a transient value ("", "-", "1.") the text does not parse, so the table
    /// keeps the last edited outline (cells as typed) and the focused cell survives. The draft still gets the text, and its refusal shows.
    private var current: PcbOutlineText? { PcbOutlineText(text, unit: unit) ?? kept }
    /// The text with `edit` applied to the outline.
    private func change(_ edit: (inout PcbOutlineText) -> Void) {
        guard var updated = current else { return }
        edit(&updated); kept = updated; text = updated.text
    }
    private func segmentButton(_ symbol: String, _ title: String, id: String, _ chosen: Int?, _ edit: @escaping (inout PcbOutlineText, Int) -> Void) -> some View {
        Button { if let chosen { change { edit(&$0, chosen) } } } label: {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(Inspector.label).frame(width: 26, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(chosen == nil).accessibilityLabel(title).accessibilityIdentifier(id)
    }
    @ViewBuilder private func coordinate(_ parsed: PcbOutlineText, _ row: Int, _ axis: Int) -> some View {
        let name = axis == 0 ? "X" : "Y"
        if editable {
            TextField(name, text: Binding(get: { parsed.coordinate(row, axis) }, set: { value in
                change { $0.set(value, vertex: row, axis: axis, unit: unit, locale: locale) }
            })).textFieldStyle(.plain).autocorrectionDisabled().numericKeyboard().padding(.horizontal, 8).frame(maxWidth: .infinity)
                .focused($focusedCell, equals: row * 2 + axis)
                .accessibilityLabel("Outline vertex \(row + 1) \(name)").accessibilityIdentifier("pcb-outline-\(row + 1)-\(name)")
        } else {
            Text(parsed.coordinate(row, axis)).padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Outline vertex \(row + 1) \(name)").accessibilityIdentifier("pcb-outline-\(row + 1)-\(name)")
        }
    }
}
