import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

/// Footprint Properties (QM-U4): every change stays in the draft until Done publishes it as one undoable transaction; Cancel
/// keeps nothing. A linked STEP model waits in the draft under a local key (never a document slot) and Done links it with its
/// typed placement, so no edit names a slot that Done itself allocates (a refused Done may consume slots, editor-ux Rules). A
/// field whose text is unchanged keeps its exact stored value (the text rounds: 0.01 mil, 3 decimals of a degree).
@MainActor @Observable public final class FootprintDraft: Identifiable {
    /// A body's placement as typed: lengths in the editor's unit, angles in degrees, in `locale`.
    public struct Placement: Equatable { public var x, y, standoff, rotation, rotationX, rotationY, rotationZ: String }
    public let id = UUID()
    public let item: EditableLibraryItemID
    public let base: VersionToken
    public let unit: LengthUnit
    public let locale: Locale
    private let original: EditableLibraryItem
    public var name: String
    public var description: String
    public var height: String
    /// Stored bodies under their slots; linked ones (`added`) under local keys from `UInt32.max` down.
    public private(set) var bodies: [UInt32:FootprintSTEPBody]
    public private(set) var added: Set<UInt32> = []
    public var placements: [UInt32:Placement] = [:]
    public var bodySlot: UInt32?
    public var error: String?
    /// True for the whole of `commit` (including STEP measurement): a second commit is refused and the view disables the fields.
    public private(set) var committing = false
    public init(item: EditableLibraryItemID,base: VersionToken,library: EditableLibrary,unit: LengthUnit = .mil,locale: Locale = .current) throws(CommandError) {
        guard let value = library.items[item] else { throw .invalidArgument("Missing library item") }
        self.item = item; self.base = base; self.unit = unit; self.locale = locale; original = value
        name = value.name; description = value.description; height = PropertyFormat.length(value.height,unit,locale:locale)
        bodies = value.stepBodies; bodySlot = bodies.keys.min()
        for (slot,body) in bodies { placements[slot] = text(body.placement) }
    }
    /// Name, height and model count for the header line.
    public var summary: String {
        [name,height,bodies.count == 1 ? "1 STEP model" : "\(bodies.count) STEP models"].filter { !$0.isEmpty }.joined(separator:" · ")
    }
    public func text(_ p: FootprintBodyPlacement) -> Placement {
        func l(_ v: Int64) -> String { PropertyFormat.length(v,unit,locale:locale) }
        func a(_ v: Double) -> String { PropertyFormat.number(v,digits:3,locale:locale) }
        return .init(x:l(p.x),y:l(p.y),standoff:l(p.standoff),rotation:a(p.rotation),rotationX:a(p.rotationX),rotationY:a(p.rotationY),rotationZ:a(p.rotationZ))
    }
    /// `t` over `stored`: each field whose text is still `stored`'s shown text keeps `stored`'s exact value.
    public func placement(_ t: Placement,over stored: FootprintBodyPlacement = .init()) throws(CommandError) -> FootprintBodyPlacement {
        let shown = text(stored)
        func length(_ path: KeyPath<Placement,String>,_ value: Int64) throws(CommandError) -> Int64 {
            if t[keyPath:path] == shown[keyPath:path] { return value }
            guard let n = PropertyFormat.parseLength(t[keyPath:path],unit,locale:locale) else { throw .invalidArgument("Enter a length in mil or mm") }; return n
        }
        func angle(_ path: KeyPath<Placement,String>,_ value: Double) throws(CommandError) -> Double {
            if t[keyPath:path] == shown[keyPath:path] { return value }
            guard let n = PropertyFormat.parse(t[keyPath:path],suffix:"°",locale:locale) else { throw .invalidArgument("Enter a rotation in degrees") }; return n
        }
        let p = try FootprintBodyPlacement(x:length(\.x,stored.x),y:length(\.y,stored.y),standoff:length(\.standoff,stored.standoff),
                                           rotation:angle(\.rotation,stored.rotation),rotationX:angle(\.rotationX,stored.rotationX),
                                           rotationY:angle(\.rotationY,stored.rotationY),rotationZ:angle(\.rotationZ,stored.rotationZ))
        try p.validate(); return p
    }
    /// Links a STEP model and selects it; published on Done.
    public func link(_ edit: FootprintEdit) {
        guard case let .linkSTEP(body) = edit else { return }
        let key = (added.min() ?? 0) &- 1
        bodies[key] = body; added.insert(key); placements[key] = text(body.placement); bodySlot = key; error = nil
    }
    public func removeBody(_ slot: UInt32) {
        bodies[slot] = nil; placements[slot] = nil; added.remove(slot)
        if bodySlot == slot { bodySlot = bodies.keys.min() }
    }
    /// Removals, changed placements, the linked models with their placements, then the typed properties.
    public func edits() throws(CommandError) -> [LibraryEdit] {
        var edits: [LibraryEdit] = original.stepBodies.keys.sorted().filter { bodies[$0] == nil }.map { .footprint(item,.removeBody($0)) }
        let typedHeight = height == PropertyFormat.length(original.height,unit,locale:locale) ? original.height : PropertyFormat.parseLength(height,unit,locale:locale)
        guard let height = typedHeight,height >= 0 else { throw .invalidArgument("Enter a nonnegative footprint height") }
        for slot in bodies.keys.sorted() where !added.contains(slot) {
            guard let typed = placements[slot],let body = bodies[slot] else { continue }
            let p = try placement(typed,over:body.placement)
            if p != body.placement { edits.append(.footprint(item,.placement(slot,p))) }
        }
        for key in added.sorted(by:>) {
            guard var body = bodies[key],let typed = placements[key] else { continue }
            let p = try placement(typed,over:body.placement)
            // An outline measured at the link-time tilt no longer fits; Done measures it again.
            if p.rotationX != body.placement.rotationX || p.rotationY != body.placement.rotationY { body.outlineRect = nil }
            body.placement = p; edits.append(.footprint(item,.linkSTEP(body)))
        }
        let properties = FootprintProperties(name:name,description:description,height:height)
        if properties != .init(name:original.name,description:original.description,height:original.height) { edits.append(.footprint(item,.properties(properties))) }
        return edits
    }
    /// Done: one transaction (with nothing to publish it just closes). A refusal keeps the draft open with its reason. A body whose
    /// X/Y tilt changed gets its outline re-measured by `outlining` (the STEP reader, off the main actor) from its model first.
    @discardableResult public func commit(viewer: LibraryViewer,outlining: (@MainActor (FootprintEdit,Data) async -> FootprintEdit)? = nil) async -> Bool {
        guard !committing else { return false }
        guard viewer.footprintDraft === self,viewer.selectedItem == item else { error = "The footprint selection changed. Close and reopen its properties."; return false }
        committing = true; defer { committing = false }
        do {
            var edits = try edits()
            if let outlining {
                for (n,edit) in edits.enumerated() {
                    guard case let .footprint(_,footprint) = edit else { continue }
                    var step: Data?
                    if case let .linkSTEP(body) = footprint { step = body.outlineRect == nil ? body.step : nil }
                    else if let slot = footprint.retilts(original) { step = await viewer.session?.stepPayload(item,slot:slot) }
                    guard let step else { continue }
                    edits[n] = .footprint(item,await outlining(footprint,step))
                }
                guard viewer.footprintDraft === self else { return false }
            }
            if !edits.isEmpty {
                guard await viewer.perform(edits,base:base,label:"Edit footprint") else { error = viewer.error; viewer.error = nil; return false }
            }
            error = nil; viewer.footprintDraft = nil; return true
        } catch { self.error = String(describing:error); return false }
    }
}
