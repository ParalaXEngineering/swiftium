import Foundation
import SwiftiumModel

extension OutputJobText {
    /// Only enable changes retain runtime identity; variants may be the sole difference between reordered outputs.
    /// An enable change writes `OutputEnabled<n>`, a target-medium link and zero links (zero equals absent), so those lines are
    /// ignored; outputs linked to the target medium in both documents must keep their relative order there.
    public func hasSameOutputStructure(as other: Self) throws -> Bool {
        func signature(_ document: Self) throws -> (Data, [[Int]]) {
            let lines = try OutputJobLines(document.originalData, usesWindows1252: document.usesWindows1252)
            let groups = try OutputJob(data: document.originalData).groups
            let enable = try NSRegularExpression(pattern: "^outputenabled[0-9]+(?:_outputmedium([0-9]+))?$")
            let ignored = Set(lines.entries.filter { entry in
                guard entry.section.hasPrefix("outputgroup"), let n = Int(entry.section.dropFirst("outputgroup".count)), n > 0,
                      let match = enable.firstMatch(in: entry.key, range: NSRange(entry.key.startIndex..., in: entry.key)) else { return false }
                guard let medium = Range(match.range(at: 1), in: entry.key) else { return true }
                return Int(entry.value) == 0 || Int(entry.key[medium]) == groups.first(where: { $0.index == n })?.targetMediumIndex
            }.map(\.line))
            let orders = groups.map { group in
                group.outputs.compactMap { output in group.targetMediumIndex.flatMap { output.mediumPositions?[$0] }.map { ($0, output.index) } }.sorted(by: <).map(\.1)
            }
            return (lines.lines.enumerated().filter { !ignored.contains($0.offset) }.reduce(into: lines.bom) { $0 += $1.element.body; $0 += $1.element.ending }, orders)
        }
        let (a, first) = try signature(self), (b, second) = try signature(other)
        return a == b && first.count == second.count && zip(first, second).allSatisfy { x, y in
            let sx = Set(x), sy = Set(y)
            return x.filter(sy.contains) == y.filter(sx.contains)
        }
    }
    public init(data: Data, variantNames: [String]? = nil, usesWindows1252: Bool? = nil, document: DocumentID = DocumentID()) throws {
        let lines = try OutputJobLines(data, usesWindows1252: usesWindows1252)
        _ = try OutputJob(data: data)
        self.init(originalData: data, variantNames: variantNames, usesWindows1252: lines.encoding == .windowsCP1252, document: document)
    }

