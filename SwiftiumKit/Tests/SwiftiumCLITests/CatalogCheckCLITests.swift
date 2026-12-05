#if os(macOS)
import Foundation
import Testing
import SwiftiumTestSupport
import AltiumFormats
import SwiftiumModel
import SwiftiumSession

private final class CatalogCheckCLIMarker {}
@Test func catalogCheckCLIPrintsStatusesMatrixAndSuggestion() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    for (name, items) in [("part.SchLib", ["S"]), ("part.PcbLib", ["FP", "ALT"])] {
        let library = root.appending(path: name)
        try await LibraryFile.create(at: library)
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        let editor = try await store.library(at: library, for: owner)
        for (offset, item) in items.enumerated() {
            _ = try await editor.apply([.add(try await editor.newItemDraft(named: item))], base: await editor.current.token)
            let current = await editor.current, id = try #require(current.document.order.last)
            let shape = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
            let objects: [LibraryPrimitive] = name.hasSuffix("SchLib")
                ? ["1", "2"].map { .node(SchematicNode(recordKind: 2, content: .pin(length: 1_000_000, conglomerate: 0x18, name: "P" + $0, designator: $0))) }
                : ["1", "2", "3"].prefix(2 + offset).map { .pad(Pad(header: .init(layer: PcbLayer(0x01000001)), designator: $0, x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0, mask: PCBMaskSettings())) }
            _ = try await editor.apply(objects.map { .insertObject(id, $0) }, base: current.token)
        }
        try await editor.save()
        await store.releaseLibraryOwner(owner)
    }
    // Rows 7 and 11: FP passes, ALT has an unused pad 3. Row 15: missing symbol, empty footprints.
    let binary = Bundle(for: CatalogCheckCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
    let p = try TestProcess.run(binary, ["catalog-check", url.path, "--root", root.path, "--json"])
    #expect(p.status == 0)
    let report = try #require(JSONSerialization.jsonObject(with: Data(p.out.utf8)) as? [String: Any])
    let records = try #require(report["records"] as? [[String: Any]])
    #expect(records.map { $0["status"] as? String } == ["review", "review", "error"])
    let footprints = try #require(records[0]["footprints"] as? [[String: Any]])
    #expect(footprints.map { $0["status"] as? String } == ["ok", "review"])
    #expect(footprints[1]["reasons"] as? [String] == ["Pad 3 has no pin"])
    #expect((footprints[1]["matrix"] as? [[String: Any]])?.map { $0["pad"] as? String } == ["1", "2", "3"])
    #expect(records[0]["suggestion"] == nil) // FP passes only in records that are not ok themselves.
    #expect((report["footprintRoles"] as? [Any])?.count == 2)
    let text = try TestProcess.run(binary, ["catalog-check", url.path, "--root", root.path])
    #expect(text.status == 0)
    #expect(text.out.split(separator: "\n").first?.hasPrefix("dbo.Parts#7\treview\tFootprint 2 ALT: Pad 3 has no pin") == true)
    #expect(try TestProcess.run(binary, ["catalog-check", url.path, "--json"]).status != 0)
}
#endif
