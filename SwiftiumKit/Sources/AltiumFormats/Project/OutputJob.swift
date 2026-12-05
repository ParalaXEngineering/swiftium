import Foundation
import SwiftiumModel

extension OutputJob {
    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        try Task.checkCancellation()  // a closed tab's load stops here
        try self.init(data: data)
    }

    public init(data: Data) throws {
        let (sections, problems) = try ProjectDocument.sections(of: data, utf8First: true)
        guard sections.contains(where: { $0.name.caseInsensitiveCompare("OutputJobFile") == .orderedSame }) else {
            throw LibraryError.malformed("Missing OutputJobFile section")
        }
        let groups: [Group] = sections.compactMap { section -> Group? in
            guard let index = Self.number(section.name, after: "OutputGroup") else { return nil }
            // One lookup table per section: the per-output reads below were linear scans of every entry (quadratic in outputs).
            // Keys fold like `caseInsensitiveCompare` (`ſ` equals `s`), and the last duplicate wins like `section.value`.
            let fold = { (key: String) in key.folding(options: .caseInsensitive, locale: nil) }
            let table = Dictionary(section.entries.map { (fold($0.key), $0.value) }, uniquingKeysWith: { _, last in last })
            let raw = { (key: String) -> String? in table[fold(key)] }
            let value = { (key: String) -> String in raw(key) ?? "" }
            // Flags are written as numbers (e.g. `OutputEnabled9_OutputMedium1=2`), not strict 0/1: any positive value counts.
            let on = { (Int(value($0).trimmingCharacters(in: .whitespaces)) ?? 0) > 0 }
            let indices = { (prefix: String) in Set(section.entries.compactMap { Self.number($0.key, after: prefix) }).sorted() }
            let mediumIndices = indices("OutputMedium")
            let media = mediumIndices.map { Medium(index: $0, name: value("OutputMedium\($0)"), type: value("OutputMedium\($0)_Type")) }
            var group = Group(index: index, name: value("Name"), description: raw("Description"), targetMedium: value("TargetOutputMedium"), variantName: value("VariantName").trimmingCharacters(in: .whitespaces), media: media, outputs: [])
            group.variantScope = Int(value("VariantScope").trimmingCharacters(in: .whitespaces))
            // B212: Altium 26.1.1 re-saves OutputEnabled<n> as "positive position in the target medium"; the scalar is the fallback
            // without an enable medium (enableMedium) or that link key.
            group.outputs = indices("OutputType").map { n in
                let type = value("OutputType\(n)")
                return Output(index: n, type: type, name: value("OutputName\(n)"), category: value("OutputCategory\(n)"),
                       documentPath: value("OutputDocumentPath\(n)"), variantName: value("OutputVariantName\(n)").trimmingCharacters(in: .whitespaces),
                       enabled: on(group.enableMedium(for: type).map { "OutputEnabled\(n)_OutputMedium\($0)" }.flatMap { raw($0) == nil ? nil : $0 } ?? "OutputEnabled\(n)"),
                       media: mediumIndices.filter { on("OutputEnabled\(n)_OutputMedium\($0)") },
                       mediumPositions: mediumIndices.reduce(into: [Int: Int]()) { result, m in
                           if let position = Int(value("OutputEnabled\(n)_OutputMedium\(m)").trimmingCharacters(in: .whitespaces)), position > 0 { result[m] = position }
                       })
            }
            return group
        }
        self.init(groups: groups, sections: sections, problems: problems)
    }

    /// N when `text` is exactly `prefix` followed by a positive decimal number (case-insensitive prefix).
    private static func number(_ text: String, after prefix: String) -> Int? {
        guard text.count > prefix.count, text.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame,
              let n = Int(text.dropFirst(prefix.count)), n > 0 else { return nil }
        return n
    }
}
