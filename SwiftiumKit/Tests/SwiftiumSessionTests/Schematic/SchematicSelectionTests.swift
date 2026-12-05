import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumSession

@Suite struct SchematicSelectionTests {
    @Test func pasteAndDuplicateSnapOnlyTheAnchorAndRejectInvalidGrids() throws {
        let document = try SchematicDocument(data: schematicFixture(["|RECORD=31",
            "|RECORD=27|LOCATIONCOUNT=2|X1=3|Y1=7|X2=13|Y2=7",
            "|RECORD=25|LOCATION.X=8|LOCATION.Y=7|TEXT=Signal"]))
        let copied = try SchematicSelection(document: document, ids: Array(document.schematic.drawingOrder.dropFirst()))
        let empty = try SchematicDocument.newSheet(), point = SchematicPoint(x: 4_499_999, y: -5_500_000)
        let edited = try copied.placing(at: point).apply(to: empty)
        let reopened = try SchematicDocument(data: empty.preservingData(edited.schematic)).schematic
        #expect(reopened.nodes[reopened.drawingOrder[1]]?.content == .path([.init(x: 4_000_000, y: -6_000_000), .init(x: 5_000_000, y: -6_000_000)], closed: false))
        #expect(reopened.nodes[reopened.drawingOrder[2]]?.location == .init(x: 4_500_000, y: -6_000_000))
        let exact = try copied.placing(at: point, grid: 1).apply(to: empty).schematic
        #expect(exact.all(SchematicWire.init).first?.vertices.first == point)
        let metric = try copied.placing(at: point, grid: 19_685.03937).apply(to: empty).schematic
        #expect(metric.all(SchematicWire.init).first?.vertices.first == .init(x: 4_507_874, y: -5_492_126))
        for grid in [Double.nan, .infinity, -1, 0, 0.5, 100_000_001] {
            #expect(throws: CommandError.self) { try copied.placing(at: point, grid: grid) }
        }
        #expect(throws: CommandError.self) { try copied.placing(at: .init(x: .max, y: 0)) }
    }

