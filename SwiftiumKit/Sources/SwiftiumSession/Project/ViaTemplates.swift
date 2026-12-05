import AltiumFormats
import Foundation
import SwiftiumFileIO
import SwiftiumModel

/// One via template of a template's native Altium Pad Via Library (`.PvLib`; owner 2026-11-23, replacing D3's
/// `vias.json`). Lengths in mm. PvLib vias are through vias: no span. `include`, `isDefault`, `planeClearance` and `inPad` have no
/// PvLib field and live in `template.json` (`ViaSettings`, keyed by template name).
public struct ViaTemplate: Codable, Sendable, Equatable {
    public enum Tenting: String, Codable, Sendable, CaseIterable { case none, top, bottom, both }
    public enum Group: String, Codable, Sendable { case through, inPad }
    /// The IPC-4761 type names, STRUCTURETYPE order (`PadViaLibrary.ipc4761`: 2, 8, 10, 12 owner-confirmed, the others a guess).
    public static var ipc4761Types: [String] { PadViaLibrary.ipc4761.map(\.name) }

    /// TEMPLATEID; nil for a via not saved yet.
    public var id: String?
    /// TEMPLATENAME. Empty or the size name: the Altium dynamic name (DYNAMICNAME TRUE, regenerated on each size change); any
    /// other text is an own name (DYNAMICNAME FALSE).
    public var name: String
    public var description = ""
    /// DYNAMICNAME as read (set by the save from `name`).
    public var dynamicName = true
    public var include = true
    public var isDefault = false
    public var drill: Double
    /// The top (or every layer's) diameter.
    public var pad: Double
    /// Top-middle-bottom (MODE 2) diameters; nil for a simple via.
    public var middlePad: Double?, bottomPad: Double?
    public var tenting = Tenting.none
    public var removeUnusedPads = false
    public var planeClearance: Double?
    public var inPad = false
    /// One of `ipc4761Types`.
    public var ipc4761 = "none"
    /// Manual solder mask expansions (MANUALSOLDERMASK 1) as read; kept, not edited.
    public var maskExpansion: Double?, maskExpansionBottom: Double?

    public init(name: String = "", drill: Double, pad: Double) { self.name = name; self.drill = drill; self.pad = pad }

    private enum CodingKeys: String, CodingKey {
        case id, name, description, dynamicName, include, isDefault = "default", drill, pad, middlePad, bottomPad, tenting, removeUnusedPads,
             planeClearance, inPad, ipc4761, maskExpansion, maskExpansionBottom
    }

    public var annularRing: Double { (min(pad, middlePad ?? pad, bottomPad ?? pad) - drill) / 2 }
    public var group: Group { inPad ? .inPad : .through }

    /// The Altium dynamic name of this via's values ("v60h30").
    public var generatedName: String {
        var t = PadViaLibrary(name: "").newVia(hole: drill, top: pad, middle: middlePad, bottom: middlePad == nil ? nil : bottomPad)
        Self.write(self, over: nil, to: &t)
        return PadViaLibrary.dynamicName(t) ?? ""
    }

    /// Top to bottom copper on `file`'s stack: `incompatible` without two copper layers or with depth / drill above
    /// `maxAspectRatio`, else `ok`. Depth is the copper and dielectric thickness from the first to the last copper layer.
    public func compatibility(with file: StackupFile, maxAspectRatio: Double) -> ViaCompatibility {
        let layers = file.stack.layers, copper = layers.indices.filter { layers[$0].kind.isCopper }
        var result = ViaCompatibility(status: .incompatible, copperLayers: copper.count, to: copper.count)
        guard copper.count >= 2 else { result.message = "stack has \(copper.count) copper layer\(copper.count == 1 ? "" : "s")"; return result }
        let span = layers[copper[0]...copper[copper.count - 1]].filter { $0.kind.isCopper || [.core, .prepreg, .dielectric].contains($0.kind) }
        // A missing thickness is unknown, not zero, and a negative one is invalid: no depth, no ratio, never ok.
        if let bad = span.first(where: { ($0.thicknessTicks ?? 0) < 0 || $0.thicknessTicks == nil }) {
            result.status = .warning
            result.message = "thickness \(bad.thicknessTicks == nil ? "unknown" : "invalid") for \(bad.name)"
            return result
        }
        let depth = Double(span.reduce(Int64(0)) { $0 + ($1.thicknessTicks ?? 0) }) * 2.54e-6
        result.depth = (depth * 10_000).rounded() / 10_000
        result.status = .ok
        guard drill > 0 else { return result }
        result.ratio = (depth / drill * 100).rounded() / 100
        if depth / drill > maxAspectRatio {
            result.status = .incompatible
            result.message = "aspect ratio \(ViaTemplateFile.text(depth / drill)):1 above \(ViaTemplateFile.text(maxAspectRatio)):1"
        }
        return result
    }

