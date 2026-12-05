#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// The 4-layer PcbDoc of `PcbEditingTests` (another test target): a generated 4-layer PcbDoc: V9 stack rows with their legacy twins, two V9 impedance profiles (no stack XML) and three rules.
enum PcbEditFixture {
    static let top: UInt32 = 0x0100_0001, gnd: UInt32 = 0x0100_0002, pwr: UInt32 = 0x0100_0003, bottom: UInt32 = 0x0100_FFFF
    /// Name, V7 id, legacy n (nil for dielectrics), fields.
    static let rows: [(String, UInt32, Int?, [(String, String)])] = [
        ("Top Solder", 0x0103_000A, 37, [("DIELTYPE", "3"), ("DIELCONST", "3.800"), ("DIELHEIGHT", "0.4mil"), ("DIELMATERIAL", "Solder Resist")]),
        ("Top Layer", top, 1, [("COPTHICK", "1.4mil")]),
        ("Dielectric 1", 0x0104_0001, nil, [("DIELTYPE", "2"), ("DIELCONST", "4.200"), ("DIELHEIGHT", "5mil"), ("DIELMATERIAL", "PP")]),
        ("GND", gnd, 2, [("COPTHICK", "1.4mil")]),
        ("Core", 0x0104_0002, nil, [("DIELTYPE", "1"), ("DIELCONST", "4.500"), ("DIELHEIGHT", "40mil"), ("DIELMATERIAL", "FR-4")]),
        ("PWR", pwr, 3, [("COPTHICK", "1.4mil")]),
        ("Dielectric 3", 0x0104_0003, nil, [("DIELTYPE", "2"), ("DIELCONST", "4.200"), ("DIELHEIGHT", "5mil"), ("DIELMATERIAL", "PP")]),
        ("Bottom Layer", bottom, 32, [("COPTHICK", "1.4mil")]),
        ("Bottom Solder", 0x0103_000B, 38, [("DIELTYPE", "3"), ("DIELCONST", "3.800"), ("DIELHEIGHT", "0.4mil"), ("DIELMATERIAL", "Solder Resist")]),
    ]
    static func guid(_ i: Int) -> String { String(format: "{%08X-0000-4000-8000-%012X}", i, i) }

    static var boardText: String {
        var t = "|SELECTION=FALSE|KIND=Protel_Advanced_PCB|VERSION=5.01"
        for (i, row) in rows.enumerated() {
            guard let n = row.2 else { continue }
            t += "|LAYER\(n)NAME=\(row.0)"
            if n == 37 || n == 38 {
                let side = n == 37 ? "TOP" : "BOTTOM", f = Dictionary(uniqueKeysWithValues: row.3)
                t += "|\(side)TYPE=3|\(side)CONST=\(f["DIELCONST"]!)|\(side)HEIGHT=\(f["DIELHEIGHT"]!)|\(side)MATERIAL=\(f["DIELMATERIAL"]!)"
                continue
            }
            t += "|LAYER\(n)COPTHICK=1.4mil"
            // The dielectric below a copper row, as the legacy table keeps it.
            if i + 2 < rows.count, rows[i + 1].2 == nil {
                let f = Dictionary(uniqueKeysWithValues: rows[i + 1].3)
                t += "|LAYER\(n)DIELTYPE=\(f["DIELTYPE"]!)|LAYER\(n)DIELCONST=\(f["DIELCONST"]!)|LAYER\(n)DIELHEIGHT=\(f["DIELHEIGHT"]!)|LAYER\(n)DIELMATERIAL=\(f["DIELMATERIAL"]!)"
            }
        }
        t += "|V9_SUBSTACK0_ID=\(guid(99))|V9_SUBSTACK0_NAME=Board Layer Stack|V9_SUBSTACK0_TYPE=1"
        for (i, row) in rows.enumerated() {
            t += "|V9_STACK_LAYER\(i)_ID=\(guid(i))|V9_STACK_LAYER\(i)_NAME=\(row.0)|V9_STACK_LAYER\(i)_LAYERID=\(row.1)"
                + row.3.map { "|V9_STACK_LAYER\(i)_\($0.0)=\($0.1)" }.joined()
        }
        t += "|V9_IMPEDANCEPROFILE0_ID=\(guid(100))|V9_IMPEDANCEPROFILE0_NAME=|V9_IMPEDANCEPROFILE0_DISPLAY_NAME=S50|V9_IMPEDANCEPROFILE0_IMPEDANCE=50.000000"
            + "|V9_IMPEDANCEPROFILE0_ISDIFFPAIR=FALSE|V9_IMPEDANCEPROFILE0_IMPEDANCE_TOLERANCE=10.000000"
            + "|V9_IMPEDANCEPROFILE1_ID=\(guid(101))|V9_IMPEDANCEPROFILE1_NAME=|V9_IMPEDANCEPROFILE1_DISPLAY_NAME=D100|V9_IMPEDANCEPROFILE1_IMPEDANCE=100.000000"
            + "|V9_IMPEDANCEPROFILE1_ISDIFFPAIR=TRUE|V9_IMPEDANCEPROFILE1_IMPEDANCE_TOLERANCE=10.000000"
        func trace(_ i: Int, _ profile: Int, _ layer: UInt32, width: String, gap: String, ohm: String) -> String {
            let p = "|V9_TRACEIMPEDANCE\(i)_"
            return "\(p)PROFILE_ID=\(guid(profile))\(p)SUBSTACK_ID=\(guid(99))\(p)LAYER_V7ID=\(layer)\(p)ENABLED=TRUE\(p)CALC_IMPEDANCE=\(ohm)"
                + "\(p)TRACE_WIDTH=\(width)\(p)TRACE_MINWIDTH=1mil\(p)TRACE_MAXWIDTH=100mil\(p)DIFF_PAIR_GAP=\(gap)\(p)DIFF_PAIR_MINGAP=1mil\(p)DIFF_PAIR_MAXGAP=100mil"
        }
        return t + trace(0, 100, top, width: "9mil", gap: "5mil", ohm: "50.100000") + trace(1, 100, pwr, width: "10mil", gap: "5mil", ohm: "49.800000")
            + trace(2, 101, top, width: "5mil", gap: "6mil", ohm: "99.500000") + trace(3, 100, 0x0100_0004, width: "5mil", gap: "5mil", ohm: "50.000000")
    }

    static func rule(_ kind: String, _ name: String, priority: Int, _ extra: String) -> [UInt8] {
        let text = "|SELECTION=FALSE|RULEKIND=\(kind)|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=\(name)"
            + "|ENABLED=TRUE|PRIORITY=\(priority)|COMMENT=|UNIQUEID=\(name.uppercased().prefix(8))" + extra
        let n = text.utf8.count + 1
        return [1, 0] + (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } + Array(text.utf8) + [0]
    }

    static var data: Data {
        let text = Array(boardText.utf8) + [0]
        let rules = [rule("Clearance", "Clearance", priority: 1, "|GAP=10mil|OBJECTCLEARANCES=ClearanceObj_Track-ClearanceObj_Via:70000"),
                     rule("Width", "Width", priority: 1, "|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=10mil"),
                     rule("Width", "Width_1", priority: 2, "|MINLIMIT=6mil|MAXLIMIT=20mil|PREFEREDWIDTH=8mil")]
        return Data(TestCFB([
            ("Board6/Header", [1, 0, 0, 0]),
            ("Board6/Data", (0..<4).map { UInt8(truncatingIfNeeded: text.count >> (8 * $0)) } + text),
            ("Rules6/Header", [UInt8(rules.count), 0, 0, 0]),
            ("Rules6/Data", rules.flatMap { $0 }),
        ]).bytes)
    }

    static func write(in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try data.write(to: file)
        return file
    }
}

private final class PcbEditCLIMarker {}
private struct Saved<Result: Decodable>: Decodable { var saved: String; var result: Result }

