#if os(macOS)
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

private final class ComponentProbeCLIMarker {}
@Suite struct ComponentProbeCLITests {
    private func run(_ arguments: [String]) throws -> TestProcess.Result {
        let executable = Bundle(for: ComponentProbeCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        return try TestProcess.run(executable, arguments)
    }

    @Test func directAndBomSelectionJSONAndRendering() async throws {
        let folder = Corpus.package.appending(path: ".build/component-probe-tests/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "P.PrjPcb"), bom = folder.appending(path: "B.BomDoc")
        let comment = String(repeating: "Long variant comment ", count: 10)
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n[ProjectVariant1]\nDescription=Lite\nVariationCount=0\nParamVariationCount=1\nParamVariation1=ParameterName=Comment|VariantValue=\(comment)\nParamDesignator1=U2\n".utf8).write(to: project)
        try Data("|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=L.SchLib\\CAP\n".utf8).write(to: bom)
        for (file, unit) in [("A.SchDoc", 1), ("B.SchDoc", 2)] {
            var records = ["|RECORD=31", "|RECORD=1|UNIQUEID=UNIT000\(unit)|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=DUAL|PARTCOUNT=3|CURRENTPARTID=\(unit)",
                           "|RECORD=34|OWNERINDEX=1|TEXT=U2", "|RECORD=2|OWNERINDEX=1|OWNERPARTID=\(unit)|LOCATION.X=100|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=\(unit)|NAME=IO"]
            if unit == 1 {
                records += ["|RECORD=1|UNIQUEID=PART0012|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=CAP", "|RECORD=34|OWNERINDEX=4|TEXT=C12"]
            }
            records.append("|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=R|LOCATION.X=100|LOCATION.Y=100|ISHIDDEN=F")
            try schematicFixture(records).write(to: folder.appending(path: file))
        }
        struct Output: Decodable { var probe: NetProbe; var timings: [String: Double]? }
        let direct = try run(["probe", project.path, "--part", "C12", "--part", "U2", "--variant", "Lite", "--json"])
        try #require(direct.status == 0, "\(direct.err)")
        let value = try JSONDecoder().decode(Output.self, from: Data(direct.out.utf8))
        #expect(value.probe.comments == [comment.trimmingCharacters(in: .whitespaces)])
        #expect(value.probe.footprints.isEmpty)
        #expect(value.probe.components == ["C12", "U2"] && value.probe.sheets == 2 && value.probe.pins == 2)
        let session = try await ProjectSession.open(project)
        do {
            for tile in value.probe.tiles {
                let scene = try await session.scene(for: tile, variant: "Lite").scene
                let text = try #require(scene.objects.first { if case .text(let text) = $0.geometry { return text.text == comment.trimmingCharacters(in: .whitespaces) }; return false })
                for point in text.geometry.boundsCorners(textAdvance: 0.62) {
                    #expect(Double(tile.bounds.minX) <= point.x && Double(tile.bounds.maxX) >= point.x
                            && Double(tile.bounds.minY) <= point.y && Double(tile.bounds.maxY) >= point.y)
                }
            }
            await session.close()
        } catch { await session.close(); throw error }
        let tableRun = try run(["bom", bom.path, "--project", project.path, "--json"])
        try #require(tableRun.status == 0, "\(tableRun.err)")
        let table = try JSONDecoder().decode(BomTable.self, from: Data(tableRun.out.utf8))
        let live = try #require(table.lines.first { $0.derived })
        let stored = try #require(table.lines.first { !$0.derived })
        for line in [stored, live] {
            let result = try run(["probe", project.path, "--bom", bom.path, "--line", String(line.number), "--json"])
            try #require(result.status == 0, "\(result.err)")
            #expect(try JSONDecoder().decode(Output.self, from: Data(result.out.utf8)).probe.components == line.designators)
        }
        let render = folder.appending(path: "tiles")
        let combined = try run(["probe", project.path, "--part", "C12", "--bom", bom.path, "--line", String(live.number), "--line", String(stored.number), "--render", render.path, "--time", "--json"])
        try #require(combined.status == 0, "\(combined.err)")
        let timed = try JSONDecoder().decode(Output.self, from: Data(combined.out.utf8))
        #expect(timed.probe.components == ["C12", "U2"] && timed.timings?["probeMS"] != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: render.path).count == 2)
        for flags in [["--part"], ["--line", "1"], ["--bom", bom.path], ["--bom", bom.path, "--line", "999"],
                      ["--part", "missing"], ["--part", "U2", "--net", "GND"], ["--line", "x"]] {
            #expect(try run(["probe", project.path] + flags).status != 0)
        }
        let net = try run(["probe", project.path, "--net", "NetU2_1", "--json"])
        #expect(net.status == 0, "\(net.err)")
        #expect(try JSONDecoder().decode(Output.self, from: Data(net.out.utf8)).probe.components.isEmpty)
    }

    @Test func pcbOnlyPartCanJoinBomSelection() throws {
        let folder = Corpus.package.appending(path: ".build/component-probe-tests/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "P.PrjPcb"), bom = folder.appending(path: "P.BomDoc")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.PcbDoc\n".utf8).write(to: project)
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=R",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1"]).write(to: folder.appending(path: "A.SchDoc"))
        try Data("|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R|LINENUMBER=1\n|RECORD=CatalogItem|UNIQUEID=L.PcbLib\\Mount|LINENUMBER=2\n".utf8).write(to: bom)
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
        let board = Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top Layer")),
            ("Components6/Data", props("|LAYER=TOP|SOURCEDESIGNATOR=MH1|PATTERN=Mount|SOURCEFOOTPRINTLIBRARY=L.PcbLib")
                + props("|LAYER=TOP|SOURCEDESIGNATOR=R1|PATTERN=R|SOURCECOMPONENTLIBRARY=L.SchLib|SOURCELIBREFERENCE=R")),
            ("PrimitiveParameters/Data", props("|ID=Component#0|COUNT=1") + props("|NAME=Comment|VALUE=Mounting hole"))]).bytes)
        let file = folder.appending(path: "B.PcbDoc")
        try board.write(to: file)
        struct Output: Decodable { var probe: NetProbe }
        let direct = try run(["probe", project.path, "--part", "MH1", "--json"])
        try #require(direct.status == 0, "\(direct.err)")
        let value = try JSONDecoder().decode(Output.self, from: Data(direct.out.utf8))
        #expect(value.probe.components == ["MH1"] && value.probe.sheets == 0)
        #expect(value.probe.comments == ["Mounting hole"] && value.probe.footprints == ["Mount"])
        let pcbLine = try run(["probe", project.path, "--bom", bom.path, "--line", "2", "--json"])
        try #require(pcbLine.status == 0, "\(pcbLine.err)")
        #expect(try JSONDecoder().decode(Output.self, from: Data(pcbLine.out.utf8)).probe.components == ["MH1"])
        let combined = try run(["probe", project.path, "--bom", bom.path, "--line", "1", "--line", "2", "--json"])
        try #require(combined.status == 0, "\(combined.err)")
        #expect(try JSONDecoder().decode(Output.self, from: Data(combined.out.utf8)).probe.components == ["MH1", "R1"])
        let selection = try run(["bom", bom.path, "--project", project.path, "--select", "1,2", "--json"])
        try #require(selection.status == 0, "\(selection.err)")
        let targets = try JSONDecoder().decode(BomTable.DesignSelection.self, from: Data(selection.out.utf8))
        #expect(targets.components.map(\.designator) == ["R1", "MH1"] && targets.sheets.count == 1)
        let plain = try run(["probe", project.path, "--part", "MH1"])
        #expect(plain.status == 0 && plain.out.contains("comments: Mounting hole") && plain.out.contains("footprints: Mount"))
        #expect(try Data(contentsOf: file) == board)
    }

    @Test func openRexComponentProbeTiming() async throws {
        let file = Corpus.refs.appending(path: "imx6rex_openrex_v1i1/source/OpenRex_V1I1.PrjPcb")
        guard FileManager.default.fileExists(atPath: file.path) else { try Test.cancel("Optional OpenRex V1I1 absent under SWIFTIUM_REFS") }
        let project = try await ProjectSession.open(file)
        do {
            let compiled = try await project.compiled()
            let references = Array(Set(compiled.components.map(\.reference))).sorted(by: CompiledProject.natural)
            let start = ContinuousClock.now
            let probe = try #require(compiled.probe(parts: Array(references.prefix(6))))
            print(String(format: "OpenRex component probe: %.2f ms, %d components, %d tiles", CompiledProject.ms(since: start), probe.components.count, probe.tiles.count))
            #expect(probe.sheets > 0 && probe.layers > 0)
            await project.close()
        } catch { await project.close(); throw error }
    }
}
#endif
