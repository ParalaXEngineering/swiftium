import Foundation
import SwiftiumModel

private typealias EditError = PcbConstraintEditError

/// Add Profile and Remove Profile on a board (V9 rows and the stack XML) and on a `.stackup` file (V8 keys).
/// A new profile goes after the saved ones with Altium's automatic name and one enabled line per chosen signal layer, without
/// solver results; Remove deletes the profile and its lines and renumbers the rows after them, so add then remove gives the
/// bytes back (the Impedance Calculator feature of a `.stackup` aside).
enum NewImpedanceProfile {
    /// A checked line: its signal layer, references (rows in `layers`) and lengths, and the line type Altium names:
    /// one reference on an outer layer is a microstrip, `Coated` when a solder mask lies directly outside it (coated by its
    /// thickness, as Altium 26.1.1 rewrites Swiftium's lines on load), else `Surface`; references on both sides an
    /// `Offset Stripline`; `Edge-Coupled` for a pair.
    struct Line { var layer: PcbLayerStack.Layer, top: PcbLayerStack.Layer?, bottom: PcbLayerStack.Layer?, width: Int64, gap: Int64?, type: String, coat: Int64? }

    /// The checked target and tolerance (whole ohm, 0-100 %), automatic name (`S50`, `D100`) and lines.
    static func checked(differential: Bool, target: String, tolerance: String, lines: [PcbConstraintEdit.NewProfileLine], layers: [PcbLayerStack.Layer],
                        resolve: (PcbConstraintEdit.LayerRef) throws -> PcbLayerStack.Layer) throws -> (target: Decimal, tolerance: Decimal, name: String, lines: [Line]) {
        guard let ohm = plainDecimal(target), ohm > 0, isWhole(ohm) else {
            throw EditError.invalidValue(key: "IMPEDANCE", value: target, reason: "expected a whole number of ohm (profiles are named by it, such as S50)")
        }
        guard let percent = plainDecimal(tolerance), percent >= 0, percent <= 100 else {
            throw EditError.invalidValue(key: "TOLERANCE", value: tolerance, reason: "expected a percentage from 0 to 100")
        }
        guard !lines.isEmpty else { throw EditError.refused("A new profile needs at least one signal layer.") }
        func length(_ text: String, _ key: String) throws -> Int64 {
            guard let l = StackLength(text), l.ticks > 0, l.ticks <= Int64(Int32.max) else {
                throw EditError.invalidValue(key: key, value: text, reason: "expected a positive length with its unit (mil, mm, um or m)")
            }
            return l.ticks
        }
        var checked: [Line] = []
        for line in lines {
            let layer = try resolve(line.layer)
            guard layer.kind == .signal, let i = layers.firstIndex(where: { $0.row == layer.row }) else { throw EditError.refused("\(layer.name) is not a signal layer.") }
            guard !checked.contains(where: { $0.layer.row == layer.row }) else { throw EditError.refused("The new profile names \(layer.name) twice.") }
            let top = try line.top.map(resolve), bottom = try line.bottom.map(resolve)
            // Only the nearest copper on each side: a reference that skips a copper layer is not a line Swiftium can solve.
            let above = layers[..<i].last { $0.kind.isCopper }, below = layers[(i + 1)...].first { $0.kind.isCopper }
            if let top, top.row != above?.row { throw EditError.refused("\(top.name) is not the copper layer directly above \(layer.name); the reference skips a copper layer.") }
            if let bottom, bottom.row != below?.row { throw EditError.refused("\(bottom.name) is not the copper layer directly below \(layer.name); the reference skips a copper layer.") }
            let pair = differential ? "Edge-Coupled " : ""
            var type = pair + "Offset Stripline", coat: Int64?
            if top == nil || bottom == nil {
                guard top != nil || bottom != nil else { throw EditError.refused("The line on \(layer.name) needs a reference layer.") }
                // The outward side holds no copper or dielectric: an outer layer.
                let outward = top == nil ? Array(layers[..<i].reversed()) : Array(layers[(i + 1)...])
                guard outward.allSatisfy({ [.solderMask, .overlay, .paste, .other].contains($0.kind) }) else {
                    throw EditError.refused("\(layer.name) is an inner layer; its line needs the references above and below.")
                }
                let mask = outward.first.flatMap { $0.kind == .solderMask ? $0 : nil }
                coat = mask?.thicknessTicks
                type = pair + (mask == nil ? "Surface Microstrip" : "Coated Microstrip")
                if mask != nil, coat == nil { throw EditError.refused("\(mask!.name) has no thickness to coat the line with.") }
            }
            let gap = try line.gap.map { try length($0, "GAP") }
            guard (gap != nil) == differential else { throw EditError.refused(differential ? "A differential line needs a pair gap." : "A single-ended line has no pair gap.") }
            checked.append(Line(layer: layer, top: top, bottom: bottom, width: try length(line.width, "WIDTH"), gap: gap, type: type, coat: coat))
        }
        return (ohm, percent, (differential ? "D" : "S") + "\(ohm)", checked)
    }

