import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

@Suite struct ProjectVariantWritingTests {
    @Test func maximumVariantIndexRefusesCreationWithoutChangingBytes() throws {
        let data = Data("[Design]\r\n[ProjectVariant\(Int.max)]\r\nDescription=Existing\r\nVariationCount=0\r\nParamVariationCount=0\r\n".utf8)
        let project = try ProjectDocument(data: data)
        #expect(throws: LibraryError.self) { try project.creatingVariant("New") }
        do {
            _ = try project.creatingVariant("Copy", copying: "Existing")
            Issue.record("Expected exhausted variant index")
        } catch LibraryError.unsupported(let reason) { #expect(reason == "Variant section index exhausted") }
        #expect(project.preservingData() == data)
        #expect(try ProjectDocument(data: data).variantNames == ["Existing"])
    }

    /// TI corpus shape: `[ProjectVariant1] ParameterCount=1` followed by `[Parameter2_1] Name=DNI Value=01`.
    @Test func variantParameterSectionsDecodeByPositionAndSurviveWrites() throws {
        let text = "[Design]\r\n[Parameter1]\r\nName=Build\r\nValue=project\r\n[ProjectVariant1]\r\nDescription=Lite\r\nParameterCount=2\r\nVariationCount=0\r\nParamVariationCount=0\r\n\r\n[Parameter2_1]\r\nName=DNI\r\nValue=01\r\n\r\n[Parameter2_2]\r\nName=build\r\nValue=lite\r\n\r\n[Configuration1]\r\nName=Sources\r\n"
        let project = try ProjectDocument(data: Data(text.utf8))
        let lite = try project.variant(named: "Lite")
        #expect(lite.parameters == ["DNI": "01", "BUILD": "lite"])
        #expect(lite.issues.isEmpty)
        #expect(project.parameters == ["BUILD": "project"])
        let created = try project.creatingVariant("Full")
        #expect(try created.variant(named: "Lite").parameters == lite.parameters)
        #expect(try created.variant(named: "Full").parameters.isEmpty)
        let renamed = try created.renamingVariant("Lite", to: "Small")
        #expect(try renamed.variant(named: "Small").parameters == lite.parameters)
        #expect(try project.replacingParameters([.init(name: "Build", value: "edited", section: "Parameter1")]).variant(named: "Lite").parameters == lite.parameters)
        #expect(throws: LibraryError.self) { try project.deletingVariant("Lite") }
        #expect(throws: LibraryError.self) { try project.creatingVariant("Copy", copying: "Lite") }
        let short = try ProjectDocument(data: Data(text.replacingOccurrences(of: "ParameterCount=2", with: "ParameterCount=3").utf8))
        #expect(try short.variant(named: "Lite").issues == ["Variant Lite: ParameterCount 3, 2 variant parameters decoded"])
        // Parameter sections still attach to the variant when the declared count is 0: refuse rather than orphan them.
        let zero = try ProjectDocument(data: Data(text.replacingOccurrences(of: "ParameterCount=2", with: "ParameterCount=0").utf8))
        #expect(throws: LibraryError.self) { try zero.deletingVariant("Lite") }
        #expect(throws: LibraryError.self) { try zero.creatingVariant("Copy", copying: "Lite") }
    }

    private func corpus(_ path: String) throws -> URL {
        let file = Corpus.root.appending(path: path)
        guard FileManager.default.isReadableFile(atPath: file.path) else { try Test.cancel("Variant corpus unavailable") }
        return file
    }
    @Test(arguments: [false, true]) func nativeStyleRowsKeysUnknownsAndEncoding(_ utf8: Bool) throws {
        let text = "[Design]\r\nCurrentVariant=Lite\r\n[ProjectVariant1]\r\nUniqueId=ABC\r\nDescription=Lite\r\nAllowFabrication=0\r\nParameterCount=0\r\nVariationCount=1\r\nVariation1=Designator=R1_CH2|UniqueId=\\2CHANNEL1\\PART0001|Kind=1|AlternatePart= |Future=keep\r\nParamVariation1=ParameterName=Comment|VariantValue=10k|Future=opaque\r\nParamDesignator1=R1_CH2\r\nParamVariationCount=1\r\nFuture=é\r\n\r\n[Unknown]\r\nPreserve=entirely\r\n"
        let data = (utf8 ? Data([239,187,191]) : Data()) + text.data(using: utf8 ? .utf8 : .windowsCP1252)!
        let original = try ProjectDocument(data: data)
        let fitted = try original.fittingVariant("Lite", designator: "R1_CH2", path: "\\2CHANNEL1\\PART0001", kind: 0)
        let expected = text.replacingOccurrences(of: "|Kind=1|", with: "|Kind=0|")
        #expect(fitted.originalData == (utf8 ? Data([239,187,191]) : Data()) + expected.data(using: utf8 ? .utf8 : .windowsCP1252)!)
        #expect(try fitted.variant(named: "Lite").notFittedPaths.isEmpty)
        #expect(try fitted.fittingVariant("Lite", designator: "R1_CH2", path: "\\2CHANNEL1\\PART0001", kind: 1).originalData == data)
        let changed = try original.varyingParameter("Lite", designator: "R1_CH2", parameter: "Comment", value: "20k=±1%")
        #expect(try changed.variant(named: "Lite").parameterVariations["R1_CH2"]?["Comment"] == "20k=±1%")
        #expect(changed.sections.first { $0.name == "ProjectVariant1" }?.value("Future") == "é")
        #expect(changed.originalData.suffix(32) == original.originalData.suffix(32))
        let renamed = try changed.renamingVariant("Lite", to: "New")
        #expect(renamed.sections[0].value("CurrentVariant") == "New")
        let copy = try renamed.creatingVariant("Copy", copying: "New")
        #expect(try copy.variant(named: "Copy").notFittedPaths == ["\\2CHANNEL1\\PART0001"])
        let deleted = try copy.deletingVariant("New")
        #expect(deleted.variantNames == ["Copy"])
        #expect(deleted.sections[0].value("CurrentVariant") == nil)
    }
    @Test func generatedRowsReopenWithAltiumKeysAndOrdering() throws {
        var project = try ProjectDocument.newProject().creatingVariant("Lite")
        project = try project.fittingVariant("Lite", designator: "R1", path: "\\PART0001", kind: 1)
        project = try project.varyingParameter("Lite", designator: "R1", parameter: "Comment", value: "10k")
        let section = try #require(project.sections.first { $0.name == "ProjectVariant1" })
        #expect(section.entries.map(\.key) == ["UniqueID", "Description", "AllowFabrication", "ParameterCount", "VariationCount", "Variation1", "ParamVariation1", "ParamDesignator1", "ParamVariationCount"])
        #expect(section.value("Variation1") == "Designator=R1|UniqueId=\\PART0001|Kind=1|AlternatePart= ")
        #expect(section.value("ParamVariation1") == "ParameterName=Comment|VariantValue=10k")
        let reopened = try ProjectDocument(data: project.preservingData())
        #expect(try reopened.variant(named: "Lite").parameterVariations == ["R1": ["Comment": "10k"]])
        #expect(try reopened.varyingParameter("Lite", designator: "R1", parameter: "Comment", value: nil).variant(named: "Lite").parameterVariationCount == 0)
    }
    @Test func altiumOpenRexSectionDiffAndOwnReader() throws {
        let file = try corpus("openrex-v1i1/design/OpenRex_V1I1.PrjPcb")
        let original = try Data(contentsOf: file), project = try ProjectDocument(data: original)
        let section = try #require(project.sections.first { $0.name == "ProjectVariant1" })
        let raw = try #require(section.value("Variation1"))
        let fitted = try project.fittingVariant("Production", designator: "R104", path: "\\UROSOXFT", kind: 0)
        let before = try #require(raw.data(using: .utf8)), after = try #require(raw.replacingOccurrences(of: "|Kind=1|", with: "|Kind=0|").data(using: .utf8))
        var expected = original
        let range = try #require(expected.range(of: before)); expected.replaceSubrange(range, with: after)
        #expect(fitted.originalData == expected)
        #expect(try fitted.fittingVariant("Production", designator: "R104", path: "\\UROSOXFT", kind: 1).originalData == original)
        #expect(!(try ProjectDocument(data: fitted.originalData).variant(named: "Production").notFittedPaths.contains("\\UROSOXFT")))
        #expect(try Data(contentsOf: file) == original)
    }
    @Test func nativeAlternateAndParameterBytes() throws {
        let file = try Corpus.removed("odriverobotics_ODriveHardware/v3/two_ax_PCB.PrjPcb")
        let project = try ProjectDocument(contentsOf: file)
        let native = try #require(project.sections.first { $0.name == "ProjectVariant1" })
        let changed = try project.varyingParameter("48V", designator: "C11", parameter: "Comment", value: "alternate")
        let originalRow = try #require(native.value("ParamVariation1"))
        var expected = project.originalData
        let before = try #require(originalRow.data(using: .utf8)), range = try #require(expected.range(of: before))
        expected.replaceSubrange(range, with: Data("ParameterName=Comment|VariantValue=alternate".utf8))
        #expect(changed.originalData == expected)
        #expect(try ProjectDocument(data: changed.originalData).variant(named: "48V").parameterVariations["C11"]?["Comment"] == "alternate")
        let alternate = try #require(project.variant(named: "48V").alternates["\\PPLLJTWG"])
        let restored = try project.fittingVariant("48V", designator: "C11", path: "\\PPLLJTWG", kind: 2, alternate: alternate)
        #expect(restored.originalData == project.originalData)
    }
    @Test func insertingParameterCreatesFittedRowAndPreservesNativeComponentOrder() throws {
        let project = try ProjectDocument.newProject().creatingVariant("Lite")
            .varyingParameter("Lite", designator: "R1", parameter: "Comment", value: "10k", path: "\\PART0001")
        let section = try #require(project.sections.first { $0.name == "ProjectVariant1" })
        #expect(section.value("Variation1") == "Designator=R1|UniqueId=\\PART0001|Kind=0|AlternatePart= ")
        #expect(try project.variant(named: "Lite").parameterVariations["R1"]?["Comment"] == "10k")
        let source = try ProjectDocument(contentsOf: Corpus.removed("odriverobotics_ODriveHardware/v3/two_ax_PCB.PrjPcb"))
        let native = try #require(source.sections.first { $0.name == "ProjectVariant1" })
        let last = try #require(native.entries.last { $0.key.hasPrefix("ParamDesignator") && $0.value == "C11" })
        let index = String(last.key.dropFirst(15)), raw = try #require(native.value("ParamVariation" + index))
        let fields = Dictionary(uniqueKeysWithValues: raw.split(separator: "|").map { field in
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(pair[0]), String(pair[1]))
        })
        let name = try #require(fields["ParameterName"]), value = try #require(fields["VariantValue"])
        let removed = try source.varyingParameter("48V", designator: "C11", parameter: name, value: nil)
        let restored = try removed.varyingParameter("48V", designator: "C11", parameter: name, value: value)
        #expect(restored.originalData == source.originalData)
        #expect(try ProjectDocument(data: restored.originalData).variant(named: "48V").parameterVariationCount == Int(native.value("ParamVariationCount")!))
    }
    @Test(arguments: [false, true]) func renameAndDeletePatchOnlyNativeProjectReferences(_ utf8: Bool) throws {
        let variant = "[ProjectVariant1]\r\nDescription=Lite\r\nVariationCount=0\r\nParamVariationCount=0\r\n"
        let text = "[Design]\r\nCurrentVariant=Lite\r\n[Configuration1]\r\nVariant=Lite\r\nOutputVariantName1=Lite\r\n[OutputGroup1]\r\nOutputVariantName1=Lite\r\nOutputVariantName2=Other\r\nFuture=é\r\n[OutputGroup2]\r\nOutputVariantName3=lite\r\n[Plugin]\r\nVariant=Lite\r\nOutputVariantName1=Lite\r\n[OutputGroupFuture]\r\nOutputVariantName1=Lite\r\n" + variant
        func bytes(_ text: String) -> Data { (utf8 ? Data([239,187,191]) : Data()) + text.data(using: utf8 ? .utf8 : .windowsCP1252)! }
        let project = try ProjectDocument(data: bytes(text))
        let renamed = try project.renamingVariant("Lite", to: "New")
        let expected = text.replacingOccurrences(of: "CurrentVariant=Lite", with: "CurrentVariant=New")
            .replacingOccurrences(of: "[Configuration1]\r\nVariant=Lite\r\nOutputVariantName1=Lite", with: "[Configuration1]\r\nVariant=New\r\nOutputVariantName1=New")
            .replacingOccurrences(of: "[OutputGroup1]\r\nOutputVariantName1=Lite", with: "[OutputGroup1]\r\nOutputVariantName1=New")
            .replacingOccurrences(of: "[OutputGroup2]\r\nOutputVariantName3=lite", with: "[OutputGroup2]\r\nOutputVariantName3=New")
            .replacingOccurrences(of: "Description=Lite", with: "Description=New")
        #expect(renamed.originalData == bytes(expected))
        #expect(try ProjectDocument(data: renamed.originalData).sections.first { $0.name == "OutputGroup1" }?.value("OutputVariantName1") == "New")
        let deleted = try renamed.deletingVariant("New")
        let removed = expected.replacingOccurrences(of: "CurrentVariant=New\r\n", with: "")
            .replacingOccurrences(of: "Variant=New\r\n", with: "Variant=[No Variations]\r\n")
            .replacingOccurrences(of: "OutputVariantName1=New", with: "OutputVariantName1=")
            .replacingOccurrences(of: "OutputVariantName3=New", with: "OutputVariantName3=")
            .replacingOccurrences(of: variant.replacingOccurrences(of: "Description=Lite", with: "Description=New"), with: "")
        #expect(deleted.originalData == bytes(removed))
        #expect(try ProjectDocument(data: deleted.originalData).variantNames.isEmpty)
    }
    @Test func duplicatePreservesHeaderTextInsideValuesByteForByte() throws {
        let text = "[Design]\r\n[ProjectVariant1]\r\nUniqueID=original\r\nDescription=Lite\r\nVariationCount=1\r\nVariation1=Designator=R1|UniqueId=\\PART0001|Kind=0|AlternatePart= \r\nParamVariation1=ParameterName=Comment|VariantValue=[ProjectVariant1]\r\nParamDesignator1=R1\r\nParamVariationCount=1\r\nUnknown=[ProjectVariant1]\r\n\r\n"
        let project = try ProjectDocument(data: Data([239,187,191]) + Data(text.utf8))
        let copy = try project.creatingVariant("Copy", copying: "Lite")
        let section = try #require(copy.sections.first { $0.name == "ProjectVariant2" })
        let uid = try #require(section.value("UniqueID"))
        let expectedBlock = String(text[text.range(of: "[ProjectVariant1]")!.lowerBound...])
            .replacingOccurrences(of: "UniqueID=original", with: "UniqueID=" + uid)
            .replacingOccurrences(of: "Description=Lite", with: "Description=Copy")
        var expected = expectedBlock
        expected.replaceSubrange(expected.startIndex..<expected.index(expected.startIndex, offsetBy: "[ProjectVariant1]".count), with: "[ProjectVariant2]")
        #expect(copy.originalData == project.originalData + Data(expected.utf8))
        #expect(try ProjectDocument(data: copy.originalData).variant(named: "Copy").parameterVariations["R1"]?["Comment"] == "[ProjectVariant1]")
    }
    @Test(arguments: [false, true]) func staleDesignatorParameterEditRefusesWithoutChangingFitting(_ alternate: Bool) throws {
        let project = try ProjectDocument.newProject().creatingVariant("Lite").fittingVariant("Lite", designator: "R1", path: "\\PART0001", kind: alternate ? 2 : 1,
            alternate: alternate ? .init(comment: "20k", libraryReference: "R", designItemID: "R", sourceLibrary: "L.SchLib", footprint: "0603", sameFootprint: false) : nil)
        #expect(throws: (any Error).self) { try project.varyingParameter("Lite", designator: "R2", parameter: "Comment", value: "30k", path: "\\PART0001") }
        let changed = try project.varyingParameter("Lite", designator: "R1", parameter: "Comment", value: "30k", path: "\\PART0001")
        let reopened = try ProjectDocument(data: changed.originalData).variant(named: "Lite")
        #expect(reopened.notFittedPaths == (alternate ? [] : ["\\PART0001"]))
        #expect(reopened.alternates["\\PART0001"] == (try project.variant(named: "Lite").alternates["\\PART0001"]))
    }
    @Test func invalidNamesValuesAndAmbiguousRowsRefuse() throws {
        let project = try ProjectDocument.newProject().creatingVariant("Lite")
        for name in ["", " Lite", "lite", "Bad\nName", "Bad|Name", "[No Variations]"] {
            #expect(throws: (any Error).self) { try project.creatingVariant(name) }
        }
        #expect(throws: (any Error).self) { try project.fittingVariant("Lite", designator: "R1", path: "PART0001", kind: 1) }
        #expect(throws: (any Error).self) { try project.varyingParameter("Lite", designator: "R1", parameter: "Comment", value: "a|b") }
        let malformed = try ProjectDocument(data: Data("[Design]\n[ProjectVariant1]\nDescription=X\nVariationCount=0\nVariation1=Designator=R1|UniqueId=\\PART0001|Kind=1\n".utf8))
        #expect(throws: (any Error).self) { try malformed.fittingVariant("X", designator: "R1", path: "\\PART0001", kind: 1) }
    }
}
