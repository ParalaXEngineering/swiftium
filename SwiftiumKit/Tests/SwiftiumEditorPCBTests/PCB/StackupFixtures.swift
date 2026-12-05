import AltiumFormats
import Foundation
import SwiftiumModel
@testable import SwiftiumEditorPCB

// Stack fixtures shared by the stack, impedance and drill tests (copied from the hosted StackupCutaway and StackupEditor tests).

typealias Layer = PcbLayerStack.Layer

func row(_ i: Int, _ name: String, _ kind: PcbLayerStack.Kind, _ ticks: Int64?, _ material: String? = nil, id: UInt32? = nil) -> Layer {
    Layer(row: i, name: name, layerID: id, kind: kind, material: material, thicknessTicks: ticks, dielectricConstant: nil,
          componentPlacement: nil, copperOrientation: nil, raw: [])
}

/// The owner board's six-layer stack (StackupIso): Top, PP 2116, GND, core, In1, PP 7628, In2, core, PWR, PP 2116, Bottom.
func sixLayers() -> PcbLayerStack {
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
func manyLayerStack(copper: Int = 32) -> PcbLayerStack {
    var layers = [row(0, "Top Solder", .solderMask, 3_937, "Solder Resist")]
    for i in 0..<copper {
        let id: UInt32 = i == copper - 1 ? 0x0100_FFFF : 0x0100_0001 + UInt32(i)
        layers.append(row(layers.count, i == 0 ? "Top" : i == copper - 1 ? "Bottom" : "In\(i)", i % 4 == 2 ? .plane : .signal, 7_087, id: id))
        if i < copper - 1 { layers.append(row(layers.count, "D\(i + 1)", i % 2 == 0 ? .prepreg : .core, i % 2 == 0 ? 25_000 : 40_000, i % 2 == 0 ? "1080" : "FR-4")) }
    }
    layers.append(row(layers.count, "Bottom Solder", .solderMask, 3_937, "Solder Resist"))
    return PcbLayerStack(source: "V9_STACK_LAYER", layers: layers, drillPairs: [], raw: [], issues: [])
}

/// A four-layer Board6 property set (mask, Top, prepreg, GND plane, core, PWR plane, prepreg, Bottom, mask) with three
/// profiles: a single-ended one (Bottom solution disabled), a differential one with stack XML results, one outside tolerance.
func stackupFixture(profiles: Bool = true) throws -> PcbLayerStack {
    var p: [String: String] = [:]
    let layers: [(String, UInt32, String)] = [
        ("Top Solder", 0x0103_000A, "DIELHEIGHT=0.3937mil|DIELCONST=3.5|DIELMATERIAL=Solder Resist"),
        ("Top", 0x0100_0001, "COPTHICK=1.378mil|ID={L1}"),
        ("Prepreg", 0x0104_0001, "DIELTYPE=2|DIELHEIGHT=8.2677mil|DIELCONST=4.4|DIELMATERIAL=7628"),
        ("GND", 0x0101_0001, "COPTHICK=1.378mil"),
        ("Core", 0x0104_0002, "DIELTYPE=1|DIELHEIGHT=43.307mil|DIELCONST=4.5|DIELMATERIAL=FR-4"),
        ("PWR", 0x0101_0002, "COPTHICK=1.378mil"),
        ("Prepreg 2", 0x0104_0003, "DIELTYPE=2|DIELHEIGHT=8.2677mil|DIELCONST=4.4|DIELMATERIAL=7628"),
        ("Bottom", 0x0100_FFFF, "COPTHICK=1.378mil"),
        ("Bottom Solder", 0x0103_000B, "DIELHEIGHT=0.3937mil|DIELCONST=3.5|DIELMATERIAL=Solder Resist"),
    ]
    for (i, (name, id, rest)) in layers.enumerated() {
        p["V9_STACK_LAYER\(i)_NAME"] = name; p["V9_STACK_LAYER\(i)_LAYERID"] = String(id)
        for field in rest.split(separator: "|") {
            let kv = field.split(separator: "=", maxSplits: 1)
            p["V9_STACK_LAYER\(i)_\(kv[0])"] = String(kv[1])
        }
    }
    p["LAYERPAIR0LOW"] = "TOP"; p["LAYERPAIR0HIGH"] = "BOTTOM"
    guard profiles else { return PcbLayerStack(properties: p) }
    func profile(_ i: Int, _ id: String, _ name: String, _ ohms: String, diff: Bool) {
        p["V9_IMPEDANCEPROFILE\(i)_ID"] = id; p["V9_IMPEDANCEPROFILE\(i)_DISPLAY_NAME"] = name
        p["V9_IMPEDANCEPROFILE\(i)_IMPEDANCE"] = ohms; p["V9_IMPEDANCEPROFILE\(i)_IMPEDANCE_TOLERANCE"] = "10"
        p["V9_IMPEDANCEPROFILE\(i)_ISDIFFPAIR"] = diff ? "TRUE" : "FALSE"
    }
    func trace(_ i: Int, _ profile: String, layer: UInt32, top: UInt32 = 0x0103_0000, bottom: UInt32 = 0x0103_0000, _ fields: [String: String]) {
        let base = ["PROFILE_ID": profile, "LAYER_V7ID": String(layer), "REF_TOP_V7ID": String(top), "REF_BOT_V7ID": String(bottom), "ENABLED": "TRUE"]
        for (k, v) in base.merging(fields, uniquingKeysWith: { $1 }) { p["V9_TRACEIMPEDANCE\(i)_\(k)"] = v }
    }
    profile(0, "{P0}", "50 Ω single", "50.000000", diff: false)
    profile(1, "{P1}", "USB 90 Ω diff.", "90.000000", diff: true)
    profile(2, "{P2}", "100 Ω diff.", "100.000000", diff: true)
    trace(0, "{P0}", layer: 0x0100_0001, bottom: 0x0101_0001, ["TRACE_WIDTH": "14.1732mil", "CALC_IMPEDANCE": "50.4", "IMPEDANCE_ERR": "0.8"])
    trace(1, "{P0}", layer: 0x0100_FFFF, top: 0x0101_0002, ["ENABLED": "FALSE", "TRACE_WIDTH": "9mil", "CALC_IMPEDANCE": "0", "IMPEDANCE_ERR": "0.01"])
    trace(2, "{P1}", layer: 0x0100_0001, bottom: 0x0101_0001, ["TRACE_WIDTH": "7.874mil", "DIFF_PAIR_GAP": "6.2992mil", "CALC_IMPEDANCE": "89.6",
                                                               "IMPEDANCE_ERR": "0.444444", "SOLDERMASK_THICKNESS_ON_TOP_OF_TRACES": "0.3937mil"])
    trace(3, "{P1}", layer: 0x0100_FFFF, top: 0x0101_0002, ["TRACE_WIDTH": "7.874mil", "DIFF_PAIR_GAP": "6.2992mil", "CALC_IMPEDANCE": "89.6", "IMPEDANCE_ERR": "0.444444"])
    trace(4, "{P2}", layer: 0x0100_0001, bottom: 0x0101_0001, ["TRACE_WIDTH": "4.7244mil", "DIFF_PAIR_GAP": "5mil", "CALC_IMPEDANCE": "88", "IMPEDANCE_ERR": "12"])
    let xml = """
    <StackupDocument><Stackup><ImpedanceProfiles><ImpedanceProfile Id="{P1}"><TransmissionLines>
    <TransmissionLine LayerId="{L1}" TLTypeName="Edge-Coupled Coated Microstrip"><ElectricParameters Z="68ohm" Zo="44.8ohm" TP="154.94ps/in"/></TransmissionLine>
    </TransmissionLines></ImpedanceProfile></ImpedanceProfiles></Stackup></StackupDocument>
    """
    let raw = try (Data(("?" + xml).utf8) as NSData).compressed(using: .zlib) as Data
    p["V9_STACKCUSTOMDATA"] = (Data([0x78, 0x9c]) + raw + Data(repeating: 0, count: 4)).base64EncodedString()
    return PcbLayerStack(properties: p)
}

func usbRule() -> PcbRules.Rule {
    var rule = PcbRules.Rule(index: 7, kind: "DiffPairsRouting", category: .routing, name: "USB_Pair", enabled: true, priority: 1, comment: "",
                             scope1: "InDifferentialPair('USB')", scope2: "", constraints: [], raw: [])
    rule.impedanceProfileID = "p1"; rule.impedanceProfileDriven = true
    return rule
}