    /// A fresh profile GUID as the `.stackup` and generated boards spell it (`{UPPER-CASE}`).
    static func guid() -> String { "{\(UUID().uuidString)}" }

    static func solution(_ line: Line, id: Int, v9: Bool) -> PcbLayerStack.TraceSolution {
        var s = PcbLayerStack.TraceSolution(id: id)
        s.layer = line.layer.layerID.map(PcbLayer.init); s.topReference = line.top?.layerID.map(PcbLayer.init); s.bottomReference = line.bottom?.layerID.map(PcbLayer.init)
        s.enabled = true; s.widthTicks = line.width; s.gapTicks = line.gap; s.structureName = line.type
        s.maskThicknessOnTracesTicks = line.coat; s.maskThicknessBetweenTracesTicks = line.coat
        // A Board6 coated line gets the two mask thickness keys and no `USESOLDERMASK`: the flag is the XML line's UseSolderMask,
        // False for a line Swiftium writes, so it is solved uncoated. The XML and `.stackup` write False.
        s.useSolderMask = v9 && line.coat != nil ? nil : false
        return s
    }
}

extension BoardStackEditor {
    private func profileFamilies() throws -> (profiles: RowFamily, lines: RowFamily, cache: RowFamily) {
        if let key = index.keys.sorted().first(where: { k in ["%UTF8%", "UNICODE__"].contains { k.hasPrefix($0 + "V9_IMPEDANCEPROFILE") || k.hasPrefix($0 + "V9_TRACEIMPEDANCE") } }) {
            throw EditError.refused("\(key) is a Unicode twin of an impedance profile key; no saved board shows how such rows are numbered.")
        }
        if let key = index.keys.sorted().first(where: { $0.hasPrefix("IMPEDANCEPROFILE_V8_") || $0.hasPrefix("TRACEIMPEDANCE_V8_") }) {
            throw EditError.refused("Board6 saves \(key) (V8 impedance profiles); adding or removing a profile would leave them stale.")
        }
        return (try RowFamily(text, prefix: "V9_IMPEDANCEPROFILE", separator: "_"), try RowFamily(text, prefix: "V9_TRACEIMPEDANCE", separator: "_"),
                try RowFamily(text, prefix: "V9_CACHE_LAYER", separator: "_"))
    }

    /// Writes the profile and line rows (their spans, or new rows after the cache rows, where Altium saves them:)
    /// and the stack XML, then decodes the stack again.
    private mutating func commitProfiles(_ f: (profiles: RowFamily, lines: RowFamily, cache: RowFamily), profiles: [RowFamily.Row], lines: [RowFamily.Row],
                                         xml value: String?) throws {
        var p = f.profiles, l = f.lines
        p.rows = profiles; l.rows = lines
        // Lines after profiles: the later span first. Without a span a family goes after the one before it.
        guard let anchor = f.profiles.span?.upperBound ?? f.cache.span?.upperBound else { throw EditError.refused("Board6 has no V9_CACHE_LAYER rows to place the profiles after.") }
        let linesAt = f.lines.span ?? anchor..<anchor
        guard linesAt.lowerBound >= anchor else { throw EditError.refused("The V9_TRACEIMPEDANCE rows of Board6 come before its profile rows.") }
        text.replaceSubrange(linesAt, with: l.bytes)
        text.replaceSubrange(f.profiles.span ?? anchor..<anchor, with: p.bytes)
        guard text.count + 1 < 0xFF_FFFF else { throw EditError.refused("Board6 would exceed the propblock size limit.") }
        reindex()
        if let value { try commit(Plan(flat: [("V9_STACKCUSTOMDATA", value)])) }
        decodeRows(previewProperties(text, offset: 0))
        hasV9Profiles = !profiles.isEmpty
    }

