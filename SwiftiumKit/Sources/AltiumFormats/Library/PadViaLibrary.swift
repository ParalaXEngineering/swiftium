import AltiumContainer
import Foundation

/// An Altium Pad Via Library (`.PvLib`): `FileHeader`, `PadViaLibrary/Header` (the template count) and
/// `PadViaLibrary/Data` (the library record, then one `|KEY=VALUE` record per template). Records are kept as ordered key lists;
/// an unchanged template (and every other stream) is written back byte for byte, an unchanged library returns its own bytes.
public struct PadViaLibrary: Sendable, Equatable {
    public struct Property: Sendable, Equatable {
        public var key: String, value: String
        public init(_ key: String, _ value: String) { self.key = key; self.value = value }
    }

    public struct Template: Sendable, Equatable {
        /// The record's tag byte in the Data stream (seen: 2 pad, 3 via).
        public enum Kind: UInt8, Sendable { case pad = 2, via = 3 }
        public var kind: Kind
        public var properties: [Property]
        /// The record as read (keys and bytes); nil for a new template.
        fileprivate var stored: (properties: [Property], bytes: Data)?
        public var isNew: Bool { stored == nil }
        public var isChanged: Bool { stored?.properties != properties }

        public init(kind: Kind, properties: [Property]) { self.kind = kind; self.properties = properties }

        /// The value of `key`; setting replaces it in place, appends a new key, nil removes it.
        public subscript(key: String) -> String? {
            get { properties.first { $0.key == key }?.value }
            set {
                let i = properties.firstIndex { $0.key == key }
                switch (i, newValue) {
                case let (i?, value?): properties[i].value = value
                case let (i?, nil): properties.remove(at: i)
                case let (nil, value?): properties.append(Property(key, value))
                case (nil, nil): break
                }
            }
        }

        public static func == (a: Template, b: Template) -> Bool { a.kind == b.kind && a.properties == b.properties }
    }

    public var header: [Property]
    public var templates: [Template]
    private var source: Data?

    public static func == (a: PadViaLibrary, b: PadViaLibrary) -> Bool { a.header == b.header && a.templates == b.templates }

    /// An empty library: a new LIBRARYID, `name` as LIBRARYNAME (Altium keeps a copied file's old name: not checked on open),
    /// DISPLAYUNITS 0 (mm) or 1 (mil).
    public init(name: String, displayUnits: Int = 0) {
        header = [Property("PADVIALIBRARY.LIBRARYID", "{\(UUID().uuidString)}"), Property("PADVIALIBRARY.LIBRARYNAME", name),
                  Property("PADVIALIBRARY.DISPLAYUNITS", String(displayUnits))]
        templates = []
    }

    public init(data: Data) throws {
        let file = try CompoundFile(data: data)
        func stream(_ path: String) throws -> Data {
            guard let s = file.stream(path), s.problem == nil else { throw LibraryError.malformed("Pad via library lacks \(path)") }
            return file.bytes(of: s)
        }
        let fileHeader = try stream("FileHeader"), title = "PCB 6.0 Binary Pad Via Library File"
        guard fileHeader.count > 5, Self.u32(fileHeader, 0) == title.utf8.count, fileHeader.dropFirst(5).starts(with: Data(title.utf8)) else {
            throw LibraryError.malformed("Not a PCB 6.0 pad via library")
        }
        try self.init(records: try stream("PadViaLibrary/Data"), count: try stream("PadViaLibrary/Header"))
        source = data
    }

    /// The library of a `Data` + `Header` stream pair: a `.PvLib`'s, or a PcbDoc's `PadViaLibrary`/`PadViaLibraryCache` storage
    /// (same framing framing T). Header must be the template count (so in every corpus file).
    init(records bytes: Data, count: Data) throws {
        var offset = bytes.startIndex
        func record() throws -> Data {
            guard bytes.endIndex - offset >= 4 else { throw LibraryError.malformed("Truncated pad via record") }
            let length = Self.u32(bytes, offset - bytes.startIndex)
            guard length >= 1, bytes.endIndex - offset - 4 >= length else { throw LibraryError.malformed("Truncated pad via record") }
            defer { offset += 4 + length }
            return bytes[offset + 4..<offset + 4 + length]
        }
        header = try Self.properties(record())
        templates = []
        while offset < bytes.endIndex {
            guard let kind = Template.Kind(rawValue: bytes[offset]) else { throw LibraryError.unsupported("Pad via template kind \(bytes[offset])") }
            offset += 1
            let raw = try record(), properties = try Self.properties(raw)
            var template = Template(kind: kind, properties: properties)
            template.stored = (properties, Data([kind.rawValue]) + Self.le(UInt32(raw.count)) + raw)
            templates.append(template)
        }
        guard count.count == 4, Self.u32(count, 0) == templates.count else { throw LibraryError.malformed("Pad via library count does not match its records") }
    }

