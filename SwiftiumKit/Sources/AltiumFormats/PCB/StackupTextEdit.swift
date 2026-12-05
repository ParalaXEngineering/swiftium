import Foundation
import SwiftiumModel

private typealias EditError = PcbConstraintEditError

/// The Layer Stack editor's field edits on a `.stackup` file, as `BoardStackEditor` makes them on a board: an
/// edited field is written to every key of the file that saves it (`LAYER_V8_<i>` and its `$LSM$` property, the layer's
/// per-substack name; a profile's `IMPEDANCEPROFILE_V8_<i>` keys, a line's `TRACEIMPEDANCE_V8_<j>` keys) after checking they
/// agree, by replacing those values in place: every other entry, its order and spelling stay as read. Adding and removing a
/// copper layer (with its dielectric) inserts or deletes whole `LAYER_V8_` rows and renumbers the rows after them. Refused:
/// copper weight, rule edits and files with several substacks (rigid-flex).
extension StackupText {
    /// Applies `edit`; a refusal leaves the text unchanged. An edit that writes something drops the saved solver results
    /// (`IMPEDANCEERROR`, `_ELECTRICPARAMS_*`) of the impedance lines whose solve inputs it changes (`staleLines`): Altium then
    /// shows them not updated instead of results solved for another geometry.
    public mutating func apply(_ edit: PcbConstraintEdit) throws {
        var copy = self
        try copy.edit(edit)
        if copy.entries != entries {
            let prefixes = staleLines(edit).map { "TRACEIMPEDANCE_V8_\($0)" }
            copy.entries.removeAll { e in
                let k = e.key.uppercased()
                return prefixes.contains { k == $0 + "IMPEDANCEERROR" || k.hasPrefix($0 + "_ELECTRICPARAMS_") }
            }
            // The file never claims a symmetric stack it lacks: an edit that breaks symmetry clears the lock
            // (a lock saved on an already asymmetric stack stays as saved).
            if stack.asymmetry() == nil, copy.symmetricKeys.contains(where: { copy.isOn(copy.entries[$0].value) }), copy.stack.asymmetry() != nil {
                try copy.setSymmetric(false)
            }
        }
        self = copy
    }

