import Foundation
import AltiumContainer
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

@Test func embeddedModelsValidateMetadataPayloadAndLimits() throws {
    let compressed: [UInt8] = [120,156,243,12,246,215,53,52,48,54,48,214,53,50,180,230,242,112,117,116,113,13,178,118,245,115,9,118,117,182,118,113,12,113,132,177,129,148,174,39,178,90,0,146,61,13,214]
    func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
    func fixture(checksum: String = "0", duplicate: Bool = false) throws -> EmbeddedPCBModels {
        let text = Array("|ID={fixture}|NAME=../../unsafe.step|EMBED=TRUE|CHECKSUM=\(checksum)|".utf8) + [0]
        let record = le(text.count) + text
        var streams = [("Models/Header", le(duplicate ? 2 : 1)), ("Models/Data", duplicate ? record + record : record), ("Models/0", compressed)]
        if duplicate { streams.append(("Models/1", compressed)) }
        return try EmbeddedPCBModels(container: CompoundFile(data: Data(TestCFB(streams).bytes)))
    }
    let models = try fixture()
    #expect(models.models[0].name == "../../unsafe.step")
    #expect(try models.stepPayload(modelID: "{fixture}").starts(with: Data("ISO-10303-21;".utf8)))
    #expect(try fixture(duplicate: true).stepPayload(modelID: "{fixture}") == models.stepPayload(modelID: "{fixture}"))
    #expect(throws: LibraryError.self) { try models.stepPayload(modelID: "missing") }
    #expect(throws: LibraryError.self) { try models.stepPayload(modelID: "{fixture}", maximumBytes: 10) }
    #expect(throws: LibraryError.self) { try fixture(checksum: "1").stepPayload(modelID: "{fixture}") }
}

@Test func embeddedModelsValidateReferenceBoardPayloads() throws {
    var count = 0
    for reference in [Reference.r1, Reference.r2, Reference.r3] {
        let file = try Corpus.file(reference)
        let container = try CompoundFile(data: Data(contentsOf: file))
        let assets = try EmbeddedPCBModels(container: container)
        for id in Set(assets.models.map(\.id)) {
            let payload = try assets.stepPayload(modelID: id)
            #expect(payload.starts(with: Data("ISO-10303-21;".utf8)))
        }
        count += assets.models.count
    }
    #expect(count == 264)
}

@Test func embeddedModelsRejectIncompleteOptionalStorage() throws {
    func assets(_ streams: [(String, [UInt8])]) throws -> EmbeddedPCBModels {
        try EmbeddedPCBModels(container: CompoundFile(data: Data(TestCFB(streams).bytes)))
    }
    #expect(try assets([("Unrelated", [1])]).models.isEmpty)
    #expect(try assets([("Models/Header", [0, 0, 0, 0]), ("Models/Data", [])]).models.isEmpty)
    #expect(throws: LibraryError.self) { try assets([("Models/Header", [1, 0, 0, 0])]) }
    #expect(throws: LibraryError.self) { try assets([("Models/Data", [])]) }
}
