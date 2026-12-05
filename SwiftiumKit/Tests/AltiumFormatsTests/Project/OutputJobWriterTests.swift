import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

@Suite struct OutputJobWriterTests {
    private let fixture = "[OutputJobFile]\nVersion=1.0\n[OutputGroup1]\nTargetOutputMedium=Folder\nVariantName=\nOutputMedium1=PDF\nOutputMedium2=Folder\nOutputType1=Gerber\nOutputName1=Gerber\nOutputVariantName1=\nOutputEnabled1=0\nOutputEnabled1_OutputMedium1=0\nOutputEnabled1_OutputMedium2=0\nConfiguration1_Item1=Record=GerberView|Opaque=A=B\nOutputType2=BOM\nOutputEnabled2=1\nOutputEnabled2_OutputMedium1=3\nOutputEnabled2_OutputMedium2=7\n"

    @Test func enableLinksToTargetInOutputOrderAndDisableClearsTheTargetPosition() throws {
        let original = try OutputJobText(data: Data(fixture.utf8))
        let next = try original.replacing(.setEnabled(output: 1, true))
        #expect(next.originalData == Data(fixture.replacingOccurrences(of: "OutputEnabled1=0", with: "OutputEnabled1=1").replacingOccurrences(of: "OutputEnabled1_OutputMedium2=0", with: "OutputEnabled1_OutputMedium2=1").utf8))
        let off = try next.replacing(.setEnabled(output: 1, false))
        #expect(off.originalData == original.originalData)
        #expect(try OutputJob(data: next.originalData).groups[0].outputs[0].enabled)
        let fallback = try OutputJobText(data: Data(fixture.replacingOccurrences(of: "TargetOutputMedium=Folder", with: "TargetOutputMedium=Absent").utf8)).replacing(.setEnabled(output: 1, true))
        #expect(String(decoding: fallback.originalData, as: UTF8.self).contains("OutputEnabled1_OutputMedium1=1"))
        // Only print outputs avoid GeneratedFiles (B63); a file output keeps joining a targeted Publish medium (OpenRex BOM).
        let publish = fixture.replacingOccurrences(of: "TargetOutputMedium=Folder", with: "TargetOutputMedium=PDF").replacingOccurrences(of: "OutputMedium1=PDF\n", with: "OutputMedium1=PDF\nOutputMedium1_Type=Publish\n")
        #expect(String(decoding: try OutputJobText(data: Data(publish.utf8)).replacing(.setEnabled(output: 1, true)).originalData, as: UTF8.self).contains("OutputEnabled1_OutputMedium1=1"))
    }

    @Test(arguments: [false, true]) func encodingWhitespaceBOMAndMissingKeys(crlf: Bool) throws {
        let newline = crlf ? "\r\n" : "\n"
        let text = "[OutputJobFile]\nVersion=1.0\n[OutputGroup1]\nVariantName = Old  \nOutputMedium1=PDF\nOutputType1=Print\nOutputName1=90°\nOutputEnabled1_OutputMedium1=2".replacingOccurrences(of: "\n", with: newline)
        for encoding in [String.Encoding.utf8, .windowsCP1252] {
            let bytes = try #require(text.data(using: encoding))
            let bom = encoding == .utf8 ? Data([0xEF, 0xBB, 0xBF]) : Data()
            let original = try OutputJobText(data: bom + bytes)
            #expect(original.originalData == bom + bytes)
            let changed = try original.replacing(.setGroupVariant("New")).replacing(.setOutputVariant(output: 1, "Production")).replacing(.setEnabled(output: 1, true))
            let expected = text.replacingOccurrences(of: "VariantName = Old  ", with: "VariantName = New  \(newline)VariantScope=0").replacingOccurrences(of: "OutputEnabled1_OutputMedium1=2", with: "OutputVariantName1=Production\(newline)OutputEnabled1=1\(newline)OutputEnabled1_OutputMedium1=2")
            #expect(changed.originalData == bom + (try #require(expected.data(using: encoding))))
            #expect(try OutputJob(data: changed.originalData).groups[0].outputs[0].variantName == "Production")
            #expect(try OutputJob(data: changed.originalData).groups[0].variantName == "New")
            let clear = try changed.replacing(.setGroupVariant(nil)).replacing(.setOutputVariant(output: 1, nil))
            #expect(String(data: clear.originalData.dropFirst(bom.count), encoding: encoding)?.contains("VariantName =   ") == true)
            #expect(try OutputJob(data: clear.originalData).groups[0].variantName.isEmpty)
        }
    }

