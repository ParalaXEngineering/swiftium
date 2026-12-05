import Foundation
import SwiftiumDerived
import SwiftiumModel
import Testing

@Suite struct ComponentProbeTests {
    @Test func objectCriteriaRespectPhysicalComponentReferencePerChannel() throws {
        var top = TestSheet(), child = TestSheet()
        let symbol = top.add("|RECORD=15|UNIQUEID=REPEATSS")
        top.add("|RECORD=32|OWNERINDEX=\(symbol)|TEXT=Repeat(M, 1, 2)")
        top.add("|RECORD=33|OWNERINDEX=\(symbol)|TEXT=M.SchDoc")
        child.part("R1", "PART0001", pins: [])
        child.add("|RECORD=13|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100")
        var options = CompiledProject.Options(); options.scope = .hierarchical; options.channelDesignatorFormat = "$ChannelIndex$Component"
        let variant = CompiledProject.Variant(name: "Lite", notFitted: ["\\REPEATSS1\\PART0001"])
        let compiled = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("M.SchDoc", try child.connectivity())], options: options, variant: variant)
        let first = try #require(compiled.components.first { $0.reference == "1R1" })
        let second = try #require(compiled.components.first { $0.reference == "2R1" })
        #expect(first.id == second.id && first.instance != second.instance)
        let same = try compiled.probe(objects: [first.id], componentReferences: ["1R1"])
        let different = try compiled.probe(objects: [first.id], componentReferences: ["1R1"], excludingComponents: true)
        let any = try compiled.probe(objects: [first.id])
        #expect(same.tiles.filter { $0.kind == .sheet }.map(\.instance) == [first.instance])
        #expect(different.tiles.filter { $0.kind == .sheet }.map(\.instance) == [second.instance])
        #expect(any.sheets == 2 && same.key != different.key)
    }

    @Test(arguments: [false, true]) func emptyPCBIdentitiesKeepComponentGeometrySeparate(linked: Bool) throws {
        var sheet = TestSheet(), board = Board()
        let sides = [PcbLayer(0x01000001), PcbLayer(0x0100FFFF)]
        for (i, reference) in ["U1", "R1"].enumerated() {
            sheet.part(reference, "PART000\(i)", pins: [])
            let x = Int64(i) * 10_000_000
            let c = board.components.append(.init(layer: sides[i], x: x, y: 0, rotation: 0, designator: reference, pattern: "FP",
                                                   sourceUniqueID: linked ? "\\PART000\(i)" : ""))
            board.tracks.append(.init(header: .init(layer: sides[i], component: c), startX: x, startY: 0,
                                      endX: x + 1_000_000, endY: 0, width: 100_000))
        }
        let compiled = CompiledProject(sheets: [("A.SchDoc", try sheet.connectivity())], options: .init(), pcb: PCBSide(board: board))
        #expect(compiled.components.allSatisfy { $0.pcbUniqueID == nil })
        for (i, reference) in ["U1", "R1"].enumerated() {
            let probe = try #require(compiled.probe(parts: [reference]))
            let tile = try #require(probe.tiles.first { $0.kind == .layer })
            #expect(probe.layers == 1 && tile.members == 1 && probe.components == [reference])
            #expect(tile.side == sides[i])
            #expect(tile.layer == sides[i] && tile.title == ["Top side", "Bottom side"][i])
            #expect(tile.pcbObjects == [PrimitiveRef(.tracks, UInt32(i))])
            #expect(tile.bounds.minX <= Int64(i) * 10_000_000 - 50_000)
            #expect(tile.bounds.maxX >= Int64(i) * 10_000_000 + 1_050_000)
            #expect(tile.bounds.maxX - tile.bounds.minX < 2_000_000)
        }
    }

    @Test func publicGeometryKeysResolvePrimitivesWithoutNativeIDs() throws {
        var board = Board()
        let side = PcbLayer(0x01000001)
        for ref in ["U1", "U2"] {
            let id = board.components.append(.init(layer: side, x: 0, y: 0, rotation: 0, designator: ref, pattern: "FP"))
            board.tracks.append(.init(header: .init(layer: side, component: id), startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000))
        }
        let pcb = PCBSide(board: board)
        #expect(Set(pcb.components.map(\.geometryKey)).count == 2)
        for i in 0..<2 {
            let primitive = PrimitiveRef(.tracks, UInt32(i))
            let owner = try #require(pcb.components.first { pcb.componentPrimitives[$0.geometryKey]?.contains(primitive) == true })
            #expect(owner.designator == "U\(i + 1)" && owner.uniqueID.isEmpty)
        }
    }

    @Test func explicitCommentsAndFootprintsIncludeDistinctAndSingleValues() throws {
        var sheet = TestSheet()
        for (i, comment, footprint) in [(1, "10k", "0603"), (2, "100n", "0402")] {
            let owner = sheet.records.count
            sheet.part("R\(i)", "PART000\(i)", pins: [])
            sheet.add("|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=\(comment)")
            let list = sheet.add("|RECORD=44|OWNERINDEX=\(owner)")
            sheet.add("|RECORD=45|OWNERINDEX=\(list)|MODELTYPE=PCBLIB|MODELNAME=\(footprint)|ISCURRENT=T")
        }
        var board = Board()
        let c = board.components.append(.init(layer: PcbLayer(0x01000001), x: 0, y: 0, rotation: 0, designator: "X1", pattern: "Connector"))
        board.componentParameters[c.slot] = ["Comment": "Test point"]
        let compiled = CompiledProject(sheets: [("A.SchDoc", try sheet.connectivity())], options: .init(), pcb: PCBSide(board: board))
        let single = try #require(compiled.probe(parts: ["R1"]))
        #expect(single.comments == ["10k"] && single.footprints == ["0603"])
        let mixed = try #require(compiled.probe(parts: ["R1", "R2"]))
        #expect(mixed.comments == ["10k", "100n"] && mixed.footprints == ["0402", "0603"] && mixed.aliases.isEmpty)
        let pcbOnly = try #require(compiled.probe(parts: ["X1"]))
        #expect(pcbOnly.comments == ["Test point"] && pcbOnly.footprints == ["Connector"])
        let decoded = try JSONDecoder().decode(NetProbe.self, from: JSONEncoder().encode(mixed))
        #expect(decoded.comments == mixed.comments && decoded.footprints == mixed.footprints)
    }

    @Test func identityLinkExcludesStaleDesignatorFallback() throws {
        var sheet = TestSheet(), board = Board()
        sheet.part("R1", "PART0001", pins: [])
        let sides = [PcbLayer(0x01000001), PcbLayer(0x0100FFFF)]
        for (i, reference) in ["R2", "R1"].enumerated() {
            let c = board.components.append(.init(layer: sides[i], x: 0, y: 0, rotation: 0, designator: reference, pattern: "FP",
                                                   uniqueID: "PCB0000\(i)", sourceUniqueID: i == 0 ? "\\PART0001" : "\\STALE"))
            board.tracks.append(.init(header: .init(layer: sides[i], component: c), startX: 0, startY: 0,
                                      endX: 1_000_000, endY: 0, width: 100_000))
        }
        let compiled = CompiledProject(sheets: [("A.SchDoc", try sheet.connectivity())], options: .init(), pcb: PCBSide(board: board))
        let probe = try #require(compiled.probe(parts: ["R1"]))
        #expect(probe.components == ["R1"] && probe.layers == 1)
        let tile = try #require(probe.tiles.first { $0.kind == .layer })
        #expect(tile.title == "Top side" && tile.members == 1 && tile.pcbObjects == [PrimitiveRef(.tracks, 0)])
    }

    @Test(arguments: [false, true]) func variantCommentBoundsUseEachChannelValue(includeMatrix: Bool) throws {
        var top = TestSheet(), sheet = TestSheet()
        let symbol = top.add("|RECORD=15|UNIQUEID=REPEATSS")
        top.add("|RECORD=32|OWNERINDEX=\(symbol)|TEXT=Repeat(M, 1, 2)")
        top.add("|RECORD=33|OWNERINDEX=\(symbol)|TEXT=M.SchDoc")
        sheet.part("R1", "PART0001", pins: [])
        sheet.add("|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=R|LOCATION.X=100|LOCATION.Y=100|ISHIDDEN=F")
        let values = [String(repeating: "Long variant comment ", count: 10), "Short"]
        let variant = CompiledProject.Variant(name: "Lite", notFitted: [], parameters: ["1R1": ["Comment": values[0]], "2R1": ["Comment": values[1]]])
        var options = CompiledProject.Options()
        options.scope = .hierarchical; options.channelDesignatorFormat = "$ChannelIndex$Component"
        let inputs = [("Top.SchDoc", try top.connectivity()), ("M.SchDoc", try sheet.connectivity())]
        let compiled = CompiledProject(sheets: inputs, options: options, variant: variant, variants: includeMatrix ? [variant] : [])
        let probe = try #require(compiled.probe(parts: ["1R1", "2R1"]))
        for (i, value) in values.enumerated() {
            let scene = SchematicSceneBuilder.build(inputs[1].1.objects.sheet,
                variant: .init(name: "Lite", notFittedUniqueIDs: [], parameters: ["PART0001": ["Comment": value]]), excludingSheet: true)
            let text = try #require(scene.objects.first { if case .text(let text) = $0.geometry { return text.text == value }; return false })
            for point in text.geometry.boundsCorners(textAdvance: 0.62) {
                let box = probe.tiles[i].bounds
                #expect(Double(box.minX) <= point.x && Double(box.maxX) >= point.x && Double(box.minY) <= point.y && Double(box.maxY) >= point.y)
            }
        }
        #expect(probe.tiles[0].bounds.maxX > probe.tiles[1].bounds.maxX * 2)
    }

    @Test func unitsAndOwnedArtworkOnSheetsAndBothBoardSides() throws {
        var a = TestSheet(), b = TestSheet(), board = Board()
        a.part("U2", "UNIT0001", pins: [("1", 100, 100)], "|PARTCOUNT=3|CURRENTPARTID=1")
        b.part("U2", "UNIT0002", pins: [("2", 100, 100)], "|PARTCOUNT=3|CURRENTPARTID=2")
        a.part("C12", "PART0012", pins: [("1", 400, 100)])
        for (sheet, owners) in [(0, [1, 4]), (1, [1])] {
            for owner in owners {
                let record = "|RECORD=14|OWNERINDEX=\(owner)|LOCATION.X=80|LOCATION.Y=80|CORNER.X=120|CORNER.Y=120"
                if sheet == 0 { a.add(record) } else { b.add(record) }
            }
        }
        let top = PcbLayer(0x01000001), bottom = PcbLayer(0x0100FFFF)
        for (side, ref, uid, source, x) in [(top, "U2", "PCB00001", "\\UNIT0001", Int64(1_000_000)),
                                           (bottom, "C12", "PCB00012", "\\PART0012", Int64(4_000_000))] {
            let c = board.components.append(.init(layer: side, x: x, y: 0, rotation: 0, designator: ref, pattern: "FP", uniqueID: uid, sourceUniqueID: source))
            // No nets: silk and other component-owned artwork must still be indexed.
            board.tracks.append(.init(header: .init(layer: PcbLayer(0x01020001), component: c), startX: x, startY: 0, endX: x + 1_000_000, endY: 1_000_000, width: 100_000))
            board.tracks.append(.init(header: .init(layer: side, component: c), startX: x, startY: 0, endX: x + 1_000_000, endY: 0, width: 100_000))
        }
        board.tracks.append(.init(header: .init(layer: top), startX: -10_000_000, startY: 0, endX: -9_000_000, endY: 0, width: 100_000))
        let pcb = PCBSide(board: board)
        let compiled = CompiledProject(sheets: [("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: .init(), pcb: pcb)
        let probe = try #require(compiled.probe(parts: ["c12", "U2", "U2", "missing"]))
        #expect(probe.components == ["C12", "U2"] && probe.net == "C12, U2" && probe.key == "parts:C12,U2")
        #expect(probe.pins == 3 && probe.sheets == 2 && probe.layers == 2)
        #expect(probe.tiles.map(\.title) == ["A.SchDoc", "B.SchDoc", "Top side", "Bottom side"])
        #expect(probe.tiles.map(\.kind) == [.sheet, .sheet, .layer, .layer])
        #expect(probe.tiles.map(\.members) == [2, 1, 1, 1])
        for part in compiled.components {
            let tile = try #require(probe.tiles.first { $0.instance == part.instance })
            #expect(tile.schematicObjects.contains(part.id) && tile.schematicObjects.count >= 4)
        }
        #expect(probe.tiles[0].bounds.minX < 8_000_000 && probe.tiles[0].bounds.maxX > 40_000_000)
        for (i, uid) in ["PCB00001", "PCB00012"].enumerated() {
            let tile = probe.tiles[i + 2]
            #expect(tile.pcbObjects == pcb.componentPrimitives[uid] && tile.pcbObjects.count == 2)
            #expect(tile.layer == [top, bottom][i])
            let box = try #require(pcb.componentBounds[uid])
            #expect(tile.bounds.minX < box.minX && tile.bounds.minY < box.minY && tile.bounds.maxX > box.maxX && tile.bounds.maxY > box.maxY)
        }
        #expect(compiled.probe(parts: ["missing"]) == nil && compiled.probe(parts: []) == nil)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(pcb)) as? [String: Any])
        #expect(object["componentPrimitives"] == nil && object["componentBounds"] == nil && object["componentSide"] == nil)
        #expect((object["components"] as? [[String: Any]])?.allSatisfy { $0["geometryKey"] == nil } == true)
        let decoded = try JSONDecoder().decode(PCBSide.self, from: JSONEncoder().encode(pcb))
        #expect(decoded.componentPrimitives.isEmpty)
        let single = try #require(compiled.probe(parts: ["U2"]))
        #expect(single.sheets == 2 && single.layers == 1 && single.pins == 2)
    }

    @Test func repeatedChannelsUsePhysicalReferencesAndLinkedPCBIdentities() throws {
        var top = TestSheet(), channel = TestSheet(), board = Board()
        let symbol = top.add("|RECORD=15|UNIQUEID=REPEATSS")
        top.add("|RECORD=32|OWNERINDEX=\(symbol)|TEXT=Repeat(M, 1, 2)")
        top.add("|RECORD=33|OWNERINDEX=\(symbol)|TEXT=M.SchDoc")
        channel.part("R1", "PARTPART", pins: [("1", 100, 100)])
        let side = PcbLayer(0x01000001)
        for i in 1...2 {
            let c = board.components.append(.init(layer: side, x: 0, y: 0, rotation: 0, designator: "R1", pattern: "FP",
                                                   uniqueID: "PCB0000\(i)", sourceUniqueID: "\\\(i)REPEATSS\\PARTPART"))
            board.tracks.append(.init(header: .init(layer: side, component: c), startX: Int64(i) * 1_000_000, startY: 0,
                                      endX: Int64(i + 1) * 1_000_000, endY: 0, width: 100_000))
        }
        var options = CompiledProject.Options()
        options.scope = .hierarchical; options.channelDesignatorFormat = "$ChannelIndex$Component"
        let compiled = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("M.SchDoc", try channel.connectivity())],
                                       options: options, pcb: PCBSide(board: board))
        let probe = try #require(compiled.probe(parts: ["1R1", "2R1"]))
        #expect(probe.components == ["1R1", "2R1"] && probe.tiles.map(\.title) == ["M.SchDoc (A)", "M.SchDoc (B)", "Top side"])
        #expect(probe.tiles.prefix(2).compactMap(\.copy) == ["\\1REPEATSS", "\\2REPEATSS"])
        let one = try #require(compiled.probe(parts: ["1R1"]))
        #expect(one.sheets == 1 && one.tiles.last?.pcbObjects == [PrimitiveRef(.tracks, 0)])
        // A PCB's repeated logical reference must not add a second, unselected linked copy.
        #expect(compiled.probe(parts: ["R1"]) == nil)
    }

    @Test func sharedAliasesAndNaturalTitleLimit() throws {
        var a = TestSheet()
        for i in [10, 2, 1, 4, 3, 6, 5, 7] {
            a.part("C\(i)", "PART000\(i)", pins: [])
            let owner = a.records.count - 2
            a.add("|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=100n")
            let list = a.add("|RECORD=44|OWNERINDEX=\(owner)")
            a.add("|RECORD=45|OWNERINDEX=\(list)|MODELTYPE=PCBLIB|MODELNAME=0603|ISCURRENT=T")
        }
        let compiled = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init())
        let probe = try #require(compiled.probe(parts: compiled.components.map(\.reference)))
        #expect(probe.net == "C1, C2, C3, C4, C5, C6 +2" && probe.components.last == "C10")
        #expect(probe.aliases == ["100n", "0603"])
        #expect(probe.tiles.count == 1 && !probe.tiles[0].bounds.isEmpty)
    }
}
