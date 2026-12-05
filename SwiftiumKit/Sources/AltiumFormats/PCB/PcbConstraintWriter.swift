import Foundation
import SwiftiumModel

private typealias EditError = PcbConstraintEditError

/// One Rules6 record: `uint16le` kind ordinal, `propblock` header (24-bit length, flag 0), `|KEY=VALUE...` text
/// in Windows-1252 ending in one NUL. Edits replace value bytes in place, so key order, spelling and other values stay as read.
/// With `prefix` 0 it is a P-framed record (violation streams).
struct RuleRecord {
    var prefix: Data
    /// The payload without its final NUL.
    var text: Data

    init(_ record: Data, prefix p: Int = 2, in path: String = "Rules6") throws {
        let b = [UInt8](record)
        guard b.count >= p + 5, b[p + 3] == 0, Int(b[p]) | Int(b[p + 1]) << 8 | Int(b[p + 2]) << 16 == b.count - p - 4, b.last == 0,
              !b[p + 4..<b.count - 1].contains(0) else { throw EditError.refused("A \(path) record is not a NUL-terminated text propblock.") }
        prefix = Data(b[0..<p]); text = Data(b[p + 4..<b.count - 1])
    }

    /// A record from its payload text (a `.RUL` line), unchecked.
    init(prefix: Data, text: Data) { self.prefix = prefix; self.text = Data(text) }

    var data: Data {
        let n = text.count + 1
        return prefix + Data([UInt8(n & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n >> 16 & 0xFF), 0]) + text + Data([0])
    }

    /// Key text and value range of each property, in order.
    var fields: [(key: String, value: Range<Int>)] {
        text.withUnsafeBytes { raw in
            var result: [(String, Range<Int>)] = []
            forEachProperty(raw) { result.append((raw.string($0).uppercased(), $1)) }
            return result
        }
    }

    func string(_ range: Range<Int>) -> String { text.withUnsafeBytes { $0.string(range) } }

    /// The first value of `key`, as the decoder reads it.
    func value(_ key: String) -> String? { fields.first { $0.key == key.uppercased() }.map { string($0.value) } }

    /// The one value range of `key`; a repeated key or a Unicode twin (`%UTF8%`, `UNICODE__`) is refused.
    func range(of key: String) throws -> Range<Int>? {
        let k = key.uppercased(), all = fields
        guard !all.contains(where: { $0.key == "%UTF8%" + k || $0.key == "UNICODE__" + k }) else {
            throw EditError.refused("\(k) has a Unicode twin key; editing only the ANSI value is refused.")
        }
        let matches = all.filter { $0.key == k }
        guard matches.count <= 1 else { throw EditError.refused("\(k) appears more than once in the rule record.") }
        return matches.first?.value
    }

    mutating func replace(_ key: String, with bytes: Data) throws {
        guard let range = try range(of: key) else { throw EditError.refused("The rule record has no \(key.uppercased()) key.") }
        text.replaceSubrange(range, with: bytes)
        guard text.count < 0xFF_FFFF else { throw EditError.refused("The rule record would exceed the propblock size limit.") }
    }

}

/// The records of one Rules6/Data stream with the edits: priorities dense 1..n per kind, unique names, fresh
/// `UNIQUEID`s for new rules.
struct RulesEditor {
    var records: [RuleRecord]

    init(_ bytes: Data) throws {
        let bytes = Data(bytes)
        let cut = bytes.withUnsafeBytes { CutStream.walk($0, framing: .prefixedProps, expected: nil) }
        guard cut.misfit == nil else { throw EditError.refused("Rules6/Data does not cut into whole records.") }
        records = try cut.records.map { try RuleRecord(bytes[$0]) }
    }

    var data: Data { records.reduce(into: Data()) { $0 += $1.data } }

