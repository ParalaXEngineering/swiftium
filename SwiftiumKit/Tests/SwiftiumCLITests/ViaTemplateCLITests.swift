#if os(macOS)
import Foundation
import SwiftiumTestSupport
import Testing

private final class ViaTemplateCLIMarker {}
@Suite struct ViaTemplateCLITests {
    @Test func addListSetDefaultRemoveAndRefusals() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ViaTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let t = folder.appending(path: "T.PrjTpl").path
        #expect(try run(["template", "starter", t]).status == 0)
        #expect(try run(["template", "stackup", t, "add", "--starter", "4-layer", "--name", "Four"]).status == 0)
        #expect(try run(["template", "vias", t, "list", "--json"]) == (0, "{\"issues\":[],\"pads\":[],\"stackupErrors\":{},\"vias\":[]}\n"))
        #expect(try run(["template", "vias", t, "add", "--name", "Through", "--drill", "0.3", "--pad", "0.6", "--tenting", "both", "--remove-unused"]).status == 0)
        #expect(try run(["template", "vias", t, "add", "--drill", "0.2", "--pad", "0.45", "--middle-pad", "0.4", "--bottom-pad", "0.5", "--ipc", "VII", "--in-pad", "--description", "BGA"]).status == 0)
        func list() throws -> [String: Any] {
            let out = try run(["template", "vias", t, "list", "--json"])
            try #require(out.status == 0, "\(out.out)")
            return try #require(JSONSerialization.jsonObject(with: Data(out.out.utf8)) as? [String: Any])
        }
        func vias() throws -> [[String: Any]] { try #require(list()["vias"] as? [[String: Any]]) }
        let report = try list(), rows = try vias()
        #expect(report["path"] as? String == "Vias/Vias.PvLib" && report["maxAspectRatio"] as? Double == 10)
        #expect(rows.map { $0["group"] as? String } == ["through", "inPad"])
        let through = try #require(rows.first?["via"] as? [String: Any]), status = try #require((rows.first?["stackups"] as? [String: Any])?["Stackups/Four.stackup"] as? [String: Any])
        #expect(through["tenting"] as? String == "both" && through["removeUnusedPads"] as? Bool == true && through["dynamicName"] as? Bool == false)
        #expect(status["status"] as? String == "ok" && status["ratio"] as? Double == 5.35 && status["copperLayers"] as? Int == 4)
        let tmb = try #require(rows.last?["via"] as? [String: Any])
        #expect(tmb["name"] as? String == "v45h20z40x50" && tmb["ipc4761"] as? String == "VII" && tmb["description"] as? String == "BGA" && tmb["middlePad"] as? Double == 0.4)
        let text = try run(["template", "vias", t, "list"])
        #expect(text.status == 0 && text.out.hasPrefix("Through\tthrough\t0.3/0.6 mm\ttenting both\tIPC-4761 none\tincluded\n\tStackups/Four.stackup\tok\t5.35:1\n"), "\(text.out)")

        #expect(try run(["template", "vias", t, "set", "v45h20z40x50", "--rename", "Micro", "--not-in-pad", "--middle-pad", "none", "--pad", "0.3"]).status == 0)
        #expect(try vias().map { ($0["via"] as? [String: Any])?["name"] as? String } == ["Through", "Micro"])
        let micro = try #require(vias().last?["via"] as? [String: Any])
        #expect(micro["inPad"] as? Bool == false && micro["pad"] as? Double == 0.3 && micro["ipc4761"] as? String == "VII" && micro["middlePad"] == nil)
        #expect(try run(["template", "vias", t, "set", "Micro", "--rename", "dynamic"]).status == 0)
        #expect(try vias().last.flatMap { ($0["via"] as? [String: Any])?["name"] as? String } == "v30h20")
        #expect(try run(["template", "vias", t, "default", "v30h20"]).status == 0)
        #expect(try vias().map { ($0["via"] as? [String: Any])?["default"] as? Bool } == [false, true])
        #expect(try run(["template", "vias", t, "exclude", "v30h20"]).status == 0)
        #expect(try run(["template", "vias", t, "default", "v30h20"]).status == 1)
        #expect(try run(["template", "vias", t, "include", "v30h20"]).status == 0)
        #expect(try run(["template", "vias", t, "default", "none"]).status == 0)
        #expect(try run(["template", "vias", t, "remove", "v30h20"]).status == 0)
        #expect(try vias().count == 1)
        #expect(try run(["template", "vias", t, "convert"]) == (0, "nothing to convert\n"))

        // Refusals exit 1 and change nothing.
        let saved = try Data(contentsOf: URL(filePath: t).appending(path: "Vias/Vias.PvLib"))
        for refused in [["add", "--name", "through", "--drill", "0.2", "--pad", "0.4"], ["add", "--name", "X", "--drill", "0.3", "--pad", "0.3"],
                        ["set", "Missing", "--drill", "0.2"], ["remove", "Missing"], ["set", "Through", "--pad", "0.1"]] {
            #expect(try run(["template", "vias", t] + refused).status == 1, "\(refused)")
        }
        #expect(try Data(contentsOf: URL(filePath: t).appending(path: "Vias/Vias.PvLib")) == saved)
        // Malformed usage exits 64.
        for malformed in [["add", "--name", "X", "--drill"], ["add", "--name", "X", "--drill", "0.3"], ["add", "--name", "X", "--drill", "abc", "--pad", "0.6"],
                          ["add", "--name", "X", "--drill", "0.3", "--pad", "0.6", "--tenting", "half"], ["set", "Through", "--in-pad", "--not-in-pad"],
                          ["add", "--drill", "0.3", "--pad", "0.6", "--ipc", "IX"], ["add", "--drill", "0.3", "--pad", "0.6", "--middle-pad", "0.5"],
                          ["set", "Through", "--to", "2"], ["remove"], ["frobnicate"], ["list", "extra"], ["convert", "extra"]] {
            #expect(try run(["template", "vias", t] + malformed).status == 64, "\(malformed)")
        }
        #expect(try Data(contentsOf: URL(filePath: t).appending(path: "Vias/Vias.PvLib")) == saved)
    }
}
#endif
