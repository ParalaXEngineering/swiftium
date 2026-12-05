import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// Design Probe destinations: R1 on a sheet repeated twice (1R1, 2R1), a BomDoc storing its line, and a variant Lite that
/// does not fit copy 2.
private func writeDestinationProject(bom: Bool = true, variants: Bool = true, secondBom: Bool = false) throws -> URL {
    let folder = Corpus.package.appending(path: ".build/probe-destinations/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try schematicFixture(["|RECORD=31", "|RECORD=15|UNIQUEID=REPEATSS", "|RECORD=32|OWNERINDEX=1|TEXT=Repeat(M, 1, 2)",
                          "|RECORD=33|OWNERINDEX=1|TEXT=M.SchDoc"]).write(to: folder.appending(path: "Top.SchDoc"))
    try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=R",
                          "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k"]).write(to: folder.appending(path: "M.SchDoc"))
    var documents = ["Top.SchDoc", "M.SchDoc"]
    if bom {
        try Data("|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R\n".utf8).write(to: folder.appending(path: "P.BomDoc"))
        documents.append("P.BomDoc")
        if secondBom {
            try Data("|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R\n".utf8).write(to: folder.appending(path: "Q.BomDoc"))
            documents.append("Q.BomDoc")
        }
    }
    let variant = variants ? "[ProjectVariant1]\nDescription=Lite\nVariationCount=1\nVariation1=Designator=2R1|UniqueId=\\2REPEATSS\\PART0001|Kind=1\n" : ""
    try Data(("[Design]\nHierarchyMode=2\nChannelDesignatorFormatString=$ChannelIndex$Component\n"
        + documents.enumerated().map { "[Document\($0.offset + 1)]\nDocumentPath=\($0.element)\n" }.joined() + variant).utf8)
        .write(to: folder.appending(path: "P.PrjPcb"))
    return folder
}

@Suite struct ProbeDestinationsTests {
    @Test func repeatedSheetCopyKeepsItsVariantRowAndBomLine() async throws {
        let folder = try writeDestinationProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
        do {
            let lite = try await project.snapshot(variant: "Lite")
            let second = try await project.probeDestinations(["2R1"], in: lite)
            #expect(second.variant == "Lite")
            #expect(second.variants.map(\.designator) == ["2R1"] && second.variants.map(\.fitting) == [.notFitted])
            #expect(second.variants.first?.id.hasPrefix("\\2REPEATSS|") == true && second.variantsUnavailable == nil)
            let line = try #require(second.bom.first)
            #expect(second.bom.count == 1 && line.designators == ["1R1", "2R1"] && line.quantity == 1 && !line.derived && line.number == 1)
            #expect(URL(filePath: line.bom).lastPathComponent == "P.BomDoc" && second.bomUnavailable == nil)
            #expect(line.catalogID == "L.SchLib\\R" && line.id == line.bom + "|0")
            let first = try await project.probeDestinations(["1R1"], in: lite)
            #expect(first.variants.map(\.fitting) == [.fitted] && first.variants.first?.id.hasPrefix("\\1REPEATSS|") == true)
            let base = try await project.probeDestinations(["2R1"], in: try await project.snapshot())
            #expect(base.variant == nil && base.variants.map(\.fitting) == [nil] && base.bom.first?.quantity == 2)
            // A reference neither table has: both destinations say why.
            let missing = try await project.probeDestinations(["X9"], in: lite)
            #expect(missing.bom.isEmpty && missing.bomUnavailable == "No BomDoc line lists X9.")
            #expect(missing.variants.isEmpty && missing.variantsUnavailable?.contains("no row for X9") == true)
            await project.close()
        } catch { await project.close(); throw error }
    }

    @Test func projectWithoutBomDocOrVariantsSaysSo() async throws {
        let folder = try writeDestinationProject(bom: false, variants: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
        let result = try await project.probeDestinations(["1R1"], in: try await project.snapshot())
        await project.close()
        #expect(result.bom.isEmpty && result.bomUnavailable == "The project has no BomDoc.")
        #expect(result.variants.isEmpty && result.variantsUnavailable == "The project has no variants.")
    }

    /// Two BomDocs number their lines alike (both 0): each row is identified by its document and line.
    @Test func linesOfTwoBomDocsKeepDistinctIdentities() async throws {
        let folder = try writeDestinationProject(secondBom: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
        let result = try await project.probeDestinations(["1R1"], in: try await project.snapshot())
        await project.close()
        #expect(result.bom.map(\.line) == [0, 0] && Set(result.bom.map(\.id)).count == 2)
        #expect(result.bom.map { URL(filePath: $0.bom).lastPathComponent } == ["P.BomDoc", "Q.BomDoc"])
    }
}
