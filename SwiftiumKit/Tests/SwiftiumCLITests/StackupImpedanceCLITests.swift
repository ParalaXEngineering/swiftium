#if os(macOS)
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class StackupImpedanceCLIMarker {}
@Suite struct StackupImpedanceCLITests {
    @Test func stackupReportsSavedResultsAndRuleLinksWithoutWriting() throws {
        let folder = Corpus.package.appending(path: ".build/q7a-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Impedance.PcbDoc")
        func props(_ text: String) -> [UInt8] {
            (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0]
        }
        let board = "|V9_STACK_LAYER0_NAME=Top|V9_STACK_LAYER0_LAYERID=16777217|V9_STACK_LAYER0_COPTHICK=1.4mil"
            + "|V9_IMPEDANCEPROFILE0_ID={ABC}|V9_IMPEDANCEPROFILE0_DISPLAY_NAME=S50|V9_IMPEDANCEPROFILE0_IMPEDANCE=50.000000"
            + "|V9_TRACEIMPEDANCE0_PROFILE_ID={ABC}|V9_TRACEIMPEDANCE0_LAYER_V7ID=16777217|V9_TRACEIMPEDANCE0_TRACE_WIDTH=11.7323mil|V9_TRACEIMPEDANCE0_CALC_IMPEDANCE=49.481280|V9_TRACEIMPEDANCE0_PROPAGATION_SPEED=0.154125"
        let rule = "|RULEKIND=Width|NAME=Width|IMPEDANCEPROFILEDRIVEN=TRUE|IMPEDANCEPROFILEID=abc|IMPEDANCEPROFILEVALUE=50.000000"
        let bytes = Data(TestCFB([("Board6/Data", props(board)), ("Rules6/Data", [0, 0] + props(rule))]).bytes)
        try bytes.write(to: file)
        let executable = Bundle(for: StackupImpedanceCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let json = try TestProcess.run(executable, ["stackup", file.path, "--json"])
        #expect(json.status == 0)
        let stack = try JSONDecoder().decode(PcbLayerStack.self, from: Data(json.out.utf8))
        let profile = try #require(stack.impedanceProfiles.first), solution = try #require(profile.solutions.first)
        #expect(profile.displayName == "S50" && profile.targetOhms == 50)
        #expect(solution.widthTicks == 117323 && solution.impedance == 49.481280 && solution.propagationSpeed == "0.154125")
        #expect(solution.z == nil && solution.delayPsPerInch == nil && solution.gapTicks == nil)
        #expect(stack.raw.isEmpty)
        let text = try TestProcess.run(executable, ["stackup", file.path])
        #expect(text.status == 0)
        #expect(text.out.contains("impedance profile S50") && text.out.contains("solution 0\tTop"))
        #expect(text.out.contains("49.48128 ohm") && text.out.contains("gap —") && text.out.contains("delay — ps/in"))
        let rulesJSON = try TestProcess.run(executable, ["rules", file.path, "--json"])
        #expect(rulesJSON.status == 0)
        let rules = try JSONDecoder().decode(PcbRules.self, from: Data(rulesJSON.out.utf8))
        #expect(rules.rules.first?.impedanceProfileDisplayName == "S50" && rules.rules.first?.impedanceProfileDriven == true)
        // The profile drives the Width rule (ID compared without braces and case); no tolerance saved: no pass mark.
        struct Estimate: Decodable { var profile: String; var tolerance: Double?; var pass, altiumPass: String; var drivenRules: [String] }
        let impedance = try TestProcess.run(executable, ["impedance", file.path, "--json"])
        #expect(impedance.status == 0, "\(impedance.err)")
        let estimates = try JSONDecoder().decode([Estimate].self, from: Data(impedance.out.utf8))
        #expect(estimates.map(\.drivenRules) == [["Width"]] && estimates.first?.tolerance == nil)
        #expect(estimates.first?.pass == "unknown" && estimates.first?.altiumPass == "unknown")
        let impedanceText = try TestProcess.run(executable, ["impedance", file.path])
        #expect(impedanceText.out.contains("Swiftium unknown\tsaved unknown\tdrives Width"))
        #expect(try Data(contentsOf: file) == bytes)
    }

    /// `stackup drills` and `stackup layers` (PE8, PE5 facts) on the generated primitive board: two Top-Bottom vias of one type
    /// on the Top - Bottom drill pair; Top and Bottom mirror, the prepreg and core below and above Mid-Layer 1 do not.
    @Test func stackupDrillsAndLayersReadTheBoardsFacts() throws {
        let folder = Corpus.package.appending(path: ".build/stackup-facts-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Facts.PcbDoc"), bytes = PcbPrimitiveFixture.board(stack: true)
        try bytes.write(to: file)
        let executable = Bundle(for: StackupImpedanceCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        struct ViaType: Decodable {
            var kind, startName, endName: String; var holeTicks, diameterTicks: Int64; var count: Int; var drawn, uncovered: Bool
            var nets: [String: Int]; var pair: Int?; var aspectRatio: Double?; var planeClearance: String?
        }
        struct Pair: Decodable { var saved: String; var low, high: UInt32?; var types: Int }
        struct Drills: Decodable { var types: [ViaType]; var pairs: [Pair]; var backDrill: [String] }
        let json = try TestProcess.run(executable, ["stackup", "drills", file.path, "--json"])
        #expect(json.status == 0, "\(json.err)")
        let drills = try JSONDecoder().decode(Drills.self, from: Data(json.out.utf8))
        let through = try #require(drills.types.first)
        #expect(drills.types.count == 1 && through.kind == "Through" && through.startName == "Top Layer" && through.endName == "Bottom Layer")
        #expect(through.holeTicks == 250_000 && through.diameterTicks == 500_000 && through.count == 2 && through.nets == ["GND": 1, "": 1])
        #expect(through.drawn && !through.uncovered && through.pair == 0 && through.planeClearance == nil && drills.backDrill.isEmpty)
        // Top 1.4 + prepreg 10 + Mid-Layer 1 1.4 + core 20 + Bottom 1.4 mil over a 25 mil hole.
        #expect(abs((through.aspectRatio ?? 0) - 342_000.0 / 250_000) < 1e-9)
        #expect(drills.pairs.map(\.saved) == ["TOP - BOTTOM", "TOP - MID1"] && drills.pairs.map(\.types) == [1, 0])
        #expect(drills.pairs.map(\.low) == [0x0100_0001, 0x0100_0001] && drills.pairs.map(\.high) == [0x0100_FFFF, 0x0100_0002])
        let text = try TestProcess.run(executable, ["stackup", "drills", file.path])
        #expect(text.status == 0 && text.out.contains("Through\tTop Layer - Bottom Layer\thole 25.0000 mil\tpad 50.0000 mil\t2 vias\tno net 1, GND 1\tdrill pair TOP - BOTTOM"))
        #expect(text.out.contains("drill pair TOP - MID1\tTop Layer - Mid-Layer 1\t0 via types"))

        struct Row: Decodable {
            var name, kind: String; var mirror, tracks: Int?; var routedPairs: [String]?
            var copperAbove, copperBelow, planeAbove, planeBelow, dielectricAbove, dielectricBelow: String?; var profiles: [String]?
        }
        struct Asymmetry: Decodable { var upper, lower, difference: String }
        struct Layers: Decodable { var rows: [Row]; var asymmetry: Asymmetry?; var pairs, unresolvedPairs: Int; var partial: Bool }
        let layersJSON = try TestProcess.run(executable, ["stackup", "layers", file.path, "--json"])
        #expect(layersJSON.status == 0, "\(layersJSON.err)")
        let layers = try JSONDecoder().decode(Layers.self, from: Data(layersJSON.out.utf8))
        #expect(layers.rows.map(\.name) == ["Top Layer", "Prepreg", "Mid-Layer 1", "Core", "Bottom Layer"])
        #expect(layers.rows.map(\.mirror) == [5, nil, 3, nil, 1])
        #expect(layers.rows.map(\.tracks) == [8, nil, 0, nil, 0] && layers.rows[0].routedPairs == [] && layers.rows[1].routedPairs == nil)
        #expect(layers.asymmetry?.upper == "Prepreg" && layers.asymmetry?.lower == "Core" && layers.asymmetry?.difference == "type")
        #expect(layers.pairs == 0 && layers.unresolvedPairs == 0 && !layers.partial)
        // Neighbours (copper around a dielectric, reference planes of a signal layer) and the profiles using a copper row.
        #expect(layers.rows.map(\.copperAbove) == [nil, "Top Layer", "Top Layer", "Mid-Layer 1", "Mid-Layer 1"])
        #expect(layers.rows.map(\.copperBelow) == ["Mid-Layer 1", "Mid-Layer 1", "Bottom Layer", "Bottom Layer", nil])
        #expect(layers.rows.map(\.planeAbove) == [nil, nil, nil, nil, nil] && layers.rows.map(\.planeBelow) == [nil, nil, nil, nil, nil])
        #expect(layers.rows.map(\.profiles) == [[], nil, [], nil, []])
        // A copper row's dielectrics (the rows directly above and below that are not copper); none on a dielectric row.
        #expect(layers.rows.map(\.dielectricAbove) == [nil, nil, "Prepreg", nil, "Core"])
        #expect(layers.rows.map(\.dielectricBelow) == ["Prepreg", nil, "Core", nil, nil])
        let layersText = try TestProcess.run(executable, ["stackup", "layers", file.path])
        #expect(layersText.out.contains("1\tTop Layer\tSignal\tmirror 5\t8 tracks\tpairs —\tcopper — / Mid-Layer 1\tdielectrics — / Prepreg\tplanes — / —\tprofiles —"))
        #expect(layersText.out.contains("2\tPrepreg\tPrepreg\tno mirror\t\t\tcopper Top Layer / Mid-Layer 1\t\t"))
        #expect(layersText.out.contains("not symmetric: Prepreg and Core differ in type") && layersText.out.contains("0 differential pairs"))
        #expect(try Data(contentsOf: file) == bytes)
    }

    /// A solvable stack (the generated four-layer board, S50 and D100 on Top): Swiftium's own `pass` is `pass` when the target
    /// equals its estimate and `fail` when the target is twice that, in `impedance` JSON and text.
    @Test func impedanceReportsSwiftiumPassAndFailOnASolvableStack() throws {
        let folder = Corpus.package.appending(path: ".build/impedance-swiftium-pass-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func props(_ text: String) -> [UInt8] {
            (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0]
        }
        let executable = Bundle(for: StackupImpedanceCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        struct Estimate: Decodable { var profile, layer: String; var target, impedance: Double?; var pass: String }
        func estimates(_ board: String, _ name: String) throws -> [Estimate] {
            let file = folder.appending(path: name)
            try Data(TestCFB([("Board6/Data", props(board))]).bytes).write(to: file)
            let run = try TestProcess.run(executable, ["impedance", file.path, "--json"])
            #expect(run.status == 0, "\(run.err)")
            return try JSONDecoder().decode([Estimate].self, from: Data(run.out.utf8))
        }
        let base = try estimates(PcbEditFixture.boardText, "Base.PcbDoc")
        let s50 = try #require(base.first { $0.profile == "S50" && $0.layer == "Top Layer" }?.impedance)
        let d100 = try #require(base.first { $0.profile == "D100" }?.impedance)
        let board = PcbEditFixture.boardText
            .replacingOccurrences(of: "V9_IMPEDANCEPROFILE0_IMPEDANCE=50.000000", with: "V9_IMPEDANCEPROFILE0_IMPEDANCE=\(s50)")
            .replacingOccurrences(of: "V9_IMPEDANCEPROFILE1_IMPEDANCE=100.000000", with: "V9_IMPEDANCEPROFILE1_IMPEDANCE=\(d100 * 2)")
        let solved = try estimates(board, "Solved.PcbDoc")
        #expect(solved.first { $0.profile == "S50" && $0.layer == "Top Layer" }?.pass == "pass")
        #expect(solved.first { $0.profile == "D100" }?.pass == "fail")
    }

    /// Saved tolerance and error: Altium's pass mark is `pass` within it and `fail` beyond it, in `impedance` text and JSON; the
    /// profiles also show on the layer they sit on in `stackup layers`.
    @Test func impedanceReportsPassAndFailAgainstSavedTolerance() throws {
        let folder = Corpus.package.appending(path: ".build/impedance-pass-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "PassFail.PcbDoc")
        func props(_ text: String) -> [UInt8] {
            (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0]
        }
        func profile(_ row: Int, _ id: String, _ name: String, error: String) -> String {
            "|V9_IMPEDANCEPROFILE\(row)_ID=\(id)|V9_IMPEDANCEPROFILE\(row)_DISPLAY_NAME=\(name)|V9_IMPEDANCEPROFILE\(row)_IMPEDANCE=50.000000"
                + "|V9_IMPEDANCEPROFILE\(row)_IMPEDANCE_TOLERANCE=5.000000"
                + "|V9_TRACEIMPEDANCE\(row)_PROFILE_ID=\(id)|V9_TRACEIMPEDANCE\(row)_LAYER_V7ID=16777217|V9_TRACEIMPEDANCE\(row)_TRACE_WIDTH=11.7323mil"
                + "|V9_TRACEIMPEDANCE\(row)_CALC_IMPEDANCE=50.000000|V9_TRACEIMPEDANCE\(row)_IMPEDANCE_ERR=\(error)"
        }
        let board = "|V9_STACK_LAYER0_NAME=Top|V9_STACK_LAYER0_LAYERID=16777217|V9_STACK_LAYER0_COPTHICK=1.4mil"
            + profile(0, "{AAA}", "Within", error: "2.000000") + profile(1, "{BBB}", "Beyond", error: "-8.000000")
        let bytes = Data(TestCFB([("Board6/Data", props(board))]).bytes)
        try bytes.write(to: file)
        let executable = Bundle(for: StackupImpedanceCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        struct Estimate: Decodable { var profile: String; var tolerance: Double?; var altiumPass: String }
        let json = try TestProcess.run(executable, ["impedance", file.path, "--json"])
        #expect(json.status == 0, "\(json.err)")
        let estimates = try JSONDecoder().decode([Estimate].self, from: Data(json.out.utf8))
        #expect(estimates.map(\.profile) == ["Within", "Beyond"] && estimates.map(\.tolerance) == [5, 5] && estimates.map(\.altiumPass) == ["pass", "fail"])
        let text = try TestProcess.run(executable, ["impedance", file.path])
        #expect(text.out.contains("±5 %\tSwiftium unknown\tsaved pass") && text.out.contains("±5 %\tSwiftium unknown\tsaved fail"))
        struct Row: Decodable { var name: String; var profiles: [String]? }
        struct Layers: Decodable { var rows: [Row] }
        let layers = try TestProcess.run(executable, ["stackup", "layers", file.path, "--json"])
        #expect(layers.status == 0, "\(layers.err)")
        #expect(try JSONDecoder().decode(Layers.self, from: Data(layers.out.utf8)).rows.first?.profiles == ["Within", "Beyond"])
        #expect(try Data(contentsOf: file) == bytes)
    }

    /// `stackup edit` on the 4-layer starter: each flag changes its saved keys and no other field (the file compared field by
    /// field); `--out` leaves the source byte for byte and refuses an existing file; unknown layers, profiles and values are
    /// refused with nothing written; the saved value writes nothing; an in-place edit reads back in `stackup read`.
    @Test func stackupEditChangesOnlyTheEditedKeys() throws {
        let folder = Corpus.package.appending(path: ".build/stackup-edit-cli/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: StackupImpedanceCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        #expect(try run(["stackup", "starter", folder.path]).status == 0)
        let source = folder.appending(path: "4-layer.stackup"), out = folder.appending(path: "Edited.stackup"), original = try Data(contentsOf: source)
        func fields(_ url: URL) throws -> [String] { String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "|").map(String.init) }
        let edit = try run(["stackup", "edit", source.path, "--layer-name", "GND=Ground", "--thickness", "Dielectric 1=0.25mm", "--dk", "Dielectric 2=4.6",
                            "--df", "Dielectric 3=0.015", "--profile", "S50", "--tolerance", "8", "--target", "55", "--out", out.path, "--json"])
        #expect(edit.status == 0, "\(edit.out)")
        let report = try #require(JSONSerialization.jsonObject(with: Data(edit.out.utf8)) as? [String: Any])
        #expect(report["saved"] as? String == out.path && (report["edits"] as? [String])?.count == 6)
        #expect(try Data(contentsOf: source) == original)
        // Dielectric 1 and 3 hold every line's geometry: every line's solver results go, every other field stays.
        func isResult(_ f: String) -> Bool { f.contains("IMPEDANCEERROR=") || f.contains("_ELECTRICPARAMS_") }
        let before = try fields(source).filter { !isResult($0) }, after = try fields(out)
        #expect(before.count == after.count && !after.contains(where: isResult))
        #expect(zip(before, after).filter { $0 != $1 }.map(\.1) == [
            "LAYER_V8_3DIELHEIGHT=9.8425mil", "LAYER_V8_3$LSM$Thickness=9.8425mil", "LAYER_V8_4NAME=Ground",
            "LAYER_V8_4_{00000004-5354-4B50-8000-00000000000F}NAME=Ground", "LAYER_V8_5DIELCONST=4.6", "LAYER_V8_5$LSM$DielectricConstant=4.6",
            "LAYER_V8_7$LSM$LossTangent=0.015", "IMPEDANCEPROFILE_V8_0NAME=S55", "IMPEDANCEPROFILE_V8_0IMPEDANCE=55ohm", "IMPEDANCEPROFILE_V8_0TOLERANCE=8%"])

        // Refusals exit 1 and write nothing: an existing --out, an unknown layer or profile, a refused value, no edit.
        let edited = try Data(contentsOf: out), fresh = folder.appending(path: "Fresh.stackup")
        #expect(try run(["stackup", "edit", source.path, "--dk", "Dielectric 2=4.7", "--out", out.path]).status == 1)
        #expect(try Data(contentsOf: out) == edited)
        for refused in [["--dk", "Nope=4.7"], ["--profile", "Nope", "--target", "60"], ["--dk", "Dielectric 2=4.7", "--df", "Dielectric 1=2"],
                        ["--target", "60"], ["--dk", "Dielectric 2"], ["--dk", "Dielectric 2=4.7", "--output", fresh.path], []] {
            #expect(try run(["stackup", "edit", source.path] + refused + ["--out", fresh.path]).status == 1, "\(refused)")
            #expect(!FileManager.default.fileExists(atPath: fresh.path))
        }
        #expect(try Data(contentsOf: source) == original)
        let same = try run(["stackup", "edit", source.path, "--dk", "Dielectric 2=4.5"])
        #expect(same.status == 0 && same.out.contains("unchanged"), "\(same.out)")
        #expect(try Data(contentsOf: source) == original)

        #expect(try run(["stackup", "edit", source.path, "--dk", "Dielectric 2=4.7", "--layer-name", "PWR=Power"]).status == 0)
        let read = try run(["stackup", "read", source.path])
        #expect(read.status == 0 && read.out.contains("\tPower\tSignal\t") && read.out.contains("\tDielectric 2\tCore\tFR-4\t43.3071 mil (1.1000 mm)\t4.7\n"), "\(read.out)")

        // A named plane below GND, then removed: the file reads 5 and then 4 copper layers again, byte for byte without the
        // solver results the added layer made stale.
        let four = Data(String(decoding: try Data(contentsOf: source), as: UTF8.self).split(separator: "|", omittingEmptySubsequences: false)
            .filter { !isResult(String($0)) }.joined(separator: "|").utf8)
        #expect(try run(["stackup", "edit", source.path, "--add-layer", "Ground:below:plane=Inner GND"]).status == 1)
        #expect(try run(["stackup", "edit", source.path, "--add-layer", "GND:below:plane=Inner GND"]).status == 0)
        #expect(try run(["stackup", "read", source.path]).out.contains("\tInner GND\tPlane\t"))
        #expect(try run(["stackup", "edit", source.path, "--remove-layer", "Inner GND"]).status == 0)
        #expect(try Data(contentsOf: source) == four)
        // Move Down then Move Up: the two copper rows swap and back, byte for byte.
        #expect(try run(["stackup", "edit", source.path, "--move-layer", "GND=down"]).status == 0)
        #expect(try Data(contentsOf: source) != four)
        #expect(try run(["stackup", "edit", source.path, "--move-layer", "GND=up"]).status == 0)
        #expect(try Data(contentsOf: source) == four)
        #expect(try run(["stackup", "edit", source.path, "--move-layer", "GND=sideways"]).status == 1)
    }

    /// U7 `impedance add` / `impedance remove` on the 4-layer starter `.stackup` and a board generated from it: the profile
    /// is added with Swiftium's width, removing it gives the file's bytes back; refusals write nothing.
    @Test func impedanceAddAndRemoveProfiles() throws {
        let folder = Corpus.package.appending(path: ".build/u7-cli/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: StackupImpedanceCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        #expect(try run(["stackup", "starter", folder.path]).status == 0)
        let source = folder.appending(path: "4-layer.stackup"), original = try Data(contentsOf: source)
        let add = try run(["impedance", "add", source.path, "--target", "60", "--layer", "Top Layer", "--json"])
        #expect(add.status == 0, "\(add.out)")
        let report = try #require(JSONSerialization.jsonObject(with: Data(add.out.utf8)) as? [String: Any])
        #expect(report["profiles"] as? [String] == ["S50", "D90", "S60"])
        #expect(String(decoding: try Data(contentsOf: source), as: UTF8.self).contains("TLTYPENAME=Coated Microstrip|TRACEIMPEDANCE_V8_4HASPLATING=False"))
        #expect(try run(["impedance", "add", source.path, "--target", "50", "--layer", "Top Layer:GND:"]).status == 1)  // GND is below Top
        #expect(try run(["impedance", "remove", source.path, "--profile", "S60"]).status == 0)
        #expect(try Data(contentsOf: source) == original)

        let board = folder.appending(path: "Board.PcbDoc")
        #expect(try run(["board", "generate", board.path, "--width", "50", "--height", "40", "--starter", "4-layer"]).status == 0)
        let pair = try run(["impedance", "add", board.path, "--target", "100", "--differential", "--gap", "0.15mm", "--layer", "Top Layer", "--layer", "Bottom Layer"])
        #expect(pair.status == 0, "\(pair.out)")
        #expect(try run(["impedance", board.path]).out.contains("D100"))
        #expect(try run(["impedance", "remove", board.path, "--profile", "D100"]).status == 0)
        #expect(try !run(["impedance", board.path]).out.contains("D100"))
    }
}
#endif
