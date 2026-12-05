import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport

@Suite struct ProjectOutputTests {
    /// B1880: Altium's BOM LibRef is the Design Item ID and groups on it; empty without one (B1883, goomba's
    /// Altium BOMs), never the symbol name.
    @Test func bomLibraryReferenceIsTheDesignItemID() async throws {
        let folder = try outputTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sheet = folder.appending(path: "A.SchDoc"), url = folder.appending(path: "P.PrjPcb")
        var records = ["|RECORD=31"]
        func part(_ ref: String, _ uid: String, library: String, item: String?) {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=\(uid)|LIBREFERENCE=\(library)" + (item.map { "|DESIGNITEMID=\($0)" } ?? ""),
                        "|RECORD=34|OWNERINDEX=\(owner)|TEXT=\(ref)", "|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=100n"]
        }
        part("C1", "CCCCCCC1", library: "CAP", item: "CCHIP-100n-0603"); part("C2", "CCCCCCC2", library: "OLDCAP", item: "CCHIP-100n-0603")
        part("C3", "CCCCCCC3", library: "CAP", item: nil)
        try schematicFixture(records).write(to: sheet)
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: url)
        let bom = try await ProjectSession.open(url, store: DocumentStore()).billOfMaterials()
        #expect(bom.lines.map(\.designators) == [["C1", "C2"], ["C3"]])
        #expect(bom.lines.map(\.libraryReference) == ["CCHIP-100n-0603", ""])
    }

    /// B1882: an OutJob BOM's GroupOrder / SortOrder items, parsed in order, group and sort the lines; nil keeps the fixed ones.
    @Test func bomGroupAndSortOrderItems() async throws {
        #expect(ProjectBOM.orderItems("").isEmpty)
        #expect(ProjectBOM.orderItems("LibRef=True|MANUFACTURER #=True|DNI=False").map { [$0.column, $0.flag] }
            == [["LibRef", "True"], ["MANUFACTURER #", "True"], ["DNI", "False"]])
        #expect(ProjectBOM.orderItems(".Checked PCB=Up|Comment=Down|Bare").map { [$0.column, $0.flag] }
            == [[".Checked PCB", "Up"], ["Comment", "Down"], ["Bare", ""]])
        let folder = try outputTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sheet = folder.appending(path: "A.SchDoc"), url = folder.appending(path: "P.PrjPcb")
        var records = ["|RECORD=31"]
        func part(_ ref: String, _ uid: String, library: String, comment: String, value: String) {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=\(uid)|LIBREFERENCE=S\(library)|DESIGNITEMID=\(library)|COMPONENTDESCRIPTION=D\(ref)", "|RECORD=34|OWNERINDEX=\(owner)|TEXT=\(ref)",
                        "|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=\(comment)", "|RECORD=41|OWNERINDEX=\(owner)|NAME=Value|TEXT=\(value)"]
        }
        part("C1", "CCCCCCC1", library: "CAP", comment: "10u", value: "A"); part("C2", "CCCCCCC2", library: "CAPX", comment: "10u", value: "A")
        part("C10", "CCCCCCCA", library: "CAP", comment: "4.7u", value: "B"); part("R3", "RRRRRRR3", library: "RES", comment: "0", value: "B")
        try schematicFixture(records).write(to: sheet)
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore())
        let fixed = try await project.billOfMaterials()
        #expect(fixed.lines.map(\.designators) == [["C1"], ["C2"], ["C10"], ["R3"]])
        #expect(try await project.billOfMaterials(groupOrder: "LibRef=True|Comment=True|Footprint=True", sortOrder: "Designator=Up|Comment=Up|Footprint=Up")
            == fixed)
        // Empty GroupOrder: one line per unit; Comment=Up in natural order, ties on the first designator (goomba output 7).
        #expect(try await project.billOfMaterials(groupOrder: "", sortOrder: "Comment=Up").lines.map(\.designators) == [["R3"], ["C10"], ["C1"], ["C2"]])
        // A parameter column groups; differing LibRefs print distinct and joined; Down reverses.
        let byValue = try await project.billOfMaterials(groupOrder: "Value=True|LibRef=False", sortOrder: "Value=Down")
        #expect(byValue.lines.map(\.designators) == [["C10", "R3"], ["C1", "C2"]])
        #expect(byValue.lines.map(\.libraryReference) == ["CAP, RES", "CAP, CAPX"])
        #expect(byValue.lines.map(\.comment) == ["0, 4.7u", "10u"])
        // Description is the component description, selectable by name, not in the full column set.
        #expect(try byValue.table(columns: ["Quantity", "Description"]).rows == [["2", "DC10, DR3"], ["2", "DC1, DC2"]])
        #expect(try fixed.table().columns == ProjectBOM.fixedColumns + ["Value"])
        await project.close()
    }

    @Test func groupingVariantsMultipartParametersAndCurrentEdits() async throws {
        let folder = try outputTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sheet = folder.appending(path: "A.SchDoc"), url = folder.appending(path: "P.PrjPcb")
        var records = ["|RECORD=31"]
        func part(_ ref: String, _ uid: String, library: String = "CAP", footprint: String = "C_0603", unit: Int = 1) {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=\(uid)|LIBREFERENCE=\(library)|DESIGNITEMID=\(library)|PARTCOUNT=3|CURRENTPARTID=\(unit)",
                        "|RECORD=34|OWNERINDEX=\(owner)|TEXT=\(ref)", "|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=100n",
                        "|RECORD=41|OWNERINDEX=\(owner)|NAME=Tolerance|TEXT=5%", "|RECORD=44|OWNERINDEX=\(owner)"]
            records.append("|RECORD=45|OWNERINDEX=\(records.count - 1)|MODELTYPE=PCBLIB|MODELNAME=\(footprint)|ISCURRENT=T")
        }
        part("C1", "CCCCCCC1"); part("C2", "CCCCCCC2")
        part("C10", "CCCCCC10", library: "OTHER"); part("C3", "CCCCCCC3", footprint: "C_0805")
        part("U1", "UUUUUUU1", library: "DUAL"); part("U1", "UUUUUUU2", library: "DUAL", unit: 2)
        try schematicFixture(records).write(to: sheet)
        try Data("""
            [Design]
            [Document1]
            DocumentPath=A.SchDoc
            [ProjectVariant1]
            Description=Lite
            VariationCount=2
            Variation1=Designator=C2|UniqueId=\\CCCCCCC2|Kind=1
            Variation2=Designator=U1|UniqueId=\\UUUUUUU1|Kind=1
            [ProjectVariant2]
            Description=Alt
            VariationCount=1
            Variation1=Designator=C1|UniqueId=\\CCCCCCC1|Kind=2|AlternatePart=220n|AltLibLink_DesignItemID=ALT|AltLibLink_SourceLibraryName=L.SchLib|AltLibLink_Footprint=C_ALT|AltLibLink_IsSameFootprint=False
            ParamVariationCount=1
            ParamVariation1=ParameterName=Tolerance|VariantValue=2%
            ParamDesignator1=C1
            """.utf8).write(to: url)
        let original = try Data(contentsOf: sheet), project = try await ProjectSession.open(url, store: DocumentStore())
        let base = try await project.billOfMaterials()
        #expect(base.lines.count == 4 && base.lines.reduce(0) { $0 + $1.quantity } == 5)
        #expect(base.lines.map(\.designators) == [["C1", "C2"], ["C3"], ["C10"], ["U1"]])
        #expect(base.lines.map(\.libraryReference) == ["CAP", "CAP", "OTHER", "DUAL"])
        #expect(base.lines.map(\.footprint) == ["C_0603", "C_0805", "C_0603", "C_0603"])
        let lite = try await project.billOfMaterials(variant: "Lite")
        #expect(lite.variant == "Lite" && lite.lines.count == 5)
        #expect(lite.lines.filter { !$0.fitted }.map(\.designators) == [["C2"]])
        #expect(lite.lines.first { $0.designators == ["U1"] }?.fitted == true)
        // Altium's Wire List keeps Not Fitted parts (native 2026-11-17: variant B still lists R5).
        #expect(try await project.netlistOutput(variant: "Lite") == project.netlistOutput())
        let alternate = try await project.billOfMaterials(variant: "Alt")
        let alt = try #require(alternate.lines.first)
        #expect(alt.designators == ["C1"] && alt.libraryReference == "ALT" && alt.comment == "220n" && alt.footprint == "C_ALT")
        #expect(alt.parameters["Tolerance"] == ["2%"])
        #expect(throws: (any Error).self) { try base.csv(columns: ["Absent"]) }
        #expect(throws: (any Error).self) { try base.csv(columns: ["Tolerance", "tolerance"]) }
        #expect(String(decoding: try base.csv(columns: []), as: UTF8.self).hasPrefix("\"Quantity\",\"Designators\",\"Library Reference\",\"Comment\",\"Footprint\",\"Fitted\"\r\n"))
        let editor = try await project.sheetEditor(at: sheet.path), current = await editor.current
        let id = try #require(current.document.schematic.drawingOrder.first { current.document.schematic.nodes[$0]?.properties["NAME"] == "Tolerance" })
        var node = try #require(current.document.schematic.nodes[id]); node.content = .text("µ,\"quoted\"\nsecond\r\nthird")
        _ = try await editor.apply([.replace(id, node)], base: current.token)
        let edited = try await project.billOfMaterials()
        #expect(edited.lines[0].parameters["Tolerance"] == ["5%", "µ,\"quoted\"\nsecond\r\nthird"])
        #expect(String(decoding: try edited.csv(), as: UTF8.self).contains("µ,\"\"quoted\"\"\nsecond\r\nthird"))
        #expect(try Data(contentsOf: sheet) == original)
        #expect(try SchematicDocument(contentsOf: sheet).problems.isEmpty)
        await #expect(throws: (any Error).self) { try await project.billOfMaterials(variant: "Absent") }
        await project.close()
    }

    /// A BomDoc-sourced BOM resolves the output variant's parameter variations with the [Project] BOM's compile (`=Value`
    /// read from the varied Value), on a varied Comment and a custom parameter; Base keeps the placed values (B1863, B1881).
    @Test func bomDocSourcedBomUsesTheVariantCompile() async throws {
        let folder = try outputTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb"), bomDoc = folder.appending(path: "P.BomDoc")
        var records = ["|RECORD=31"]
        for (n, (ref, item, comment)) in [("R1", "R", "=Value"), ("C1", "C", "1u")].enumerated() {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=PART000\(n + 1)|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=\(item)|LIBREFERENCE=\(item)",
                        "|RECORD=34|OWNERINDEX=\(owner)|TEXT=\(ref)", "|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=\(comment)",
                        "|RECORD=41|OWNERINDEX=\(owner)|NAME=Value|TEXT=10k", "|RECORD=41|OWNERINDEX=\(owner)|NAME=Voltage|TEXT=16V"]
        }
        try schematicFixture(records).write(to: folder.appending(path: "A.SchDoc"))
        try Data(("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[ProjectVariant1]\nDescription=Lite\nVariationCount=0\nParamVariationCount=2\n"
            + "ParamVariation1=ParameterName=Value|VariantValue=22k\nParamDesignator1=R1\n"
            + "ParamVariation2=ParameterName=Voltage|VariantValue=50V\nParamDesignator2=C1\n").utf8).write(to: url)
        try Data(("|RECORD=BOM|VERSION=1.00\n|RECORD=VisibleOrderOptions|VISIBLEORDER=Designator=100!Comment=100!Voltage=100\n"
            + "|RECORD=CatalogItem|ITEMTYPE=Automatic-NonVault|UNIQUEID=L.SchLib\\R\n"
            + "|RECORD=CatalogItem|ITEMTYPE=Automatic-NonVault|UNIQUEID=L.SchLib\\C\n").utf8).write(to: bomDoc)
        let project = try await ProjectSession.open(url, store: DocumentStore())
        func rows(_ variant: String?) async throws -> [[String]] {
            try await project.billOfMaterials(variant: variant, bomDoc: bomDoc).table(columns: ["Designators", "Comment", "Voltage"]).rows
        }
        #expect(try await rows(nil) == [["C1", "1u", "16V"], ["R1", "10k", "16V"]])
        #expect(try await rows("Lite") == [["C1", "1u", "50V"], ["R1", "22k", "16V"]])
        // The [Project] BOM reads the same compile.
        let lite = try await project.billOfMaterials(variant: "Lite")
        #expect(lite.lines.first { $0.designators == ["R1"] }?.comment == "22k")
        await project.close()
    }

    @Test func missingSchematicsRefusePartialOutputs() async throws {
        let folder = try outputTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb")
        try SchematicDocument.newSheet().originalData.write(to: folder.appending(path: "A.SchDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=Missing.SchDoc\n".utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore())
        await #expect(throws: (any Error).self) { try await project.billOfMaterials() }
        await #expect(throws: (any Error).self) { try await project.netlistOutput() }
        await project.close()
    }

    @Test func excludedBOMKindsRemainInCompiledNetlist() async throws {
        let folder = try outputTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb")
        var records = ["|RECORD=31"]
        for (index, flags) in ["", "|COMPONENTKINDVERSION2=5", "|COMPONENTKIND=4"].enumerated() {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=PART000\(index)|LIBREFERENCE=TEST\(flags)",
                        "|RECORD=34|OWNERINDEX=\(owner)|TEXT=TP\(index + 1)",
                        "|RECORD=2|OWNERINDEX=\(owner)|OWNERPARTID=1|DESIGNATOR=1|NAME=TEST|LOCATION.X=\(index * 100)|LOCATION.Y=100|PINCONGLOMERATE=0"]
        }
        try schematicFixture(records).write(to: folder.appending(path: "A.SchDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore())
        let compiled = try await project.compiled()
        #expect(compiled.components.map(\.includedInBOM) == [true, false, false])
        #expect(try await project.billOfMaterials().lines.map(\.designators) == [["TP1"]])
        let netlist = try JSONDecoder().decode(WireList.self, from: await project.netlistOutput(format: .json))
        #expect(netlist.components.count == 3)
        #expect(compiled.nets.flatMap(\.members).count == 3)
        await project.close()
    }

    @Test(arguments: [false, true], [false, true]) func duplicateDesignatorsRefuseBOM(differentLibrary: Bool, multipart: Bool) async throws {
        let folder = try outputTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb")
        try schematicFixture(["|RECORD=31",
            "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=FIRST|PARTCOUNT=\(multipart ? 3 : 2)|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=U1",
            "|RECORD=1|UNIQUEID=PART0002|LIBREFERENCE=\(differentLibrary ? "SECOND" : "FIRST")|PARTCOUNT=\(multipart ? 3 : 2)|CURRENTPARTID=\(multipart && differentLibrary ? 2 : 1)",
            "|RECORD=34|OWNERINDEX=3|TEXT=U1"]).write(to: folder.appending(path: "A.SchDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore())
        let compiled = try await project.compiled()
        #expect(compiled.duplicateDesignators == ["U1"])
        #expect(compiled.violations.filter { $0.message.hasPrefix("Duplicate designator") }.count == 2)
        #expect(throws: (any Error).self) { try ProjectBOM(compiled) }
        await #expect(throws: (any Error).self) { try await project.billOfMaterials() }
        await project.close()
    }

    @Test(arguments: ["libraryReference", "comment", "footprint"], [false, true])
    func conflictingMultipartGroupingFieldsRefuseBOM(field: String, reversed: Bool) async throws {
        let folder = try outputTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb")
        var records = ["|RECORD=31"]
        for unit in reversed ? [2, 1] : [1, 2] {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=PART000\(unit)|LIBREFERENCE=DUAL|PARTCOUNT=3|CURRENTPARTID=\(unit)",
                        "|RECORD=34|OWNERINDEX=\(owner)|TEXT=U1",
                        "|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=Base",
                        "|RECORD=44|OWNERINDEX=\(owner)"]
            records.append("|RECORD=45|OWNERINDEX=\(records.count - 1)|MODELTYPE=PCBLIB|MODELNAME=BASE_FP|ISCURRENT=T")
        }
        try schematicFixture(records).write(to: folder.appending(path: "A.SchDoc"))
        try Data("""
            [Design]
            [Document1]
            DocumentPath=A.SchDoc
            [ProjectVariant1]
            Description=Conflict
            VariationCount=1
            Variation1=Designator=U1|UniqueId=\\PART0001|Kind=2|AlternatePart=\(field == "comment" ? "Changed" : "Base")|AltLibLink_DesignItemID=\(field == "libraryReference" ? "OTHER" : "DUAL")|AltLibLink_SourceLibraryName=L.SchLib|AltLibLink_Footprint=\(field == "footprint" ? "OTHER_FP" : "BASE_FP")|AltLibLink_IsSameFootprint=False
            """.utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore())
        #expect(try await project.billOfMaterials().lines.map(\.designators) == [["U1"]])
        let compiled = try await project.compiled(variant: "Conflict")
        #expect(compiled.duplicateDesignators.isEmpty)
        #expect(compiled.components.count == 2)
        #expect(Set(compiled.components.map(\.libraryReference)).count == (field == "libraryReference" ? 2 : 1))
        #expect(Set(compiled.components.map(\.comment)).count == (field == "comment" ? 2 : 1))
        #expect(Set(compiled.components.map(\.footprint)).count == (field == "footprint" ? 2 : 1))
        #expect(throws: (any Error).self) { try ProjectBOM(compiled) }
        await #expect(throws: (any Error).self) { try await project.billOfMaterials(variant: "Conflict") }
        await project.close()
    }

    @Test func cyclicHierarchyRefusesBothOutputs() async throws {
        let folder = try outputTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb")
        for (name, child) in [("A", "B"), ("B", "A")] {
            try schematicFixture(["|RECORD=31", "|RECORD=15|UNIQUEID=CHILD001|LOCATION.X=100|LOCATION.Y=100|XSIZE=100|YSIZE=100",
                "|RECORD=32|OWNERINDEX=1|TEXT=Child", "|RECORD=33|OWNERINDEX=1|TEXT=\(child).SchDoc"])
                .write(to: folder.appending(path: "\(name).SchDoc"))
        }
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore())
        let graph = try await project.compiled().graph
        #expect(graph.missing.allSatisfy { $0.isEmpty })
        #expect(!graph.cut.isEmpty)
        await #expect(throws: (any Error).self) { try await project.billOfMaterials() }
        for format in NetlistFormat.allCases {
            await #expect(throws: (any Error).self) { try await project.netlistOutput(format: format) }
        }
        await project.close()
    }

    @Test func unlistedHierarchyChildRefusesBothOutputs() async throws {
        let folder = try outputTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=15|UNIQUEID=CHILD001|LOCATION.X=100|LOCATION.Y=100|XSIZE=100|YSIZE=100",
            "|RECORD=32|OWNERINDEX=1|TEXT=Child", "|RECORD=33|OWNERINDEX=1|TEXT=Unlisted.SchDoc"])
            .write(to: folder.appending(path: "A.SchDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore())
        #expect(try await project.compiled().graph.missing == [["Unlisted.SchDoc"]])
        await #expect(throws: (any Error).self) { try await project.billOfMaterials() }
        await #expect(throws: (any Error).self) { try await project.netlistOutput() }
        await project.close()
    }

    @Test func corpusGroupsMatchPlacedPartsAndWireListMatchesAltium() async throws {
        let corpus = Corpus.root.appending(path: "goomba-sb0041b")
        let url = corpus.appending(path: "design/SB0040B.PrjPCB")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("goomba corpus unavailable") }
        let project = try await ProjectSession.open(url, store: DocumentStore()), bom = try await project.billOfMaterials()
        // Independent reader-side grouping for this flat, Base-only Altium project (LibRef = Design Item ID, B1880/B1883).
        var expected: [[String]: Set<String>] = [:], excluded = Set<String>()
        for path in project.sheets {
            let sheet = try SchematicDocument(contentsOf: path).schematic
            for part in SchematicObjects(sheet).components where !part.isGraphical {
                let flags = sheet.nodes[part.id]?.properties ?? [:]
                if flags["COMPONENTKIND"] == "4" || flags["COMPONENTKINDVERSION2"] == "5" {
                    excluded.insert(part.reference)
                    continue
                }
                expected[[part.designItemID, part.comment, part.footprint ?? ""], default: []].insert(part.reference)
            }
        }
        #expect(excluded.count == 11)
        #expect(bom.lines.reduce(0) { $0 + $1.quantity } == 41)
        #expect(bom.lines.count == expected.count)
        for line in bom.lines { #expect(expected[[line.libraryReference, line.comment, line.footprint]] == Set(line.designators)) }
        let native = try Data(contentsOf: corpus.appending(path: "fab/NETLIST/SB0040B.NET"))
        #expect(try await project.netlistOutput() == native)
        let decoded = try JSONDecoder().decode(WireList.self, from: await project.netlistOutput(format: .json))
        #expect(decoded.components.count == 52 && decoded.nets.count == 36)
        await project.close()
    }

    /// Altium 26.1.1 OutJob wire lists of azure-mt3620: PowerSupply.SchDoc alone and the PcbDoc.
    @Test func corpusMemberSheetAndPcbWireListsMatchAltiumCounts() async throws {
        let folder = Corpus.root.appending(path: "azure-mt3620-exmstlp/design/Altium P-MT3620EXMSTLP-2-0")
        let url = folder.appending(path: "P-MT3620EXMSTLP-2-0.PrjPcb")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("azure-mt3620 corpus unavailable") }
        let project = try await ProjectSession.open(url, store: DocumentStore())
        let sheet = try JSONDecoder().decode(WireList.self, from: await project.netlistOutput(format: .json, source: folder.appending(path: "PowerSupply.SchDoc")))
        #expect(sheet.components.count == 36 && sheet.nets.count == 26)
        #expect(sheet.nets.map(\.number) == sheet.nets.map(\.number).sorted())
        let port = try #require(sheet.nets.first { $0.name == "NetJ12_3" })
        #expect(port.nodes.map { "\($0.designator) \($0.pin)" } == ["J12 3"])
        // The schematic pin number, not the footprint pin map's pad (Altium: `U3 5 FB`; the PcbDoc list has `U3 6`).
        #expect(sheet.nets.first { $0.name == "NetC13_1" }?.nodes.contains { $0.designator == "U3" && $0.pin == "5" && $0.pinName == "FB" } == true)
        // Altium's numbers (out-edited PowerSupply.NET, project netlist-edited.NET): the hidden pins Q4-4 and Q5-4 form no net.
        #expect(["NetR20_1", "V_BAT", "V_USB"].map { name in sheet.nets.first { $0.name == name }?.number } == [26, 28, 29])
        let whole = try JSONDecoder().decode(WireList.self, from: await project.netlistOutput(format: .json))
        #expect(["NetR32_1", "RECOVERY_CTS", "WAKE_STM32"].map { name in whole.nets.first { $0.name == name }?.number } == [95, 103, 129])
        #expect(try await project.compiled().nets.filter { ["NetQ4_4", "NetQ5_4"].contains($0.name) }.isEmpty)
        let pcb = try JSONDecoder().decode(WireList.self, from: await project.netlistOutput(format: .json, source: folder.appending(path: "P-MT3620EXMSTLP-2-0.PcbDoc")))
        #expect(pcb.components.count == 94 && pcb.nets.count == 87)
        #expect(pcb.nets.flatMap(\.nodes).allSatisfy { $0.pinName.isEmpty && $0.pinType == "PASSIVE" })
        // Altium's order and numbering: `ST_SWCLK` 70 before `STM32_BUTTON_A`; J2's two pads `6` are one node.
        #expect(pcb.nets.first { $0.name == "ST_SWCLK" }?.number == 70 && pcb.nets.map(\.number) == Array(1...87))
        #expect(pcb.nets.flatMap(\.nodes).filter { $0.designator == "J2" && $0.pin == "6" }.count == 1)
        await project.close()
    }
}

private func outputTestFolder() throws -> URL {
    let root = Corpus.package
    let folder = root.appending(path: ".build/c2-tests/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}