    /// The via of a via record, with its `template.json` values.
    static func read(_ t: PadViaLibrary.Template, settings: ViaSettings.Entry?) -> ViaTemplate {
        let p = "TEMPLATE.VIA.", mm = { PadViaLibrary.millimetres(t[p + $0]) }
        var via = ViaTemplate(name: t["TEMPLATE.TEMPLATENAME"] ?? "", drill: mm("HOLESIZE") ?? 0, pad: mm("STACKDATA0.DIAMETER") ?? 0)
        via.id = t["TEMPLATE.TEMPLATEID"]
        via.description = t["TEMPLATE.TEMPLATEDESCRIPTION"] ?? ""
        via.dynamicName = t["TEMPLATE.DYNAMICNAME"] == "TRUE"
        if t[p + "MODE"] == "2" { via.middlePad = mm("STACKDATA1.DIAMETER"); via.bottomPad = mm("STACKDATA2.DIAMETER") }
        switch (t[p + "ISTENTING_TOP"] == "TRUE", t[p + "ISTENTING_BOTTOM"] == "TRUE") {
        case (true, true): via.tenting = .both
        case (true, false): via.tenting = .top
        case (false, true): via.tenting = .bottom
        case (false, false): via.tenting = .none
        }
        via.removeUnusedPads = t["TEMPLATE.REMOVEUNUSED"] == "TRUE"
        let ipc = Int(t["STRUCTURETYPE"] ?? "0") ?? 0
        via.ipc4761 = PadViaLibrary.ipc4761.indices.contains(ipc) ? PadViaLibrary.ipc4761[ipc].name : String(ipc)
        if t[p + "MANUALSOLDERMASK"] == "1" { via.maskExpansion = mm("SOLDERMASKEXPANSION"); via.maskExpansionBottom = mm("SOLDERMASKBOTTOMEXPANSION") }
        via.include = settings?.include ?? true
        via.isDefault = settings?.isDefault ?? false
        via.planeClearance = settings?.planeClearance
        via.inPad = settings?.inPad ?? false
        return via
    }

