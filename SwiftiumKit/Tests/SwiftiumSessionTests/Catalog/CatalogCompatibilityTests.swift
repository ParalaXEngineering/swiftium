import Foundation
import Testing
import SwiftiumModel
import AltiumFormats
@testable import SwiftiumSession
import SwiftiumTestSupport

/// A generated library: each item with its pins (designator, name) or pads (designator).
func makeCheckLibrary(_ url: URL, _ items: [(String, [(String, String)])]) async throws {
    try await LibraryFile.create(at: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    let editor = try await store.library(at: url, for: owner)
    for (name, objects) in items {
        _ = try await editor.apply([.add(try await editor.newItemDraft(named: name))], base: await editor.current.token)
        let current = await editor.current, id = try #require(current.document.order.last)
        let primitives: [LibraryPrimitive] = objects.map { designator, pin in
            if url.pathExtension == "SchLib" {
                return .node(SchematicNode(recordKind: 2, content: .pin(length: 1_000_000, conglomerate: 0x18, name: pin, designator: designator), properties: ["ELECTRICAL": "4"]))
            }
            let shape = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
            return .pad(Pad(header: .init(layer: PcbLayer(0x01000001)), designator: designator, x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0, mask: PCBMaskSettings()))
        }
        _ = try await editor.apply(primitives.map { .insertObject(id, $0) }, base: current.token)
    }
    try await editor.save()
    await store.releaseLibraryOwner(owner)
}

@Test func brokenLinkRuleIsPerRecordNotPerAssociation() {
    func link(_ kind: CatalogLibraryReference.Kind, _ index: Int, _ item: String?, ok: Bool = false, diagnostics: [String] = []) -> CatalogResolution {
        .init(reference: .init(kind: kind, index: index, path: item == nil ? nil : "p", item: item, diagnostics: diagnostics), status: ok ? .found : .missing, candidates: [], diagnostics: [])
    }
    let goodSymbol = link(.symbol, 0, "S", ok: true)
    // Empty footprints, any slot, with or without mapping diagnostics: BOM-only, never flagged.
    #expect(CatalogResolution.brokenLinks([goodSymbol, link(.footprint, 1, nil, diagnostics: ["Missing path mapping"]), link(.footprint, 2, nil)]).isEmpty)
    // One good footprint.
    #expect(CatalogResolution.brokenLinks([goodSymbol, link(.footprint, 1, "A", ok: true), link(.footprint, 2, nil)]).isEmpty)
    // First bad, second good; first good, second bad: neither is flagged.
    #expect(CatalogResolution.brokenLinks([goodSymbol, link(.footprint, 1, "A"), link(.footprint, 2, "B", ok: true)]).isEmpty)
    #expect(CatalogResolution.brokenLinks([goodSymbol, link(.footprint, 1, "A", ok: true), link(.footprint, 2, "B")]).isEmpty)
    // All non-empty footprints bad: each is flagged, the empty one is not.
    #expect(CatalogResolution.brokenLinks([goodSymbol, link(.footprint, 1, "A"), link(.footprint, 2, "B"), link(.footprint, 3, nil)]) == [1, 2])
    // An empty or unresolved symbol is always broken, whatever the footprints do.
    #expect(CatalogResolution.brokenLinks([link(.symbol, 0, nil), link(.footprint, 1, "A", ok: true)]) == [0])
    #expect(CatalogResolution.brokenLinks([link(.symbol, 0, "S"), link(.footprint, 1, "A", ok: true)]) == [0])
}

@Test func catalogCompatibilityChecksPinsAgainstPadsAndSuggestsOnlyPassingFootprints() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try await makeCheckLibrary(root.appending(path: "part.SchLib"), [("S", [("1", "A"), ("2", "B")]), ("T", [("1", "X"), ("2", "Y")]), ("E", [("1", "A"), ("", "NC")]), ("D", [("1", "A"), ("1", "B"), ("2", "C")])])
    try await makeCheckLibrary(root.appending(path: "part.PcbLib"), [("FP1", [("1", "")]), ("FP2", [("2", ""), ("1", ""), ("", "")]), ("FP3", [("1", ""), ("2", ""), ("10", ""), ("4", "")]), ("FP4", [("1", ""), ("1", ""), ("2", "")])])
    try CatalogFixture.execute(url, sql: """
    DELETE FROM Parts;
    INSERT INTO Parts VALUES
      (1,'OK','','part.SchLib','S','part.PcbLib','FP2','','',0,''),
      (2,'NOPAD','','part.SchLib','S','part.PcbLib','FP1','','',0,''),
      (3,'UNUSED','','part.SchLib','S','part.PcbLib','FP3','part.PcbLib','FP2',0,''),
      (4,'BOM','','part.SchLib','S',NULL,NULL,'','',0,''),
      (5,'NOSYM','','','','part.PcbLib','FP2','','',0,''),
      (6,'OK2','','part.SchLib','s','part.PcbLib','FP9','part.PcbLib','FP2',0,''),
      (7,'OTHER','','part.SchLib','T','part.PcbLib','FP1','','',0,''),
      (8,'BLANK','','part.SchLib','E','part.PcbLib','FP1','','',0,''),
      (9,'GONE','','part.SchLib','S','part.PcbLib','FP9','','',0,''),
      (10,'MULTIPAD','','part.SchLib','S','part.PcbLib','FP4','','',0,''),
      (11,'SHARED','','part.SchLib','D','part.PcbLib','FP2','','',0,''),
      (12,'OK3','','part.SchLib','S','part.PcbLib','fp4','','',0,''),
      (13,'OK4','','part.SchLib','S','part.PcbLib','fp4','part.PcbLib','FP9',0,''),
      (14,'PROBLEM','','broken.SchLib','S','part.PcbLib','FP2','','',0,''),
      (15,'PROBLEM2','','broken.SchLib','S','part.PcbLib','FP2','','',0,''),
      (16,'PROBLEMFAIL','','broken.SchLib','S','part.PcbLib','FP1','','',0,''),
      (17,'PATHONLY','','part.SchLib','S','part.PcbLib','','','',0,'');
    """)
    // Pins 1 and 2 plus a record the reader cannot decode (flag 2): its pins may be incomplete.
    func props(_ text: String, flag: UInt32 = 0) -> [UInt8] {
        let payload = Array((text + "\0").utf8), word = UInt32(payload.count) | flag << 24
        return (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) } + payload
    }
    try Data(TestCFB([
        ("FileHeader", props("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=S|")),
        ("S/Data", props("|RECORD=1|LIBREFERENCE=S|PARTCOUNT=2|DISPLAYMODECOUNT=1|") + props("|RECORD=2|OWNERINDEX=0|OWNERPARTID=1|NAME=A|DESIGNATOR=1|PINLENGTH=10|")
            + props("|RECORD=2|OWNERINDEX=0|OWNERPARTID=1|NAME=B|DESIGNATOR=2|PINLENGTH=10|") + props("opaque", flag: 2)),
    ]).bytes).write(to: root.appending(path: "broken.SchLib"))
    let session = try await CatalogSession.open(url)
    let rows = try await session.page("").rows
    let resolver = try CatalogReferenceResolver(root: root)
    let result = try await CatalogCompatibility.check(rows, resolver: resolver)
    let byMPN = Dictionary(uniqueKeysWithValues: zip(rows.map { $0.record.cells[0].text ?? "" }, result.records))
    func status(_ mpn: String) -> CatalogCheckStatus? { byMPN[mpn]?.status }
    #expect(status("OK") == .ok && status("OK2") == .ok && status("BOM") == .ok && status("MULTIPAD") == .ok)
    #expect(status("NOPAD") == .error && status("NOSYM") == .error && status("OTHER") == .error && status("BLANK") == .error && status("GONE") == .error)
    #expect(status("OK2") == .ok && status("OK4") == .ok) // OK2: first footprint missing, second good; OK4: first good, second missing: neither is an error.
    // The card's footprint is the one that resolves, not an exempt unresolved first slot.
    #expect(byMPN["OK2"]?.primaryFootprint?.entry?.name == "FP2" && byMPN["OK4"]?.primaryFootprint?.entry?.name == "FP4")
    #expect(byMPN["GONE"]?.primaryFootprint?.item == "FP9" && byMPN["BOM"]?.primaryFootprint == nil)
    #expect(status("PATHONLY") == .error) // A path without item is a broken link, not an empty association.
    #expect(status("UNUSED") == .review && status("SHARED") == .review && status("PROBLEM") == .review)
    #expect(byMPN["PROBLEM"]?.footprints[0].reasons.first?.hasPrefix("Symbol S has unread objects; pins may be incomplete: Unsupported record flag 2") == true)
    #expect(byMPN["PROBLEMFAIL"]?.status == .error && byMPN["PROBLEMFAIL"]?.suggestion == nil) // Reviewed records never vote.

    let ok = try #require(byMPN["OK"])
    #expect(ok.footprints.map(\.status) == [.ok, .ok])
    #expect(ok.footprints[0].matrix.map(\.pad) == ["1", "2"])
    #expect(ok.footprints[0].matrix.map { $0.pins.map(\.name) } == [["A"], ["B"]])
    #expect(ok.footprints[0].matrix[0].pins[0].electrical == "passive")
    #expect(ok.footprints[1].reasons == ["No footprint (BOM-only part)"] && ok.footprints[1].matrix.isEmpty)
    #expect(byMPN["BOM"]?.footprints.allSatisfy { $0.status == .ok && $0.reasons == ["No footprint (BOM-only part)"] } == true)
    // B96: an empty slot beside a used one adds no reason and no preview; a BOM-only part keeps its one reason.
    #expect(ok.displayReasons == ok.footprints[0].reasons && ok.usedFootprints.map(\.index) == [ok.footprints[0].index])
    #expect(byMPN["BOM"]?.usedFootprints.isEmpty == true && byMPN["BOM"]?.displayReasons.contains("No footprint (BOM-only part)") == true)
    #expect(byMPN["NOPAD"]?.footprints[0].reasons == ["Pin 2 has no pad"])
    let unused = try #require(byMPN["UNUSED"])
    #expect(unused.footprints[0].reasons == ["Pads 4, 10 have no pin"])
    #expect(unused.footprints[0].matrix.map(\.pad) == ["1", "2", "4", "10"])
    #expect(unused.footprints[1].status == .ok)
    #expect(byMPN["SHARED"]?.footprints[0].reasons == ["Pad 1 has 2 pins: A, B"])
    #expect(byMPN["NOSYM"]?.reasons == ["Symbol reference is empty (broken link)"])
    #expect(byMPN["BLANK"]?.reasons == ["Pins without a designator: NC"])
    #expect(byMPN["BLANK"]?.footprints[0].status == .ok)
    #expect(byMPN["GONE"]?.footprints[0].reasons.first?.hasPrefix("Footprint FP9: missing") == true)

    // FP2 passes for S in OK and OK2 (UNUSED's second slot too, but that record is not ok). FP4 passes in three
    // records spelt FP4 once and fp4 twice: one footprint, three votes, proposed in its most common spelling.
    for mpn in ["NOPAD", "UNUSED", "GONE"] {
        let suggestion = try #require(byMPN[mpn]?.suggestion)
        #expect(suggestion.path == "part.PcbLib" && suggestion.item == "fp4" && suggestion.count == 3 && suggestion.index == 1)
    }
    #expect(byMPN["OTHER"]?.suggestion == nil && byMPN["SHARED"]?.suggestion == nil) // No passing record for T or D.
    #expect(byMPN["NOSYM"]?.suggestion == nil && byMPN["BLANK"]?.suggestion == nil && byMPN["OK"]?.suggestion == nil)
    guard case let .association(key, prior, kind, index, path, item)? = byMPN["NOPAD"]?.suggestedEdit else { Issue.record("no suggested edit"); return }
    #expect(key == byMPN["NOPAD"]?.key && prior == byMPN["NOPAD"]?.prior && kind == .footprint && index == 1 && path == .text("part.PcbLib") && item == .text("fp4"))
    _ = try await session.apply([try #require(byMPN["NOPAD"]?.suggestedEdit)], label: "link", as: try await session.acquireControl(client: "test"))
    #expect(try await session.inspect(key).references.first { $0.kind == .footprint && $0.index == 1 }?.item == "fp4")

    let roles = try #require(result.footprintRoles.first { $0.entry.name == "FP1" })
    #expect(roles.pads.map(\.names) == [["A", "X"]])

    #expect(await resolver.listingReads == 3)
    #expect(await resolver.itemReads == 3)
    _ = try await CatalogCompatibility.check(rows, resolver: resolver)
    #expect(await resolver.listingReads == 3) // Cached listings and designator lists: no new reads.
    #expect(await resolver.itemReads == 3)
}