    mutating func apply(_ edit: PcbConstraintEdit) throws {
        switch edit {
        case .ruleValue(let ref, let key, let value):
            try setField(resolve(ref), kind: ref.kind, key: key, value: value)
        case .ruleClearance(let ref, let first, let second, let value):
            let i = try resolve(ref)
            _ = try Self.writable(ref.kind, "OBJECTCLEARANCES")
            guard let range = try records[i].range(of: "OBJECTCLEARANCES") else {
                throw EditError.refused("The \(ref.kind) rule has no OBJECTCLEARANCES key; adding keys is refused.")
            }
            let t = value.trimmingCharacters(in: .whitespaces)
            guard let ticks = t.lowercased().hasSuffix("mil") ? previewCoordinate(t) : Int64(t), ticks >= 0, Int32(exactly: ticks) != nil else {
                throw EditError.invalidValue(key: "OBJECTCLEARANCES", value: value, reason: "expected a non-negative length in mil or 1/10000 mil")
            }
            var matrix = PcbClearanceMatrix(records[i].string(range))
            guard matrix.set(first, second, ticks: ticks) else {
                throw EditError.refused("The \(ref.kind) rule saves no \(first)-\(second) clearance cell; adding cells is refused (the spec gives no position for them).")
            }
            records[i].text.replaceSubrange(range, with: try encoded(matrix.text, key: "OBJECTCLEARANCES"))
        case .ruleEnabled(let ref, let enabled):
            try records[resolve(ref)].replace("ENABLED", with: Data((enabled ? "TRUE" : "FALSE").utf8))
        case .ruleName(let ref, let name):
            let i = try resolve(ref)
            try refuseRoom(ref, "renamed")
            try records[i].replace("NAME", with: checkedName(name, except: i))
        case .ruleComment(let ref, let comment):
            try records[resolve(ref)].replace("COMMENT", with: encoded(comment, key: "COMMENT"))
        case .ruleScopes(let ref, let scope1, let scope2):
            let i = try resolve(ref)
            for (key, scope) in [("SCOPE1EXPRESSION", scope1), ("SCOPE2EXPRESSION", scope2)] {
                guard let scope else { continue }
                guard !scope.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw EditError.invalidValue(key: key, value: scope, reason: "a scope needs a query, such as All")
                }
                // Altium rejects what the parser rejects (B245); only scopes passed in the edit are checked.
                if let problem = PcbQuery.parse(scope).diagnostics.first {
                    throw EditError.invalidValue(key: key, value: scope, reason: problem.message)
                }
                try records[i].replace(key, with: encoded(scope, key: key))
            }
        case .ruleDuplicate(let ref, let name):
            let i = try resolve(ref)
            try refuseRoom(ref, "duplicated")
            if ref.kind.caseInsensitiveCompare("SilkToBoardRegionClearance") == .orderedSame {
                throw EditError.refused("There is no Silk To Board Region rule; Board Outline Clearance checks silk.")
            }
            let group = try priorities(ref.kind)
            var copy = records[i]
            try copy.replace("NAME", with: checkedName(name, except: nil))
            try copy.replace("PRIORITY", with: Data(String(group.count + 1).utf8))
            try copy.replace("UNIQUEID", with: Data(freshUniqueID().utf8))
            // A copy is not the schematic directive's rule; a design transfer must not claim it.
            if copy.value("DEFINEDBYLOGICALDOCUMENT")?.uppercased() == "TRUE" {
                try copy.replace("DEFINEDBYLOGICALDOCUMENT", with: Data("FALSE".utf8))
            }
            // ponytail: at the end of the stream; the spec documents no record order (by kind or otherwise) to place it by.
            records.append(copy)
        case .ruleDelete(let ref):
            let i = try resolve(ref)
            try refuseRoom(ref, "deleted")
            let group = try priorities(ref.kind), removed = group.first { $0.index == i }!.priority
            guard group.count > 1 else { throw EditError.refused("“\(ref.name)” is the only \(ref.kind) rule; the last rule of a kind is not deleted.") }
            records.remove(at: i)
            for (j, p) in group where p > removed { try setPriority(j > i ? j - 1 : j, p - 1) }
        case .rulePriority(let ref, let target):
            let i = try resolve(ref)
            let group = try priorities(ref.kind), from = group.first { $0.index == i }!.priority
            guard (1...group.count).contains(target) else {
                throw EditError.invalidValue(key: "PRIORITY", value: String(target), reason: "\(ref.kind) priorities run 1 to \(group.count)")
            }
            for (j, p) in group {
                if j == i { try setPriority(j, target) }
                else if target < from, (target..<from).contains(p) { try setPriority(j, p + 1) }
                else if target > from, (from + 1...target).contains(p) { try setPriority(j, p - 1) }
            }
        case .ruleImport(let texts, let removing):
            try importRules(texts, removing: removing)
        default: throw EditError.refused("Layer stack and impedance edits are written to Board6, not Rules6.")
        }
    }

    /// `.ruleImport` on a copy, kept only when every check passes. The board's rules of a touched kind must have priorities
    /// exactly 1..n, as for every priority edit.
    private mutating func importRules(_ texts: [Data], removing: [PcbConstraintEdit.RuleRef]) throws {
        var drop = Set<Int>()
        for ref in removing {
            try refuseRoom(ref, "replaced")
            guard drop.insert(try resolve(ref)).inserted else { throw EditError.refused("Rule “\(ref.name)” is removed twice.") }
        }
        var added: [RuleRecord] = []
        for (n, text) in texts.enumerated() {
            var record = RuleRecord(prefix: Data(), text: text)
            // The `.RUL` line check (one |KEY=VALUE line, RULEKIND and NAME, no RECORD key), then a single RULEKIND.
            do { try PcbRuleFile.check(text, at: "Imported rule \(n + 1)") } catch LibraryError.malformed(let why) { throw EditError.refused(why) }
            guard try record.range(of: "RULEKIND") != nil else { throw EditError.refused("Imported rule \(n + 1) has no RULEKIND key.") }
            let kind = record.value("RULEKIND") ?? "", name = record.value("NAME") ?? ""
            guard record.text.count < 0xFF_FFFF else { throw EditError.refused("Imported rule “\(name)” is not one line of record text.") }
            guard let schema = PcbRuleSchema.kind(kind) else {
                throw EditError.refused("Imported rule “\(name)” has the unknown kind “\(kind)”, whose record prefix is not documented.")
            }
            guard kind.caseInsensitiveCompare("RoomDefinition") != .orderedSame else {
                throw EditError.refused("Imported rule “\(name)” is a RoomDefinition; rooms are board geometry and are not imported.")
            }
            for key in ["NAME", "PRIORITY", "UNIQUEID"] {
                guard try record.range(of: key) != nil else { throw EditError.refused("Imported rule “\(name)” has no \(key) key.") }
            }
            guard !name.isEmpty else { throw EditError.invalidValue(key: "NAME", value: name, reason: "an imported rule needs a name") }
            // ponytail: the decoded stack exposes no sub-stack ids to check a GUID against; compare them when it does.
            if PcbRules.orderedProperties(text, offset: 0).contains(where: { k, _ in
                let key = k.uppercased()
                return key.wholeMatch(of: /SUBSTACK\d+/) != nil || key.contains("_{")
            }) { throw EditError.refused("Imported rule “\(name)” holds sub-stack values; rules with sub-stack values are not imported.") }
            // Via template keys were resolved against the board's templates by `PcbDocument.applying` (`PcbViaTemplates.resolvingTemplates`).
            for key in ["SCOPE1EXPRESSION", "SCOPE2EXPRESSION"] {
                // ponytail: a blank scope is kept (unary kinds may save one); Altium's handling of it is unobserved.
                guard try record.range(of: key) != nil, let scope = record.value(key), !scope.trimmingCharacters(in: .whitespaces).isEmpty,
                      let problem = PcbQuery.parse(scope).diagnostics.first else { continue }
                throw EditError.invalidValue(key: key, value: scope, reason: "rule “\(name)”: \(problem.message)")
            }
            // Not the schematic directive's rule, as for a duplicate.
            if record.value("DEFINEDBYLOGICALDOCUMENT")?.uppercased() == "TRUE" {
                try record.replace("DEFINEDBYLOGICALDOCUMENT", with: Data("FALSE".utf8))
            }
            record.prefix = Data([UInt8(schema.ordinal & 0xFF), UInt8(schema.ordinal >> 8 & 0xFF)])
            added.append(record)
        }
        let touched = Set((added.compactMap { $0.value("RULEKIND") } + removing.map(\.kind)).map { $0.lowercased() })
        var kept: [String: [Int]] = [:]
        for kind in touched { kept[kind] = try priorities(kind).sorted { $0.priority < $1.priority }.map(\.index).filter { !drop.contains($0) } }
        let remaining = records.indices.filter { !drop.contains($0) }
        let moved = Dictionary(uniqueKeysWithValues: remaining.enumerated().map { ($1, $0) })
        var next = self
        next.records = remaining.map { records[$0] }
        var names = Set(next.records.compactMap { $0.value("NAME")?.lowercased() })
        for var record in added {
            let name = record.value("NAME")!
            guard names.insert(name.lowercased()).inserted else {
                throw EditError.invalidValue(key: "NAME", value: name, reason: "another resulting rule has this name (names are unique, ignoring case)")
            }
            // A uid8 is 8 upper-case ASCII letters; anything else, or a taken id, is replaced.
            let id = record.value("UNIQUEID")!
            if id.utf8.count != 8 || !id.utf8.allSatisfy({ (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) })
                || next.records.contains(where: { $0.value("UNIQUEID") == id }) {
                try record.replace("UNIQUEID", with: Data(next.freshUniqueID().utf8))
            }
            next.records.append(record)
        }
        for kind in touched {
            let imported = added.indices.filter { added[$0].value("RULEKIND")!.lowercased() == kind }.map { remaining.count + $0 }
            for (p, i) in (imported + kept[kind]!.map { moved[$0]! }).enumerated()
            where next.records[i].value("PRIORITY").flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) != p + 1 {
                try next.setPriority(i, p + 1)
            }
        }
        self = next
    }

    /// Sets the `IMPEDANCEPROFILEVALUE` copy of a profile's target in every rule linked to it; a copy that is not
    /// the old target is refused.
    mutating func retarget(profile id: String, from old: Double, to value: String) throws {
        for i in records.indices where records[i].value("IMPEDANCEPROFILEID").map(impedanceID) == impedanceID(id) {
            guard let saved = records[i].value("IMPEDANCEPROFILEVALUE") else { continue }
            let name = records[i].value("NAME") ?? ""
            guard Double(saved.trimmingCharacters(in: .whitespaces)) == old else {
                throw EditError.refused("Rule “\(name)” saves the impedance target \(saved), not the profile's \(old).")
            }
            // The cached copy follows the profile; it is not a field the rule dialog edits.
            try setValue(i, kind: records[i].value("RULEKIND") ?? "", key: "IMPEDANCEPROFILEVALUE", value: value, checked: false)
        }
    }

    /// The name of a rule that takes its widths and gaps from the profile (`IMPEDANCEPROFILEDRIVEN=TRUE`).
    func drivenRule(profile id: String) -> String? {
        records.first {
            $0.value("IMPEDANCEPROFILEID").map(impedanceID) == impedanceID(id) && impedanceBool($0.value("IMPEDANCEPROFILEDRIVEN")) == true
        }.map { $0.value("NAME") ?? "" }
    }

    /// The name of a rule whose scope quotes a text that resolves to `layer` the way the query evaluator resolves layer names
    /// (`Board.layer(named:)`: `OnLayer('MidLayer1')` for `Mid-Layer 1`). Any quoted text counts, a net or class named like the
    /// layer too: a conservative guard.
    func ruleNaming(_ layer: PcbLayer, in board: Board) -> String? {
        records.first { r in
            ["SCOPE1EXPRESSION", "SCOPE2EXPRESSION"].contains { key in
                (r.value(key) ?? "").matches(of: /'([^']*)'/).contains { board.layer(named: String($0.1)) == layer }
            }
        }.map { $0.value("NAME") ?? "" }
    }

    /// The name of a rule whose scope quotes `layer` (`OnLayer('Top Layer')`), ignoring case.
    func ruleNaming(layer: String) -> String? {
        records.first { r in
            ["SCOPE1EXPRESSION", "SCOPE2EXPRESSION"].contains { r.value($0)?.range(of: "'\(layer)'", options: .caseInsensitive) != nil }
        }.map { $0.value("NAME") ?? "" }
    }

    private func resolve(_ ref: PcbConstraintEdit.RuleRef) throws -> Int {
        guard records.indices.contains(ref.index), records[ref.index].value("RULEKIND") == ref.kind,
              records[ref.index].value("NAME") == ref.name,
              ref.uniqueID == nil || records[ref.index].value("UNIQUEID") == ref.uniqueID else { throw EditError.staleRule(ref) }
        return ref.index
    }

    /// Rooms are also named by `WithinRoom(...)` scopes and the Rooms6 storage, which these edits do not update.
    private func refuseRoom(_ ref: PcbConstraintEdit.RuleRef, _ verb: String) throws {
        if ref.kind.caseInsensitiveCompare("RoomDefinition") == .orderedSame {
            throw EditError.refused("RoomDefinition rules cannot be \(verb): rooms are referenced by name elsewhere in the board.")
        }
    }

    /// Record index and priority of every rule of `kind`, refused unless they are exactly 1..n.
    private func priorities(_ kind: String) throws -> [(index: Int, priority: Int)] {
        let group = records.indices.filter { records[$0].value("RULEKIND")?.caseInsensitiveCompare(kind) == .orderedSame }
            .map { ($0, records[$0].value("PRIORITY").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }) }
        guard group.allSatisfy({ $0.1 != nil }), group.map({ $0.1! }).sorted() == Array(1..<group.count + 1) else {
            throw EditError.refused("\(kind) priorities are not exactly 1 to \(group.count); priority edits are refused.")
        }
        return group.map { ($0.0, $0.1!) }
    }

    private mutating func setPriority(_ index: Int, _ priority: Int) throws {
        try records[index].replace("PRIORITY", with: Data(String(priority).utf8))
    }

    private func checkedName(_ name: String, except index: Int?) throws -> Data {
        guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespaces) else {
            throw EditError.invalidValue(key: "NAME", value: name, reason: "a rule name must be non-empty without leading or trailing spaces")
        }
        if let other = records.indices.first(where: { $0 != index && records[$0].value("NAME")?.caseInsensitiveCompare(name) == .orderedSame }) {
            throw EditError.invalidValue(key: "NAME", value: name, reason: "rule \(other) already has this name (names are unique, ignoring case)")
        }
        return try encoded(name, key: "NAME")
    }

    private func freshUniqueID() -> String {
        let taken = Set(records.compactMap { $0.value("UNIQUEID")?.uppercased() })
        while true {
            let id = String((0..<8).map { _ in "ABCDEFGHIJKLMNOPQRSTUVWXYZ".randomElement()! })
            if !taken.contains(id) { return id }
        }
    }

    /// The schema field an edit of `key` writes, refused unless `PcbRuleSchema` marks it editable; a per-object
    /// key (`VIA.CONNECTSTYLE`) takes the choices, sign and bounds of its plain field.
    static func writable(_ kind: String, _ key: String) throws -> PcbRuleSchema.Field {
        guard let schema = PcbRuleSchema.kind(kind), !schema.fields.isEmpty else {
            throw EditError.refused("\(kind) rules have no documented fields; the record is preserved as saved.")
        }
        let fields = schema.fields(matching: key)
        guard let first = fields.first else { throw EditError.refused("\(key) is not a documented \(kind) field; it is preserved as saved.") }
        guard let field = fields.first(where: \.editable) else {
            throw EditError.refused("\(first.label) (\(key)) is read-only (\(first.confidence.rawValue))\(first.note.isEmpty ? "" : ": " + first.note)")
        }
        guard field.control == .perLayer, let prefix = ["THPAD.", "SMDPAD.", "VIA.", "PAD."].first(where: key.hasPrefix) else { return field }
        return schema.fields(matching: String(key.dropFirst(prefix.count))).first ?? field
    }

    /// Per-layer suffixes of the global Width and DiffPairsRouting keys (DiffPairsRouting globals are gaps).
    private static let layerSuffix: [String: [String: String]] = [
        "Width": ["MINLIMIT": "_MINWIDTH", "PREFEREDWIDTH": "_PREFWIDTH", "MAXLIMIT": "_MAXWIDTH"],
        "DiffPairsRouting": ["MINLIMIT": "_MINGAP", "MOSTFREQGAP": "_PREFGAP", "MAXLIMIT": "_MAXGAP"],
    ]

    /// A field edit: a key family (`<CU>_MINWIDTH`) writes every saved key of it, twin keys of one field (`GAP` and
    /// `GENERICCLEARANCE`) every saved twin, refused when they disagree; any other key is written alone. A global
    /// width or gap of a rule that saves per-layer values of it is refused: the corpus layer values differ from the global
    /// one, so writing the global alone would leave them stale and writing them all would erase them silently.
    private mutating func setField(_ i: Int, kind: String, key: String, value: String) throws {
        let k = key.uppercased(), saved = records[i].fields.map(\.key)
        let field = PcbRuleSchema.kind(kind)?.fields.first { $0.editable && $0.keys.contains { $0.uppercased() == k } }
        var keys = [k]
        if let suffix = Self.layerSuffix[kind]?[k],
           let layer = saved.first(where: { PcbRuleSchema.matches("<CU>" + suffix, $0) || PcbRuleSchema.matches("<CU>_{guid}" + suffix, $0) }) {
            throw EditError.refused("This rule has per-layer values (\(layer)); edit the layer values or set all layers (<CU>\(suffix)) instead of \(k).")
        }
        if PcbRuleSchema.isTemplate(k) {
            guard field != nil else { throw EditError.refused("\(k) is not a key family of an editable \(kind) field.") }
            keys = saved.filter { PcbRuleSchema.matches(k, $0) }
            guard !keys.isEmpty else { throw EditError.refused("The \(kind) rule saves no \(k) key; missing layer keys are not added.") }
        } else if let field, field.keys.count > 1, field.control != .perLayer {
            keys = field.keys.filter(saved.contains)
            let values = keys.map { records[i].value($0).flatMap { previewCoordinate($0.trimmingCharacters(in: .whitespaces)) } }
            guard !values.contains(nil), Set(values).count <= 1 else {
                throw EditError.refused("\(field.label) is read-only: \(keys.joined(separator: " and ")) save different values.")
            }
            if keys.isEmpty { keys = [k] }
        }
        for k in keys { try setValue(i, kind: kind, key: k, value: value) }
    }

    /// Replaces a present value in place. A key the record lacks is refused: the spec orders only the common keys (4), so an
    /// added kind key has no documented position. `checked` false skips the schema (a cached copy the writer maintains).
    private mutating func setValue(_ i: Int, kind: String, key: String, value: String, checked: Bool = true) throws {
        let k = key.uppercased()
        switch k {
        case "NAME", "ENABLED", "PRIORITY", "COMMENT", "SCOPE1EXPRESSION", "SCOPE2EXPRESSION":
            throw EditError.refused("\(k) is changed by its own rule edit, not as a value.")
        case "RULEKIND", "UNIQUEID": throw EditError.refused("\(k) is not editable.")
        default: break
        }
        guard let range = try records[i].range(of: k) else {
            throw EditError.refused("The \(kind) rule has no \(k) key; adding keys is refused (the spec gives no position for them).")
        }
        let original = records[i].string(range), type = PcbRules.valueType(kind, key: k, value: original)
        let field = try checked ? Self.writable(kind, k) : nil
        if checked, ["Width", "DiffPairsRouting"].contains(kind), impedanceBool(records[i].value("IMPEDANCEPROFILEDRIVEN")) == true,
           ["PREFEREDWIDTH", "MOSTFREQGAP"].contains(k) || k.hasSuffix("_PREFWIDTH") || k.hasSuffix("_PREFGAP") {
            throw EditError.refused("\(k) is computed from the rule's impedance profile; preferred values of a profile-driven rule are read-only.")
        }
        var input = value
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let choices = field?.choices, !choices.isEmpty {
            // The saved spelling is accepted back even when it is an unlisted one, so an inverse edit restores it.
            guard let match = choices.first(where: { $0.value.caseInsensitiveCompare(trimmed) == .orderedSame })?.value
                    ?? (original.trimmingCharacters(in: .whitespaces) == trimmed ? trimmed : nil) else {
                throw EditError.invalidValue(key: k, value: value, reason: "expected \(choices.map(\.value).joined(separator: ", ")) (the documented values)")
            }
            input = original.trimmingCharacters(in: .whitespaces) == match ? original : match
        } else if type == .text {
            throw EditError.refused("\(k) of a \(kind) rule is text without documented choices; it is not edited.")
        }
        records[i].text.replaceSubrange(range, with: try Self.native(input, type: type, original: original, key: k))
        // Documented bounds hold for an edited value (a saved value outside them may be written back unchanged).
        if let field, let written = records[i].value(k), written != original {
            let t = written.trimmingCharacters(in: .whitespaces)
            let number = type == .length ? previewCoordinate(t).map { Double($0) / 10_000 } : type == .rawLength ? Double(t) : Double(t)
            if let number, field.minimum.map({ field.minimumExclusive ? number <= $0 : number < $0 }) == true || field.maximum.map({ number > $0 }) == true {
                throw EditError.invalidValue(key: k, value: value, reason: "\(field.label) must be \(field.range)")
            }
        }
        if type == .length || type == .rawLength {
            func ticks(_ text: String?) -> Int64? {
                let t = text?.trimmingCharacters(in: .whitespaces)
                return type == .rawLength ? t.flatMap { Int64($0) } : previewCoordinate(t)
            }
            if let new = ticks(records[i].value(k)), new < 0, (ticks(original) ?? 0) >= 0, field?.signed != true {
                throw EditError.invalidValue(key: k, value: value, reason: "\(k) of a \(kind) rule is not documented as negative")
            }
        }
        try checkLimits(i, kind: kind, key: k, input: value)
    }

    /// Limits ordered min ≤ preferred ≤ max: per-layer `<CU>_MIN…`, `_PREF…`, `_MAX…` sets by suffix, others by the
    /// schema's groups.
    private static func limits(_ kind: String, _ key: String) -> [String] {
        for set in [["_MINWIDTH", "_PREFWIDTH", "_MAXWIDTH"], ["_MINGAP", "_PREFGAP", "_MAXGAP"]] {
            if let suffix = set.first(where: key.hasSuffix) { return set.map { key.dropLast(suffix.count) + $0 } }
        }
        return PcbRuleSchema.kind(kind)?.groups.first { $0.contains(key) } ?? []
    }

    /// Refuses an edited limit on the wrong side of another saved limit of its set.
    private func checkLimits(_ i: Int, kind: String, key: String, input: String) throws {
        let set = Self.limits(kind, key)
        func number(_ k: String) -> Double? {
            guard let text = records[i].value(k)?.trimmingCharacters(in: .whitespaces) else { return nil }
            return text.lowercased().hasSuffix("mil") ? previewCoordinate(text).map(Double.init) : Double(text)
        }
        // A via hole fits its land: each hole size at most the diameter of the same rank.
        let pair = kind == "RoutingVias" ? [("MINHOLEWIDTH", "MINWIDTH"), ("HOLEWIDTH", "WIDTH"), ("MAXHOLEWIDTH", "MAXWIDTH")].first { $0.0 == key || $0.1 == key } : nil
        if let pair, case let (hole, land) = pair, let h = number(hole), let l = number(land), h > l {
            throw EditError.invalidValue(key: key, value: input, reason: "the via hole \(hole) would exceed the diameter \(land) (\(records[i].value(hole)!) > \(records[i].value(land)!))")
        }
        guard let at = set.firstIndex(of: key), let value = number(key) else { return }
        for (j, other) in set.enumerated() where j != at {
            guard let limit = number(other), j < at ? limit > value : limit < value else { continue }
            throw EditError.invalidValue(key: key, value: input, reason: "\(other) is \(records[i].value(other)!) (\(set.joined(separator: " ≤ ")))")
        }
    }

    /// `value` written as its field type: `coord-text` lengths (at most 4 decimals), `TRUE`/`FALSE`, integers, reals with at
    /// least the saved decimals. A value equal to the saved one keeps the saved text.
    static func native(_ value: String, type: PcbRules.ValueType, original: String?, key: String) throws -> Data {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        let lead = original.map { String($0.prefix { $0 == " " }) } ?? ""
        func invalid(_ reason: String) -> EditError { .invalidValue(key: key, value: value, reason: reason) }
        func keep(_ same: Bool, _ text: @autoclosure () -> String) throws -> Data {
            try encoded(same ? original! : text(), key: key)
        }
        switch type {
        case .text: return try encoded(value, key: key)
        case .bool:
            guard ["TRUE", "FALSE"].contains(trimmed.uppercased()) else { throw invalid("expected TRUE or FALSE") }
            return try keep(original?.trimmingCharacters(in: .whitespaces).uppercased() == trimmed.uppercased(), trimmed.uppercased())
        case .length:
            let number = trimmed.lowercased().hasSuffix("mil") ? String(trimmed.dropLast(3)) : trimmed
            guard number.range(of: #"^[+-]?([0-9]+(\.[0-9]{0,4})?|\.[0-9]{1,4})$"#, options: .regularExpression) != nil,
                  let ticks = previewCoordinate(number), Int32(exactly: ticks) != nil else {
                throw invalid("expected a length in mil with at most 4 decimals")
            }
            return try keep(original.flatMap(previewCoordinate) == ticks, coordinateText(ticks))
        case .rawLength:
            guard let n = Int32(trimmed) else { throw invalid("expected an integer in 1/10000 mil") }
            return try keep(original.flatMap { Int32($0.trimmingCharacters(in: .whitespaces)) } == n, lead + String(n))
        case .integer:
            guard let n = Int(trimmed) else { throw invalid("expected an integer") }
            return try keep(original.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } == n, lead + String(n))
        case .real:
            guard let v = Double(trimmed), v.isFinite, trimmed.allSatisfy({ "+-.0123456789eE".contains($0) }) else { throw invalid("expected a number") }
            guard let original else { return try encoded(trimmed, key: key) }
            if Double(original.trimmingCharacters(in: .whitespaces)) == v { return try encoded(original, key: key) }
            let text: String?
            if original.contains(where: { $0 == "E" || $0 == "e" }) {
                text = PropertyLexeme(original)?.double(v)
            } else {
                let decimals = { (s: String) in s.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first?.count ?? 0 }
                text = lead + String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), max(decimals(original), decimals(trimmed)), v)
            }
            guard let text, Double(text.trimmingCharacters(in: .whitespaces)) == v else { throw invalid("the saved number format cannot hold this value exactly") }
            return try encoded(text, key: key)
        }
    }
}

