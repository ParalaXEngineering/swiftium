import Foundation
import Testing
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport

@Suite struct SchematicOutputTests {
    @Test(arguments: [false, true]) func exportUsesCurrentChannelDesignatorsAndVariantValues(withVariant: Bool) async throws {
        let folder = try outputFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
        func symbol(_ uid: String, _ name: String, owner: Int) -> String {
            "|RECORD=15|UNIQUEID=\(uid)\n|RECORD=32|OWNERINDEX=\(owner)|TEXT=\(name)\n|RECORD=33|OWNERINDEX=\(owner)|TEXT=Ch.SchDoc\n"
        }
        try Data((header + symbol("SSSSSSS1", "CH1", owner: 1) + symbol("SSSSSSS2", "CH2", owner: 4)).utf8)
            .write(to: folder.appending(path: "Top.SchDoc"))
        let path = folder.appending(path: "Ch.SchDoc")
        try binarySchematic(header + "|RECORD=1|UNIQUEID=RRRRRRRR\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n"
            + "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT==Resistance\n|RECORD=41|OWNERINDEX=1|NAME=Resistance|TEXT=1k|ISHIDDEN=T\n")
            .write(to: path)
        let url = folder.appending(path: "P.PrjPcb")
        try Data("""
            [Design]
            [Document1]
            DocumentPath=Top.SchDoc
            [Document2]
            DocumentPath=Ch.SchDoc
            [ProjectVariant1]
            Description=V
            ParamVariationCount=1
            ParamVariation1=ParameterName=Resistance|VariantValue=2k
            ParamDesignator1=R1_CH2
            """.utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore()), variant = withVariant ? "V" : nil
        await project.select(variant: variant)
        let before = try await project.schematicOutput(sheet: path.path, variant: variant, copy: "\\SSSSSSS2")
        #expect(texts(before[0]).contains("R1_CH2"))
        #expect(texts(before[0]).contains(withVariant ? "2k" : "1k"))
        let editor = try await project.sheetEditor(at: path.path), current = await editor.current
        let id = try #require(current.document.schematic.nodes.ids.first { current.document.schematic.nodes[$0]?.record == .designator })
        var node = try #require(current.document.schematic.nodes[id]); node.content = .text("R2")
        _ = try await editor.apply([.replace(id, node)], base: current.token)
        // No publication subscribers: the viewer still reads the compile from before the edit.
        let displayed = try await project.sheetScene(at: path.path, variant: variant, copy: "\\SSSSSSS2")
        #expect(displayed.scene.objects.contains { if case let .text(value) = $0.geometry { value.text == "R1_CH2" } else { false } })
        let edited = try await project.schematicOutput(sheet: path.path, variant: variant, copy: "\\SSSSSSS2")
        #expect(texts(edited[0]).contains("R2_CH2") && !texts(edited[0]).contains("R1_CH2"))
        #expect(texts(edited[0]).contains("1k") && !texts(edited[0]).contains("2k"))
        let reopened = try SchematicDocument(contentsOf: path).schematic
        #expect(reopened.nodes.ids.compactMap { reopened.nodes[$0] }.first { $0.record == .designator }?.content == .text("R1"))
        await project.close()
    }

    @Test func projectOrderCurrentEditsSizesThemeAndParameters() async throws {
        let folder = try outputFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, size) in [("Z", SchematicSheetSize.a4), ("A", .a3)] {
            var sheet = try SchematicDocument.newSheet(size: size), node = SchematicNode.altiumDefault(.label)
            node.location = .init(x: 10_000_000, y: 10_000_000); node.content = .text("=Revision")
            sheet = try SchematicEdit.add(node).apply(to: sheet)
            try sheet.preservingData(sheet.schematic).write(to: folder.appending(path: name + ".SchDoc"))
        }
        let url = folder.appending(path: "P.PrjPcb"), first = folder.appending(path: "Z.SchDoc")
        try Data("[Design]\n[Document1]\nDocumentPath=Z.SchDoc\n[Document2]\nDocumentPath=A.SchDoc\n[Parameter1]\nName=Revision\nValue=C1\n".utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore()), before = try Data(contentsOf: first)
        let pages = try await project.schematicOutput()
        #expect(pages.map(\.name) == ["Z.SchDoc", "A.SchDoc"])
        #expect(pages.map(\.width) == [SchematicSheetSize.a4.dimensions.width, SchematicSheetSize.a3.dimensions.width])
        #expect(pages.map(\.height) == [SchematicSheetSize.a4.dimensions.height, SchematicSheetSize.a3.dimensions.height])
        #expect(texts(pages[0]).contains("C1"))
        await project.display(.swiftium)
        let themed = try await project.schematicOutput(sheet: first.path)
        #expect(themed.count == 1 && themed[0].scene.objects.map(\.color) != pages[0].scene.objects.map(\.color))
        let editor = try await project.sheetEditor(at: first.path), current = await editor.current
        let id = try #require(current.document.schematic.nodes.ids.first { current.document.schematic.nodes[$0]?.record == .label })
        var node = try #require(current.document.schematic.nodes[id]); node.content = .text("Unsaved")
        _ = try await editor.apply([.replace(id, node)], base: current.token)
        let edited = try await project.schematicOutput(sheet: first.path)
        #expect(texts(edited[0]).contains("Unsaved"))
        #expect(try Data(contentsOf: first) == before)
        await #expect(throws: (any Error).self) { try await project.schematicOutput(sheet: folder.appending(path: "Absent.SchDoc").path) }
        await #expect(throws: (any Error).self) { try await project.schematicOutput(variant: "Absent") }
        await project.close()
    }

    @Test func missingSheetsRefuseAllButAllowCurrent() async throws {
        let folder = try outputFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sheet = folder.appending(path: "Present.SchDoc"), url = folder.appending(path: "P.PrjPcb")
        try SchematicDocument.newSheet().originalData.write(to: sheet)
        try Data("[Design]\n[Document1]\nDocumentPath=Present.SchDoc\n[Document2]\nDocumentPath=Missing.SchDoc\n".utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore())
        await #expect(throws: (any Error).self) { try await project.schematicOutput() }
        #expect(try await project.schematicOutput(sheet: sheet.path).count == 1)
        await project.close()
    }

    @Test func portraitCustomAndStandaloneSheetsUseDecodedExtents() async throws {
        let folder = try outputFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, properties, width, height) in [("Portrait", "|SHEETSTYLE=1|WORKSPACEORIENTATION=1", Int64(111_000_000), Int64(155_000_000)),
                                                   ("Custom", "|USECUSTOMSHEET=T|CUSTOMX=1000|CUSTOMY=500", 100_000_000, 50_000_000)] {
            let url = folder.appending(path: name + ".SchDoc")
            try Data(("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=1\n|RECORD=31" + properties + "\n").utf8).write(to: url)
            let project = try await ProjectSession.open(document: url, store: DocumentStore())
            let page = try #require(try await project.schematicOutput().first)
            #expect(page.width == width && page.height == height)
            await project.close()
        }
    }
}

private func texts(_ page: SchematicOutputPage) -> [String] {
    page.scene.objects.compactMap { if case let .text(value) = $0.geometry { value.text } else { nil } }
}
private func outputFolder() throws -> URL {
    let root = Corpus.package
    let folder = root.appending(path: ".build/c1-tests/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}