    /// The Impedance Calculator feature of the XML `FeatureSet`: Altium's documents with profiles list it.
    private func calculatorFeature() -> Int? {
        guard let xml, let set = xml.only(nil, "StackupDocument", "FeatureSet") else { return nil }
        return xml.children(set, "Feature").first { xml.attribute($0, "Id").map(impedanceID) == "e3df2b86-5f1b-49ca-b266-d1ae57f0ba6f" }
    }

    mutating func addProfile(differential: Bool, target: String, tolerance: String, lines: [PcbConstraintEdit.NewProfileLine]) throws -> [FollowUp] {
        let f = try profileFamilies()
        let new = try NewImpedanceProfile.checked(differential: differential, target: target, tolerance: tolerance, lines: lines, layers: stack.layers) { try resolve($0).layer }
        guard let substack = value("V9_SUBSTACK0_ID") ?? value("LAYERSUBSTACK_V8_0ID") else { throw EditError.refused("Board6 saves no V9_SUBSTACK0_ID for the new lines.") }
        var profile = PcbLayerStack.ImpedanceProfile(id: NewImpedanceProfile.guid())
        profile.name = new.name; profile.targetOhms = NSDecimalNumber(decimal: new.target).doubleValue
        profile.tolerancePercent = NSDecimalNumber(decimal: new.tolerance).doubleValue; profile.isDifferential = differential
        profile.solutions = new.lines.enumerated().map { NewImpedanceProfile.solution($1, id: $0, v9: true) }
        let copper = Set(stack.layers.filter(\.kind.isCopper).compactMap(\.layerID))
        // Generated boards' shape: Swiftium's choice where no saved board shows a profile Altium has just added.
        let keys = Data(try PcbDocument.impedanceKeys([profile], substack: substack, copper: copper, mil: coordinateText).utf8)
        let added = (try RowFamily(keys, prefix: "V9_IMPEDANCEPROFILE", separator: "_").rows, try RowFamily(keys, prefix: "V9_TRACEIMPEDANCE", separator: "_").rows)
        var value: String?
        if let xml, let list = xml.only(nil, "StackupDocument", "Stackup", "ImpedanceProfiles") {
            let stackID = xml.only(nil, "StackupDocument", "Stackup", "Stacks", "Stack").flatMap { xml.attribute($0, "Id") } ?? substack
            let existing = xml.children(list, "ImpedanceProfile"), listLine = try line(list)
            let eol = xml.bytes[listLine.upperBound - 2] == 0x0D ? "\r\n" : "\n"
            let base = String(decoding: xml.bytes[listLine].prefix { $0 == 0x20 || $0 == 0x09 }, as: UTF8.self)
            let indent = try existing.first.map { String(decoding: xml.bytes[try line($0)].prefix { $0 == 0x20 || $0 == 0x09 }, as: UTF8.self) } ?? base + "  "
            let rows = stack.layers
            let rowID: (PcbLayer?) -> String? = { l in l.flatMap { l in rows.first { $0.layerID == l.rawValue && $0.kind.isCopper }?.guid.map(impedanceID) } }
            let element = indent + "<ImpedanceProfile" + PcbDocument.xmlAttributes([
                ("Id", impedanceID(profile.id!)), ("AutoName", new.name), ("Type", differential ? "Differential" : "Single"),
                ("Impedance", "\(new.target)ohm"), ("Tolerance", "\(new.tolerance)%")]) + ">" + eol
                + indent + "  <TransmissionLines>" + eol
                + profile.solutions.map { PcbDocument.transmissionLine($0, differential: differential, substack: stackID, rowID: rowID, raw: [:], indent: indent + "    ", eol: eol) }.joined()
                + indent + "  </TransmissionLines>" + eol + indent + "</ImpedanceProfile>" + eol
            var patches: [(Range<Int>, [UInt8])]
            if let last = existing.last {
                let r = try line(last)
                patches = [(r.upperBound..<r.upperBound, Array(element.utf8))]
            } else {
                patches = [(xml.elements[list].range, Array(("<ImpedanceProfiles>" + eol + element + base + "</ImpedanceProfiles>").utf8))]
            }
            if calculatorFeature() == nil, let set = xml.only(nil, "StackupDocument", "FeatureSet"), let last = xml.children(set, "Feature").last {
                let r = try line(last), pad = String(decoding: xml.bytes[r].prefix { $0 == 0x20 || $0 == 0x09 }, as: UTF8.self)
                patches.append((r.upperBound..<r.upperBound, Array((pad + "<Feature Id=\"e3df2b86-5f1b-49ca-b266-d1ae57f0ba6f\">Impedance Calculator</Feature>" + eol).utf8)))
            }
            value = try packedXML(patches)
        } else if xml != nil {
            throw EditError.refused("The layer stack XML has no ImpedanceProfiles list for the new profile.")
        }
        try commitProfiles(f, profiles: f.profiles.rows + added.0, lines: f.lines.rows + added.1, xml: value)
        return []
    }