    /// The symmetry lock keys: `LAYERSUBSTACK_V8_<i>SYMMETRIC` and the master stack's.
    private var symmetricKeys: [Int] {
        entries.indices.filter { entries[$0].key.range(of: #"^(LAYERSUBSTACK_V8_\d+|LAYERMASTERSTACK_V8)SYMMETRIC$"#, options: [.regularExpression, .caseInsensitive]) != nil }
    }
    private func isOn(_ value: String?) -> Bool { value?.trimmingCharacters(in: .whitespaces).uppercased() == "TRUE" }

    /// Sets the lock on every key the file saves (none is added). On is refused while the stack is not symmetric.
    private mutating func setSymmetric(_ on: Bool) throws {
        if on, let a = stack.asymmetry() {
            throw EditError.refused("The stack is not symmetric: \(a.upper.name) and \(a.lower.name) differ in \(a.difference).")
        }
        let keys = symmetricKeys
        if on, keys.isEmpty { throw EditError.refused("The file saves no symmetry flag (LAYERSUBSTACK_V8_0SYMMETRIC); none is added.") }
        for i in keys where isOn(entries[i].value) != on {
            let saved = entries[i].value?.trimmingCharacters(in: .whitespaces) ?? "", new = on ? "True" : "False"
            entries[i].value = !saved.isEmpty && !saved.contains(where: \.isLowercase) ? new.uppercased() : new
        }
    }

    /// The `TRACEIMPEDANCE_V8_<j>` lines whose solve inputs `edit` changes, read before it: every line for an added or removed
    /// layer; every line of a profile for its target; the edited line for a width or gap; for a layer row's thickness, Dk, Df
    /// or type, the lines whose signal layer, references or rows between them hold that row, or whose outer signal layer it
    /// coats (the solder mask directly beside it). Names, materials and tolerances solve nothing.
    private func staleLines(_ edit: PcbConstraintEdit) -> [Int] {
        let lines = PcbLayerStack.rows(properties, prefix: "TRACEIMPEDANCE_V8_", separator: ""), layers = stack.layers
        func position(_ guid: String?) -> Int? { guid.flatMap { g in layers.firstIndex { $0.guid.map(impedanceID) == impedanceID(g) } } }
        let stale: ([String: String]) -> Bool
        switch edit {
        case .addLayer, .removeLayer:
            stale = { _ in true }
        case .moveLayer(let ref, let up):
            // The lines on, referenced to or across the two layers that swap.
            guard let moved = position(ref.guid), let other = up ? layers[..<moved].lastIndex(where: \.kind.isCopper) : layers[(moved + 1)...].firstIndex(where: \.kind.isCopper) else { return [] }
            stale = { f in
                guard let signal = position(f["LAYERID"]) else { return false }
                let ends = [signal] + ["TOPREFID", "BOTREFID"].compactMap { position(f[$0]) }
                return ends.min()! <= max(moved, other) && ends.max()! >= min(moved, other)
            }
        case .profileTarget(let ref, _):
            stale = { $0["PROFILEID"].map(impedanceID) == impedanceID(ref.id) }
        case .traceWidth(let ref, let layerRef, _), .traceGap(let ref, let layerRef, _):
            let signal = position(layerRef.guid)
            stale = { $0["PROFILEID"].map(impedanceID) == impedanceID(ref.id) && signal != nil && position($0["LAYERID"]) == signal }
        case .layerThickness(let ref, _), .layerDielectricConstant(let ref, _), .layerLossTangent(let ref, _), .layerType(let ref, _):
            guard let edited = position(ref.guid) else { return [] }
            stale = { f in
                guard let signal = position(f["LAYERID"]) else { return false }
                let ends = [signal] + ["TOPREFID", "BOTREFID"].compactMap { position(f[$0]) }
                let coats = [signal - 1, signal + 1].contains { $0 == edited && layers[$0].kind == .solderMask }
                return ends.min()! <= edited && edited <= ends.max()! || coats
            }
        default:
            return []
        }
        return lines.filter { stale($0.1) }.map(\.0)
    }

    /// Why the file's layer stack is not editable (several substacks); nil when it is.
    public var editRefusal: String? {
        let substacks = PcbLayerStack.rows(properties, prefix: "LAYERSUBSTACK_V8_", separator: "").count
        return substacks > 1 ? "The file has \(substacks) substacks (rigid-flex); its layer stack is not editable." : nil
    }

    private static let dielectrics: [PcbLayerStack.Kind] = [.core, .prepreg, .dielectric, .solderMask]
    /// The kinds by `DIELTYPE` code.
    private static let dielectricTypes: [PcbLayerStack.Kind] = [.dielectric, .core, .prepreg]

    private mutating func edit(_ edit: PcbConstraintEdit) throws {
        if let editRefusal { throw EditError.refused(editRefusal) }
        func noField(_ layer: PcbLayerStack.Layer, _ field: String) -> EditError { .refused("\(layer.name) (\(layer.kind.rawValue)) has no editable \(field).") }
        func positive(_ input: String, _ key: String) throws -> StackLength {
            guard let length = StackLength(input), length.ticks > 0, length.ticks <= Int64(Int32.max) else {
                throw EditError.invalidValue(key: key, value: input, reason: "expected a positive length with its unit (mil, mm, um or m)")
            }
            return length
        }
        switch edit {
        case .layerName(let ref, let input):
            let (layer, row) = try resolve(ref), name = try BoardStackEditor.checkedText(input, key: "NAME")
            if name != layer.name, let other = entries.first(where: { e in
                let k = e.key.uppercased()
                return k != row + "NAME" && k.range(of: #"^LAYER_V8_\d+NAME$"#, options: .regularExpression) != nil
                    && e.value?.caseInsensitiveCompare(name) == .orderedSame
            }) {
                throw EditError.invalidValue(key: "NAME", value: input, reason: "the layer “\(other.value!)” already has this name (names are unique, ignoring case)")
            }
            let substackNames = entries.map(\.key).filter { $0.uppercased().hasPrefix(row + "_{") && $0.uppercased().hasSuffix("}NAME") }
            try write([row + "NAME"] + substackNames, { $0 }, name) { new, _ in new }
        case .layerThickness(let ref, let input):
            let (layer, row) = try resolve(ref)
            guard layer.kind.isCopper || Self.dielectrics.contains(layer.kind) else { throw noField(layer, "thickness") }
            let length = try positive(input, row + "$LSM$Thickness")
            try write(row, [layer.kind.isCopper ? "COPTHICK" : "DIELHEIGHT", "$LSM$Thickness"], { StackLength($0)?.ticks }, length.ticks) { _, saved in
                length.text(like: saved) ?? coordinateText(length.ticks)
            }
        case .layerMaterial(let ref, let input):
            let (layer, row) = try resolve(ref)
            guard Self.dielectrics.contains(layer.kind) else { throw noField(layer, "material") }
            if let key = entries.first(where: { $0.key.uppercased().hasPrefix(row + "$LSM$MATERIAL.") })?.key {
                throw EditError.refused("\(layer.name) saves library material details (\(key)) that a new material would leave stale.")
            }
            let material = try BoardStackEditor.checkedText(input, key: "DIELMATERIAL")
            try write(row, ["DIELMATERIAL", "$LSM$Material"], { $0 }, material) { new, _ in new }
        case .layerDielectricConstant(let ref, let input), .layerLossTangent(let ref, let input):
            let loss = if case .layerLossTangent = edit { true } else { false }
            let (layer, row) = try resolve(ref)
            guard Self.dielectrics.contains(layer.kind) else { throw noField(layer, loss ? "loss tangent" : "dielectric constant") }
            let keys = loss ? ["DIELLOSSTANGENT", "$LSM$LossTangent"] : ["DIELCONST", "$LSM$DielectricConstant"]
            guard let number = plainDecimal(input), loss ? number < 1 : number >= 1 else {
                throw EditError.invalidValue(key: row + keys[0], value: input, reason: loss ? "expected a number from 0 to below 1" : "expected a number of at least 1")
            }
            try write(row, keys, plainDecimal, number) { new, saved in fixedText(new, like: saved) ?? "\(new)" }
        case .layerType(let ref, let kind):
            let (layer, row) = try resolve(ref)
            guard Self.dielectricTypes.contains(layer.kind) else { throw noField(layer, "type") }
            guard let code = Self.dielectricTypes.firstIndex(of: kind) else {
                throw EditError.invalidValue(key: "DIELTYPE", value: kind.rawValue, reason: "a dielectric row is a core, a prepreg or a dielectric")
            }
            try write([row + "DIELTYPE"], { Int($0.trimmingCharacters(in: .whitespaces)).flatMap { (0...2).contains($0) ? $0 : nil } }, code) { new, _ in String(new) }
            // The type GUID, braced and upper-cased as saved.
            if try slot(row + "TYPEID") != nil, let id = BoardStackEditor.typeIDs[kind] {
                try write([row + "TYPEID"], { impedanceID($0) }, id) { new, saved in
                    let t = saved.trimmingCharacters(in: .whitespaces), g = t.contains(where: \.isUppercase) ? new.uppercased() : new
                    return t.hasPrefix("{") ? "{\(g)}" : g
                }
            }
        case .profileTarget(let ref, let input), .profileTolerance(let ref, let input):
            let tolerance = if case .profileTolerance = edit { true } else { false }
            let prefix = try resolve(ref), unit = tolerance ? "%" : "ohm", key = prefix + (tolerance ? "TOLERANCE" : "IMPEDANCE")
            guard let number = plainDecimal(input), tolerance ? number <= 100 : number > 0 && isWhole(number) else {
                throw EditError.invalidValue(key: key, value: input, reason: tolerance ? "expected a percentage from 0 to 100"
                                             : "expected a whole number of ohm (profiles are named by it, such as S50)")
            }
            func read(_ saved: String) -> Decimal? {
                let t = saved.trimmingCharacters(in: .whitespaces)
                return t.lowercased().hasSuffix(unit) ? plainDecimal(String(t.dropLast(unit.count))) : nil
            }
            if !tolerance, let i = try slot(key), let old = read(entries[i].value ?? ""), old != number {
                // The automatic name is the type letters and the whole target (`S50`, `D90`); a custom name is `DESCRIPTION`.
                let name = properties[prefix + "NAME"] ?? "", whole = "\(old)"
                let letters = isWhole(old) && name.hasSuffix(whole) ? String(name.dropLast(whole.count)) : ""
                guard !letters.isEmpty, letters.allSatisfy({ $0.isASCII && $0.isUppercase }) else {
                    throw EditError.refused("The profile name “\(name)” is not its automatic name for \(whole) ohm; it is not renamed.")
                }
                try write([prefix + "NAME"], { $0 }, letters + "\(number)") { new, _ in new }
            }
            try write([key], read, number) { new, saved in
                let t = saved.trimmingCharacters(in: .whitespaces)
                return (fixedText(new, like: String(t.dropLast(unit.count))) ?? "\(new)") + t.suffix(unit.count)
            }
        case .traceWidth(let ref, let layerRef, let input), .traceGap(let ref, let layerRef, let input):
            let gap = if case .traceGap = edit { true } else { false }
            let prefix = try resolve(ref), (layer, _) = try resolve(layerRef)
            guard layer.kind.isCopper else { throw EditError.refused("\(layer.name) is not a copper layer.") }
            if gap, properties[prefix + "TYPE"]?.trimmingCharacters(in: .whitespaces) != "1" {
                throw EditError.refused("The profile is not differential; it has no pair gap.")
            }
            let lines = PcbLayerStack.rows(properties, prefix: "TRACEIMPEDANCE_V8_", separator: "").filter {
                $0.1["PROFILEID"].map(impedanceID) == impedanceID(ref.id) && $0.1["LAYERID"].map(impedanceID) == impedanceID(layer.guid ?? "")
            }
            guard lines.count == 1 else { throw EditError.refused("The profile has \(lines.isEmpty ? "no" : "more than one") saved line on \(layer.name).") }
            let key = "TRACEIMPEDANCE_V8_\(lines[0].0)" + (gap ? "GAP" : "WIDTH"), length = try positive(input, key)
            try write([key], { StackLength($0)?.ticks }, length.ticks) { _, saved in length.text(like: saved) ?? coordinateText(length.ticks) }
        case .profileEnabled(let ref, let layerRef, let on):
            try enableLines(ref, layerRef, on)
        case .addImpedanceProfile(let differential, let target, let tolerance, let lines):
            try addProfile(differential: differential, target: target, tolerance: tolerance, lines: lines)
        case .removeImpedanceProfile(let ref):
            try removeProfile(ref)
        case .copperWeight:
            throw EditError.refused("A .stackup file's copper weight is not edited.")
        case .addLayer(let ref, let below, let plane, let name):
            try addLayer(ref, below: below, plane: plane, name: name)
        case .removeLayer(let ref):
            try removeLayer(ref)
        case .moveLayer(let ref, let up):
            try moveLayer(ref, up: up)
        case .stackSymmetric(let on):
            try setSymmetric(on)
        default:
            throw EditError.refused("A .stackup file has no rules.")
        }
    }

    /// A `.stackup` has no enabled flag, it keeps only enabled lines: disabling removes the
    /// profile's `TRACEIMPEDANCE_V8_` lines (every one, or the one on `layerRef`) and renumbers the remaining lines from 0, each
    /// keeping its keys and their order; the `IMPEDANCEPROFILE_V8_` block stays. Enabling a line the file has changes nothing;
    /// a layer without one is refused: a new line needs a solved width, which this module has no solver for.
    /// ponytail: a profile-wide enable with some lines changes nothing (layers without a line stay so); a new line written from
    /// Swiftium's solver would lift the refusal.
    private mutating func enableLines(_ ref: PcbConstraintEdit.ProfileRef, _ layerRef: PcbConstraintEdit.LayerRef?, _ on: Bool) throws {
        _ = try resolve(ref)
        let layer = try layerRef.map { try resolve($0).layer }
        if let layer, !layer.kind.isCopper { throw EditError.refused("\(layer.name) is not a copper layer.") }
        let lines = PcbLayerStack.rows(properties, prefix: "TRACEIMPEDANCE_V8_", separator: "").filter {
            $0.1["PROFILEID"].map(impedanceID) == impedanceID(ref.id) && (layer == nil || $0.1["LAYERID"].map(impedanceID) == layer?.guid.map(impedanceID))
        }.map(\.0)
        if on {
            guard lines.isEmpty else { return }
            throw EditError.refused("A .stackup keeps no line for a disabled \(layer.map { "layer (\($0.name))" } ?? "profile"); a new line needs a solved width, so it is not added here. Undo the disable, or enable it in the layer stack manager.")
        }
        // Key `TRACEIMPEDANCE_V8_<j><field>`: the line number j, nil for other keys.
        func line(_ key: String) -> (j: Int, rest: Substring)? {
            guard key.uppercased().hasPrefix("TRACEIMPEDANCE_V8_") else { return nil }
            let tail = key.dropFirst(18), digits = tail.prefix { $0.isASCII && $0.isNumber }
            return Int(digits).map { ($0, tail.dropFirst(digits.count)) }
        }
        let gone = Set(lines), kept = Set(entries.compactMap { line($0.key)?.j }).subtracting(gone).sorted()
        let number = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($1, $0) })
        entries = entries.compactMap { e in
            guard let (j, rest) = line(e.key) else { return e }
            return gone.contains(j) ? nil : Entry(key: String(e.key.prefix(18)) + "\(number[j]!)" + rest, value: e.value)
        }
    }

    /// The physical row `ref` names, by `ID` GUID, `LAYERID` and name, and its key prefix `LAYER_V8_<i>`.
    func resolve(_ ref: PcbConstraintEdit.LayerRef) throws -> (layer: PcbLayerStack.Layer, row: String) {
        let found = stack.layers.filter { $0.guid.map(impedanceID) == impedanceID(ref.guid) }
        guard found.count <= 1 else { throw EditError.refused("Two stack rows share the GUID \(ref.guid).") }
        guard let layer = found.first, layer.layerID == ref.layerID, layer.name == ref.name else { throw EditError.staleLayer(ref) }
        return (layer, "LAYER_V8_\(layer.row)")
    }

    /// The key prefix `IMPEDANCEPROFILE_V8_<i>` of the profile `ref` names, by `ID` and `NAME`.
    func resolve(_ ref: PcbConstraintEdit.ProfileRef) throws -> String {
        let prefix = "IMPEDANCEPROFILE_V8_\(ref.index)", p = properties
        guard let id = p[prefix + "ID"], impedanceID(id) == impedanceID(ref.id), (p[prefix + "NAME"] ?? "") == ref.name else { throw EditError.staleProfile(ref) }
        return prefix
    }

    /// The entry of `key` (case ignored); nil when absent, refused when saved twice.
    private func slot(_ key: String) throws -> Int? {
        let k = key.uppercased(), found = entries.indices.filter { entries[$0].key.uppercased() == k }
        guard found.count <= 1 else { throw EditError.refused("\(key) appears more than once in the file.") }
        return found.first
    }

    /// A layer row field: `suffixes` after the row prefix; a per-substack `$LSM$` override of it is refused.
    private mutating func write<V: Equatable>(_ row: String, _ suffixes: [String], _ read: (String) -> V?, _ new: V,
                                              _ text: (V, String) throws -> String) throws {
        for s in suffixes where s.hasPrefix("$LSM$") {
            if let key = entries.first(where: { $0.key.uppercased().hasPrefix(row + "_{") && $0.key.uppercased().hasSuffix("}" + s.uppercased()) })?.key {
                throw EditError.refused("\(key) overrides this field per substack; such rows are not edited.")
            }
        }
        try write(suffixes.map { row + $0 }, read, new, text)
    }

    /// One field saved under `keys`, at least one present: every present key must read as the same value; each is then
    /// replaced by `text(new, saved)`. The same value changes nothing.
    private mutating func write<V: Equatable>(_ keys: [String], _ read: (String) -> V?, _ new: V, _ text: (V, String) throws -> String) throws {
        let found = try keys.compactMap { k in try slot(k).map { (key: k, index: $0) } }
        let saved = found.map { entries[$0.index].value ?? "" }
        guard let first = found.first else { throw EditError.refused("The file saves no \(keys[0]).") }
        guard let old = read(saved[0]) else { throw EditError.refused("\(first.key) “\(saved[0])” is not readable.") }
        for (f, value) in zip(found, saved).dropFirst() where read(value) != old {
            throw EditError.refused("\(f.key) is “\(value)”, not “\(saved[0])”: the saved representations of this field disagree.")
        }
        guard new != old else { return }
        for (f, value) in zip(found, saved) {
            let written = try text(new, value)
            guard !written.contains(where: { $0 == "|" || $0.isNewline || $0 == "\0" }) else {
                throw EditError.invalidValue(key: f.key, value: written, reason: "a .stackup value cannot hold | or line breaks")
            }
            entries[f.index].value = written
        }
    }
}

/// Adding and removing a copper layer, with the board's semantics and refusals (`BoardStackEditor.addLayer` /
/// `removeLayer`, `PcbStackLayers.swift`): the new copper layer and a copy of the dielectric above the copper layer it goes on
/// are inserted directly above that layer; removing takes the layer and the dielectric directly below it. A `.stackup` has no
/// cache, legacy, XML or primitive families, so its rows are copies of the file's own neighbour rows.
extension StackupText {
    private typealias Rows = (range: Range<Int>, prefix: String, rows: [[Entry]])

