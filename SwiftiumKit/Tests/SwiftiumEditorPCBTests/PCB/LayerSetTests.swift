import Foundation
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import Testing

private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), overlay = PcbLayer(0x0103_0006), mechanical = PcbLayer(0x0102_0001)
private let mid1 = PcbLayer(0x0100_0002), topPaste = PcbLayer(0x0103_0008), multi = PcbLayer(0x0103_000F)

/// Editor-ux F11: a layer set shows its layers of the rail and hides the others; its current layer becomes current, else the
/// current one stays when shown, else the first shown does. Built-in sets without layers here are not listed.
@MainActor @Test func layerSetsShowTheirLayersAndSetTheCurrentLayer() {
    let rail = [top, mid1, bottom, mechanical, overlay, topPaste, multi], controls = CanvasControls()
    controls.currentLayer = bottom
    let sets = LayerSet.builtIn(rail)
    func named(_ name: String) -> LayerSet { sets.first { $0.name == name }! }
    #expect(sets.map(\.name) == ["All", "Signal", "Non-Signal", "Mechanical", "Top Side", "Bottom Side"])
    named("Signal").apply(rail, controls)
    #expect(controls.hiddenLayers == [mechanical, overlay, topPaste] && controls.currentLayer == bottom && named("Signal").isShown(rail, controls))
    named("Top Side").apply(rail, controls)
    #expect(controls.hiddenLayers == [mid1, bottom, mechanical] && controls.currentLayer == top && !named("Signal").isShown(rail, controls))
    named("Mechanical").apply(rail, controls)
    #expect(controls.hiddenLayers == Set(rail).subtracting([mechanical]) && controls.currentLayer == mechanical)
    named("All").apply(rail, controls)
    #expect(controls.hiddenLayers.isEmpty && controls.currentLayer == mechanical && named("All").isShown(rail, controls))
    named("Bottom Side").apply(rail, controls)
    #expect(controls.hiddenLayers == [top, mid1, mechanical, overlay, topPaste] && controls.currentLayer == bottom)
    #expect(LayerSet.builtIn([top, PcbLayer(0x0101_0001)]).map(\.name) == ["All", "Signal", "Plane", "Top Side"] && LayerSet.builtIn([]).isEmpty)
}

/// A set with a current layer is shown only while that layer is current; of several matching sets the one last chosen names the
/// rail. An empty set (saved after Hide All) matches a rail with every layer hidden.
@MainActor @Test func layerSetsMatchTheirCurrentLayerAndKeepTheChosenOne() {
    let rail = [top, bottom, overlay], controls = CanvasControls()
    let all = LayerSet.builtIn(rail)[0], onBottom = LayerSet(name: "On Bottom", layers: rail, current: bottom), onTop = LayerSet(name: "On Top", layers: rail, current: top)
    let sets = [all, onBottom, onTop]
    onTop.apply(rail, controls)
    #expect(onTop.isShown(rail, controls) && !onBottom.isShown(rail, controls) && all.isShown(rail, controls))
    #expect(LayerSet.shown(sets, chosen: onTop, rail, controls) == onTop && LayerSet.shown(sets, chosen: nil, rail, controls) == all)
    controls.currentLayer = bottom
    #expect(LayerSet.shown(sets, chosen: onTop, rail, controls) == all && LayerSet.shown(sets, chosen: onBottom, rail, controls) == onBottom)
    // A current layer the set hides or the rail lacks is not required.
    #expect(LayerSet(name: "X", layers: rail, current: mechanical).isShown(rail, controls))
    let empty = LayerSet(name: "None", layers: [], current: nil)
    controls.hiddenLayers = Set(rail)
    #expect(LayerSet.shown(sets + [empty], chosen: nil, rail, controls) == empty)
}

/// User sets are saved from the rail's shown layers and current layer, renamed and deleted, and kept as preferences data; a
/// board's own sets leave Altium's built-in ones it stores to the built-in list.
@MainActor @Test func userLayerSetsAreSavedRenamedAndDeleted() {
    let rail = [top, bottom, overlay], controls = CanvasControls()
    controls.hiddenLayers = [overlay]; controls.currentLayer = bottom
    var sets: [LayerSet] = []
    sets.save(.saving("Work", rail, controls))
    #expect(sets == [LayerSet(name: "Work", layers: [top, bottom], current: bottom)])
    controls.hiddenLayers = []
    sets.save(.saving("Work", rail, controls)); sets.save(.saving("Other", rail, controls))
    #expect(sets.map(\.name) == ["Work", "Other"] && sets[0].layers == rail)
    sets.rename("Work", to: "Other"); #expect(sets.map(\.name) == ["Work", "Other"])
    sets.rename("Work", to: "Routing"); sets.delete("Other")
    #expect(sets.map(\.name) == ["Routing"])
    #expect(LayerSet.decode(LayerSet.encode(sets)) == sets && LayerSet.decode(Data()).isEmpty)
    #expect(LayerSet.file([.init(name: "Signal Layers", layers: [top], activeLayer: top, locked: true),
                           .init(name: "Top Placing", layers: [overlay, top], activeLayer: overlay, locked: false)])
            == [LayerSet(name: "Top Placing", layers: [overlay, top], current: overlay)])
}
