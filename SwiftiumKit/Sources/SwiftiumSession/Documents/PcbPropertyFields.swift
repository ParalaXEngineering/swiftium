import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

extension EditingState where Document == PcbDocument {
    /// The PCB Properties modal's fields of `object` in this version (`PcbProperties.fields`), so the app reads no format types:
    /// nil unless it is a track, arc, via, fill, pad, text, region, component, dimension or polygon of this board. With `values` (a draft's Locked choice),
    /// the fields of the object as those values set it, on a private copy of the version (nothing is published): an unlocked
    /// draft lists its fields editable, as `PcbPrimitiveEdit` unlocks first. Values it refuses list the version's fields.
    public func properties(of object: ObjectRef, setting values: [String: String] = [:], unit: LengthUnit, locale: Locale = .current) -> [LibraryProperty]? {
        properties(of: [object], setting: values, unit: unit, locale: locale)?.first
    }

    /// Each object's fields, as above, with the board's context and net choices built once for all of them; nil when any is not
    /// a track, arc, via, fill, pad, text, region or component of this board (a region lists the version's fields: its outline is its
    /// only editable field, with no Locked choice).
    public func properties(of objects: [ObjectRef], setting values: [String: String] = [:], unit: LengthUnit, locale: Locale = .current) -> [[LibraryProperty]]? {
        let lookup = self.lookup(unit, locale)
        var copy = document
        // Every object's values on one copy; each reads the version's stored row, as `PcbPrimitiveEdit` does.
        for object in objects where !values.isEmpty {
            switch object {
            case let .primitive(id, ref) where id == board.document:
                if var value = PcbProperties.libraryObject(ref, in: board), (try? PcbProperties.set(values, in: &value, ref: ref, document: document, lookup)) != nil {
                    try? PcbProperties.store(value, ref, in: &copy.board)
                }
            case let .component(id) where id.document == board.document:
                // The component's row only; its children move in `edited` and in the command.
                if var row = board.components[id], (try? PcbProperties.set(values, in: &row, id, document: document, lookup)) != nil {
                    try? copy.board.components.update(id, to: row)
                }
            // A dimension's Locked is read-only (no Locked choice): its fields list as stored.
            case .dimension: break
            case let .polygon(id) where id.document == board.document:
                var next = copy.board
                if (try? PcbProperties.setPolygon(values, id, document: document, in: &next, lookup)) != nil { copy.board = next }
            default: return nil
            }
        }
        var rows: [[LibraryProperty]] = []
        for object in objects {
            guard let fields = PcbProperties.fields(object, in: copy, lookup) else { return nil }
            rows.append(fields)
        }
        return rows
    }

    /// The Properties preview's input: each primitive as `values` set it (as `PcbPrimitiveEdit` writes them, without the writer's
    /// preflight; a region's outline as `PcbProperties.setRegion` sets it, as its plain contour and holes), and each component's tracks, arcs, pads, vias, fills and texts as `MoveComponent.moved` moves and rotates them (no writer
    /// run: `preflight` is the draft's writer check), on private copies of this version. Nothing is applied or published and no
    /// live ID is consumed; a refused value or move throws.
    public func edited(_ objects: [ObjectRef], setting values: [String: String], unit: LengthUnit, locale: Locale = .current) throws -> [(ref: PrimitiveRef, value: LibraryPrimitive)] {
        let lookup = self.lookup(unit, locale)
        var result: [(ref: PrimitiveRef, value: LibraryPrimitive)] = []
        for object in objects {
            switch object {
            case let .primitive(id, ref) where id == board.document && ref.kind == .regions:
                var copy = board
                _ = try PcbProperties.setRegion(values, ref.slot, document: document, in: &copy, lookup)
                guard let region = RegionID(copy.document, ref.slot).flatMap({ copy.regions[$0] }) else { throw CommandError.invalidArgument("No region \(ref.slot) on this board") }
                let rings = region.contours.map { copy.contours[$0].map { SchematicPoint(x: $0.x.whole, y: $0.y.whole) } }
                result.append((ref, .region(header: region.header, kind: region.kind, outline: rings.first ?? [], holes: Array(rings.dropFirst()))))
            case let .primitive(id, ref) where id == board.document:
                guard var value = PcbProperties.libraryObject(ref, in: board) else { throw CommandError.invalidArgument("\(object) is not a primitive of this board") }
                try PcbProperties.set(values, in: &value, ref: ref, document: document, lookup)
                result.append((ref, value.primitive))
            case let .component(id) where id.document == board.document:
                guard let original = board.components[id] else { throw CommandError.invalidArgument("\(object) is not a component of this board") }
                var row = original
                try PcbProperties.set(values, in: &row, id, document: document, lookup)
                let moved = try PcbProperties.move(id, from: original, to: row, rotationGiven: values["Rotation"] != nil)?.moved(try PcbProperties.unlocking(id, to: row, in: document)) ?? document
                result += PcbProperties.children(of: id, in: moved.board)
            case let .polygon(id) where id.document == board.document:
                // Name, pour order and flag change no copper; a pour setting changes it only at the repour after Done (pour-fields
                // P1, `PcbRepour.needsRepour`): the preview keeps the stored copper, nothing to draw, only the refusal to raise.
                var copy = board
                _ = try PcbProperties.setPolygon(values, id, document: document, in: &copy, lookup)
            default: throw CommandError.invalidArgument("\(object) is not a primitive or component of this board")
            }
        }
        return result
    }

