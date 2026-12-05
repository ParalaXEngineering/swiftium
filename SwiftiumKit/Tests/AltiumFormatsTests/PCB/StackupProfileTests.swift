import Foundation
import SwiftiumModel
import Testing
@testable import AltiumFormats

/// U7 Add Profile / Remove Profile on a `.stackup`: Altium 26.1.1's key order (profiles, then lines, before
/// the branch tree), the Impedance Calculator feature added once, add then remove giving the bytes back; refusals.
@Suite struct StackupProfileTests {
    static func row(_ i: Int, _ name: String, _ id: UInt32, _ fields: String) -> String {
        "|LAYER_V8_\(i)LAYERID=\(id)|LAYER_V8_\(i)ID={0000000\(i)-0000-4000-8000-00000000000\(i)}|LAYER_V8_\(i)NAME=\(name)"
            + fields.split(separator: ",").map { "|LAYER_V8_\(i)\($0)" }.joined()
    }
    static let text = "|STACKUPVERSION=1|FEATURE_0ID={C8939E8A-FD0E-4D52-8860-B7A98F452016}|FEATURE_0NAME=Standard Stackup|LAYERMASTERSTACK_V8ID={M}|LAYERSUBSTACK_V8_0ID={S}"
        + row(0, "Top Solder", 0x0103_000A, "DIELTYPE=3,DIELHEIGHT=0.4mil,DIELCONST=3.5,DIELMATERIAL=Solder Resist")
        + row(1, "Top", 0x0100_0001, "COPTHICK=1.4mil")
        + row(2, "Dielectric 1", 0x0104_0001, "DIELTYPE=2,DIELHEIGHT=8mil,DIELCONST=4.2,DIELMATERIAL=FR-4")
        + row(3, "Mid", 0x0100_0002, "COPTHICK=0.7mil")
        + row(4, "Dielectric 2", 0x0104_0002, "DIELTYPE=1,DIELHEIGHT=8mil,DIELCONST=4.2,DIELMATERIAL=FR-4")
        + row(5, "Bottom", 0x0100_FFFF, "COPTHICK=1.4mil")
        + row(6, "Bottom Solder", 0x0103_000B, "DIELTYPE=3,DIELHEIGHT=0.4mil,DIELCONST=3.5,DIELMATERIAL=Solder Resist")
        + "|BRANCH_V8_0ID={B}|BRANCH_V8_0NAME=Board"

    func ref(_ t: StackupText, _ name: String) throws -> PcbConstraintEdit.LayerRef {
        let row = try #require(t.stack.layers.first { $0.name == name })
        return try #require(PcbConstraintEdit.LayerRef(row))
    }
    func profile(_ t: StackupText, _ i: Int) throws -> PcbConstraintEdit.ProfileRef { try #require(PcbConstraintEdit.ProfileRef(t.stack.impedanceProfiles[i])) }
    func keys(_ t: StackupText) -> [String] { t.entries.map(\.key) }

    @Test func addAndRemoveProfiles() throws {
        let source = try StackupText(data: Data(Self.text.utf8))
        var t = source
        try t.apply(.addImpedanceProfile(differential: false, target: "50", tolerance: "10",
                                         lines: [.init(layer: ref(t, "Top"), top: nil, bottom: ref(t, "Mid"), width: "14mil", gap: nil)]))
        let id = try #require(t.properties["IMPEDANCEPROFILE_V8_0ID"])
        let expected = ["FEATURE_1ID={E3DF2B86-5F1B-49CA-B266-D1AE57F0BA6F}", "FEATURE_1NAME=Impedance Calculator"]
        #expect(t.entries.map { "\($0.key)=\($0.value ?? "")" }.filter { $0.hasPrefix("FEATURE_1") } == expected && keys(t)[3] == "FEATURE_1ID")
        let added = t.entries.filter { $0.key.hasPrefix("IMPEDANCEPROFILE") || $0.key.hasPrefix("TRACEIMPEDANCE") }.map { "\($0.key)=\($0.value ?? "")" }
        let top = "{00000001-0000-4000-8000-000000000001}", mid = "{00000003-0000-4000-8000-000000000003}"
        #expect(added == ["IMPEDANCEPROFILE_V8_0ID=\(id)", "IMPEDANCEPROFILE_V8_0NAME=S50", "IMPEDANCEPROFILE_V8_0TYPE=0", "IMPEDANCEPROFILE_V8_0IMPEDANCE=50ohm",
                          "IMPEDANCEPROFILE_V8_0TOLERANCE=10%", "TRACEIMPEDANCE_V8_0LAYERID=\(top)", "TRACEIMPEDANCE_V8_0SUBSTACKID={S}", "TRACEIMPEDANCE_V8_0PROFILEID=\(id)",
                          "TRACEIMPEDANCE_V8_0DIFFERENTIAL=False", "TRACEIMPEDANCE_V8_0BOTREFID=\(mid)", "TRACEIMPEDANCE_V8_0WIDTH=14mil", "TRACEIMPEDANCE_V8_0CALCMODE=1",
                          "TRACEIMPEDANCE_V8_0TLTYPENAME=Coated Microstrip", "TRACEIMPEDANCE_V8_0HASPLATING=False", "TRACEIMPEDANCE_V8_0USESOLDERMASK=False",
                          "TRACEIMPEDANCE_V8_0COATEDHEIGHT1=0.4mil", "TRACEIMPEDANCE_V8_0COATEDHEIGHT2=0.4mil"])
        #expect(keys(t).suffix(2) == ["BRANCH_V8_0ID", "BRANCH_V8_0NAME"] && id.hasPrefix("{") && id == id.uppercased())
        let one = t