    /// Writes the record fields of `via` that differ from `old` (the via as read from `t`; nil writes all), so an unchanged
    /// value keeps its stored text. The name: a rename to an own name sets DYNAMICNAME FALSE; an empty or size name, or an
    /// unchanged dynamic one, becomes the rule's name.
    static func write(_ via: ViaTemplate, over old: ViaTemplate?, to t: inout PadViaLibrary.Template) {
        let p = "TEMPLATE.VIA."
        func set(_ key: String, _ value: String, _ changed: Bool) { if changed { t[key] = value } }
        func flag(_ on: Bool) -> String { on ? "TRUE" : "FALSE" }
        set(p + "HOLESIZE", PadViaLibrary.milText(via.drill), old?.drill != via.drill)
        let rows = via.middlePad.map { [via.pad, $0, via.bottomPad ?? via.pad] } ?? [via.pad]
        let count = Int(t[p + "STACKDATA.COUNT"] ?? "") ?? 1
        if rows.count != count {
            t[p + "MODE"] = rows.count == 1 ? "0" : "2"
            t[p + "STACKDATA.COUNT"] = String(rows.count)
            if rows.count < count { t.properties.removeAll { key in (1..<count).contains { key.key.hasPrefix(p + "STACKDATA\($0).") } } }
            else if let last = t.properties.lastIndex(where: { $0.key.hasPrefix(p + "STACKDATA0.") }) {
                let row0 = t.properties.filter { $0.key.hasPrefix(p + "STACKDATA0.") }
                let added = [PadViaLibrary.middleLayer, PadViaLibrary.bottomLayer].enumerated().flatMap { i, layer in
                    row0.map { PadViaLibrary.Property($0.key.replacingOccurrences(of: "STACKDATA0.", with: "STACKDATA\(i + 1)."), $0.key.hasSuffix(".LAYER") ? layer : $0.value) }
                }
                t.properties.insert(contentsOf: added, at: last + 1)
            }
        }
        let oldRows = old.map { o in o.middlePad.map { [o.pad, $0, o.bottomPad ?? o.pad] } ?? [o.pad] }
        for (i, mm) in rows.enumerated() { set(p + "STACKDATA\(i).DIAMETER", PadViaLibrary.milText(mm), oldRows.map { !$0.indices.contains(i) || $0[i] != mm } ?? true) }
        set(p + "ISTENTING_TOP", flag([.top, .both].contains(via.tenting)), old?.tenting != via.tenting)
        set(p + "ISTENTING_BOTTOM", flag([.bottom, .both].contains(via.tenting)), old?.tenting != via.tenting)
        set("TEMPLATE.REMOVEUNUSED", flag(via.removeUnusedPads), old?.removeUnusedPads != via.removeUnusedPads)
        set("TEMPLATE.TEMPLATEDESCRIPTION", via.description, old?.description != via.description)
        if old?.ipc4761 != via.ipc4761, let type = PadViaLibrary.ipc4761.firstIndex(where: { $0.name == via.ipc4761 }) { PadViaLibrary.setIpc4761(type, on: &t) }
        let stored = t["TEMPLATE.TEMPLATENAME"] ?? "", name = via.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let renamed = old.map { name != $0.name } ?? true, rule = PadViaLibrary.dynamicName(t)
        if renamed && !name.isEmpty && name != rule { t["TEMPLATE.DYNAMICNAME"] = "FALSE"; t["TEMPLATE.TEMPLATENAME"] = name }
        else if renamed || t["TEMPLATE.DYNAMICNAME"] == "TRUE" {
            t["TEMPLATE.DYNAMICNAME"] = "TRUE"
            if let rule, rule != stored { t["TEMPLATE.TEMPLATENAME"] = rule }
        }
    }
}

/// A pad template of the library, read only (kept byte for byte).
public struct PadTemplate: Codable, Sendable, Equatable {
    public var id: String?
    public var name: String
    /// Top layer X size and the hole (0 for an SMD pad), mm.
    public var size: Double, hole: Double
    public var plated: Bool, smd: Bool
}

/// Swiftium-only via values, in `template.json` key `viaSettings`.
public struct ViaSettings: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        /// The TEMPLATEID when written: a hint tried first (Altium replaces a Swiftium-made TEMPLATEID on save, so the name is the key).
        public var id: String?
        public var include: Bool?, isDefault: Bool?, planeClearance: Double?, inPad: Bool?
        private enum CodingKeys: String, CodingKey { case id, include, isDefault = "default", planeClearance, inPad }
    }
    /// Nil: `ViaTemplateFile.defaultMaxAspectRatio`.
    public var maxAspectRatio: Double?
    /// By TEMPLATENAME (a rename moves the entry at the save); a via with only default values has no entry. An entry keyed by
    /// TEMPLATEID (written before 2026-11-23) is still found and moves to the name at the next save.
    public var vias: [String: Entry] = [:]
    public init(maxAspectRatio: Double? = nil) { self.maxAspectRatio = maxAspectRatio }

    /// The entry of the template `id` named `name`: by its id hint (or an old TEMPLATEID key) while the id still matches, else by name.
    func entry(id: String?, name: String) -> Entry? {
        if let id, let entry = vias[id] ?? vias.values.first(where: { $0.id == id }) { return entry }
        return vias[name]
    }
}

/// One via against one stackup (`ViaTemplate.compatibility`).
public struct ViaCompatibility: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable { case ok, warning, incompatible }
    public var status: Status
    public var copperLayers: Int
    /// The last copper layer (through vias span every copper layer).
    public var to: Int
    /// mm; nil when the stack lacks a layer of the span.
    public var depth: Double?
    /// depth / drill; nil without depth or drill.
    public var ratio: Double?
    public var message: String?
}

