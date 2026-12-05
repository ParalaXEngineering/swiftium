#if os(macOS)
import Foundation
import SwiftiumTestSupport
import Testing

private final class FindSimilarCLIMarker {}
@Suite struct FindSimilarCLITests {
    @Test func queryMatchesLabelsAndRefusesInvalidRangesWithoutWriting() throws {
        let folder = Corpus.package.appending(path: ".build/i3a-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "S.SchDoc"), criteria = folder.appending(path: "Rules.json")
        let bytes = schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A", "|RECORD=25|TEXT=B", "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=100|X2=100|Y2=100"])
        try bytes.write(to: file)
        func run(_ rules: [[String: Any]], target: URL? = nil, extra: [String] = []) throws -> (Int32, Data) {
            try JSONSerialization.data(withJSONObject: rules).write(to: criteria)
            let process = try TestProcess.run(Bundle(for: FindSimilarCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
                ["find-similar", (target ?? file).path, "--criteria", criteria.path, "--json"] + extra)
            let result = Data(process.out.utf8)
            return (process.status, result)
        }
        let result = try run([["key": "Kind", "mode": "same", "value": "Net Label"], ["key": "Text", "mode": "any", "value": "A"]])
        #expect(result.0 == 0)
        let matches = try #require(JSONSerialization.jsonObject(with: result.1) as? [[String: Any]])
        #expect(matches.count == 2 && matches.allSatisfy { $0["path"] as? String == file.path })
        let preview = try run([["key": "Kind", "mode": "same", "value": "Wire"]], extra: ["--probe"])
        #expect(preview.0 == 0)
        let previewJSON = try #require(JSONSerialization.jsonObject(with: preview.1) as? [String: Any])
        #expect((previewJSON["matches"] as? [[String: Any]])?.count == 1)
        #expect(((previewJSON["probe"] as? [String: Any])?["tiles"] as? [[String: Any]])?.count == 1)
        let emptyPreview = try run([["key": "Kind", "mode": "same", "value": "Absent"]], extra: ["--probe"])
        #expect(emptyPreview.0 == 0)
        let emptyJSON = try #require(JSONSerialization.jsonObject(with: emptyPreview.1) as? [String: Any])
        #expect((emptyJSON["matches"] as? [[String: Any]])?.isEmpty == true)
        #expect(try run([["key": "Line width", "mode": "range", "value": "", "minimum": 3, "maximum": 1]]).0 != 0)
        #expect(try Data(contentsOf: file) == bytes)
        let parts = folder.appending(path: "Parts.SchDoc")
        let partBytes = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=13|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100",
            "|RECORD=1|UNIQUEID=PART0002|LIBREFERENCE=C|PARTCOUNT=2|CURRENTPARTID=1", "|RECORD=34|OWNERINDEX=4|TEXT=C1",
            "|RECORD=13|OWNERINDEX=4|LOCATION.X=200|LOCATION.Y=0|CORNER.X=300|CORNER.Y=100"])
        try partBytes.write(to: parts)
        for (mode, expected) in [("same", ["R1"]), ("different", ["C1"]), ("any", ["C1", "R1"])] {
            let result = try run([["key": "Kind", "mode": "same", "value": "Part"]], target: parts, extra: ["--probe", "--part", "R1", "--part-mode", mode])
            #expect(result.0 == 0)
            let json = try #require(JSONSerialization.jsonObject(with: result.1) as? [String: Any])
            #expect((json["probe"] as? [String: Any])?["components"] as? [String] == expected)
        }
        #expect(try run([], target: parts, extra: ["--part", "R1"]).0 != 0)
        #expect(try run([], target: parts, extra: ["--probe", "--part", "R1", "--part-mode", "range"]).0 != 0)
        #expect(try Data(contentsOf: parts) == partBytes)
        let variantProject = folder.appending(path: "Variant.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=Parts.SchDoc\n[ProjectVariant1]\nDescription=Lite\nVariationCount=0\nParamVariationCount=1\nParamDesignator1=R1\nParamVariation1=ParameterName=Comment|VariantValue=Changed\n".utf8).write(to: variantProject)
        let varied = try run([["key": "Kind", "mode": "same", "value": "Part"], ["key": "Comment", "mode": "same", "value": "Changed"]], target: variantProject, extra: ["--probe", "--variant", "Lite"])
        #expect(varied.0 == 0)
        let variedJSON = try #require(JSONSerialization.jsonObject(with: varied.1) as? [String: Any])
        #expect((variedJSON["matches"] as? [[String: Any]])?.count == 1)
        let library = folder.appending(path: "L.PcbLib"), original = LibraryFixture.pcb(stackPads: true)
        try original.write(to: library)
        let pads = try run([["key": "Kind", "mode": "same", "value": "Pad"]], target: library, extra: ["--item", "Footprint"])
        #expect(pads.0 == 0)
        let padMatches = try #require(JSONSerialization.jsonObject(with: pads.1) as? [[String: Any]])
        #expect(padMatches.count == 2 && padMatches.allSatisfy { $0["itemName"] as? String == "Footprint" })
        #expect(try run([], target: library, extra: ["--item", "Missing"]).0 != 0)
        let symbol = folder.appending(path: "L.SchLib"), symbolBytes = LibraryFixture.schematic()
        try symbolBytes.write(to: symbol)
        let any = try run([["key": "Kind", "mode": "any", "value": "Pin"]], target: symbol)
        #expect(any.0 == 0)
        let primitiveMatches = try #require(JSONSerialization.jsonObject(with: any.1) as? [[String: Any]])
        #expect(primitiveMatches.count == 4 && primitiveMatches.allSatisfy { $0["kind"] as? String != "Part" })
        #expect(try Data(contentsOf: symbol) == symbolBytes)
        #expect(try Data(contentsOf: library) == original)
        let regions = folder.appending(path: "Regions.PcbLib"), regionBytes = LibraryFixture.pcb(fractionalRegions: true)
        try regionBytes.write(to: regions)
        for extra in [[], ["--item", "Footprint"]] {
            let result = try run([["key": "Kind", "mode": "same", "value": "Region"]], target: regions, extra: extra)
            #expect(result.0 == 0)
            let matches = try #require(JSONSerialization.jsonObject(with: result.1) as? [[String: Any]])
            #expect(matches.count == 2 && matches.allSatisfy { $0["kind"] as? String == "Region" })
        }
        #expect(try Data(contentsOf: regions) == regionBytes)
    }
}
#endif
