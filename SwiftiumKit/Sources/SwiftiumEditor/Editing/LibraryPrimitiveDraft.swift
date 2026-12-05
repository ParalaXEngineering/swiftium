import Foundation
import Observation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// The selection bar's edit mode (editor-ux F2), generated from the shared property schema (`LibraryProperties`, C1): a selected
/// object's edits (`object`), or the template of the object being placed (no `object`). Only the active form is mutable; the
/// document remains the session's immutable snapshot.
@MainActor @Observable public final class LibraryPrimitiveDraft: Identifiable {
    public typealias Unit = LengthUnit
    public let id = UUID()
    public let base: VersionToken
    /// The library item; nil on a sheet (editor-ux H6), which turns the value into its own command (`SheetViewer`).
    public let item: EditableLibraryItemID?
    public let object: LibraryObjectID?
    public private(set) var objects: [LibraryObjectID] = []
    private var originals: [LibraryObject] = []
    private var workingSet: [LibraryObject] = []
    private var inspectionContexts: [LibraryPropertyContext] = []
    private var sheet: Schematic?
    private var libraryItem: EditableLibraryItem?
    public var isMultiple: Bool { objects.count > 1 }
    /// Each selected object's board (`InspectorLayout`), for the modal's identity.
    public var boards: [String] { isMultiple ? originals.map(InspectorLayout.board) : [InspectorLayout.board(working)] }
    public let parameterIDs: [SchematicNodeID]
    /// A part's pins, a sheet symbol's or harness connector's entries: shown in their tables (editor-ux J5), not edited here.
    public let children: [SchematicNode]
    public let original: LibraryObject
    public let context: LibraryPropertyContext
    public var unit: Unit { context.unit }
    /// The original with the choices made so far (a choice can add or remove properties: stack mode, hole shape, mask mode).
    public private(set) var working: LibraryObject
    public private(set) var properties: [LibraryProperty] = []
    public var keys: [String] { properties.map(\.key) }
    /// Edit text per property; only text that differs from the shown value is written back, so unedited values stay exact.
    public var fields: [String:String] = [:] { didSet { edits &+= 1; onEdit?() } }
    /// Counts changes of `fields` and `parameterRows`: the viewer skips a preview rebuild when nothing changed since the last one.
    @ObservationIgnored public private(set) var edits = 0
    /// Each change of `fields`: the canvas shows the edits at once (editor-ux G5).
    @ObservationIgnored public var onEdit: (@MainActor () -> Void)?
    public struct ParameterRow: Identifiable {
        public let id = UUID()
        public var originalIndex: Int? = nil
        public var name: String
        public var value: String
        public var visible: Bool
        public init(originalIndex: Int? = nil, name: String, value: String, visible: Bool) {
            self.originalIndex = originalIndex; self.name = name; self.value = value; self.visible = visible
        }
    }
    public var parameterRows: [ParameterRow] = [] { didSet { edits &+= 1; onEdit?() } }
    public var selectedParameter: UUID?
    public func selectParameter(focused key: String?) {
        if let row = parameterRows.first(where: { key == "parameter-name-\($0.id)" || key == "parameter-value-\($0.id)" }) { selectedParameter = row.id }
    }
    public func removeSelectedParameter() {
        parameterRows.removeAll { $0.id == selectedParameter }; selectedParameter = nil
    }
    public static let parameterOwners = LibraryProperties.parameterOwners
    public var supportsParameters: Bool { if isMultiple { return false }; if case let .node(n) = original.primitive, let record = n.record { return Self.parameterOwners.contains(record) }; return false }
    private var initial: [String:String] = [:]
    private var touched: Set<String> = []
    private var fontEdits: [String: String] = [:]
    private var appliedFields: [String: String] = [:]
    /// Keys that showed a mixed value when the draft opened; not reset by `load()`.
    private var mixedAtOpen: Set<String> = []
    public func editFont(_ key: String, component: String, text: String) { fontEdits[key + " " + component] = text; refresh() }
    public func fontValues(_ key: String) -> [SchematicFont] {
        guard isMultiple else { return [] }
        return ((try? editedSet()) ?? workingSet).compactMap { value in
            LibraryProperties.font(key, in: value, context: context)
        }
    }
    /// Each selected object's value of `key` (a mixed multi-choice's checklist).
    public func values(_ key: String) -> [String] {
        guard isMultiple else { return [] }
        return ((try? editedSet()) ?? workingSet).map { value in LibraryProperties.fields(value, context).first { $0.key == key }?.value ?? "" }
    }
    /// A write of the text already there (an iOS text field writes its binding back on focus) rebuilds no preview (DF-228);
    /// it still marks the key, and that first mark refreshes the preview. A mixed field's text returned to its mixed display
    /// value ("") is not an edit: the mark is dropped, nothing is written, and the preview returns to the original values.
    public func edit(_ key: String, _ text: String) {
        // After a refresh applied the key, "" on a key that was mixed at open gives each object its own original value back.
        if isMultiple, text.isEmpty, mixedAtOpen.contains(key), appliedFields[key] != nil {
            // Restore from the applied edits (valid), then put the other pending texts back unparsed so their errors still show on commit.
            var rest = appliedFields; rest[key] = nil
            let pending = fields.filter { k, t in k != key && (touched.contains(k) || (initial[k].map { $0 != t } ?? false)) }, fonts = fontEdits
            do {
                workingSet = try LibraryProperties.setting(rest, in: originals, context); appliedFields = rest; error = nil; load()
                for (k, t) in pending { touched.insert(k); fields[k] = t }
                fontEdits = fonts; edits &+= 1; onEdit?()
            } catch { self.error = String(describing: error) }
            return
        }
        if isMultiple, initial[key] == text, properties.first(where: { $0.key == key })?.mixed == true {
            let marked = touched.remove(key) != nil
            if fields[key] != text { fields[key] = text } else if marked { edits &+= 1; onEdit?() }
            return
        }
        let marked = touched.insert(key).inserted
        if fields[key] != text { fields[key] = text } else if marked && isMultiple { edits &+= 1; onEdit?() }
    }
    /// "3 Net Labels", "2 Bus Entries", "4 Buses".
    public static func count(_ n: Int, _ noun: String) -> String {
        guard n != 1 else { return "1 " + noun }
        let plural = noun.hasSuffix("y") && !noun.hasSuffix("ey") ? String(noun.dropLast()) + "ies" : ["s", "x", "sh", "ch"].contains(where: noun.hasSuffix) ? noun + "es" : noun + "s"
        return "\(n) " + plural
    }
    /// The field Tab's Properties modal focuses (B1821): the object's name for its kind (`LibraryProperties.kind`: a net label's
    /// text, a pin's or part's designator, a port's, power port's or sheet entry's name), else the first typed field.
    public static func firstFocus(kind: String, _ typed: [String]) -> String? {
        let named = ["Net Label": "Text", "Pin": "Designator", "Part": "Designator", "Designator": "Text", "Port": "Name", "Power Port": "Name",
                     "Off Sheet Connector": "Name", "Sheet Entry": "Name"][kind]
        return named.flatMap { typed.contains($0) ? $0 : nil } ?? typed.first
    }
    /// The fields the keyboard moves through: editable typed values (choices, flags, colours and fonts take a click).
    public static func typed(_ properties: [LibraryProperty]) -> [String] {
        properties.filter { p in p.editable && { switch p.kind { case .flag, .color, .choice, .multiChoice, .font: false; default: true } }() }.map(\.key)
    }
    public static func segmented(_ options: [String]) -> Bool { !options.isEmpty && options.count <= 5 && options.allSatisfy { $0.count <= 12 } }
    /// A number's text without its unit, which the field shows inside (a length's, typed with another unit, is kept).
    public func numericText(_ p: LibraryProperty) -> String {
        let value = fields[p.key] ?? ""
        guard let suffix = numericSuffix(p) else { return value }
        return value.hasSuffix(suffix) ? String(value.dropLast(suffix.count)) : value
    }
    public func setNumericText(_ p: LibraryProperty, _ value: String) {
        guard let suffix = numericSuffix(p) else { edit(p.key, value); return }
        let explicit = p.kind == .length ? LengthUnit.allCases.contains { value.trimmingCharacters(in: .whitespaces).lowercased().hasSuffix($0.rawValue) } : value.hasSuffix(suffix)
        edit(p.key, value.isEmpty && p.mixed ? "" : value + (explicit ? "" : suffix))
    }
    private func numericSuffix(_ p: LibraryProperty) -> String? {
        switch p.kind {
        case .length: " " + unit.rawValue
        case .angle: "°"
        case .percent: "%"
        default: nil
        }
    }
    public var error: String?
    /// Shown read-only: a placement template's clicked geometry.
    private let fixed: Set<String>
    /// Properties that are not the primitive's (the route head's Corner mode and Arc radius): listed after its own, edited in
    /// `fields`, read by the owner on Done, never written to the primitive. Their values carry across `refresh()`.
    private var extras: [LibraryProperty]
    public init(base: VersionToken,item: EditableLibraryItemID?,object: LibraryObjectID?,value: LibraryPrimitive,stack: PadStack? = nil,parameters: [SchematicNode] = [],parameterIDs: [SchematicNodeID] = [],children: [SchematicNode] = [],unit: Unit,context: LibraryPropertyContext? = nil,libraryItem: EditableLibraryItem? = nil,fixed: Set<String> = [],extras: [LibraryProperty] = []) {
        self.extras = extras
        self.libraryItem = libraryItem; self.parameterIDs = parameterIDs; self.children = children; self.base = base; self.item = item; self.object = object; original = .init(value,stack:stack,parameters:parameters); self.fixed = fixed
        var context = context ?? Self.context(unit); context.added = .init(); self.context = context
        working = original; load()
        if supportsParameters {
            parameterRows = parameters.enumerated().filter { _, p in p.record == .parameter && !reservedParameter(p) }.map { i, p in
                .init(originalIndex: i, name: p.properties["NAME"] ?? "", value: { if case let .text(t) = p.content { t } else { "" } }(), visible: !p.hidden)
            }
        }
    }
    public convenience init(base: VersionToken, item: EditableLibraryItemID?, objects: [LibraryObjectID], values: [LibraryObject],
                     sheet: Schematic? = nil, libraryItem: EditableLibraryItem? = nil, unit: Unit, context: LibraryPropertyContext, contexts: [LibraryPropertyContext] = []) {
        precondition(objects.count == values.count && objects.count > 1 && (contexts.isEmpty || contexts.count == objects.count))
        self.init(base: base, item: item, object: objects[0], value: values[0].primitive, unit: unit, context: context)
        self.objects = objects; originals = values; workingSet = values; self.sheet = sheet; self.libraryItem = libraryItem
        inspectionContexts = contexts; parameterRows = []; load()
        mixedAtOpen = Set(properties.filter(\.mixed).map(\.key))
    }
    private var pendingFields: [String: String] {
        fields.filter { key, text in touched.contains(key) || (initial[key].map { $0 != text } ?? false) }.merging(fontEdits, uniquingKeysWith: { _, new in new })
    }
    private func editedSet() throws -> [LibraryObject] {
        try LibraryProperties.setting(pendingFields, in: workingSet, context)
    }
    public func sheetCommands() throws -> [SchematicEdit] {
        guard let sheet, isMultiple else { return [] }
        let values = try editedSet(), fonts = context.fonts + context.added.fonts
        let ids = try objects.map { object in
            guard case let .node(id) = object else { throw CommandError.invalidArgument("Expected schematic selection") }
            return id
        }
        return try SheetInteraction.propertyEdits(values, originals: originals, ids: ids, in: sheet, fonts: fonts,
            fields: appliedFields.merging(pendingFields, uniquingKeysWith: { _, new in new }), context: context)
    }
    private func reservedParameter(_ node: SchematicNode) -> Bool {
        guard case let .node(owner) = original.primitive else { return false }
        let name = node.properties["NAME"] ?? ""
        return owner.record == .sheetSymbol && [.sheetName, .sheetFileName].contains(node.record)
            || owner.record == .component && (node.record == .designator || name.caseInsensitiveCompare("Comment") == .orderedSame)
            || owner.record == .parameterSet && name.caseInsensitiveCompare("ClassName") == .orderedSame
    }
    /// Footprint layers by their standard names, for a draft made without the editor's context.
    public static func context(_ unit: Unit,fonts: [SchematicFont] = []) -> LibraryPropertyContext {
        LibraryProperties.context(unit,fonts:fonts)
    }
    private func load() {
        properties = isMultiple ? LibraryProperties.shared(workingSet, context: { i in
            var context = inspectionContexts.isEmpty ? self.context : inspectionContexts[i]
            context.added = self.context.added
            return context
        }) : LibraryProperties.fields(working,context,fixed:fixed) + extras
        fields = Dictionary(uniqueKeysWithValues:properties.map { ($0.key, $0.mixed ? "" : $0.value) }); initial = fields; touched = []; fontEdits = [:]
    }
    private func edited() throws -> LibraryObject {
        var value = working
        let own = Set(extras.map(\.key))
        try LibraryProperties.set(fields.filter { key,text in !own.contains(key) && (initial[key].map { $0 != text } ?? false) },in:&value,context)
        return value
    }
    /// Applies the edits so far and lists the properties again (after a choice, or a committed field).
    public func refresh() {
        extras = extras.map { var p = $0; p.value = fields[p.key] ?? p.value; return p }
        do { if isMultiple { workingSet = try editedSet(); appliedFields.merge(pendingFields) { _, new in new } } else { working = try edited() }; error = nil; load() } catch { self.error = String(describing:error) }
    }
    /// Draft font IDs index this table, including every combination tried; the session appends only fonts still used.
    public func committed() throws -> (object: LibraryObject, fonts: [SchematicFont]) {
        if isMultiple { return (try editedSet()[0], context.fonts + context.added.fonts) }
        return (try edited(), context.fonts + context.added.fonts)
    }
    public func value() throws -> LibraryPrimitive { try committed().object.primitive }
    /// Every object as edited, in `objects` order (one for a single draft): a floating PCB paste's rows (B1889).
    public func editedObjects() throws -> [LibraryObject] { isMultiple ? try editedSet() : [try committed().object] }
    public var previewObject: LibraryObject { (try? committed().object) ?? working }
    /// Owned parameters as edited, preserving each retained row's original record.
    public func parameters() throws -> [SchematicNode] {
        guard supportsParameters else { return try edited().parameters }
        let editedParameters = try edited().parameters
        let hidden = original.parameters.indices.filter { i in
            let p = original.parameters[i]
            return reservedParameter(p)
        }
        var result = hidden.compactMap { i in i < editedParameters.count ? editedParameters[i] : nil }
        for row in parameterRows {
            var node = row.originalIndex.map { original.parameters[$0] } ?? SchematicNode.altiumDefault(.parameter)
            node.properties["NAME"] = row.name; node.properties["TEXT"] = row.value
            node.content = .text(row.value); node.hidden = !row.visible
            if row.originalIndex == nil, case let .node(owner) = original.primitive { node.location = owner.location }
            result.append(node)
        }
        // New Comment / ClassName fields have no original row.
        result.append(contentsOf: editedParameters.dropFirst(original.parameters.count))
        return result
    }
    /// Source indices of parameters(), nil for added rows.
    public var parameterIndices: [Int?] {
        let hidden = original.parameters.indices.filter { i in return reservedParameter(original.parameters[i]) }
        return hidden.map(Optional.some) + parameterRows.map(\.originalIndex)
    }