/// A template's via library as read: the `.PvLib` (or an older `vias.json` converted in memory) with its `ViaSettings`.
public struct ViaTemplateFile: Sendable, Equatable {
    /// Assumed board-house limit of depth / drill for a mechanical drill, when the template names none.
    public static let defaultMaxAspectRatio = 10.0

    var library: PadViaLibrary
    public var maxAspectRatio: Double
    public var vias: [ViaTemplate]
    public var pads: [PadTemplate]
    /// The vias of a `vias.json` that a `.PvLib` cannot hold, dropped by the conversion: "<name> (blind or buried)" or
    /// "<name> (not plated)".
    public var dropped: [String] = []

    init(library: PadViaLibrary, settings: ViaSettings?) {
        self.library = library
        maxAspectRatio = settings?.maxAspectRatio ?? Self.defaultMaxAspectRatio
        vias = library.templates.filter { $0.kind == .via }.map { ViaTemplate.read($0, settings: settings?.entry(id: $0["TEMPLATE.TEMPLATEID"], name: $0["TEMPLATE.TEMPLATENAME"] ?? "")) }
        pads = library.templates.filter { $0.kind == .pad }.map { t in
            let p = "TEMPLATE.PAD."
            return PadTemplate(id: t["TEMPLATE.TEMPLATEID"], name: t["TEMPLATE.TEMPLATENAME"] ?? "", size: PadViaLibrary.millimetres(t[p + "STACKDATA0.SIZEX"]) ?? 0,
                               hole: PadViaLibrary.millimetres(t[p + "HOLESIZE"]) ?? 0, plated: t[p + "PLATED"] == "TRUE", smd: t[p + "ISMULTILAYER"] == "FALSE")
        }
    }

    /// Reads a `.PvLib`, or a `vias.json` (its extension `.json`) converted in memory.
    static func read(_ data: Data, path: String, settings: ViaSettings?) throws -> ViaTemplateFile {
        guard path.lowercased().hasSuffix(".json") else {
            do { return ViaTemplateFile(library: try PadViaLibrary(data: data), settings: settings) }
            catch { throw ProjectTemplate.Failure(message: "\(path) is not a pad via library: \(error)") }
        }
        return try converted(data, name: ((path as NSString).deletingPathExtension as NSString).lastPathComponent + ".PvLib")
    }

    /// The library with `vias` written over the read one: a via with a known id updates its record (only the changed fields),
    /// one without an id is appended, a missing id removes its record; pads are kept. Settings keep `maxAspectRatio`.
    func applying(_ vias: [ViaTemplate]) -> (library: PadViaLibrary, settings: ViaSettings) {
        var library = library, settings = ViaSettings(maxAspectRatio: maxAspectRatio == Self.defaultMaxAspectRatio ? nil : maxAspectRatio)
        let old = Dictionary(self.vias.compactMap { v in v.id.map { ($0, v) } }) { a, _ in a }
        let kept = Set(vias.compactMap(\.id))
        library.templates.removeAll { $0.kind == .via && !kept.contains($0["TEMPLATE.TEMPLATEID"] ?? "") }
        for var via in vias {
            if let id = via.id, let i = library.templates.firstIndex(where: { $0.kind == .via && $0["TEMPLATE.TEMPLATEID"] == id }) {
                ViaTemplate.write(via, over: old[id], to: &library.templates[i])
            } else {
                var t = library.newVia(hole: via.drill, top: via.pad, middle: via.middlePad, bottom: via.middlePad == nil ? nil : via.bottomPad)
                ViaTemplate.write(via, over: ViaTemplate.read(t, settings: nil), to: &t)
                via.id = t["TEMPLATE.TEMPLATEID"]
                library.templates.append(t)
            }
            var entry = ViaSettings.Entry(include: via.include ? nil : false, isDefault: via.isDefault ? true : nil, planeClearance: via.planeClearance, inPad: via.inPad ? true : nil)
            if entry != ViaSettings.Entry() {
                entry.id = via.id
                // Keyed by the name as written (a dynamic name follows the sizes).
                settings.vias[library.templates.first { $0.kind == .via && $0["TEMPLATE.TEMPLATEID"] == via.id }?["TEMPLATE.TEMPLATENAME"] ?? via.name] = entry
            }
        }
        return (library, settings)
    }