@Suite struct PcbEditCLITests {
    private let executable = Bundle(for: PcbEditCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
    private func folder() -> URL { Corpus.package.appending(path: ".build/pcb-edit-cli/" + UUID().uuidString) }
    private func run(_ arguments: [String]) throws -> (status: Int32, out: String, err: String) {
        let result = try TestProcess.run(executable, arguments)
        return (result.status, result.out, result.err)
    }
    private func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T { try JSONDecoder().decode(type, from: Data(text.utf8)) }

    @Test func rulesSetEditsInPlaceAndRefusesAnUnknownRule() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbEditFixture.write(in: folder), original = try Data(contentsOf: file)
        let missing = try run(["rules", "set", file.path, "--name", "Missing", "--key", "GAP=1mil"])
        #expect(missing.status != 0 && missing.err.contains("No rule named Missing"))
        #expect(try Data(contentsOf: file) == original)
        let set = try run(["rules", "set", file.path, "--name", "clearance", "--key", "GAP=12mil", "--disable", "--scope1", "InNet('GND')",
                           "--comment", "edited", "--rename", "Gap", "--json"])
        #expect(set.status == 0, "\(set.err)")
        let rules = try decode(Saved<PcbRules>.self, set.out)
        let rule = try #require(rules.result.rules.first { $0.name == "Gap" })
        #expect(rules.saved == file.path && !rule.enabled && rule.comment == "edited" && rule.scope1 == "InNet('GND')")
        #expect(try Data(contentsOf: file) != original)
        let reread = try decode(PcbRules.self, try run(["rules", file.path, "--json"]).out)
        #expect(reread.rules.map(\.name) == ["Gap", "Width", "Width_1"])
    }

    @Test func rulesSchemaAndMatrixCells() throws {
        let clearance = try decode(PcbRuleSchema.Kind.self, try run(["rules", "schema", "clearance", "--json"]).out)
        #expect(clearance.kind == "Clearance" && clearance.fields.contains { $0.control == .matrix && $0.editable })
        #expect(try run(["rules", "schema"]).out.split(separator: "\n").count == PcbRuleSchema.kinds.count)
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbEditFixture.write(in: folder), original = try Data(contentsOf: file)
        let added = try run(["rules", "set", file.path, "--name", "Clearance", "--matrix", "Via-Track=8mil"])
        let unchanged = try Data(contentsOf: file) == original
        #expect(added.status != 0 && added.err.contains("adding cells is refused") && unchanged)
        #expect(try run(["rules", "set", file.path, "--name", "Clearance", "--matrix", "Track-Via=8mil"]).status == 0)
        let rules = try decode(PcbRules.self, try run(["rules", file.path, "--json"]).out)
        #expect(rules.rules.first { $0.name == "Clearance" }?.raw.first { $0.key == "OBJECTCLEARANCES" }?.value == "ClearanceObj_Track-ClearanceObj_Via:80000")
    }

