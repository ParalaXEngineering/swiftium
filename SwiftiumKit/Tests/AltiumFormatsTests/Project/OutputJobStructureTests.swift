import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

@Suite struct OutputJobStructureTests {
    @Test func runtimeStructureIncludesOpaqueRecordsAndLinkOrderButKeepsScalarIdentity() throws {
        let source = try job(2)
        let scalar = try source.replacing(.setEnabled(output: 1, false))
        #expect(try source.hasSameOutputStructure(as: scalar))
        #expect(try !source.hasSameOutputStructure(as: source.replacing(.setOutputVariant(output: 2, "[No Variations]"))))
        let links = try source.replacing(.setMediumOutputs(medium: 1, outputs: [2, 1]))
        #expect(try !source.hasSameOutputStructure(as: links))
        let native = String(decoding: source.originalData, as: UTF8.self).replacingOccurrences(of: "Configuration1_Item1=Record=", with: "Configuration1_Item1=Opaque=7|Record=")
        let changedRecord = try OutputJobText(data: Data(native.utf8))
        #expect(try !source.hasSameOutputStructure(as: changedRecord))
        #expect(changedRecord.originalData == Data(native.utf8))
    }
    @Test func reservedDeviceComponentsRefuseWithoutMutatingNativeBytes() throws {
        let source = try job(1), bytes = source.originalData
        let devices = ["CON", "prn", "Aux", "NUL"] + ["COM", "lpt"].flatMap { prefix in (1...9).map { prefix + String($0) } + ["¹", "²", "³"].map { prefix + $0 } }
        for device in devices {
            for name in [device, device + ".txt", device + " .data"] {
                #expect(!OutputJobText.isValidWindowsComponent(name))
                for edit in [OutputJobEdit.addGeneratedFilesMedium(name: name, folder: "exports"), .renameMedium(medium: 1, name), .addOutput(generator: .bom, name: name, source: nil, medium: nil), .renameOutput(output: 1, name)] {
                    #expect(throws: OutputJobWriteError.invalidValue) { try source.replacing(edit) }
                    #expect(source.originalData == bytes)
                }
            }
        }
        for name in ["CONsole", "COM10", "NUL-device.txt", "Release Files"] { #expect(OutputJobText.isValidWindowsComponent(name)) }
        for name in ["", ".", "..", "Bad?", "Trailing.", "Leading ", "a/b"] { #expect(!OutputJobText.isValidWindowsComponent(name)) }
    }
    @Test(arguments: ["assembly", " ASSEMBLY "])
    func targetMatchingUsesTheSameNormalizationAsValidation(_ target: String) throws {
        let base = try job(1).replacing(.addGeneratedFilesMedium(name: "Assembly", folder: "assembly"))
        let raw = String(decoding: base.originalData, as: UTF8.self).replacingOccurrences(of: "TargetOutputMedium=Files", with: "TargetOutputMedium=" + target)
        let source = try OutputJobText(data: Data(raw.utf8))
        #expect(source.authoringIssue() == nil)
        let added = try source.replacing(.addOutput(generator: .bom, name: "Parts", source: nil, medium: nil))
        #expect(try parsed(added).outputs[1].mediumPositions == [2: 1])
        let renamed = try added.replacing(.renameMedium(medium: 2, "Review"))
        #expect(try parsed(renamed).targetMedium.trimmingCharacters(in: .whitespaces) == "Review")
        let deleted = try added.replacing(.deleteMedium(2))
        #expect(try parsed(deleted).targetMedium.trimmingCharacters(in: .whitespaces) == "Files")
        let unlinked = try added.replacing(.setMediumOutputs(medium: 2, outputs: []))
        let enabled = try unlinked.replacing(.setEnabled(output: 2, true))
        #expect(try parsed(enabled).outputs[1].mediumPositions == [2: 1])
    }
    private func job(_ count: Int = 3) throws -> OutputJobText {
        var text = try OutputJobText.newJob(.init(name: "Job", description: "Generated profile"))
        for index in 0..<count { text = try text.replacing(.addOutput(generator: .gerberX2, name: ["A", "B", "C"][index], source: "boards/Main.PcbDoc", medium: nil)) }
        return text
    }
    private func parsed(_ text: OutputJobText) throws -> OutputJob.Group { try #require(OutputJob(data: text.originalData).groups.first) }
    private func valueBytes(_ text: OutputJobText, _ key: String) throws -> Data {
        let lines = try OutputJobLines(text.originalData, usesWindows1252: text.usesWindows1252)
        let entry = try #require(lines.entries.first { $0.section == "outputgroup1" && $0.key == key.lowercased() })
        let body = lines.lines[entry.line].body, equals = try #require(body.firstIndex(of: 61))
        return Data(body[equals...])
    }
    /// An added Assembly or Drill output carries the corpus PcbPrintView/PcbPrintOut/PcbPrintLayer records (without them Altium generated
    /// nothing); a Duplicate keeps the native output's records.
    @Test func addedDrawingOutputsWritePrintRecordsAndDuplicateCopiesThem() throws {
        var text = try OutputJobText.newJob(.init(name: "Job", description: "", variant: nil, targetMedium: 1), variantNames: [])
        text = try text.replacing(.addOutput(generator: .assembly, name: "Asm", source: nil, medium: nil))
        text = try text.replacing(.addOutput(generator: .drillDrawing, name: "Drl", source: nil, medium: nil))
        func items(_ text: OutputJobText, _ n: Int) throws -> [String] {
            let lines = try OutputJobLines(text.originalData, usesWindows1252: false)
            return lines.entries.filter { $0.key.lowercased().hasPrefix("configuration\(n)_item") }.map(\.value)
        }
        let assembly = try items(text, 1), drill = try items(text, 2)
        #expect(assembly.map { $0.split(separator: "|").first { $0.hasPrefix("Record=") }! } == ["Record=PcbPrintView", "Record=PcbPrintOut", "Record=PcbPrintLayer", "Record=PcbPrintOut", "Record=PcbPrintLayer"])
        #expect(drill.count == 7 && drill[0].hasSuffix("Record=PcbPrintView"))
        let corpus = Corpus.root.appending(path: "limesdr-usb-1v4/design/OutputJobs/ExportAssemblyDrawings.OutJob")
        if FileManager.default.fileExists(atPath: corpus.path) {
            let native = try OutputJobLines(Data(contentsOf: corpus), usesWindows1252: false).entries
            func value(_ key: String) -> String? { native.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value }
            #expect(assembly[0] == value("Configuration1_Item1") && assembly[1] == value("Configuration1_Item2") && assembly[2] == value("Configuration1_Item3"))
            #expect(assembly[3] == value("Configuration2_Item2")?.replacingOccurrences(of: "Index=0", with: "Index=1"))
            #expect(assembly[4] == value("Configuration2_Item3")?.replacingOccurrences(of: "PrintOutIndex=0", with: "PrintOutIndex=1"))
        }
        text = try text.replacing(.addOutput(generator: .assembly, name: "Copy", source: nil, medium: nil, recordsFrom: 1))
        #expect(try items(text, 3) == assembly)
        #expect(try OutputJobLines(text.originalData, usesWindows1252: false).entries.contains { $0.key.lowercased() == "pageoptions3" && $0.value == OutputJobText.pageOptions })
    }
    /// ExportSTEP: an added output (GeneratedFiles medium) writes the TI corpus record's fields plus DocumentPath; renaming the
    /// TI job's ExportSTEP output (now an editable generator) changes its name line only, its record stays byte-exact.
    @Test func addedExportSTEPWritesTheCorpusRecordAndNativeOnesRoundTrip() throws {
        var text = try OutputJobText.newJob(.init(name: "Job", description: "", variant: nil, targetMedium: 1), variantNames: [])
        text = try text.replacing(.addOutput(generator: .exportSTEP, name: "Export STEP", source: nil, medium: nil))
        let group = try parsed(text)
        #expect(group.outputs.map(\.type) == ["ExportSTEP"] && group.outputs[0].category == "Export" && group.media.map(\.type) == ["GeneratedFiles"] && group.outputs[0].mediumPositions?[1] == 1)
        let items = try OutputJobLines(text.originalData, usesWindows1252: false).entries.filter { $0.key.lowercased().hasPrefix("configuration1_item") }.map(\.value)
        #expect(items.count == 1)
        let fields = items[0].components(separatedBy: "|")
        #expect(fields.first == "Record=ExportSTEPView" && fields.contains("DocumentPath=[PCB Document 1]"))
        let corpus = Corpus.root.appending(path: "ti-tmds62levm/design/Common Documentation.OutJob")
        guard FileManager.default.fileExists(atPath: corpus.path) else { return }
        let data = try Data(contentsOf: corpus)
        let native = try #require(OutputJob(data: data).sections.first { $0.name == "OutputGroup1" }?.value("Configuration4_Item1"))
        #expect(fields.filter { !$0.hasPrefix("DocumentPath=") } == native.components(separatedBy: "|"))
        let edited = try OutputJobText(data: data).replacing(.renameOutput(output: 4, "STEP Renamed"))
        let before = String(decoding: data, as: UTF8.self).components(separatedBy: "\n"), after = String(decoding: edited.originalData, as: UTF8.self).components(separatedBy: "\n")
        #expect(before.count == after.count && zip(before, after).filter { $0 != $1 }.map(\.1).map { $0.trimmingCharacters(in: .newlines) } == ["OutputName4=STEP Renamed"])
        #expect(after.contains { $0.hasPrefix("Configuration4_Item1=" + native) })
    }
    /// B1867: Duplicate (`recordsFrom`) copies the original's configuration record, not Swiftium's defaults: a Phaser ExportSTEP
    /// output (pad hole flags False) and a goomba Pick Place output.
    @Test(arguments: [("fixtures/design/sinara-hw_Phaser/Panel/Panel_Phaser_Baseband.OutJob", 4, OutputJobGenerator.exportSTEP),
                      ("goomba-sb0041b/design/reference_gen.OutJob", 5, .pickPlace)])
    func duplicateCopiesTheOriginalConfigurationRecord(path: String, output: Int, generator: OutputJobGenerator) throws {
        let corpus = Corpus.root.appending(path: path)
        guard FileManager.default.fileExists(atPath: corpus.path) else { return }
        let text = try OutputJobText(data: Data(contentsOf: corpus))
        let n = try parsed(text).outputs.count + 1
        let copy = try text.replacing(.addOutput(generator: generator, name: "Copy", source: nil, medium: nil, recordsFrom: output))
        func records(_ text: OutputJobText, _ k: Int) throws -> [String] {
            try OutputJobLines(text.originalData, usesWindows1252: false).entries.filter { $0.key.lowercased().hasPrefix("configuration\(k)_") }.map(\.value)
        }
        let original = try records(text, output)
        #expect(!original.isEmpty && original[1].contains(generator == .pickPlace ? "Record=PickPlaceView" : "IncludeFreePadHoles=False"))
        #expect(try records(copy, n) == original)
    }
    @Test func generatedProfileHasOneGroupAndEverySupportedGeneratorKeepsSeparateNativeRecords() throws {
        var text = try OutputJobText.newJob(.init(name: "Job", description: "Production", variant: "Build", targetMedium: 1), variantNames: ["Build"])
        #expect(try OutputJob(data: text.originalData).fileVersion == "1.0")
        #expect(try parsed(text).description == "Production" && parsed(text).variantName == "Build")
        for generator in OutputJobGenerator.allCases { text = try text.replacing(.addOutput(generator: generator, name: generator.displayName, source: nil, medium: nil)) }
        let group = try parsed(text)
        #expect(group.outputs.map(\.type) == OutputJobGenerator.allCases.map(\.rawValue))
        // B63: Schematic Print, Assembly and Drill (prints) go to an added Publish "PDF" medium, never the GeneratedFiles one.
        #expect(group.media.map(\.name) == ["Files", "PDF"] && group.media.map(\.type) == ["GeneratedFiles", "Publish"])
        #expect(group.outputs.map { $0.mediumPositions?[1] } == [1, 2, 3, 4, nil, 5, 6, nil, nil, 7] && group.outputs.map { $0.mediumPositions?[2] } == [nil, nil, nil, nil, 1, nil, nil, 2, 3, nil])
        let sections = try OutputJob(data: text.originalData).sections
        let publish = try #require(sections.first { $0.name == "PublishSettings" }), generated = try #require(sections.first { $0.name == "GeneratedFilesSettings" })
        #expect(publish.value("OutputPathMedia1") == "[Media Name]" && publish.value("OutputPathOutputer1") == "[Output Type]" && publish.value("PublishMethod2") == "0")
        #expect(generated.value("RelativeOutputPath1") == "Project Outputs" && generated.value("OutputPathMedia1") == nil && generated.value("OutputPathOutputer1") == nil)
        let more = try text.replacing(.addOutput(generator: .schematicPDF, name: "Sheets", source: nil, medium: nil))
        #expect(try parsed(more).media.count == 2 && parsed(more).outputs[10].mediumPositions == [2: 4])
        #expect(throws: OutputJobWriteError.unsupportedStructure("Schematic Print outputs need a Publish medium; medium 1 is GeneratedFiles")) { try text.replacing(.addOutput(generator: .schematicPDF, name: "X", source: nil, medium: 1)) }
        #expect(throws: OutputJobWriteError.unsupportedStructure("BOM_PartType outputs need a GeneratedFiles medium; medium 2 is Publish")) { try text.replacing(.addOutput(generator: .bom, name: "X", source: nil, medium: 2)) }
        #expect(throws: (any Error).self) { try text.replacing(.setMediumOutputs(medium: 1, outputs: [5])) }
        let unlinked = String(decoding: text.originalData, as: UTF8.self).replacingOccurrences(of: "OutputEnabled5_OutputMedium2=1", with: "OutputEnabled5_OutputMedium2=0").replacingOccurrences(of: "OutputEnabled5=1", with: "OutputEnabled5=0")
        // B212 limit: under the GeneratedFiles target a print output keeps the scalar enable (pre-B212), which Altium's re-save drops.
        let relinked = try OutputJobText(data: Data(unlinked.utf8)).replacing(.setEnabled(output: 5, true))
        #expect(try parsed(relinked).outputs[4].mediumPositions == [2: 1] && parsed(relinked).outputs[4].enabled)
        let publishTarget = unlinked.replacingOccurrences(of: "TargetOutputMedium=Files", with: "TargetOutputMedium=PDF")
        #expect(try parsed(OutputJobText(data: Data(publishTarget.utf8)).replacing(.setEnabled(output: 5, true))).outputs[4].mediumPositions == [2: 1])
        let stale = unlinked.replacingOccurrences(of: "OutputEnabled5_OutputMedium1=0", with: "OutputEnabled5_OutputMedium1=7")
        #expect(throws: OutputJobWriteError.unsupportedStructure("Schematic Print is linked to GeneratedFiles medium 1, which is disabled; link it to a Publish medium instead")) { try OutputJobText(data: Data(stale.utf8)).replacing(.setEnabled(output: 5, true)) }
        let taken = try OutputJobText.newJob(.init(name: "Job")).replacing(.renameMedium(medium: 1, "PDF")).replacing(.addOutput(generator: .schematicPDF, name: "Sheets", source: nil, medium: nil))
        #expect(try parsed(taken).media.map(\.name) == ["PDF", "PDF 2"])
        #expect(text.authoringIssue() == nil)
        #expect(!String(decoding: text.originalData, as: UTF8.self).contains("SwiftiumSettings"))
        let cleared = try text.replacing(.setGroup(.init(name: "Renamed", description: "Updated", targetMedium: 1)))
        #expect(try parsed(cleared).name == "Renamed" && parsed(cleared).variantName == "[No Variations]")
    }
    @Test func gappedNativePositionsStayEditableAndKeepTheirGaps() throws {
        // Altium 26.1.1 leaves medium 1 positions 1, 3 after disabling output 2.
        let raw = String(decoding: try job().originalData, as: UTF8.self).replacingOccurrences(of: "OutputEnabled2_OutputMedium1=2", with: "OutputEnabled2_OutputMedium1=0").replacingOccurrences(of: "OutputEnabled2=1", with: "OutputEnabled2=0")
        let source = try OutputJobText(data: Data(raw.utf8))
        #expect(source.authoringIssue() == nil)
        let renamed = try source.replacing(.renameOutput(output: 3, "Z"))
        #expect(String(decoding: renamed.originalData, as: UTF8.self) == raw.replacingOccurrences(of: "OutputName3=C", with: "OutputName3=Z"))
        #expect(try parsed(source.replacing(.moveOutput(output: 3, to: 1))).outputs.map { $0.mediumPositions?[1] } == [3, 1, nil])
        #expect(try parsed(source.replacing(.deleteOutput(1))).outputs.map { $0.mediumPositions?[1] } == [nil, 2])
        #expect(try parsed(source.replacing(.addOutput(generator: .drill, name: "D", source: nil, medium: nil))).outputs[3].mediumPositions == [1: 4])
    }
    @Test func moveInMediumPermutesPositionsKeepsGapsAndRefusesUnpositionedOutputs() throws {
        // Positions 1, 3, 5 in medium 1 with output 2 disabled in between: gaps stay, only the moved span's values change.
        var raw = String(decoding: try job().originalData, as: UTF8.self)
        raw = raw.replacingOccurrences(of: "OutputEnabled2_OutputMedium1=2", with: "OutputEnabled2_OutputMedium1=3").replacingOccurrences(of: "OutputEnabled3_OutputMedium1=3", with: "OutputEnabled3_OutputMedium1=5")
        let source = try OutputJobText(data: Data(raw.utf8))
        func positions(_ text: OutputJobText) throws -> [Int?] { try parsed(text).outputs.map { $0.mediumPositions?[1] } }
        #expect(try positions(source) == [1, 3, 5])
        let moved = try source.replacing(.moveInMedium(output: 3, medium: 1, to: 1))
        #expect(try positions(moved) == [3, 5, 1])
        #expect(String(decoding: moved.originalData, as: UTF8.self) == raw.replacingOccurrences(of: "OutputEnabled1_OutputMedium1=1", with: "OutputEnabled1_OutputMedium1=3").replacingOccurrences(of: "OutputEnabled2_OutputMedium1=3", with: "OutputEnabled2_OutputMedium1=5").replacingOccurrences(of: "OutputEnabled3_OutputMedium1=5", with: "OutputEnabled3_OutputMedium1=1"))
        #expect(try source.replacing(.moveInMedium(output: 2, medium: 1, to: 2)).originalData == source.originalData)
        #expect(try !source.hasSameOutputStructure(as: moved))
        // A disabled output (position 0) has no rank: refuse, and so for a rank out of range or an unknown medium.
        let disabled = try source.replacing(.setEnabled(output: 2, false))
        for edit in [OutputJobEdit.moveInMedium(output: 2, medium: 1, to: 1), .moveInMedium(output: 1, medium: 1, to: 3), .moveInMedium(output: 1, medium: 1, to: 0), .moveInMedium(output: 1, medium: 9, to: 1), .moveInMedium(output: 9, medium: 1, to: 1)] {
            #expect(throws: (any Error).self) { try disabled.replacing(edit) }
        }
        // Another medium's positions are untouched.
        let two = try source.replacing(.addGeneratedFilesMedium(name: "Assembly", folder: "assembly")).replacing(.setMediumOutputs(medium: 2, outputs: [1, 2]))
        let reordered = try two.replacing(.moveInMedium(output: 2, medium: 2, to: 1))
        #expect(try parsed(reordered).outputs.map { $0.mediumPositions?[2] } == [2, 1, nil] && positions(reordered) == [1, 3, 5])
    }
    @Test func definitionAndMediumOrdersAreIndependentAndMatrixStaysComplete() throws {
        var text = try job()
        text = try text.replacing(.setEnabled(output: 2, false))
        text = try text.replacing(.addGeneratedFilesMedium(name: "Assembly", folder: "assembly"))
        text = try text.replacing(.setMediumOutputs(medium: 2, outputs: [3, 1]))
        text = try text.replacing(.moveOutput(output: 1, to: 3))
        var group = try parsed(text)
        #expect(group.outputs.map(\.name) == ["B", "C", "A"])
        #expect(group.outputs.map { $0.mediumPositions?[1] } == [nil, 3, 1])
        #expect(group.outputs.map { $0.mediumPositions?[2] } == [nil, 1, 2])
        #expect(!group.outputs[0].enabled)
        text = try text.replacing(.deleteOutput(2))
        group = try parsed(text)
        #expect(group.outputs.map(\.name) == ["B", "A"] && group.outputs.map { $0.mediumPositions?[2] } == [nil, 1])
        text = try text.replacing(.moveMedium(medium: 2, to: 1)).replacing(.renameMedium(medium: 2, "Fabrication"))
        group = try parsed(text)
        #expect(group.media.map(\.name) == ["Assembly", "Fabrication"] && group.targetMedium == "Fabrication")
        #expect(group.outputs[0].mediumPositions?[2] == nil && group.outputs[1].mediumPositions?[2] == 1)
        text = try text.replacing(.setGeneratedFilesFolder(medium: 1, "new assembly"))
        #expect(try OutputJob(data: text.originalData).sections.first { $0.name == "GeneratedFilesSettings" }?.value("RelativeOutputPath1") == "new assembly")
        text = try text.replacing(.deleteMedium(1)).replacing(.deleteMedium(1))
        group = try parsed(text)
        #expect(group.media.isEmpty && group.targetMedium.isEmpty && group.outputs.allSatisfy { !$0.enabled })
        #expect(text.authoringIssue() == nil)
    }
    @Test(arguments: [String.Encoding.utf8, .windowsCP1252], ["\n", "\r\n"])
    func reindexingKeepsOpaqueNativeValuesCodePageAndUnrelatedBytes(encoding: String.Encoding, newline: String) throws {
        let base = try job(2)
        var raw = String(decoding: base.originalData, as: UTF8.self)
        raw = raw.replacingOccurrences(of: "OutputName1=A", with: "  oUtPuTnAmE1 = 90°  ")
            .replacingOccurrences(of: "[PublishSettings]", with: "PageOptions1=Record=PageOptions|Scale=7|Opaque=OutputType1=9\nPcbPrintPreferences1=Mechanical3=True|V7_M7.Name=keep\nSwiftiumSettings1=OpaqueBase64WithNumbers1234\nVendorText=Unrelated 90° and7\n[PublishSettings]")
        raw = raw.replacingOccurrences(of: "\n", with: newline)
        let source = try OutputJobText(data: #require(raw.data(using: encoding)))
        let originalRecord = try valueBytes(source, "Configuration1_Item1"), options = try valueBytes(source, "PageOptions1"), preferences = try valueBytes(source, "PcbPrintPreferences1")
        let changed = try source.replacing(.moveOutput(output: 1, to: 2))
        #expect(try valueBytes(changed, "Configuration2_Item1") == originalRecord)
        #expect(try valueBytes(changed, "PageOptions2") == options)
        #expect(try valueBytes(changed, "PcbPrintPreferences2") == preferences)
        #expect(try valueBytes(changed, "SwiftiumSettings2") == valueBytes(source, "SwiftiumSettings1"))
        #expect(changed.originalData.range(of: try #require(("VendorText=Unrelated 90° and7" + newline).data(using: encoding))) != nil)
        #expect(changed.originalData.range(of: try #require(("  oUtPuTnAmE2 = 90°  " + newline).data(using: encoding))) != nil)
        #expect(try changed.replacing(.moveOutput(output: 2, to: 1)).originalData == source.originalData)
        let ascii = try changed.replacing(.renameOutput(output: 2, "ASCII"))
        #expect(ascii.usesWindows1252 == (encoding == .windowsCP1252))
        if encoding == .windowsCP1252 { #expect(throws: OutputJobWriteError.invalidText) { try ascii.replacing(.renameOutput(output: 2, "装配")) } }
    }
    @Test func appendPreservesOpaqueIndexedBlocksButAffectedRenumberingRefuses() throws {
        let base = try job(2), raw = String(decoding: base.originalData, as: UTF8.self).replacingOccurrences(of: "[PublishSettings]", with: "Configuration1_Unknown=Opaque 7\nVendorIndexed1=Keep\n[PublishSettings]")
        let source = try OutputJobText(data: Data(raw.utf8))
        let appended = try source.replacing(.addOutput(generator: .drill, name: "Drill", source: nil, medium: nil))
        #expect(String(decoding: appended.originalData, as: UTF8.self).contains("Configuration1_Unknown=Opaque 7\nVendorIndexed1=Keep\n"))
        #expect(throws: (any Error).self) { try source.replacing(.moveOutput(output: 1, to: 2)) }
        #expect(throws: (any Error).self) { try source.replacing(.deleteOutput(1)) }
        #expect(source.originalData == Data(raw.utf8))
    }
    @Test func ambiguousIncompleteOverflowAndUnsupportedDependenciesNeverMutate() throws {
        let base = try job(2), text = String(decoding: base.originalData, as: UTF8.self)
        let invalid = [
            text.replacingOccurrences(of: "[PublishSettings]", with: "OutputName1=Duplicate\n[PublishSettings]"),
            text.replacingOccurrences(of: "OutputEnabled1_OutputMedium1=1\n", with: ""),
            text.replacingOccurrences(of: "OutputEnabled1_OutputMedium1=1", with: "OutputEnabled1_OutputMedium1=\(Int.max)"),
            text.replacingOccurrences(of: "OutputEnabled2_OutputMedium1=2", with: "OutputEnabled2_OutputMedium1=1"),
            text.replacingOccurrences(of: "OutputType2=", with: "OutputType3="),
            text + "[OutputGroup2]\nName=Other\n",
            text.replacingOccurrences(of: "Version=1.0", with: "Version=2.0")
        ]
        for raw in invalid {
            let source = try OutputJobText(data: Data(raw.utf8))
            #expect(throws: (any Error).self) { try source.replacing(.addOutput(generator: .drill, name: "Drill", source: nil, medium: nil)) }
            #expect(source.originalData == Data(raw.utf8))
        }
        for order in [[1, 1], [0], [99], [1, 2, 3]] { #expect(throws: (any Error).self) { try base.replacing(.setMediumOutputs(medium: 1, outputs: order)) } }
        let unknown = try OutputJobText(data: Data(text.replacingOccurrences(of: "_Type=GeneratedFiles", with: "_Type=FutureMedium").utf8))
        #expect(throws: OutputJobWriteError.unsupportedMedium(1)) { try unknown.replacing(.renameMedium(medium: 1, "Other")) }
        let appended = try unknown.replacing(.addGeneratedFilesMedium(name: "Local", folder: "local"))
        #expect(throws: OutputJobWriteError.unsupportedMedium(1)) { try appended.replacing(.moveMedium(medium: 2, to: 1)) }
        #expect(throws: (any Error).self) { try base.replacing(.addOutput(generator: .bom, name: "BOM", source: "A.SchDoc", medium: nil)) }
    }
    @Test func sourceRepairAddsMissingKnownRecordPathWithoutChangingNativeFields() throws {
        let base = try job(1), text = String(decoding: base.originalData, as: UTF8.self).replacingOccurrences(of: "|DocumentPath=boards/Main.PcbDoc", with: "")
        let source = try OutputJobText(data: Data(text.utf8)), changed = try source.replacing(.setSource(output: 1, "sheets/Board.PcbDoc"))
        #expect(try parsed(changed).outputs[0].documentPath == "sheets/Board.PcbDoc")
        #expect(try OutputJob(data: changed.originalData).sections.first { $0.name == "OutputGroup1" }?.value("Configuration1_Item1") == "Record=GerberX2View|GerberUnit=Metric|NumberOfDecimals=5|DocumentPath=sheets/Board.PcbDoc")
    }
}
