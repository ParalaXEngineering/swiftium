import Foundation

/// Original OutJob bytes, including encoding, whitespace and line terminators.
public struct OutputJobText: Sendable {
    /// Names that can become native filenames or folder components must also be usable on Windows.
    public static func isValidWindowsComponent(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        let base = name.split(separator: ".", omittingEmptySubsequences: false)[0].trimmingCharacters(in: .whitespaces).uppercased()
        let devices = ["CON", "PRN", "AUX", "NUL"] + ["COM", "LPT"].flatMap { prefix in (1...9).map { prefix + String($0) } + ["¹", "²", "³"].map { prefix + $0 } }
        return name == name.trimmingCharacters(in: .whitespaces) && !name.hasSuffix(".") && !devices.contains(base)
            && !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || "<>:\"/\\|?*".unicodeScalars.contains($0) })
    }
    public let originalData: Data
    public let variantNames: [String]?
    /// Keep the source code page even when an edit removes its last non-ASCII character.
    public let usesWindows1252: Bool
    /// The job's work-count key (`WorkCount`), kept by every edited value.
    public let document: DocumentID
    public init(originalData: Data, variantNames: [String]? = nil, usesWindows1252: Bool = false, document: DocumentID = DocumentID()) {
        self.originalData = originalData; self.variantNames = variantNames; self.usesWindows1252 = usesWindows1252; self.document = document
    }
}

public enum OutputJobEdit: Sendable {
    case setEnabled(output: Int, Bool)
    case setGroupVariant(String?)
    case setOutputVariant(output: Int, String?)
    case setSource(output: Int, String)
    case setGenerationSettings(output: Int, OutputGenerationSettings)
    case setGroup(OutputJobGroupSettings)
    /// `recordsFrom`: output whose PageOptions, configuration and PcbPrintPreferences records are copied (Duplicate); nil writes the generator's defaults.
    case addOutput(generator: OutputJobGenerator, name: String, source: String?, medium: Int?, recordsFrom: Int? = nil)
    case renameOutput(output: Int, String)
    case deleteOutput(Int)
    case moveOutput(output: Int, to: Int)
    case addGeneratedFilesMedium(name: String, folder: String)
    case renameMedium(medium: Int, String)
    case setGeneratedFilesFolder(medium: Int, String)
    case deleteMedium(Int)
    case moveMedium(medium: Int, to: Int)
    case setMediumOutputs(medium: Int, outputs: [Int])
    /// Moves one output to rank `to` (1-based) among the outputs positioned in `medium`; the medium's position values are only permuted.
    case moveInMedium(output: Int, medium: Int, to: Int)
}

public enum OutputJobWriteError: Error, Equatable, Sendable {
    case invalidText, missingOutputJobFile, missingGroup(Int), missingOutput(Int)
    case unknownVariant(String), invalidValue, ambiguousKey(String), missingMedium, positionOverflow
    case unsupportedStructure(String), unsupportedGenerator(String), unsupportedMedium(Int)
}