        // A pair on the inner layer: its block after the first profile, its line after the first line.
        try t.apply(.addImpedanceProfile(differential: true, target: "100", tolerance: "8",
                                         lines: [.init(layer: ref(t, "Mid"), top: ref(t, "Top"), bottom: ref(t, "Bottom"), width: "4mil", gap: "6mil")]))
        let k = keys(t), p1 = k.firstIndex(of: "IMPEDANCEPROFILE_V8_1ID")!, l1 = k.firstIndex(of: "TRACEIMPEDANCE_V8_1LAYERID")!
        #expect(p1 == k.firstIndex(of: "IMPEDANCEPROFILE_V8_0TOLERANCE")! + 1 && l1 == k.firstIndex(of: "TRACEIMPEDANCE_V8_0COATEDHEIGHT2")! + 1)
        #expect(t.properties["TRACEIMPEDANCE_V8_1TLTYPENAME"] == "Edge-Coupled Offset Stripline" && t.properties["TRACEIMPEDANCE_V8_1GAP"] == "6mil"
                && t.properties["TRACEIMPEDANCE_V8_1TOPREFID"] == top && t.properties["IMPEDANCEPROFILE_V8_1NAME"] == "D100" && t.properties["TRACEIMPEDANCE_V8_1COATEDHEIGHT1"] == nil)
        #expect(t.entries.filter { $0.value == "Impedance Calculator" }.count == 1)
        let stack = try StackupText(data: t.data).stack
        #expect(stack.impedanceProfiles.map(\.name) == ["S50", "D100"] && stack.impedanceProfiles.map(\.solutions.count) == [1, 1] && stack.issues.isEmpty)

        // Add then remove gives the bytes back; removing the first renumbers the second and its line.
        var back = t
        try back.apply(.removeImpedanceProfile(profile(back, 1)))
        #expect(back.data == one.data)
        try t.apply(.removeImpedanceProfile(profile(t, 0)))
        #expect(t.properties["IMPEDANCEPROFILE_V8_0NAME"] == "D100" && t.properties["IMPEDANCEPROFILE_V8_1ID"] == nil
                && t.properties["TRACEIMPEDANCE_V8_0TLTYPENAME"] == "Edge-Coupled Offset Stripline" && t.properties["TRACEIMPEDANCE_V8_1LAYERID"] == nil)
        try t.apply(.removeImpedanceProfile(profile(t, 0)))
        // The feature stays (Swiftium's choice: no file shows Altium dropping it).
        #expect(t.entries.filter { !$0.key.hasPrefix("FEATURE_1") } == source.entries)
    }

    @Test func addProfileRefusals() throws {
        let t = try StackupText(data: Data(Self.text.utf8))
        func refused(_ lines: [PcbConstraintEdit.NewProfileLine], differential: Bool = false) -> String {
            var copy = t
            do { try copy.apply(.addImpedanceProfile(differential: differential, target: "50", tolerance: "10", lines: lines)); return "accepted" }
            catch { #expect(copy == t); return "\(error)" }
        }
        #expect(refused([.init(layer: try ref(t, "Mid"), top: try ref(t, "Top"), bottom: nil, width: "4mil", gap: nil)]).contains("inner layer"))
        #expect(refused([.init(layer: try ref(t, "Top"), top: nil, bottom: try ref(t, "Bottom"), width: "4mil", gap: nil)]).contains("skips a copper layer"))
        #expect(refused([.init(layer: try ref(t, "Top"), top: nil, bottom: nil, width: "4mil", gap: nil)]).contains("needs a reference layer"))
        #expect(refused([.init(layer: try ref(t, "Top"), top: nil, bottom: try ref(t, "Mid"), width: "0mil", gap: nil)]).contains("positive length"))
        #expect(refused([.init(layer: try ref(t, "Top"), top: nil, bottom: try ref(t, "Mid"), width: "4mil", gap: "5mil")]).contains("no pair gap"))
        #expect(refused([.init(layer: try ref(t, "Top"), top: nil, bottom: try ref(t, "Mid"), width: "4mil", gap: nil)], differential: true).contains("needs a pair gap"))
    }
}
