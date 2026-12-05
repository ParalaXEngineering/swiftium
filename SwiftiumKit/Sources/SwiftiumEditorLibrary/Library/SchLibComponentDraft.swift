import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

/// SchLib Component Properties (QM-U4): every change stays in the draft until Done publishes it as one undoable transaction;
/// Cancel keeps nothing. Unit changes are staged on a private fork (pins and unit count follow at once); added parameters and
/// footprint links wait under local keys from `UInt32.max` down. Done resolves everything on a fresh fork of the live version,
/// in order, so an added record's slot is the one the replay allocates (a refused Done may consume slots, editor-ux Rules).
/// Stored parameters take their final name, value and visibility (`hidden`) together through `replaceObject`, keeping their
/// records; the final names are checked together, so renames that depend on each other apply in any order.
@MainActor @Observable public final class SchLibComponentDraft: Identifiable {
    public struct ParameterRow: Identifiable, Equatable {
        public let slot: UInt32
        public var name, value: String
        public var visible: Bool
        public var id: UInt32 { slot }
    }
    public struct FootprintRow: Identifiable, Equatable {
        public let slot: UInt32
        public var value: SchLibFootprint
        public var mappings: [SchLibPinMapping]
        public var id: UInt32 { slot }
    }
    public let id = UUID()
    public let item: EditableLibraryItemID
    public let base: VersionToken
    private var library: EditableLibrary
    private var staged: [LibraryEdit] = []
    public private(set) var snapshot: SchLibComponent
    private var nextKey = UInt32.max
    public var properties: SchLibComponentProperties
    public var parameters: [ParameterRow] = []
    public var footprints: [FootprintRow] = []
    public var selectedUnit: Int?
    public var selectedParameter: UInt32?
    public var selectedFootprint: UInt32?
    public var error: String?
    public init(item: EditableLibraryItemID, base: VersionToken, library: EditableLibrary) throws(CommandError) {
        guard let value = library.items[item] else { throw .invalidArgument("Missing library item") }
        self.item = item; self.base = base; self.library = try library.forked()
        let snapshot = try SchLibComponent(value); self.snapshot = snapshot; properties = snapshot.properties
        parameters = snapshot.parameters.map { .init(slot:$0.slot,name:$0.name,value:$0.value,visible:!hidden($0.slot)) }
        footprints = snapshot.footprints.map { .init(slot:$0.slot,value:$0.value,mappings:$0.mappings) }
    }
    /// Pins of the component plus pins a mapping still names (a removed unit's), so their rows can be cleared.
    public func mappingPins(_ row: FootprintRow) -> [String] { Array(Set(snapshot.pins + row.mappings.map(\.pin))).sorted() }
    public var summary: String {
        [properties.libraryReference,properties.designator,snapshot.unitCount == 1 ? "1 unit" : "\(snapshot.unitCount) units"].filter { !$0.isEmpty }.joined(separator:" · ")
    }
    private func node(_ slot: UInt32, in library: EditableLibrary) -> (SchematicNodeID,SchematicNode)? {
        guard let sheet = library.items[item]?.schematic,let id = SchematicNodeID(sheet.document,slot),let node = sheet.nodes[id] else { return nil }
        return (id,node)
    }
    private func hidden(_ slot: UInt32) -> Bool { node(slot,in:library)?.1.hidden ?? true }

    // MARK: Staged structure

    @discardableResult private func stage(_ action: SchLibComponentEdit) -> Bool {
        do {
            let next = try LibraryEdit.component(item,action).apply(to:library)
            snapshot = try SchLibComponent(next.items[item]!); library = next; staged.append(.component(item,action)); error = nil; return true
        } catch { self.error = String(describing:error); return false }
    }
    public func addUnit() { if stage(.addUnit) { selectedUnit = snapshot.unitCount } }
    public func removeUnit(_ part: Int) { if stage(.removeUnit(part)) { selectedUnit = nil } }
    public func moveUnitUp(_ part: Int) {
        guard part > 1 else { return }
        var order = Array(1...snapshot.unitCount); order.swapAt(part-1,part-2)
        if stage(.reorderUnits(order)) { selectedUnit = part-1 }
    }
    private func key() -> UInt32 { defer { nextKey -= 1 }; return nextKey }
    /// A new hidden parameter (Altium's default) named "Parameter", "Parameter 2"... clashing with no row's name.
    public func addParameter() {
        let taken = Set(parameters.map { $0.name.uppercased() })
        let name = (1...).lazy.map { $0 == 1 ? "Parameter" : "Parameter \($0)" }.first { !taken.contains($0.uppercased()) }!
        let row = ParameterRow(slot:key(),name:name,value:"",visible:false)
        parameters.append(row); selectedParameter = row.slot
    }
    public func removeParameter(_ slot: UInt32) {
        parameters.removeAll { $0.slot == slot }; if selectedParameter == slot { selectedParameter = nil }
    }
    public func addFootprint() {
        let row = FootprintRow(slot:key(),value:.init(name:"Footprint",current:footprints.isEmpty),mappings:[])
        footprints.append(row); selectedFootprint = row.slot
    }
    public func removeFootprint(_ slot: UInt32) {
        footprints.removeAll { $0.slot == slot }; if selectedFootprint == slot { selectedFootprint = nil }
    }
    /// One current footprint, as the session keeps it.
    public func makeCurrent(_ slot: UInt32) { for i in footprints.indices { footprints[i].value.current = footprints[i].slot == slot } }