    private mutating func addLayer(_ ref: PcbConstraintEdit.LayerRef, below: Bool, plane: Bool, name: String?) throws {
        let run = try layerRows(), layers = stack.layers, (anchor, _) = try resolve(ref)
        let position = layers.firstIndex { $0.row == anchor.row }!
        guard anchor.kind.isCopper else { throw EditError.refused("\(anchor.name) is not a copper layer; a layer is added next to a copper layer.") }
        let copper = layers.indices.filter { layers[$0].kind.isCopper }
        // The new copper layer and its dielectric go directly above `c`, below the dielectrics already above it.
        let c: Int
        if below {
            guard let next = copper.first(where: { $0 > position }) else { throw EditError.refused("No layer is added below the bottom layer \(anchor.name).") }
            c = next
        } else {
            guard position != copper.first else { throw EditError.refused("No layer is added above the top layer \(anchor.name).") }
            c = position
        }
        let p = copper.last { $0 < c }!, neighbour = c - 1
        guard neighbour > p, Self.dielectricTypes.contains(layers[neighbour].kind) else {
            throw EditError.refused("No dielectric lies directly above \(layers[c].name) to copy for the new layer.")
        }
        // Lines name layers by GUID: one whose reference lies across the new layer keeps it, and `apply` drops every line's solve
        // (DF-205). A line naming no copper layer is still refused.
        _ = try impedanceLines(copper.map { layers[$0] })
        let spanNames = try thruSpanNames(copper.count, removing: nil)

        // The lowest free Mid-Layer (legacy 2...31) or Internal Plane (39...54) id and dielectric id, among every row's.
        let ids = Set(run.rows.compactMap { Self.field($0, "LAYERID").flatMap { UInt32($0.trimmingCharacters(in: .whitespaces)) } })
        guard let n = (plane ? Array(39...54) : Array(2...31)).first(where: { !ids.contains(PcbLayer(legacy: UInt8($0)).rawValue) }) else {
            throw EditError.refused(plane ? "The file already has 16 internal planes, the format's limit." : "The file already has 30 mid layers, the format's limit.")
        }
        let id = PcbLayer(legacy: UInt8(n)).rawValue
        let taken = run.rows.compactMap { Self.field($0, "NAME") }
        func free(_ name: String) -> Bool { !taken.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
        // Altium names a new signal layer `Layer <n>`; a plane keeps the standard name.
        let copperName = try BoardStackEditor.checkedText(name ?? (plane ? Board.standardLayerName(PcbLayer(id)) : (1...).lazy.map { "Layer \($0)" }.first(where: free)!), key: "NAME")
        guard free(copperName) else {
            throw EditError.invalidValue(key: "NAME", value: copperName, reason: "a layer already has this name (names are unique, ignoring case)")
        }
        guard let m = (1...0xFFFF).first(where: { !ids.contains(0x0104_0000 + UInt32($0)) }) else { throw EditError.refused("No dielectric id is free.") }
        let dielectricName = (1...).lazy.map { "Dielectric \($0)" }.first { free($0) && $0.caseInsensitiveCompare(copperName) != .orderedSame }!

        // The rows take the shape (keys and their order) of the nearest copper row of the new kind (else the nearest copper row)
        // and of the dielectric above; their values are Altium's defaults: 1 oz foil and `PP-006` prepreg.
        let kind: PcbLayerStack.Kind = plane ? .plane : .signal
        func nearest(_ rows: [Int]) -> Int? { rows.min { abs($0 - position) < abs($1 - position) } }
        let template = nearest(copper.filter { layers[$0].kind == kind }) ?? position
        let copperRow = layers[template].row, dielectricRow = layers[neighbour].row
        try Self.checkCopy(run.rows[copperRow], copperRow)
        try Self.checkCopy(run.rows[dielectricRow], dielectricRow)
        func fresh(_ saved: String) -> String { Self.guidText(UUID().uuidString, like: saved) }
        func off(_ saved: String) -> String {
            let t = saved.trimmingCharacters(in: .whitespaces)
            return t.allSatisfy(\.isUppercase) ? "FALSE" : t.allSatisfy(\.isLowercase) ? "false" : "False"
        }
        func length(_ text: String) -> (String) -> String { { StackLength(text)!.text(like: $0) ?? text } }
        func decimal(_ text: String) -> (String) -> String { { fixedText(plainDecimal(text)!, like: $0) ?? text } }
        let foil = BoardStackEditor.foil, prepreg = BoardStackEditor.prepreg
        var copperFields: [String: (String) -> String] = ["LAYERID": { _ in String(id) }, "ID": fresh, "NAME": { _ in copperName }, "USEDBYPRIMS": off,
                                                          "COMPONENTPLACEMENT": { _ in "0" }, "$LSM$COMPONENTPLACEMENT": { _ in "0" },
                                                          "COPTHICK": length(foil.thickness), "$LSM$THICKNESS": length(foil.thickness),
                                                          "$LSM$WEIGHT": { _ in foil.weight }, "$LSM$MATERIAL": { _ in foil.material }]
        let kindChanges = layers[template].kind != kind
        if kindChanges { copperFields["TYPEID"] = { Self.guidText(BoardStackEditor.typeIDs[kind]!, like: $0) } }
        var newCopper = try Self.copy(run.rows[copperRow], copperFields)
        // ponytail: a plane made from a signal row (the file has no plane) saves no pullback, as our writer's planes without one.
        if kindChanges { newCopper.removeAll { ["COMPONENTPLACEMENT", "$LSM$COMPONENTPLACEMENT"].contains($0.key.uppercased()) } }
        var newDielectric = try Self.copy(run.rows[dielectricRow], ["LAYERID": { _ in String(0x0104_0000 + UInt32(m)) }, "ID": fresh, "NAME": { _ in dielectricName },
                                                                    "USEDBYPRIMS": off, "TYPEID": { Self.guidText(BoardStackEditor.typeIDs[.prepreg]!, like: $0) },
                                                                    "DIELTYPE": { _ in "2" }, "DIELHEIGHT": length(prepreg.height), "$LSM$THICKNESS": length(prepreg.height),
                                                                    "DIELCONST": decimal(prepreg.dk), "$LSM$DIELECTRICCONSTANT": decimal(prepreg.dk),
                                                                    "DIELLOSSTANGENT": decimal(prepreg.df), "$LSM$LOSSTANGENT": decimal(prepreg.df),
                                                                    "DIELMATERIAL": { _ in prepreg.material }, "$LSM$MATERIAL": { _ in prepreg.material }])
        // Library details of the copied rows' materials (`$LSM$Material.Constructions`) would describe another material.
        let library: (Entry) -> Bool = { $0.key.uppercased().contains("$LSM$MATERIAL.") }
        newCopper.removeAll(where: library)
        newDielectric.removeAll(where: library)

        for i in spanNames { entries[i].value = "Thru 1:\(copper.count + 1)" }
        var rows = run.rows
        rows.insert(contentsOf: [newCopper, newDielectric], at: layers[c].row)
        setLayerRows(run, rows)
        guard stack.copperLayerCount == copper.count + 1 else { throw EditError.refused("The new layer does not read back as a copper layer.") }
    }

    private mutating func removeLayer(_ ref: PcbConstraintEdit.LayerRef) throws {
        let run = try layerRows(), layers = stack.layers, (layer, _) = try resolve(ref)
        let position = layers.firstIndex { $0.row == layer.row }!
        guard layer.kind.isCopper else { throw EditError.refused("\(layer.name) is not a copper layer; a dielectric is removed with the copper layer above it.") }
        let copper = layers.indices.filter { layers[$0].kind.isCopper }
        guard position != copper.first, position != copper.last else {
            throw EditError.refused("\(layer.name) is the \(position == copper.first ? "top" : "bottom") layer; a stack keeps its top and bottom layers (at least two copper layers).")
        }
        let below = position + 1, next = copper.first { $0 > position }!
        guard below < next, Self.dielectricTypes.contains(layers[below].kind) else {
            throw EditError.refused("No dielectric lies directly below \(layer.name) to remove with it.")
        }
        let x = copper.firstIndex(of: position)!
        if let line = try impedanceLines(copper.map { layers[$0] }).first(where: { line in
            line.layer == x || line.references.contains { $0 == x || min($0, line.layer) < x && max($0, line.layer) > x }
        }) {
            throw EditError.refused("The impedance profile \(line.profile) has a saved line on, referenced to or across \(layer.name); it is not removed.")
        }
        let spanNames = try thruSpanNames(copper.count, removing: layer)
        for i in spanNames { entries[i].value = "Thru 1:\(copper.count - 1)" }
        var rows = run.rows
        rows.remove(at: layers[below].row)
        rows.remove(at: layer.row)
        setLayerRows(run, rows)
        guard stack.copperLayerCount == copper.count - 1 else { throw EditError.refused("The stack does not read back without \(layer.name).") }
    }

    /// Move Up / Move Down (the board's rule and refusals, `BoardStackEditor.moveLayer`): the two copper rows swap
    /// places, each with its keys; the dielectrics and every other row stay. `apply` drops the solve of the lines it changes.
    private mutating func moveLayer(_ ref: PcbConstraintEdit.LayerRef, up: Bool) throws {
        let run = try layerRows(), layers = stack.layers, (layer, _) = try resolve(ref)
        guard layer.kind.isCopper else { throw EditError.refused("\(layer.name) is not a copper layer; only copper layers move (the dielectrics keep their positions).") }
        let copper = layers.indices.filter { layers[$0].kind.isCopper }
        let x = copper.firstIndex { layers[$0].row == layer.row }!, y = up ? x - 1 : x + 1
        guard copper.indices.contains(y) else { throw EditError.refused("\(layer.name) is the \(up ? "top" : "bottom") layer; nothing is \(up ? "above" : "below") it to move past.") }
        guard min(x, y) > 0, max(x, y) < copper.count - 1 else { throw EditError.refused("The top and bottom layers keep their places; \(layer.name) cannot move past one.") }
        _ = try impedanceLines(copper.map { layers[$0] })
        _ = try thruSpanNames(copper.count, removing: nil)
        var rows = run.rows
        rows.swapAt(layers[copper[x]].row, layers[copper[y]].row)
        setLayerRows(run, rows)
    }

    /// The `LAYER_V8_<i>` rows (mechanical ones too): one run of entries from row 0 in row order, as Board6's `RowFamily`; each
    /// row its entries keyed by the text after the index (`NAME`, `_{G}CONTEXT`).
    private func layerRows() throws -> Rows {
        var rows: [[Entry]] = [], found: [Int] = []
        for (n, e) in entries.enumerated() where e.key.uppercased().hasPrefix("LAYER_V8_") {
            let rest = e.key.dropFirst(9), digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard let i = Int(digits), rest.count > digits.count else { continue }
            guard found.last.map({ $0 + 1 == n }) ?? true, i == rows.count - 1 || i == rows.count else {
                throw EditError.refused("The LAYER_V8_ rows of the file are not one plain run of keys in row order.")
            }
            if i == rows.count { rows.append([]) }
            rows[i].append(Entry(key: String(rest.dropFirst(digits.count)), value: e.value))
            found.append(n)
        }
        guard let first = found.first, let last = found.last else { throw EditError.refused("The file has no LAYER_V8_ rows.") }
        return (first..<last + 1, String(entries[first].key.prefix(9)), rows)
    }

    /// `rows` written over the run, numbered from 0: only the rows after an inserted or removed one change (their index).
    private mutating func setLayerRows(_ run: Rows, _ rows: [[Entry]]) {
        entries.replaceSubrange(run.range, with: rows.enumerated().flatMap { i, row in row.map { Entry(key: run.prefix + "\(i)" + $0.key, value: $0.value) } })
    }

    private static func field(_ row: [Entry], _ key: String) -> String? { row.first { $0.key.uppercased() == key }?.value }

    /// A row to copy: refused when it saves a field twice, overrides a field per substack (`_{G}$LSM$`) or saves twins that
    /// disagree (`COPTHICK`/`DIELHEIGHT` and `$LSM$Thickness` by length, Dk and Df by value, the material as text).
    private static func checkCopy(_ row: [Entry], _ index: Int) throws {
        let keys = row.map { $0.key.uppercased() }
        if let key = keys.first(where: { k in keys.count { $0 == k } > 1 }) { throw EditError.refused("LAYER_V8_\(index)\(key) appears more than once in the file.") }
        if let e = row.first(where: { $0.key.hasPrefix("_{") && $0.key.uppercased().contains("}$LSM$") }) {
            throw EditError.refused("LAYER_V8_\(index)\(e.key) overrides a field per substack; such rows are not copied.")
        }
        let length: (String) -> String? = { StackLength($0).map { "\($0.ticks)" } }, decimal: (String) -> String? = { plainDecimal($0).map { "\($0)" } }
        let twins: [(String, String, (String) -> String?)] = [("COPTHICK", "$LSM$THICKNESS", length), ("DIELHEIGHT", "$LSM$THICKNESS", length),
                                                               ("DIELCONST", "$LSM$DIELECTRICCONSTANT", decimal), ("DIELLOSSTANGENT", "$LSM$LOSSTANGENT", decimal),
                                                               ("DIELMATERIAL", "$LSM$MATERIAL", { $0 })]
        for (a, b, read) in twins {
            if let x = field(row, a), let y = field(row, b), read(x) == nil || read(x) != read(y) {
                throw EditError.refused("LAYER_V8_\(index)\(a) is “\(x)”, not “\(y)”: the saved representations of this field disagree.")
            }
        }
    }

    /// A copy of `row` with `fields` (upper-cased; a per-substack `_{G}<field>` counts as `<field>`) replaced where saved, each
    /// from its saved text. The row must save `LAYERID`, `ID` and `NAME`.
    private static func copy(_ row: [Entry], _ fields: [String: (String) -> String]) throws -> [Entry] {
        for key in ["LAYERID", "ID", "NAME"] where field(row, key) == nil { throw EditError.refused("A stack row to copy has no \(key).") }
        return row.map { e in
            let k = e.key.uppercased(), name = k.hasPrefix("_{") ? String(k.drop { $0 != "}" }.dropFirst()) : k
            guard let set = fields[name], let value = e.value else { return e }
            return Entry(key: e.key, value: set(value))
        }
    }

    /// `guid` as `saved` spells one: braced or bare, upper or lower case.
    private static func guidText(_ guid: String, like saved: String) -> String {
        let t = saved.trimmingCharacters(in: .whitespaces), bare = impedanceID(guid), g = t.contains(where: \.isLowercase) ? bare : bare.uppercased()
        return t.hasPrefix("{") ? "{\(g)}" : g
    }

    /// Every saved impedance line (`TRACEIMPEDANCE_V8_<j>`) as copper positions, its layer and references, with its profile's
    /// name; a line naming no copper layer of the stack is refused (a stale reference).
    private func impedanceLines(_ copper: [PcbLayerStack.Layer]) throws -> [(profile: String, layer: Int, references: [Int])] {
        let p = properties, profiles = PcbLayerStack.rows(p, prefix: "IMPEDANCEPROFILE_V8_", separator: "")
        return try PcbLayerStack.rows(p, prefix: "TRACEIMPEDANCE_V8_", separator: "").map { j, f in
            func position(_ key: String) throws -> Int? {
                guard let g = f[key], !g.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
                guard let i = copper.firstIndex(where: { $0.guid.map(impedanceID) == impedanceID(g) }) else {
                    throw EditError.refused("TRACEIMPEDANCE_V8_\(j)\(key) names no copper layer of the stack.")
                }
                return i
            }
            let profile = profiles.first { $0.1["ID"].map(impedanceID) == f["PROFILEID"].map(impedanceID) }?.1["NAME"] ?? "of TRACEIMPEDANCE_V8_\(j)"
            guard let layer = try position("LAYERID") else { throw EditError.refused("TRACEIMPEDANCE_V8_\(j) saves no LAYERID.") }
            return (profile, layer, try ["TOPREFID", "BOTREFID"].compactMap(position))
        }
    }

    /// The entries of thru span names `Thru 1:<count>` (renumbered with the copper count). Refused: a span ending on
    /// `removing`, then any other via span or back-drill span (its layer numbers would change).
    private func thruSpanNames(_ count: Int, removing: PcbLayerStack.Layer?) throws -> [Int] {
        if let removing, let span = spans.first(where: { $0.first == removing.name || $0.last == removing.name }) {
            throw EditError.refused("The \(span.kind.lowercased()) span \(span.name ?? "") ends on \(removing.name); it is not removed.")
        }
        if let span = spans.first(where: { $0.kind != "Thru" }) {
            throw EditError.refused("The file has the \(span.kind.lowercased()) span \(span.name ?? ""); its layer numbers would change.")
        }
        return entries.indices.filter {
            entries[$0].value == "Thru 1:\(count)" && entries[$0].key.range(of: #"^VIASPAN_V8_\{[^}]*\}_\d+NAME$"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }
}