    /// One transaction: the primitive, then a pad's changed per-layer stack (a placement template keeps its parameters in the viewer).
    public func commands(includingParameters: Bool = true) throws -> [LibraryEdit] {
        if isMultiple {
            guard let item, let libraryItem else { return [] }
            let values = try editedSet(), fonts = context.fonts + context.added.fonts
            return try objects.indices.flatMap { try LibraryInteraction.propertyEdits(values[$0], original: originals[$0], id: objects[$0], item: item, in: libraryItem, fonts: fonts) }
        }
        let (value, fonts) = try committed()
        guard let object,let item else { return [] }
        if converts, case let .node(id) = object, case let .node(node) = value.primitive {
            return (try moved().map { [.replaceObject(item, object, .node($0), fonts: fonts)] } ?? []) + [.convertObject(item, id, node, fonts: fonts)]
        }
        guard let libraryItem else { throw CommandError.invalidArgument("Missing library item") }
        var edited = value
        if includingParameters, supportsParameters { edited.parameters = try parameters() }
        else { edited.parameters = original.parameters }
        return try LibraryInteraction.propertyEdits(edited, original: original, id: object, item: item, in: libraryItem, fonts: fonts,
            parameterIndices: includingParameters && supportsParameters ? parameterIndices : nil)
    }

