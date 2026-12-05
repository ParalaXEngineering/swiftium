import Foundation

/// An Output Job (.OutJob) inspection snapshot. The file is Altium INI text: each `[OutputGroupN]` lists numbered output media
/// (`OutputMediumM`, `OutputMediumM_Type`) and outputs (`OutputTypeN`, `OutputNameN`, ... `OutputEnabledN_OutputMediumM`).
/// Only those keys are decoded; every section stays in `sections` exactly as written. Enable states and variants are edited through OutputJobText; nothing is run.
public struct OutputJob: Sendable, Codable {
    public static let supportedVersion = "1.0"
    public static func normalizedMediumName(_ value: String) -> String { value.trimmingCharacters(in: .whitespaces).lowercased() }
    public struct Medium: Sendable, Codable, Identifiable {
        public var index: Int
        public var name: String
        /// As written, e.g. Publish, GeneratedFiles, Printer.
        public var type: String
        public init(index: Int, name: String, type: String) { self.index = index; self.name = name; self.type = type }
        public var id: Int { index }
    }

    public struct Output: Sendable, Codable, Identifiable {
        public var index: Int
        public var type: String
        public var name: String
        public var category: String
        /// As written: a document path, `[Project Physical Documents]`, or empty.
        public var documentPath: String
        public var variantName: String
        public var enabled: Bool
        /// Indices of the group's media this output is enabled for.
        public var media: [Int]
        /// Positive native link values are positions within each medium, independent of output definition order.
        public var mediumPositions: [Int: Int]?
        public init(index: Int, type: String, name: String, category: String, documentPath: String, variantName: String, enabled: Bool, media: [Int], mediumPositions: [Int: Int]? = nil) { self.index = index; self.type = type; self.name = name; self.category = category; self.documentPath = documentPath; self.variantName = variantName; self.enabled = enabled; self.media = media; self.mediumPositions = mediumPositions }
        public var id: Int { index }
    }

    public struct Group: Sendable, Codable, Identifiable {
        /// The N of `[OutputGroupN]`.
        public var index: Int
        public var name: String
        public var description: String?
        public var targetMedium: String
        public var variantName: String
        /// `VariantScope`: 1 = the job's `VariantName` applies to every output (Altium's one-variant choice); 0 = each output's
        /// `OutputVariantName<n>`, empty meaning no variant (B1937); absent = the output's name, empty following `VariantName` (B1894).
        public var variantScope: Int?
        public var media: [Medium]
        public var outputs: [Output]
        /// The output's own variant choice as it applies: empty (the job's `VariantName`) under `VariantScope=1`, whose stored
        /// `OutputVariantName<n>` is stale (TI `Schematic PDF.OutJob` and OpenRex name variants their projects lack). Under 0 (Phaser's
        /// per-output job) an empty name is `[No Variations]`: Altium ran an empty Pick Place with no variant, job `VariantName=A`
        /// (B1937). Absent (Swiftium's and the templates' jobs, no named output in the corpus) keeps the name, empty following the job.
        public func ownVariant(_ output: Output) -> String {
            variantScope == 1 ? "" : variantScope == 0 && output.variantName.isEmpty ? "[No Variations]" : output.variantName
        }
        /// The variant name the output runs with (`[No Variations]` or empty: none).
        public func appliedVariant(_ output: Output) -> String { let own = ownVariant(output); return own.isEmpty ? variantName : own }
        public var targetMediumIndex: Int? { media.first { OutputJob.normalizedMediumName($0.name) == OutputJob.normalizedMediumName(targetMedium) }?.index }
        /// B212: the medium whose position decides an output's enable state (Altium 26.1.1 re-saves `OutputEnabled<n>` as a positive
        /// position there): the target medium, or nil without one and for a print output under a GeneratedFiles target (B63), which
        /// keeps the scalar `OutputEnabled<n>`; Altium's re-save clears such an enable.
        public func enableMedium(for outputType: String) -> Int? {
            guard let target = media.first(where: { $0.index == targetMediumIndex }) else { return nil }
            return OutputJobGenerator.printOutputTypes.contains(outputType) && target.type == "GeneratedFiles" ? nil : target.index
        }
        public init(index: Int, name: String, description: String? = nil, targetMedium: String, variantName: String, media: [Medium], outputs: [Output]) { self.index = index; self.name = name; self.description = description; self.targetMedium = targetMedium; self.variantName = variantName; self.media = media; self.outputs = outputs }
        public var id: Int { index }
    }

    public var groups: [Group]
    public var sections: [ProjectSection]
    public var problems: [String]
    public var fileVersion: String? { sections.first { $0.name.caseInsensitiveCompare("OutputJobFile") == .orderedSame }?.value("Version") }
    public var usesEvidencedSingleGroup: Bool { groups.count == 1 && groups[0].index == 1 }

    public init(groups: [Group], sections: [ProjectSection], problems: [String]) { self.groups = groups; self.sections = sections; self.problems = problems }
}