    @Test func rulesAddDeletePrioritySaveCopies() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbEditFixture.write(in: folder), original = try Data(contentsOf: file)
        let added = folder.appending(path: "Added.PcbDoc"), deleted = folder.appending(path: "Deleted.PcbDoc"), moved = folder.appending(path: "Moved.PcbDoc")
        #expect(try run(["rules", "add", file.path, "--from", "Width", "--name", "Width_2", "--output", added.path]).status == 0)
        #expect(try decode(PcbRules.self, try run(["rules", added.path, "--json"]).out).rules.map(\.name) == ["Clearance", "Width", "Width_1", "Width_2"])
        #expect(try run(["rules", "delete", file.path, "--name", "Width_1", "--output", deleted.path]).status == 0)
        #expect(try decode(PcbRules.self, try run(["rules", deleted.path, "--json"]).out).rules.map(\.name) == ["Clearance", "Width"])
        #expect(try run(["rules", "priority", file.path, "--name", "Width_1", "--to", "1", "--output", moved.path]).status == 0)
        let priorities = try decode(PcbRules.self, try run(["rules", moved.path, "--json"]).out).rules.filter { $0.kind == "Width" }
        #expect(priorities.map { "\($0.name)=\($0.priority ?? 0)" }.sorted() == ["Width=2", "Width_1=1"])
        let refused = try run(["rules", "priority", file.path, "--name", "Width_1", "--to", "0"])
        #expect(refused.status != 0)
        #expect(try run(["rules", "add", file.path, "--from", "Width", "--name", "Width_2", "--output", added.path]).status != 0)
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func stackupSetEditsARowAndRefusesBadLayerCommands() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbEditFixture.write(in: folder), original = try Data(contentsOf: file)
        let set = try run(["stackup", "set", file.path, "--layer", "Dielectric 1", "--thickness", "0.1mm", "--dk", "3.9", "--json"])
        #expect(set.status == 0, "\(set.err)")
        let stack = try decode(Saved<PcbLayerStack>.self, set.out).result
        let row = try #require(stack.layers.first { $0.name == "Dielectric 1" })
        #expect(row.dielectricConstant == 3.9 && row.thicknessTicks == 39370)
        #expect(try decode(PcbLayerStack.self, try run(["stackup", file.path, "--json"]).out).layers == stack.layers)
        let edited = try Data(contentsOf: file)
        #expect(edited != original)
        for arguments in [["stackup", "add-layer", file.path], ["stackup", "remove-layer", file.path, "--layer", "GND"],
                          ["stackup", "set", file.path, "--layer", "Top Layer", "--weight", "1oz"]] {
            #expect(try run(arguments).status != 0)
        }
        #expect(try Data(contentsOf: file) == edited)
    }

    @Test func stackupAddsAndRemovesALayer() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Stack.PcbDoc"), added = folder.appending(path: "Added.PcbDoc")
        try StackFixture().data.write(to: file)
        let original = try decode(PcbLayerStack.self, try run(["stackup", file.path, "--json"]).out).layers
        let add = try run(["stackup", "add-layer", file.path, "--after", "Top Layer", "--name", "IN2", "--output", added.path, "--json"])
        #expect(add.status == 0, "\(add.err)")
        let stack = try decode(Saved<PcbLayerStack>.self, add.out).result
        #expect(stack.layers.filter(\.kind.isCopper).map(\.name) == ["Top Layer", "IN2", "Mid-Layer 1", "Internal Plane 1", "Bottom Layer"])
        #expect(try run(["stackup", "add-layer", file.path, "--after", "Bottom Layer"]).status != 0)
        #expect(try run(["stackup", "add-layer", file.path, "--after", "Top Layer", "--before", "Bottom Layer"]).status != 0)
        let remove = try run(["stackup", "remove-layer", added.path, "IN2", "--json"])
        #expect(remove.status == 0, "\(remove.err)")
        #expect(try decode(Saved<PcbLayerStack>.self, remove.out).result.layers.map(\.name) == original.map(\.name))
        let top = try run(["stackup", "remove-layer", added.path, "Top Layer"])
        #expect(top.status != 0 && top.err.contains("keeps its top and bottom layers"))
        let plane = try run(["stackup", "add-layer", file.path, "--before", "Bottom Layer", "--plane", "--json"])
        #expect(plane.status == 0, "\(plane.err)")
        #expect(try decode(Saved<PcbLayerStack>.self, plane.out).result.layers.contains { $0.name == "Internal Plane 2" && $0.kind == .plane })
    }

    /// DF-205: a layer added between an impedance line and its reference is saved, and the notice follows the success line.
    @Test func stackupAddLayerAcrossAnImpedanceLinePrintsTheNotice() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Stack.PcbDoc"), fixture = StackFixture()
        let v9 = "|V9_IMPEDANCEPROFILE0_ID={P}|V9_IMPEDANCEPROFILE0_NAME=S50|V9_IMPEDANCEPROFILE0_IMPEDANCE=50|V9_TRACEIMPEDANCE0_PROFILE_ID={P}"
            + "|V9_TRACEIMPEDANCE0_LAYER_V7ID=\(StackFixture.top)|V9_TRACEIMPEDANCE0_REF_TOP_V7ID=16973824|V9_TRACEIMPEDANCE0_REF_BOT_V7ID=\(StackFixture.mid(1))"
            + "|V9_TRACEIMPEDANCE0_TRACE_WIDTH=5mil|V9_TRACEIMPEDANCE0_CALC_IMPEDANCE=49.9"
        try fixture.data(fixture.boardText + v9).write(to: file)
        let add = try run(["stackup", "add-layer", file.path, "--after", "Top Layer", "--name", "IN2"])
        #expect(add.status == 0, "\(add.err)")
        #expect(add.out.hasSuffix("S50 on Top Layer: width kept, reference skips the new layer IN2; the line is unsolved.\n") && add.out.contains("saved "), "\(add.out)")
    }

    /// `stackup move-layer`: Mid-Layer 1 down swaps with Internal Plane 1; up again gives the source stack back;
    /// the outer layers and a missing direction are refused.
    @Test func stackupMovesALayer() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Stack.PcbDoc"), moved = folder.appending(path: "Moved.PcbDoc")
        try StackFixture().data.write(to: file)
        let down = try run(["stackup", "move-layer", file.path, "--layer", "Mid-Layer 1", "--down", "--output", moved.path, "--json"])
        #expect(down.status == 0, "\(down.err)")
        #expect(try decode(Saved<PcbLayerStack>.self, down.out).result.layers.filter(\.kind.isCopper).map(\.name) == ["Top Layer", "Internal Plane 1", "Mid-Layer 1", "Bottom Layer"])
        let up = try run(["stackup", "move-layer", moved.path, "--layer", "Mid-Layer 1", "--up", "--json"])
        #expect(up.status == 0, "\(up.err)")
        #expect(try decode(Saved<PcbLayerStack>.self, up.out).result.layers == decode(PcbLayerStack.self, try run(["stackup", file.path, "--json"]).out).layers)
        let top = try run(["stackup", "move-layer", file.path, "--layer", "Top Layer", "--down"])
        #expect(top.status != 0 && top.err.contains("keep their places"))
        #expect(try run(["stackup", "move-layer", file.path, "--layer", "Mid-Layer 1"]).status != 0)
    }

    @Test func pcbFieldsAndSetEditAFreeTrack() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder), original = try Data(contentsOf: file), copy = folder.appending(path: "Set.PcbDoc")
        struct Field: Decodable { var key, value: String; var editable: Bool; var reason: String?; var options: [String]? }
        struct Fields: Decodable { var object: String; var fields: [Field] }
        let listed = try decode(Fields.self, try run(["pcb", "fields", file.path, "--object", "Track(3)", "--json"]).out)
        #expect(listed.fields.first { $0.key == "Width" }?.reason?.contains("Locked") == true)
        let set = try run(["pcb", "set", file.path, "--object", "Track(0)", "--set", "Width=0.3mm", "--set", "Net=VCC", "--unit", "mm", "--output", copy.path, "--json"])
        #expect(set.status == 0, "\(set.err)")
        let fields = try decode(Saved<Fields>.self, set.out).result.fields
        #expect(fields.first { $0.key == "Width" }?.value == "0.3 mm" && fields.first { $0.key == "Net" }?.value == "VCC")
        let refused = try run(["pcb", "set", file.path, "--object", "Track(1)", "--set", "Net=VCC"])
        #expect(refused.status != 0 && refused.err.contains("polygon"))
        #expect(try Data(contentsOf: file) == original)
    }

    /// `pcb fields`/`pcb set` take the ids `pick` prints for pads, texts and components too.
    @Test func pcbFieldsAndSetPadsTextsAndComponents() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder), original = try Data(contentsOf: file), copy = folder.appending(path: "Set.PcbDoc")
        struct Field: Decodable { var key, value: String; var editable: Bool; var reason: String? }
        struct Fields: Decodable { var object: String; var fields: [Field] }
        func fields(_ path: String, _ id: String) throws -> [String: Field] {
            let listed = try decode(Fields.self, try run(["pcb", "fields", path, "--object", id, "--json"]).out)
            return Dictionary(listed.fields.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        }
        #expect(try fields(file.path, "Pad(0)")["Size X"]?.value == "60 mil" && fields(file.path, "PcbText(2)")["Text"]?.value == "HELLO")
        #expect(try fields(file.path, "Component(0)")["Show name"]?.editable == true)
        try FileManager.default.copyItem(at: file, to: copy)
        for (id, pair) in [("Pad(1)", "Size X=50"), ("Pad(0)", "Designator=A-LONGER-PAD"), ("PcbText(2)", "Text=WORLD"), ("Component(0)", "Show comment=Yes")] {
            let set = try run(["pcb", "set", copy.path, "--object", id, "--set", pair])
            #expect(set.status == 0, "\(id): \(set.err)")
        }
        #expect(try fields(copy.path, "Pad(1)")["Size X"]?.value == "50 mil" && fields(copy.path, "PcbText(2)")["Text"]?.value == "WORLD")
        #expect(try fields(copy.path, "Component(0)")["Show comment"]?.value == "Yes" && fields(copy.path, "Pad(0)")["Designator"]?.value == "A-LONGER-PAD")
        // Component locks: one edit unlocks U2 and locks its primitives; U1's record stores no lock key.
        let unlock = try run(["pcb", "set", copy.path, "--object", "Component(1)", "--set", "Locked=No", "--set", "Lock primitives=Yes"])
        #expect(unlock.status == 0, "\(unlock.err)")
        #expect(try fields(copy.path, "Component(1)")["Locked"]?.value == "No" && fields(copy.path, "Component(1)")["Lock primitives"]?.value == "Yes")
        let missing = try run(["pcb", "set", file.path, "--object", "Component(0)", "--set", "Locked=Yes"])
        #expect(missing.status != 0 && missing.err.contains("missing component lock property"))
        let refused = try run(["pcb", "set", file.path, "--object", "PcbText(0)", "--set", "X=1"])
        #expect(refused.status != 0 && refused.err.contains("designator of component U1"))
        #expect(try Data(contentsOf: file) == original)
    }

    /// `pcb set --object Component(0) --set Rotation=90`: U1 and its pad turn a quarter about its origin.
    @Test func pcbSetRotatesAComponent() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Rotate.PcbDoc")
        try PcbPrimitiveFixture.board(clean: true).write(to: file)
        struct Field: Decodable { var key, value: String }
        struct Fields: Decodable { var fields: [Field] }
        func value(_ id: String, _ key: String) throws -> String? {
            try decode(Fields.self, try run(["pcb", "fields", file.path, "--object", id, "--json"]).out).fields.first { $0.key == key }?.value
        }
        let set = try run(["pcb", "set", file.path, "--object", "Component(0)", "--set", "Rotation=90"])
        #expect(set.status == 0, "\(set.err)")
        // Pad(0) (100, 400) mil about (1000, 2000) mil: (2600, 1100) mil, rotation 90.
        #expect(try value("Component(0)", "Rotation")?.hasPrefix("90") == true && value("Pad(0)", "X") == "2600 mil" && value("Pad(0)", "Y") == "1100 mil")
        #expect(try value("Pad(0)", "Rotation")?.hasPrefix("90") == true)
    }

    /// `pcb set --object Component(0) --set 'Layer=Bottom Layer'`: U1 flips, its pad mirrored about its origin.
    @Test func pcbSetFlipsAComponent() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Flip.PcbDoc")
        try PcbPrimitiveFixture.board(clean: true).write(to: file)
        let set = try run(["pcb", "set", file.path, "--object", "Component(0)", "--set", "Layer=Bottom Layer"])
        #expect(set.status == 0, "\(set.err)")
        let component = try run(["pcb", "fields", file.path, "--object", "Component(0)"]).out, pad = try run(["pcb", "fields", file.path, "--object", "Pad(0)"]).out
        #expect(component.contains("Layer: Bottom Layer\n") && pad.contains("X: 1900 mil\n"), "\(component)\(pad)")
    }

    /// `pcb set` tents a via, marks it a fabrication test point and sets its per-side solder expansions (pcb-editing `#mask-tenting`);
    /// a pad's manual value below the custom-shape sentinel refuses.
    @Test func pcbSetTentsTestPointsAndMasks() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Mask.PcbDoc")
        try PcbPrimitiveFixture.board(clean: true, owned: true, masks: true).write(to: file)
        let set = try run(["pcb", "set", file.path, "--object", "Via(0)", "--set", "Tented top=Yes", "--set", "Fabrication test point bottom=Yes",
                           "--set", "Top expansion=2mil", "--set", "Bottom expansion=0.5mil"])
        #expect(set.status == 0, "\(set.err)")
        let via = try run(["pcb", "fields", file.path, "--object", "Via(0)"]).out
        #expect(via.contains("Tented top: Yes\n") && via.contains("Fabrication test point bottom: Yes\n") && via.contains("Top expansion: 2 mil\n")
                && via.contains("Bottom expansion: 0.5 mil\n"), "\(via)")
        // Mode and value in one edit: Rule, then Manual with an expansion together; Rule with a value refuses as read-only.
        #expect(try run(["pcb", "set", file.path, "--object", "Pad(1)", "--set", "Solder mask=Rule"]).status == 0)
        let both = try run(["pcb", "set", file.path, "--object", "Pad(1)", "--set", "Solder expansion=5mil", "--set", "Solder mask=Manual"])
        let shown = try run(["pcb", "fields", file.path, "--object", "Pad(1)"]).out
        #expect(both.status == 0 && shown.contains("Solder expansion: 5 mil\n"), "\(both.err)")
        // A Rule via takes mode and expansion in one edit.
        #expect(try run(["pcb", "set", file.path, "--object", "Via(0)", "--set", "Solder mask=Rule"]).status == 0)
        let viaBoth = try run(["pcb", "set", file.path, "--object", "Via(0)", "--set", "Solder mask=Manual", "--set", "Top expansion=3mil"])
        #expect(viaBoth.status == 0, "\(viaBoth.err)")
        let ruleValue = try run(["pcb", "set", file.path, "--object", "Pad(1)", "--set", "Solder mask=Rule", "--set", "Solder expansion=6mil"])
        #expect(ruleValue.status != 0 && ruleValue.err.contains("read-only"), "\(ruleValue.err)")
        let refused = try run(["pcb", "set", file.path, "--object", "Pad(1)", "--set", "Solder expansion=-99999mil"])
        #expect(refused.status != 0 && refused.err.contains("custom mask shapes"), "\(refused.err)")
    }

    /// `pcb set` slots a pad hole that has its per-layer block (pcb-editing `#pad-hole-stack`) and switches a pad
    /// without one to Top-Middle-Bottom; a pad with a block keeps its stack mode, one without it has no hole shape to set.
    @Test func pcbSetSlotsAPadHoleAndSwitchesStackMode() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Hole.PcbDoc")
        try PcbPrimitiveFixture.board(clean: true, plainHole: true).write(to: file)
        #expect(try run(["pcb", "set", file.path, "--object", "Pad(1)", "--set", "Stack mode=Top-Middle-Bottom"]).status == 0)
        let parts = try run(["pcb", "fields", file.path, "--object", "Pad(1)"]).out
        #expect(parts.contains("Stack mode: Top-Middle-Bottom\n") && parts.contains("Bottom size X: 40 mil\n"), "\(parts)")
        #expect(try run(["pcb", "set", file.path, "--object", "Pad(1)", "--set", "Stack mode=Simple"]).status == 0)
        let set = try run(["pcb", "set", file.path, "--object", "Pad(0)", "--set", "Hole shape=Slot", "--set", "Slot length=50mil", "--set", "Slot rotation=90"])
        #expect(set.status == 0, "\(set.err)")
        let pad = try run(["pcb", "fields", file.path, "--object", "Pad(0)"]).out
        #expect(pad.contains("Hole shape: Slot\n") && pad.contains("Slot length: 50 mil\n") && pad.contains("Slot rotation: 90°\n"), "\(pad)")
        let refused = try run(["pcb", "set", file.path, "--object", "Pad(0)", "--set", "Stack mode=Top-Middle-Bottom"])
        #expect(refused.status != 0 && refused.err.contains("per-layer block"), "\(refused.err)")
        let none = try run(["pcb", "set", file.path, "--object", "Pad(1)", "--set", "Hole shape=Square"])
        #expect(none.status != 0 && none.err.contains("read-only"), "\(none.err)")
    }

    /// `pcb fields`/`pcb set --object Polygon(0)` (pcb-editing `#polygon-fields`): a rename, a pour order swap and
    /// the flag in place; a split plane's pour order is read-only.
    @Test func pcbSetEditsPolygonNamePourOrderAndFlag() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Polygons.PcbDoc")
        try PcbPrimitiveFixture.board(clean: true, polygons: PcbPrimitiveFixture.polygonRecords).write(to: file)
        let listed = try run(["pcb", "fields", file.path, "--object", "Polygon(0)"]).out
        #expect(listed.contains("Name: P1\n") && listed.contains("Pour order: 9\n") && listed.contains("Ignore violations: No\n"), "\(listed)")
        let set = try run(["pcb", "set", file.path, "--object", "Polygon(0)", "--set", "Name=Pour A", "--set", "Pour order=11", "--set", "Ignore violations=Yes"])
        #expect(set.status == 0, "\(set.err)")
        let edited = try run(["pcb", "fields", file.path, "--object", "Polygon(0)"]).out
        #expect(edited.contains("Name: Pour A\n") && edited.contains("Pour order: 11\n") && edited.contains("Ignore violations: Yes\n"), "\(edited)")
        #expect(try run(["pcb", "fields", file.path, "--object", "Polygon(1)"]).out.contains("Pour order: 9\n"))
        let refused = try run(["pcb", "set", file.path, "--object", "Polygon(3)", "--set", "Pour order=10"])
        #expect(refused.status != 0 && refused.err.contains("read-only"), "\(refused.err)")
        // Pour-fields P1: the pour settings, a switch with the field it enables in one call.
        let pour = try run(["pcb", "set", file.path, "--object", "Polygon(1)", "--set", "Fill=45 Degree", "--set", "Grid size=25mil", "--set", "Remove islands=No"])
        #expect(pour.status == 0, "\(pour.err)")
        let settings = try run(["pcb", "fields", file.path, "--object", "Polygon(1)"]).out
        #expect(settings.contains("Fill: 45 Degree\n") && settings.contains("Grid size: 25 mil\n") && settings.contains("Remove islands: No\n"), "\(settings)")
        let solid = try run(["pcb", "set", file.path, "--object", "Polygon(1)", "--set", "Fill=Solid", "--set", "Track width=12mil"])
        #expect(solid.status != 0 && solid.err.contains("Solid fill draws no tracks"), "\(solid.err)")
    }

    /// `pcb set --object PcbText(2)` text box fields (pcb-editing `#text-frame`): a new box with its size, then its
    /// justification; a 230-byte record's box is read-only.
    @Test func pcbSetEditsATextBox() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Box.PcbDoc"), short = folder.appending(path: "Short.PcbDoc")
        try PcbPrimitiveFixture.board(clean: true, textLength: 252).write(to: file)
        try PcbPrimitiveFixture.board(clean: true).write(to: short)
        let set = try run(["pcb", "set", file.path, "--object", "PcbText(2)", "--set", "Text box=Yes", "--set", "Box width=200mil", "--set", "Box height=100mil"])
        #expect(set.status == 0, "\(set.err)")
        #expect(try run(["pcb", "set", file.path, "--object", "PcbText(2)", "--set", "Justification=Top Right"]).status == 0)
        let text = try run(["pcb", "fields", file.path, "--object", "PcbText(2)"]).out
        #expect(text.contains("Text box: Yes\n") && text.contains("Box width: 200 mil\n") && text.contains("Justification: Top Right\n"), "\(text)")
        let refused = try run(["pcb", "set", short.path, "--object", "PcbText(2)", "--set", "Text box=Yes"])
        #expect(refused.status != 0 && refused.err.contains("no text box flag"), "\(refused.err)")
    }

    /// `pcb set --object Region(0) --set Outline=...` (pcb-properties P4): a vertex added and an arc edge, saved as a copy.
    @Test func pcbSetEditsARegionOutline() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Regions.PcbDoc"), copy = folder.appending(path: "Set.PcbDoc")
        try PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions()).write(to: file)
        let outline = "0, 0; 100, 0 arc 100, 50 cw; 100, 100; 50, 120; 0, 100 mil"
        let set = try run(["pcb", "set", file.path, "--object", "Region(0)", "--set", "Outline=\(outline)", "--output", copy.path])
        #expect(set.status == 0, "\(set.err)")
        let listed = try run(["pcb", "fields", copy.path, "--object", "Region(0)"])
        #expect(listed.out.contains("Outline: \(outline)\n"), "\(listed.out)")
        let refused = try run(["pcb", "set", file.path, "--object", "Region(2)", "--set", "Outline=\(outline)"])
        #expect(refused.status != 0 && refused.err.contains("polygon"))
    }

    /// `pcb add`, `pcb delete` and `pcb move` (pcb-editing `#structural-commands`) on a generated board: add prints the new
    /// id and applies set's overrides, --json prints the change set, move takes DX,DY with units; refusals (pour piece, locked,
    /// component child, a non-primitive id, a D9 delete under Connections6) leave the file.
    @Test func pcbAddDeleteMoveOnAGeneratedBoard() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc"), original = PcbPrimitiveFixture.board(headers: true), copy = folder.appending(path: "Add.PcbDoc")
        try original.write(to: file)
        struct Object: Decodable { var kind: String; var slot: UInt32 }
        struct Changes: Decodable { var added, removed, changed: [Object] }
        struct Field: Decodable { var key, value: String }
        struct Fields: Decodable { var fields: [Field] }
        func names(_ objects: [Object]) -> [String] { objects.map { "\($0.kind)(\($0.slot))" } }
        func value(_ path: String, _ id: String, _ key: String) throws -> String? {
            try decode(Fields.self, try run(["pcb", "fields", path, "--object", id, "--json"]).out).fields.first { $0.key == key }?.value
        }
        let add = try run(["pcb", "add", file.path, "--like", "Track(0)", "--set", "Start Y=100mil", "--set", "End Y=100mil", "--set", "Width=12mil", "--output", copy.path, "--json"])
        #expect(add.status == 0, "\(add.err)")
        let changes = try decode(Saved<Changes>.self, add.out)
        #expect(changes.saved == copy.path && names(changes.result.added) == ["tracks(8)"] && changes.result.removed.isEmpty && changes.result.changed.isEmpty)
        #expect(try value(copy.path, "Track(8)", "Start Y") == "100 mil" && value(copy.path, "Track(8)", "Width") == "12 mil" && value(copy.path, "Track(0)", "Width") == "10 mil")
        let plain = try run(["pcb", "add", copy.path, "--like", "Via(0)"])
        #expect(plain.status == 0 && plain.out == "Via(2)\nsaved \(copy.path)\n", "\(plain.out)\(plain.err)")
        let moved = try run(["pcb", "move", copy.path, "--object", "Track(8)", "--object", "Via(2)", "--by", "10,1mm", "--json"])
        #expect(moved.status == 0, "\(moved.err)")
        #expect(try names(decode(Saved<Changes>.self, moved.out).result.changed) == ["tracks(8)", "vias(2)"])
        #expect(try value(copy.path, "Via(2)", "X") == "310 mil")
        #expect(try value(copy.path, "Via(2)", "Y") == "39.37 mil")
        #expect(try value(copy.path, "Track(8)", "Start X") == "10 mil")
        let deleted = try run(["pcb", "delete", copy.path, "--object", "Track(8)", "--object", "Via(2)", "--json"])
        #expect(deleted.status == 0, "\(deleted.err)")
        #expect(try names(decode(Saved<Changes>.self, deleted.out).result.removed) == ["tracks(8)", "vias(2)"])
        #expect(try run(["pcb", "fields", copy.path, "--object", "Track(8)"]).status != 0)
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        // D9: a delete on a Connections6 board saves.
        let connected = folder.appending(path: "Connected.PcbDoc")
        try PcbPrimitiveFixture.board(streams: [("Connections6/Data", le(3) + [1, 2, 3])], headers: true).write(to: connected)
        let unconnected = try run(["pcb", "delete", connected.path, "--object", "Via(0)"])
        #expect(unconnected.status == 0, "\(unconnected.out)\(unconnected.err)")
        for (arguments, reason) in [(["pcb", "delete", file.path, "--object", "Track(1)"], "polygon pour"), (["pcb", "move", file.path, "--object", "Track(3)", "--by", "1,1"], "locked"),
                                    (["pcb", "add", file.path, "--like", "Component(0)"], "not a track"), (["pcb", "delete", file.path, "--object", "Pad(0)"], "component"),
                                    (["pcb", "move", file.path, "--object", "Track(0)", "--by", "1"], "--by takes")] {
            let refused = try run(arguments)
            #expect(refused.status != 0 && refused.err.contains(reason), "\(arguments): \(refused.err)")
        }
        #expect(try Data(contentsOf: file) == original)
        // DF-1100: the values go on the new row, so a copy of Track(6) (union 3: its own fields read-only) takes a width.
        let union = try run(["pcb", "add", copy.path, "--like", "Track(6)", "--set", "Width=14mil"])
        #expect(union.status == 0 && union.out.hasPrefix("Track(8)\n"), "\(union.out)\(union.err)")
        #expect(try value(copy.path, "Track(8)", "Width") == "14 mil" && value(copy.path, "Track(6)", "Width") == "10 mil")
        // DF-1101: a region moves, its shape twin with it.
        let shaped = folder.appending(path: "Regions.PcbDoc")
        try PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions() + [("Regions6/Header", le(12)), ("ShapeBasedRegions6/Header", le(12))], headers: true).write(to: shaped)
        let before = try value(shaped.path, "Region(1)", "Outline")
        let region = try run(["pcb", "move", shaped.path, "--object", "Region(1)", "--by", "10,0"])
        #expect(region.status == 0, "\(region.err)")
        let after = try value(shaped.path, "Region(1)", "Outline")
        #expect(after != before && after?.contains("210") == true, "\(before ?? "-") -> \(after ?? "-")")
        // DF-1180: U1's region (3) and polygon 0's piece (2) are refused before commit, in the canvas's words; the file stays.
        let shapedBytes = try Data(contentsOf: shaped)
        for (id, reason) in [("Region(3)", "belongs to a component; move the component instead."), ("Region(2)", "piece of a polygon pour; it moves with its polygon.")] {
            let refused = try run(["pcb", "move", shaped.path, "--object", id, "--by", "10,0"])
            #expect(refused.status != 0 && refused.err.contains(reason), "\(id): \(refused.err)")
        }
        #expect(try Data(contentsOf: shaped) == shapedBytes)
        // pcb-copper C2b: Polygon(0) moves with its piece Track(1) removed ("unpour") and saves (no mask entry naming Track(4)).
        let poured = folder.appending(path: "Poured.PcbDoc")
        try PcbPrimitiveFixture.board(polygons: ["|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil"], headers: true, maskEntry: false).write(to: poured)
        let pouredTracks = try run(["pcb", "fields", poured.path, "--object", "Track(7)", "--json"])
        #expect(pouredTracks.status == 0, "\(pouredTracks.err)")
        let unpoured = try run(["pcb", "move", poured.path, "--object", "Polygon(0)", "--by", "10,0"])
        #expect(unpoured.status == 0, "\(unpoured.out)\(unpoured.err)")
        #expect(try run(["pcb", "fields", poured.path, "--object", "Track(7)", "--json"]).status != 0, "one track fewer")
    }

    /// 3b (E1a): `pcb place` of a track chain, an arc and a via on a generated board: the net of the copper under the first point
    /// (Track(0) is GND), `--net` overriding it, `--width`, `--json` naming the new objects, the saved file read back by `pcb
    /// fields`; refusals: too few points, an unknown layer or tool, a missing layer; a via placed on a Connections6 board saves.
    @Test func pcbPlaceTrackArcAndViaOnAGeneratedBoard() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc"), original = PcbPrimitiveFixture.board(headers: true), copy = folder.appending(path: "Place.PcbDoc")
        try original.write(to: file)
        struct Object: Decodable { var kind: String; var slot: UInt32 }
        struct Changes: Decodable { var added, removed, changed: [Object] }
        struct Field: Decodable { var key, value: String }
        struct Fields: Decodable { var fields: [Field] }
        func names(_ objects: [Object]) -> [String] { objects.map { "\($0.kind)(\($0.slot))" } }
        func value(_ id: String, _ key: String) throws -> String? {
            try decode(Fields.self, try run(["pcb", "fields", copy.path, "--object", id, "--json"]).out).fields.first { $0.key == key }?.value
        }
        let track = try run(["pcb", "place", file.path, "--tool", "track", "--at", "50,0", "--at", "50,200", "--at", "250,200", "--layer", "Top Layer", "--width", "12", "--output", copy.path, "--json"])
        #expect(track.status == 0, "\(track.err)")
        let changes = try decode(Saved<Changes>.self, track.out)
        #expect(changes.saved == copy.path && names(changes.result.added) == ["tracks(8)", "tracks(9)"] && changes.result.removed.isEmpty && changes.result.changed.isEmpty)
        #expect(try value("Track(8)", "Net") == "GND" && value("Track(8)", "Start Y") == "0 mil" && value("Track(9)", "Width") == "12 mil" && value("Track(9)", "End X") == "250 mil")
        let arc = try run(["pcb", "place", copy.path, "--tool", "arc", "--at", "200,200", "--at", "250,200", "--at", "200,250", "--layer", "Bottom Layer", "--net", "VCC"])
        #expect(arc.status == 0 && arc.out == "Arc(1)\nsaved \(copy.path)\n", "\(arc.out)\(arc.err)")
        #expect(try value("Arc(1)", "Net") == "VCC" && value("Arc(1)", "Radius") == "50 mil" && value("Arc(1)", "End angle") == "90°" && value("Arc(1)", "Layer") == "Bottom Layer")
        let via = try run(["pcb", "place", copy.path, "--tool", "via", "--at", "1.27,0", "--unit", "mm"])
        #expect(via.status == 0 && via.out == "Via(2)\nsaved \(copy.path)\n", "\(via.out)\(via.err)")
        #expect(try value("Via(2)", "Net") == "GND" && value("Via(2)", "X") == "50 mil" && value("Via(2)", "Diameter") == "50 mil", "the net of Track(0) and Track(8) under the point")
        // 3d (E2): a route of three points from Track(8) with a 90 degree arc corner and a layer switch at the second point: a Top
        // run, the via, a Mid-Layer 1 run with its 24 mil arc (twice the width), in one change set, each run 12 mil wide (Track(8)'s
        // width under the first point: the fixture has no Width rule), all on GND.
        let route = try run(["pcb", "place", copy.path, "--tool", "track", "--at", "50,100", "--at", "50,600", "--at", "250,700", "--layer", "Top Layer",
                             "--corner", "90arc", "--layer-at", "1=Mid-Layer 1", "--json"])
        #expect(route.status == 0, "\(route.err)")
        let routed = try decode(Saved<Changes>.self, route.out)
        #expect(names(routed.result.added) == ["tracks(10)", "tracks(11)", "tracks(12)", "arcs(2)", "vias(3)"] && routed.result.removed.isEmpty && routed.result.changed.isEmpty, "\(names(routed.result.added))")
        #expect(try value("Track(10)", "Layer") == "Top Layer" && value("Track(10)", "End Y") == "600 mil" && value("Track(10)", "Width") == "12 mil" && value("Track(10)", "Net") == "GND")
        #expect(try value("Track(11)", "Layer") == "Mid-Layer 1" && value("Track(11)", "End X") == "226 mil" && value("Arc(2)", "Radius") == "24 mil" && value("Arc(2)", "Layer") == "Mid-Layer 1")
        #expect(try value("Track(12)", "Start Y") == "624 mil" && value("Track(12)", "End Y") == "700 mil" && value("Via(3)", "X") == "50 mil" && value("Via(3)", "Y") == "600 mil" && value("Via(3)", "Net") == "GND")
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let connected = folder.appending(path: "Connected.PcbDoc")
        try PcbPrimitiveFixture.board(streams: [("Connections6/Data", le(3) + [1, 2, 3])], headers: true).write(to: connected)
        for (arguments, reason) in [(["pcb", "place", file.path, "--tool", "track", "--at", "0,0", "--layer", "Top Layer"], "at least 2"),
                                    (["pcb", "place", file.path, "--tool", "arc", "--at", "0,0", "--at", "10,0", "--layer", "Top Layer"], "takes 3"),
                                    (["pcb", "place", file.path, "--tool", "track", "--at", "0,0", "--at", "10,0", "--layer", "Nowhere"], "No layer named"),
                                    (["pcb", "place", file.path, "--tool", "track", "--at", "0,0", "--at", "10,0"], "Missing --layer"),
                                    (["pcb", "place", file.path, "--tool", "polygon", "--at", "0,0"], "--tool takes"),
                                    (["pcb", "place", file.path, "--tool", "via", "--at", "0,0", "--net", "NOPE"], "No net named"),
                                    (["pcb", "place", file.path, "--tool", "track", "--at", "0,0", "--at", "10,0", "--layer", "Top Layer", "--corner", "60"], "--corner takes"),
                                    (["pcb", "place", file.path, "--tool", "track", "--at", "0,0", "--at", "10,0", "--layer", "Top Layer", "--layer-at", "2=Bottom Layer"], "--layer-at takes"),
                                    (["pcb", "place", file.path, "--tool", "track", "--at", "0,0", "--at", "10,0", "--layer", "Top Layer", "--layer-at", "1=Nowhere"], "No layer named"),
                                    (["pcb", "place", file.path, "--tool", "via", "--at", "0,0", "--corner", "90"], "apply to --tool track")] {
            let refused = try run(arguments)
            #expect(refused.status != 0 && refused.err.contains(reason), "\(arguments): \(refused.err)")
        }
        #expect(try Data(contentsOf: file) == original)
        // D9 refuses removals only: a via placed on a Connections6 board saves.
        let placed = try run(["pcb", "place", connected.path, "--tool", "via", "--at", "0,0"])
        #expect(placed.status == 0 && placed.out.hasPrefix("Via(2)\n"), "\(placed.out)\(placed.err)")
    }

    /// 3b (E1b): `pcb place` of a through pad (its net from Track(0) under the point, `--width` its diameter), a fill, a region (the
    /// twin left out of the printed ids) and texts (`--text`, default "String") on a generated board with regions, read back by
    /// `pcb fields`; refusals: a region of 2 points, `--width` on a fill, `--text` on a track, a fill without `--layer`, a region on
    /// a board whose region tables differ in slots; a pad placed on a Connections6 board saves (D9 refuses removals only).
    @Test func pcbPlacePadFillRegionAndTextOnAGeneratedBoard() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let regions = PcbPrimitiveFixture.regions() + [("Regions6/Header", le(12)), ("ShapeBasedRegions6/Header", le(12))]
        let file = folder.appending(path: "Board.PcbDoc"), original = PcbPrimitiveFixture.board(streams: regions, headers: true), copy = folder.appending(path: "Place.PcbDoc")
        try original.write(to: file)
        struct Object: Decodable { var kind: String; var slot: UInt32 }
        struct Changes: Decodable { var added, removed, changed: [Object] }
        struct Field: Decodable { var key, value: String }
        struct Fields: Decodable { var fields: [Field] }
        func names(_ objects: [Object]) -> [String] { objects.map { "\($0.kind)(\($0.slot))" } }
        func value(_ id: String, _ key: String) throws -> String? {
            try decode(Fields.self, try run(["pcb", "fields", copy.path, "--object", id, "--json"]).out).fields.first { $0.key == key }?.value
        }
        let pad = try run(["pcb", "place", file.path, "--tool", "pad", "--at", "50,0", "--width", "70", "--output", copy.path, "--json"])
        #expect(pad.status == 0, "\(pad.err)")
        let changes = try decode(Saved<Changes>.self, pad.out)
        #expect(changes.saved == copy.path && names(changes.result.added) == ["pads(5)"] && changes.result.removed.isEmpty && changes.result.changed.isEmpty)
        #expect(try value("Pad(5)", "Net") == "GND" && value("Pad(5)", "Layer") == "Multi-Layer" && value("Pad(5)", "Hole size") == "30 mil" && value("Pad(5)", "Designator") == "0"
                && value("Pad(5)", "X") == "50 mil", "the net of Track(0) under the point; Altium's free pad defaults")
        let fill = try run(["pcb", "place", copy.path, "--tool", "fill", "--at", "100,100", "--at", "200,150", "--layer", "Bottom Layer"])
        #expect(fill.status == 0 && fill.out == "Fill(1)\nsaved \(copy.path)\n", "\(fill.out)\(fill.err)")
        #expect(try value("Fill(1)", "Layer") == "Bottom Layer" && value("Fill(1)", "Width") == "100 mil" && value("Fill(1)", "Height") == "50 mil")
        let region = try run(["pcb", "place", copy.path, "--tool", "region", "--at", "300,300", "--at", "400,300", "--at", "400,400", "--at", "300,400", "--layer", "Top Layer", "--net", "VCC", "--json"])
        #expect(region.status == 0, "\(region.err)")
        #expect(try names(decode(Saved<Changes>.self, region.out).result.added) == ["regions(12)", "shapeBasedRegions(12)"])
        // A region's field list (Layer, Outline; no Net row) has its own JSON shape: read the plain listing.
        let regionFields = try run(["pcb", "fields", copy.path, "--object", "Region(12)"])
        #expect(regionFields.status == 0 && regionFields.out.contains("Top Layer") && regionFields.out.contains("300, 300; 400, 300; 400, 400; 300, 400 mil"), "\(regionFields.out)\(regionFields.err)")
        // The generated board names its stackup layers only: the texts go on Top Layer (no Connections6: copper adds).
        let text = try run(["pcb", "place", copy.path, "--tool", "text", "--at", "500,500", "--layer", "Top Layer", "--text", "HELLO2"])
        #expect(text.status == 0 && text.out == "PcbText(5)\nsaved \(copy.path)\n", "\(text.out)\(text.err)")
        #expect(try value("PcbText(5)", "Text") == "HELLO2" && value("PcbText(5)", "Height") == "60 mil" && value("PcbText(5)", "Stroke width") == "10 mil" && value("PcbText(5)", "Layer") == "Top Layer")
        let string = try run(["pcb", "place", copy.path, "--tool", "text", "--at", "600,600", "--layer", "Top Layer"])
        #expect(string.status == 0 && string.out == "PcbText(6)\nsaved \(copy.path)\n", "\(string.out)\(string.err)")
        #expect(try value("PcbText(6)", "Text") == "String")
        let plain = folder.appending(path: "Plain.PcbDoc"), connected = folder.appending(path: "Connected.PcbDoc")
        try PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(shape: false) + [("Regions6/Header", le(12))], headers: true).write(to: plain)
        try PcbPrimitiveFixture.board(streams: [("Connections6/Data", le(3) + [1, 2, 3])], headers: true).write(to: connected)
        for (arguments, reason) in [(["pcb", "place", file.path, "--tool", "region", "--at", "0,0", "--at", "10,0", "--layer", "Top Layer"], "at least 3"),
                                    (["pcb", "place", file.path, "--tool", "fill", "--at", "0,0", "--at", "10,10", "--layer", "Top Layer", "--width", "5"], "--width applies"),
                                    (["pcb", "place", file.path, "--tool", "track", "--at", "0,0", "--at", "10,10", "--layer", "Top Layer", "--text", "X"], "--text applies"),
                                    (["pcb", "place", file.path, "--tool", "fill", "--at", "0,0", "--at", "10,10"], "Missing --layer"),
                                    (["pcb", "place", plain.path, "--tool", "region", "--at", "0,0", "--at", "10,0", "--at", "10,10", "--layer", "Top Layer"], "slot by slot")] {
            let refused = try run(arguments)
            #expect(refused.status != 0 && refused.err.contains(reason), "\(arguments): \(refused.err)")
        }
        #expect(try Data(contentsOf: file) == original)
        // D9: a pad placed on a Connections6 board saves.
        let placed = try run(["pcb", "place", connected.path, "--tool", "pad", "--at", "0,0"])
        #expect(placed.status == 0 && placed.out.hasPrefix("Pad(5)\n"), "\(placed.out)\(placed.err)")
    }

    /// Corpus: `pcb add --like` a free track, `pcb move` and `pcb delete` of the new one on a copy of DM3370 (else bunny-brain), each
    /// save reopened with our reader. Cancels when no board is present.
    @Test(.timeLimit(.minutes(8))) func pcbAddMoveDeleteOnACorpusBoard() async throws {
        let candidates = ["oak-dm3370-rae/design/PCB/DM3370.PcbDoc", "bunny-brain/design/bunny_brain_D.PCBdoc"].map { Corpus.root.appending(path: $0) }
        guard let source = candidates.first(where: { FileManager.default.isReadableFile(atPath: $0.path) }) else { try Test.cancel("no corpus board") }
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: file)
        let document = try await PcbDocument(contentsOf: file), board = document.board, h = board.tracks.header
        let free = try #require((0..<board.tracks.slotCount).first { board.tracks.isLive($0) && h.component[$0] == .max && h.polygon[$0] == .max && h.flags[$0] & 0x0004 != 0 })
        let count = board.tracks.count, new = "Track(\(count))"
        let add = try run(["pcb", "add", file.path, "--like", "Track(\(free))"])
        #expect(add.status == 0 && add.out.hasPrefix(new + "\n"), "\(add.out)\(add.err)")
        let move = try run(["pcb", "move", file.path, "--object", new, "--by", "100,100"])
        #expect(move.status == 0, "\(move.err)")
        let moved = try await PcbDocument(contentsOf: file).board
        let like = try #require(moved.tracks[TrackID(moved.document, UInt32(free))!]), added = try #require(moved.tracks[TrackID(moved.document, UInt32(count))!])
        #expect(moved.tracks.count == count + 1 && added.startX == like.startX + 1_000_000 && added.startY == like.startY + 1_000_000 && added.endX == like.endX + 1_000_000
                && added.width == like.width && added.header == like.header)
        let delete = try run(["pcb", "delete", file.path, "--object", new])
        #expect(delete.status == 0, "\(delete.err)")
        #expect(try await PcbDocument(contentsOf: file).board.tracks.count == count)
    }

    @Test func impedanceCalcEstimatesAndSolvesWidth() throws {
        let calc = try run(["impedance", "calc", "--structure", "microstrip", "--w", "0.3", "--h", "0.2", "--t", "0.035", "--er", "4.3", "--json"])
        #expect(calc.status == 0, "\(calc.err)")
        struct Output: Decodable { var impedance, effectivePermittivity, width: Double; var method: String; var target: Double? }
        let expected = try ImpedanceStructure.microstrip(width: 0.3, height: 0.2, thickness: 0.035, er: 4.3).impedance()
        let output = try decode(Output.self, calc.out)
        #expect(abs(output.impedance - expected.impedance) < 1e-9 && output.method == expected.method && output.target == nil)
        let solved = try decode(Output.self, try run(["impedance", "calc", "--structure", "diff-stripline", "--w", "4mil", "--s", "5mil", "--h", "5mil",
                                                       "--h2", "6mil", "--t", "0.6mil", "--er", "4", "--target", "90", "--json"]).out)
        #expect(abs(solved.impedance - 90) < 1e-3 && solved.target == 90)
        #expect(try run(["impedance", "calc", "--structure", "coax", "--w", "1", "--h", "1", "--t", "0", "--er", "1"]).status != 0)
    }

    @Test func impedanceReportsAndSetsProfiles() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbEditFixture.write(in: folder), original = try Data(contentsOf: file)
        let report = try decode([PcbImpedanceEstimate].self, try run(["impedance", file.path, "--json"]).out)
        #expect(report.map(\.profile) == ["S50", "S50", "S50", "D100"] && report[0].altium == 50.1 && report[0].impedance != nil)
        #expect(report.allSatisfy { $0.tolerance == 10 && $0.pass == PcbImpedanceDetail.pass($0.impedance, target: $0.target, tolerance: 10) && $0.drivenRules.isEmpty })
        #expect(report[2].pass == .unknown && report[0].pass != .unknown)
        let text = try run(["impedance", file.path])
        #expect(text.status == 0 && text.out.contains("Top Layer\tmicrostrip") && text.out.contains("saved solve 50.10 ohm"))
        #expect(text.out.contains("Swiftium saves do not recompute it") && !text.out.contains("inputs changed"))
        let refused = try run(["impedance", "set", file.path, "--profile", "S50", "--target", "50.5"])
        #expect(refused.status != 0)
        #expect(try Data(contentsOf: file) == original)
        let set = try run(["impedance", "set", file.path, "--profile", "s50", "--layer", "Top Layer", "--width", "8mil", "--tolerance", "5", "--json"])
        #expect(set.status == 0, "\(set.err)")
        let rows = try decode(Saved<[PcbImpedanceEstimate]>.self, set.out).result
        #expect(rows[0].inputsChanged && rows[0].impedance! > report[0].impedance!)
        let stack = try decode(PcbLayerStack.self, try run(["stackup", file.path, "--json"]).out)
        #expect(stack.impedanceProfiles[0].tolerancePercent == 5 && stack.impedanceProfiles[0].solutions[0].widthTicks == 80000)
    }

    /// DF-1232: `pcb delete --object Component(n)` removes it and saves (`savesComponentRemovals` on, the default);
    /// a component mixed with a primitive refuses.
    @Test func pcbDeleteAComponentSaves() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc"), original = PcbPrimitiveFixture.board(headers: true, maskEntry: false)
        try original.write(to: file)
        let deleted = try run(["pcb", "delete", file.path, "--object", "Component(0)"])
        let saved = try Data(contentsOf: file)
        #expect(deleted.status == 0 && saved != original, "\(deleted.out)\(deleted.err)")
        let mixed = try run(["pcb", "delete", file.path, "--object", "Component(0)", "--object", "Track(0)"])
        #expect(mixed.status != 0 && mixed.err.contains("separately"))
        #expect(try run(["pcb", "delete", file.path, "--object", "Component(99)"]).status != 0)
    }

    /// P6: `pcb fields --object Dimension(n)` lists a dimension's read-only fields by record slot; `dump` names it by that slot.
    @Test func pcbFieldsListsADimension() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Dimensions.PcbDoc"), fixture = StackFixture()
        try fixture.data(fixture.boardText, dimensions: StackFixture.dimensions).write(to: file)
        struct Field: Decodable { var key, value: String; var editable: Bool; var reason: String? }
        struct Fields: Decodable { var object: String; var fields: [Field] }
        let listed = try decode(Fields.self, try run(["pcb", "fields", file.path, "--object", "Dimension(1)", "--json"]).out)
        #expect(listed.object == "Dimension(1)" && listed.fields.first { $0.key == "Measured" }?.value == "25.41MM")
        #expect(listed.fields.allSatisfy { !$0.editable } && listed.fields.first { $0.key == "Line width" }?.value == "10 mil")
        let text = try run(["pcb", "fields", file.path, "--object", "Dimension(0)"])
        #expect(text.status == 0 && text.out.contains("Kind: Radial Dimension (read-only: Swiftium does not decode this dimension kind)"))
        #expect(try run(["pcb", "fields", file.path, "--object", "Dimension(5)"]).status != 0)
        let dump = try run(["dump", file.path, "--kind", "dimensions", "--json"])
        #expect(dump.status == 0 && dump.out.contains("\"dimension:1\""))
    }

    /// P6: `pcb set --object Dimension(n) --set Units=Mils ...` saves the edited record (a copy with --output); a locked record refuses
    /// and leaves the file.
    @Test func pcbSetEditsADimension() throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Dimensions.PcbDoc"), copy = folder.appending(path: "Edited.PcbDoc"), fixture = StackFixture()
        let unlocked = StackFixture.dimensions[1].replacingOccurrences(of: "|DIMENSIONLOCKED=TRUE", with: "")
        let original = fixture.data(fixture.boardText, dimensions: [StackFixture.dimensions[0], unlocked, StackFixture.dimensions[1]])
        try original.write(to: file)
        let set = try run(["pcb", "set", file.path, "--object", "Dimension(1)", "--set", "Units=Mils", "--set", "Precision=1", "--set", "From X=10mil", "--output", copy.path])
        #expect(set.status == 0, "\(set.err)")
        let fields = try run(["pcb", "fields", copy.path, "--object", "Dimension(1)"]).out
        #expect(fields.contains("Measured: 1000.5MM") && fields.contains("Units: Mils") && fields.contains("From X: 10 mil"))
        let refused = try run(["pcb", "set", file.path, "--object", "Dimension(2)", "--set", "Units=Mils"])
        #expect(refused.status != 0 && refused.err.contains("Locked"))
        #expect(try Data(contentsOf: file) == original)
    }

    /// DF-1441: `pcb delete --object Dimension(n)` removes the record and saves (`savesDimensionRemovals` on, the default;
    /// the gate-off refusal is `PcbDimensionsTests.aRemovedDimensionSavesOnlyWithItsGate`: the CLI has no switch for it). Removing
    /// the undecoded Dimension(0) also drops its reader issue.
    @Test func pcbDeleteADimensionSaves() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Dimensions.PcbDoc"), fixture = StackFixture()
        let original = fixture.data(fixture.boardText, dimensions: StackFixture.dimensions)
        try original.write(to: file)
        let opened = try await PcbDocument(data: original).board
        #expect(opened.dimensionIssues.count == 1 && opened.dimensions.map(\.slot) == [1])
        let gone = try BoardDelta(removedDimensions: [0]).applied(to: opened.forked()).board
        #expect(gone.dimensionIssues.isEmpty && gone.dimensions.map(\.slot) == [1])
        #expect(try BoardDelta(removedDimensions: [1]).applied(to: opened.forked()).board.dimensionIssues.count == 1)
        let deleted = try run(["pcb", "delete", file.path, "--object", "Dimension(0)"])
        #expect(deleted.status == 0, "\(deleted.out)\(deleted.err)")
        let saved = try await PcbDocument(data: try Data(contentsOf: file)).board
        #expect(saved.dimensionRecords.count == 1 && saved.dimensions.count == 1 && saved.dimensionIssues.isEmpty)
        #expect(try run(["pcb", "delete", file.path, "--object", "Dimension(5)"]).status != 0)
    }

    /// Pour R2c: `pcb repour --all` on a copy of `simple` saves its pour rebuilt (new pieces appended); `pcb place` of a track along
    /// the pour's edge repours it before saving, and with `--no-repour` saves the stored pieces as they were.
    @Test(.timeLimit(.minutes(8))) func pcbRepourAndTheEditsAutomaticRepour() async throws {
        let simple = Corpus.root.appending(path: "fixtures/design/pluots_altium/pcbdoc/simple.PcbDoc")
        guard FileManager.default.fileExists(atPath: simple.path) else { try Test.cancel("simple.PcbDoc absent under SWIFTIUM_CORPUS") }
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let board = try await PcbDocument(contentsOf: simple).board, pour = try #require(Array(board.polygons.ids).first)
        func pieces(_ b: Board) -> [UInt32] { b.regions.ids.filter { b.regions[$0]?.header.polygon?.slot == pour.slot }.map(\.slot) }
        let stored = pieces(board)
        #expect(!stored.isEmpty)
        let repoured = folder.appending(path: "Repoured.PcbDoc")
        let all = try run(["pcb", "repour", simple.path, "--all", "--output", repoured.path, "--json"])
        #expect(all.status == 0 && all.out.contains("\"outcome\":\"poured\""), "\(all.out)\(all.err)")
        let after = pieces(try await PcbDocument(contentsOf: repoured).board)
        #expect(!after.isEmpty && Set(after).isDisjoint(with: stored), "poured: new pieces \(after), stored \(stored)")
        let polygon = try #require(board.polygons[pour]), ring = Array(board.shapeOutlines[polygon.outline])
        let layer = try #require(board.layers.ids.compactMap { board.layers[$0] }.first { $0.layer == polygon.layer }?.name)
        let at = ring.prefix(2).flatMap { ["--at", "\(Double($0.x) / 10_000)mil,\(Double($0.y) / 10_000)mil"] }
        for (flag, poured) in [([String](), true), (["--no-repour"], false)] {
            let copy = folder.appending(path: "Placed\(poured).PcbDoc")
            let placed = try run(["pcb", "place", simple.path, "--tool", "track", "--layer", layer, "--width", "6mil", "--output", copy.path] + at + flag)
            #expect(placed.status == 0, "\(placed.out)\(placed.err)")
            let saved = pieces(try await PcbDocument(contentsOf: copy).board)
            #expect(poured ? Set(saved).isDisjoint(with: stored) : saved == stored, "\(flag): \(saved)")
        }
        // A component moved onto the pour: DF-1254, the repour lands in the same version as the move and both save (new pieces).
        let moved = folder.appending(path: "Moved.PcbDoc")
        let set = try run(["pcb", "set", simple.path, "--object", "Component(1)", "--set", "X=\(Double(ring[0].x) / 10_000)mil",
                           "--set", "Y=\(Double(ring[0].y) / 10_000)mil", "--output", moved.path])
        #expect(set.status == 0 && !set.err.contains("Repour skipped"), "\(set.out)\(set.err)")
        let movedBoard = try await PcbDocument(contentsOf: moved).board
        #expect(Set(pieces(movedBoard)).isDisjoint(with: stored) && movedBoard.components[ComponentID(movedBoard.document, 1)!]?.x == ring[0].x, "\(pieces(movedBoard))")
    }
}
#endif