    @Test func existingKeySpellingSpacingAndOtherGroupsStayUntouched() throws {
        let text = fixture.replacingOccurrences(of: "OutputEnabled1=0", with: "  oUtPuTeNaBlEd1 \t= \t0  ")
            + "[OutputGroup2]\nVariantName=\nOutputType1=Print\nOutputEnabled1=0\nOutputMedium1=PDF\nOutputEnabled1_OutputMedium1=9\n; untouched=A=B\n"
        let original = try OutputJobText(data: Data(text.utf8))
        let changed = try original.replacing(.setEnabled(output: 1, true), group: 2)
        let expected = text.replacingOccurrences(of: "OutputType1=Print\nOutputEnabled1=0", with: "OutputType1=Print\nOutputEnabled1=1")
        #expect(changed.originalData == Data(expected.utf8))
        let first = try original.replacing(.setEnabled(output: 1, true))
        #expect(String(decoding: first.originalData, as: UTF8.self).contains("  oUtPuTeNaBlEd1 \t= \t1  "))
        #expect(try OutputJob(data: first.originalData).groups[0].outputs[0].enabled)
        #expect(try first.replacing(.setEnabled(output: 1, false)).originalData == original.originalData) // B212: the target link returns to 0.
    }

    @Test(arguments: [String.Encoding.utf8, .windowsCP1252])
    func codePageSurvivesAnIntermediateASCIIEdit(_ encoding: String.Encoding) throws {
        let text = "[OutputJobFile]\n[OutputGroup1]\nVariantScope=0\nVariantName=90°"
        let original = try OutputJobText(data: #require(text.data(using: encoding)))
        let ascii = try original.replacing(.setGroupVariant("ASCII"))
        let restored = try ascii.replacing(.setGroupVariant("90°"))
        #expect(restored.originalData == original.originalData)
    }

    @Test func refusals() throws {
        #expect(throws: OutputJobWriteError.missingOutputJobFile) { try OutputJobText(data: Data("[Other]\n".utf8)) }
        for bytes in [Data([0xFF, 0xFE, 0, 0]), Data([0xEF, 0xBB, 0xBF, 0xFF])] {
            #expect(throws: OutputJobWriteError.invalidText) { try OutputJobText(data: bytes) }
        }
        let original = try OutputJobText(data: Data(fixture.utf8), variantNames: ["Production"])
        #expect(throws: OutputJobWriteError.missingOutput(99)) { try original.replacing(.setEnabled(output: 99, false)) }
        #expect(throws: OutputJobWriteError.missingOutput(0)) { try original.replacing(.setOutputVariant(output: 0, nil)) }
        #expect(throws: OutputJobWriteError.unknownVariant("Absent")) { try original.replacing(.setGroupVariant("Absent")) }
        #expect(throws: OutputJobWriteError.unknownVariant("Absent")) { try original.replacing(.setOutputVariant(output: 1, "Absent")) }
        #expect(throws: OutputJobWriteError.invalidValue) { try original.replacing(.setGroupVariant("A\nInjected=1")) }
        #expect(throws: OutputJobWriteError.invalidValue) { try original.replacing(.setOutputVariant(output: 1, " X")) }
        let valid = try original.replacing(.setGroupVariant("Production")).replacing(.setOutputVariant(output: 1, nil))
        #expect(try OutputJob(data: valid.originalData).groups[0].variantName == "Production")
        let duplicate = try OutputJobText(data: Data((fixture + "OutputEnabled1=0\n").utf8))
        #expect(throws: OutputJobWriteError.ambiguousKey("OutputEnabled1")) { try duplicate.replacing(.setEnabled(output: 1, true)) }
        let missing = try OutputJobText(data: Data("[OutputJobFile]\n[OutputGroup1]\nOutputType1=Print\nOutputEnabled1=0".utf8))
        #expect(throws: OutputJobWriteError.missingMedium) { try missing.replacing(.setEnabled(output: 1, true)) }
        #expect(throws: OutputJobWriteError.missingGroup(99)) { try original.replacing(.setGroupVariant(nil), group: 99) }
        let cp = try OutputJobText(data: #require(fixture.replacingOccurrences(of: "OutputName1=Gerber", with: "OutputName1=90°").data(using: .windowsCP1252)))
        #expect(throws: OutputJobWriteError.invalidText) { try cp.replacing(.setGroupVariant("装配")) }
    }

    /// B212 fix: re-enabling a middle output takes its old slot; without a free slot between neighbours it falls back to max+1.
    @Test func enableKeepsOutputOrderInTheTargetMedium() throws {
        func job(_ p: [Int]) -> String {
            "[OutputJobFile]\nVersion=1.0\n[OutputGroup1]\nTargetOutputMedium=PDF\nOutputMedium1=PDF\nOutputMedium1_Type=Publish\n"
                + p.enumerated().map { "OutputType\($0 + 1)=Gerber\nOutputEnabled\($0 + 1)=\($1 > 0 ? 1 : 0)\nOutputEnabled\($0 + 1)_OutputMedium1=\($1)\n" }.joined()
        }
        let original = try OutputJobText(data: Data(job([1, 2, 3]).utf8))
        let off = try original.replacing(.setEnabled(output: 2, false))
        #expect(String(decoding: off.originalData, as: UTF8.self) == job([1, 0, 3]))
        #expect(try off.replacing(.setEnabled(output: 2, true)).originalData == original.originalData)
        let tight = try OutputJobText(data: Data(job([1, 0, 2]).utf8)).replacing(.setEnabled(output: 2, true))
        #expect(String(decoding: tight.originalData, as: UTF8.self) == job([1, 3, 2]))
        // A stored non-positive position reads as disabled, so it never drives the slot (old code wrote -1, still disabled).
        let negative = try OutputJobText(data: Data(job([-2, 0, 1]).utf8)).replacing(.setEnabled(output: 2, true))
        #expect(String(decoding: negative.originalData, as: UTF8.self) == job([-2, 2, 1]))
    }

    /// B212: RO01 shape (Altium 26.1.1 re-save); Altium recomputes OutputEnabled<n> as "positive position in the target medium".
    @Test func enabledFollowsTheTargetMediumPosition() throws {
        let text = "[OutputJobFile]\nVersion=1.0\n[OutputGroup1]\nTargetOutputMedium=Files\nOutputMedium1=Files\nOutputMedium1_Type=GeneratedFiles\nOutputMedium2=PDF\nOutputMedium2_Type=Publish\n"
            + "OutputType1=Gerber X2\nOutputEnabled1=1\nOutputEnabled1_OutputMedium1=1\nOutputEnabled1_OutputMedium2=0\n"
            + "OutputType2=Gerber\nOutputEnabled2=1\nOutputEnabled2_OutputMedium1=2\nOutputEnabled2_OutputMedium2=0\n"
            + "OutputType5=Schematic Print\nOutputEnabled5=1\nOutputEnabled5_OutputMedium1=0\nOutputEnabled5_OutputMedium2=1\n"
        let original = try OutputJobText(data: Data(text.utf8))
        // Output 5 (print under the GeneratedFiles target) keeps the scalar: a known limit, Altium's re-save writes it as 0.
        #expect(try OutputJob(data: original.originalData).groups[0].outputs.map(\.enabled) == [true, true, true])
        let off = try original.replacing(.setEnabled(output: 2, false))
        #expect(String(decoding: off.originalData, as: UTF8.self) == text.replacingOccurrences(of: "OutputEnabled2=1\nOutputEnabled2_OutputMedium1=2", with: "OutputEnabled2=0\nOutputEnabled2_OutputMedium1=0"))
        #expect(try !OutputJob(data: off.originalData).groups[0].outputs[1].enabled)
        #expect(try original.hasSameOutputStructure(as: off))
        let on = try off.replacing(.setEnabled(output: 2, true))
        #expect(on.originalData == original.originalData)
        #expect(try OutputJob(data: on.originalData).groups[0].outputs[1].enabled && original.hasSameOutputStructure(as: on))
        // A stale scalar (pre-B212 Swiftium disable) reads as Altium does; enabling only rewrites the scalar.
        let stale = try OutputJobText(data: Data(text.replacingOccurrences(of: "OutputEnabled2=1", with: "OutputEnabled2=0").utf8))
        #expect(try OutputJob(data: stale.originalData).groups[0].outputs[1].enabled)
        #expect(try stale.replacing(.setEnabled(output: 2, true)).originalData == original.originalData)
        let printOff = try original.replacing(.setEnabled(output: 5, false))
        #expect(String(decoding: printOff.originalData, as: UTF8.self) == text.replacingOccurrences(of: "OutputEnabled5=1", with: "OutputEnabled5=0"))
        #expect(try !OutputJob(data: printOff.originalData).groups[0].outputs[2].enabled)
        #expect(try printOff.replacing(.setEnabled(output: 5, true)).originalData == original.originalData)
        let pdf = try OutputJobText(data: Data(text.replacingOccurrences(of: "TargetOutputMedium=Files", with: "TargetOutputMedium=PDF").utf8))
        #expect(try OutputJob(data: pdf.originalData).groups[0].outputs.map(\.enabled) == [false, false, true])
        // Moving an output within the target medium is still a structural change.
        let swapped = try OutputJobText(data: Data(text.replacingOccurrences(of: "OutputEnabled1_OutputMedium1=1", with: "OutputEnabled1_OutputMedium1=3").utf8))
        #expect(try !original.hasSameOutputStructure(as: swapped))
    }

    @Test func corpusMissingMediumPairPrecedesTrailingBlockKeys() throws {
        let url = Corpus.root.appending(path: "limesdr-usb-1v4/design/OutputJobs/ExportSchematic.OutJob")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("ExportSchematic.OutJob corpus unavailable") }
        let bytes = try Data(contentsOf: url), text = try #require(String(data: bytes, encoding: .utf8))
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        try #require(text.contains("OutputEnabled1_OutputMedium4=0\(newline)OutputDefault1=0\(newline)PageOptions1="))
        let job = try OutputJob(data: bytes), group = try #require(job.groups.first)
        let section = try #require(job.sections.first { $0.name == "OutputGroup1" })
        let maximum = group.outputs.compactMap { Int(section.value("OutputEnabled\($0.index)_OutputMedium2") ?? "") }.max() ?? 0
        for removeDefault in [false, true] {
            let original = removeDefault ? text.replacingOccurrences(of: "OutputDefault1=0\(newline)", with: "") : text
            let missing = original.replacingOccurrences(of: "OutputEnabled1_OutputMedium4=0\(newline)", with: "")
            let changed = try OutputJobText(data: Data(missing.utf8)).replacing(.setEnabled(output: 1, true))
            let expected = original.replacingOccurrences(of: "OutputEnabled1=0\(newline)", with: "OutputEnabled1=1\(newline)")
                .replacingOccurrences(of: "OutputEnabled1_OutputMedium2=0\(newline)", with: "OutputEnabled1_OutputMedium2=\(maximum + 1)\(newline)")
            #expect(changed.originalData == Data(expected.utf8))
            let reopened = try OutputJob(data: changed.originalData)
            #expect(reopened.groups[0].outputs[0].enabled && reopened.groups[0].outputs[0].media == [2])
        }
    }

}

extension OutputJobWriterTests {
    @Test func sourceRepairPatchesRecordAndEnvelopeAndPreservesOpaqueFields() throws {
        let text = "[OutputJobFile]\r\n[OutputGroup1]\r\nOutputType1=Gerber\r\nOutputDocumentPath1=C:\\old\\B.PcbDoc\r\nConfiguration1_Item1=Record=GerberView|DocumentPath=C:\\old\\B.PcbDoc|Opaque=a=b\r\n"
        let changed = try OutputJobText(data: Data(text.utf8)).replacing(.setSource(output: 1, "boards/B.PcbDoc"))
        #expect(String(decoding: changed.originalData, as: UTF8.self) == text.replacingOccurrences(of: "C:\\old\\B.PcbDoc", with: "boards/B.PcbDoc"))
        var settings = OutputGenerationSettings(); settings.folder = "exports"; settings.bomFormat = .xlsx; settings.template = "templates/BOM.xlsx"
        let saved = try changed.replacing(.setGenerationSettings(output: 1, settings))
        let job = try OutputJob(data: saved.originalData)
        let raw = try #require(job.sections.first { $0.name == "OutputGroup1" }?.value("SwiftiumSettings1"))
        #expect(try JSONDecoder().decode(OutputGenerationSettings.self, from: #require(Data(base64Encoded: raw))) == settings)
        #expect(String(decoding: saved.originalData, as: UTF8.self).contains("|Opaque=a=b\r\n"))
        #expect(throws: (any Error).self) { try saved.replacing(.setSource(output: 1, "A|Injected=True")) }
        settings.filename = "../project"
        #expect(throws: (any Error).self) { try saved.replacing(.setGenerationSettings(output: 1, settings)) }
    }
}
