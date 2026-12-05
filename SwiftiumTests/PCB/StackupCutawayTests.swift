import Foundation
import SwiftiumEditorPCB
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
import SwiftiumEditor
@testable import SwiftiumApp

private typealias Layer = PcbLayerStack.Layer

private func row(_ i: Int, _ name: String, _ kind: PcbLayerStack.Kind, _ ticks: Int64?, _ material: String? = nil, id: UInt32? = nil) -> Layer {
    Layer(row: i, name: name, layerID: id, kind: kind, material: material, thicknessTicks: ticks, dielectricConstant: nil,
          componentPlacement: nil, copperOrientation: nil, raw: [])
}

/// The owner board's six-layer stack (StackupIso): Top, PP 2116, GND, core, In1, PP 7628, In2, core, PWR, PP 2116, Bottom.
private func sixLayers() -> PcbLayerStack {
    let rows: [(String, PcbLayerStack.Kind, Int64, String?, UInt32?)] = [
        ("Top", .signal, 13_780, nil, 0x0100_0001), ("PP 2116", .prepreg, 39_370, "2116", nil), ("GND", .plane, 13_780, nil, 0x0101_0001),
        ("Core", .core, 118_110, "FR-4", nil), ("In1", .signal, 7_087, nil, 0x0100_0002), ("PP 7628", .prepreg, 157_480, "7628", nil),
        ("In2", .signal, 7_087, nil, 0x0100_0003), ("Core 2", .core, 118_110, "FR-4", nil), ("PWR", .plane, 13_780, nil, 0x0101_0002),
        ("PP 2116 b", .prepreg, 39_370, "2116", nil), ("Bottom", .signal, 13_780, nil, 0x0100_FFFF),
    ]
    let layers = rows.enumerated().map { i, r in row(i, r.0, r.1, r.2, r.3, id: r.4) }
    return PcbLayerStack(source: "V9_STACK_LAYER", layers: layers, drillPairs: [], raw: [], issues: [])
}

/// `copper` copper layers (planes every fourth) between alternating prepreg and core, inside two solder masks.
private func manyLayerStack(copper: Int = 32) -> PcbLayerStack {
    var layers = [row(0, "Top Solder", .solderMask, 3_937, "Solder Resist")]
    for i in 0..<copper {
        let id: UInt32 = i == copper - 1 ? 0x0100_FFFF : 0x0100_0001 + UInt32(i)
        layers.append(row(layers.count, i == 0 ? "Top" : i == copper - 1 ? "Bottom" : "In\(i)", i % 4 == 2 ? .plane : .signal, 7_087, id: id))
        if i < copper - 1 { layers.append(row(layers.count, "D\(i + 1)", i % 2 == 0 ? .prepreg : .core, i % 2 == 0 ? 25_000 : 40_000, i % 2 == 0 ? "1080" : "FR-4")) }
    }
    layers.append(row(layers.count, "Bottom Solder", .solderMask, 3_937, "Solder Resist"))
    return PcbLayerStack(source: "V9_STACK_LAYER", layers: layers, drillPairs: [], raw: [], issues: [])
}

@Observable @MainActor private final class CutawayShotSelection {
    var page = StackupEditor.Page.layers
    var layer: Int?
    var profile: Int?
}

@MainActor @Suite struct StackupCutawayScreenshots {
    /// Screenshots (SWIFTIUM_SHOTS=1) of a generated 32-layer stack, read-only: 3D and Section, light and dark, wide and narrow.
    @Test(.isolatedSettings, .hostedWindow) func manyLayerScreenshots() async throws {
        guard shotsEnabled else { return }
        let stack = manyLayerStack(), shown = CutawayShotSelection()
        shown.layer = stack.layers.first { $0.name == "In13" }?.id
        for (mode, scheme, width) in [("3D", ColorScheme.light, 1376.0), ("3D", .dark, 1376), ("Section", .light, 1376), ("1:1", .light, 1376), ("3D", .light, 760)] {
            EditorSettings.store.set(mode, forKey: "stackupView")
            let view = StackupEditor(state: .success(StackupContent(stack: stack, profileRules: [])), page: Binding { shown.page } set: { shown.page = $0 },
                                     selection: Binding { shown.layer } set: { shown.layer = $0 }, profile: Binding { shown.profile } set: { shown.profile = $0 })
            let name = "S1-\(shotPlatform)-32layers-\(mode == "1:1" ? "scale" : mode.lowercased())\(scheme == .dark ? "-dark" : "")\(width < 1000 ? "-narrow" : "")"
            try await shot(view, size: CGSize(width: width, height: width < 1000 ? 1000 : 820), name: name, folder: "S1-shots", scheme: scheme)
        }
    }
}