    /// Validation errors on the manifest path `path`, each naming its via.
    public func issues(path: String) -> [ProjectTemplate.Issue] {
        var messages: [String] = []
        if !(maxAspectRatio > 0) { messages.append("maxAspectRatio must be above 0, not \(Self.text(maxAspectRatio))") }
        var names = Set<String>()
        for pad in pads { names.insert(pad.name.lowercased()) }
        for (i, via) in vias.enumerated() {
            let name = via.name.trimmingCharacters(in: .whitespacesAndNewlines), label = name.isEmpty ? "Via \(i + 1)" : "Via \(name)"
            if name.isEmpty { messages.append("Via \(i + 1) has no name") }
            else if !names.insert(name.lowercased()).inserted { messages.append("Duplicate template name: \(name)") }
            if !(via.drill > 0) { messages.append("\(label): drill must be above 0 mm, not \(Self.text(via.drill))") }
            for (side, pad) in [("pad", via.pad), ("middle pad", via.middlePad ?? via.pad), ("bottom pad", via.bottomPad ?? via.pad)] where !(pad > via.drill) {
                messages.append("\(label): \(side) \(Self.text(pad)) mm must be larger than drill \(Self.text(via.drill)) mm (no annular ring)")
            }
            if let clearance = via.planeClearance, !(clearance > via.pad) {
                messages.append("\(label): plane clearance \(Self.text(clearance)) mm must be larger than pad \(Self.text(via.pad)) mm")
            }
            if !ViaTemplate.ipc4761Types.contains(via.ipc4761) { messages.append("\(label): unknown IPC-4761 type \(via.ipc4761)") }
        }
        if vias.count(where: \.isDefault) > 1 { messages.append("More than one default via") }
        for via in vias where via.isDefault && !via.include { messages.append("Default via is not included: \(via.name)") }
        return messages.map { .init(severity: .error, path: path, message: $0) }
    }

    /// The read error or validation errors of the file at `url`, for `ProjectTemplate.check`.
    static func issues(reading url: URL, path: String, settings: ViaSettings?) -> [ProjectTemplate.Issue] {
        do { return try read(ProjectTemplate.readRegularFile(url, as: path), path: path, settings: settings).issues(path: path) }
        catch { return [.init(severity: .error, path: path, message: "\(error)")] }
    }

    /// At most two decimals, no trailing zeros ("12.5", "10").
    static func text(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        return rounded == rounded.rounded() && abs(rounded) < 1e15 ? String(Int(rounded)) : String(rounded)
    }

    // MARK: vias.json (D3, before 2026-11-23)

    private struct LegacyFile: Decodable { var format: String?; var version: Int?; var maxAspectRatio: Double?; var vias: [LegacyVia] }
    private struct LegacyVia: Decodable {
        var name: String, drill: Double, pad: Double, from: Int?, to: Int?, include: Bool?, isDefault: Bool?, tenting: ViaTemplate.Tenting?
        var removeUnusedPads: Bool?, planeClearance: Double?, inPad: Bool?, fill: String?, plated: Bool?
        private enum CodingKeys: String, CodingKey { case name, drill, pad, from, to, include, isDefault = "default", tenting, removeUnusedPads, planeClearance, inPad, fill, plated }
    }

