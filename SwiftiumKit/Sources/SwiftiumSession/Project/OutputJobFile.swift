import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumModel

public enum OutputJobFile {
    /// Exclusive publication and canonical pooling are one operation; a created file is never deleted if opening fails.
    public static func create(at url: URL, settings: OutputJobGroupSettings? = nil, variantNames: [String]? = nil, store: DocumentStore = .shared) async throws -> OutputJobEditingSession {
        try await store.createOutputJob(at: url, settings: settings, variantNames: variantNames)
    }
    static func writeNew(at url: URL, settings: OutputJobGroupSettings?, variantNames: [String]?) async throws {
        let name = url.lastPathComponent
        guard url.pathExtension.lowercased() == "outjob", OutputJobText.isValidWindowsComponent(name) else {
            throw CommandError.invalidArgument("Choose a Windows-compatible filename ending in .OutJob")
        }
        let document = try await cancellableDetached { try OutputJobText.newJob(settings ?? .init(name: name), variantNames: variantNames) }
        try Task.checkCancellation()
        try await saveStaged(document.originalData, to: url, replacing: false) { staged in
            let parsed = try OutputJobText(data: staged, variantNames: variantNames)
            guard parsed.originalData == document.originalData, parsed.authoringIssue() == nil else { throw CommandError.refused(reason: "New output job verification failed") }
        }
    }
}