/// Windows-1252 bytes of a value; `|`, NUL, CR and LF would break the record grammar.
func encoded(_ value: String, key: String) throws -> Data {
    guard !value.unicodeScalars.contains(where: { "|\0\r\n".unicodeScalars.contains($0) }) else {
        throw EditError.invalidValue(key: key, value: value, reason: "the text cannot contain |, NUL or line breaks")
    }
    guard let bytes = value.data(using: .windowsCP1252) else {
        throw EditError.invalidValue(key: key, value: value, reason: "the text is not representable in Windows-1252")
    }
    return bytes
}

extension PcbDocument {
    /// Rules, plane rules and mask rules decoded from the Rules6 bytes with `constraintStreams` applied.
    func decodedConstraints() -> (rules: PcbRules, plane: [PCBPlaneRule], mask: [PCBMaskRule]) {
        guard let stream = source.stream("Rules6/Data") else { return (originalBoard.rules, originalBoard.planeRules, originalBoard.maskRules) }
        let bytes = Data(constraintStreams[stream.path] ?? stream.bytes)
        let walked = bytes.withUnsafeBytes { CutStream.walk($0, framing: .prefixedProps, expected: nil) }
        let cut = CutStream(path: stream.path, framing: .prefixedProps, bytes: bytes, head: 0..<0, records: walked.records,
                            problems: [], headerCount: walked.records.count)
        let source = Source(index: 0, stream: cut)
        return (PcbRules(cut: PcbRecordCut(streams: [cut], of: self.source.container)), PcbImport.planeRules(source), PcbImport.maskRules(source))
    }