    /// A `vias.json` as a new library: plated through vias only (`from` 1, no `to`, `plated` not false; the others are `dropped`),
    /// dynamic names (`description(of:)` keeps the old name's text; a second via of one size gets `_2`), `fill` plugged as
    /// IPC-4761 III-b and capped as VII (a guess).
    static func converted(_ data: Data, name: String) throws -> ViaTemplateFile {
        let file: LegacyFile
        do { file = try JSONDecoder().decode(LegacyFile.self, from: data) } catch { throw ProjectTemplate.Failure(message: "Malformed via list: \(error)") }
        guard file.format == "swiftium-via-templates", file.version == 1 else { throw ProjectTemplate.Failure(message: "Not a Swiftium via list (version 1)") }
        var result = ViaTemplateFile(library: PadViaLibrary(name: name), settings: ViaSettings(maxAspectRatio: file.maxAspectRatio))
        var vias: [ViaTemplate] = [], taken = Set<String>()
        for old in file.vias {
            guard (old.from ?? 1) == 1, old.to == nil else { result.dropped.append("\(old.name) (blind or buried)"); continue }
            guard old.plated ?? true else { result.dropped.append("\(old.name) (not plated)"); continue }
            var via = ViaTemplate(drill: old.drill, pad: old.pad)
            via.description = Self.description(of: old.name)
            via.include = old.include ?? true; via.isDefault = old.isDefault ?? false; via.tenting = old.tenting ?? .none
            via.removeUnusedPads = old.removeUnusedPads ?? false; via.planeClearance = old.planeClearance; via.inPad = old.inPad ?? false
            via.ipc4761 = ["plugged": "III-b", "capped": "VII"][old.fill ?? ""] ?? "none"
            var n = 1, generated = via.generatedName
            while taken.contains(n == 1 ? generated.lowercased() : "\(generated)_\(n)".lowercased()) { n += 1 }
            if n > 1 { via.name = "\(generated)_\(n)" }
            taken.insert((n == 1 ? generated : via.name).lowercased())
            vias.append(via)
        }
        let applied = result.applying(vias)
        let dropped = result.dropped
        result = ViaTemplateFile(library: applied.library, settings: applied.settings)
        result.dropped = dropped
        return result
    }

    /// An old via name as a description: the parenthesised text of an old generated name ("0.3/0.6 mm (BGA)" -> "BGA",
    /// "0.3/0.6 mm" -> ""), else the whole own name ("Capped"), so no old text is lost.
    static func description(of name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = trimmed.wholeMatch(of: #/[0-9.]+/[0-9.]+ (?:mm|mil)(?: \((.*)\))?/#) else { return trimmed }
        return match.1.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }
}

/// The via list of a template with each via against each included stackup, for the GUI and `template vias list`.
public struct ViaReport: Codable, Sendable, Equatable {
    public struct Row: Codable, Sendable, Equatable {
        public var via: ViaTemplate
        public var group: ViaTemplate.Group
        public var annularRing: Double
        /// By stackup manifest path; an unreadable stackup is in `stackupErrors` instead.
        public var stackups: [String: ViaCompatibility]
    }
    /// The manifest's `vias`; nil (and nothing else) when the template has none.
    public var path: String?
    /// Why the file cannot be read or decoded; nothing else is set then.
    public var error: String?
    public var maxAspectRatio: Double?
    public var issues: [ProjectTemplate.Issue] = []
    public var vias: [Row] = []
    /// The library's pad templates (read only).
    public var pads: [PadTemplate] = []
    /// A `vias.json` not converted yet: the first via edit converts it (these blind or buried vias are dropped then).
    public var conversionDrops: [String]?
    public var stackupErrors: [String: String] = [:]
}

extension ProjectTemplate {
    /// Reads the via library and every included stackup (sync, off the main actor); a file `issues` (the template's check)
    /// reports missing, unreadable or outside the folder is not opened.
    public static func readVias(_ template: ProjectTemplate, issues: [Issue], in folder: URL) -> ViaReport {
        guard let path = template.vias else { return ViaReport() }
        func access(_ path: String) throws -> URL {
            if let issue = issues.first(where: { $0.path == path && $0.isFileAccess }) { throw Failure(message: issue.message) }
            return try contained(path, in: folder)
        }
        var report = ViaReport(path: path)
        let file: ViaTemplateFile
        do { file = try ViaTemplateFile.read(readRegularFile(access(path), as: path), path: path, settings: template.viaSettings) } catch { report.error = "\(error)"; return report }
        report.maxAspectRatio = file.maxAspectRatio
        report.issues = file.issues(path: path)
        report.pads = file.pads
        if path.lowercased().hasSuffix(".json") { report.conversionDrops = file.dropped }
        var stacks: [String: StackupFile] = [:]
        for entry in template.stackups where entry.include {
            do { stacks[entry.path] = try StackupFile.read(access(entry.path)) } catch { report.stackupErrors[entry.path] = "\(error)" }
        }
        report.vias = file.vias.map { via in
            .init(via: via, group: via.group, annularRing: via.annularRing, stackups: stacks.mapValues { via.compatibility(with: $0, maxAspectRatio: file.maxAspectRatio) })
        }
        return report
    }