    /// B1818: Space, Shift+Space, X and Y turn a floating paste about its anchor (the wire's first vertex), as a placed part turns.
    @Test func aFloatingPasteTurnsAndFlipsAboutItsAnchor() throws {
        let document = try SchematicDocument(data: schematicFixture(["|RECORD=31",
            "|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=10|X2=30|Y2=10",
            "|RECORD=25|LOCATION.X=20|LOCATION.Y=10|TEXT=Signal"]))
        let copied = try SchematicSelection(document: document, ids: Array(document.schematic.drawingOrder.dropFirst()))
        let empty = try SchematicDocument.newSheet(), at = SchematicPoint(x: 1_000_000, y: 1_000_000)
        func placed(_ s: SchematicSelection) throws -> (wire: [SchematicPoint], label: SchematicPoint?, orientation: Int?) {
            let sheet = try s.placing(at: at, grid: 1).apply(to: empty).schematic
            return (sheet.all(SchematicWire.init).first?.vertices ?? [], sheet.all(SchematicNetLabel.init).first?.location,
                    sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .netLabel }?.orientation)
        }
        let turned = try placed(copied.turned(quarterTurns: 1))
        #expect(turned.wire == [at, .init(x: 1_000_000, y: 3_000_000)] && turned.label == .init(x: 1_000_000, y: 2_000_000) && turned.orientation == 1)
        #expect(try placed(copied.turned(quarterTurns: -1)).wire == [at, .init(x: 1_000_000, y: -1_000_000)])
        #expect(try placed(copied.turned(flip: true)).wire == [at, .init(x: -1_000_000, y: 1_000_000)])
        #expect(try placed(copied.turned(quarterTurns: 1).turned(quarterTurns: -1)).wire == placed(copied).wire)
        // The copy keeps its own geometry (a turn forks the fragment).
        #expect(try placed(copied).wire == [at, .init(x: 3_000_000, y: 1_000_000)])
    }

    @Test func copiedPartsKeepOwnersFontsModelsAndUndoAsOneStep() async throws {
        let source = try SchematicDocument(data: schematicFixture([
            "|RECORD=31|FONTIDCOUNT=1|FONTNAME1=Arial|SIZE1=13|BOLD1=T",
            "|RECORD=1|LIBREFERENCE=R|UNIQUEID=AAAAAAAA|LOCATION.X=10|LOCATION.Y=20",
            "|RECORD=34|OWNERINDEX=1|TEXT=R123|LOCATION.X=11|LOCATION.Y=21|UNIQUEID=BBBBBBBB",
            "|RECORD=2|OWNERINDEX=1|LOCATION.X=10|LOCATION.Y=20|PINLENGTH=10|DESIGNATOR=1|UNIQUEID=CCCCCCCC",
            "|RECORD=41|OWNERINDEX=1|NAME=Value|TEXT=10k|LOCATION.X=12|LOCATION.Y=22|FONTID=1",
            "|RECORD=44|OWNERINDEX=1", "|RECORD=45|OWNERINDEX=5|MODELNAME=0603|MODELTYPE=PCBLIB|ISCURRENT=T|DATALINKSLOCKED=T",
            "|RECORD=46|OWNERINDEX=6", "|RECORD=48|OWNERINDEX=6"
        ]))
        let copied = try SchematicSelection(document: source, ids: [source.schematic.drawingOrder[1], source.schematic.drawingOrder[3]])
        #expect(copied.fragment.nodes.count == 8)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Target.SchDoc")
        try await SheetFile.create(at: url)
        let project = try await ProjectSession.open(document: url, store: DocumentStore()), editor = try await project.sheetEditor(at: url.path)
        let before = await editor.current
        let edit = try copied.placing(at: .init(x: 4_000_000, y: 5_000_000))
        let result = try await editor.apply([edit], base: before.token, label: "Paste")
        #expect(result.changes.added.count == 8)
        #expect(await editor.state().undoCount == 1)
        let sheet = await editor.current.document.schematic
        let kinds = sheet.drawingOrder.dropFirst().compactMap { sheet.nodes[$0]?.recordKind }
        #expect(kinds == [1, 34, 2, 41, 44, 45, 46, 48])
        let part = sheet.drawingOrder[1], designator = sheet.nodes[sheet.drawingOrder[2]]!
        #expect(sheet.nodes[part]?.location == .init(x: 4_000_000, y: 5_000_000))
        #expect(designator.content == .text("R?") && designator.parent == part)
        let uids = sheet.nodes.ids.compactMap { sheet.nodes[$0]?.properties["UNIQUEID"] }
        #expect(Set(uids).count == uids.count && Set(uids).isDisjoint(with: ["AAAAAAAA", "BBBBBBBB", "CCCCCCCC"]))
        guard case let .sheet(_, _, fonts)? = sheet.nodes[sheet.drawingOrder[0]]?.content else { Issue.record("Missing fonts"); return }
        #expect(fonts.last?.name == "Arial" && fonts.last?.size == 13 && fonts.last?.bold == true)
        #expect(designator.font == fonts.count)
        try await editor.save()
        let reopened = try SchematicDocument(contentsOf: url)
        #expect(reopened.schematic.drawingOrder.dropFirst().compactMap { reopened.schematic.nodes[$0]?.recordKind } == kinds)
        #expect(reopened.schematic.nodes.ids.contains { reopened.schematic.nodes[$0]?.properties["MODELNAME"] == "0603" && reopened.schematic.nodes[$0]?.properties["DATALINKSLOCKED"] == "T" })
        _ = try await editor.undo(); #expect(await editor.current.document.schematic.nodes.count == 1)
        _ = try await editor.redo(); #expect(await editor.current.document.schematic.nodes.count == 9)
        _ = try await editor.apply([.delete([part])], base: await editor.current.token, label: "Cut")
        #expect(await editor.current.document.schematic.nodes.count == 1)
        _ = try await editor.undo(); #expect(await editor.current.document.schematic.nodes.count == 9)
        await project.close()
    }

    @Test func wiresAndLabelsTranslateTogetherAndImageCopyRefuses() throws {
        let document = try SchematicDocument(data: schematicFixture(["|RECORD=31",
            "|RECORD=27|LOCATIONCOUNT=3|X1=10|Y1=10|X2=20|Y2=10|X3=20|Y3=20|UNIQUEID=AAAAAAAA",
            "|RECORD=25|LOCATION.X=15|LOCATION.Y=10|TEXT=Signal|UNIQUEID=BBBBBBBB"]))
        let copied = try SchematicSelection(document: document, ids: Array(document.schematic.drawingOrder.dropFirst()))
        let empty = try SchematicDocument.newSheet(), edited = try copied.placing(at: .init(x: 5_000_000, y: 6_000_000)).apply(to: empty)
        let result = try SchematicDocument(data: empty.preservingData(edited.schematic))
        guard case let .path(points, _)? = result.schematic.nodes[result.schematic.drawingOrder[1]]?.content else { Issue.record("Missing wire"); return }
        #expect(points == [.init(x: 5_000_000, y: 6_000_000), .init(x: 6_000_000, y: 6_000_000), .init(x: 6_000_000, y: 7_000_000)])
        #expect(result.schematic.nodes[result.schematic.drawingOrder[2]]?.location == .init(x: 5_500_000, y: 6_000_000))
        let uids = result.schematic.nodes.ids.compactMap { result.schematic.nodes[$0]?.properties["UNIQUEID"] }
        #expect(Set(uids).count == uids.count && Set(uids).isDisjoint(with: ["AAAAAAAA", "BBBBBBBB"]))
        let image = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=30|FILENAME=logo.png"]))
        #expect(throws: CommandError.self) { try SchematicSelection(document: image, ids: [image.schematic.drawingOrder[1]]) }
        let custom = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=17|TEXT=Power|OBJECTDEFINITIONID=CustomPower"]))
        #expect(throws: CommandError.self) { try SchematicSelection(document: custom, ids: [custom.schematic.drawingOrder[1]]) }
    }

    @Test func damagedOwnedRecordsRefuseCopy() throws {
        let document = try SchematicDocument(data: schematicFixture(["|RECORD=31",
            "|RECORD=1|LIBREFERENCE=R", "|RECORD=2|OWNERINDEX=1|PINLENGTH=bad"]))
        #expect(!document.problems.isEmpty)
        #expect(document.schematic.nodes[document.schematic.drawingOrder[2]]?.parent == nil)
        #expect(throws: CommandError.self) {
            try SchematicSelection(document: document, ids: [document.schematic.drawingOrder[1]])
        }
    }

    @Test func nativeCopyKeepsRecordTokensEncodingAndOrder() throws {
        let url = Corpus.root.appending(path: "openrex-v1i1/design/[26] - PWR PMIC.SchDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native clipboard corpus missing") }
        let bytes = try Data(contentsOf: url), native = try SchematicDocument(contentsOf: url)
        for kind in [SchematicRecord.component, .wire, .netLabel] {
        let id = try #require(native.schematic.drawingOrder.first { native.schematic.nodes[$0]?.record == kind })
        let copied = try SchematicSelection(document: native, ids: [id])
        let target = try SchematicDocument.newSheet()
        let edited = try copied.placing(at: copied.anchor, grid: 1).apply(to: target)
        let data = try target.preservingData(edited.schematic), reopened = try SchematicDocument(data: data)
        let appended = Array(reopened.schematic.drawingOrder.dropFirst())
        #expect(appended.count == copied.fragment.drawingOrder.count)
        func tokens(_ raw: Data, designator: Bool) -> [Data] {
            let changed = ["OWNERINDEX", "OWNERINDEXADDITIONALLIST", "UNIQUEID", "INDEXINSHEET", "FONTID", "NAME_CUSTOMFONTID", "DESIGNATOR_CUSTOMFONTID", "TEXTFONTID"] + (designator ? ["TEXT", "%UTF8%TEXT"] : [])
            return raw.dropFirst(4).dropLast().split(separator: 0x7c, omittingEmptySubsequences: false).map(Data.init).filter { token in
                let key = String(decoding: token.prefix { $0 != 0x3d }, as: UTF8.self).uppercased()
                return !token.isEmpty && !changed.contains(key)
            }
        }
        for (from, to) in zip(copied.fragment.drawingOrder, appended) {
            let expected = try #require(copied.fragment.copiedRecords[from]), source = try #require(reopened.original.nodes.source(of: to))
            let actual = Data(reopened.streams[Int(source.stream)].data[source.range])
            #expect(tokens(actual, designator: copied.fragment.nodes[from]?.record == .designator) == tokens(expected, designator: copied.fragment.nodes[from]?.record == .designator))
            #expect(reopened.schematic.nodes[to]?.properties["INDEXINSHEET"].flatMap(Int.init).map { $0 < 0 } ?? true)
            if let font = copied.fragment.nodes[from]?.font, copied.fonts.indices.contains(font - 1),
               case let .sheet(_, _, targetFonts)? = reopened.schematic.nodes[reopened.schematic.drawingOrder[0]]?.content,
               let targetFont = reopened.schematic.nodes[to]?.font, targetFonts.indices.contains(targetFont - 1) {
                #expect(copied.fonts[font - 1] == targetFonts[targetFont - 1])
            }
        }
        }
        #expect(try Data(contentsOf: url) == bytes)
    }
}