    // MARK: Kind toggle (QM-U3)

    /// The record a kind toggle name stands for ("Full Circle": an Arc of 0 to 360 degrees).
    public static func record(_ kind: String) -> SchematicRecord? {
        ["Rectangle": .rectangle, "Round Rectangle": .roundRectangle, "Arc": .arc, "Full Circle": .arc, "Elliptical Arc": .ellipticalArc,
         "Ellipse": .ellipse, "Pie": .pie, "Polyline": .polyline, "Polygon": .polygon, "Bezier": .bezier, "Line": .line][kind]
    }
    /// The working record differs from the original's: Done commits one `convert`.
    public var converts: Bool {
        if case let .node(a) = working.primitive, case let .node(b) = original.primitive { a.recordKind != b.recordKind } else { false }
    }
    /// `convert` keeps the stored record's part and display mode: edited ones move it first, in the same transaction.
    public func moved() throws -> SchematicNode? {
        guard converts, case let .node(node) = try committed().object.primitive, case let .node(old) = original.primitive,
              node.part != old.part || node.displayMode != old.displayMode else { return nil }
        var moved = old; moved.part = node.part; moved.displayMode = node.displayMode
        return moved
    }
    /// The points a placement's clicks set (`makePrimitive`): typed values would be replaced, so they are read-only.
    public static let clicked: Set<String> = ["X","Y","X1","Y1","X2","Y2","Start X","Start Y","End X","End Y","Center X","Center Y"]
    /// Editor-ux D6 (QM-U1): the shape Tab while placing lets you type (Altium allows it). Typed, the object is added as typed on
    /// Done (the next clicks would replace it) and its preview shows it so; the next object starts from the clicks again.
    public static let shape: Set<String> = ["Radius","Radius X","Radius Y","Start angle","End angle","Vertices","Outline"]
    public static func typesShape(_ draft: LibraryPrimitiveDraft) -> Bool {
        guard draft.object == nil, let edited = try? draft.committed().object else { return false }
        var keys = shape
        if case .fill = draft.original.primitive { keys.formUnion(["Width", "Height"]) }
        func values(_ object: LibraryObject) -> [String: String] {
            Dictionary(LibraryProperties.fields(object, draft.context).filter { keys.contains($0.key) }.map { ($0.key, $0.comparison ?? $0.value) }, uniquingKeysWith: { a, _ in a })
        }
        return values(edited) != values(draft.original)
    }
    /// Tab while placing, another kind (its tool's new draft): the edited values as that kind shows them; the shape's own
    /// (radius, angles, vertices) only once typed (D6), else the clicks keep setting them.
    public func carriedValues(to kind: String, grid: Int64) -> [String: String] {
        guard var object = try? committed().object else { return [:] }
        if let record = Self.record(kind), case let .node(n) = object.primitive, n.record != record, let c = try? n.converted(to: record, grid: grid) { object.primitive = .node(c) }
        let typed = Self.typesShape(self)
        return Dictionary(LibraryProperties.fields(object, context).filter { typed || !Self.shape.contains($0.key) }.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
    }
    /// Takes `values` into the editable fields that accept them.
    public func carry(_ values: [String: String]) {
        for p in properties where p.editable && !p.mixed {
            guard let text = values[p.key], text != fields[p.key] else { continue }
            var probe = working
            if (try? LibraryProperties.set(p.key, text, in: &probe, context)) != nil { edit(p.key, text) }
        }
        refresh()
    }
    /// The angles as shown, typed ones included; nil for a shape without.
    private var angles: (start: Double, end: Double)? {
        switch previewObject.primitive {
        case let .arc(a): (a.startAngle, a.endAngle)
        case let .node(n): if case let .arc(_, _, s, e) = n.content { (s, e) } else { nil }
        default: nil
        }
    }
    /// The last partial sweep seen: leaving Full Circle or Ellipse restores it.
    private var sweep: (start: Double, end: Double)?
    /// The toggle's current kind: the working object's, Full Circle for an Arc all round.
    public var shapeKind: String {
        let kind = LibraryProperties.kind(working)
        return kind == "Arc" && angles.map { abs($0.end - $0.start) == 360 } == true ? "Full Circle" : kind
    }
    /// Whether picking `kind` converts (a path needs enough points: a polygon three, a line two, a Bezier's 3k + 1 back).
    public func canPick(_ kind: String, grid: Int64) -> Bool {
        guard let record = Self.record(kind), case let .node(node) = previewObject.primitive, node.record != record else { return true }
        return (try? node.converted(to: record, grid: grid)) != nil
    }
    /// A pick on a selected object: the working object converted in its family with the edits so far (D3 corner radius on
    /// `grid`, D4 Radius X, D5 on-curve points), the schema rows reloaded; Full Circle sets 0 to 360 degrees, a partial kind from
    /// a full sweep takes the last partial one back (else 90 degrees from Start).
    public func pick(_ kind: String, grid: Int64) {
        guard !isMultiple, kind != shapeKind else { return }
        do {
            if let a = angles, abs(a.end - a.start) != 360 { sweep = a }
            var value = try edited()
            if let record = Self.record(kind), case let .node(node) = value.primitive, node.record != record {
                value.primitive = .node(try node.converted(to: record, grid: grid))
            }
            working = value; error = nil; load()
            guard let a = angles, ["Arc", "Full Circle", "Elliptical Arc", "Pie"].contains(kind) else { return }
            let full = abs(a.end - a.start) == 360
            guard full != (kind == "Full Circle") else { return }
            let target: (start: Double, end: Double) = kind == "Full Circle" ? (0, 360) : sweep ?? (a.start, (a.start + 90).truncatingRemainder(dividingBy: 360))
            fields["Start angle"] = PropertyFormat.angle(target.start, locale: context.locale)
            fields["End angle"] = PropertyFormat.angle(target.end, locale: context.locale)
            refresh()
        } catch { self.error = String(describing: error) }
    }
}