    /// The template's via library as saved (nil without one), for checks and tests.
    public static func viaFile(in folder: URL) throws -> ViaTemplateFile? {
        let template = try load(from: folder)
        guard let path = template.vias else { return nil }
        return try ViaTemplateFile.read(readRegularFile(contained(path, in: folder), as: path), path: path, settings: template.viaSettings)
    }

    /// Appends `via` (its name empty or its size name: the dynamic name). A template without a via library gets
    /// `Vias/Vias.PvLib` (written exclusively) and the manifest's `vias`.
    public static func addVia(_ via: ViaTemplate, to folder: URL) throws {
        try editVias(in: folder, creating: true) { list in
            var via = via
            via.id = nil
            list.append(via)
        }
    }

    /// Replaces the via named `name` by `via` (only its changed fields are written); a rename must stay unique.
    public static func updateVia(named name: String, to via: ViaTemplate, in folder: URL) throws {
        try updateVia(named: name, in: folder) { $0 = via }
    }

    /// Applies `change` to the via as read inside the checked edit (so a concurrent change to another field is not lost).
    public static func updateVia(named name: String, in folder: URL, _ change: (inout ViaTemplate) throws -> Void) throws {
        try editVias(in: folder) { list in
            let i = try viaIndex(name, in: list), id = list[i].id
            try change(&list[i])
            list[i].id = id
        }
    }

    /// Adds a copy of the via named `name` as `copyName` (a free own name): its record with a new TEMPLATEID and HASH "" (every
    /// value kept, also those the model does not carry), its `template.json` values except the default.
    public static func duplicateVia(named name: String, as copyName: String, in folder: URL) throws {
        try editVias(in: folder, prepare: { file in
            let source = file.vias[try viaIndex(name, in: file.vias)]
            guard let record = file.library.templates.first(where: { $0.kind == .via && $0["TEMPLATE.TEMPLATEID"] == source.id }) else { throw Failure(message: "No via named \(name) in this template") }
            var t = PadViaLibrary.Template(kind: .via, properties: record.properties)
            t["TEMPLATE.TEMPLATEID"] = "{\(UUID().uuidString)}"; t["TEMPLATE.HASH"] = ""
            file.library.templates.append(t)
            var copy = ViaTemplate.read(t, settings: nil)
            copy.include = source.include; copy.planeClearance = source.planeClearance; copy.inPad = source.inPad
            file.vias.append(copy)
        }) { list in list[list.count - 1].name = copyName }
    }

    public static func removeVia(named name: String, in folder: URL) throws {
        try editVias(in: folder) { list in list.remove(at: try viaIndex(name, in: list)) }
    }

    /// Excluding the default via also clears its default.
    public static func setViaIncluded(named name: String, _ include: Bool, in folder: URL) throws {
        try editVias(in: folder) { list in
            let i = try viaIndex(name, in: list)
            list[i].include = include
            if !include { list[i].isDefault = false }
        }
    }

    /// Nil clears every default; an excluded via is refused (the result's validation).
    public static func setDefaultVia(named name: String?, in folder: URL) throws {
        try editVias(in: folder) { list in
            let index = try name.map { try viaIndex($0, in: list) }
            for i in list.indices { list[i].isDefault = i == index }
        }
    }

    /// Converts the template's `vias.json` once to `<same folder>/<same name>.PvLib` (written exclusively; the old file stays on
    /// disk, no longer named or written): the manifest's `vias` and `viaSettings` follow. Returns the dropped blind or buried vias;
    /// nil when there was nothing to convert. Every via edit runs it first (opening the template only shows the drops).
    @discardableResult public static func convertVias(in folder: URL) throws -> [String]? {
        let manifest = try manifestData(in: folder)
        guard let path = try decode(manifest).vias, path.lowercased().hasSuffix(".json") else { return nil }
        try checkWritable(manifest)
        let file = try ViaTemplateFile.read(readRegularFile(contained(path, in: folder), as: path), path: path, settings: nil)
        let target = (path as NSString).deletingPathExtension + ".PvLib"
        try publish(file.library, settings: file.applying(file.vias).settings, path: target, original: nil, manifest: manifest, in: folder)
        return file.dropped
    }

