#if os(macOS)
import Foundation
import CoreGraphics
import ImageIO
import Testing
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport

private final class ProbeSearchCLIMarker {}
@Suite struct ProbeSearchCLITests {
    private func run(_ arguments: [String]) throws -> TestProcess.Result {
        let executable = Bundle(for: ProbeSearchCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        return try TestProcess.run(executable, arguments)
    }
    @Test func elsewhereChannelNamesAgreeInJSONAndText() throws {
        let folder = Corpus.package.appending(path: ".build/probe-search-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\nHierarchyMode=2\n[Document1]\nDocumentPath=Top.SchDoc\n[Document2]\nDocumentPath=M.SchDoc\n".utf8).write(to: project)
        try schematicFixture(["|RECORD=31", "|RECORD=15|UNIQUEID=REPEATSS", "|RECORD=32|OWNERINDEX=1|TEXT=Repeat(M, 1, 2)",
            "|RECORD=33|OWNERINDEX=1|TEXT=M.SchDoc", "|RECORD=1|UNIQUEID=TOPPART1", "|RECORD=34|OWNERINDEX=4|TEXT=U1"])
            .write(to: folder.appending(path: "Top.SchDoc"))
        try schematicFixture(["|RECORD=31", "|RECORD=4|TEXT=Channel label"]).write(to: folder.appending(path: "M.SchDoc"))
        let args = ["probe", project.path, "--part", "U1", "--find", "Channel label", "--kinds", "text"]
        let json = try run(args + ["--json"])
        try #require(json.status == 0, "\(json.err)")
        struct Output: Decodable { var search: ProbeSearch.Result }
        let result = try JSONDecoder().decode(Output.self, from: Data(json.out.utf8))
        #expect(result.search.elsewhere.map(\.name) == ["M.SchDoc (A)", "M.SchDoc (B)"])
        let plain = try run(args)
        #expect(plain.status == 0 && plain.out.contains("elsewhere M.SchDoc (A)") && plain.out.contains("elsewhere M.SchDoc (B)"))
    }

    @Test func findJSONKindsAndArtworkOnlyComponentRendering() throws {
        let folder = Corpus.package.appending(path: ".build/probe-search-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n[Document3]\nDocumentPath=B.PcbDoc\n".utf8).write(to: project)
        for (name, part) in [("A", "R1"), ("B", "R2")] {
            try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART000\(name)", "|RECORD=34|OWNERINDEX=1|TEXT=\(part)",
                                  "|RECORD=2|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|PINLENGTH=100|DESIGNATOR=1|NAME=IO",
                                  "|RECORD=25|TEXT=Signal|LOCATION.X=100|LOCATION.Y=100", "|RECORD=4|TEXT=Signalish"])
                .write(to: folder.appending(path: name + ".SchDoc"))
        }
        func le(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
        // One component with silk only: no copper primitive can hide a broken component-rendering path.
        let payload = [UInt8(33)] + le(12, 2) + le(65535, 2) + le(65535, 2) + le(0, 2) + le(-1)
            + [0, 0, 1_000_000, 0, 100_000].flatMap { le($0) }
        let board = Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top Layer")),
                                 ("Components6/Data", props("|LAYER=TOP|SOURCEDESIGNATOR=R1|PATTERN=Signal")),
                                 ("PrimitiveParameters/Data", props("|ID=Component#0|COUNT=1") + props("|NAME=Comment|VALUE=.1uF")),
                                 ("Tracks6/Data", [4] + le(payload.count) + payload + [4] + le(payload.count) + payload)]).bytes)
        try board.write(to: folder.appending(path: "B.PcbDoc"))
        struct Output: Decodable { let probe: NetProbe; let search: ProbeSearch.Result }
        let rendered = folder.appending(path: "tiles")
        let part = try run(["probe", project.path, "--part", "R1", "--find", "Signal", "--whole-word", "--render", rendered.path, "--json"])
        try #require(part.status == 0, "\(part.err)")
        let value = try JSONDecoder().decode(Output.self, from: Data(part.out.utf8))
        #expect(value.search.total == 3 && value.search.tiles.map(\.count) == [1, 1])
        #expect(value.search.perKind == ["netLabel": 2, "designator": 1])
        #expect(value.search.elsewhere.map(\.name) == ["B.SchDoc"])
        #expect(value.search.tiles.last?.matches.first?.object == .pcb(PrimitiveRef(.tracks, 0)))
        #expect(value.probe.footprints == ["Signal"])
        #expect(value.probe.tiles.last?.side == PcbLayer(0x01000001))
        let png = try #require(FileManager.default.contentsOfDirectory(at: rendered, includingPropertiesForKeys: nil).first { $0.lastPathComponent.contains("Topside") })
        let source = try #require(CGImageSourceCreateWithURL(png as CFURL, nil)), image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let bitmap = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try #require(bitmap.data).assumingMemoryBound(to: UInt8.self)
        let center = (image.height / 2 * image.width + image.width / 2) * 4
        #expect((0..<3).allSatisfy { pixels[center + $0] > 120 })
        let net = try run(["probe", project.path, "--net", "Signal", "--find", "signal", "--kinds", "netLabel", "--whole-word", "--json"])
        try #require(net.status == 0, "\(net.err)")
        #expect(try JSONDecoder().decode(Output.self, from: Data(net.out.utf8)).search.total == 2)
        let exact = try run(["probe", project.path, "--part", "R1", "--find", "signal", "--match-case", "--json"])
        #expect(try JSONDecoder().decode(Output.self, from: Data(exact.out.utf8)).search.total == 0)
        let literal = try run(["probe", project.path, "--part", "R1", "--find", ".1uF", "--kinds", "designator", "--match-case", "--json"])
        try #require(literal.status == 0, "\(literal.err)")
        let comment = try JSONDecoder().decode(Output.self, from: Data(literal.out.utf8)).search
        #expect(comment.total == 1 && comment.perKind == ["designator": 1])
        #expect(comment.tiles.last?.matches.map(\.object) == [.pcb(PrimitiveRef(.tracks, 0))])
        for flags in [["--find"], ["--find", "Signal", "--kinds", "bogus"], ["--kinds", "net"], ["--whole-word"], ["--find", ""]] {
            #expect(try run(["probe", project.path, "--part", "R1"] + flags + ["--json"]).status != 0)
        }
        #expect(try Data(contentsOf: folder.appending(path: "B.PcbDoc")) == board)
    }

    /// `--destinations`: a repeated-sheet copy's BomDoc line and its own Variant Manager row with the variant's fitting.
    @Test func destinationsKeepChannelCopyAndVariant() throws {
        let folder = Corpus.package.appending(path: ".build/probe-search-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "P.PrjPcb")
        try Data(("[Design]\nHierarchyMode=2\nChannelDesignatorFormatString=$ChannelIndex$Component\n[Document1]\nDocumentPath=Top.SchDoc\n"
            + "[Document2]\nDocumentPath=M.SchDoc\n[Document3]\nDocumentPath=P.BomDoc\n[ProjectVariant1]\nDescription=Lite\nVariationCount=1\n"
            + "Variation1=Designator=2R1|UniqueId=\\2REPEATSS\\PART0001|Kind=1\n").utf8).write(to: project)
        try schematicFixture(["|RECORD=31", "|RECORD=15|UNIQUEID=REPEATSS", "|RECORD=32|OWNERINDEX=1|TEXT=Repeat(M, 1, 2)",
            "|RECORD=33|OWNERINDEX=1|TEXT=M.SchDoc"]).write(to: folder.appending(path: "Top.SchDoc"))
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=R", "|RECORD=34|OWNERINDEX=1|TEXT=R1"])
            .write(to: folder.appending(path: "M.SchDoc"))
        try Data("|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R\n".utf8).write(to: folder.appending(path: "P.BomDoc"))
        let args = ["probe", project.path, "--part", "2R1", "--variant", "Lite", "--destinations"]
        let json = try run(args + ["--json"])
        try #require(json.status == 0, "\(json.err)")
        struct Output: Decodable { var destinations: ProbeDestinations }
        let result = try JSONDecoder().decode(Output.self, from: Data(json.out.utf8)).destinations
        #expect(result.variant == "Lite" && result.variants.map(\.designator) == ["2R1"] && result.variants.map(\.fitting) == [.notFitted])
        #expect(result.bom.map(\.designators) == [["1R1", "2R1"]] && result.bom.map(\.quantity) == [1])
        let plain = try run(args)
        #expect(plain.status == 0 && plain.out.contains("bom P.BomDoc line 1: 1R1, 2R1 ×1") && plain.out.contains("variant Lite 2R1 M.SchDoc (B): Not Fitted"))
    }
}
#endif
