import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

/// Adding and removing copper layers (PE6).
@Suite struct PcbStackLayerTests {
    private typealias LayerRef = PcbConstraintEdit.LayerRef
    private static let top = StackFixture.top, bottom = StackFixture.bottom

    private func document(_ fixture: StackFixture = StackFixture(), dimensions: [String] = [], streams: [(path: String, bytes: [UInt8])] = [],
                          _ change: (inout String) -> Void = { _ in }) async throws -> PcbDocument {
        var text = fixture.boardText
        change(&text)
        return try await PcbDocument(data: fixture.data(text, dimensions: dimensions, streams: streams))
    }
    private func layer(_ d: PcbDocument, _ name: String) throws -> LayerRef {
        let row = try #require(d.board.layerStack.layers.first { $0.name == name })
        return try #require(LayerRef(row))
    }
    private func names(_ d: PcbDocument) -> [String] { d.board.layerStack.layers.map(\.name) }
    private func streams(_ data: Data) throws -> [String: Data] {
        let file = try CompoundFile(data: data)
        return Dictionary(uniqueKeysWithValues: file.streams.map { ($0.path, Data(file.bytes(of: $0))) })
    }
    private func keys(_ d: PcbDocument) -> [String: String] {
        previewProperties(d.constraintStreams["Board6/Data"] ?? d.source.stream("Board6/Data")!.bytes, offset: 4)
    }
    private func xml(_ d: PcbDocument) throws -> String {
        let value = try #require(keys(d)["V9_STACKCUSTOMDATA"])
        return String(decoding: try #require(PcbLayerStack.customXML(value)), as: UTF8.self)
    }
    private func refusal(_ d: PcbDocument, _ edit: PcbConstraintEdit) -> String? {
        do { _ = try d.applying([edit]); return nil } catch { return String(describing: error) }
    }
    private func saved(_ d: PcbDocument) async throws -> (data: Data, reopened: PcbDocument) {
        let url = FileManager.default.temporaryDirectory.appending(path: "stack-layers-\(UUID().uuidString).PcbDoc")
        defer { try? FileManager.default.removeItem(at: url) }
        try await d.savePreserving(to: url)
        let data = try Data(contentsOf: url)
        return (data, try await PcbDocument(data: data))
    }

    @Test func addedSignalLayerReachesEveryRepresentation() async throws {
        let d = try await document()
        let e = try d.applying([.addLayer(of: layer(d, "Top Layer"), below: true, plane: false, name: nil)])
        #expect(names(e) == ["Top Paste", "Top Overlay", "Top Solder", "Top Layer", "Dielectric 1", "Layer 1", "Dielectric 4", "Mid-Layer 1",
                             "Dielectric 2", "Internal Plane 1", "Dielectric 3", "Bottom Layer", "Bottom Solder", "Bottom Overlay", "Bottom Paste"])
        let k = keys(e), mid2 = StackFixture.mid(2)
        // Altium's defaults: `Layer 1`, 1 oz foil, a new PP-006 prepreg, new GUIDs (not the registry row's).
        let copperGUID = try #require(k["V9_STACK_LAYER5_ID"]), dielectricGUID = try #require(k["V9_STACK_LAYER6_ID"])
        #expect(k["V9_STACK_LAYER5_LAYERID"] == String(mid2) && copperGUID != StackFixture.guid(1002) && k["V9_STACK_LAYER5_COPTHICK"] == "1.378mil")
        #expect(k["V9_STACK_LAYER6_LAYERID"] == String(0x0104_0004) && k["V9_STACK_LAYER6_DIELHEIGHT"] == "2.8mil" && k["V9_STACK_LAYER6_DIELMATERIAL"] == "PP-006")
        #expect(k["V9_STACK_LAYER6_DIELTYPE"] == "2" && k["V9_STACK_LAYER6_DIELCONST"] == "4.100" && k["V9_STACK_LAYER6_DIELLOSSTANGENT"] == "0.020")
        #expect(k["LAYER_V8_5NAME"] == "Layer 1" && k["LAYER_V8_6NAME"] == "Dielectric 4" && k["LAYER_V8_7NAME"] == "Mid-Layer 1" && k["LAYER_V8_15NAME"] == "Mechanical 1")
        #expect(k["LAYER_V8_5ID"] == copperGUID && k["LAYER_V8_6ID"] == dielectricGUID && k["LAYER_V8_5COPTHICK"] == "1.378mil" && k["LAYER_V8_6DIELHEIGHT"] == "2.8mil")
        #expect(k["LAYER_V8_5_\(StackFixture.substack)CONTEXT"] == "0" && k["V9_STACK_LAYER6_\(StackFixture.substack)USEDBYPRIMS"] == "FALSE")
        // Cache: the registry row of Mid-Layer 2 joins the stack in place with the new GUID; the new dielectric is appended.
        let cache = PcbLayerStack.rows(k, prefix: "V9_CACHE_LAYER", separator: "_")
        let row = try #require(cache.first { $0.1["LAYERID"] == String(mid2) })
        #expect(row.1["ID"] == copperGUID && row.1["NAME"] == "Layer 1" && row.1["\(StackFixture.substack)CONTEXT"] == "0" && row.0 == 14)
        #expect(cache.last?.1["NAME"] == "Dielectric 4" && cache.last?.1["ID"] == dielectricGUID && cache.last?.1["DIELMATERIAL"] == "PP-006")
        // Legacy chain Top (1) → Layer 1 (3) → Mid-Layer 1 (2); the new row holds the dielectric below it.
        #expect(k["LAYER1NEXT"] == "3" && k["LAYER3PREV"] == "1" && k["LAYER3NEXT"] == "2" && k["LAYER2PREV"] == "3")
        #expect(k["LAYER3NAME"] == "Layer 1" && k["LAYER3COPTHICK"] == "1.378mil" && k["LAYER3DIELTYPE"] == "2" && k["LAYER3DIELHEIGHT"] == "2.8mil"
                && k["LAYER3DIELMATERIAL"] == "PP-006" && k["LAYER3DIELCONST"] == "4.100" && k["LAYER1DIELHEIGHT"] == "5mil")
        #expect(k["LAYERSET1LAYERS"]?.hasSuffix(",InternalPlane1,MidLayer2") == true && k["LAYERSET2LAYERS"]?.hasSuffix(",MidLayer1,MidLayer2") == true)
        #expect(k["LAYERSET3LAYERS"] == "InternalPlane1" && k["LAYERSET4LAYERS"] == "TopLayer,BottomLayer")
        let x = try xml(e)
        #expect(x.contains("AutoName=\"Thru 1:5\""))
        #expect(e.board.layerStack.xmlLayers.map(\.name) == names(e).filter { !$0.hasSuffix("Paste") })
        func bare(_ guid: String) -> String { guid.trimmingCharacters(in: CharacterSet(charactersIn: "{}")).lowercased() }
        let added = try #require(e.board.layerStack.xmlLayers.first { $0.name == "Layer 1" })
        #expect(added.id == bare(copperGUID) && added.properties["ComponentPlacement"] == nil && added.properties["Thickness"] == "0.035mm")
        #expect(added.properties["Material"] == "e85f4f0a-a124-40fc-8272-9070953eff8f:CF-004" && added.properties["Weight"] == "1oz" && added.properties["Process"] == "ED")
        let prepreg = try #require(e.board.layerStack.xmlLayers.first { $0.name == "Dielectric 4" })
        #expect(prepreg.id == bare(dielectricGUID) && prepreg.properties["Thickness"] == "0.07112mm" && prepreg.properties["Material.Constructions"] == "1080"
                && prepreg.properties["Material.Resin"] == "62%" && prepreg.properties["DielectricConstant"] == "4.1" && prepreg.properties["LossTangent"] == "0.02")
        // The stack was asymmetric already (lock saved by Altium): the edit leaves the lock as saved.
        #expect(x.contains("IsSymmetric") && e.board.layerStack.symmetricLock && d.board.layerStack.symmetricLock)
        // A second add with no name is `Layer 2`.
        let e2 = try e.applying([.addLayer(of: layer(e, "Layer 1"), below: true, plane: false, name: nil)])
        #expect(names(e2).contains("Layer 2"))
        // The board's layer list: the new layer is in the copper stack, the others moved down.
        let positions = Dictionary(e.board.layers.ids.compactMap { e.board.layers[$0] }.compactMap { l in l.stackPosition.map { (l.layer.rawValue, $0) } }) { a, _ in a }
        #expect(positions == [Self.top: 0, mid2: 1, StackFixture.mid(1): 2, StackFixture.plane(1): 3, Self.bottom: 4])
        #expect(e.board.copperLayers.count == 5)

        // Removing it again restores the source bytes (the cache row's GUID and name, the lock); saving and reopening reads
        // the same stack.
        #expect(try e.applying([.removeLayer(layer(e, "Layer 1"))]).constraintStreams.isEmpty)
        let (data, reopened) = try await saved(e)
        #expect(reopened.board.layerStack == e.board.layerStack && names(reopened) == names(e))
        let before = try streams(StackFixture().data), after = try streams(data)
        #expect(Set(before.keys) == Set(after.keys) && before.keys.filter { before[$0] != after[$0] }.sorted() == ["Board6/Data"])
    }

    @Test func addedPlaneCopiesThePlaneXML() async throws {
        let d = try await document()
        let e = try d.applying([.addLayer(of: layer(d, "Internal Plane 1"), below: false, plane: true, name: "GND2")])
        #expect(names(e)[5...9] == ["Mid-Layer 1", "Dielectric 2", "GND2", "Dielectric 4", "Internal Plane 1"])
        let k = keys(e), plane2 = StackFixture.plane(2)
        #expect(k["V9_STACK_LAYER7_LAYERID"] == String(plane2) && k["V9_STACK_LAYER7_PULLBACKDISTANCE"] == "20mil" && k["LAYER40NAME"] == "GND2")
        #expect(k["LAYER2NEXT"] == "40" && k["LAYER40NEXT"] == "39" && k["LAYER39PREV"] == "40" && k["LAYERSET3LAYERS"] == "InternalPlane1,InternalPlane2")
        #expect(k["LAYERSET2LAYERS"]?.contains("InternalPlane2") == false)
        let added = try #require(e.board.layerStack.xmlLayers.first { $0.name == "GND2" })
        #expect(added.properties["PullbackDistance"] == "0.508mm" && added.properties["ComponentPlacement"] == nil)
        #expect(try xml(e).contains("TypeId=\"f59fab94-c5ed-467d-94cd-f60a323c5d5b\" Name=\"GND2\""))
    }

    /// No XML plane on the board: the new plane takes the default foil's element with the plane TypeId and the row's pullback
    /// after its thickness.
    @Test func addedPlaneWithoutAnXMLPlaneTakesTheDefaultFoil() async throws {
        let d = try await document(StackFixture(copper: [("Top Layer", Self.top), ("Mid-Layer 1", StackFixture.mid(1)), ("Bottom Layer", Self.bottom)]))
        let e = try d.applying([.addLayer(of: layer(d, "Mid-Layer 1"), below: true, plane: true, name: "GND2")])
        #expect(e.board.layerStack.layers.first { $0.name == "GND2" }?.kind == .plane && keys(e)["LAYER39NAME"] == "GND2")
        let added = try #require(e.board.layerStack.xmlLayers.first { $0.name == "GND2" })
        #expect(added.properties["Thickness"] == "0.035mm" && added.properties["PullbackDistance"] == "0.508mm" && added.properties["CopperOrientation"] == "0"
                && added.properties["Weight"] == "1oz" && added.properties["ComponentPlacement"] == nil)
        let x = try xml(e)
        #expect(x.contains("TypeId=\"f59fab94-c5ed-467d-94cd-f60a323c5d5b\" Name=\"GND2\"")
                && x.contains("0.035mm</Property>\r\n              <Property Name=\"PullbackDistance\" Type=\"LengthValue\">0.508mm</Property>\r\n"))
        let (_, reopened) = try await saved(e)
        #expect(reopened.board.layerStack.issues.isEmpty && reopened.board.layerStack == e.board.layerStack)
    }

    @Test func removedLayerLeavesTheCacheRowAsAltiumDoes() async throws {
        let d = try await document()
        let e = try d.applying([.removeLayer(layer(d, "Internal Plane 1"))])
        #expect(names(e) == ["Top Paste", "Top Overlay", "Top Solder", "Top Layer", "Dielectric 1", "Mid-Layer 1", "Dielectric 2", "Bottom Layer",
                             "Bottom Solder", "Bottom Overlay", "Bottom Paste"])
        let k = keys(e)
        #expect(k["LAYER2NEXT"] == "32" && k["LAYER32PREV"] == "2" && k["LAYER39PREV"] == "0" && k["LAYER39NEXT"] == "0" && k["LAYER39NAME"] == "Internal Plane 1")
        #expect(k["LAYERSET1LAYERS"] == "MultiLayer,TopLayer,BottomLayer,MidLayer1" && k["LAYERSET3LAYERS"] == "")
        // Saved layers keep their cache rows without the stack's context keys (corpus leftovers).
        let cache = PcbLayerStack.rows(k, prefix: "V9_CACHE_LAYER", separator: "_")
        for id in [StackFixture.plane(1), 0x0104_0003] {
            let row = try #require(cache.first { $0.1["LAYERID"] == String(id) })
            #expect(!row.1.keys.contains { $0.contains("{") })
        }
        #expect(try xml(e).contains("AutoName=\"Thru 1:3\"") && !(try xml(e)).contains("Dielectric 3"))
        #expect(e.board.layerStack.xmlLayers.map(\.name) == names(e).filter { !$0.hasSuffix("Paste") })
        let (_, reopened) = try await saved(e)
        #expect(reopened.board.layerStack == e.board.layerStack)
        #expect(k["LAYER39DIELHEIGHT"] == "12.6mil" && k["LAYER39DIELMATERIAL"] == "FR-4")
        // A layer added again takes the freed id and its kept cache row, with Altium's name and a new GUID; the kept dielectric
        // ids stay taken (Dielectric id 4), the name is the lowest free one.
        let r = try e.applying([.removeLayer(layer(e, "Mid-Layer 1"))])
        let again = try r.applying([.addLayer(of: layer(r, "Top Layer"), below: true, plane: false, name: nil)])
        #expect(names(again)[3...7] == ["Top Layer", "Dielectric 1", "Layer 1", "Dielectric 2", "Bottom Layer"])
        #expect(keys(again)["V9_STACK_LAYER5_LAYERID"] == String(StackFixture.mid(1)) && keys(again)["V9_STACK_LAYER5_ID"] != StackFixture.guid(5))
        #expect(keys(again)["V9_STACK_LAYER6_LAYERID"] == String(0x0104_0004))
    }

    @Test func addingTwoLayersAndRemovingThemRestoresTheSource() async throws {
        let two = StackFixture(copper: [("Top Layer", Self.top), ("Bottom Layer", Self.bottom)])
        let d = try await document(two)
        let a = try d.applying([.addLayer(of: layer(d, "Top Layer"), below: true, plane: false, name: "IN1")])
        let b = try a.applying([.addLayer(of: layer(a, "IN1"), below: true, plane: false, name: "IN2")])
        #expect(b.board.layerStack.layers.filter(\.kind.isCopper).map(\.name) == ["Top Layer", "IN1", "IN2", "Bottom Layer"])
        #expect(try xml(b).contains("AutoName=\"Thru 1:4\""))
        let c = try b.applying([.removeLayer(layer(b, "IN1")), .removeLayer(layer(b, "IN2"))])
        // The first add broke the symmetry of the locked stack and cleared the lock; removing the layers does not restore it.
        #expect(try xml(c) == "?" + two.stackXML.replacingOccurrences(of: " IsSymmetric=\"True\"", with: ""))
    }

    /// (Altium 26.1.1): Add Layer above Inner Signal 1 of Swiftium's 6-layer board. The values below are typed
    /// from Altium's saved rows (`V9_STACK_LAYER5`/`8`, legacy `LAYER6`, the XML), ids aside; `CopperOrientation` is the
    /// writer's (Altium's rule unknown).
    @Test func addedLayerMatchesAltiumsAddLayer() async throws {
        let mid = StackFixture.mid
        let d = try await document(StackFixture(copper: [("Top Layer", Self.top), ("GND", mid(1)), ("Inner Signal 1", mid(2)), ("Inner Signal 2", mid(3)),
                                                          ("PWR", mid(4)), ("Bottom Layer", Self.bottom)]))
        let e = try d.applying([.addLayer(of: layer(d, "Inner Signal 1"), below: false, plane: false, name: nil)])
        let rows = PcbLayerStack.rows(keys(e), prefix: "V9_STACK_LAYER", separator: "_")
        let copper = try #require(rows.first { $0.1["NAME"] == "Layer 1" }?.1), dielectric = try #require(rows.first { $0.1["NAME"] == "Dielectric 6" }?.1)
        #expect(copper.filter { !$0.key.contains("{") && $0.key != "ID" } == ["NAME": "Layer 1", "LAYERID": "16777222", "USEDBYPRIMS": "FALSE", "COPTHICK": "1.378mil", "COMPONENTPLACEMENT": "0"])
        #expect(dielectric.filter { !$0.key.contains("{") && $0.key != "ID" } == ["NAME": "Dielectric 6", "LAYERID": "17039366", "USEDBYPRIMS": "FALSE", "DIELTYPE": "2",
                                                                                   "DIELCONST": "4.100", "DIELHEIGHT": "2.8mil", "DIELMATERIAL": "PP-006", "DIELLOSSTANGENT": "0.020"])
        #expect(keys(e)["LAYER6NAME"] == "Layer 1" && keys(e)["LAYER6COPTHICK"] == "1.378mil" && keys(e)["LAYER6DIELMATERIAL"] == "PP-006")
        let foil = try #require(e.board.layerStack.xmlLayers.first { $0.name == "Layer 1" }), prepreg = try #require(e.board.layerStack.xmlLayers.first { $0.name == "Dielectric 6" })
        #expect(foil.properties.filter { $0.key != "CopperOrientation" } == ["Material": "e85f4f0a-a124-40fc-8272-9070953eff8f:CF-004", "Weight": "1oz", "Process": "ED",
                                                                            "Material.Manufacturer": "Altium Designer", "Material.Description": "Copper Foil", "Thickness": "0.035mm"])
        #expect(prepreg.properties == ["Material": "ef276e5f-84aa-4704-bba3-5eac9085db70:PP-006", "Material.Constructions": "1080", "Material.Resin": "62%",
                                       "Material.Frequency": "1GHz", "DielectricConstant": "4.1", "LossTangent": "0.02", "Material.GlassTransTemp": "180C",
                                       "Material.Manufacturer": "Altium Designer", "Thickness": "0.07112mm"])
        #expect(try xml(e).contains("Name=\"Layer 1\" IsShared=\"True\">\r\n            <Properties>\r\n              <Property Name=\"Material\" Type=\"EntityReference\">"))
        let (_, reopened) = try await saved(e)
        #expect(reopened.board.layerStack == e.board.layerStack && reopened.board.layerStack.issues.isEmpty)
    }

    /// (Altium 26.1.1): Move Up on Inner Signal 1 and Move Down on Inner Signal 2 of Swiftium's 6-layer board. As
    /// Altium saved it: the two copper rows swap, the dielectric between them stays; each row keeps its GUID, name and LAYERID;
    /// V9 and V8 rows follow the new order; the legacy chain is relinked and each copper's legacy DIEL* keys are the dielectric
    /// now below it; the cache is unchanged; the XML follows the V9 order. Up then down gives the source bytes.
    @Test func movedLayerMatchesAltiumsMoveLayer() async throws {
        let mid = StackFixture.mid
        let d = try await document(StackFixture(copper: [("Top Layer", Self.top), ("GND", mid(1)), ("Inner Signal 1", mid(2)), ("Inner Signal 2", mid(3)),
                                                          ("PWR", mid(4)), ("Bottom Layer", Self.bottom)]))
        let e = try d.applying([.moveLayer(layer(d, "Inner Signal 1"), up: true)])
        let k = keys(e), source = keys(d)
        #expect(names(e)[3...9] == ["Top Layer", "Dielectric 1", "Inner Signal 1", "Dielectric 2", "GND", "Dielectric 3", "Inner Signal 2"])
        // Row 5 is Inner Signal 1's row (GUID 7, LAYERID mid 2), row 7 GND's (GUID 5, mid 1), every field as saved, in V9 and V8.
        func row(_ keys: [String: String], _ prefix: String) -> [String: String] {
            Dictionary(uniqueKeysWithValues: keys.filter { $0.key.hasPrefix(prefix) && !$0.key.dropFirst(prefix.count).first!.isNumber }.map { (String($0.key.dropFirst(prefix.count)), $0.value) })
        }
        for (to, from) in [(5, 7), (6, 6), (7, 5)] {
            #expect(row(k, "V9_STACK_LAYER\(to)") == row(source, "V9_STACK_LAYER\(from)") && row(k, "LAYER_V8_\(to)") == row(source, "LAYER_V8_\(from)"), "\(to)")
        }
        #expect(k["V9_STACK_LAYER5_ID"] == StackFixture.guid(7) && k["V9_STACK_LAYER5_LAYERID"] == String(mid(2)) && k["LAYER_V8_7ID"] == StackFixture.guid(5))
        #expect(PcbLayerStack.rows(k, prefix: "V9_CACHE_LAYER", separator: "_").map(\.1) == PcbLayerStack.rows(source, prefix: "V9_CACHE_LAYER", separator: "_").map(\.1))
        // Legacy chain 1 -> 3 -> 2 -> 4; LAYER3 (Inner Signal 1) holds Dielectric 2, LAYER2 (GND) Dielectric 3.
        #expect(k["LAYER1NEXT"] == "3" && k["LAYER3PREV"] == "1" && k["LAYER3NEXT"] == "2" && k["LAYER2PREV"] == "3" && k["LAYER2NEXT"] == "4" && k["LAYER4PREV"] == "2")
        for field in ["DIELTYPE", "DIELCONST", "DIELHEIGHT", "DIELMATERIAL"] {
            #expect(k["LAYER3" + field] == source["LAYER2" + field] && k["LAYER2" + field] == source["LAYER3" + field])
        }
        #expect(k["LAYER3DIELHEIGHT"] == "6mil" && k["LAYER2DIELHEIGHT"] == "7mil" && k["LAYER3NAME"] == "Inner Signal 1")
        #expect(e.board.layerStack.xmlLayers.map(\.name) == names(e).filter { !$0.hasSuffix("Paste") })
        let positions = Dictionary(e.board.layers.ids.compactMap { e.board.layers[$0] }.compactMap { l in l.stackPosition.map { (l.layer.rawValue, $0) } }) { a, _ in a }
        #expect(positions[mid(2)] == 1 && positions[mid(1)] == 2)
        let (_, reopened) = try await saved(e)
        #expect(reopened.board.layerStack == e.board.layerStack && reopened.board.layerStack.issues.isEmpty)
        // Move Down on Inner Signal 1 again gives the source bytes.
        #expect(try e.applying([.moveLayer(layer(e, "Inner Signal 1"), up: false)]).constraintStreams.isEmpty)

        // Move Down on Inner Signal 2: it swaps with PWR; chain 1 -> 2 -> 3 -> 5 -> 4 -> 32.
        let down = try d.applying([.moveLayer(layer(d, "Inner Signal 2"), up: false)]), kd = keys(down)
        #expect(names(down)[9...11] == ["PWR", "Dielectric 4", "Inner Signal 2"])
        #expect(kd["LAYER3NEXT"] == "5" && kd["LAYER5PREV"] == "3" && kd["LAYER5NEXT"] == "4" && kd["LAYER4PREV"] == "5" && kd["LAYER4NEXT"] == "32" && kd["LAYER32PREV"] == "4")
        #expect(kd["LAYER5DIELHEIGHT"] == source["LAYER4DIELHEIGHT"] && kd["LAYER4DIELHEIGHT"] == source["LAYER5DIELHEIGHT"])
        #expect(try down.applying([.moveLayer(layer(down, "Inner Signal 2"), up: true)]).constraintStreams.isEmpty)
    }

    /// A move drops the saved solve of the lines on, referenced to or across the two layers (as Add Layer, DF-205); a line
    /// elsewhere keeps it.
    @Test func moveDropsTheSolveOfTheLinesItChanges() async throws {
        let mid = StackFixture.mid, plane1 = StackFixture.plane(1)
        func line(_ i: Int, _ layer: UInt32, _ ref: UInt32) -> String {
            "|V9_TRACEIMPEDANCE\(i)_PROFILE_ID={P}|V9_TRACEIMPEDANCE\(i)_LAYER_V7ID=\(layer)|V9_TRACEIMPEDANCE\(i)_REF_BOT_V7ID=\(ref)|V9_TRACEIMPEDANCE\(i)_TRACE_WIDTH=5mil"
                + "|V9_TRACEIMPEDANCE\(i)_CALC_IMPEDANCE=49.9|V9_TRACEIMPEDANCE\(i)_IMPEDANCE_ERR=-0.2|V9_TRACEIMPEDANCE\(i)_PROPAGATION_SPEED=0.14"
        }
        let fixture = StackFixture(copper: [("Top Layer", Self.top), ("Mid-Layer 1", mid(1)), ("Mid-Layer 2", mid(2)), ("Internal Plane 1", plane1), ("Bottom Layer", Self.bottom)])
        // Line 0: Top referenced to Internal Plane 1 (across); line 1: Bottom to Internal Plane 1 (not touching Mid-Layer 1 / 2).
        let d = try await document(fixture) { $0 += "|V9_IMPEDANCEPROFILE0_ID={P}|V9_IMPEDANCEPROFILE0_NAME=S50|V9_IMPEDANCEPROFILE0_IMPEDANCE=50" + line(0, Self.top, plane1) + line(1, Self.bottom, plane1) }
        let e = try d.applying([.moveLayer(layer(d, "Mid-Layer 1"), up: false)])
        let k = keys(e)
        #expect(k["V9_TRACEIMPEDANCE0_CALC_IMPEDANCE"] == nil && k["V9_TRACEIMPEDANCE0_REF_BOT_V7ID"] == String(plane1) && k["V9_TRACEIMPEDANCE0_TRACE_WIDTH"] == "5mil")
        #expect(k["V9_TRACEIMPEDANCE1_CALC_IMPEDANCE"] == "49.9")
        #expect(e.board.layerStack.layers.filter(\.kind.isCopper).map(\.name) == ["Top Layer", "Mid-Layer 2", "Mid-Layer 1", "Internal Plane 1", "Bottom Layer"])
    }

    /// DF-205: a layer added between an impedance line and its reference is allowed. The line keeps its layer and references (V9
    /// V7 ids, XML GUIDs) and its width; its saved solve is dropped (V9 `CALC_IMPEDANCE`, `IMPEDANCE_ERR`, `PROPAGATION_SPEED`;
    /// XML `ImpedanceError` and the `ElectricParameters` values); a line not across keeps its solve. Save and reopen read the same.
    @Test func addAcrossAnImpedanceLineDropsItsSolve() async throws {
        let mid1 = StackFixture.mid(1), plane1 = StackFixture.plane(1)
        func bare(_ i: Int) -> String { StackFixture.guid(i).trimmingCharacters(in: CharacterSet(charactersIn: "{}")).lowercased() }
        let results = "_CALC_IMPEDANCE=49.9|V9_TRACEIMPEDANCE0_IMPEDANCE_ERR=-0.2|V9_TRACEIMPEDANCE0_PROPAGATION_SPEED=0.14"
        let v9 = "|V9_IMPEDANCEPROFILE0_ID={P}|V9_IMPEDANCEPROFILE0_NAME=S50|V9_IMPEDANCEPROFILE0_IMPEDANCE=50"
            + "|V9_TRACEIMPEDANCE0_PROFILE_ID={P}|V9_TRACEIMPEDANCE0_LAYER_V7ID=\(Self.top)|V9_TRACEIMPEDANCE0_REF_TOP_V7ID=16973824"
            + "|V9_TRACEIMPEDANCE0_REF_BOT_V7ID=\(mid1)|V9_TRACEIMPEDANCE0_TRACE_WIDTH=5mil|V9_TRACEIMPEDANCE0" + results
            + "|V9_TRACEIMPEDANCE1_PROFILE_ID={P}|V9_TRACEIMPEDANCE1_LAYER_V7ID=\(Self.bottom)|V9_TRACEIMPEDANCE1_REF_TOP_V7ID=\(plane1)"
            + "|V9_TRACEIMPEDANCE1_REF_BOT_V7ID=16973824|V9_TRACEIMPEDANCE1_TRACE_WIDTH=6mil|V9_TRACEIMPEDANCE1" + results.replacingOccurrences(of: "TRACEIMPEDANCE0", with: "TRACEIMPEDANCE1")
            // A differential line on Top referenced to Mid-Layer 1 (owner Mac check C1: a pair profile refused the add).
            + "|V9_IMPEDANCEPROFILE1_ID={Q}|V9_IMPEDANCEPROFILE1_NAME=D100|V9_IMPEDANCEPROFILE1_IMPEDANCE=100|V9_IMPEDANCEPROFILE1_ISDIFFPAIR=TRUE"
            + "|V9_TRACEIMPEDANCE2_PROFILE_ID={Q}|V9_TRACEIMPEDANCE2_LAYER_V7ID=\(Self.top)|V9_TRACEIMPEDANCE2_REF_TOP_V7ID=16973824"
            + "|V9_TRACEIMPEDANCE2_REF_BOT_V7ID=\(mid1)|V9_TRACEIMPEDANCE2_TRACE_WIDTH=4mil|V9_TRACEIMPEDANCE2_DIFF_PAIR_GAP=6mil|V9_TRACEIMPEDANCE2" + results.replacingOccurrences(of: "TRACEIMPEDANCE0", with: "TRACEIMPEDANCE2")
        let s = StackFixture.substack.trimmingCharacters(in: CharacterSet(charactersIn: "{}")).lowercased()
        func line(_ layer: Int, _ ref: String, _ width: String, _ error: String, pair: Bool = false) -> String {
            "          <TransmissionLine LayerId=\"\(bare(layer))\" StackId=\"\(s)\" \(pair ? "IsDifferential=\"True\" " : "")\(ref) TraceWidth=\"\(width)\""
                + "\(pair ? " TraceGap=\"6mil\"" : "") ImpedanceError=\"\(error)\">\r\n"
                + "            <ElectricParameters \(pair ? "Ze=\"55ohm\" Zo=\"50ohm\"" : "Z=\"49.9ohm\"") TP=\"5.5ns/m\" />\r\n          </TransmissionLine>\r\n"
        }
        let profiles = "    <ImpedanceProfiles>\r\n      <ImpedanceProfile Id=\"p\" AutoName=\"S50\" Type=\"Single\" Impedance=\"50ohm\" Tolerance=\"10%\">\r\n"
            + "        <TransmissionLines>\r\n" + line(3, "BottomRefLayerId=\"\(bare(5))\"", "0.127mm", "-0.2%") + line(9, "TopRefLayerId=\"\(bare(7))\"", "0.1524mm", "0.3%")
            + "        </TransmissionLines>\r\n      </ImpedanceProfile>\r\n"
            + "      <ImpedanceProfile Id=\"q\" AutoName=\"D100\" Type=\"Differential\" Impedance=\"100ohm\" Tolerance=\"10%\">\r\n"
            + "        <TransmissionLines>\r\n" + line(3, "BottomRefLayerId=\"\(bare(5))\"", "0.1016mm", "0.4%", pair: true)
            + "        </TransmissionLines>\r\n      </ImpedanceProfile>\r\n    </ImpedanceProfiles>\r\n"
        let source = StackFixture().stackXML, withProfiles = source.replacingOccurrences(of: "  </Stackup>\r\n", with: profiles + "  </Stackup>\r\n")
        let d = try await document { $0 = $0.replacingOccurrences(of: StackFixture.packed(source), with: StackFixture.packed(withProfiles)) + v9 }
        #expect(d.board.layerStack.impedanceProfiles.first?.solutions.map(\.impedance) == [49.9, 49.9])

        let e = try d.applying([.addLayer(of: layer(d, "Top Layer"), below: true, plane: false, name: nil)])
        #expect(names(e)[3...7] == ["Top Layer", "Dielectric 1", "Layer 1", "Dielectric 4", "Mid-Layer 1"])
        let k = keys(e)
        #expect(k["V9_TRACEIMPEDANCE0_LAYER_V7ID"] == String(Self.top) && k["V9_TRACEIMPEDANCE0_REF_BOT_V7ID"] == String(mid1) && k["V9_TRACEIMPEDANCE0_TRACE_WIDTH"] == "5mil")
        #expect(["CALC_IMPEDANCE", "IMPEDANCE_ERR", "PROPAGATION_SPEED"].allSatisfy { k["V9_TRACEIMPEDANCE0_" + $0] == nil })
        #expect(k["V9_TRACEIMPEDANCE1_CALC_IMPEDANCE"] == "49.9" && k["V9_TRACEIMPEDANCE1_IMPEDANCE_ERR"] == "-0.2" && k["V9_TRACEIMPEDANCE1_PROPAGATION_SPEED"] == "0.14")
        let x = try xml(e)
        #expect(x.contains("<TransmissionLine LayerId=\"\(bare(3))\" StackId=\"\(s)\" BottomRefLayerId=\"\(bare(5))\" TraceWidth=\"0.127mm\">\r\n            <ElectricParameters />\r\n"))
        #expect(x.contains("TraceWidth=\"0.1524mm\" ImpedanceError=\"0.3%\">\r\n            <ElectricParameters Z=\"49.9ohm\" TP=\"5.5ns/m\" />"))
        // The pair line: geometry kept, solve dropped in V9 and the XML.
        #expect(k["V9_TRACEIMPEDANCE2_DIFF_PAIR_GAP"] == "6mil" && k["V9_TRACEIMPEDANCE2_REF_BOT_V7ID"] == String(mid1) && k["V9_TRACEIMPEDANCE2_CALC_IMPEDANCE"] == nil)
        #expect(x.contains("IsDifferential=\"True\" BottomRefLayerId=\"\(bare(5))\" TraceWidth=\"0.1016mm\" TraceGap=\"6mil\">\r\n            <ElectricParameters />\r\n"))
        #expect(!x.contains("Ze=") && x.components(separatedBy: "<ElectricParameters />").count == 3)
        let solutions = try #require(e.board.layerStack.impedanceProfiles.first?.solutions)
        #expect(solutions.map(\.impedance) == [nil, 49.9] && solutions[0].bottomReference?.rawValue == mid1 && solutions[0].widthTicks == 50_000)
        let pair = try #require(e.board.layerStack.impedanceProfiles.last?.solutions.first)
        #expect(pair.impedance == nil && pair.zOdd == nil && pair.gapTicks == 60_000 && pair.bottomReference?.rawValue == mid1)

        let (_, reopened) = try await saved(e)
        #expect(reopened.board.layerStack == e.board.layerStack)
        // The line still spans the new layer: removing it is refused (unchanged rule).
        #expect(refusal(e, .removeLayer(try layer(e, "Layer 1")))?.contains("on, referenced to or across Layer 1") == true)
    }

    /// The Symmetry action (owner rule 2026-11-27): on is refused while the stack is not symmetric, off removes the XML
    /// attribute; on then off gives the source bytes; an edit that breaks symmetry clears the lock and its inverse restores it.
    @Test func symmetryLock() async throws {
        let two = StackFixture(copper: [("Top Layer", Self.top), ("Bottom Layer", Self.bottom)])
        let d = try await document(two)
        #expect(d.board.layerStack.symmetricLock && d.board.layerStack.asymmetry() == nil)
        #expect(try d.applying([.stackSymmetric(true)]).constraintStreams.isEmpty)
        let off = try d.applying([.stackSymmetric(false)])
        #expect(!(try xml(off)).contains("IsSymmetric") && !off.board.layerStack.symmetricLock)
        #expect(try xml(off) == "?" + two.stackXML.replacingOccurrences(of: " IsSymmetric=\"True\"", with: ""))
        let on = try off.applying([.stackSymmetric(true)])
        #expect(on.constraintStreams.isEmpty && on.board.layerStack.symmetricLock)

        // An edit breaking symmetry clears the lock in the same write; editing back restores the source bytes.
        let thick = try d.applying([.layerThickness(layer(d, "Top Layer"), "2mil")])
        #expect(!(try xml(thick)).contains("IsSymmetric") && !thick.board.layerStack.symmetricLock)
        // Back to symmetric after the lock was cleared: the lock stays off (no restore).
        let back = try thick.applying([.layerThickness(layer(thick, "Top Layer"), "1.4mil")])
        #expect(!(try xml(back)).contains("IsSymmetric") && !back.board.layerStack.symmetricLock)
        // Explicit Off, then an edit and its undo by value: the lock stays off.
        let offEdit = try off.applying([.layerThickness(layer(off, "Top Layer"), "2mil")])
        let offBack = try offEdit.applying([.layerThickness(layer(offEdit, "Top Layer"), "1.4mil")])
        #expect(!(try xml(offBack)).contains("IsSymmetric") && !offBack.board.layerStack.symmetricLock)

        // Asymmetric (Dielectric 1 5 mil, Dielectric 3 7 mil): on is refused, nothing written; off is allowed.
        let four = try await document()
        // Saved with the lock on that asymmetric stack: another edit leaves the lock, and editing back gives the source bytes.
        #expect(four.board.layerStack.symmetricLock && four.board.layerStack.asymmetry() != nil)
        let four2 = try four.applying([.layerThickness(layer(four, "Dielectric 1"), "6mil")])
        #expect(four2.board.layerStack.symmetricLock)
        #expect(try four2.applying([.layerThickness(layer(four2, "Dielectric 1"), "5mil")]).constraintStreams.isEmpty)
        let cleared = try four.applying([.stackSymmetric(false)])
        #expect(refusal(cleared, .stackSymmetric(true))?.contains("The stack is not symmetric: Dielectric 1 and Dielectric 3 differ in thickness.") == true)
        // No XML and no SYMMETRIC key: nowhere to save the lock.
        let bare = try await document(StackFixture(copper: two.copper, xml: false))
        #expect(refusal(bare, .stackSymmetric(true))?.contains("saves no symmetry flag") == true)
        #expect(try bare.applying([.stackSymmetric(false)]).constraintStreams.isEmpty)
    }

    struct Refusal: Sendable, CustomTestStringConvertible {
        var testDescription: String
        var fixture = StackFixture()
        var change: @Sendable (inout String) -> Void = { _ in }
        var edit: @Sendable (PcbDocument) throws -> PcbConstraintEdit
        var reason: String
    }

    private static func ref(_ d: PcbDocument, _ name: String) throws -> LayerRef {
        let row = try #require(d.board.layerStack.layers.first { $0.name == name })
        return try #require(LayerRef(row))
    }
    private static func remove(_ name: String) -> @Sendable (PcbDocument) throws -> PcbConstraintEdit {
        { d in .removeLayer(try ref(d, name)) }
    }
    private static func add(_ name: String, below: Bool = true, plane: Bool = false, as new: String? = nil) -> @Sendable (PcbDocument) throws -> PcbConstraintEdit {
        { d in .addLayer(of: try ref(d, name), below: below, plane: plane, name: new) }
    }
    private static func replacing(_ old: String, _ new: String) -> @Sendable (inout String) -> Void {
        { text in
            precondition(text.contains(old), old)
            text = text.replacingOccurrences(of: old, with: new)
        }
    }
    private static let trace = "|V9_IMPEDANCEPROFILE0_ID={P}|V9_IMPEDANCEPROFILE0_NAME=|V9_TRACEIMPEDANCE0_PROFILE_ID={P}|V9_TRACEIMPEDANCE0_LAYER_V7ID="
    private static let mids = [("Top Layer", top)] + (1...30).map { ("Mid-Layer \($0)", StackFixture.mid($0)) } + [("Bottom Layer", bottom)]

    static let refusals: [Refusal] = [
        Refusal(testDescription: "remove the top layer", edit: remove("Top Layer"), reason: "keeps its top and bottom layers"),
        Refusal(testDescription: "remove one of the last two copper layers", fixture: StackFixture(copper: [("Top Layer", top), ("Bottom Layer", bottom)]),
                edit: remove("Bottom Layer"), reason: "at least two copper layers"),
        Refusal(testDescription: "remove a layer Altium marks as used", change: replacing("|V9_STACK_LAYER5_USEDBYPRIMS=FALSE", "|V9_STACK_LAYER5_USEDBYPRIMS=TRUE"),
                edit: remove("Mid-Layer 1"), reason: "holding primitives (USEDBYPRIMS)"),
        Refusal(testDescription: "remove a drill pair end", change: replacing("|LAYERPAIR0HIGH=BOTTOM", "|LAYERPAIR0HIGH=MID1"),
                edit: remove("Mid-Layer 1"), reason: "drill pair TOP-MID1 ends on Mid-Layer 1"),
        Refusal(testDescription: "remove a layer a rule scope names", fixture: StackFixture(scopes: ["All", "OnLayer('Mid-Layer 1')"]),
                edit: remove("Mid-Layer 1"), reason: "Rule “Clearance1” names the layer “Mid-Layer 1”"),
        Refusal(testDescription: "remove a layer with a saved impedance line", change: { $0 += trace + "\(StackFixture.mid(1))" },
                edit: remove("Mid-Layer 1"), reason: "saved line on, referenced to or across Mid-Layer 1"),
        Refusal(testDescription: "remove a plane with a net", change: replacing("|PLANE1NETNAME=(No Net)", "|PLANE1NETNAME=GND"),
                edit: remove("Internal Plane 1"), reason: "plane of the net GND"),
        Refusal(testDescription: "remove a layer a user layer set lists", change: replacing("|LAYERSET4LAYERS=TopLayer,BottomLayer", "|LAYERSET4LAYERS=TopLayer,MidLayer1"),
                edit: remove("Mid-Layer 1"), reason: "layer set “Work” names Mid-Layer 1"),
        Refusal(testDescription: "add above the top layer", edit: add("Top Layer", below: false), reason: "above the top layer"),
        Refusal(testDescription: "add below the bottom layer", edit: add("Bottom Layer"), reason: "below the bottom layer"),
        Refusal(testDescription: "add to a rigid-flex board", change: { $0 = $0.replacingOccurrences(of: "|V9_SUBSTACK0_TYPE=1", with: "|V9_SUBSTACK0_TYPE=1|V9_SUBSTACK1_ID={F}") },
                edit: add("Top Layer"), reason: "2 substacks"),
        Refusal(testDescription: "add without V9 rows", change: { $0 = $0.replacing(#/\|V9_STACK_LAYER[^|]*/#, with: "") }, edit: { d in
            .addLayer(of: LayerRef(guid: StackFixture.guid(3), layerID: top, name: "Top Layer"), below: true, plane: false, name: nil)
        }, reason: "V9 layer stack rows"),
        Refusal(testDescription: "add where the legacy chain disagrees", change: replacing("|LAYER2PREV=1", "|LAYER2PREV=0"),
                edit: add("Top Layer"), reason: "LAYER<n>NEXT/PREV chain is not the copper stack"),
        Refusal(testDescription: "add where a V8 row disagrees", change: replacing("|LAYER_V8_5LAYERID=\(StackFixture.mid(1))", "|LAYER_V8_5LAYERID=\(StackFixture.mid(9))"),
                edit: add("Top Layer"), reason: "LAYER_V8_ rows do not start with the V9 stack rows"),
        Refusal(testDescription: "add with a Unicode twin row key", change: { $0 += "|%UTF8%V9_STACK_LAYER5_NAME=Mid-Layer 1" },
                edit: add("Top Layer"), reason: "Unicode twin of a stack row key"),
        Refusal(testDescription: "add a 31st mid layer", fixture: StackFixture(copper: mids, xml: false), edit: add("Top Layer"), reason: "30 mid layers"),
        Refusal(testDescription: "add a 17th plane", fixture: StackFixture(copper: [("Top Layer", top)] + (1...16).map { ("Internal Plane \($0)", StackFixture.plane($0)) } + [("Bottom Layer", bottom)], xml: false),
                edit: add("Top Layer", plane: true), reason: "16 internal planes"),
        Refusal(testDescription: "add a plane whose id is saved with a net", change: replacing("|PLANE2NETNAME=(No Net)", "|PLANE2NETNAME=VCC"),
                edit: add("Top Layer", plane: true), reason: "saved with the net VCC"),
        Refusal(testDescription: "add with a blind via span", change: { text in
            let xml = StackFixture().stackXML
            text = text.replacingOccurrences(of: StackFixture.packed(xml), with: StackFixture.packed(xml.replacingOccurrences(of: "AutoName=\"Thru 1:4\" Type=\"ThruVia\"", with: "AutoName=\"Blind 1:2\" Type=\"BlindVia\"")))
        }, edit: add("Top Layer"), reason: "BlindVia span Blind 1:2"),
        Refusal(testDescription: "add with a name already taken", edit: add("Top Layer", as: "mid-layer 1"), reason: "already has this name"),
        Refusal(testDescription: "add where V8 saves another dielectric height", change: replacing("|LAYER_V8_4DIELHEIGHT=5mil", "|LAYER_V8_4DIELHEIGHT=6mil"),
                edit: add("Top Layer"), reason: "Dielectric 1: DIELHEIGHT is “5mil” in V9_STACK_LAYER4 and “6mil” in LAYER_V8_4"),
        Refusal(testDescription: "add where the cache saves another Dk", change: replacing("|V9_CACHE_LAYER5_DIELCONST=4.200", "|V9_CACHE_LAYER5_DIELCONST=4.300"),
                edit: add("Top Layer"), reason: "DIELCONST is “4.200” in V9_STACK_LAYER4 and “4.300” in its V9_CACHE_LAYER row"),
        Refusal(testDescription: "remove where the legacy name disagrees", change: replacing("|LAYER2NAME=Mid-Layer 1", "|LAYER2NAME=Old Name"),
                edit: remove("Mid-Layer 1"), reason: "NAME is “Mid-Layer 1” in V9_STACK_LAYER5 and “Old Name” in LAYER2NAME"),
        Refusal(testDescription: "add where the stack XML saves another thickness", change: { text in
            let xml = StackFixture().stackXML
            text = text.replacingOccurrences(of: StackFixture.packed(xml), with: StackFixture.packed(xml.replacingOccurrences(of: "<Property Name=\"Thickness\" Type=\"LengthValue\">5mil<", with: "<Property Name=\"Thickness\" Type=\"LengthValue\">0.2mm<")))
        }, edit: add("Top Layer"), reason: "DIELHEIGHT is “5mil” in V9_STACK_LAYER4 and “0.2mm” in the stack XML"),
        Refusal(testDescription: "remove a layer a rule scope names by its standard spelling", fixture: StackFixture(scopes: ["All", "OnLayer('MidLayer1')"]),
                edit: remove("Mid-Layer 1"), reason: "Rule “Clearance1” names the layer “Mid-Layer 1”"),
        Refusal(testDescription: "add where the XML type disagrees with DIELTYPE", change: { text in
            let xml = StackFixture().stackXML, prepreg = "TypeId=\"1a79611a-039d-4d40-a204-53c26c50f8b5\""
            let changed = xml.replacingCharacters(in: xml.range(of: prepreg)!, with: "TypeId=\"136c62ef-1fa6-4897-ae71-7e797b632b92\"")
            text = text.replacingOccurrences(of: StackFixture.packed(xml), with: StackFixture.packed(changed))
        }, edit: add("Top Layer"), reason: "Dielectric 1: the type is prepreg in V9_STACK_LAYER4 but TypeId 136c62ef-1fa6-4897-ae71-7e797b632b92 in the stack XML"),
        Refusal(testDescription: "add with flat V8 via spans", change: { $0 += "|VIASPAN_V8_{F}_0ID={S}|VIASPAN_V8_{F}_0FIRSTLAYERID=\(StackFixture.guid(3))" },
                edit: add("Top Layer"), reason: "V8 via spans, drill spans or impedance profiles"),
        Refusal(testDescription: "remove with V8 impedance profiles", change: { $0 += "|IMPEDANCEPROFILE_V8_0ID={P}|TRACEIMPEDANCE_V8_0LAYERID=\(StackFixture.guid(5))" },
                edit: remove("Mid-Layer 1"), reason: "V8 via spans, drill spans or impedance profiles"),
        Refusal(testDescription: "move the top layer up", edit: move("Top Layer", up: true), reason: "Top Layer is the top layer; nothing is above it"),
        Refusal(testDescription: "move the bottom layer down", edit: move("Bottom Layer", up: false), reason: "Bottom Layer is the bottom layer; nothing is below it"),
        Refusal(testDescription: "move a layer past the top layer", edit: move("Mid-Layer 1", up: true), reason: "top and bottom layers keep their places"),
        Refusal(testDescription: "move the top layer down", edit: move("Top Layer", up: false), reason: "top and bottom layers keep their places"),
        Refusal(testDescription: "move a dielectric", edit: move("Dielectric 2", up: true), reason: "not a copper layer"),
        Refusal(testDescription: "move with a blind via span", change: { text in
            let xml = StackFixture().stackXML
            text = text.replacingOccurrences(of: StackFixture.packed(xml), with: StackFixture.packed(xml.replacingOccurrences(of: "AutoName=\"Thru 1:4\" Type=\"ThruVia\"", with: "AutoName=\"Blind 1:2\" Type=\"BlindVia\"")))
        }, edit: move("Mid-Layer 1", up: false), reason: "BlindVia span Blind 1:2"),
        Refusal(testDescription: "move on a rigid-flex board", change: { $0 = $0.replacingOccurrences(of: "|V9_SUBSTACK0_TYPE=1", with: "|V9_SUBSTACK0_TYPE=1|V9_SUBSTACK1_ID={F}") },
                edit: move("Mid-Layer 1", up: false), reason: "2 substacks"),
        Refusal(testDescription: "move where the legacy chain disagrees", change: replacing("|LAYER2PREV=1", "|LAYER2PREV=0"),
                edit: move("Mid-Layer 1", up: false), reason: "LAYER<n>NEXT/PREV chain is not the copper stack"),
        Refusal(testDescription: "move with flat V8 via spans", change: { $0 += "|VIASPAN_V8_{F}_0ID={S}|VIASPAN_V8_{F}_0FIRSTLAYERID=\(StackFixture.guid(3))" },
                edit: move("Mid-Layer 1", up: false), reason: "V8 via spans, drill spans or impedance profiles"),
    ]
    private static func move(_ name: String, up: Bool) -> @Sendable (PcbDocument) throws -> PcbConstraintEdit {
        { d in .moveLayer(try ref(d, name), up: up) }
    }

    @Test(arguments: refusals) func refused(_ r: Refusal) async throws {
        let d = try await document(r.fixture, r.change)
        let reason = try #require(refusal(d, try r.edit(d)))
        #expect(reason.contains(r.reason), "\(reason)")
    }

    /// Round 1, finding 1: a Multi-Layer pad that saves a land for the layer (full-stack mode, a `PadStack` entry) uses it; a
    /// removed land or a simple/top-middle-bottom pad (one land for every inner layer) does not; unreadable full-stack data counts.
    @Test func padLandsSavedForALayerAreUses() {
        let mid1 = PcbLayer(StackFixture.mid(1)), multi = PcbLayer(0x0103_000F)
        func board(mode: UInt8, stack: PadStack?, via: UInt8? = nil) -> Board {
            var board = Board()
            for (i, id) in [StackFixture.top, StackFixture.mid(1), StackFixture.bottom].enumerated() {
                _ = board.layers.append(BoardLayer(layer: PcbLayer(id), name: "L\(i)", stackPosition: i))
            }
            if let stack { board.padStacks = [stack] }
            let land = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
            _ = board.pads.append(Pad(header: PrimitiveHeader(layer: multi), designator: "1", x: 0, y: 0, top: land, middle: land, bottom: land,
                                      holeSize: 300_000, rotation: 0, plated: true, stackMode: mode, stack: stack == nil ? nil : 0))
            if let via {
                _ = board.vias.append(Via(header: PrimitiveHeader(layer: multi), x: 0, y: 0, diameter: 200_000, holeSize: 100_000,
                                          startLayer: PcbLayer(StackFixture.top), endLayer: PcbLayer(StackFixture.bottom), nativeStackMode: via))
            }
            return board
        }
        func stack(removed: [Bool] = [], entries: [PadStackEntry] = []) -> PadStack {
            PadStack(innerSizeX: Array(repeating: 500_000, count: 29), innerSizeY: Array(repeating: 500_000, count: 29), innerShape: Array(repeating: 1, count: 29),
                     holeShape: 0, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [], roundedRectangle: false, alternativeShape: [], cornerRadius: [],
                     removed: removed, entries: entries)
        }
        #expect(board(mode: 2, stack: stack()).uses(mid1) == "1 pad with a land saved for this layer (full-stack or per-layer pad data)")
        #expect(board(mode: 2, stack: stack(removed: [false, true] + Array(repeating: false, count: 30))).uses(mid1) == nil)
        #expect(board(mode: 2, stack: nil).uses(mid1) == "1 full-stack pad whose per-layer lands cannot be read")
        #expect(board(mode: 1, stack: nil).uses(mid1) == nil && board(mode: 0, stack: stack()).uses(mid1) == nil)
        #expect(board(mode: 1, stack: stack(entries: [PadStackEntry(layer: mid1, shape: 1, sizeX: 1, sizeY: 1, cornerRadius: 0)])).uses(mid1) != nil)
        // A layer the opened file did not have: no saved land can be for it.
        #expect(board(mode: 2, stack: stack()).uses(mid1, lands: false) == nil)
        #expect(board(mode: 0, stack: nil, via: 2).uses(mid1) == "1 via with per-layer diameters spanning it (their lands are not decoded)")
        #expect(board(mode: 0, stack: nil, via: nil).uses(mid1) == nil)
    }

    /// Round 1, finding 2: every Dimensions6 record's layer keys count, decoded geometry or not (`DIMENSIONKIND=3` radial is not
    /// decoded); a record whose layer cannot be read refuses.
    @Test func everyDimensionRecordNamingALayerIsAUse() async throws {
        func reason(_ records: [String]) async throws -> String? {
            let d = try await document(dimensions: records)
            return refusal(d, .removeLayer(try layer(d, "Mid-Layer 1")))
        }
        #expect(try await reason(["|SELECTION=FALSE|LAYER=MID1|DIMENSIONLAYER=MID1|DIMENSIONKIND=3|OBJECTID=13"]) == "Mid-Layer 1 holds 1 dimension record; it is not removed.")
        #expect(try await reason(["|SELECTION=FALSE|LAYER=MID1|DIMENSIONLAYER=MID1|DIMENSIONKIND=3|OBJECTID=13", "|SELECTION=FALSE|LAYER=MID1|DIMENSIONKIND=3|OBJECTID=14"])
                == "Mid-Layer 1 holds 2 dimension records; it is not removed.")
        #expect(try await reason(["|SELECTION=FALSE|DIMENSIONKIND=3|OBJECTID=13"]) == "Mid-Layer 1 holds 1 dimension record whose layer cannot be read; it is not removed.")
        #expect(try await reason(["|SELECTION=FALSE|LAYER=MECHANICAL1|DIMENSIONLAYER=MECHANICAL1|DIMENSIONKIND=1|OBJECTID=13"]) == nil)
    }

    /// Round 1, finding 3: a new plane gets one pullback, the nearest plane's, in V9, V8, cache, XML and its legacy key.
    @Test func addedPlaneHasOnePullbackEverywhere() async throws {
        let fixture = StackFixture(), xml = fixture.stackXML
        let d = try await document { text in
            for key in ["|V9_STACK_LAYER7_PULLBACKDISTANCE", "|V9_CACHE_LAYER8_PULLBACKDISTANCE", "|LAYER_V8_7PULLBACKDISTANCE"] {
                text = text.replacingOccurrences(of: key + "=20mil", with: key + "=10mil")
            }
            text = text.replacingOccurrences(of: StackFixture.packed(xml), with: StackFixture.packed(xml.replacingOccurrences(of: ">0.508mm<", with: ">0.254mm<")))
            text += "|PLANE2PULLBACK=20mil"
        }
        let e = try d.applying([.addLayer(of: layer(d, "Mid-Layer 1"), below: true, plane: true, name: nil)])
        let k = keys(e), plane2 = String(StackFixture.plane(2))
        let row = try #require(PcbLayerStack.rows(k, prefix: "V9_STACK_LAYER", separator: "_").first { $0.1["LAYERID"] == plane2 })
        let v8 = try #require(PcbLayerStack.rows(k, prefix: "LAYER_V8_", separator: "").first { $0.1["LAYERID"] == plane2 })
        let cache = try #require(PcbLayerStack.rows(k, prefix: "V9_CACHE_LAYER", separator: "_").first { $0.1["LAYERID"] == plane2 })
        #expect(row.1["PULLBACKDISTANCE"] == "10mil" && v8.1["PULLBACKDISTANCE"] == "10mil" && cache.1["PULLBACKDISTANCE"] == "10mil" && k["PLANE2PULLBACK"] == "10mil")
        #expect(e.board.layerStack.xmlLayers.first { $0.name == "Internal Plane 2" }?.properties["PullbackDistance"] == "0.254mm")
        // Round 2, finding 4: removing it in the same session restores every byte, the legacy pullback included.
        #expect(try e.applying([.removeLayer(layer(e, "Internal Plane 2"))]).constraintStreams.isEmpty)
    }

    /// Round 2, finding 1: the shared inner lands of two objects overlapping on the removed layer may be their only connection
    /// there, so removal refuses (by bounding box, whatever their nets); a removed land or lands apart do not.
    @Test func overlappingInnerLandsRefuse() {
        let multi = PcbLayer(0x0103_000F), mm = 393_700.787
        func board(_ inner: [UInt32], pads: [(x: Double, removed: Bool)], via: (x: Double, to: UInt32)? = nil) -> Board {
            var board = Board()
            for (i, id) in ([StackFixture.top] + inner + [StackFixture.bottom]).enumerated() {
                _ = board.layers.append(BoardLayer(layer: PcbLayer(id), name: "L\(i)", stackPosition: i))
            }
            let outer = PadShape(shape: 1, sizeX: Int64(0.6 * mm), sizeY: Int64(0.6 * mm)), middle = PadShape(shape: 1, sizeX: Int64(1.2 * mm), sizeY: Int64(1.2 * mm))
            for (i, pad) in pads.enumerated() {
                var stack: UInt32?
                if pad.removed {
                    board.padStacks.append(PadStack(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 0, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [],
                                                    roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: Array(repeating: true, count: 32), entries: []))
                    stack = UInt32(board.padStacks.count - 1)
                }
                _ = board.pads.append(Pad(header: PrimitiveHeader(layer: multi), designator: "P\(i + 1)", x: Int64(pad.x * mm), y: 0, top: outer, middle: middle,
                                          bottom: outer, holeSize: Int64(0.3 * mm), rotation: 0, plated: true, stackMode: 1, stack: stack))
            }
            if let via {
                _ = board.vias.append(Via(header: PrimitiveHeader(layer: multi), x: Int64(via.x * mm), y: 0, diameter: Int64(0.5 * mm), holeSize: Int64(0.2 * mm),
                                          startLayer: PcbLayer(StackFixture.top), endLayer: PcbLayer(via.to)))
            }
            return board
        }
        let mid1 = StackFixture.mid(1), mid2 = StackFixture.mid(2)
        #expect(board([mid1], pads: [(0, false), (1, false)]).uses(PcbLayer(mid1))?.contains("overlapping inner lands of pad “P1” (Pads6 record 0) and pad “P2” (Pads6 record 1)") == true)
        #expect(board([mid1], pads: [(0, false), (3, false)]).uses(PcbLayer(mid1)) == nil)
        #expect(board([mid1], pads: [(0, false), (1, true)]).uses(PcbLayer(mid1)) == nil)
        #expect(board([mid1], pads: [(0, false), (1, false)]).uses(PcbLayer(mid1), lands: false) == nil)
        // The last inner layer, and a via spanning it.
        #expect(board([mid1, mid2], pads: [(0, false), (1, false)]).uses(PcbLayer(mid2))?.contains("overlapping inner lands") == true)
        #expect(board([mid1, mid2], pads: [(0, false)], via: (0.6, StackFixture.bottom)).uses(PcbLayer(mid2))?.contains("via (Vias6 record 0)") == true)
        // A blind via from Top to Mid-Layer 1 does not span Mid-Layer 2 (it ends on Mid-Layer 1, which refuses that layer's removal).
        #expect(board([mid1, mid2], pads: [(0, false)], via: (0.6, mid1)).uses(PcbLayer(mid2)) == nil)
    }

    /// Round 3, finding 1: a plated hole barrel (round or slot) is copper on every layer it crosses, also where the pad's land
    /// there is removed, so it joins the overlap check; a non-plated hole does not.
    @Test func platedBarrelsCountWhereTheLandIsRemoved() {
        let multi = PcbLayer(0x0103_000F), mm = 393_700.787
        struct P { var x: Double, hole: Double, outer: Double, middle: Double, removed = false, plated = true, slot: Double = 0 }
        func board(_ inner: [UInt32], _ pads: [P]) -> Board {
            var board = Board()
            for (i, id) in ([StackFixture.top] + inner + [StackFixture.bottom]).enumerated() {
                _ = board.layers.append(BoardLayer(layer: PcbLayer(id), name: "L\(i)", stackPosition: i))
            }
            for (i, p) in pads.enumerated() {
                var stack: UInt32?
                if p.removed || p.slot > 0 {
                    board.padStacks.append(PadStack(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: p.slot > 0 ? 2 : 0, slotLength: Int64(p.slot * mm),
                                                    slotRotation: 0, offsetX: [], offsetY: [], roundedRectangle: false, alternativeShape: [], cornerRadius: [],
                                                    removed: Array(repeating: p.removed, count: 32), entries: []))
                    stack = UInt32(board.padStacks.count - 1)
                }
                let outer = PadShape(shape: 1, sizeX: Int64(p.outer * mm), sizeY: Int64(p.outer * mm)), middle = PadShape(shape: 1, sizeX: Int64(p.middle * mm), sizeY: Int64(p.middle * mm))
                _ = board.pads.append(Pad(header: PrimitiveHeader(layer: multi), designator: "P\(i + 1)", x: Int64(p.x * mm), y: 0, top: outer, middle: middle,
                                          bottom: outer, holeSize: Int64(p.hole * mm), rotation: 0, plated: p.plated, stackMode: 1, stack: stack))
            }
            return board
        }
        let mid1 = StackFixture.mid(1), mid2 = StackFixture.mid(2)
        // The review's case on the last inner layer: P1's Mid-Layer land removed, its 0.6mm barrel touched by P2's 1.6mm middle land.
        let p1 = P(x: 0, hole: 0.6, outer: 0.8, middle: 0.8, removed: true), p2 = P(x: 1, hole: 0.3, outer: 0.6, middle: 1.6)
        #expect(board([mid1], [p1, p2]).uses(PcbLayer(mid1))?.contains("pad “P1” (Pads6 record 0) and pad “P2” (Pads6 record 1)") == true)
        #expect(board([mid1, mid2], [p1, p2]).uses(PcbLayer(mid2))?.contains("overlapping inner lands") == true)
        var unplated = p1
        unplated.plated = false
        #expect(board([mid1], [unplated, p2]).uses(PcbLayer(mid1)) == nil)
        #expect(board([mid1], [p1, P(x: 1.5, hole: 0.3, outer: 0.6, middle: 1.6)]).uses(PcbLayer(mid1)) == nil)
        // A 2mm slot along x reaches 1mm from its centre.
        let slot = P(x: 0, hole: 0.6, outer: 0.8, middle: 0.8, removed: true, slot: 2)
        #expect(board([mid1], [slot, P(x: 1.5, hole: 0.3, outer: 0.6, middle: 1.2)]).uses(PcbLayer(mid1))?.contains("overlapping inner lands") == true)
        #expect(board([mid1], [slot, P(x: 2, hole: 0.3, outer: 0.6, middle: 1.2)]).uses(PcbLayer(mid1)) == nil)
    }

    /// Round 3, finding 2: a primitive stream cut short (an unknown record type, a length past its end) refuses removal, as the
    /// records after the problem are read by no check.
    @Test func streamsCutShortRefuseRemoval() async throws {
        func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
        let track = [UInt8(4)] + le(45) + [1, 0x0C, 0] + [UInt8](repeating: 0xFF, count: 6) + [UInt8](repeating: 0, count: 36)
        func reason(_ path: String, _ bytes: [UInt8]) async throws -> String? {
            let d = try await document(streams: [(path.replacingOccurrences(of: "Data", with: "Header"), [2, 0, 0, 0]), (path, bytes)])
            return refusal(d, .removeLayer(try layer(d, "Mid-Layer 1")))
        }
        #expect(try await reason("Tracks6/Data", track) == nil)
        #expect(try await reason("Tracks6/Data", track + [99, 0, 0, 0, 0])?.contains("Tracks6/Data does not cut into whole records") == true)
        #expect(try await reason("Tracks6/Data", track + [4] + le(1000) + [2, 0])?.contains("Tracks6/Data does not cut into whole records") == true)
        #expect(try await reason("Polygons6/Data", le(1000) + Array("|LAYER=TOP".utf8))?.contains("Polygons6/Data does not cut into whole records") == true)
    }

    /// Round 2, finding 2: a primitive record's saved layer counts even when its geometry is not decoded (a region whose vertex
    /// is no exact coordinate), and a record whose layer cannot be read refuses.
    @Test func undecodedPrimitiveRecordsAreUses() async throws {
        func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
        func f64(_ v: Double) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: v.bitPattern >> (8 * UInt64($0))) } }
        let props = Array("|KIND=0|".utf8) + [0]
        func region(layer: UInt8) -> [UInt8] {
            let payload = [layer, 0x0C, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF] + [UInt8](repeating: 0, count: 9) + le(UInt32(props.count)) + props
                + le(1) + f64(1e300) + f64(0)
            return [11] + le(UInt32(payload.count)) + payload
        }
        func reason(_ stream: [UInt8]) async throws -> String? {
            let d = try await document(streams: [("Regions6/Header", [1, 0, 0, 0]), ("Regions6/Data", stream)])
            #expect(Array(d.board.regions.ids).isEmpty)
            return refusal(d, .removeLayer(try layer(d, "Mid-Layer 1")))
        }
        #expect(try await reason(region(layer: 2)) == "Mid-Layer 1 holds 1 primitive record; it is not removed.")
        #expect(try await reason(region(layer: 57)) == nil)
        var wrongType = region(layer: 2)
        wrongType[0] = 12
        #expect(try await reason(wrongType) == "Mid-Layer 1 holds 1 primitive record whose layer cannot be read; it is not removed.")
    }

    @Test func primitivesOnALayerAreUses() {
        var board = Board()
        #expect(board.uses(PcbLayer(StackFixture.mid(1))) == nil)
        _ = board.tracks.append(Track(header: PrimitiveHeader(layer: PcbLayer(StackFixture.mid(1))), startX: 0, startY: 0, endX: 10, endY: 0, width: 1))
        #expect(board.uses(PcbLayer(StackFixture.mid(1))) == "1 track" && board.uses(PcbLayer(StackFixture.mid(2))) == nil)
        _ = board.tracks.append(Track(header: PrimitiveHeader(layer: PcbLayer(StackFixture.mid(1))), startX: 0, startY: 5, endX: 10, endY: 5, width: 1))
        #expect(board.uses(PcbLayer(StackFixture.mid(1))) == "2 tracks")
        var other = Board()
        _ = other.vias.append(Via(header: PrimitiveHeader(layer: PcbLayer(0x0103_000F)), x: 0, y: 0, diameter: 10, holeSize: 5,
                                  startLayer: PcbLayer(StackFixture.top), endLayer: PcbLayer(StackFixture.mid(1))))
        #expect(other.uses(PcbLayer(StackFixture.mid(1))) == "1 via starting or ending on it")
        _ = other.bodies.append(ComponentBody(header: PrimitiveHeader(layer: PcbLayer(StackFixture.mid(2))), contours: 0..<0, standoffHeight: 0, overallHeight: 0))
        #expect(other.uses(PcbLayer(StackFixture.mid(2))) == "1 component body")
    }

    /// The outcome of the corpus round trip on one board: layers added (a signal and a plane below each copper layer but the
    /// bottom one), refusal reasons by count, and what removing the first added layer after save and reopen gave.
    struct Outcome: Equatable, CustomStringConvertible {
        var added: Int
        var refused: [String: Int] = [:]
        /// `restored`, or the removal's refusal reason.
        var resaved = "restored"
        var description: String { "added \(added), refused \(refused.sorted { $0.key < $1.key }), resaved \(resaved)" }
    }
    /// DF-205: an add between an impedance line and its reference is allowed; removing that layer again is refused while the
    /// line spans it (Fastino, DM3370, Urukul).
    private static let impedance = "An impedance profile has a saved line on, referenced to or across S# Added"
    /// Removing a saved inner layer refuses where two shared inner lands overlap (round 2): Einsy, LimeSDR and TI.
    private static let overlap = "S# Added holds the overlapping inner lands of "
    private static let planeNet = "Internal Plane # is saved with the net"
    /// Every PcbDoc under the corpus root (12 boards, `tools/samples/manifest.json`; the private board excluded) by path.
    static let expectedCorpus: [String: Outcome] = [
        "azure-mt3620-exmstlp/design/Altium P-MT3620EXMSTLP-2-0/P-MT3620EXMSTLP-2-0.PcbDoc": Outcome(added: 6),
        "bunny-brain/design/bunny_brain_D.PCBdoc": Outcome(added: 5, refused: [planeNet + " +#.#v": 5]),
        "cw308t-stm32f/design/altium_src/CW308T_STM32415_PANEL.PcbDoc": Outcome(added: 2),
        "cw308t-stm32f/design/altium_src/CW308T_STM32F415.PcbDoc": Outcome(added: 2),
        "cw308t-stm32f/design/altium_src/newae_pcbtemplate.PcbDoc": Outcome(added: 2),
        "einsy-rambo/design/Einsy_Rambo.PcbDoc": Outcome(added: 10, resaved: overlap + "via"),
        "einsy-rambo/design/Einsy_Rambo_Panels/Einsy_Rambo_Panel.PcbDoc": Outcome(added: 10),
        "fixtures/design/kicad_kicad/pcbnew/plugins/altium/issue13750/altium2kicad_region_soldermask_expansion.PcbDoc": Outcome(added: 6),
        "fixtures/design/kicad_kicad/pcbnew/plugins/altium/issue24456/Fastino_Ground_Isolator.PcbDoc": Outcome(added: 6, resaved: impedance),
        "fixtures/design/kicad_kicad/pcbnew/plugins/altium/issue24847/PCB1.PcbDoc": Outcome(added: 2),
        "fixtures/design/pluots_altium/pcbdoc/simple.PcbDoc": Outcome(added: 2),
        "fixtures/design/thesourcerer8_altium2kicad/extruded rectangle with standoff height 1 and total height 8.PcbDoc": Outcome(added: 2),
        "fixtures/design/thesourcerer8_altium2kicad/footprint_without_schematic_designator.PcbDoc": Outcome(added: 2),
        "fixtures/design/thesourcerer8_altium2kicad/padshapes.PcbDoc": Outcome(added: 2),
        "fixtures/design/thesourcerer8_altium2kicad/simple box only.PcbDoc": Outcome(added: 2),
        "fixtures/design/thesourcerer8_altium2kicad/textfonts.PcbDoc": Outcome(added: 2),
        "fixtures/design/thesourcerer8_altium2kicad/via2.PcbDoc": Outcome(added: 2),
        "fixtures/design/thesourcerer8_altium2kicad/vias.PcbDoc": Outcome(added: 2),
        "goomba-sb0041b/design/SB0041B.PCBDOC": Outcome(added: 1, refused: [planeNet + " GND": 1]),
        "limesdr-usb-1v4/design/PCB/LimeSDR-USB_1v4.PcbDoc": Outcome(added: 22, resaved: overlap + "pad “#”"),
        "oak-dm3370-rae/design/PCB/DM3370.PcbDoc": Outcome(added: 10, resaved: impedance),
        "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc": Outcome(added: 10, resaved: overlap + "via"),
        "urukul/design/PCB/Urukul.PcbDoc": Outcome(added: 5, refused: [planeNet: 5, "remove: " + impedance: 5], resaved: impedance),
        "urukul/design/Panel_9910/Panel_Urukul_9910.PcbDoc": Outcome(added: 0, refused: ["The board has # substacks": 2], resaved: "not tried"),
    ]
    /// Corpus PcbDocs the round trip does not edit, and why.
    static let expectedSkips: [String: String] = [
        "fixtures/design/kicad_kicad/pcbnew/plugins/altium/eDP_adapter_dvt1_source/eDP_adapter_dvt1.PcbDoc": "no V9 stack rows",
        "fixtures/design/kicad_kicad/pcbnew/plugins/altium/issue25362/OpenRex_V1I1_PCB_reduced.PcbDoc": "no V9 stack rows",
        "fixtures/design/simplefoc_Arduino-SimpleFOCShield/SimpleFOCShieldV3.PcbDoc_2024-06-23.pcbdoc": "not a compound file",
        "limesdr-usb-1v4/design/Project Outputs for LimeSDR-USB_1v4_LMS031pad/ASCII/PCB/ASCII_LimeSDR-USB_1v4.PcbDoc": "not a compound file",
        "openrex-v1i1/design/OpenRex_V1I1_PCB.PcbDoc": "no V9 stack rows",
        "wr-switch-scb/design/SCB_SAM9G45/uTCA_MCH_PCB3.pcbdoc": "no V9 stack rows",
    ]

    private static func reason(_ error: any Error) -> String {
        var text = String(describing: error).replacing(#/[0-9]+/#, with: "#")
        if let cut = text.firstIndex(where: { ";(".contains($0) }) { text = String(text[..<cut]) }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: " .")).replacingOccurrences(of: "refused(reason: \"", with: "")
    }

    /// Every corpus board: the inventory and each board's outcome are the expected ones, so a regression that refuses a supported
    /// case, adds a new refusal reason or skips a board fails. Each add is removed in the same edit (source Board6 bytes back); the
    /// first add of a board is also saved, reopened and removed: the stack is the source's in every representation, other streams
    /// unchanged, and Board6 differs only by Altium-style leftovers (legacy name/thickness, cache rows) and the re-deflated XML.
    @Test func corpusAddRemoveRoundTrip() async throws {
        let root = Corpus.root.standardizedFileURL.path + "/"
        let files = Corpus.files().filter { $0.pathExtension.lowercased() == "pcbdoc" && !$0.path.hasPrefix(Corpus.privateBoards.resolvingSymlinksInPath().path) }
        guard !files.isEmpty else { try Test.cancel("no PcbDoc under \(Corpus.root.path)") }
        var outcomes: [String: Outcome] = [:], skips: [String: String] = [:], leftovers: Set<String> = []
        for url in files.sorted(by: { $0.path < $1.path }) {
            let name = String(url.standardizedFileURL.path.dropFirst(root.count))
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            guard (try? CompoundFile(data: data)) != nil else { skips[name] = "not a compound file"; continue }
            let d: PcbDocument
            do { d = try await PcbDocument(data: data) } catch { skips[name] = "import: \(Self.reason(error))"; continue }
            guard d.board.layerStack.source == "V9_STACK_LAYER" else { skips[name] = "no V9 stack rows"; continue }
            var outcome = Outcome(added: 0, resaved: "not tried")
            for anchor in d.board.layerStack.layers.filter(\.kind.isCopper).dropLast() {
                let ref = try #require(LayerRef(anchor))
                for plane in [false, true] {
                    let e: PcbDocument
                    do { e = try d.applying([.addLayer(of: ref, below: true, plane: plane, name: "S4 Added")]) } catch {
                        outcome.refused[Self.reason(error), default: 0] += 1
                        continue
                    }
                    outcome.added += 1
                    let new = try layer(e, "S4 Added")
                    // An add that broke the symmetry of a locked symmetric stack cleared the lock: no source bytes back.
                    let cleared = d.board.layerStack.symmetricLock && d.board.layerStack.asymmetry() == nil && !e.board.layerStack.symmetricLock
                    // An add between an impedance line and its reference (DF-205) is not removed again while the line spans it.
                    if !cleared {
                        do { #expect(try e.applying([.removeLayer(new)]).constraintStreams.isEmpty, "\(name) \(anchor.name) \(plane)") }
                        catch { outcome.refused["remove: " + Self.reason(error), default: 0] += 1 }
                    }
                    #expect(e.board.layerStack.layers.count == d.board.layerStack.layers.count + 2)
                    // Every saved row keeps its name, kind and thickness.
                    let kept = e.board.layerStack.layers.filter { l in d.board.layerStack.layers.contains { $0.guid == l.guid } }
                    #expect(kept.map(\.name) == names(d) && kept.map(\.thicknessTicks) == d.board.layerStack.layers.map(\.thicknessTicks) && kept.map(\.kind) == d.board.layerStack.layers.map(\.kind))
                    guard outcome.resaved == "not tried" else { continue }
                    // Saved and reopened (the source is now the edited file), then removed.
                    let (_, reopened) = try await self.saved(e)
                    #expect(reopened.board.layerStack == e.board.layerStack, "\(name)")
                    let back: PcbDocument
                    do { back = try reopened.applying([.removeLayer(try layer(reopened, "S4 Added"))]) } catch {
                        outcome.resaved = Self.reason(error)
                        continue
                    }
                    outcome.resaved = "restored"
                    #expect(back.board.layerStack.layers.map(\.name) == names(d) && back.board.layerStack.layers.map(\.thicknessTicks) == d.board.layerStack.layers.map(\.thicknessTicks))
                    #expect(back.board.layerStack.xmlLayers == d.board.layerStack.xmlLayers, "\(name)")
                    #expect(back.board.layers.ids.map { back.board.layers[$0]!.stackPosition } == d.board.layers.ids.map { d.board.layers[$0]!.stackPosition })
                    let source = try streams(data), round = try streams(try back.preservingData())
                    #expect(source.keys.filter { source[$0] != round[$0] }.sorted() == ["Board6/Data"], "\(name)")
                    let before = previewProperties(source["Board6/Data"]!, offset: 4), after = previewProperties(round["Board6/Data"]!, offset: 4)
                    for key in Set(before.keys).union(after.keys) where before[key] != after[key] {
                        leftovers.insert(key.hasPrefix("V9_CACHE_LAYER") ? "V9_CACHE_LAYER (leftover rows)" : key.contains(#/^LAYER[0-9]+(NAME|COPTHICK)$/#) ? "LAYER<n>NAME/COPTHICK (leftover)" : key)
                    }
                }
            }
            outcomes[name] = outcome
        }
        print("corpus add/remove layer: \(outcomes.count) boards, \(outcomes.values.map(\.added).reduce(0, +)) layers added; \(skips.count) skipped")
        #expect(skips == Self.expectedSkips)
        #expect(Set(outcomes.keys) == Set(Self.expectedCorpus.keys))
        for (name, outcome) in outcomes where Self.expectedCorpus[name] != outcome { Issue.record("\(name): \(outcome), expected \(Self.expectedCorpus[name].map(String.init(describing:)) ?? "no entry")") }
        #expect(leftovers.isSubset(of: ["V9_CACHE_LAYER (leftover rows)", "LAYER<n>NAME/COPTHICK (leftover)", "V9_STACKCUSTOMDATA"]), "\(leftovers)")
    }
}
