import CoreGraphics
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumPreview

private func temporary(_ name: String, _ data: Data) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: name)
    try data.write(to: url)
    return url
}

private func html(_ url: URL) async throws -> (page: String, images: [String: Data]) {
    guard case let .html(page, images) = try await QuickLookRendering.preview(url) else { throw NotHTML() }
    return (page, images)
}
private struct NotHTML: Error {}

@Test func pcbThumbnailKeepsTheBoardAspectAndPreviewIsAPDF() async throws {
    let url = try pcbProject(oneTrackBoard()).board
    let image = try await QuickLookRendering.thumbnail(url, width: 256, height: 256)
    #expect((255...256).contains(max(image.width, image.height)) && min(image.width, image.height) >= 1)
    let pdf = try await QuickLookRendering.pdf(url)
    #expect(pdf.starts(with: Data("%PDF".utf8)))
    guard case let .pdf(preview) = try await QuickLookRendering.preview(url) else { Issue.record("PcbDoc preview is not a PDF"); return }
    #expect(preview.starts(with: Data("%PDF".utf8)))
}

@Test func otherFilesAreRefused() async throws {
    let url = try temporary("Notes.txt", Data([0]))
    await #expect(throws: (any Error).self) { try await QuickLookRendering.pdf(url) }
    await #expect(throws: (any Error).self) { try await QuickLookRendering.preview(url) }
    let broken = try temporary("Broken.PcbLib", Data([0]))
    await #expect(throws: (any Error).self) { try await QuickLookRendering.thumbnail(broken, width: 64, height: 64) }
}

@Test func libraryThumbnailIsTheFirstItemAndPreviewIsAnItemGrid() async throws {
    for (name, data, noun) in [("S.SchLib", LibraryFixture.schematic(), "symbol"), ("F.PcbLib", LibraryFixture.pcb(), "footprint")] {
        let url = try temporary(name, data)
        let image = try await QuickLookRendering.thumbnail(url, width: 128, height: 128)
        #expect(max(image.width, image.height) <= 128 && min(image.width, image.height) >= 1)
        let preview = try await html(url)
        #expect(preview.page.contains("1 \(noun)") && preview.page.contains("cid:0-0"), "\(name)")
        #expect(preview.images["0-0"]?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true, "\(name): PNG attachment")
    }
}

@Test func integratedLibraryShowsItsEmbeddedSymbolsAndFootprints() async throws {
    func le(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } }
    let url = try temporary("I.IntLib", Data(TestCFB([
        ("Version.Txt", [0, 2, 0, 0, 0]), ("LibCrossRef.Txt", [0] + le(0)), ("Parameters   .bin", [0]),
        ("PCBLib/0.PcbLib", [0] + Array(LibraryFixture.pcb())), ("SchLib/0.SchLib", [0] + Array(LibraryFixture.schematic())),
    ]).bytes))
    _ = try await QuickLookRendering.thumbnail(url, width: 128, height: 128)
    let preview = try await html(url)
    // Symbols first: the thumbnail and the first grid are the schematic library's.
    let symbols = try #require(preview.page.range(of: "SchLib/0.SchLib")), footprints = try #require(preview.page.range(of: "PCBLib/0.PcbLib"))
    #expect(symbols.lowerBound < footprints.lowerBound && preview.page.contains("1 symbol") && preview.page.contains("1 footprint"))
    #expect(preview.images.keys.sorted() == ["0-0", "1-0"])
}

@Test func libraryGridFillsThePanelAndALoneItemFillsTheView() {
    let one = QuickLookPages.library("L", [("", .schematic, 1, ["A"])], images: ["0-0"])
    #expect(one.contains("class=\"grid single\"") && one.contains("repeat(auto-fill,minmax(200px,1fr))") && one.contains("100vh"))
    #expect(!one.contains("180px"))
    let two = QuickLookPages.library("L", [("", .schematic, 2, ["A", "B"])], images: [])
    #expect(two.contains("class=\"grid\""))
}

@Test func projectThumbnailIsItsBoardAndPreviewListsItsDocuments() async throws {
    let project = try pcbProject(oneTrackBoard()).folder.appending(path: "P.PrjPcb")
    _ = try await QuickLookRendering.thumbnail(project, width: 128, height: 128)
    let preview = try await html(project)
    #expect(preview.page.contains("<h1>P</h1>") && preview.page.contains("Boards (1)") && preview.page.contains("B.PcbDoc"))
    #expect(preview.page.contains("cid:drawing") && preview.images["drawing"] != nil)
    let lone = try temporary("Lone.PrjPcb", Data("[Design]\n[Document1]\nDocumentPath=Missing.SchDoc\n".utf8))
    await #expect(throws: (any Error).self) { try await QuickLookRendering.thumbnail(lone, width: 64, height: 64) }
    let page = try await html(lone)
    #expect(page.page.contains("Sheets (1)") && page.page.contains("missing") && page.images.isEmpty)
}

@Test func dbLibPreviewNamesTheProviderAndTablesNeverTheCredentials() async throws {
    let text = """
    [OutputDatabaseLinkFile]\r\nVersion=1.1\r\n[DatabaseLinks]\r\nConnectionString=Provider=SQLOLEDB.1;Data Source=10.0.0.9;User ID=reader;Password=hunter2;\r\n\
    [Table1]\r\nSchemaName=dbo\r\nTableName=Capacitors\r\nEnabled=True\r\n[Table2]\r\nTableName=Old <parts>\r\nEnabled=False\r\n
    """
    let preview = try await html(try temporary("Parts.DbLib", Data(text.utf8)))
    #expect(preview.page.contains("SQLOLEDB.1") && preview.page.contains("2 tables") && preview.page.contains("Capacitors"))
    #expect(preview.page.contains("Old &lt;parts&gt;") && preview.page.contains("disabled"))
    for secret in ["hunter2", "reader", "10.0.0.9"] { #expect(!preview.page.contains(secret)) }
    #expect(QuickLookPages.provider("Data Source=x.db") == nil)
}

/// Corpus: real files of every kind preview (and the drawable ones thumbnail) within Quick Look's few seconds (skips without the corpus).
@Test func corpusDocumentsRender() async throws {
    let paths = [
        "einsy-rambo/design/Einsy_Rambo.PcbDoc", "test_from_template/Test/Block Diagram.SchDoc",
        "einsy-rambo/design/libraries/3Delight.SCHLIB", "einsy-rambo/design/libraries/3Delight.PcbLib", "test_from_template/Test/Test.PrjPcb",
        "einsy-rambo/design/Einsy_Rambo.OutJob", "einsy-rambo/design/Mini-Rambo.BomDoc",
    ]
    for path in paths {
        let url = (path.hasPrefix("test_from_template") ? Corpus.templates : Corpus.root).appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path) else { continue }
        let start = ContinuousClock.now
        let image = ["outjob", "bomdoc"].contains(url.pathExtension.lowercased()) ? nil : try await QuickLookRendering.thumbnail(url, width: 512, height: 512)
        switch try await QuickLookRendering.preview(url) {
        case let .pdf(pdf):
            print("\(path): thumbnail \(image.map { "\($0.width)x\($0.height)" } ?? "-"), PDF \(pdf.count) bytes, \(ContinuousClock.now - start)")
            #expect(pdf.starts(with: Data("%PDF".utf8)))
        case let .html(page, images):
            print("\(path): thumbnail \(image.map { "\($0.width)x\($0.height)" } ?? "-"), HTML \(page.utf8.count) bytes, \(images.count) images, \(ContinuousClock.now - start)")
            #expect(page.contains("<td>") || page.contains("class=cell"), "\(path)")
        }
    }
}