extension OutputJobText {
    /// The built-in templates' job, laid out like the owner's reference OutJob: media Production (Gerber X2, NC drill, the target),
    /// Assembly (BOM, pick and place) and Documentation (Publish: schematic PDF), writing under
    /// `Outputs\<date>_<project>_<revision>\{Fabrication,Assembly,Documentation}`. Outputs come from the native generators with
    /// placeholder sources, so the job fits any project. ODB++ (Production) and PCB Print "Assembly Drawings" (Documentation) are
    /// Altium-only: raw minimal records without layer lists, Altium fills its defaults (the runner skips them). ponytail: no generator
    /// writes them, so they cannot be edited per output (unsupportedGenerator); Altium accepts them.
    public static func defaultJob(named name: String) throws -> Self {
        var job = try newJob(.init(name: name))
        let edits: [OutputJobEdit] = [
            .renameMedium(medium: 1, "Production"), .addGeneratedFilesMedium(name: "Assembly", folder: ""),
            .addOutput(generator: .gerberX2, name: "Gerber X2 Files", source: nil, medium: 1), .addOutput(generator: .drill, name: "NC Drill Files", source: nil, medium: 1),
            .addOutput(generator: .bom, name: "Bill of Materials", source: nil, medium: 2), .addOutput(generator: .pickPlace, name: "Pick and Place", source: nil, medium: 2),
            .addOutput(generator: .schematicPDF, name: "Schematic Prints", source: nil, medium: nil),
        ]
        for edit in edits { job = try job.replacing(edit) }
        // The add-output path names its new Publish medium (3) PDF and writes Swiftium's folder keys; the reference job's medium name
        // and folder settings (keys as Altium saved them there) replace them.
        let text = String(decoding: job.originalData, as: UTF8.self)
        guard let settings = text.range(of: "[PublishSettings]"), text.contains("\nOutputMedium3=PDF\n") else { throw OutputJobWriteError.invalidText }
        let folder = "=CurrentDate+'_'+ProjectName+'_'+PRJ_Revision"
        func paths(_ m: Int, _ value: String, publish: Bool) -> String {
            "ReleaseManaged\(m)=0\nOutputBasePath\(m)=Outputs\\\nOutputPathMedia\(m)=\(folder)\nOutputPathMediaValue\(m)=\(folder)\nOutputPathOutputer\(m)=[Output Custom]\n"
                + "OutputPathOutputerPrefix\(m)=\nOutputPathOutputerValue\(m)=\(value)\nOutputFileName\(m)=\(publish ? "Schematics" : "")\n"
                + "OutputFileNameMulti\(m)=\(publish ? "" : "=OutputName")\nUseOutputNameForMulti\(m)=\(publish ? 1 : 0)\nOutputFileNameSpecial\(m)=\nOpenOutput\(m)=\(publish ? 0 : 1)\n"
        }
        let pdf = "PromptOverwrite3=1\nPublishMethod3=1\nFitSCHPrintSizeToDoc3=1\nFitPCBPrintSizeToDoc3=1\nGenerateNetsInfo3=1\nMarkPins3=1\nMarkNetLabels3=1\n"
            + "MarkPortsId3=1\nGenerateTOC3=1\nShowComponentParameters3=1\nGlobalBookmarks3=1\nPDFACompliance3=Disabled\nPDFVersion3=Default\n"
        let files = [1, 2].map { m in
            "OpenOutputs\(m)=1\nAddToProject\(m)=1\nTimestampFolder\(m)=0\nUseOutputName\(m)=0\nOpenODBOutput\(m)=0\nOpenGerberOutput\(m)=0\nOpenNCDrillOutput\(m)=0\nOpenIPCOutput\(m)=0\nEnableReload\(m)=0\n"
        }.joined()
        // Output 6 (ODB) takes position 3 on medium 1, output 7 (PCB Print) position 2 on medium 3; the other pairs are 0.
        func altiumOnly(_ n: Int, _ type: String, _ name: String, _ category: String, medium: Int, position: Int) -> String {
            "OutputType\(n)=\(type)\nOutputName\(n)=\(name)\nOutputCategory\(n)=\(category)\nOutputDocumentPath\(n)=[PCB Document 1]\nOutputVariantName\(n)=\nOutputEnabled\(n)=1\n"
                + (1...3).map { "OutputEnabled\(n)_OutputMedium\($0)=\($0 == medium ? position : 0)\n" }.joined() + "OutputDefault\(n)=0\n"
        }
        let extra = altiumOnly(6, "ODB", "ODB++ Files", "Fabrication", medium: 1, position: 3) + altiumOnly(7, "PCB Print", "Assembly Drawings", "Documentation", medium: 3, position: 2)
        let result = String(text[..<settings.lowerBound]).replacingOccurrences(of: "\nOutputMedium3=PDF\n", with: "\nOutputMedium3=Documentation\n") + extra
            + "[PublishSettings]\n" + paths(1, "Fabrication", publish: false) + paths(2, "Assembly", publish: false) + paths(3, "Documentation", publish: true) + pdf
            + "[GeneratedFilesSettings]\n" + files
        let parsed = try Self(data: Data(result.utf8))
        if let issue = parsed.authoringIssue() { throw OutputJobWriteError.unsupportedStructure(issue) }
        return parsed
    }

    /// A template's job bound to the project created from it. Altium resolves `[PCB Document 1]` only when it creates a
    /// project from a template, so a project must not keep it: an output on it (or with a configuration item on it) names the
    /// project's board, the form Altium writes in a saved project; without a board it is left unbound (empty, Altium's unset source).
    /// A Bill of Materials on `[Project Physical Documents]` moves to `[Project]` (Altium's "Project"); schematic prints keep it.
    public func bindingTemplateSources(board: String?) throws -> Self {
        let placeholder = "[PCB Document 1]", job = try OutputJob(data: originalData)
        var result = self
        for group in job.groups {
            let section = job.sections.first { $0.name.caseInsensitiveCompare("OutputGroup\(group.index)") == .orderedSame }
            for output in group.outputs {
                let configured = section?.entries.contains { $0.key.lowercased().hasPrefix("configuration\(output.index)_item") && $0.value.contains(placeholder) } == true
                if output.documentPath == placeholder || configured {
                    result = try result.replacing(.setSource(output: output.index, board ?? ""), group: group.index)
                } else if output.type == OutputJobGenerator.bom.rawValue, output.documentPath == "[Project Physical Documents]" {
                    result = try result.replacing(.setSource(output: output.index, "[Project]"), group: group.index)
                }
            }
        }
        return result
    }
}