    /// The Polygon Properties preview's input (pour-fields P4a): the board with polygon `id` as `values` set it
    /// (`PcbProperties.setPolygon`, on a private copy), to repour with `pourEngine().on(_:)`; nil when the values change no pour
    /// setting (fill, track width, `PolygonPour`: name, pour order and the flag draw nothing), so the stored copper stands. A value
    /// the edit refuses throws. Nothing is applied, published or put on the undo stack.
    public func pourDraft(_ id: PolygonID, setting values: [String: String], unit: LengthUnit, locale: Locale = .current) throws -> Board? {
        var copy = board
        _ = try PcbProperties.setPolygon(values, id, document: document, in: &copy, lookup(unit, locale))
        let (a, b) = (board.polygons[id], copy.polygons[id])
        return a?.hatchStyle != b?.hatchStyle || a?.trackWidth != b?.trackWidth || a?.pour != b?.pour ? copy : nil
    }

    /// The Dimension Properties preview's input: each dimension as `values` set it (`PcbProperties.setDimension`, the call
    /// `PcbPrimitiveEdit` makes), on a private copy of this version. Nothing is applied or published, no live ID is consumed and no
    /// writer runs (`preflight` is the draft's writer check); a value the edit refuses throws.
    public func editedDimensions(_ objects: [ObjectRef], setting values: [String: String], unit: LengthUnit, locale: Locale = .current) throws -> [PCBDimension] {
        let lookup = self.lookup(unit, locale)
        var copy = board
        var result: [PCBDimension] = []
        for object in objects {
            guard case let .dimension(id) = object, id.document == board.document else { throw CommandError.invalidArgument("\(object) is not a dimension of this board") }
            _ = try PcbProperties.setDimension(values, id.slot, in: &copy, lookup.c)
            guard let dimension = copy.dimension(slot: id.slot) else { throw CommandError.invalidArgument("No dimension \(id.slot) on this board") }
            result.append(dimension)
        }
        return result
    }

    /// The Properties draft's writer preflight, for the modal's debounced refresh off the main actor: `PcbPrimitiveEdit` applied to
    /// a private copy of this version (its writer check is the one preserving-writer run, a move included), nothing published
    /// and no ID consumed. The refusal Done would get (text length, shared stack, locked component),
    /// or nil. An accepted draft stays prepared: Done's commit of the same edit on this version publishes it without a second
    /// writer run (`PreparedEdit`), and a save of that version reuses the bytes it verified (`WriterOutput`).
    public func preflight(_ objects: [ObjectRef], setting values: [String: String], unit: LengthUnit, locale: Locale = .current) -> String? {
        WorkCount.record(.preflight, board.document)
        let edit = PcbPrimitiveEdit(objects, values, unit: unit, locale: locale)
        do {
            let (next, bytes) = try WriterOutput.capturing { try edit.apply(to: document) }
            prepared.store([PcbEdit.primitive(edit)], on: version, next, bytes: bytes); return nil
        }
        catch { prepared.store([PcbEdit](), on: version, nil); return String(describing: error) }
    }
}

extension EditingState where Document == PcbDocument {
    /// The Properties lookup of this version, its board facts made once per version (`memo`).
    func lookup(_ unit: LengthUnit, _ locale: Locale) -> PcbProperties.Lookup {
        PcbProperties.Lookup(board, unit: unit, locale: locale, facts: memo.value(on: version) { PcbProperties.Lookup.Facts(board) })
    }
}

extension PcbProperties {
    /// The tracks, arcs, pads, vias, fills and texts a component owns, as the preview draws them.
    static func children(of id: ComponentID, in board: Board) -> [(ref: PrimitiveRef, value: LibraryPrimitive)] {
        func owned<S: PrimitiveStorage>(_ table: Table<S>, _ kind: PrimitiveKind) -> [PrimitiveRef] {
            table.ids.filter { table[$0]?.header.component == id }.map { PrimitiveRef(kind, $0.slot) }
        }
        let refs = owned(board.tracks, .tracks) + owned(board.arcs, .arcs) + owned(board.pads, .pads) + owned(board.vias, .vias)
            + owned(board.fills, .fills) + owned(board.texts, .texts)
        return refs.compactMap { ref in libraryObject(ref, in: board).map { (ref, $0.primitive) } }
    }
}