    // MARK: Done

    /// The final parameter rows, checked together as the session checks one.
    private func checkParameters() throws(CommandError) {
        var names: Set<String> = []
        for row in parameters {
            guard !row.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,![row.name,row.value].contains(where: { $0.contains("\0") || $0.contains("|") }) else { throw .invalidArgument("Enter a nonempty, delimiter-free name or value") }
            guard row.name.caseInsensitiveCompare("Comment") != .orderedSame else { throw .invalidArgument("Edit Comment through component properties") }
            guard names.insert(row.name.uppercased()).inserted else { throw .invalidArgument("Duplicate component parameter") }
        }
    }
    /// Every change resolved in order on a fresh fork of `live`: staged units, removals, properties, stored parameters, added
    /// parameters (their new slot found on the fork for visibility), then footprint links (the current one last: the session
    /// clears the others).
    public func edits(on live: EditableLibrary) throws(CommandError) -> [LibraryEdit] {
        var trial = try live.forked(), edits: [LibraryEdit] = []
        func add(_ edit: LibraryEdit) throws(CommandError) { trial = try edit.apply(to:trial); edits.append(edit) }
        func current() throws(CommandError) -> SchLibComponent {
            guard let value = trial.items[item] else { throw .invalidArgument("Missing library item") }
            return try SchLibComponent(value)
        }
        let storedParameters = Dictionary(uniqueKeysWithValues:snapshot.parameters.map { ($0.slot,$0) })
        let storedFootprints = Dictionary(uniqueKeysWithValues:snapshot.footprints.map { ($0.slot,$0) })
        for edit in staged { try add(edit) }
        for slot in storedParameters.keys.sorted() where !parameters.contains(where: { $0.slot == slot }) { try add(.component(item,.removeParameter(slot))) }
        for slot in storedFootprints.keys.sorted() where !footprints.contains(where: { $0.slot == slot }) { try add(.component(item,.removeFootprint(slot))) }
        if properties != snapshot.properties { try add(.component(item,.properties(properties))) }
        try checkParameters()
        for row in parameters where storedParameters[row.slot] != nil {
            guard let (id,node) = self.node(row.slot,in:trial) else { throw .invalidArgument("Missing component parameter") }
            var next = node; next.properties["NAME"] = row.name; next.content = .text(row.value); next.hidden = !row.visible
            if next != node { try add(.replaceObject(item,.node(id),.node(next))) }
        }
        for row in parameters where storedParameters[row.slot] == nil {
            let before = Set(try current().parameters.map(\.slot))
            try add(.component(item,.parameter(slot:nil,name:row.name,value:row.value)))
            if row.visible,let slot = try current().parameters.first(where: { !before.contains($0.slot) })?.slot,let (id,node) = self.node(slot,in:trial) {
                var shown = node; shown.hidden = false; try add(.replaceObject(item,.node(id),.node(shown)))
            }
        }
        for row in footprints.sorted(by: { !$0.value.current && $1.value.current }) {
            var slot = row.slot
            if let old = storedFootprints[row.slot] {
                if row.value != old.value { try add(.component(item,.footprint(slot:slot,row.value))) }
            } else {
                let before = Set(try current().footprints.map(\.slot))
                try add(.component(item,.footprint(slot:nil,row.value)))
                guard let new = try current().footprints.first(where: { !before.contains($0.slot) })?.slot else { throw .invalidArgument("Missing component footprint link") }
                slot = new
            }
            if row.mappings != (storedFootprints[row.slot]?.mappings ?? []) { try add(.component(item,.pinMap(model:slot,row.mappings))) }
        }
        return edits
    }
    /// Done: one transaction (with nothing to publish it just closes). A refusal keeps the draft open with its reason.
    @discardableResult public func commit(viewer: LibraryViewer) async -> Bool {
        guard viewer.componentDraft === self,viewer.selectedItem == item else { error = "The component selection changed. Close and reopen its properties."; return false }
        do {
            guard let live = viewer.library else { throw CommandError.invalidArgument("The library is not open") }
            let edits = try edits(on:live)
            if !edits.isEmpty {
                guard await viewer.perform(edits,base:base,label:"Edit component") else { error = viewer.error; viewer.error = nil; return false }
                viewer.part = min(viewer.part,snapshot.unitCount)
            }
            error = nil; viewer.componentDraft = nil; return true
        } catch { self.error = String(describing:error); return false }
    }
}