    /// Patch existing jobs only. Group indices are explicit because output indices are local to a group.
    public func replacing(_ edit: OutputJobEdit, group index: Int = 1, project: ProjectDocument? = nil) throws -> Self {
        var lines = try OutputJobLines(originalData, usesWindows1252: usesWindows1252)
        let job = try OutputJob(data: originalData)
        guard let group = job.groups.first(where: { $0.index == index }) else { throw OutputJobWriteError.missingGroup(index) }
        func variant(_ name: String?) throws -> String {
            try Self.checkedVariant(name, names: project?.variantNames ?? variantNames)
        }
        func output(_ n: Int) throws -> OutputJob.Output {
            guard let output = group.outputs.first(where: { $0.index == n }) else { throw OutputJobWriteError.missingOutput(n) }
            return output
        }
        switch edit {
        case let .setSource(n, source):
            let selected = try output(n)
            guard !source.contains(where: { $0.isNewline || $0 == "\0" || $0 == "|" }), source == source.trimmingCharacters(in: .whitespaces) else { throw OutputJobWriteError.invalidValue }
            try lines.set("OutputDocumentPath\(n)", value: source, group: index, output: n)
            let section = job.sections.first { $0.name.caseInsensitiveCompare("OutputGroup\(index)") == .orderedSame }
            for entry in section?.entries ?? [] where entry.key.lowercased().hasPrefix("configuration\(n)_item") {
                var fields = entry.value.components(separatedBy: "|")
                let matches = fields.indices.filter { fields[$0].components(separatedBy: "=").first?.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("DocumentPath") == .orderedSame }
                guard matches.count < 2 else { throw OutputJobWriteError.ambiguousKey("DocumentPath") }
                if let i = matches.first {
                    let key = fields[i].components(separatedBy: "=")[0]
                    fields[i] = key + "=" + source
                    try lines.set(entry.key, value: fields.joined(separator: "|"), group: index, output: n)
                } else if let generator = OutputJobGenerator(rawValue: selected.type), let record = generator.recordName,
                          fields.contains(where: { field in
                              let pair = field.split(separator: "=", maxSplits: 1)
                              return pair.count == 2 && pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "record" && pair[1].trimmingCharacters(in: .whitespaces).lowercased() == record.lowercased()
                          }) {
                    fields.append("DocumentPath=" + source)
                    try lines.set(entry.key, value: fields.joined(separator: "|"), group: index, output: n)
                }
            }
        case let .setGenerationSettings(n, settings):
            _ = try output(n)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(settings.validated())
            try lines.set("SwiftiumSettings\(n)", value: data.base64EncodedString(), group: index, output: n)

        case .setGroupVariant(let name):
            let value = try variant(name)
            try lines.set("VariantName", value: value, group: index, output: nil)
            try lines.scopeJobVariant(value, of: group)
        case let .setOutputVariant(n, name):
            _ = try output(n)
            var value = try variant(name)
            if group.variantScope == 0 {
                // Per-output variants: Altium runs an empty name with no variant (B1937), so following the job writes its name.
                if value.isEmpty { value = group.variantName }
            } else if !value.isEmpty {
                // One variant for every output (VariantScope=1, B1894) or no scope: an own variant switches the job to per-output
                // variants (VariantScope=0), every other output's applied variant written out (B1937: an empty name runs none there).
                try lines.set("VariantScope", value: "0", group: index, output: nil)
                for other in group.outputs where other.index != n && group.appliedVariant(other) != other.variantName {
                    try lines.set("OutputVariantName\(other.index)", value: group.appliedVariant(other), group: index, output: other.index)
                }
            } else if group.variantScope == 1 {
                break // following the job changes nothing
            }
            try lines.set("OutputVariantName\(n)", value: value, group: index, output: n)
        case let .setEnabled(n, enabled):
            let output = try output(n), isPrint = OutputJobGenerator.printOutputTypes.contains(output.type)
            // B63: Altium disables a print output linked to a GeneratedFiles medium; refuse rather than relink.
            if enabled, isPrint, let medium = group.media.first(where: { output.media.contains($0.index) && $0.type == "GeneratedFiles" }) {
                throw OutputJobWriteError.unsupportedStructure("\(output.type) is linked to GeneratedFiles medium \(medium.index), which is disabled; link it to a Publish medium instead")
            }
            // B212: Altium enables exactly the outputs placed in the target medium. Without an enable medium (no target, or a print
            // output under a GeneratedFiles target) only the scalar and pre-B212 links change; Altium's re-save drops such an enable.
            let home = group.enableMedium(for: output.type)
            try lines.set("OutputEnabled\(n)", value: enabled ? "1" : "0", group: index, output: n)
            // Disable clears only the target position (Altium leaves the gap); other media keep theirs.
            if !enabled, let home, output.mediumPositions?[home] != nil {
                try lines.set("OutputEnabled\(n)_OutputMedium\(home)", value: "0", group: index, output: n)
            }
            if enabled && (home.map { output.mediumPositions?[$0] == nil } ?? output.media.isEmpty) {
                // Target, else medium 1; a print output skips GeneratedFiles media (B63). Other pairs are unobserved and unchanged.
                let allowed: (OutputJob.Medium) -> Bool = { !isPrint || $0.type != "GeneratedFiles" }
                guard let medium = group.media.first(where: { $0.index == home }) ?? group.media.first(where: { isPrint ? allowed($0) : $0.index == 1 }) else { throw OutputJobWriteError.missingMedium }
                let section = job.sections.first { $0.name.caseInsensitiveCompare("OutputGroup\(index)") == .orderedSame }
                // Non-positive positions read as disabled, so they take no part in the slot choice.
                let others = group.outputs.filter { $0.index != n }.map { ($0.index, Int(section?.value("OutputEnabled\($0.index)_OutputMedium\(medium.index)")?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0) }.filter { $0.1 > 0 }
                let maximum = others.map(\.1).max() ?? 0
                guard maximum < Int.max else { throw OutputJobWriteError.positionOverflow }
                // ponytail: B212: smallest free position above all lower-index outputs and below all higher-index ones, else one above the maximum.
                // The file keeps no record of a disabled output's old position, so re-enable restores it only when the target order follows
                // output index order and the old slot is the first free one between the neighbours (positions 3,2,1: output 2 gets 4;
                // gaps 1,5,9: output 2 gets 2, not 5). Undo still restores the bytes. Upgrade: keep the old position in session state.
                let used = Set(others.map(\.1)), below = others.filter { $0.0 < n }.map(\.1).max() ?? 0
                let above = others.filter { $0.0 > n && $0.1 > 0 }.map(\.1).min() ?? Int.max
                var slot = below + 1
                while used.contains(slot) { slot += 1 }
                let position = slot < above ? slot : maximum + 1
                // Complete missing pairs for this output, without changing any existing links.
                for m in group.media {
                    let key = "OutputEnabled\(n)_OutputMedium\(m.index)"
                    if m.index == medium.index || section?.value(key) == nil {
                        try lines.set(key, value: m.index == medium.index ? String(position) : "0", group: index, output: n)
                    }
                }
            }
        default: return try replacingStructure(edit, group: index, variantNames: project?.variantNames ?? variantNames)
        }
        return try Self(data: lines.data, variantNames: variantNames, usesWindows1252: usesWindows1252, document: document)
    }
}

/// Byte slices keep even opaque or noncanonical lines intact; only edited values are encoded.
struct OutputJobLines {
    struct Line {
        var body: Data
        var ending: Data
    }
    var bom = Data()
    var lines: [Line] = []
    let encoding: String.Encoding
    init(_ data: Data, usesWindows1252: Bool? = nil) throws {
        let hasBOM = data.starts(with: [0xEF, 0xBB, 0xBF])
        let bytes = hasBOM ? Data(data.dropFirst(3)) : data
        if let usesWindows1252 { encoding = usesWindows1252 ? .windowsCP1252 : .utf8 }
        else { encoding = hasBOM || String(data: bytes, encoding: .utf8) != nil ? .utf8 : .windowsCP1252 }
        guard !hasBOM || encoding == .utf8 else { throw OutputJobWriteError.invalidText }
        guard let text = String(data: bytes, encoding: encoding), !text.contains("\0"), text.data(using: encoding) == bytes else { throw OutputJobWriteError.invalidText }
        if hasBOM { bom = Data([0xEF, 0xBB, 0xBF]) }
        var start = bytes.startIndex, cursor = start
        while cursor < bytes.endIndex {
            if bytes[cursor] == 10 || bytes[cursor] == 13 {
                var end = cursor + 1
                if bytes[cursor] == 13, end < bytes.endIndex, bytes[end] == 10 { end += 1 }
                lines.append(.init(body: Data(bytes[start..<cursor]), ending: Data(bytes[cursor..<end])))
                start = end; cursor = end
            } else { cursor += 1 }
        }
        if start < bytes.endIndex { lines.append(.init(body: Data(bytes[start...]), ending: Data())) }
        guard lines.contains(where: { string($0.body).trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("[OutputJobFile]") == .orderedSame }) else { throw OutputJobWriteError.missingOutputJobFile }
    }
    var data: Data { lines.reduce(into: bom) { $0.append($1.body); $0.append($1.ending) } }
    func string(_ data: Data) -> String { String(data: data, encoding: encoding)! }
    func key(_ line: Line) -> String? {
        let text = string(line.body).trimmingCharacters(in: .whitespaces)
        guard !text.hasPrefix(";"), !text.hasPrefix("#"), let equals = text.firstIndex(of: "=") else { return nil }
        return text[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
    }
    mutating func set(_ key: String, value: String, group: Int, output: Int?) throws {
        try set(key, value: value, section: "OutputGroup\(group)", output: output)
    }
    /// B1938: Altium reads a job without `VariantScope` as per-output (its re-save wrote 0), where an empty output name runs no
    /// variant; Swiftium runs those outputs with the job's variant. Setting a real job variant there, every output following it,
    /// writes `VariantScope=1` so Altium runs it the same. ponytail: an absent-scope job with own output names (written by Swiftium
    /// before B1937) keeps Swiftium's reading; Altium runs its empty names with none.
    mutating func scopeJobVariant(_ variant: String, of group: OutputJob.Group) throws {
        guard group.variantScope == nil, !variant.isEmpty, variant != "[No Variations]", group.outputs.allSatisfy({ $0.variantName.isEmpty }) else { return }
        try set("VariantScope", value: "1", group: group.index, output: nil)
    }
    mutating func set(_ key: String, value: String, section: String, output: Int? = nil) throws {
        guard let encoded = value.data(using: encoding), String(data: encoded, encoding: encoding) == value else { throw OutputJobWriteError.invalidText }
        let headers = lines.indices.filter { string(lines[$0].body).trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("[\(section)]") == .orderedSame }
        guard headers.count == 1, let header = headers.first else { throw OutputJobWriteError.ambiguousKey(section) }
        let end = lines.indices.dropFirst(header + 1).first {
            let text = string(lines[$0].body).trimmingCharacters(in: .whitespaces)
            return text.hasPrefix("[") && text.hasSuffix("]")
        } ?? lines.count
        let matches = (header + 1..<end).filter { self.key(lines[$0]) == key.lowercased() }
        guard matches.count < 2 else { throw OutputJobWriteError.ambiguousKey(key) }
        if let i = matches.first {
            let body = lines[i].body, equals = body.firstIndex(of: 61)!
            var first = equals + 1, last = body.endIndex
            while first < last && (body[first] == 32 || body[first] == 9) { first += 1 }
            while last > first && (body[last - 1] == 32 || body[last - 1] == 9) { last -= 1 }
            lines[i].body = body[..<first] + encoded + body[last...]
            return
        }
        let newline = lines[header].ending.isEmpty ? Data([10]) : lines[header].ending
        let position: Int
        if let n = output {
            // Altium writes identity, variant, enabled, medium links, then defaults, page/print options and configuration.
            let ordered = ["OutputType", "OutputName", "OutputCategory", "OutputDocumentPath", "OutputVariantName", "OutputEnabled", "SwiftiumSettings"].map { ($0 + String(n)).lowercased() }
            func rank(_ candidate: String) -> Int? {
                if let rank = ordered.firstIndex(of: candidate) { return rank }
                let prefix = "outputenabled\(n)_outputmedium"
                if candidate.hasPrefix(prefix), let m = Int(candidate.dropFirst(prefix.count)), m > 0, m < Int.max - 7 { return 7 + m }
                if ["outputdefault\(n)", "pageoptions\(n)", "pcbprintpreferences\(n)"].contains(candidate) || candidate.hasPrefix("configuration\(n)_") { return Int.max }
                return nil
            }
            let block = (header + 1..<end).filter { self.key(lines[$0]).flatMap(rank) != nil }
            guard let last = block.last, let newRank = rank(key.lowercased()) else { throw OutputJobWriteError.missingOutput(n) }
            position = block.first { rank(self.key(lines[$0])!)! > newRank } ?? (last + 1)
        } else {
            position = (header + 1..<end).first { self.key(lines[$0]) == "variantscope" || self.key(lines[$0])?.hasPrefix("outputmedium") == true || self.key(lines[$0])?.hasPrefix("outputtype") == true } ?? end
        }
        let atEOF = position == lines.count
        let hadTrailingNewline = lines.last?.ending.isEmpty == false
        if position > 0 && lines[position - 1].ending.isEmpty { lines[position - 1].ending = newline }
        lines.insert(.init(body: Data(key.utf8) + Data([61]) + encoded, ending: atEOF && !hadTrailingNewline ? Data() : newline), at: position)
    }
}