    mutating func removeProfile(_ ref: PcbConstraintEdit.ProfileRef) throws -> [FollowUp] {
        let f = try profileFamilies()
        let (row, id) = try resolve(ref)
        var value: String?
        if let element = try xmlProfile(id), let xml {
            let list = xml.elements[element].parent!
            var patches = [(try line(element), [UInt8]())]
            if xml.children(list, "ImpedanceProfile").count == 1 {
                // The list left empty is the self-closed element; the feature goes too when the opened board had none.
                patches = [(xml.elements[list].range, Array("<ImpedanceProfiles />".utf8))]
                let source = sourceStack.flatMap { s in s.only(nil, "StackupDocument", "FeatureSet").map { set in
                    s.children(set, "Feature").contains { s.attribute($0, "Id").map(impedanceID) == "e3df2b86-5f1b-49ca-b266-d1ae57f0ba6f" } } }
                if source == false, let feature = calculatorFeature() { patches.append((try line(feature), [])) }
            }
            value = try packedXML(patches)
        }
        let lines = f.lines.rows.filter { RowFamily.value($0, "_PROFILE_ID").map(impedanceID) != impedanceID(id) }
        var profiles = f.profiles.rows
        profiles.remove(at: row)
        try commitProfiles(f, profiles: profiles, lines: lines, xml: value)
        return [.unprofiled(profile: id)]
    }
}

extension StackupText {
    /// The entry index range of the keys starting with `prefix` (case ignored), nil without one.
    private func entries(_ prefix: String) -> ClosedRange<Int>? {
        let found = entries.indices.filter { entries[$0].key.uppercased().hasPrefix(prefix) }
        return found.first.map { $0...found.last! }
    }