    /// `path` with every component inside the folder after symlinks.
    static func contained(_ path: String, in folder: URL) throws -> URL {
        try checkPath(path)
        let url = folder.appending(path: path), root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        // Resolve the nearest existing ancestor (a file not written yet has no symlinks to resolve; `/tmp` vs `/private/tmp`), then append the rest.
        var existing = url.standardizedFileURL, rest: [String] = []
        while (try? FileManager.default.attributesOfItem(atPath: existing.path)) == nil, existing.pathComponents.count > 1 {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        let resolved = rest.reduce(existing.resolvingSymlinksInPath()) { $0.appending(path: $1) }.standardizedFileURL.path
        guard resolved.hasPrefix(root) else { throw Failure(message: "Resolves outside the template folder: \(path)") }
        return url
    }

    private static func viaIndex(_ name: String, in list: [ViaTemplate]) throws -> Int {
        guard let index = list.firstIndex(where: { $0.name == name }) else { throw Failure(message: "No via named \(name) in this template") }
        return index
    }

    /// Converts a `vias.json` first, edits the via list as read (after `prepare` on the file), validates the result and writes
    /// the library (`publish`).
    private static func editVias(in folder: URL, creating: Bool = false, prepare: (inout ViaTemplateFile) throws -> Void = { _ in },
                                 _ edit: (inout [ViaTemplate]) throws -> Void) throws {
        try convertVias(in: folder)
        let manifest = try manifestData(in: folder)
        try checkWritable(manifest)
        let template = try decode(manifest)
        let path: String, original: Data?
        var file: ViaTemplateFile
        if let saved = template.vias {
            path = saved
            let bytes = try readRegularFile(contained(saved, in: folder), as: saved)
            original = bytes
            file = try ViaTemplateFile.read(bytes, path: saved, settings: template.viaSettings)
        } else {
            guard creating else { throw Failure(message: "The template has no via list") }
            path = "Vias/Vias.PvLib"; original = nil
            file = ViaTemplateFile(library: PadViaLibrary(name: "Vias.PvLib", displayUnits: template.unit == .mil ? 1 : 0), settings: nil)
        }
        try prepare(&file)
        var vias = file.vias
        try edit(&vias)
        let applied = file.applying(vias)
        try publish(applied.library, settings: applied.settings, path: path, original: original, manifest: manifest, in: folder)
    }

    /// Validates `library` with `settings`, then writes it at `path`: replacing `original` only while it and the manifest still
    /// hold the bytes read (checked before staging and at publication), or exclusively when `original` is nil (a new file, removed
    /// again if the manifest edit fails). The manifest's `vias` and `viaSettings` are set when they change.
    /// ponytail: two files, not one transaction: a manifest edit that fails after the library replace keeps the new library with
    /// the old settings (ids are stable, so only the changed include/default/clearance values are lost).
    private static func publish(_ library: PadViaLibrary, settings: ViaSettings, path: String, original: Data?, manifest: Data, in folder: URL) throws {
        let bytes = try library.encoded()
        if let issue = ViaTemplateFile(library: try PadViaLibrary(data: bytes), settings: settings).issues(path: path).first { throw Failure(message: issue.message) }
        let template = try decode(manifest), url = try contained(path, in: folder), manifestURL = folder.appending(path: manifestName)
        let settingsObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
        let manifestChanges = template.vias != path || (template.viaSettings ?? ViaSettings()) != settings
        func editManifest() throws { try ProjectTemplate.editManifest(in: folder, reading: manifest) { $0["vias"] = path; $0["viaSettings"] = settingsObject } }
        guard let original else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try contained(path, in: folder)
            try SafeWrite.write(bytes, to: url, replacing: false)
            do { try editManifest() } catch {
                // Only our file: never remove one that was replaced meanwhile.
                if (try? Data(contentsOf: url)) == bytes { try? FileManager.default.removeItem(at: url) }
                throw error
            }
            return
        }
        let unchanged: @Sendable () throws -> Void = {
            guard try Data(contentsOf: manifestURL) == manifest else { throw Failure(message: "template.json changed on disk; reload the template") }
            guard try Data(contentsOf: url) == original else { throw Failure(message: "\(path) changed on disk; reload the template") }
        }
        try unchanged()
        if bytes != original {
            let stage = try SafeWrite.Stage(bytes, to: url, replacing: true)
            defer { stage.remove() }
            try stage.commit { publish in try unchanged(); try publish() }
        }
        if manifestChanges { try editManifest() }
    }
}
