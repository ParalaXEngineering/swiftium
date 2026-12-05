import AltiumContainer
import Foundation
import SwiftiumModel

/// A PcbDoc's pad/via templates (framing T): the `PadViaLibrary` (local) and
/// `PadViaLibraryCache` storages, each a `.PvLib`'s `Header` + `Data` pair under its own `<Local>` library record.
public enum PcbViaTemplates {
    public enum Storage: String, Sendable, CaseIterable { case local = "PadViaLibrary", cache = "PadViaLibraryCache" }

    /// The library of each storage the board holds (absent storages have no entry).
    public static func read(_ board: Data) throws -> [Storage: PadViaLibrary] { try read(CompoundFile(data: board)) }

    static func read(_ file: CompoundFile) throws -> [Storage: PadViaLibrary] {
        var result: [Storage: PadViaLibrary] = [:]
        for storage in Storage.allCases {
            guard let data = file.stream(storage.rawValue + "/Data") else { continue }
            guard let header = file.stream(storage.rawValue + "/Header"), data.problem == nil, header.problem == nil else {
                throw LibraryError.malformed("\(storage.rawValue) is damaged or lacks its Header")
            }
            result[storage] = try PadViaLibrary(records: file.bytes(of: data), count: file.bytes(of: header))
        }
        return result
    }

    /// `board` with the via templates of `library` whose `TEMPLATE.TEMPLATEID` is in `ids` appended to `PadViaLibraryCache`, as
    /// the corpus stores rule-referenced templates (DM3370: `USEVIATEMPLATES=TRUE` rules name cache templates by TEMPLATEID).
    /// Each record keeps the library's keys and order; only `TEMPLATE.LIBRARYID` becomes the cache's LIBRARYID (every corpus
    /// storage record carries its storage's id). `Header` = the cache's template count. A board without the storages gets the
    /// three a corpus board without vias holds: `PadViaLibrary` and `PadViaLibraryCache` with a new `<Local>` library record
    /// (DISPLAYUNITS 1, as in every corpus storage) and `PadViaLibraryLinks` with Header 0 and an empty Data. Every other stream
    /// keeps its bytes. A template the cache already holds unchanged is skipped. Throws (nothing written) on an unknown id, a pad
    /// template, a TEMPLATEID or TEMPLATENAME already on the board with other content, or a board holding only some storages.
    public static func applying(_ ids: Set<String>, from library: PadViaLibrary, to board: Data) throws -> Data {
        guard !ids.isEmpty else { return board }
        let chosen = library.templates.filter { ids.contains($0["TEMPLATE.TEMPLATEID"] ?? "") }
        if let missing = ids.subtracting(chosen.compactMap { $0["TEMPLATE.TEMPLATEID"] }).sorted().first {
            throw LibraryError.unsupported("The pad via library holds no template \(missing)")
        }
        if let pad = chosen.first(where: { $0.kind != .via }) {
            throw LibraryError.unsupported("Only via templates are applied to a board, not the pad template \(pad["TEMPLATE.TEMPLATENAME"] ?? "")")
        }
        let file = try CompoundFile(data: board)
        let present = try read(board)
        let created = present.isEmpty
        guard created || (present.count == 2 && file.stream("PadViaLibraryLinks/Data") != nil) else {
            throw LibraryError.unsupported("The board holds only some of its pad via storages")
        }
        let local = present[.local] ?? PadViaLibrary(name: "<Local>", displayUnits: 1)
        var cache = present[.cache] ?? PadViaLibrary(name: "<Local>", displayUnits: 1)
        let cacheID = cache.header.first { $0.key == "PADVIALIBRARY.LIBRARYID" }?.value ?? ""
        for source in chosen {
            var template = PadViaLibrary.Template(kind: source.kind, properties: source.properties)
            template["TEMPLATE.LIBRARYID"] = cacheID
            let id = template["TEMPLATE.TEMPLATEID"], name = template["TEMPLATE.TEMPLATENAME"]
            let same = (local.templates + cache.templates).filter { $0["TEMPLATE.TEMPLATEID"] == id || $0["TEMPLATE.TEMPLATENAME"] == name }
            if same.contains(where: { $0 != template }) {
                throw LibraryError.unsupported("The board already holds another via template \(name ?? "") (\(id ?? ""))")
            }
            if same.isEmpty { cache.templates.append(template) }
        }
        var streams = ["PadViaLibraryCache/Header": PadViaLibrary.le(UInt32(cache.templates.count)), "PadViaLibraryCache/Data": try cache.records()]
        guard created else { return try file.patching(streams: streams) }
        streams["PadViaLibrary/Header"] = PadViaLibrary.le(0)
        streams["PadViaLibrary/Data"] = try local.records()
        streams["PadViaLibraryLinks/Header"] = PadViaLibrary.le(0)
        streams["PadViaLibraryLinks/Data"] = Data()
        return try file.rebuilt(changing: streams.mapValues(Optional.some))
    }

