import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorWorkspace

@MainActor @Test(.isolatedSettings) func componentProbeAppPreviewKeepsSilkOnlyArtwork() async throws {
    installTestTileRenderer()
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func le(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    let payload = [UInt8(33)] + le(12, 2) + le(65535, 2) + le(65535, 2) + le(0, 2) + le(-1)
        + [0, 0, 1_000_000, 0, 100_000].flatMap { le($0) }
    try Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top Layer")),
                      ("Components6/Data", props("|LAYER=TOP|SOURCEDESIGNATOR=R1|PATTERN=R")),
                      ("Tracks6/Data", [4] + le(payload.count) + payload)]).bytes).write(to: folder.appending(path: "B.PcbDoc"))
    let url = folder.appending(path: "P.PrjPcb")
    try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n".utf8).write(to: url)
    let model = BoardViewModel()
    await model.openProject(url)
    do {
        let project = try #require(model.projects.first)
        let snapshot = try await project.session.snapshot()
        let probe = try #require(snapshot.compiled.probe(parts: ["R1"]))
        let tile = try #require(probe.tiles.first)
        let state = BoardViewModel.ProbeState(project: project.url, variant: nil, probe: probe, requested: .now,
                                             compile: snapshot.id, query: { $0.probe(parts: ["R1"]) })
        let image = try #require(await model.image(for: tile, of: state, width: 320, height: 200))
        let bitmap = try #require(CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 320 * 4,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: 320, height: 200))
        let pixels = try #require(bitmap.data).assumingMemoryBound(to: UInt8.self), center = (100 * 320 + 160) * 4
        #expect((0..<3).allSatisfy { pixels[center + $0] > 120 })
        await model.closeProject(url)
    } catch { await model.closeProject(url); throw error }
}
