import Foundation
import SwiftiumModel

extension ProjectDocument {
    static func variantIndex(_ name: String) -> Int? {
        guard name.lowercased().hasPrefix("projectvariant"), let n = Int(name.dropFirst(14)), n > 0 else { return nil }
        return n
    }
    /// True when `[Parameter<A>_<B>]` sections follow the variant section (the reader attaches them to it, whatever `ParameterCount` says).
    private func hasVariantParameterSections(_ section: ProjectSection) throws -> Bool {
        let all = try documentSpans()
        guard let i = all.firstIndex(where: { $0.name == section.name }), i + 1 < all.count else { return false }
        return Self.isVariantParameter(all[i + 1].name)
    }
    private func variantSection(_ name: String) throws -> ProjectSection {
        let matches = sections.filter { Self.variantIndex($0.name) != nil && $0.value("Description")?.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count == 1 else { throw LibraryError.malformed("Variant missing or ambiguous: \(name)") }
        let section = matches[0]
        guard try documentSpans().filter({ $0.name.caseInsensitiveCompare(section.name) == .orderedSame }).count == 1 else { throw LibraryError.unsupported("Duplicate variant sections") }
        guard Set(section.entries.map { $0.key.uppercased() }).count == section.entries.count else { throw LibraryError.unsupported("Duplicate variant keys; preserve the original file") }
        _ = try variant(named: name)
        for (prefix, countKey) in [("Variation", "VariationCount"), ("ParamVariation", "ParamVariationCount"), ("ParamDesignator", "ParamVariationCount")] {
            guard let count = Int(section.value(countKey) ?? "0"), (0...100000).contains(count) else { throw LibraryError.malformed("Invalid variant count") }
            let indices = section.entries.compactMap { entry -> Int? in
                guard entry.key.uppercased().hasPrefix(prefix.uppercased()) else { return nil }
                return Int(entry.key.dropFirst(prefix.count))
            }
            guard indices.count == count, Set(indices) == Set((0..<count).map { $0 + 1 }) else { throw LibraryError.unsupported("Incomplete or orphaned variant rows") }
        }
        return section
    }
    private func checkVariantName(_ name: String, except old: String? = nil) throws {
        try Self.variantText(name)
        guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespaces), name.caseInsensitiveCompare("[No Variations]") != .orderedSame,
              !variantNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame && $0.caseInsensitiveCompare(old ?? "") != .orderedSame }) else {
            throw LibraryError.malformed("Variant names must be nonempty and unique")
        }
    }
    // ponytail: native pipe records have no observed escaping; refuse separators instead of inventing an encoding.
    private static func variantText(_ text: String) throws {
        guard !text.contains(where: { $0.isNewline || $0 == "\0" || $0 == "|" }) else { throw LibraryError.unsupported("Variant values cannot contain a pipe, NUL or newline") }
    }
    private var variantNewline: String { originalData.contains(13) ? "\r\n" : "\n" }

    /// Replace only named INI values, retaining key spelling, unknown lines, encoding and terminators.
    private func patchVariantSection(_ name: String, values: [String: String], removing: Set<String> = []) throws -> ProjectDocument {
        guard let span = try documentSpans().first(where: { $0.name == name }) else { throw LibraryError.malformed("Missing variant section") }
        let encoding: String.Encoding = originalData.starts(with: [239,187,191]) ? .utf8 : .windowsCP1252
        let text = String(data: originalData[span.start..<span.end], encoding: encoding)!
        let regex = try NSRegularExpression(pattern: "(?m)^([^=\\r\\n]+)=([^\\r\\n]*)(\\r\\n|\\r|\\n|$)")
        let output = NSMutableString(string: text), matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var seen = Set<String>()
        for match in matches.reversed() {
            let key = (text as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces).uppercased()
            if removing.contains(key) { output.replaceCharacters(in: match.range, with: ""); continue }
            if let value = values[key] { output.replaceCharacters(in: match.range(at: 2), with: value); seen.insert(key) }
        }
        var patched = output as String
        func rank(_ key: String) -> (Int, Int, Int) {
            if key == "UNIQUEID" { return (0, 0, 0) }
            if key.hasPrefix("VARIATION"), let n = Int(key.dropFirst(9)) { return (1, n, 0) }
            if key.hasPrefix("PARAMVARIATION"), let n = Int(key.dropFirst(14)) { return (2, n, 0) }
            if key.hasPrefix("PARAMDESIGNATOR"), let n = Int(key.dropFirst(15)) { return (2, n, 1) }
            return (3, 0, 0)
        }
        func spelling(_ key: String) -> String {
            if key == "PARAMVARIATIONCOUNT" { return "ParamVariationCount" }
            if key == "VARIATIONCOUNT" { return "VariationCount" }
            for prefix in ["ParamVariation", "ParamDesignator", "Variation"] where key.hasPrefix(prefix.uppercased()) {
                return prefix + key.dropFirst(prefix.count)
            }
            return key == "UNIQUEID" ? "UniqueID" : key
        }
        for key in values.keys.filter({ !seen.contains($0) }).sorted(by: { rank($0) < rank($1) }) {
            if !patched.hasSuffix("\n") && !patched.hasSuffix("\r") { patched += variantNewline }
            let line = "\(spelling(key))=\(values[key]!)\(variantNewline)"
            if key == "UNIQUEID", let header = patched.firstIndex(of: "\n") {
                patched.insert(contentsOf: line, at: patched.index(after: header))
            } else if let count = patched.range(of: "(?im)^ParamVariationCount=", options: .regularExpression) {
                patched.insert(contentsOf: line, at: count.lowerBound)
            } else {
                // Preserve the blank section separator after newly inserted records.
                let end = patched.range(of: "(?:\\r?\\n){2}$", options: .regularExpression)?.lowerBound ?? patched.endIndex
                if end == patched.endIndex { patched += line }
                else { patched.insert(contentsOf: variantNewline + String(line.dropLast(variantNewline.count)), at: end) }
            }
        }
        var bytes = originalData
        bytes.replaceSubrange(span.start..<span.end, with: try encoded(patched))
        return try ProjectDocument(data: bytes)
    }
    public func creatingVariant(_ name: String, copying source: String? = nil) throws -> ProjectDocument {
        try checkVariantName(name)
        let all = try documentSpans(), spans = all.filter { Self.variantIndex($0.name) != nil }
        guard Set(spans.compactMap { Self.variantIndex($0.name) }).count == spans.count else { throw LibraryError.malformed("Duplicate variant sections") }
        let maximum = spans.compactMap { Self.variantIndex($0.name) }.max() ?? 0
        guard maximum < Int.max else { throw LibraryError.unsupported("Variant section index exhausted") }
        let n = maximum + 1
        let newline = variantNewline
        var block: Data
        if let source {
            let section = try variantSection(source)
            guard (section.value("ParameterCount") ?? "0") == "0", try !hasVariantParameterSections(section) else { throw LibraryError.unsupported("Copying variant-level parameters is unsupported") }
            let copy = try patchVariantSection(section.name, values: ["DESCRIPTION": name, "UNIQUEID": UUID().uuidString])
            let span = try copy.documentSpans().first { $0.name == section.name }!
            let encoding: String.Encoding = originalData.starts(with: [239,187,191]) ? .utf8 : .windowsCP1252
            let text = String(data: copy.originalData[span.start..<span.end], encoding: encoding)!
            let header = text.range(of: "[\(section.name)]")!
            block = try encoded(text.replacingCharacters(in: header, with: "[ProjectVariant\(n)]"))
        } else {
            block = try encoded("[ProjectVariant\(n)]\(newline)UniqueID=\(UUID().uuidString)\(newline)Description=\(name)\(newline)AllowFabrication=0\(newline)ParameterCount=0\(newline)VariationCount=0\(newline)ParamVariationCount=0\(newline)\(newline)")
        }
        var bytes = originalData
        // After the last variant's own `[Parameter<A>_<B>]` sections: they belong to the variant section they follow.
        let insertion = all.lastIndex { Self.variantIndex($0.name) != nil }.map { last in
            (all[last...].dropFirst().prefix { Self.isVariantParameter($0.name) }.last ?? all[last]).end
        } ?? bytes.count
        if insertion > 0, ![10,13].contains(bytes[insertion - 1]) { block.insert(contentsOf: try encoded(newline), at: 0) }
        bytes.insert(contentsOf: block, at: insertion)
        return try ProjectDocument(data: bytes)
    }
    public func renamingVariant(_ name: String, to next: String) throws -> ProjectDocument {
        let section = try variantSection(name)
        try checkVariantName(next, except: name)
        let result = try patchVariantSection(section.name, values: ["DESCRIPTION": next])
        return try result.replacingVariantReferences(name, with: next)
    }
    public func deletingVariant(_ name: String) throws -> ProjectDocument {
        let section = try variantSection(name)
        guard (section.value("ParameterCount") ?? "0") == "0", try !hasVariantParameterSections(section) else { throw LibraryError.unsupported("Deleting variant-level parameter sections is unsupported") }
        let span = try documentSpans().first { $0.name == section.name }!
        var bytes = originalData; bytes.removeSubrange(span.start..<span.end)
        var result = try ProjectDocument(data: bytes).replacingVariantReferences(name, with: nil)
        // Altium numbers sections consecutively after removal.
        for (i, span) in try result.documentSpans().filter({ Self.variantIndex($0.name) != nil }).enumerated().reversed() {
            let header = try result.encoded("[\(span.name)]")
            guard let range = result.originalData.range(of: header, in: span.start..<span.end) else { throw LibraryError.malformed("Missing variant header") }
            var data = result.originalData; data.replaceSubrange(range, with: try result.encoded("[ProjectVariant\(i + 1)]"))
            result = try ProjectDocument(data: data)
        }
        return result
    }
    private func replacingVariantReferences(_ name: String, with next: String?) throws -> ProjectDocument {
        var result = self
        for section in sections {
            let design = section.name.caseInsensitiveCompare("Design") == .orderedSame
            let configuration = section.name.lowercased().hasPrefix("configuration") && Int(section.name.dropFirst(13)) != nil
            let output = section.name.lowercased().hasPrefix("outputgroup") && Int(section.name.dropFirst(11)) != nil
            guard design || configuration || output else { continue }
            let keys = section.entries.filter {
                let key = $0.key.lowercased()
                return ((design && key == "currentvariant") || (configuration && key == "variant") || ((configuration || output) && key.hasPrefix("outputvariantname") && Int(key.dropFirst(17)) != nil)) && $0.value.caseInsensitiveCompare(name) == .orderedSame
            }
            guard Set(keys.map { $0.key.uppercased() }).count == keys.count else { throw LibraryError.unsupported("Duplicate variant reference keys") }
            var values: [String: String] = [:], removing = Set<String>()
            for entry in keys {
                let key = entry.key.uppercased()
                if let next { values[key] = next }
                else if design { removing.insert(key) }
                else { values[key] = key == "VARIANT" ? "[No Variations]" : "" }
            }
            if !values.isEmpty || !removing.isEmpty { result = try result.patchVariantSection(section.name, values: values, removing: removing) }
        }
        return result
    }
    private static func fields(_ raw: String) throws -> [(String, String)] {
        let fields = try raw.split(separator: "|", omittingEmptySubsequences: false).map { field -> (String, String) in
            guard let equals = field.firstIndex(of: "="), equals != field.startIndex else { throw LibraryError.malformed("Invalid variant record") }
            return (String(field[..<equals]), String(field[field.index(after: equals)...]))
        }
        guard Set(fields.map { $0.0.uppercased() }).count == fields.count else { throw LibraryError.unsupported("Duplicate variant record fields") }
        return fields
    }
    private static func field(_ key: String, in raw: String) throws -> String? { try fields(raw).first { $0.0.caseInsensitiveCompare(key) == .orderedSame }?.1 }
    private static func updating(_ raw: String, fields values: [(String, String)], removing: Set<String> = []) throws -> String {
        var fields = try fields(raw).filter { !removing.contains($0.0.uppercased()) }
        for (key, value) in values {
            if let i = fields.firstIndex(where: { $0.0.caseInsensitiveCompare(key) == .orderedSame }) { fields[i].1 = value }
            else { fields.append((key, value)) }
        }
        return fields.map { "\($0.0)=\($0.1)" }.joined(separator: "|")
    }
    /// Uses the complete compiled UID path, including Repeat copy prefixes, never a leaf-ID fallback.
    public func fittingVariant(_ name: String, designator: String, path: String, kind: Int, alternate: ProjectVariant.AlternatePart? = nil) throws -> ProjectDocument {
        let section = try variantSection(name)
        try Self.variantText(designator)
        let pattern = "^\\\\(?:[1-9][0-9]{0,3})?[A-Za-z0-9]{8}(?:\\\\(?:[1-9][0-9]{0,3})?[A-Za-z0-9]{8})*$"
        guard !designator.isEmpty, path.range(of: pattern, options: .regularExpression) != nil,
              path.split(separator: "\\").last?.count == 8, (0...2).contains(kind), (kind == 2) == (alternate != nil) else { throw LibraryError.malformed("Invalid component variation identity or kind") }
        let count = Int(section.value("VariationCount") ?? "0")!
        var matches: [Int] = []
        for i in 1...max(1, count) where i <= count {
            if try Self.field("UniqueId", in: section.value("Variation\(i)")!).map({ $0.caseInsensitiveCompare(path) == .orderedSame }) == true { matches.append(i) }
        }
        guard matches.count <= 1 else { throw LibraryError.unsupported("Ambiguous component variation") }
        let index = matches.first ?? count + 1
        let old = section.value("Variation\(index)") ?? "Designator=\(designator)|UniqueId=\(path)|Kind=\(kind)|AlternatePart= "
        var fields = [("Designator", designator), ("UniqueId", path), ("Kind", String(kind)), ("AlternatePart", " ")]
        if let a = alternate {
            guard !a.designItemID.isEmpty, !a.sourceLibrary.isEmpty else { throw LibraryError.malformed("Alternate requires a design item and library") }
            fields[3].1 = a.comment.isEmpty ? " " : a.comment
            fields += [("AltLibLink_LibIdentifierKind", "Library Name And Type"), ("AltLibLink_LibraryIdentifier", a.sourceLibrary),
                ("AltLibLink_SymbolReference", a.libraryReference.isEmpty ? " " : a.libraryReference), ("AltLibLink_DesignItemID", a.designItemID),
                ("AltLibLink_UseLibraryName", "False"), ("AltLibLink_SourceLibraryName", a.sourceLibrary), ("AltLibLink_UseDBTableName", a.databaseTable.isEmpty ? "False" : "True"),
                ("AltLibLink_DatabaseTableName", a.databaseTable.isEmpty ? " " : a.databaseTable), ("AltLibLink_VaultGUID", " "),
                ("AltLibLink_ItemGUID", a.itemGUID.isEmpty ? " " : a.itemGUID), ("AltLibLink_RevisionGUID", a.revisionGUID.isEmpty ? " " : a.revisionGUID),
                ("AltLibLink_Footprint", a.footprint.isEmpty ? " " : a.footprint), ("AltLibLink_IsSameFootprint", a.sameFootprint ? "True" : "False")]
        }
        for (_, value) in fields { try Self.variantText(value) }
        let alternateKeys = ["LibIdentifierKind", "LibraryIdentifier", "SymbolReference", "DesignItemID", "UseLibraryName", "SourceLibraryName", "UseDBTableName", "DatabaseTableName", "VaultGUID", "ItemGUID", "RevisionGUID", "Footprint", "IsSameFootprint"]
        let raw = try Self.updating(old, fields: fields, removing: kind == 2 ? [] : Set(alternateKeys.map { "ALTLIBLINK_" + $0.uppercased() }))
        return try patchVariantSection(section.name, values: ["VARIATIONCOUNT": String(max(count, index)), "VARIATION\(index)": raw])
    }
    /// Insert/remove the paired native rows in component order, renumbering keys without rebuilding their opaque values.
    private func parameterRow(_ section: ProjectSection, index: Int, inserting raw: String?, designator: String, after anchor: String?) throws -> ProjectDocument {
        let span = try documentSpans().first { $0.name == section.name }!
        let encoding: String.Encoding = originalData.starts(with: [239,187,191]) ? .utf8 : .windowsCP1252
        let text = String(data: originalData[span.start..<span.end], encoding: encoding)!
        let output = NSMutableString(string: text)
        let regex = try NSRegularExpression(pattern: "(?im)^([ \t]*)(ParamVariation|ParamDesignator)([0-9]+)([ \t]*=)([^\\r\\n]*)(\\r\\n|\\r|\\n|$)")
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let number = Int((text as NSString).substring(with: match.range(at: 3)))!
            if raw == nil && number == index { output.replaceCharacters(in: match.range, with: "") }
            else if number >= index {
                output.replaceCharacters(in: match.range(at: 3), with: String(number + (raw == nil ? -1 : 1)))
            }
        }
        var patched = output as String
        if let raw {
            let anchor = anchor ?? "VariationCount"
            let regex = try NSRegularExpression(pattern: "(?im)^" + NSRegularExpression.escapedPattern(for: anchor) + "=[^\\r\\n]*(?:\\r\\n|\\r|\\n|$)")
            guard let match = regex.firstMatch(in: patched, range: NSRange(patched.startIndex..., in: patched)),
                  let range = Range(match.range, in: patched) else { throw LibraryError.unsupported("Missing parameter insertion anchor") }
            let insertion = "ParamVariation\(index)=\(raw)\(variantNewline)ParamDesignator\(index)=\(designator)\(variantNewline)"
            patched.insert(contentsOf: (patched[range].last?.isNewline == true ? "" : variantNewline) + insertion, at: range.upperBound)
        }
        var bytes = originalData; bytes.replaceSubrange(span.start..<span.end, with: try encoded(patched))
        return try ProjectDocument(data: bytes).patchVariantSection(section.name, values: ["PARAMVARIATIONCOUNT": String(Int(section.value("ParamVariationCount") ?? "0")! + (raw == nil ? -1 : 1))])
    }
    public func varyingParameter(_ name: String, designator: String, parameter: String, value: String?, path: String? = nil) throws -> ProjectDocument {
        let section = try variantSection(name)
        // Parameter rows use designators; never turn an existing UID's fitting back into a default.
        if let path {
            let variations = section.entries.filter { $0.key.uppercased().hasPrefix("VARIATION") && Int($0.key.dropFirst(9)) != nil }
            let matches = try variations.filter { try Self.field("UniqueId", in: $0.value)?.caseInsensitiveCompare(path) == .orderedSame }
            guard matches.count <= 1 else { throw LibraryError.unsupported("Ambiguous component variation") }
            if let existing = matches.first,
               try Self.field("Designator", in: existing.value)?.caseInsensitiveCompare(designator) != .orderedSame {
                throw LibraryError.unsupported("Variant designator changed; reconcile its existing parameter mappings before editing")
            }
            if matches.isEmpty, try variations.contains(where: { try Self.field("Designator", in: $0.value)?.caseInsensitiveCompare(designator) == .orderedSame }) {
                throw LibraryError.unsupported("Variant designator belongs to a different component UID")
            }
        }
        try Self.variantText(designator); try Self.variantText(parameter); if let value { try Self.variantText(value) }
        guard !designator.isEmpty, !parameter.isEmpty, parameter == parameter.trimmingCharacters(in: .whitespaces) else { throw LibraryError.malformed("Parameter and designator must be nonempty") }
        guard let count = Int(section.value("ParamVariationCount") ?? "0"), (0...100000).contains(count) else { throw LibraryError.malformed("Invalid parameter variation count") }
        var matches: [Int] = []
        for i in 1...max(1, count) where i <= count {
            guard let raw = section.value("ParamVariation\(i)"), let target = section.value("ParamDesignator\(i)") else { throw LibraryError.unsupported("Incomplete parameter variation pair") }
            if target.caseInsensitiveCompare(designator) == .orderedSame, try Self.field("ParameterName", in: raw)?.caseInsensitiveCompare(parameter) == .orderedSame { matches.append(i) }
        }
        guard matches.count <= 1 else { throw LibraryError.unsupported("Ambiguous parameter variation") }
        if let value {
            if let i = matches.first {
                let raw = try Self.updating(section.value("ParamVariation\(i)")!, fields: [("ParameterName", parameter), ("VariantValue", value)])
                return try patchVariantSection(section.name, values: ["PARAMVARIATION\(i)": raw, "PARAMDESIGNATOR\(i)": designator])
            }
            let variations = section.entries.filter { entry in entry.key.uppercased().hasPrefix("VARIATION") && Int(entry.key.dropFirst(9)) != nil }
            guard let variation = try variations.first(where: { try Self.field("Designator", in: $0.value)?.caseInsensitiveCompare(designator) == .orderedSame }) else {
                guard let path else { throw LibraryError.unsupported("A new parameter variation requires the component UID path") }
                return try fittingVariant(name, designator: designator, path: path, kind: 0).varyingParameter(name, designator: designator, parameter: parameter, value: value)
            }
            let paired = section.entries.filter { entry in entry.key.uppercased().hasPrefix("PARAMDESIGNATOR") && Int(entry.key.dropFirst(15)) != nil }
            let last = paired.last { $0.value.caseInsensitiveCompare(designator) == .orderedSame }
            let index: Int
            if let last { index = Int(last.key.dropFirst(15))! + 1 }
            else {
                let preceding = Set(variations.prefix(while: { $0.key != variation.key }).compactMap { try? Self.field("Designator", in: $0.value)?.uppercased() })
                index = (paired.filter { preceding.contains($0.value.uppercased()) }.compactMap { Int($0.key.dropFirst(15)) }.max() ?? 0) + 1
            }
            return try parameterRow(section, index: index, inserting: "ParameterName=\(parameter)|VariantValue=\(value)", designator: designator, after: last?.key ?? variation.key)
        }
        guard let removed = matches.first else { return self }
        return try parameterRow(section, index: removed, inserting: nil, designator: designator, after: nil)
    }
}