    /// The edits that put `document`'s board-wide RoutingVias rule (both scopes `All`, the best priority of those) in template mode
    /// with the stored via templates `ids` (default first): `USEVIATEMPLATES=TRUE`, then `VIATEMPLATEGUID#n` and `VIATEMPLATENAME#n`
    /// from 1, after MAXWIDTH as the corpus orders them. WIDTH/HOLEWIDTH become the first via's top pad and hole;
    /// MIN/MAX widen to cover every via's pads and hole, never narrowed. The rule is replaced through `.ruleImport` and moved back
    /// to its priority; a board without one gets a `RoutingVias` rule (limits exactly the vias') at the lowest priority. No ids: no edit.
    public static func templateModeEdits(_ document: PcbDocument, vias ids: [String]) throws -> [PcbConstraintEdit] {
        guard !ids.isEmpty else { return [] }
        let stored = try read(document.source.container).values.flatMap(\.templates).filter { $0.kind == .via }
        func ticks(_ t: PadViaLibrary.Template, _ key: String) throws -> Int64 {
            guard let value = previewCoordinate(t["TEMPLATE.VIA." + key]) else {
                throw PcbConstraintEditError.refused("Via template \(t["TEMPLATE.TEMPLATENAME"] ?? "") has no readable \(key).")
            }
            return value
        }
        let sizes = try ids.map { id in
            guard let t = stored.first(where: { $0["TEMPLATE.TEMPLATEID"] == id }) else { throw PcbConstraintEditError.refused("The board stores no via template \(id).") }
            return (name: t["TEMPLATE.TEMPLATENAME"] ?? "", pads: try (0..<max(1, Int(t["TEMPLATE.VIA.STACKDATA.COUNT"] ?? "") ?? 1)).map { try ticks(t, "STACKDATA\($0).DIAMETER") },
                    hole: try ticks(t, "HOLESIZE"))
        }
        let file = try PcbRuleFile(document: document)
        let routing = file.rules.rules.filter { $0.kind.caseInsensitiveCompare("RoutingVias") == .orderedSame }
        func isAll(_ scope: String) -> Bool { scope.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("All") == .orderedSame }
        let rule = routing.filter { isAll($0.scope1) && isAll($0.scope2) }.min { ($0.priority ?? .max) < ($1.priority ?? .max) }
        var name = "RoutingVias", n = 1
        while rule == nil, file.rules.rules.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { n += 1; name = "RoutingVias_\(n)" }
        // Altium's stock rule keys (FabProfile's record form); the limits below overwrite the 50/28 mil placeholders.
        let base = rule.map { file.records[$0.index] } ?? Data(("|SELECTION=FALSE|LAYER=UNKNOWN|LOCKED=FALSE|POLYGONOUTLINE=FALSE|USERROUTED=TRUE|KEEPOUT=FALSE"
            + "|UNIONINDEX=0|RULEKIND=RoutingVias|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=\(name)|ENABLED=TRUE"
            + "|PRIORITY=1|COMMENT=|UNIQUEID=SWVIATPL|DEFINEDBYLOGICALDOCUMENT=FALSE|HOLEWIDTH=28mil|WIDTH=50mil|VIASTYLE=Through Hole"
            + "|MINHOLEWIDTH=28mil|MINWIDTH=50mil|MAXHOLEWIDTH=28mil|MAXWIDTH=50mil").utf8)
        var segments = base.split(separator: UInt8(ascii: "|"), omittingEmptySubsequences: false).dropFirst().map { Data($0) }
        func key(_ segment: Data) -> String { String(decoding: segment.prefix { $0 != UInt8(ascii: "=") }, as: UTF8.self).uppercased() }
        segments.removeAll { key($0) == "USEVIATEMPLATES" || key($0).hasPrefix("VIATEMPLATEGUID#") || key($0).hasPrefix("VIATEMPLATENAME#") }
        // A new rule's limits are exactly the vias' (its 50/28 mil placeholders are not widened).
        func value(_ k: String) -> Int64? {
            guard rule != nil else { return nil }
            return segments.first { key($0) == k }.flatMap { previewCoordinate(String(decoding: $0.drop { $0 != UInt8(ascii: "=") }.dropFirst(), as: UTF8.self)) }
        }
        let pads = sizes.flatMap(\.pads), holes = sizes.map(\.hole)
        let limits: [(String, Int64)] = [("WIDTH", sizes[0].pads[0]), ("HOLEWIDTH", sizes[0].hole),
                                         ("MINWIDTH", min(value("MINWIDTH") ?? .max, pads.min()!)), ("MAXWIDTH", max(value("MAXWIDTH") ?? 0, pads.max()!)),
                                         ("MINHOLEWIDTH", min(value("MINHOLEWIDTH") ?? .max, holes.min()!)), ("MAXHOLEWIDTH", max(value("MAXHOLEWIDTH") ?? 0, holes.max()!))]
        for (k, ticks) in limits where value(k) != ticks {
            let segment = Data("\(k)=\(Decimal(ticks) / 10_000)mil".utf8)
            if let i = segments.firstIndex(where: { key($0) == k }) { segments[i] = segment } else { segments.append(segment) }
        }
        var list = [Data("USEVIATEMPLATES=TRUE".utf8)] + ids.enumerated().map { Data("VIATEMPLATEGUID#\($0 + 1)=\($1)".utf8) }
        for (i, via) in sizes.enumerated() {
            guard let text = "VIATEMPLATENAME#\(i + 1)=\(via.name)".data(using: .windowsCP1252), !via.name.contains("|") else {
                throw PcbConstraintEditError.refused("Via template name \(via.name) cannot be written in a rule.")
            }
            list.append(text)
        }
        segments.insert(contentsOf: list, at: (segments.firstIndex { key($0) == "MAXWIDTH" } ?? segments.count - 1) + 1)
        let text = segments.reduce(into: Data()) { $0 += [UInt8(ascii: "|")]; $0 += $1 }
        let count = file.records.count
        guard let rule else {
            let added = PcbConstraintEdit.RuleRef(index: count, kind: "RoutingVias", name: name)
            return [.ruleImport(records: [text], removing: [])] + (routing.isEmpty ? [] : [.rulePriority(added, to: routing.count + 1)])
        }
        // The import puts the replacement first and appends it to the records; moving it back restores the old order.
        let moved = PcbConstraintEdit.RuleRef(index: count - 1, kind: rule.kind, name: rule.name), priority = rule.priority ?? 1
        return [.ruleImport(records: [text], removing: [.init(rule)])] + (priority > 1 ? [.rulePriority(moved, to: priority)] : [])
    }

