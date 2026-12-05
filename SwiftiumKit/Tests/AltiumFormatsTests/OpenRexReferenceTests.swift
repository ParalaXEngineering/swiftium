import SwiftiumModel
import AltiumFormats
import AltiumContainer
import CryptoKit
import Foundation
import SwiftiumTestSupport
import Testing

// This optional candidate stays outside the fixed baseline corpus and R1-R10 gates.
@Test func openRexV1I1ReferenceImportsAndPreserves() async throws {
    let url = Corpus.refs.appending(path: "imx6rex_openrex_v1i1/source/OpenRex_V1I1_PCB.PcbDoc")
    guard FileManager.default.fileExists(atPath: url.path) else {
        try Test.cancel("Optional OpenRex V1I1 candidate absent under SWIFTIUM_REFS")
    }
    let data = try Data(contentsOf: url)
    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    try #require(hash == "8ad2f0044e725c1d3d70ad82956a198e5616f24862d8a3cc32da18392734d68b")
    let document = try await PcbDocument(data: data)
    #expect(document.problems.isEmpty)
    #expect(document.board.tracks.count == 31_162)
    #expect(document.board.pads.count == 3_831)
    #expect(document.board.vias.count == 2_373)
    #expect(document.board.components.count == 1_080)
    #expect(try document.preservingData() == data)
    #expect(try document.preservingEncodingExclusions().isEmpty)
}

@Test func openRexProjectAndEverySourceSchematicPreserve() async throws {
    let directory = Corpus.refs.appending(path: "imx6rex_openrex_v1i1/source")
    let projectURL = directory.appending(path: "OpenRex_V1I1.PrjPcb")
    guard FileManager.default.fileExists(atPath: projectURL.path) else {
        try Test.cancel("Optional OpenRex V1I1 candidate absent under SWIFTIUM_REFS")
    }
    let project = try ProjectDocument(contentsOf: projectURL)
    #expect(project.problems.isEmpty)
    #expect(project.preservingData() == (try Data(contentsOf: projectURL)))
    let references = project.resolveDocuments(relativeTo: directory)
    #expect(references.count == 33)
    #expect(references.allSatisfy { $0.status == .found && $0.candidates.count == 1 })
    #expect(references.filter { $0.kind == "schdoc" }.count == 31)
    #expect(references.filter { $0.kind == "pcbdoc" }.count == 1)
    #expect(references.filter { $0.kind == "outjob" && $0.issue == nil }.count == 1)
    let sheets = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension.lowercased() == "schdoc" }
    // Two older sheets are in the source archive but are not referenced by the project.
    #expect(sheets.count == 33)
    let referencedSheets = Set(references.filter { $0.kind == "schdoc" }.flatMap(\.candidates))
    var designatorsByUniqueID: [String: [String]] = [:]
    var componentCount = 0
    var symbolNames: Set<String> = []
    for url in sheets {
        let document = try SchematicDocument(contentsOf: url)
        #expect(document.problems.isEmpty, "\(url.lastPathComponent)")
        #expect(document.preservingData() == (try Data(contentsOf: url)), "\(url.lastPathComponent)")
        guard referencedSheets.contains(url.path) else { continue }
        let nodes = document.schematic.nodes
        for id in nodes.ids where nodes[id]?.recordKind == 1 {
            let node = try #require(nodes[id])
            componentCount += 1
            if let name = node.properties["LIBREFERENCE"] { symbolNames.insert(name) }
            let uniqueID = try #require(node.properties["UNIQUEID"])
            for child in nodes.ids where nodes[child]?.parent == id && nodes[child]?.recordKind == 34 {
                designatorsByUniqueID[uniqueID, default: []].append(try #require(nodes[child]?.properties["TEXT"]))
            }
        }
    }
    #expect(componentCount == 1_140)
    #expect(symbolNames.count == 164)
    let pcb = try await PcbDocument(contentsOf: directory.appending(path: "OpenRex_V1I1_PCB.PcbDoc"))
    #expect(pcb.board.components.count == 1_080)
    #expect(Set(pcb.board.components.ids.compactMap { pcb.board.components[$0]?.pattern }).count == 78)
    for id in pcb.board.components.ids {
        let row = try #require(pcb.board.components[id])
        let uniqueID = try #require(row.sourceUniqueID.split(separator: "\\").last)
        #expect(designatorsByUniqueID[String(uniqueID)] == [row.designator], "\(row.designator)")
    }
}

@Test func openRexTypedTrackEditChangesOnlyExpectedBytes() async throws {
    let url = Corpus.refs.appending(path: "imx6rex_openrex_v1i1/source/OpenRex_V1I1_PCB.PcbDoc")
    guard FileManager.default.fileExists(atPath: url.path) else {
        try Test.cancel("Optional OpenRex V1I1 candidate absent under SWIFTIUM_REFS")
    }
    var document = try await PcbDocument(contentsOf: url)
    let id = try #require(document.board.tracks.ids.first { _ in true })
    var row = try #require(document.board.tracks[id])
    row.width += 10_000
    try document.board.tracks.update(id, to: row)
    let source = try #require(document.board.tracks.source(of: id))
    let stream = document.source.streams[Int(source.stream)]
    var expected = Data(stream.bytes)
    // five framing bytes and width at payload offset 29.
    let offset = source.range.lowerBound + 5 + 29
    expected.replaceSubrange(offset..<offset + 4, with: (0..<4).map { UInt8(truncatingIfNeeded: row.width >> (8 * $0)) })
    let saved = try CompoundFile(data: document.preservingData())
    for original in document.source.container.streams {
        let result = try #require(saved.stream(original.path))
        #expect(Data(saved.bytes(of: result)) == (original.path == stream.path ? expected : Data(document.source.container.bytes(of: original))), "\(original.path)")
    }
    let reopened = try await PcbDocument(data: saved.data, document: document.board.document)
    #expect(reopened.board.tracks[id]?.width == row.width)
}