    /// The `WaivedViolations` and `T<Kind>Violation` Data and Header streams after deleting the Rules6 records
    /// at `deleted`, each position naming the state after the deletes before it: `RULEINDEX` is the 0-based Rules6 position,
    /// so a record naming a deleted rule is dropped and one above it moves down. Only `RULEINDEX` value bytes change; nil: the
    /// source bytes. Refused when a stream does not cut cleanly, its Header differs from its records or a record has no single
    /// readable `RULEINDEX`.
    func renumberedViolations(after deleted: [Int]) throws -> [String: Data?] {
        var result: [String: Data?] = [:]
        // A `WaivedViolations` stream Waive created (drc-final W2): renumbered as one opened empty.
        let created = source.stream(Self.waiverData) == nil && constraintStreams[Self.waiverData] != nil
            ? [CutStream(path: Self.waiverData, framing: .props, bytes: Data(), head: 0..<0, records: [], problems: [], headerCount: 0)] : []
        for stream in source.streams + created {
            let parts = stream.path.lowercased().split(separator: "/")
            guard parts.count == 2, parts[1] == "data", stream.framing == .props,
                  parts[0] == "waivedviolations" || parts[0].hasPrefix("t") && parts[0].contains("viola") else { continue }
            let header = source.stream(String(stream.path.dropLast(4)) + "Header") ?? (source.stream(stream.path) == nil
                ? CutStream(path: "WaivedViolations/Header", framing: .single, bytes: Data(), head: 0..<0, records: [], problems: [], headerCount: nil) : nil)
            guard stream.problems.isEmpty, header == nil || stream.headerCount == stream.records.count else {
                throw EditError.refused("\(stream.path) does not cut cleanly or its Header count differs from its records; its rule indices cannot be renumbered.")
            }
            let bytes = Data(constraintStreams[stream.path] ?? stream.bytes)
            let walked = bytes.withUnsafeBytes { CutStream.walk($0, framing: .props, expected: nil) }
            var data = Data(), count = 0
            for range in walked.records {
                var record = try RuleRecord(bytes[range], prefix: 0, in: stream.path)
                let keys = record.fields.filter { $0.key.hasSuffix("RULEINDEX") }
                guard keys.count == 1, keys[0].key == "RULEINDEX", case let text = record.string(keys[0].value),
                      var index = Int(text.trimmingCharacters(in: .whitespaces)) else {
                    throw EditError.refused("A \(stream.path) record has no single readable RULEINDEX; its rule index cannot be renumbered.")
                }
                var kept = true
                let old = index
                for d in deleted where kept { if index == d { kept = false } else if index > d { index -= 1 } }
                guard kept else { continue }
                if index != old { record.text.replaceSubrange(keys[0].value, with: Data((String(text.prefix { $0 == " " }) + String(index)).utf8)) }
                data += record.data
                count += 1
            }
            result[stream.path] = data == stream.bytes ? nil : data
            if let header {
                result[header.path] = count == stream.records.count ? nil : Data((0..<4).map { UInt8(truncatingIfNeeded: count >> (8 * $0)) })
            }
        }
        return result
    }

    /// The waivers decoded from the `WaivedViolations` bytes with `constraintStreams` applied (a stream Waive created included).
    func decodedWaivers() -> [PCBWaivedViolation] {
        let path = source.stream(Self.waiverData)?.path ?? Self.waiverData
        guard let bytes = constraintStreams[path] ?? source.stream(path)?.bytes else { return [] }
        return Self.decodedWaivers(Data(bytes), path: path)
    }
}

// MARK: Board6 layer stack and impedance profiles