    /// The new profile's `IMPEDANCEPROFILE_V8_<n>` block after the last profile and its `TRACEIMPEDANCE_V8_` lines after the last
    /// line, as Altium 26.1.1 orders them; a file without profiles gets them before its `BRANCH_V8_` tree, else at
    /// the end, and the Impedance Calculator feature after its last `FEATURE_`.
    mutating func addProfile(differential: Bool, target: String, tolerance: String, lines: [PcbConstraintEdit.NewProfileLine]) throws {
        let layers = stack.layers
        let new = try NewImpedanceProfile.checked(differential: differential, target: target, tolerance: tolerance, lines: lines, layers: layers) { try resolve($0).layer }
        guard let substack = properties["LAYERSUBSTACK_V8_0ID"] else { throw EditError.refused("The file saves no LAYERSUBSTACK_V8_0ID for the new lines.") }
        func checked(_ list: [(String, String?)]) throws -> [Entry] {
            try list.compactMap { key, value in
                guard let value else { return nil }
                guard !value.contains(where: { $0 == "|" || $0.isNewline || $0 == "\0" }) else {
                    throw EditError.invalidValue(key: key, value: value, reason: "a .stackup value cannot hold | or line breaks")
                }
                return Entry(key: key, value: value)
            }
        }
        let profiles = PcbLayerStack.rows(properties, prefix: "IMPEDANCEPROFILE_V8_", separator: "").count
        let saved = PcbLayerStack.rows(properties, prefix: "TRACEIMPEDANCE_V8_", separator: "").count
        let id = NewImpedanceProfile.guid(), p = "IMPEDANCEPROFILE_V8_\(profiles)"
        let block = try checked([(p + "ID", id), (p + "NAME", new.name), (p + "TYPE", differential ? "1" : "0"), (p + "IMPEDANCE", "\(new.target)ohm"),
                                 (p + "TOLERANCE", "\(new.tolerance)%")])
        var lineEntries: [Entry] = []
        for (j, line) in new.lines.enumerated() {
            let t = "TRACEIMPEDANCE_V8_\(saved + j)"
            lineEntries += try checked([(t + "LAYERID", line.layer.guid), (t + "SUBSTACKID", substack), (t + "PROFILEID", id),
                                        (t + "DIFFERENTIAL", differential ? "True" : "False"), (t + "TOPREFID", line.top.map { $0.guid ?? "" }),
                                        (t + "BOTREFID", line.bottom.map { $0.guid ?? "" }), (t + "WIDTH", coordinateText(line.width)),
                                        (t + "GAP", line.gap.map(coordinateText)), (t + "CALCMODE", "1"), (t + "TLTYPENAME", line.type),
                                        (t + "HASPLATING", "False"), (t + "USESOLDERMASK", "False"),
                                        (t + "COATEDHEIGHT1", line.coat.map(coordinateText)), (t + "COATEDHEIGHT2", line.coat.map(coordinateText))])
        }
        guard (new.lines.allSatisfy { $0.layer.guid != nil && $0.top.map { $0.guid != nil } != false && $0.bottom.map { $0.guid != nil } != false }) else {
            throw EditError.refused("A layer of the new profile has no ID.")
        }
        let profileAt = entries("IMPEDANCEPROFILE_V8_").map { $0.upperBound + 1 }
            ?? entries("TRACEIMPEDANCE_V8_")?.lowerBound ?? entries("BRANCH")?.lowerBound ?? entries.count
        let lineAt = max(entries("TRACEIMPEDANCE_V8_").map { $0.upperBound + 1 } ?? profileAt, profileAt)
        entries.insert(contentsOf: lineEntries, at: lineAt)
        entries.insert(contentsOf: block, at: profileAt)
        let features = entries.indices.filter { entries[$0].key.uppercased().hasPrefix("FEATURE_") }
        if !entries.contains(where: { $0.key.uppercased().hasPrefix("FEATURE_") && $0.value == "Impedance Calculator" }) {
            let n = (features.compactMap { i -> Int? in Int(entries[i].key.dropFirst(8).prefix { $0.isNumber }) }.max() ?? -1) + 1
            entries.insert(contentsOf: [Entry(key: "FEATURE_\(n)ID", value: "{E3DF2B86-5F1B-49CA-B266-D1AE57F0BA6F}"), Entry(key: "FEATURE_\(n)NAME", value: "Impedance Calculator")],
                           at: features.last.map { $0 + 1 } ?? 1)
        }
    }

    /// Deletes the profile's block and lines; later profiles and every remaining line are renumbered from 0, each keeping its keys.
    mutating func removeProfile(_ ref: PcbConstraintEdit.ProfileRef) throws {
        _ = try resolve(ref)
        let k = ref.index
        // Key `<family><n><field>`: n, nil for other keys.
        func number(_ key: String, _ family: String) -> (n: Int, rest: Substring)? {
            guard key.uppercased().hasPrefix(family) else { return nil }
            let tail = key.dropFirst(family.count), digits = tail.prefix { $0.isASCII && $0.isNumber }
            return Int(digits).map { ($0, tail.dropFirst(digits.count)) }
        }
        let lines = Set(PcbLayerStack.rows(properties, prefix: "TRACEIMPEDANCE_V8_", separator: "").filter { $0.1["PROFILEID"].map(impedanceID) == impedanceID(ref.id) }.map(\.0))
        let kept = Set(entries.compactMap { number($0.key, "TRACEIMPEDANCE_V8_")?.n }).subtracting(lines).sorted()
        let renumbered = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($1, $0) })
        entries = entries.compactMap { e in
            if let (n, rest) = number(e.key, "IMPEDANCEPROFILE_V8_") {
                return n == k ? nil : n > k ? Entry(key: String(e.key.prefix(20)) + "\(n - 1)" + rest, value: e.value) : e
            }
            guard let (j, rest) = number(e.key, "TRACEIMPEDANCE_V8_") else { return e }
            return lines.contains(j) ? nil : Entry(key: String(e.key.prefix(18)) + "\(renumbered[j]!)" + rest, value: e.value)
        }
    }
}