    /// How a new template's `TEMPLATE.HASH` is written (the algorithm is unknown). An edited template's HASH is
    /// always cleared in place (its stored value no longer describes it).
    public enum NewHash: Sendable { case empty, omitted }

    /// The library's bytes: its own when nothing changed, else the source container patched (every other stream kept) or a new one.
    public func encoded(newHash: NewHash = .empty) throws -> Data {
        let streams = ["PadViaLibrary/Header": Self.le(UInt32(templates.count)), "PadViaLibrary/Data": try records(newHash: newHash)]
        guard let source else {
            let title = "PCB 6.0 Binary Pad Via Library File"
            return try CompoundFile.creating(streams: streams.merging(["FileHeader": Self.le(UInt32(title.utf8.count)) + Data([UInt8(title.utf8.count)]) + Data(title.utf8)]) { $1 })
        }
        let file = try CompoundFile(data: source)
        let changed = streams.filter { path, bytes in file.stream(path).map { file.bytes(of: $0) } != bytes }
        return changed.isEmpty ? source : try file.patching(streams: changed)
    }

    /// The `Data` stream: the library record, then each template (an unchanged one as its stored bytes).
    func records(newHash: NewHash = .empty) throws -> Data {
        var data = try Self.record(header)
        for template in templates {
            if let stored = template.stored, stored.properties == template.properties { data += stored.bytes; continue }
            var properties = template.properties
            if let stored = template.stored {
                if let i = properties.firstIndex(where: { $0.key == "TEMPLATE.HASH" }), properties[i].value == stored.properties.first(where: { $0.key == "TEMPLATE.HASH" })?.value {
                    properties[i].value = ""
                }
            } else if newHash == .omitted { properties.removeAll { $0.key == "TEMPLATE.HASH" } }
            data += Data([template.kind.rawValue]) + (try Self.record(properties))
        }
        return data
    }

    // MARK: Records

    static func properties(_ raw: Data) throws -> [Property] {
        guard raw.last == 0, let text = String(data: raw.dropLast(), encoding: .windowsCP1252) else { throw LibraryError.malformed("Pad via record is not a text record") }
        return text.split(separator: "|", omittingEmptySubsequences: true).map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return Property(String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
        }
    }

    static func record(_ properties: [Property]) throws -> Data {
        let text = properties.map { "|\($0.key)=\($0.value)" }.joined()
        guard !properties.contains(where: { $0.key.contains("|") || $0.value.contains("|") || $0.key.contains("=") }),
              let bytes = text.data(using: .windowsCP1252) else { throw LibraryError.unsupported("Pad via text holds a character a record cannot store") }
        return le(UInt32(bytes.count + 1)) + bytes + Data([0])
    }

    static func u32(_ data: Data, _ offset: Int) -> Int {
        let i = data.startIndex + offset
        return Int(data[i]) | Int(data[i + 1]) << 8 | Int(data[i + 2]) << 16 | Int(data[i + 3]) << 24
    }
    static func le(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
}

// MARK: Via and pad values

extension PadViaLibrary {
    /// IPC-4761 via protection by STRUCTURETYPE (index): 2 I-b, 8 IV-b, 10 VI-a and 12 VII owner-confirmed 2026-11-23 (and shown so by Altium), the other numbers and the SIDE rule a guess. One table: a correction is one edit here. `oneSided` are the feature slots (TYPE0..4: tent, cover, plug, fill, cap, a guess) whose
    /// SIDE is 0 (top) on an "a" type; every other slot is SIDE 2 (both). Seen: VI-a with SIDE1=0, all others SIDE 2.
    public static let ipc4761: [(name: String, oneSided: [Int])] = [
        ("none", []), ("I-a", [0]), ("I-b", []), ("II-a", [0, 1]), ("II-b", []), ("III-a", [2]), ("III-b", []),
        ("IV-a", [1, 2]), ("IV-b", []), ("V", []), ("VI-a", [1]), ("VI-b", []), ("VII", []),
    ]

