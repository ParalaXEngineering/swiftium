import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

@Test func layerStackDecodesPhysicalV8RowsAndKeepsRawKeys() {
    let stack = PcbLayerStack(properties: [
        "LAYER_V8_0NAME": "Top Solder", "LAYER_V8_0LAYERID": "16973834", "LAYER_V8_0DIELTYPE": "3", "LAYER_V8_0DIELHEIGHT": "0.5mil",
        "LAYER_V8_1NAME": "Top", "LAYER_V8_1LAYERID": "16777217", "LAYER_V8_1COPTHICK": "1.4mil", "LAYER_V8_1USEDBYPRIMS": "TRUE",
        "LAYER_V8_2NAME": "Core", "LAYER_V8_2LAYERID": "17039361", "LAYER_V8_2DIELTYPE": "1", "LAYER_V8_2DIELHEIGHT": "60mil",
        "LAYER_V8_2DIELCONST": "4.5", "LAYER_V8_2DIELMATERIAL": "FR-4",
        "LAYER_V8_10NAME": "Mechanical 1", "LAYER_V8_10LAYERID": "16908289",
        "LAYER_V8_1_{AB}CONTEXT": "0", "LAYERPAIR0LOW": "TOP", "LAYERPAIR0HIGH": "BOTTOM",
    ])
    #expect(stack.layers.map(\.kind) == [.solderMask, .signal, .core])
    #expect(stack.copperLayerCount == 1)
    #expect(stack.totalThicknessTicks == 619_000)
    #expect(stack.layers[2].material == "FR-4" && stack.layers[2].dielectricConstant == 4.5)
    #expect(stack.layers[1].raw.map(\.key) == ["USEDBYPRIMS", "_{AB}CONTEXT"])
    #expect(stack.drillPairs == ["TOP - BOTTOM"])
}

/// A generated binary PcbDoc carries its Board6 layer stack and Rules6 rules on `Board`, decoded once with the board;
/// the preserving writer refuses edits to them.
@Test func boardKeepsItsLayerStackAndRules() async throws {
    func props(_ text: String, prefix: [UInt8] = []) -> [UInt8] {
        let count = text.utf8.count + 1
        return prefix + (0..<4).map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) } + Array(text.utf8) + [0]
    }
    let board6 = "|LAYER_V8_0NAME=Top|LAYER_V8_0LAYERID=16777217|LAYER_V8_0COPTHICK=1.4mil|LAYER_V8_1NAME=Core|LAYER_V8_1LAYERID=17039361"
        + "|LAYER_V8_1DIELTYPE=1|LAYER_V8_1DIELHEIGHT=60mil|LAYER_V8_1DIELMATERIAL=FR-4|LAYER_V8_1X=raw|LAYERPAIR0LOW=TOP|LAYERPAIR0HIGH=BOTTOM"
    let rule = "|RULEKIND=Clearance|NAME=Pads|ENABLED=TRUE|PRIORITY=1|GAP=10mil|UNIQUEID=ABC"
    let bytes = Data(TestCFB([("Board6/Data", props(board6)), ("Rules6/Data", props(rule, prefix: [1, 0]))]).bytes)
    var document = try await PcbDocument(data: bytes)
    let stack = document.board.layerStack, rules = document.board.rules
    #expect(stack.source == "LAYER_V8_" && stack.layers.map(\.name) == ["Top", "Core"] && stack.layers.map(\.kind) == [.signal, .core])
    #expect(stack.layers[1].material == "FR-4" && stack.layers[1].raw.map(\.key) == ["DIELTYPE", "X"] && stack.drillPairs == ["TOP - BOTTOM"])
    #expect(rules.rules.map(\.name) == ["Pads"] && rules.rules[0].category == .electrical && rules.rules[0].raw.map(\.key) == ["UNIQUEID"])
    #expect(rules.issues.isEmpty)
    #expect(try document.preservingData() == bytes)
    document.board.rules.rules[0].enabled = false
    #expect(throws: PcbWriteError.self) { try document.preservingData() }

    // No Rules6 stream: said so, as for boards that are not binary PcbDocs.
    let bare = try await PcbDocument(data: Data(TestCFB([("Board6/Data", props(board6))]).bytes))
    #expect(bare.board.rules.issues == ["No Rules6 stream."] && Board().layerStack.issues == ["No Board6 record."])
}

/// Board6 layer sets: names without the `&` mark, layer-set tokens, the active layer as a primitive
/// token, Altium's built-in sets marked locked; read up to the first missing index.
@Test func layerStackReadsTheBoardsLayerSets() {
    let stack = PcbLayerStack(properties: [
        "LAYERSETSCOUNT": "3",
        "LAYERSET1NAME": "&Signal Layers", "LAYERSET1LAYERS": "MultiLayer,TopLayer,BottomLayer,MidLayer1", "LAYERSET1ACTIVELAYER.7": "TOP", "LAYERSET1ISLOCKED": "TRUE",
        "LAYERSET2NAME": "Top Placing", "LAYERSET2LAYERS": "TopOverlay,TopLayer,InternalPlane1,KeepOutLayer,Mechanical17,Bogus", "LAYERSET2ACTIVELAYER.7": "TOPOVERLAY",
        "LAYERSET2ISLOCKED": "FALSE",
        "LAYERSET3NAME": "Empty", "LAYERSET3LAYERS": "",
        "LAYERSET5NAME": "After a gap",
    ])
    #expect(stack.layerSets.map(\.name) == ["Signal Layers", "Top Placing", "Empty"])
    #expect(stack.layerSets.map(\.locked) == [true, false, false])
    #expect(stack.layerSets[0].layers.map(\.rawValue) == [0x0103_000F, 0x0100_0001, 0x0100_FFFF, 0x0100_0002])
    #expect(stack.layerSets[1].layers.map(\.rawValue) == [0x0103_0006, 0x0100_0001, 0x0101_0001, 0x0103_000D, 0x0102_0011])
    #expect(stack.layerSets[1].activeLayer?.rawValue == 0x0103_0006 && stack.layerSets[0].activeLayer?.rawValue == 0x0100_0001)
    #expect(stack.layerSets[2].layers.isEmpty && stack.layerSets[2].activeLayer == nil)
    #expect(PcbLayerStack(properties: [:]).layerSets.isEmpty)
}

@Test func lowercaseBoardAndRulesStreamsKeepLazyValues() async throws {
    func props(_ text: String, prefix: [UInt8] = []) -> [UInt8] {
        prefix + (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0]
    }
    let streams = [("Board6/Data", props("|LAYER_V8_0NAME=Top|LAYER_V8_0LAYERID=16777217|LAYER_V8_0COPTHICK=1.4mil")),
                   ("Rules6/Data", props("|RULEKIND=Clearance|NAME=Clearance|GAP=10mil", prefix: [0, 0]))]
    let standard = try await PcbDocument(data: Data(TestCFB(streams).bytes))
    let lowercase = try await PcbDocument(data: Data(TestCFB(streams.map { ($0.0.lowercased(), $0.1) }).bytes))
    #expect(lowercase.board.layerStack == standard.board.layerStack)
    #expect(lowercase.board.rules == standard.board.rules)
    #expect(lowercase.board.layerStack.layers.count == 1 && lowercase.board.rules.rules.count == 1)
}
