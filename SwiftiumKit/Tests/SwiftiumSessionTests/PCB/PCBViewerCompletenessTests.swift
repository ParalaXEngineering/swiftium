import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct PCBViewerCompletenessTests {
    @Test(arguments: [false, true])
    func threeDInputUsesTheSameMaskDefaultsAndNativeOverridesAsTwoD(nativeRule: Bool) async throws {
        let folder = Corpus.package.appending(path: ".build/i8-masks/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Board.PcbDoc"), projectURL = folder.appending(path: "P.PrjPcb")
        let bytes = PCBViewerFixture.maskBoard(nativeRule: nativeRule)
        try bytes.write(to: file)
        try Data("[Design]\n[Document1]\nDocumentPath=Board.PcbDoc\n".utf8).write(to: projectURL)
        let project = try await ProjectSession.open(projectURL, store: DocumentStore())
        func openings(_ scene: PCBScene) -> [Double] {
            scene.objects.filter { $0.layer.rawValue == 0x0103_000A }.compactMap {
                if case let .pad(_, size, _, _, _) = $0.geometry { size.x } else { nil }
            }.sorted()
        }
        for expansion: Int64 in [40_000, 80_000] {
            await project.useMaskDefaults(solder: expansion, paste: 0)
            let picker = try await project.pcbPicker(at: file.path).value
            let input = try await project.input3D(at: file.path).input
            let expected = [1_020_000.0, Double(1_000_000 + 2 * (nativeRule ? 70_000 : expansion))].sorted()
            #expect(openings(picker.scene) == expected)
            #expect(openings(PCBScene(input.board)) == expected)
            #expect(input.board.maskRules == picker.board.maskRules && input.board.maskRules.filter { $0.priority == .max }.count == 2)
            let mask = try #require(PCB3DScene.build(board: input.board, parameters: input.parameters).stack.first { $0.layer.rawValue == 0x0103_000A })
            var area = 0.0
            for i in stride(from: 0, to: mask.mesh.indices.count, by: 3) {
                let p = (0..<3).map { mask.mesh.vertices[Int(mask.mesh.indices[i + $0])] }
                guard p.allSatisfy({ abs(Double($0.z) - mask.high) < 1e-6 }) else { continue }
                area += Double((p[1].x - p[0].x) * (p[2].y - p[0].y) - (p[1].y - p[0].y) * (p[2].x - p[0].x)) / 2
            }
            let openingsArea = expected.reduce(0) { $0 + pow($1 * 0.00000254, 2) }
            #expect(abs(area - (25.4 * 25.4 - openingsArea)) < 1e-3)
        }
        #expect(try Data(contentsOf: file) == bytes)
        await project.close()
    }

    @Test func pcbStringsParametersSceneAndPickerShareProjectContext() async throws {
        let folder = Corpus.package.appending(path: ".build/i8-pcb/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Board.PcbDoc"), projectURL = folder.appending(path: "P.PrjPcb")
        let bytes = PCBViewerFixture.board(); try bytes.write(to: file)
        try Data("[Design]\n[Document1]\nDocumentPath=Board.PcbDoc\n[Parameter1]\nName=Revision\nValue=A\n".utf8).write(to: projectURL)
        let store = DocumentStore(), project = try await ProjectSession.open(projectURL, store: store)
        let picker = try await project.pcbPicker(at: file.path).value
        #expect(picker.board.componentParameters[0] == ["Comment": "Controller", "ComponentLink1URL": "https://example.com/part.pdf", "Maker": "Müller"])
        let expected = ["U1", "Controller", "Top Layer", "Board.PcbDoc", Date.now.formatted(date: .numeric, time: .omitted), "A", "Müller"]
        let actual = picker.scene.textLines.map(\.text)
        #expect(actual == expected)
        #expect(try await project.pcbScene(at: file.path).scene.textLines.map(\.text) == expected)
        let info = ObjectInfo.pcbComponent(0, in: picker.board, layerName: picker.layerName)
        #expect(info.parameters == [.init("Comment", "Controller"), .init("ComponentLink1URL", "https://example.com/part.pdf"), .init("Maker", "Müller")])
        var readOnly = try await PcbDocument(contentsOf: file)
        #expect(try readOnly.preservingData() == bytes)
        readOnly.board.componentParameters[0]?["Maker"] = "Changed"
        let saved = try readOnly.preservingData()
        #expect(try await PcbDocument(data: saved).board.componentParameters[0]?["Maker"] == "Changed")
        let input = try await project.input3D(at: file.path).input
        #expect(input.parameters.textParameters == ["REVISION": "A"] && input.parameters.boardName == "Board.PcbDoc")
        let other = try ProjectDocument(contentsOf: projectURL).replacingParameters([.init(name: "Revision", value: "B")])
        let changed = try await ProjectSession.open(projectURL, document: other, store: store)
        let refreshed = try await changed.pcbPicker(at: file.path).value
        #expect(refreshed.scene.textLines.contains { $0.text == "B" })
        await changed.close(); await project.close()
    }

    @Test func librarySpecialStringsStayVisibleAndPickable() async throws {
        let archive = try await EditableLibraryArchive.newLibrary(kind: .pcb)
        var model = archive.original
        let id = model.order[0]
        for (index, value) in [".Designator", ".Comment", ".Revision"].enumerated() {
            let text = PcbText(header: .init(layer: PcbLayer(0x01030006)), x: 0, y: Int64(index) * 1_000_000,
                height: 100_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "Arial", text: value)
            model = try LibraryEdit.insertObject(id, .text(text)).apply(to: model)
            let preview = try LibraryScene.preview(.text(text), kind: .pcb)
            #expect(preview.textLines.contains { $0.text == value })
        }
        let folder = Corpus.package.appending(path: ".build/i8-library/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Text.PcbLib"), bytes = try archive.preservingData(model)
        try await archive.verify(bytes, against: model); try bytes.write(to: file)
        let resolver = try CatalogReferenceResolver(root: folder)
        let found = try await resolver.resolve(.init(kind: .footprint, path: file.lastPathComponent, item: model.items[id]!.name))
        let entry = try #require(found.candidates.first), catalog = try await resolver.preview(entry)
        let item = model.items[id]!, scene = try LibraryScene.build(item)
        #expect(catalog.scene.textLines.map(\.text) == [".Designator", ".Comment", ".Revision"])
        #expect(scene.textLines.map(\.text) == [".Designator", ".Comment", ".Revision"])
        let board = item.board!, picker = PCBPicker(scene: scene, board: board, index: SpatialIndex(board))
        for index in 0..<3 {
            // On the stroke stem of the glyph after the leading `.` (Default narrow advance 5/6 height).
            let hits = picker.candidates(at: .init(x: 83_300, y: Double(index) * 1_000_000 + 50_000), tolerance: 10_000)
            #expect(hits.contains { $0.object == .primitive(board.document, .init(.texts, UInt32(index))) })
        }
    }

    @Test func pcbLinksSurviveCompactDisplayAndNativeInspection() async throws {
        let board = try await PcbDocument(data: PCBViewerFixture.board()).board
        let info = ObjectInfo.pcbComponent(0, in: board, layerName: { _ in "Top Layer" }), compact = LibraryProperties.compact(info)
        #expect(info.parameters.count == 3)
        #expect(compact.parameters == [.init("ComponentLink1URL", "https://example.com/part.pdf"), .init("Maker", "Müller")])
        #expect(compact.links.map(\.target) == ["https://example.com/part.pdf"])
        let file = Corpus.root.appending(path: "cw308t-stm32f/design/altium_src/CW308T_STM32F415.PcbDoc")
        guard FileManager.default.isReadableFile(atPath: file.path) else { try Test.cancel("Native PCB links unavailable") }
        let native = try await PcbDocument(contentsOf: file).board
        let owner = try #require(native.components.ids.first { id in
            native.componentParameters[id.slot]?.keys.contains { $0.hasPrefix("ComponentLink") && $0.hasSuffix("URL") } == true
        })
        let imported = ObjectInfo.pcbComponent(owner.slot, in: native, layerName: { _ in "" })
        #expect(!imported.links.isEmpty)
        #expect(LibraryProperties.compact(imported).links == imported.links)
    }

    @Test func pcbParameterGroupsRequireAnUnambiguousOwner() async throws {
        func props(_ text: String) -> [UInt8] {
            let count = text.utf8.count + 1
            return (0..<4).map { UInt8(truncatingIfNeeded: count >> (8 * $0)) } + Array(text.utf8) + [0]
        }
        let groups = props("|ID=Component#99|COUNT=1") + props("|NAME=Wrong slot|VALUE=bad")
            + props("|ID=Component#0|COUNT=1") + props("|NAME=Legacy|VALUE=correct")
            + props("|COUNT=1") + props("|NAME=No owner|VALUE=bad")
        let document = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Components6/Data", props("|SOURCEDESIGNATOR=U1")),
            ("PrimitiveParameters/Data", groups)]).bytes))
        #expect(document.board.componentParameters == [0: ["Legacy": "correct"]])
    }

    @Test func openRexCutoutMetadataKeepsTheBoardBody() async throws {
        let file = Corpus.root.appending(path: "openrex-v1i1/design/OpenRex_V1I1_PCB.PcbDoc")
        guard FileManager.default.isReadableFile(atPath: file.path) else { try Test.cancel("OpenRex unavailable") }
        let document = try await PcbDocument(contentsOf: file), parameters = document.preview3DParameters()
        #expect(parameters.cutouts.isEmpty)
    }

    @Test func nativePCBParametersAndSpecialStringsResolveWithoutChangingBytes() async throws {
        let file = try Corpus.removed("luxonis_oak-hardware/NG2092_OAK-D-IoT-40/PCB/NG2092.PcbDoc")
        let document = try await PcbDocument(contentsOf: file), board = document.board
        #expect(!board.componentParameters.isEmpty)
        let values = ["Revision": "A", "project_title": "Native board title"]
        let resolver = TextResolver(projectParameters: values)
        let scene = PCBScene(board, text: .init(parameters: values, boardName: file.lastPathComponent))
        // A framed text lays out one scene line per source line.
        let lines = Dictionary(grouping: scene.objects.compactMap { o -> (SceneIdentity, String)? in
            if case let .text(t) = o.geometry { (o.identity, t.text) } else { nil } }, by: \.0).values.map { $0.map(\.1) }
        #expect(lines.contains(["Native board title", "A"]))
        var checks = 0
        for id in board.texts.ids {
            let text = board.texts[id]!
            if text.text.first == "." {
                #expect(resolver.resolve(text, in: board, boardName: file.lastPathComponent) != nil)
                checks += 1
            }
        }
        // Exercise each system string against the native component, layer and parameter facts too.
        let owner = try #require(board.components.ids.first(where: { _ in true }))
        var text = PcbText(header: .init(layer: board.components[owner]!.layer, component: owner), x: 0, y: 0, height: 100_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "Arial", text: ".Designator")
        #expect(resolver.resolve(text, in: board) == board.components[owner]!.designator)
        text.text = ".Board_Name"; #expect(resolver.resolve(text, in: board, boardName: file.lastPathComponent) == file.lastPathComponent)
        text.text = ".Revision"; #expect(resolver.resolve(text, in: board) == "A")
        #expect(checks > 0)
        #expect(document.preview3DParameters().cutouts.isEmpty)
        #expect(try document.preservingData() == Data(contentsOf: file))
    }
}