    /// `.ruleImport` texts with their via-template keys resolved against the board's stored via templates (`stored`, read once,
    /// only when a text names one): each `VIATEMPLATEGUID#n` must be a stored via TEMPLATEID, else the one stored via whose
    /// TEMPLATENAME is its `VIATEMPLATENAME#n` (ignoring case), the GUID then rewritten to that TEMPLATEID. Refused: an
    /// unresolved template, a GUID without its NAME (or the reverse), numbering not dense from 1, `USEVIATEMPLATES=TRUE` without
    /// a list, template keys on a rule that is not RoutingVias.
    static func resolvingTemplates(_ texts: [Data], stored: () throws -> [PadViaLibrary.Template]) throws -> [Data] {
        var vias: [PadViaLibrary.Template]?
        return try texts.map { text in
            var guids: [String: String] = [:], names: [String: String] = [:], use = false, kind = "", rule = ""
            for (k, v) in PcbRules.orderedProperties(text, offset: 0) {
                let key = k.uppercased()
                switch key {
                case "USEVIATEMPLATES": use = use || v.trimmingCharacters(in: .whitespaces).uppercased() == "TRUE"
                case "RULEKIND": kind = v
                case "NAME": rule = v
                case _ where key.hasPrefix("VIATEMPLATEGUID#"): guids[String(key.dropFirst(16))] = v
                case _ where key.hasPrefix("VIATEMPLATENAME#"): names[String(key.dropFirst(16))] = v
                default: break
                }
            }
            guard use || !guids.isEmpty || !names.isEmpty else { return text }
            func refused(_ why: String) -> PcbConstraintEditError { .refused("Imported rule “\(rule)” \(why)") }
            guard kind.caseInsensitiveCompare("RoutingVias") == .orderedSame else { throw refused("uses via templates; only RoutingVias rules name via templates.") }
            guard !guids.isEmpty || !names.isEmpty else { throw refused("sets USEVIATEMPLATES=TRUE without a via template list.") }
            for n in Set(guids.keys).union(names.keys) where guids[n] == nil || names[n] == nil {
                throw refused("names the via template \(guids[n] ?? names[n]!) without its \(guids[n] == nil ? "VIATEMPLATEGUID" : "VIATEMPLATENAME")#\(n).")
            }
            let numbers = guids.keys.map { k in Int(k).flatMap { String($0) == k ? $0 : nil } }
            guard numbers.allSatisfy({ $0 != nil }), numbers.map({ $0! }).sorted() == Array(1...numbers.count) else {
                throw refused("numbers its via templates \(guids.keys.sorted().joined(separator: ", ")), not 1 to \(numbers.count).")
            }
            if vias == nil { vias = try stored().filter { $0.kind == .via } }
            var record = RuleRecord(prefix: Data(), text: text)
            for n in 1...numbers.count {
                let guid = guids[String(n)]!, name = names[String(n)]!
                if vias!.contains(where: { $0["TEMPLATE.TEMPLATEID"]?.caseInsensitiveCompare(guid) == .orderedSame }) { continue }
                let ids = Set(vias!.filter { $0["TEMPLATE.TEMPLATENAME"]?.caseInsensitiveCompare(name) == .orderedSame }.compactMap { $0["TEMPLATE.TEMPLATEID"] })
                guard ids.count == 1 else {
                    throw refused(ids.isEmpty ? "names the via template “\(name)” (\(guid)), which the board does not store."
                                              : "names the via template “\(name)” (\(guid)); the board stores \(ids.count) via templates of that name.")
                }
                try record.replace("VIATEMPLATEGUID#\(n)", with: Data(ids.first!.utf8))
            }
            return record.text
        }
    }
}