    /// Altium's layer codes in STACKDATA (seen): the top (or every layer in a simple via), middle and bottom rows.
    public static let topLayer = "16777217", middleLayer = "25165830", bottomLayer = "16842751"

    /// A length key as mm (stored in mil, `78.7402mil`; a `mm` suffix also read), rounded to 0.1 um.
    public static func millimetres(_ text: String?) -> Double? {
        guard let text = text?.trimmingCharacters(in: .whitespaces) else { return nil }
        let (number, scale) = text.hasSuffix("mil") ? (text.dropLast(3), 0.0254) : text.hasSuffix("mm") ? (text.dropLast(2), 1.0) : (Substring(text), 0.0254)
        guard let value = Double(number) else { return nil }
        return (value * scale * 10_000).rounded() / 10_000
    }
    /// `mm` in mil with up to 4 decimals, trailing zeros cut (2 mm = `78.7402mil`), as Altium writes it.
    public static func milText(_ mm: Double) -> String {
        var text = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), mm / 0.0254)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + "mil"
    }

    /// The dynamic name rule derived from the specimen names (Altium's own names in the saves): sizes in
    /// 0.01 mm. Via: `v<top>h<hole>`, then for top-middle-bottom `z<middle>` and `x<bottom>` when they differ from the top, then
    /// `m<top expansion>` when tented top and `mx<bottom expansion>` when tented bottom (the manual mask's expansion, 0 without
    /// MANUALSOLDERMASK 1). Pad: `c<size>` for a round
    /// single-size pad, then `h<hole>` (plated) or `hn<hole>` (non-plated) for a round hole (an SMD pad, ISMULTILAYER FALSE, has none). Nil when the rule does not cover the
    /// template (another pad shape, slot or top-middle-bottom pad): its stored name is kept.
    public static func dynamicName(_ t: Template) -> String? {
        func size(_ mm: Double?) -> String? { mm.map { String(Int(($0 * 100).rounded())) } }
        func length(_ key: String) -> Double? { millimetres(t[key]) }
        switch t.kind {
        case .via:
            let p = "TEMPLATE.VIA.", count = Int(t[p + "STACKDATA.COUNT"] ?? "") ?? 0
            guard let top = size(length(p + "STACKDATA0.DIAMETER")), let hole = size(length(p + "HOLESIZE")) else { return nil }
            var name = "v\(top)h\(hole)"
            if t[p + "MODE"] == "2", count == 3, let middle = size(length(p + "STACKDATA1.DIAMETER")), let bottom = size(length(p + "STACKDATA2.DIAMETER")) {
                if middle != top { name += "z\(middle)" }
                if bottom != top { name += "x\(bottom)" }
            } else if t[p + "MODE"] != "0" { return nil }
            let manual = t[p + "MANUALSOLDERMASK"] == "1"
            func mask(_ key: String) -> String? { size(manual ? length(p + key) : 0) }
            if t[p + "ISTENTING_TOP"] == "TRUE" { guard let m = mask("SOLDERMASKEXPANSION") else { return nil }; name += "m\(m)" }
            if t[p + "ISTENTING_BOTTOM"] == "TRUE" { guard let m = mask("SOLDERMASKBOTTOMEXPANSION") else { return nil }; name += "mx\(m)" }
            return name
        case .pad:
            let p = "TEMPLATE.PAD."
            guard t[p + "MODE"] == "0", t[p + "STACKDATA0.SHAPE"] == "1", let x = length(p + "STACKDATA0.SIZEX"), x == length(p + "STACKDATA0.SIZEY"),
                  let sx = size(x) else { return nil }
            if t[p + "ISMULTILAYER"] == "FALSE" { return "c\(sx)" }
            guard t[p + "HOLETYPE"] == "0", let hole = length(p + "HOLESIZE"), hole > 0 else { return nil }
            return "c\(sx)h" + (t[p + "PLATED"] == "TRUE" ? "" : "n") + size(hole)!
        }
    }

    /// A new via template in the specimens' key order (simple: `middle`/`bottom` nil; top-middle-bottom MODE 2 otherwise),
    /// DYNAMICNAME TRUE with the rule's name, HASHVERSION 1.10 (Altium's for a via without an IPC-4761 block), HASH empty (`NewHash`), stack rows as Altium's defaults.
    public func newVia(hole: Double, top: Double, middle: Double? = nil, bottom: Double? = nil) -> Template {
        let libraryID = header.first { $0.key == "PADVIALIBRARY.LIBRARYID" }?.value ?? ""
        var p = [("LIBRARYID", libraryID), ("TEMPLATEID", "{\(UUID().uuidString)}"), ("REVISIONID", ""), ("TEMPLATENAME", ""),
                             ("TEMPLATEDESCRIPTION", ""), ("INTERNAL", "FALSE"), ("REMOVEUNUSED", "FALSE"), ("HASHVERSION", "1.10"), ("HASH", ""),
                             ("DYNAMICNAME", "TRUE"), ("TOLERANCE.POSITIVE", "214748.3647mil"), ("TOLERANCE.NEGATIVE", "214748.3647mil"),
                             ("VIA.HOLESIZE", Self.milText(hole)), ("VIA.MODE", middle == nil ? "0" : "2"), ("VIA.MANUALSOLDERMASK", "0"),
                             ("VIA.ISTENTING_TOP", "FALSE"), ("VIA.ISTENTING_BOTTOM", "FALSE"), ("VIA.SOLDERMASKHOLEEDGE", "FALSE")]
            .map { Property("TEMPLATE." + $0.0, $0.1) }
        let rows = middle.map { [(Self.topLayer, top), (Self.middleLayer, $0), (Self.bottomLayer, bottom ?? top)] } ?? [(Self.topLayer, top)]
        p.append(Property("TEMPLATE.VIA.STACKDATA.COUNT", String(rows.count)))
        for (i, row) in rows.enumerated() {
            p += [("LAYER", row.0), ("DIAMETER", Self.milText(row.1)), ("DEFINEDTYPE", "Rule type profile"), ("CONNECTSTYLE", "Relief"),
                  ("AIRGAPWIDTH", "10mil"), ("CONDUCTORWIDTH", "10mil"), ("ROTATION", "90 Angle"), ("ENTRIES", "4")]
                .map { Property("TEMPLATE.VIA.STACKDATA\(i).\($0.0)", $0.1) }
        }
        var template = Template(kind: .via, properties: p)
        template["TEMPLATE.TEMPLATENAME"] = Self.dynamicName(template)
        return template
    }

    /// Sets the IPC-4761 type (an index of `ipc4761`): the block is appended when missing (FEATURESCOUNT 5, TYPEi = i, MATERIALi
    /// empty; a via's HASHVERSION becomes 1.10.1, as Altium writes it with a block), its SIDEs follow the table; type 0 on a
    /// template without a block writes nothing. I-b on a via also does what Altium's save does: MANUALSOLDERMASK 1 with
    /// 0mil expansions and USESEPARATEEXPANSIONS FALSE (inserted after MANUALSOLDERMASK), tented both sides.
    public static func setIpc4761(_ type: Int, on t: inout Template) {
        guard t["STRUCTURETYPE"] != nil || type != 0 else { return }
        if t["STRUCTURETYPE"] == nil {
            t["STRUCTURETYPE"] = "0"; t["FEATURESCOUNT"] = "5"
            for i in 0..<5 { t["TYPE\(i)"] = String(i); t["SIDE\(i)"] = "2"; t["MATERIAL\(i)"] = "" }
            if t.kind == .via { t["TEMPLATE.HASHVERSION"] = "1.10.1" }
        }
        t["STRUCTURETYPE"] = String(type)
        let oneSided = ipc4761.indices.contains(type) ? ipc4761[type].oneSided : []
        for i in 0..<(Int(t["FEATURESCOUNT"] ?? "") ?? 0) where t["SIDE\(i)"] != nil { t["SIDE\(i)"] = oneSided.contains(i) ? "0" : "2" }
        guard type == 2, t.kind == .via, let mask = t.properties.firstIndex(where: { $0.key == "TEMPLATE.VIA.MANUALSOLDERMASK" }) else { return }
        t.properties[mask].value = "1"
        let added = [("SOLDERMASKEXPANSION", "0mil"), ("SOLDERMASKBOTTOMEXPANSION", "0mil"), ("USESEPARATEEXPANSIONS", "FALSE")]
            .map { Property("TEMPLATE.VIA." + $0.0, $0.1) }.filter { t[$0.key] == nil }
        t.properties.insert(contentsOf: added, at: mask + 1)
        t["TEMPLATE.VIA.ISTENTING_TOP"] = "TRUE"; t["TEMPLATE.VIA.ISTENTING_BOTTOM"] = "TRUE"
    }
}