/// A non-negative decimal as typed (`3.48`, `.5`), without sign or exponent.
func plainDecimal(_ text: String) -> Decimal? {
    let t = text.trimmingCharacters(in: .whitespaces)
    guard t.range(of: #"^([0-9]+(\.[0-9]*)?|\.[0-9]+)$"#, options: .regularExpression) != nil else { return nil }
    return Decimal(string: t, locale: Locale(identifier: "en_US_POSIX"))
}

func isWhole(_ value: Decimal) -> Bool {
    var v = value, rounded = Decimal()
    NSDecimalRound(&rounded, &v, 0, .plain)
    return rounded == value
}

/// `value` with the decimals of the saved `original` (`3.480`, `50.000000`); nil when they cannot hold it exactly.
func fixedText(_ value: Decimal, like original: String) -> String? {
    let t = original.trimmingCharacters(in: .whitespaces)
    guard plainDecimal(t) != nil else { return nil }
    let decimals = t.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first?.count ?? 0
    var v = value, rounded = Decimal()
    NSDecimalRound(&rounded, &v, decimals, .plain)
    guard rounded == value else { return nil }
    let parts = rounded.description.split(separator: ".", omittingEmptySubsequences: false)
    let fraction = parts.count > 1 ? String(parts[1]) : ""
    return String(original.prefix { $0 == " " }) + parts[0] + (decimals == 0 ? "" : "." + fraction.padding(toLength: decimals, withPad: "0", startingAt: 0))
}

/// A length with its unit as Board6 and the stack XML save it (`1.4mil`, `0.035mm`, `35um`, `0m`).
struct StackLength {
    static let millimetres: [String: Decimal] = ["mil": Decimal(string: "0.0254")!, "mm": 1, "um": Decimal(string: "0.001")!, "m": 1000]
    var number: Decimal, unit: String, ticks: Int64

    init?(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard let unit = ["mil", "mm", "um", "m"].first(where: { t.hasSuffix($0) }), let number = plainDecimal(String(t.dropLast(unit.count))),
              let ticks = impedanceLength(t) else { return nil }
        (self.number, self.unit, self.ticks) = (number, unit, ticks)
    }

    /// This length in the unit of the saved `original`: exact for mm, um and m, the 4-decimal tick form for mil; `original`
    /// itself when the value is the same.
    func text(like original: String) -> String? {
        guard let saved = StackLength(original) else { return nil }
        let number = saved.unit == unit ? self.number
            : saved.unit == "mil" ? Decimal(ticks) / 10000 : self.number * Self.millimetres[unit]! / Self.millimetres[saved.unit]!
        return number == saved.number ? original : "\(number)\(saved.unit)"
    }
}

/// The Board6 record (one `propblock`, text ending in one NUL) with the layer stack and impedance profile edits
/// of `PcbConstraintEdit`. An edited field is written to every representation that holds it: legacy
/// `LAYER<n>` (`DIEL*` of the copper layer above a dielectric), `TOP*`/`BOTTOM*` (solder masks), `LAYER_V8_<i>` (same GUID),
/// `V9_STACK_LAYER<i>_`, `V9_CACHE_LAYER<i>_` (same `LAYERID`) and the `V9_STACKCUSTOMDATA` XML, after checking
/// that they all hold the same value. Values are replaced in place, a section's CR staying glued to its value, so key order,
/// solver results (`CALC_IMPEDANCE`, `ElectricParameters`, ...) and every other byte stay as read.
struct BoardStackEditor {
    /// What an edit needs checked or written outside Board6, in Rules6.
    enum FollowUp {
        /// Rules6 `IMPEDANCEPROFILEVALUE` copies a profile's target.
        case retarget(profile: String, from: Double, to: String)
        /// Profile-driven rules copy per-layer widths and gaps by a rule that is not known: such edits are refused.
        case undriven(profile: String)
        /// Rule queries name layers (`OnLayer('Top Layer')`): a rename of a quoted layer is refused.
        case unreferenced(layer: String)
        /// A removed layer must hold no primitive and no rule scope may name it; `saved`: it is in the opened file's stack, so
        /// pads may save lands for it.
        case removed(layer: UInt32, name: String, saved: Bool)
        /// A removed profile: no rule may take its widths from it.
        case unprofiled(profile: String)
    }

    typealias Layer = PcbLayerStack.Layer
    private enum Field: Equatable { case name, thickness, material, dielectricConstant, lossTangent, type }
    /// The writes of one edit: Board6 keys and XML value ranges with their new text.
    struct Plan { var flat: [(key: String, value: String)] = [], xml: [(range: Range<Int>, value: String)] = [] }

    /// The record payload without its final NUL.
    var text: Data
    /// Value ranges by upper-cased key, in file order.
    var index: [String: [Range<Int>]] = [:]
    var xml: StackXML?
    /// Decoded from the rows (`decodeRows`): value edits never change rows, ids or order (a type edit updates its row's kind);
    /// adding or removing a layer decodes them again.
    var stack: PcbLayerStack
    var v8Rows: [(row: Int, guid: String, layerID: String)] = [], cacheRows: [(row: Int, layerID: String)] = []
    var traceRows: [(row: Int, fields: [String: String])] = []
    /// Updated by adding or removing a profile.
    var hasV9Profiles: Bool
    /// The source `V9_STACKCUSTOMDATA` and its XML: an edit undone restores the saved text, not a re-compressed copy.
    let sourceXML: (value: String, xml: Data)?
    /// The board's layers by V7 id and name; those outside the stack are names a rename must not take.
    let boardLayers: [(layer: UInt32, name: String)]
    var otherNames: [String] { let ids = Set(stack.layers.compactMap(\.layerID)); return boardLayers.filter { !ids.contains($0.layer) }.map(\.name) }
    /// The source Board6 payload, its values by upper-cased key and the source stack XML: an edit back to a saved value writes
    /// the saved text (`1.37795mil`, `3.80`), and renaming back to the source name is always allowed, so an undo restores the
    /// source bytes.
    let sourceText: Data, sourceFlat: [String: String], sourceStack: StackXML?

    init(record: Data, source: Data, boardLayers: [(layer: UInt32, name: String)]) throws {
        text = try Self.payload(record)
        let p = previewProperties(text, offset: 0)
        stack = PcbLayerStack(properties: p)
        guard stack.source == "V9_STACK_LAYER" else {
            throw EditError.refused("Only boards with V9 layer stack rows have an editable layer stack.")
        }
        let substacks = max(PcbLayerStack.rows(p, prefix: "V9_SUBSTACK", separator: "_").count,
                            PcbLayerStack.rows(p, prefix: "LAYERSUBSTACK_V8_", separator: "").count)
        guard substacks <= 1 else { throw EditError.refused("The board has \(substacks) substacks (rigid-flex); their layer stacks are not editable.") }
        hasV9Profiles = !PcbLayerStack.rows(p, prefix: "V9_IMPEDANCEPROFILE", separator: "_").isEmpty
        self.boardLayers = boardLayers
        sourceText = try Self.payload(source)
        sourceFlat = previewProperties(sourceText, offset: 0)
        sourceXML = sourceFlat["V9_STACKCUSTOMDATA"].flatMap { v in PcbLayerStack.customXML(v).map { (v, $0) } }
        sourceStack = sourceXML.flatMap { try? StackXML($0.xml) }
        decodeRows(p)
        reindex()
        try readXML()
    }

    /// The stack and the V8, cache and trace impedance rows decoded from `p`, the payload's properties.
    mutating func decodeRows(_ p: [String: String]) {
        stack = PcbLayerStack(properties: p)
        v8Rows = PcbLayerStack.rows(p, prefix: "LAYER_V8_", separator: "").map { ($0.0, impedanceID($0.1["ID"] ?? ""), $0.1["LAYERID"] ?? "") }
        cacheRows = PcbLayerStack.rows(p, prefix: "V9_CACHE_LAYER", separator: "_").map { ($0.0, $0.1["LAYERID"] ?? "") }
        traceRows = PcbLayerStack.rows(p, prefix: "V9_TRACEIMPEDANCE", separator: "_")
    }

    /// Header, text and NUL.
    var record: Data {
        let n = text.count + 1
        return Data([UInt8(n & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n >> 16 & 0xFF), 0]) + text + Data([0])
    }

    private static func payload(_ record: Data) throws -> Data {
        let b = [UInt8](record)
        guard b.count >= 5, b[3] == 0, Int(b[0]) | Int(b[1]) << 8 | Int(b[2]) << 16 == b.count - 4, b.last == 0,
              !b[4..<b.count - 1].contains(0) else { throw EditError.refused("Board6/Data is not one NUL-terminated text propblock.") }
        return Data(b[4..<b.count - 1])
    }

    mutating func reindex() {
        var index: [String: [Range<Int>]] = [:]
        text.withUnsafeBytes { raw in forEachProperty(raw) { index[raw.string($0).uppercased(), default: []].append($1) } }
        self.index = index
    }

    mutating func readXML() throws {
        xml = nil
        guard let value = value("V9_STACKCUSTOMDATA") else { return }
        guard !value.contains(where: \.isWhitespace), let data = PcbLayerStack.customXML(value) else {
            throw EditError.refused("V9_STACKCUSTOMDATA is not base64 of zlib data.")
        }
        let parsed = try StackXML(data)
        guard parsed.children(parsed.only(nil, "StackupDocument", "Stackup", "Stacks"), "Stack").count == 1 else {
            throw EditError.refused("The layer stack XML does not hold exactly one stack.")
        }
        xml = parsed
    }

    func value(_ key: String) -> String? { index[key]?.first.map { r in text.withUnsafeBytes { $0.string(r) } } }

    /// The source text of `key` when `same` holds for it, else `text`.
    func restored(_ key: String, _ text: String, same: (String) -> Bool) -> String {
        sourceFlat[key].map { same($0) ? $0 : text } ?? text
    }

    /// The source XML text of `element`'s `attribute` (nil: its content) when `same` holds for it, else `text`. Edits change
    /// values only, so element indices are the source's.
    private func restoredXML(_ element: Int, _ attribute: String?, _ text: String, same: (String) -> Bool) -> String {
        guard let source = sourceStack, source.elements.count == xml?.elements.count,
              let range = attribute.map({ source.elements[element].attributes[$0] }) ?? source.elements[element].content else { return text }
        return same(source.text(range)) ? source.text(range) : text
    }

    /// The one value range of `key`; a repeated key or a `UNICODE__` twin is refused.
    func range(of key: String) throws -> Range<Int>? {
        guard index["UNICODE__" + key] == nil else { throw EditError.refused("\(key) has a UNICODE__ twin key in Board6; it is not edited.") }
        guard let all = index[key] else { return nil }
        guard all.count == 1 else { throw EditError.refused("\(key) appears more than once in Board6.") }
        return all[0]
    }

    /// The saved value of `key`, which must be there once.
    func saved(_ key: String) throws -> String {
        guard let range = try range(of: key) else { throw EditError.refused("Board6 has no \(key) for this field.") }
        return text.withUnsafeBytes { $0.string(range) }
    }

    /// Writes `plan`: the XML patched, checked by reading it back and deflated again, then every Board6 value with its
    /// `%UTF8%` twin.
    mutating func commit(_ plan: Plan) throws {
        var flat = plan.flat
        if !plan.xml.isEmpty, let xml {
            let patches = plan.xml.sorted { $0.range.lowerBound < $1.range.lowerBound }
            var bytes = xml.bytes, spans: [Range<Int>] = [], shift = 0
            for (range, value) in patches {
                let new = xml.escaped(value, at: range)
                spans.append(range.lowerBound + shift..<range.lowerBound + shift + new.count)
                shift += new.count - range.count
            }
            for (range, value) in patches.reversed() { bytes.replaceSubrange(range, with: xml.escaped(value, at: range)) }
            let data = Data(bytes)
            let compressed = try? libraryDeflate(data)
            let value = data == sourceXML?.xml ? sourceXML!.value : compressed?.base64EncodedString()
            let read = try StackXML(data)
            let ranges = Set(read.elements.flatMap { Array($0.attributes.values) + ($0.content.map { [$0] } ?? []) })
            guard let value, Set(spans).count == spans.count, spans.allSatisfy(ranges.contains),
                  PcbLayerStack.enrichImpedance([], xml: value, layerIDs: [:]).issues.isEmpty else {
                throw EditError.refused("The edited layer stack XML does not read back.")
            }
            flat.append(("V9_STACKCUSTOMDATA", value))
        }
        var writes: [(range: Range<Int>, bytes: Data)] = []
        for (key, value) in flat {
            guard let range = try range(of: key) else { throw EditError.refused("Board6 has no \(key) for this field.") }
            writes.append((range, try encoded(value, key: key)))
            if let twin = try self.range(of: "%UTF8%" + key) { writes.append((twin, Data(value.utf8))) }
        }
        guard Set(writes.map(\.range.lowerBound)).count == writes.count else { throw EditError.refused("An edit writes one Board6 value twice.") }
        for (range, bytes) in writes.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) { text.replaceSubrange(range, with: bytes) }
        guard text.count + 1 < 0xFF_FFFF else { throw EditError.refused("Board6 would exceed the propblock size limit.") }
        reindex()
        try readXML()
    }

    mutating func apply(_ edit: PcbConstraintEdit) throws -> [FollowUp] {
        if case .stackSymmetric(let on) = edit { try setSymmetric(on); return [] }
        let wasSymmetric = PcbLayerStack(properties: previewProperties(text, offset: 0)).asymmetry() == nil
        let followUps = try applyEdit(edit)
        try keepSymmetry(wasSymmetric: wasSymmetric)
        return followUps
    }

    private mutating func applyEdit(_ edit: PcbConstraintEdit) throws -> [FollowUp] {
        switch edit {
        case .layerName(let ref, let value): try layer(ref, .name, value)
        case .layerThickness(let ref, let value): try layer(ref, .thickness, value)
        case .layerMaterial(let ref, let value): try layer(ref, .material, value)
        case .layerDielectricConstant(let ref, let value): try layer(ref, .dielectricConstant, value)
        case .layerLossTangent(let ref, let value): try layer(ref, .lossTangent, value)
        case .copperWeight(let ref, let value): try weight(ref, value)
        case .layerType(let ref, let kind): try layer(ref, .type, Self.typeCode(kind))
        case .profileTarget(let ref, let value): try profile(ref, tolerance: false, value)
        case .profileTolerance(let ref, let value): try profile(ref, tolerance: true, value)
        case .traceWidth(let ref, let layer, let value): try trace(ref, layer, gap: false, value)
        case .traceGap(let ref, let layer, let value): try trace(ref, layer, gap: true, value)
        case .profileEnabled(let ref, let layer, let on): try enable(ref, layer, on)
        case .addImpedanceProfile(let differential, let target, let tolerance, let lines):
            try addProfile(differential: differential, target: target, tolerance: tolerance, lines: lines)
        case .removeImpedanceProfile(let ref): try removeProfile(ref)
        case .addLayer(let ref, let below, let plane, let name): try addLayer(ref, below: below, plane: plane, name: name)
        case .removeLayer(let ref): try removeLayer(ref)
        case .moveLayer(let ref, let up): try moveLayer(ref, up: up)
        default: throw EditError.refused("Rule edits are written to Rules6, not Board6.")
        }
    }

    // MARK: Layers

    func resolve(_ ref: PcbConstraintEdit.LayerRef) throws -> (position: Int, layer: Layer) {
        let found = stack.layers.indices.filter { stack.layers[$0].guid.map(impedanceID) == impedanceID(ref.guid) }
        guard found.count <= 1 else { throw EditError.refused("Two stack rows share the GUID \(ref.guid).") }
        guard let i = found.first, stack.layers[i].layerID == ref.layerID, value("V9_STACK_LAYER\(stack.layers[i].row)_NAME") == ref.name else {
            throw EditError.staleLayer(ref)
        }
        var layer = stack.layers[i]
        layer.name = ref.name
        return (i, layer)
    }

    /// The legacy V6 id 1...82 of a stack row.
    func legacy(_ layer: Layer) throws -> Int {
        guard let id = layer.layerID, let n = (1...82).first(where: { PcbLayer(legacy: UInt8($0)).rawValue == id }) else {
            throw EditError.refused("\(layer.name) has no legacy layer id.")
        }
        return n
    }

    /// The legacy key of `field` of the row at `position`: `LAYER<n>` of copper and surface layers, `TOP*`/`BOTTOM*` of the
    /// solder masks, `LAYER<n>DIEL*` of the copper layer above a dielectric that is alone between two copper layers.
    private func legacyKey(_ field: Field, _ position: Int) throws -> String? {
        let layer = stack.layers[position]
        switch layer.kind {
        case .signal, .plane:
            guard field == .name || field == .thickness else { return nil }
            return "LAYER\(try legacy(layer))" + (field == .name ? "NAME" : "COPTHICK")
        case .overlay, .paste:
            guard field == .name else { return nil }
            return "LAYER\(try legacy(layer))NAME"
        case .solderMask:
            let side = layer.layerID == 0x0103_000A ? "TOP" : "BOTTOM"
            switch field {
            case .name: return "LAYER\(try legacy(layer))NAME"
            case .thickness: return side + "HEIGHT"
            case .material: return side + "MATERIAL"
            case .dielectricConstant: return side + "CONST"
            case .lossTangent, .type: return nil
            }
        case .core, .prepreg, .dielectric:
            guard field != .name, field != .lossTangent else { return nil }
            let copper = stack.layers.indices.filter { stack.layers[$0].kind.isCopper }
            guard let above = copper.last(where: { $0 < position }), let below = copper.first(where: { $0 > position }) else {
                throw EditError.refused("\(layer.name) is not between two copper layers; it has no legacy LAYER<n>DIEL* keys.")
            }
            guard stack.layers[above + 1..<below].count(where: { [.core, .prepreg, .dielectric].contains($0.kind) }) == 1 else {
                throw EditError.refused("\(layer.name) shares the gap between two copper layers with another dielectric; the legacy LAYER<n>DIEL* keys hold one.")
            }
            let n = try legacy(stack.layers[above])
            return ["LAYER\(n)DIELHEIGHT", "LAYER\(n)DIELMATERIAL", "LAYER\(n)DIELCONST", "LAYER\(n)DIELTYPE"][[Field.thickness, .material, .dielectricConstant, .type].firstIndex(of: field)!]
        case .other: return nil
        }
    }

    /// Every Board6 key that holds `field` of the row at `position`, V9 first; each must be present.
    private func keys(_ field: Field, _ position: Int) throws -> [String] {
        let layer = stack.layers[position]
        let suffix = switch field {
        case .name: "NAME"
        case .thickness: layer.kind.isCopper ? "COPTHICK" : "DIELHEIGHT"
        case .material: "DIELMATERIAL"
        case .dielectricConstant: "DIELCONST"
        case .lossTangent: "DIELLOSSTANGENT"
        case .type: "DIELTYPE"
        }
        var keys = ["V9_STACK_LAYER\(layer.row)_\(suffix)"], overrides = ["V9_STACK_LAYER\(layer.row)_{"]
        let guid = impedanceID(layer.guid ?? ""), id = layer.layerID.map(String.init) ?? ""
        if !v8Rows.isEmpty {
            let rows = v8Rows.filter { $0.guid == guid }
            guard rows.count == 1, rows[0].layerID.trimmingCharacters(in: .whitespaces) == id else {
                throw EditError.refused("\(layer.name) has \(rows.isEmpty ? "no" : "no single") matching LAYER_V8_ row.")
            }
            keys.append("LAYER_V8_\(rows[0].row)\(suffix)"); overrides.append("LAYER_V8_\(rows[0].row)_{")
        }
        if !cacheRows.isEmpty {
            let rows = cacheRows.filter { $0.layerID.trimmingCharacters(in: .whitespaces) == id }
            guard rows.count == 1 else { throw EditError.refused("\(layer.name) has \(rows.isEmpty ? "no" : "more than one") V9_CACHE_LAYER row.") }
            keys.append("V9_CACHE_LAYER\(rows[0].row)_\(suffix)")
        }
        if let key = try legacyKey(field, position) { keys.append(key) }
        if let key = index.keys.first(where: { k in k.hasSuffix(suffix) && overrides.contains { k.hasPrefix($0) } }) {
            throw EditError.refused("\(key) overrides this field per substack; such rows are not edited.")
        }
        return keys
    }

    /// The XML `Layer` of a stack row; nil without stack XML.
    private func xmlLayer(_ layer: Layer) throws -> Int? {
        guard let xml else { return nil }
        let found = xml.children(xml.only(nil, "StackupDocument", "Stackup", "Stacks", "Stack", "Layers"), "Layer")
            .filter { xml.attribute($0, "Id").map(impedanceID) == impedanceID(layer.guid ?? "") }
        guard found.count == 1 else { throw EditError.refused("The layer stack XML has \(found.isEmpty ? "no" : "more than one") layer \(layer.name).") }
        return found[0]
    }

    /// The text range of the `Property` named `name` of an XML layer.
    private func xmlProperty(_ element: Int, _ name: String, of layer: Layer) throws -> (element: Int, range: Range<Int>) {
        let xml = xml!
        let found = xml.only(element, "Properties").map { xml.children($0, "Property").filter { xml.attribute($0, "Name") == name } } ?? []
        guard found.count == 1, let range = xml.elements[found[0]].content else {
            throw EditError.refused("The layer stack XML has \(found.count > 1 ? "more than one" : "no") \(name) of \(layer.name).")
        }
        return (found[0], range)
    }

    private func disagree(_ where: String, _ saved: String, _ expected: String) -> EditError {
        .refused("\(`where`) is “\(saved)”, not “\(expected)”: the saved representations of this field disagree.")
    }

    private mutating func layer(_ ref: PcbConstraintEdit.LayerRef, _ field: Field, _ input: String) throws -> [FollowUp] {
        let (position, layer) = try resolve(ref)
        let dielectric: Set<PcbLayerStack.Kind> = [.core, .prepreg, .dielectric, .solderMask]
        switch field {
        case .name: break
        case .thickness where layer.kind.isCopper || dielectric.contains(layer.kind): break
        // One `where` per pattern: a `where` after a pattern list binds only to the last pattern.
        case .material where dielectric.contains(layer.kind), .dielectricConstant where dielectric.contains(layer.kind),
             .lossTangent where dielectric.contains(layer.kind): break
        case .type where Self.dielectricTypes.contains(layer.kind): break
        default: throw EditError.refused("\(layer.name) (\(layer.kind.rawValue)) has no editable \(field).")
        }
        let keys = try keys(field, position), element = try xmlLayer(layer)
        let current = try saved(keys[0])
        var plan = Plan(), follow: [FollowUp] = []
        switch field {
        case .name, .material:
            let key = field == .name ? "NAME" : "DIELMATERIAL"
            let new = try Self.checkedText(input, key: key)
            for k in keys.dropFirst() where try saved(k) != current { throw disagree(k, try saved(k), current) }
            var xmlRange: Range<Int>?
            if let element, let xml {
                if field == .name {
                    xmlRange = xml.elements[element].attributes["Name"]
                    guard let r = xmlRange else { throw EditError.refused("The layer stack XML layer \(layer.name) has no Name.") }
                    if xml.text(r) != current { throw disagree("XML Layer@Name", xml.text(r), current) }
                } else {
                    let property = try xmlProperty(element, "Material", of: layer)
                    if xml.elements[property.element].attributes["Type"].map(xml.text) == "EntityReference" {
                        throw EditError.refused("\(layer.name) uses the library material \(xml.text(property.range)); library materials are not editable.")
                    }
                    let properties = xml.only(element, "Properties").map { xml.children($0, "Property") } ?? []
                    if properties.contains(where: { xml.attribute($0, "Name")?.hasPrefix("Material.") == true }) {
                        throw EditError.refused("\(layer.name) saves library material details (Material.*) that a new material would leave stale.")
                    }
                    if xml.text(property.range) != current { throw disagree("XML Material", xml.text(property.range), current) }
                    xmlRange = property.range
                }
            }
            guard new != current else { return [] }
            if field == .name {
                // Layers outside the stack may already share the source name; going back to it stays allowed.
                let taken = stack.layers.indices.filter { $0 != position }.compactMap { value("V9_STACK_LAYER\(stack.layers[$0].row)_NAME") }
                    + (new == sourceFlat["V9_STACK_LAYER\(layer.row)_NAME"] ? [] : otherNames)
                if let other = taken.first(where: { $0.caseInsensitiveCompare(new) == .orderedSame }) {
                    throw EditError.invalidValue(key: key, value: input, reason: "the layer “\(other)” already has this name (names are unique, ignoring case)")
                }
            }
            if field == .name { follow = [.unreferenced(layer: current)] }
            plan.flat = keys.map { ($0, new) }
            if let xmlRange { plan.xml = [(xmlRange, new)] }
        case .thickness:
            guard let length = StackLength(input), length.ticks > 0, length.ticks <= Int64(Int32.max) else {
                throw EditError.invalidValue(key: keys[0], value: input, reason: "expected a positive length with its unit (mil, mm, um or m)")
            }
            guard current.lowercased().hasSuffix("mil"), let ticks = previewCoordinate(current) else { throw EditError.refused("\(keys[0]) is not a length in mil.") }
            for k in keys.dropFirst() {
                let v = try saved(k)
                guard v.lowercased().hasSuffix("mil"), previewCoordinate(v) == ticks else { throw disagree(k, v, current) }
            }
            guard length.ticks != ticks else { return [] }
            plan.flat = keys.map { k in (k, restored(k, coordinateText(length.ticks)) { $0.lowercased().hasSuffix("mil") && previewCoordinate($0) == length.ticks }) }
            if let element, let xml {
                let property = try xmlProperty(element, "Thickness", of: layer), saved = xml.text(property.range)
                guard StackLength(saved)?.ticks == ticks, let new = length.text(like: saved) else { throw disagree("XML Thickness", saved, current) }
                plan.xml = [(property.range, restoredXML(property.element, nil, new) { StackLength($0)?.ticks == length.ticks })]
            }
        case .dielectricConstant, .lossTangent:
            guard let value = plainDecimal(input), field == .lossTangent ? value < 1 : value >= 1 else {
                throw EditError.invalidValue(key: keys[0], value: input, reason: field == .lossTangent ? "expected a number from 0 to below 1" : "expected a number of at least 1")
            }
            guard let old = plainDecimal(current) else { throw EditError.refused("\(keys[0]) is not a decimal number.") }
            for k in keys.dropFirst() where try plainDecimal(saved(k)) != old { throw disagree(k, try saved(k), current) }
            for k in keys where try saved(k) != fixedText(old, like: saved(k)) { throw EditError.refused("\(k) is not a plain decimal.") }
            if value != old {
                plan.flat = try keys.map { k in
                    guard let text = fixedText(value, like: try saved(k)) else {
                        throw EditError.invalidValue(key: k, value: input, reason: "the saved format holds \(current.split(separator: ".").dropFirst().first?.count ?? 0) decimals")
                    }
                    return (k, restored(k, text) { plainDecimal($0) == value })
                }
            }
            if let element, let xml {
                let property = try xmlProperty(element, field == .lossTangent ? "LossTangent" : "DielectricConstant", of: layer)
                let saved = xml.text(property.range)
                guard plainDecimal(saved) == old else { throw disagree("XML \(field == .lossTangent ? "LossTangent" : "DielectricConstant")", saved, current) }
                if value != old {
                    plan.xml = [(property.range, restoredXML(property.element, nil, "\(value)") { plainDecimal($0) == value })]
                }
            }
        case .type:
            let old = Self.dielectricTypes.firstIndex(of: layer.kind)!, new = Int(input)!
            // The decoder reads a missing or other DIELTYPE (4, film) as a generic dielectric.
            guard current == String(old) else { throw EditError.refused("\(keys[0]) is “\(current)”, not a core (1), prepreg (2) or dielectric (0) type.") }
            for k in keys.dropFirst() where try saved(k) != current { throw disagree(k, try saved(k), current) }
            // Rows that save the type GUID too (`...TYPEID`); none in sampled Board6 rows.
            let typeKeys = keys.filter { !$0.hasPrefix("LAYER") || $0.hasPrefix("LAYER_V8_") }.map { String($0.dropLast("DIELTYPE".count)) + "TYPEID" }.filter { index[$0] != nil }
            for k in typeKeys where try impedanceID(saved(k)) != Self.dielectricTypeIDs[old] { throw disagree(k, try saved(k), Self.dielectricTypeIDs[old]) }
            var xmlRange: Range<Int>?
            if let element, let xml {
                guard let range = xml.elements[element].attributes["TypeId"] else { throw EditError.refused("The layer stack XML layer \(layer.name) has no TypeId.") }
                if impedanceID(xml.text(range)) != Self.dielectricTypeIDs[old] { throw disagree("XML Layer@TypeId", xml.text(range), Self.dielectricTypeIDs[old]) }
                // A library material is an entry of one kind (a core or a prepreg); sampled rows of the three kinds differ in nothing else.
                let properties = xml.only(element, "Properties").map { xml.children($0, "Property") } ?? []
                if properties.contains(where: { xml.attribute($0, "Name")?.hasPrefix("Material.") == true || xml.attribute($0, "Type") == "EntityReference" }) {
                    throw EditError.refused("\(layer.name) uses a library material, saved for a \(layer.kind.rawValue.lowercased()); its type is not changed.")
                }
                xmlRange = range
            }
            guard new != old else { return [] }
            let id = Self.dielectricTypeIDs[new]
            func like(_ saved: String) -> String {
                let t = saved.trimmingCharacters(in: .whitespaces), g = t.contains(where: \.isUppercase) ? id.uppercased() : id
                return t.hasPrefix("{") ? "{\(g)}" : g
            }
            plan.flat = try keys.map { ($0, input) } + typeKeys.map { k in (k, restored(k, like(try saved(k))) { impedanceID($0) == id }) }
            if let xmlRange, let element, let xml {
                plan.xml = [(xmlRange, restoredXML(element, "TypeId", like(xml.text(xmlRange))) { impedanceID($0) == id })]
            }
        }
        try commit(plan)
        if field == .type { stack.layers[position].kind = Self.dielectricTypes[Int(input)!] }
        return follow
    }

    /// The kinds by `DIELTYPE` code and their XML `TypeId`.
    private static let dielectricTypes: [PcbLayerStack.Kind] = [.dielectric, .core, .prepreg]
    private static let dielectricTypeIDs = ["92b02d5e-8d69-48a8-880e-ac4b77db099d", "136c62ef-1fa6-4897-ae71-7e797b632b92", "1a79611a-039d-4d40-a204-53c26c50f8b5"]

    private static func typeCode(_ kind: PcbLayerStack.Kind) throws -> String {
        guard PcbConstraintEdit.dielectricKinds.contains(kind), let code = dielectricTypes.firstIndex(of: kind) else {
            throw EditError.invalidValue(key: "DIELTYPE", value: kind.rawValue, reason: "a dielectric row is a core, a prepreg or a dielectric")
        }
        return String(code)
    }

    /// Printable ASCII text for a name or material: the encoding of non-ASCII text in the stack XML is not known.
    static func checkedText(_ value: String, key: String) throws -> String {
        guard !value.isEmpty, value == value.trimmingCharacters(in: .whitespaces), value.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }),
              !value.contains("|") else {
            throw EditError.invalidValue(key: key, value: value, reason: "expected printable ASCII text without | or leading and trailing spaces")
        }
        return value
    }

    private mutating func weight(_ ref: PcbConstraintEdit.LayerRef, _ input: String) throws -> [FollowUp] {
        let (_, layer) = try resolve(ref)
        guard layer.kind.isCopper else { throw EditError.refused("\(layer.name) is not a copper layer; only copper has a weight.") }
        guard let element = try xmlLayer(layer), let xml else {
            throw EditError.refused("Copper weight is saved only in the layer stack XML (V9_STACKCUSTOMDATA), which this board has not.")
        }
        let property = try xmlProperty(element, "Weight", of: layer), saved = xml.text(property.range)
        func mass(_ text: String) -> (number: Decimal, unit: String)? {
            let t = text.trimmingCharacters(in: .whitespaces).lowercased()
            guard let unit = ["oz", "g"].first(where: { t.hasSuffix($0) && !t.hasSuffix("mg") }), let n = plainDecimal(String(t.dropLast(unit.count))) else { return nil }
            return (n, unit)
        }
        guard let old = mass(saved) else { throw EditError.refused("The saved weight \(saved) of \(layer.name) is not in g or oz.") }
        guard let new = mass(input), new.number > 0 else { throw EditError.invalidValue(key: "Weight", value: input, reason: "expected a positive weight in oz or g") }
        var number = new.number
        if new.unit != old.unit {
            // The corpus saves 0.5, 1 and 2 oz as 14.17476g, 28.34952g and 56.69905g (5 decimals); other weights, or grams saved
            // with other decimals (28.35g), have no known rounding.
            guard new.unit == "oz" else { throw EditError.invalidValue(key: "Weight", value: input, reason: "this layer saves its weight in oz") }
            guard [Decimal(string: "0.5")!, 1, 2].contains(new.number),
                  saved.trimmingCharacters(in: .whitespaces).range(of: #"^[0-9]+\.[0-9]{5}g$"#, options: .regularExpression) != nil else {
                throw EditError.invalidValue(key: "Weight", value: input, reason: "this layer saves grams; only 0.5, 1 and 2 oz convert as saved files show (or type grams)")
            }
            var grams = new.number * Decimal(string: "28.349523125")!
            NSDecimalRound(&number, &grams, 5, .plain)
        }
        guard number != old.number else { return [] }
        let text = restoredXML(property.element, nil, "\(number)\(old.unit)") { mass($0).map { $0.number == number && $0.unit == old.unit } ?? false }
        try commit(Plan(xml: [(property.range, text)]))
        return []
    }

    // MARK: Impedance profiles

    func resolve(_ ref: PcbConstraintEdit.ProfileRef) throws -> (row: Int, id: String) {
        guard hasV9Profiles else { throw EditError.refused("The board has no V9 impedance profiles; V8-only profiles are not editable.") }
        let prefix = "V9_IMPEDANCEPROFILE\(ref.index)_"
        guard let id = value(prefix + "ID"), impedanceID(id) == impedanceID(ref.id), (value(prefix + "NAME") ?? "") == ref.name else {
            throw EditError.staleProfile(ref)
        }
        return (ref.index, id)
    }

    func xmlProfile(_ id: String) throws -> Int? {
        guard let xml else { return nil }
        let found = xml.children(xml.only(nil, "StackupDocument", "Stackup", "ImpedanceProfiles"), "ImpedanceProfile")
            .filter { xml.attribute($0, "Id").map(impedanceID) == impedanceID(id) }
        guard found.count == 1 else { throw EditError.refused("The layer stack XML has \(found.isEmpty ? "no" : "more than one") impedance profile \(id).") }
        return found[0]
    }

    /// A number with a unit suffix (`50ohm`, `10%`).
    private func xmlNumber(_ element: Int, _ attribute: String, unit: String) throws -> (range: Range<Int>, number: Decimal) {
        let xml = xml!
        guard let range = xml.elements[element].attributes[attribute] else { throw EditError.refused("The layer stack XML has no \(attribute) here.") }
        let text = xml.text(range)
        guard text.hasSuffix(unit), let n = plainDecimal(String(text.dropLast(unit.count))) else {
            throw EditError.refused("The XML \(attribute) “\(text)” is not a number in \(unit).")
        }
        return (range, n)
    }

    private mutating func profile(_ ref: PcbConstraintEdit.ProfileRef, tolerance: Bool, _ input: String) throws -> [FollowUp] {
        let (row, id) = try resolve(ref), prefix = "V9_IMPEDANCEPROFILE\(row)_"
        let key = prefix + (tolerance ? "IMPEDANCE_TOLERANCE" : "IMPEDANCE"), current = try saved(key)
        guard let old = plainDecimal(current) else { throw EditError.refused("\(key) is not a decimal number.") }
        guard let number = plainDecimal(input), tolerance ? number <= 100 : number > 0 && isWhole(number) else {
            throw EditError.invalidValue(key: key, value: input, reason: tolerance ? "expected a percentage from 0 to 100"
                                         : "expected a whole number of ohm (profiles are named by it, such as S50)")
        }
        guard let flatText = fixedText(number, like: current) else {
            throw EditError.invalidValue(key: key, value: input, reason: "the saved format cannot hold this value exactly")
        }
        var plan = Plan(flat: [(key, restored(key, flatText) { plainDecimal($0) == number })])
        let element = try xmlProfile(id)
        if let element {
            let attribute = tolerance ? "Tolerance" : "Impedance", unit = tolerance ? "%" : "ohm"
            let saved = try xmlNumber(element, attribute, unit: unit), text = xml!.text(saved.range)
            guard saved.number == old else { throw disagree("XML \(attribute)", text, current) }
            plan.xml = [(saved.range, restoredXML(element, attribute, "\(number)\(unit)") { $0.hasSuffix(unit) && plainDecimal(String($0.dropLast(unit.count))) == number })]
        }
        guard number != old else { return [] }
        if tolerance {
            try commit(plan)
            return []
        }
        // The automatic name is the type letters and the whole target (`S50`, `D100`, `SC50`); DISPLAY_NAME adds ` (NAME)`.
        guard isWhole(old) else { throw EditError.refused("The saved target \(current) is not a whole number; its automatic name is not known.") }
        let name = value(prefix + "NAME") ?? "", display = try saved(prefix + "DISPLAY_NAME"), oldWhole = "\(old)"
        let auto = name.isEmpty ? display : display.hasSuffix(" (\(name))") ? String(display.dropLast(name.count + 3)) : ""
        let letters = auto.hasSuffix(oldWhole) ? String(auto.dropLast(oldWhole.count)) : ""
        guard !letters.isEmpty, letters.allSatisfy({ $0.isASCII && $0.isUppercase }) else {
            throw EditError.refused("The profile display name “\(display)” is not its automatic name for \(oldWhole) ohm; it is not renamed.")
        }
        let newAuto = letters + "\(number)"
        plan.flat.append((prefix + "DISPLAY_NAME", name.isEmpty ? newAuto : "\(newAuto) (\(name))"))
        if let element, let xml {
            guard let range = xml.elements[element].attributes["AutoName"], xml.text(range) == auto else {
                throw EditError.refused("The XML profile AutoName is not “\(auto)”.")
            }
            plan.xml.append((range, newAuto))
        }
        try commit(plan)
        return [.retarget(profile: id, from: NSDecimalNumber(decimal: old).doubleValue, to: flatText)]
    }

    private mutating func trace(_ ref: PcbConstraintEdit.ProfileRef, _ layerRef: PcbConstraintEdit.LayerRef, gap: Bool, _ input: String) throws -> [FollowUp] {
        let (row, id) = try resolve(ref), (_, layer) = try resolve(layerRef)
        guard layer.kind.isCopper, let layerID = layer.layerID else { throw EditError.refused("\(layer.name) is not a copper layer.") }
        if gap, impedanceBool(value("V9_IMPEDANCEPROFILE\(row)_ISDIFFPAIR")) != true {
            throw EditError.refused("The profile is not differential; it has no pair gap.")
        }
        let lines = traceRows.filter {
            $0.fields["PROFILE_ID"].map(impedanceID) == impedanceID(id) && $0.fields["LAYER_V7ID"]?.trimmingCharacters(in: .whitespaces) == String(layerID)
        }
        guard lines.count == 1, let line = lines.first else {
            throw EditError.refused("The profile has \(lines.isEmpty ? "no" : "more than one") saved solution on \(layer.name).")
        }
        let prefix = "V9_TRACEIMPEDANCE\(line.row)_", key = prefix + (gap ? "DIFF_PAIR_GAP" : "TRACE_WIDTH"), current = try saved(key)
        guard let length = StackLength(input), length.ticks > 0, length.ticks <= Int64(Int32.max) else {
            throw EditError.invalidValue(key: key, value: input, reason: "expected a positive length with its unit (mil, mm, um or m)")
        }
        guard current.lowercased().hasSuffix("mil"), let ticks = previewCoordinate(current) else { throw EditError.refused("\(key) is not a length in mil.") }
        for (bound, below) in [(gap ? "DIFF_PAIR_MINGAP" : "TRACE_MINWIDTH", true), (gap ? "DIFF_PAIR_MAXGAP" : "TRACE_MAXWIDTH", false)] {
            guard let limit = value(prefix + bound).flatMap(previewCoordinate) else { continue }
            if below ? length.ticks < limit : length.ticks > limit {
                throw EditError.invalidValue(key: key, value: input, reason: "the profile saves \(bound) \(value(prefix + bound)!)")
            }
        }
        guard length.ticks != ticks else { return [] }
        var plan = Plan(flat: [(key, restored(key, coordinateText(length.ticks)) { $0.lowercased().hasSuffix("mil") && previewCoordinate($0) == length.ticks })])
        if let profile = try xmlProfile(id), let xml {
            let substack = impedanceID(line.fields["SUBSTACK_ID"] ?? xml.only(nil, "StackupDocument", "Stackup", "Stacks", "Stack").flatMap { xml.attribute($0, "Id") } ?? "")
            let found = xml.children(xml.only(profile, "TransmissionLines"), "TransmissionLine").filter {
                xml.attribute($0, "LayerId").map(impedanceID) == impedanceID(layer.guid ?? "") && xml.attribute($0, "StackId").map(impedanceID) == substack
            }
            guard found.count == 1 else { throw EditError.refused("The layer stack XML has \(found.isEmpty ? "no" : "more than one") transmission line of the profile on \(layer.name).") }
            let attribute = gap ? "TraceGap" : "TraceWidth"
            guard let range = xml.elements[found[0]].attributes[attribute] else { throw EditError.refused("The XML transmission line has no \(attribute).") }
            let saved = xml.text(range)
            guard StackLength(saved)?.ticks == ticks, let new = length.text(like: saved) else { throw disagree("XML \(attribute)", saved, current) }
            plan.xml = [(range, restoredXML(found[0], attribute, new) { StackLength($0)?.ticks == length.ticks })]
        }
        try commit(plan)
        return [.undriven(profile: id)]
    }

    /// Sets `ENABLED` of the profile's V9 lines (every line, or the one on `layerRef`) in the saved spelling; nothing else in V9.
    /// The stack XML lists only enabled lines: a disabled line's `TransmissionLine` is removed, an enabled one
    /// added back, as the opened file saved it when it had it (disable then enable returns the source bytes), else built from
    /// the V9 line as `PcbDocument.transmissionLine` writes one.
    private mutating func enable(_ ref: PcbConstraintEdit.ProfileRef, _ layerRef: PcbConstraintEdit.LayerRef?, _ on: Bool) throws -> [FollowUp] {
        let (_, id) = try resolve(ref)
        var lines = traceRows.filter { $0.fields["PROFILE_ID"].map(impedanceID) == impedanceID(id) }
        if let layerRef {
            let (_, layer) = try resolve(layerRef)
            guard layer.kind.isCopper, let layerID = layer.layerID else { throw EditError.refused("\(layer.name) is not a copper layer.") }
            lines = lines.filter { $0.fields["LAYER_V7ID"]?.trimmingCharacters(in: .whitespaces) == String(layerID) }
            guard lines.count == 1 else { throw EditError.refused("The profile has \(lines.isEmpty ? "no" : "more than one") saved line on \(layer.name).") }
        }
        guard !lines.isEmpty else { throw EditError.refused("The profile has no saved line.") }
        var plan = Plan(), changed: [(row: Int, fields: [String: String])] = []
        for line in lines {
            let key = "V9_TRACEIMPEDANCE\(line.row)_ENABLED", current = try saved(key)
            guard let was = impedanceBool(current) else { throw EditError.refused("\(key) “\(current)” is not TRUE or FALSE.") }
            guard was != on else { continue }
            let word = on ? "TRUE" : "FALSE"
            plan.flat.append((key, restored(key, current.contains(where: \.isLowercase) ? word.capitalized : word) { impedanceBool($0) == on }))
            changed.append(line)
        }
        guard !changed.isEmpty else { return [] }
        if let profile = try xmlProfile(id) { plan.flat.append(("V9_STACKCUSTOMDATA", try packedXML(try transmissionLinePatches(profile, id, changed, on)))) }
        try commit(plan)
        return []
    }

    /// The XML patches removing (`on` false) or adding the `TransmissionLine`s of `lines` in the XML `profile`. A list left
    /// empty is Altium's `<TransmissionLines />`; added lines go in copper order among the remaining ones.
    private func transmissionLinePatches(_ profile: Int, _ id: String, _ lines: [(row: Int, fields: [String: String])], _ on: Bool) throws -> [(Range<Int>, [UInt8])] {
        let xml = xml!, copper = stack.layers.filter(\.kind.isCopper)
        guard let list = xml.only(profile, "TransmissionLines") else { throw EditError.refused("The layer stack XML profile \(id) has no TransmissionLines.") }
        let defaultStack = xml.only(nil, "StackupDocument", "Stackup", "Stacks", "Stack").flatMap { xml.attribute($0, "Id") } ?? ""
        func position(_ guid: String?) -> Int { copper.firstIndex { $0.guid.map(impedanceID) == guid.map(impedanceID) } ?? copper.count }
        func found(_ x: StackXML, _ list: Int?, _ layer: String, _ substack: String) -> [Int] {
            x.children(list, "TransmissionLine").filter { x.attribute($0, "LayerId").map(impedanceID) == layer && x.attribute($0, "StackId").map(impedanceID) == substack }
        }
        let existing = xml.children(list, "TransmissionLine"), listLine = try line(list)
        let eol: [UInt8] = xml.bytes[listLine.upperBound - 2] == 0x0D ? [0x0D, 0x0A] : [0x0A]
        let listIndent = Array(xml.bytes[listLine].prefix { $0 == 0x20 || $0 == 0x09 })
        let indent = try existing.first.map { Array(xml.bytes[try line($0)].prefix { $0 == 0x20 || $0 == 0x09 }) } ?? listIndent + [0x20, 0x20]
        let sourceList = sourceStack.flatMap { s in
            s.children(s.only(nil, "StackupDocument", "Stackup", "ImpedanceProfiles"), "ImpedanceProfile")
                .first { s.attribute($0, "Id").map(impedanceID) == impedanceID(id) }.flatMap { s.only($0, "TransmissionLines") }
        }
        var removed: [Int] = [], added: [(position: Int, bytes: [UInt8])] = []
        for line in lines {
            let v7 = line.fields["LAYER_V7ID"]?.trimmingCharacters(in: .whitespaces)
            guard let layer = copper.first(where: { $0.layerID.map(String.init) == v7 }), let guid = layer.guid.map(impedanceID) else {
                throw EditError.refused("V9_TRACEIMPEDANCE\(line.row)_LAYER_V7ID names no copper layer of the stack.")
            }
            let substack = impedanceID(line.fields["SUBSTACK_ID"] ?? defaultStack), here = found(xml, list, guid, substack)
            guard here.count <= 1 else { throw EditError.refused("The layer stack XML has more than one transmission line of the profile on \(layer.name).") }
            if !on { removed += here; continue }
            guard here.isEmpty else { continue }
            if let source = sourceStack, let sourceList, case let saved = found(source, sourceList, guid, substack), saved.count == 1 {
                added.append((position(guid), Array(source.bytes[try self.line(saved[0], in: source)])))
            } else {
                guard let s = stack.impedanceProfiles.first(where: { $0.id.map(impedanceID) == impedanceID(id) })?.solutions.first(where: { $0.id == line.row }) else {
                    throw EditError.refused("The profile's line on \(layer.name) does not read back.")
                }
                let differential = stack.impedanceProfiles.first { $0.id.map(impedanceID) == impedanceID(id) }?.isDifferential == true
                let rowID: (PcbLayer?) -> String? = { l in l.flatMap { l in copper.first { $0.layerID == l.rawValue }?.guid.map(impedanceID) } }
                added.append((position(guid), Array(PcbDocument.transmissionLine(s, differential: differential, substack: substack, rowID: rowID, raw: [:],
                                                                                   indent: String(decoding: indent, as: UTF8.self), eol: String(decoding: eol, as: UTF8.self)).utf8)))
            }
        }
        if !on {
            guard removed.count < existing.count else {
                return [(xml.elements[list].range, Array("<TransmissionLines />".utf8))]
            }
            return try removed.map { (try line($0), []) }
        }
        let sorted = added.sorted { $0.position < $1.position }
        guard !existing.isEmpty else {
            return [(xml.elements[list].range, Array("<TransmissionLines>".utf8) + eol + sorted.flatMap(\.bytes) + listIndent + Array("</TransmissionLines>".utf8))]
        }
        // Each added line goes before the first remaining line below it in the stack, else after the last one.
        var at: [Int: [UInt8]] = [:]
        for new in sorted {
            let next = existing.first { position(xml.attribute($0, "LayerId")) > new.position }
            at[try next.map { try line($0).lowerBound } ?? line(existing.last!).upperBound, default: []] += new.bytes
        }
        return at.map { ($0.key..<$0.key, $0.value) }
    }
}
