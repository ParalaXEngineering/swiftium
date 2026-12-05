#if os(macOS)
import Foundation
import SwiftiumBench
import SwiftiumTestSupport
import Testing

private final class BundleMarker {}

/// The `swiftium` binary next to this test bundle in the build products directory.
private let binary = Bundle(for: BundleMarker.self).bundleURL
    .deletingLastPathComponent().appending(path: "swiftium")

private typealias Run = TestProcess.Result

private func swiftium(_ arguments: String...) throws -> Run { try swiftium(arguments) }

private func swiftium(_ arguments: [String]) throws -> Run {
    try TestProcess.run(binary, arguments)
}

@Test(arguments: [false, true])
func cliCaptureDrainsStderrWhileStdoutIsOpenAndBoundsWaiting(mergeStandardError: Bool) throws {
    let python = URL(filePath: "/usr/bin/python3")
    // A hang guard, not a speed bound: python's cold start stalled past 5 s under a load average of 130.
    let result = try TestProcess.run(python, ["-B", "-c",
        "import sys; sys.stderr.write('e' * 1048576); sys.stderr.flush(); sys.stdout.write('done')"], timeout: 60,
        mergeStandardError: mergeStandardError)
    #expect(result.status == 0)
    // Apple's Python launcher can prefix a sandbox warning before the child's stderr.
    if mergeStandardError {
        #expect(result.out.hasSuffix(String(repeating: "e", count: 1048576) + "done") && result.err.isEmpty)
    } else {
        #expect(result.out == "done" && result.err.hasSuffix(String(repeating: "e", count: 1048576)))
    }
    #expect(throws: TestProcess.Timeout.self) {
        try TestProcess.run(python, ["-B", "-c", "import time; time.sleep(60)"], timeout: 0.2,
            mergeStandardError: mergeStandardError)
    }
}

@Test func cliSubprocessesUseBoundedSharedCapture() throws {
    let folder = Corpus.package.appending(path: "Tests")
    let files = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        .compactMap { $0 as? URL }
        .filter { $0.pathExtension == "swift" }
    #expect(!files.isEmpty)
    for file in files {
        let source = try String(contentsOf: file, encoding: .utf8)
        #expect(source.range(of: #"\bProcess\s*\("#, options: .regularExpression) == nil,
            "\(file.lastPathComponent) must use TestProcess.run for bounded concurrent capture")
    }
}

private func json(_ run: Run) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(run.out.utf8)) as? [String: Any])
}

/// The kinds `swiftium dump` takes (PcbDumpQuery.kinds; this target runs the binary only).
private enum PcbDumpKinds {
    static let all = [
        "tracks", "arcs", "pads", "vias", "fills", "regions", "shapeBasedRegions", "texts", "bodies", "components",
        "nets", "layers", "polygons",
    ]
}

private let cfbMagic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]

/// A fresh directory holding `name` with `bytes`; removed by the caller.
private func temporaryFile(_ name: String, _ bytes: [UInt8]) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: name)
    try Data(bytes).write(to: url)
    return url
}

@Test func infoReportsContainerFactsAsJSON() throws {
    let bytes = TestCFB([("FileHeader", [1, 2, 3]), ("Board6/Data", [UInt8](repeating: 7, count: 5000))]).bytes
    let file = try temporaryFile("board.PcbDoc", bytes)
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    let run = try swiftium("info", file.path, "--json")
    #expect(run.status == 0)
    let info = try json(run)
    #expect(info["file"] as? String == "board.PcbDoc")
    #expect(info["type"] as? String == "cfb")
    #expect(info["bytes"] as? Int == bytes.count)
    #expect(info["sha256"] as? String == BenchHistory.sha256(of: Data(bytes)))
    let streams = try #require(info["streams"] as? [[String: Any]])
    #expect(streams.map { $0["path"] as? String } == ["FileHeader", "Board6/Data"])
    #expect(streams.map { $0["size"] as? Int } == [3, 5000])

    let text = try swiftium("info", file.path)
    #expect(text.status == 0)
    #expect(text.out.contains("board.PcbDoc cfb \(bytes.count) bytes sha256 "))
    #expect(text.out.contains("\n  FileHeader 3\n  Board6/Data 5000\n"))
}

@Test func infoFailsOnCorruptCFB() throws {
    let file = try temporaryFile("board.PcbDoc", cfbMagic + [UInt8](repeating: 0, count: 504))
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let run = try swiftium("info", file.path)
    #expect(run.status == 1)
    #expect(run.err.contains("unsupportedSectorSize"))
}

@Test func infoIdentifiesOtherFiles() throws {
    let file = try temporaryFile("board.PcbDoc", Array("|RECORD=Board|".utf8))
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let info = try json(swiftium("info", "--json", file.path))
    #expect(info["type"] as? String == "other")
    #expect(info["streams"] == nil)
}

@Test func statsRejectsMalformedAsciiPcbHeader() throws {
    let file = try temporaryFile("board.PcbDoc", Array("|RECORD=Board|".utf8))
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let result = try swiftium("stats", file.path, "--json")
    #expect(result.status == 1)
    #expect(result.out.isEmpty)
    #expect(!result.err.isEmpty)
}

@Test func statsCountsDecodedRowsAsJSON() throws {
    // One track record: type 4, a 33-byte sub-block.
    let track: [UInt8] = [4, 33, 0, 0, 0] + [UInt8](repeating: 0, count: 33)
    let bytes = TestCFB([("Board6/Data", props("")), ("Tracks6/Data", track), ("Nets6/Data", [7, 0, 0, 0] + Array("|NAME=A".utf8))]).bytes
    let file = try temporaryFile("board.PcbDoc", bytes)
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    let run = try swiftium("stats", file.path, "--json")
    #expect(run.status == 0, "\(run.err)")
    let stats = try json(run)
    #expect(stats["type"] as? String == "cfb")
    #expect(stats["bytes"] as? Int == bytes.count)
    let counts = stats["counts"] as? [String: Int]
    #expect(counts?["tracks"] == 1 && counts?["nets"] == 1 && counts?["vias"] == 0 && counts?["pads"] == 0)
}

/// Stats tell streams cut to the end from streams cut up to a problem and opaque streams.
@Test func statsDistinguishesCutPartialAndOpaqueStreams() throws {
    let track: [UInt8] = [4, 33, 0, 0, 0] + [UInt8](repeating: 0, count: 33)
    let bytes = TestCFB([
        ("Board6/Data", props("")), ("Tracks6/Data", track), ("Unknown/Data", [1, 2, 3]),
        ("Nets6/Data", [7, 0, 0, 0] + Array("|NAME=A".utf8) + [99, 0, 0, 0, 1]),  // second length overruns
    ]).bytes
    let file = try temporaryFile("board.PcbDoc", bytes)
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    let stats = try json(swiftium("stats", file.path, "--json"))
    let streams = try #require(stats["streams"] as? [String: Any])
    #expect(streams["cut"] as? Int == 2 && streams["records"] as? Int == 3 && streams["opaque"] as? Int == 1)
    #expect(streams["partial"] as? [String] == ["Nets6/Data"])
    let text = try swiftium("stats", file.path)
    #expect(text.out.contains("\nstreams cut 2 (3 records), cut up to a problem 1 Nets6/Data, opaque (kept as bytes) 1\n"))
}

private func le(_ value: Int, _ bytes: Int = 4) -> [UInt8] {
    (0..<bytes).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}
private func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }

/// A board with two nets, one component and three tracks: track 0 on Top in net
/// GND owned by U1, track 1 with a dangling net index 9 on Mechanical 1 (not in the layer
/// list), track 2 in net VCC; coordinates 1, 2, 3, 4 mil, width 0.254 mm.
private func smallBoard() throws -> URL {
    func track(layer: UInt8, net: Int, component: Int = 0xFFFF) -> [UInt8] {
        let payload = [layer] + le(0x0C, 2) + le(net, 2) + le(0xFFFF, 2) + le(component, 2) + le(-1)
            + le(10_000) + le(20_000) + le(30_000) + le(40_000) + le(100_000)
        return [4] + le(payload.count) + payload
    }
    let bytes = TestCFB([
        ("Board6/Data", props("|LAYER1NAME=Top|LAYER32NAME=Bottom")),
        ("Nets6/Data", props("|NAME=GND") + props("|NAME=VCC")),
        ("Components6/Data", props("|LAYER=TOP|SOURCEDESIGNATOR=U1|X=100mil|Y=-0.5mil")),
        ("Tracks6/Data", track(layer: 1, net: 0, component: 0) + track(layer: 57, net: 9) + track(layer: 1, net: 1)),
    ]).bytes
    return try temporaryFile("small.PcbDoc", bytes)
}

@Test func statsReportsLayersProblemsAndLoadTime() throws {
    let file = try smallBoard()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let run = try swiftium("stats", file.path, "--json")
    #expect(run.status == 0, "\(run.err)")
    let stats = try json(run)
    let counts = stats["counts"] as? [String: Int]
    #expect(counts?["tracks"] == 3 && counts?["nets"] == 2 && counts?["components"] == 1 && counts?["layers"] == 2)
    #expect((stats["loadMilliseconds"] as? Double ?? 0) > 0)
    let layers = try #require(stats["layers"] as? [[String: Any]])
    #expect(layers.map { $0["id"] as? String } == ["0x01000001", "0x01020001"])
    #expect(layers.map { $0["name"] as? String } == ["Top", ""])
    #expect(layers.map { $0["primitives"] as? Int } == [2, 1])
    let problems = try #require(stats["problems"] as? [String: Any])
    #expect(problems["total"] as? Int == 2)
    #expect(problems["byKind"] as? [String: Int] == ["unresolved net": 1, "unknownLayer": 1])
    #expect((problems["first"] as? [String])?.first?.hasPrefix("Tracks6/Data bytes ") == true)

    let text = try swiftium("stats", file.path)
    #expect(text.status == 0)
    #expect(text.out.contains("loaded in ") && text.out.contains("\ntracks 3\n"))
    #expect(text.out.contains("layers in use 2\n  0x01000001 Top 2\n  0x01020001 - 1\n"))
    #expect(text.out.contains("problems 2\n  unknownLayer 1\n  unresolved net 1\n"))
}

@Test func dumpPrintsObjectsWithIDsReferencesAndUnits() throws {
    let file = try smallBoard()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let run = try swiftium("dump", file.path, "--kind", "tracks", "--json")
    #expect(run.status == 0, "\(run.err)")
    let dump = try json(run)
    #expect(dump["kind"] as? String == "tracks" && dump["total"] as? Int == 3)
    let objects = try #require(dump["objects"] as? [[String: Any]])
    #expect(objects.map { $0["id"] as? String } == ["Track(0)", "Track(1)", "Track(2)"])
    let first = objects[0]
    #expect(first["net"] as? [String: String] == ["id": "Net(0)", "name": "GND"])
    #expect(first["component"] as? [String: String] == ["id": "Component(0)", "name": "U1"])
    #expect(first["layer"] as? [String: String] == ["id": "0x01000001", "name": "Top"])
    #expect(first["polygon"] is NSNull)
    let start = try #require(first["start"] as? [String: [String: Double]])
    #expect(start["x"] == ["ticks": 10_000, "mm": 0.0254, "mil": 1])
    #expect(first["width"] as? [String: Double] == ["ticks": 100_000, "mm": 0.254, "mil": 10])
    // The dangling net index was cleared by the linker.
    #expect(objects[1]["net"] is NSNull)
    #expect(objects[1]["layer"] as? [String: String?] == ["id": "0x01020001", "name": nil])

    let limited = try json(swiftium("dump", file.path, "--kind", "tracks", "--limit", "1", "--json"))
    #expect((limited["objects"] as? [Any])?.count == 1 && limited["total"] as? Int == 3)

    let text = try swiftium("dump", "--kind", "tracks", "--limit", "2", file.path)
    #expect(text.status == 0)
    let lines = text.out.split(separator: "\n")
    #expect(lines.first == "tracks 3, first 2" && lines.count == 3)
    #expect(lines[1].hasPrefix(
        "Track(0) layer={id=0x01000001 name=Top} net={id=Net(0) name=GND} component={id=Component(0) name=U1} polygon=- "
            + "start={x=0.0254mm/1mil y=0.0508mm/2mil} end={x=0.0762mm/3mil y=0.1016mm/4mil} width=0.254mm/10mil"))

    let nets = try swiftium("dump", file.path, "--kind", "nets")
    #expect(nets.out == "nets 2\nNet(0) name=GND primitives=1\nNet(1) name=VCC primitives=1\n")
    let components = try swiftium("dump", file.path, "--kind", "components")
    #expect(components.out.contains("Component(0) layer={id=0x01000001 name=Top} designator=U1 pattern= at={x=2.54mm/100mil y=-0.0127mm/-0.5mil}"))
    #expect(components.out.hasSuffix(" primitives=1 nameVisible=true commentVisible=false\n"))
}

@Test func queryListsObjectsOnALayerInARect() throws {
    let file = try smallBoard()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    // Track boxes: -4..8 mil by -3..9 mil (half the 10 mil width around the ends).
    let run = try swiftium("query", file.path, "--layer", "top", "--rect", "0.2,0.2,0,0", "--json")
    #expect(run.status == 0, "\(run.err)")
    let result = try json(run)
    #expect(result["layer"] as? String == "0x01000001" && result["name"] as? String == "Top")
    #expect(result["count"] as? Int == 2 && result["objects"] as? [String] == ["Track(0)", "Track(2)"])
    #expect(result["rect"] as? [String: Int] == ["minX": 0, "minY": 0, "maxX": 78_740, "maxY": 78_740])

    let mechanical = try json(swiftium("query", file.path, "--layer", "0x01020001", "--rect", "-1,-1,1,1", "--json"))
    #expect(mechanical["objects"] as? [String] == ["Track(1)"] && mechanical["name"] as? String == "")
    // 0.21 mm is 8.27 mil: past the boxes.
    let text = try swiftium("query", file.path, "--layer", "Top", "--rect", "0.21,0,1,1")
    #expect(text.status == 0 && text.out == "0 on 0x01000001 Top in 0.21,0,1,1 mm\n")
    let edge = try swiftium("query", file.path, "--layer", "Top", "--rect", "0.2032,0.2286,1,1")
    #expect(edge.out == "2 on 0x01000001 Top in 0.2032,0.2286,1,1 mm\nTrack(0)\nTrack(2)\n", "edges included")

    // Ticks are Int64: 23,427,364,973,611 mm is 9,223,372,036,854,724,608 ticks (the double
    // product, rounded), 1 mm more is past 2^63 - 1. Past the range (or NaN) is a usage error.
    let wide = try json(swiftium(
        "query", file.path, "--layer", "Top", "--rect", "-23427364973611,-23427364973611,23427364973611,23427364973611", "--json"))
    #expect(wide["count"] as? Int == 2)
    #expect(wide["rect"] as? [String: Int] == [
        "minX": -9_223_372_036_854_724_608, "minY": -9_223_372_036_854_724_608,
        "maxX": 9_223_372_036_854_724_608, "maxY": 9_223_372_036_854_724_608,
    ])
    for corner in ["1e300", "-1e300", "23427364973612", "-23427364973612", "nan"] {
        let run = try swiftium("query", file.path, "--layer", "Top", "--rect", "\(corner),0,\(corner),1")
        #expect(run.status == 64 && run.err.hasPrefix("usage: swiftium"), "\(corner)")
    }

    let unknown = try swiftium("query", file.path, "--layer", "Bottom Layer", "--rect", "0,0,1,1")
    #expect(unknown.status == 1 && unknown.err.contains("no layer Bottom Layer"))
}

@Test(arguments: PcbDumpKinds.all)
func dumpEveryKindOfAReferenceBoard(_ kind: String) throws {
    let file = try Corpus.file(.r1)
    let run = try swiftium("dump", file.path, "--kind", kind, "--limit", "3", "--json")
    #expect(run.status == 0, "\(run.err)")
    let dump = try json(run)
    #expect(dump["kind"] as? String == kind)
    #expect((dump["total"] as? Int ?? 0) > 0)
    #expect((dump["objects"] as? [[String: Any]])?.map { $0["id"] != nil } == [true, true, true])
}

@Test func statsOfOtherFilesHasNoCounts() throws {
    let file = try temporaryFile("unknown.bin", Array("unrecognized file data".utf8))
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let stats = try json(swiftium("stats", file.path, "--json"))
    #expect(stats["type"] as? String == "other")
    #expect((stats["counts"] as? [String: Int])?.isEmpty == true)
}

/// One valid track record (type 4, a 33-byte sub-block) on Top, which the layer list
/// has, with no net, polygon or component: it loads without problems.
private let oneTrack = TestCFB([
    ("Board6/Data", props("|LAYER1NAME=Top")),
    ("Tracks6/Data", [4, 33, 0, 0, 0, 1, 0x0C, 0] + [UInt8](repeating: 0xFF, count: 6) + [UInt8](repeating: 0, count: 24)),
]).bytes

/// A manifest with one case for `bytes`.
private func manifest(for bytes: [UInt8], counts: [String: Int], problems: [String] = [], in directory: URL) throws -> URL {
    let url = directory.appending(path: "manifest.json")
    let entry = GateManifest.Case(
        name: "T1", file: "board.PcbDoc", sha256: BenchHistory.sha256(of: Data(bytes)), counts: counts, problems: problems)
    try JSONEncoder().encode(GateManifest(source: "test", cases: [entry])).write(to: url)
    return url
}

@Test func benchAppendsHistoryAndFlagsRegression() throws {
    let file = try temporaryFile("board.PcbDoc", oneTrack)
    let directory = file.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = directory.appending(path: "history.jsonl")

    let run = try swiftium("bench", file.path, "--json", "--history", history.path)
    #expect(run.status == 0, "\(run.err)")
    let metrics = try BenchHistory.read(history).map(\.metric)
    #expect(metrics.prefix(4) == ["g1.publish", "g1.index", "g1.peakMemory", "file.read"])

    // An impossible best on this machine makes the next run a regression.
    let best = BenchRecord(
        commit: "test", file: file.lastPathComponent, fileSHA256: BenchHistory.sha256(of: Data(oneTrack)),
        metric: "file.read", value: 1e-12, unit: "ms")
    try BenchHistory.append([best], to: history)
    let regressed = try swiftium("bench", file.path, "--history", history.path)
    #expect(regressed.status == 1)
    #expect(regressed.err.contains("regression: file.read"))
    #expect(try BenchHistory.read(history).count == 2 * metrics.count + 1)
}

/// A file that does not load fails the bench and records nothing: no silent empty gate run.
@Test(arguments: [("magic only", cfbMagic), ("not cfb", Array("|RECORD=Board|".utf8)), ("non-PCB CFB", TestCFB([("FileHeader", props("|HEADER=Schematic"))]).bytes)])
func benchFailsWhenTheFileDoesNotLoad(_ name: String, _ bytes: [UInt8]) throws {
    let file = try temporaryFile("board.PcbDoc", bytes)
    let directory = file.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = directory.appending(path: "history.jsonl")
    let run = try swiftium("bench", file.path, "--history", history.path)
    #expect(run.status == 1 && run.err.hasPrefix("swiftium: "), "\(name)")
    #expect(!FileManager.default.fileExists(atPath: history.path))
}

@Test func benchCutsACompoundFile() throws {
    let file = try temporaryFile("board.PcbDoc", oneTrack)
    let directory = file.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    let run = try swiftium("bench", file.path, "--history", directory.appending(path: "history.jsonl").path)
    #expect(run.status == 0, "\(run.err)")
    #expect(run.out.contains("pcb.cut") && run.out.contains("pcb.decode") && run.out.contains("pcb.index"))
    #expect(run.out.hasPrefix("board.PcbDoc g1.publish ") && run.out.contains("g1.index") && run.out.contains("g1.peakMemory"))
    #expect(!run.out.contains("profile.") && !run.out.contains("manifest"))

    let profiled = try swiftium("bench", file.path, "--profile", "--history", directory.appending(path: "profiled.jsonl").path)
    #expect(profiled.status == 0, "\(profiled.err)")
    #expect(profiled.out.contains("profile.container") && profiled.out.contains("profile.decode.Tracks6"))
}

/// A gate run checks the load against the manifest after timing: the track must be imported.
@Test func benchChecksTheGateManifest() throws {
    let file = try temporaryFile("board.PcbDoc", oneTrack)
    let directory = file.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = directory.appending(path: "history.jsonl")
    func bench(_ manifest: URL) throws -> Run {
        try swiftium("bench", file.path, "--manifest", manifest.path, "--history", history.path)
    }

    let good = try bench(manifest(for: oneTrack, counts: ["tracks": 1, "vias": 0], in: directory))
    #expect(good.status == 0, "\(good.err)")
    #expect(good.out.hasSuffix("board.PcbDoc matches manifest case T1: 2 counts, 0 problems\n"))
    let recorded = try BenchHistory.read(history).count

    let wrong = try bench(manifest(for: oneTrack, counts: ["tracks": 2], in: directory))
    #expect(wrong.status == 1 && wrong.err.contains("does not match manifest case T1: tracks 1, expected 2"))
    let problem = try bench(manifest(for: oneTrack, counts: ["tracks": 1], problems: ["Tracks6/Data@0"], in: directory))
    #expect(problem.status == 1 && problem.err.contains("problems [], expected [\"Tracks6/Data@0\"]"), "\(problem.err)")
    let unlisted = try bench(manifest(for: [1, 2, 3], counts: ["tracks": 1], in: directory))
    #expect(unlisted.status == 1 && unlisted.err.contains("is not a case of the manifest"))
    #expect(try BenchHistory.read(history).count == recorded, "failed checks record nothing")

    // A track record with an empty sub-block loads with zero tracks: the gate run fails.
    let empty = TestCFB([("Board6/Data", props("")), ("Tracks6/Data", [4, 0, 0, 0, 0])]).bytes
    try Data(empty).write(to: file)
    let zero = try bench(manifest(for: empty, counts: ["tracks": 1], in: directory))
    #expect(zero.status == 1 && zero.err.contains("tracks 0, expected 1") && zero.err.contains("Tracks6/Data@0"))
}

@Test func benchSyntheticRecordsGateMetrics() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = directory.appending(path: "history.jsonl")
    let manifest = Corpus.bench.appending(path: "g1-manifest.json")
    let run = try swiftium("bench", "--synthetic", "100k", "--history", history.path, "--manifest", manifest.path)
    #expect(run.status == 0, "\(run.err)")
    #expect(run.out.contains("synthetic-100k matches manifest case 100k: 2 counts, 0 problems"))
    let records = try BenchHistory.read(history)
    #expect(records.map(\.metric) == ["g1.publish", "g1.index", "g1.peakMemory"])
    #expect(records.allSatisfy { $0.file == "synthetic-100k" && $0.value > 0 })
}

/// The gate files load exactly as the committed manifest says (rows per kind, problems).
@Test(arguments: [Reference.r1, Reference.r2, Reference.r3])
func gateFilesMatchTheManifest(_ reference: Reference) throws {
    let file = try Corpus.qualifyingGates ? Corpus.gateFile(reference) : Corpus.file(reference)
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let run = try swiftium(
        "bench", file.path, "--manifest", Corpus.bench.appending(path: "g1-manifest.json").path,
        "--history", directory.appending(path: "history.jsonl").path)
    #expect(run.status == 0, "\(run.err)")
    #expect(run.out.contains("matches manifest case \(reference.id): 12 counts"))
}

@Test func synthReportsCountsCoverageAndTime() throws {
    let run = try swiftium("synth", "--scale", "100k", "--seed", "3", "--json")
    #expect(run.status == 0, "\(run.err)")
    let synth = try json(run)
    #expect(synth["scale"] as? String == "100k" && synth["seed"] as? Int == 3)
    #expect(synth["primitives"] as? Int == 100_000 && synth["pourPoints"] as? Int == 2_000_000)
    #expect((synth["generationMilliseconds"] as? Double ?? 0) > 0)
    #expect((synth["counts"] as? [String: Int])?["regions"] == 50)
    let layers = try #require(synth["layers"] as? [[String: Any]])
    #expect(layers.count == 51 && layers.first?["id"] as? String == "0x01000001")
    #expect(layers.dropLast().allSatisfy { $0["pourPoints"] as? Int == 40_000 && ($0["primitives"] as? Int ?? 0) > 1_700 })
}

@Test(arguments: [
    [], ["frobnicate", "x"], ["info"], ["info", "a", "b"], ["info", "--verbose", "a"],
    ["stats", "--history", "h", "a"], ["bench", "a", "--history"], ["dump", "a"], ["dump", "a", "--kind", "wires"],
    ["dump", "a", "--kind", "tracks", "--limit", "-1"], ["dump", "a", "--kind"], ["dump", "a", "--kind", "nets", "--kind", "nets"],
    ["query", "a", "--layer", "Top"], ["query", "a", "--rect", "0,0,1,1"], ["query", "a", "--layer", "Top", "--rect", "1,2,3"],
    ["query", "a", "--layer", "Top", "--rect", "1,2,3,x"], ["query", "a", "--layer", "Top", "--rect", "1,2,3,inf"],
    ["query", "a", "--layer", "Top", "--rect", "1e300,0,1e300,1"], ["query", "a", "--layer", "Top", "--rect", "0,0,1,1,1e300"],
    ["query", "a", "--layer", "Top", "--rect", "0,0,1,1,nan"], ["query", "a", "--layer", "Top", "--rect", "0,0,1,1,1"],
    ["query", "a", "--layer", "Top", "--rect", "0,0,1,1,"],
    ["synth"], ["synth", "--scale", "10k"], ["synth", "--scale"], ["synth", "--scale", "100k", "--seed", "x"],
    ["synth", "--scale", "100k", "a"], ["bench"], ["bench", "--synthetic", "10k"], ["bench", "a", "--synthetic", "100k"],
    ["bench", "--synthetic", "100k", "--profile"], ["bench", "a", "--manifest"],
])
func usageErrorsExit64(_ arguments: [String]) throws {
    let run = try swiftium(arguments)
    #expect(run.status == 64)
    #expect(run.err.hasPrefix("usage: swiftium"))
}

@Test(arguments: [
    ["info"], ["stats"], ["dump", "--kind", "pads"], ["query", "--layer", "Top", "--rect", "0,0,1,1"],
    ["bench", "--history", "/no/such/history.jsonl"],
])
func missingFileExits1(_ arguments: [String]) throws {
    let run = try swiftium(arguments + ["/no/such/file.PcbDoc", "--json"])
    #expect(run.status == 1)
    #expect(run.err.hasPrefix("swiftium: "))
}

@Test func preservingCLILeavesInputAndWritesEditedOutput() throws {
    func le(_ value:Int,_ count:Int=4)->[UInt8] { (0..<count).map { UInt8(truncatingIfNeeded:value >> (8*$0)) } }
    func prop(_ text:String)->[UInt8] { le(text.utf8.count+1)+Array(text.utf8)+[0] }
    let payload=[UInt8(1)]+le(12,2)+le(65535,2)+le(65535,2)+le(0,2)+le(-1)+[10,20,30,40,50].flatMap { le($0) }
    let bytes=TestCFB([
        ("Tracks6/Data",[4]+le(payload.count)+payload),
        ("Components6/Data",prop("|X=100.0000mil|Y=200.0000mil|SOURCEDESIGNATOR=C1")),
        ("Board6/Data",prop("|LAYER1NAME=Top")),
    ]).bytes
    let file=try temporaryFile("input.PcbDoc",bytes)
    defer { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
    let output=file.deletingLastPathComponent().appendingPathComponent("output.PcbDoc")
    let unchanged=try swiftium("preserve",file.path,"--output",output.path,"--json")
    #expect(unchanged.status==0)
    #expect(try json(unchanged)["output"] as? String == output.path)
    #expect(try Data(contentsOf:output)==Data(bytes))
    let moved=try swiftium("move",file.path,"--component","C1","--delta-ticks","10,-20","--output",output.path,"--json")
    #expect(moved.status==0, "\(moved.err)")
    #expect(try json(moved)["component"] as? String == "C1")
    #expect(try Data(contentsOf:file)==Data(bytes))
    let dumped=try json(swiftium("dump",output.path,"--kind","tracks","--json"))
    #expect(dumped["total"] as? Int == 1)
    // DF-226: a refused move (outside the coordinate range) exits non-zero, writes nothing and leaves the input as it was.
    let refusedOutput=file.deletingLastPathComponent().appendingPathComponent("refused.PcbDoc")
    let refused=try swiftium("move",file.path,"--component","C1","--delta-ticks","9999999999,0","--output",refusedOutput.path)
    #expect(refused.status != 0)
    #expect(refused.err.contains("move exceeds coordinate range"), "\(refused.err)")
    #expect(!FileManager.default.fileExists(atPath:refusedOutput.path))
    #expect(try Data(contentsOf:file)==Data(bytes))
    let overwrite=try swiftium("preserve",file.path,"--output",file.path)
    #expect(overwrite.status==1)
    #expect(try Data(contentsOf:file)==Data(bytes))
}

@Test func rebuildCLIWritesVerifiedContainerAndRefusesOverwrite() throws {
    let bytes = TestCFB([("Board6/Data", (0..<5000).map { UInt8(truncatingIfNeeded: $0) }), ("Board6/Header", [1, 0, 0, 0]), ("FileHeader", [7])]).bytes
    let file = try temporaryFile("input.PcbDoc", bytes)
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let output = file.deletingLastPathComponent().appending(path: "rebuilt.PcbDoc")
    let run = try swiftium("rebuild", file.path, "--output", output.path, "--json")
    #expect(run.status == 0, "\(run.err)")
    let result = try json(run)
    #expect(result["entries"] as? Int == 5 && result["streams"] as? Int == 3)
    #expect(try json(swiftium("info", output.path, "--json"))["streams"] as? NSArray == json(swiftium("info", file.path, "--json"))["streams"] as? NSArray)
    #expect(try swiftium("rebuild", file.path, "--output", file.path).status == 1)
    #expect(try Data(contentsOf: file) == Data(bytes))
}

@Test func renderCLIProducesPNGAndHonestCPUReport() throws {
    func le(_ value:Int,_ count:Int=4)->[UInt8] { (0..<count).map { UInt8(truncatingIfNeeded:value >> (8*$0)) } }
    func prop(_ text:String)->[UInt8] { le(text.utf8.count+1)+Array(text.utf8)+[0] }
    let payload=[UInt8(1)]+le(12,2)+le(65535,2)+le(65535,2)+le(65535,2)+le(-1)+[1000,2000,3000,4000,500].flatMap { le($0) }
    let input=try temporaryFile("board.PcbDoc",TestCFB([
        ("Tracks6/Data",[4]+le(payload.count)+payload),("Board6/Data",prop("|LAYER1NAME=Top")),
    ]).bytes)
    defer { try? FileManager.default.removeItem(at:input.deletingLastPathComponent()) }
    let output=input.deletingLastPathComponent().appendingPathComponent("board.png")
    let rendered=try swiftium("render",input.path,"--backend","coreGraphics","--width","64","--height","64","--layer","Top","--mono","--pixel-mm","0.01","--output",output.path,"--json")
    #expect(rendered.status==0,"\(rendered.err)")
    #expect(try Data(contentsOf:output).prefix(8)==Data([137,80,78,71,13,10,26,10]))
    #expect(try json(rendered)["objects"] as? Int == 1)
    #expect(abs((try json(rendered)["ticksPerPixel"] as? Double ?? 0) * 0.00000254 - 0.01) < 1e-12)
    #expect(try swiftium("render",input.path,"--pixel-mm","0","--output",output.path).status == 64)
    #expect(try swiftium("render",input.path,"--pixel-mm","0.01","--zoom","2","--output",output.path).status == 64)
    let measured=try swiftium("render-bench",input.path,"--backend","coreGraphics","--width","64","--height","64","--frames","2","--zoom","10","--opacity","0.5","--json")
    #expect(measured.status==0,"\(measured.err)")
    let benchmark=try #require(try json(measured)["benchmark"] as? [String:Any])
    #expect(benchmark["backend"] as? String == "coreGraphics")
    #expect(benchmark["frames"] as? Int == 2)
    #expect(benchmark["gpuMedianMilliseconds"] == nil)
    #expect((benchmark["limitations"] as? [String])?.contains(where: { $0.contains("presentation") }) == true)
    #expect(try swiftium("render",input.path,"--width","0","--output",output.path).status == 64)
    #expect(try swiftium("render",input.path,"--backend","coreGraphics","--output",input.path).status == 1)
}

@Test func schematicCLIStatsDumpRenderAndPreserve() throws {
    let bytes = Array("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=10|X2=20|Y2=20\n".utf8)
    let file = try temporaryFile("sheet.SchDoc",bytes)
    defer { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
    let stats = try swiftium("stats",file.path,"--json")
    #expect(stats.status == 0)
    #expect((try json(stats))["ascii"] as? Bool == true)
    let dump = try swiftium("dump",file.path,"--kind","nodes","--limit","2","--json")
    #expect(dump.status == 0)
    let records = try #require(JSONSerialization.jsonObject(with:Data(dump.out.utf8)) as? [[String:Any]])
    #expect(records.count == 2 && records[1]["kind"] as? Int == 27)
    let image = file.deletingLastPathComponent().appending(path:"sheet.png")
    let rendered = try swiftium("render",file.path,"--backend","cg","--width","200","--height","200","--output",image.path,"--json")
    #expect(rendered.status == 0 && FileManager.default.fileExists(atPath:image.path))
    let preserved = file.deletingLastPathComponent().appending(path:"preserved.SchDoc")
    #expect(try swiftium("preserve",file.path,"--output",preserved.path).status == 0)
    #expect(try Data(contentsOf:preserved) == Data(bytes))
    #expect(try swiftium("render",file.path,"--backend","cg","--output",file.path).status == 1)
    #expect(try Data(contentsOf:file) == Data(bytes))
}

@Test(arguments: ["B.SchDoc", "Board.PcbDoc"], [false, true])
func renderProjectRefusesMemberAndSymlinkOutputs(member: String, alias: Bool) throws {
    let folder = Corpus.package.appending(path: ".build/m1-render/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "A.SchDoc"), sheet = folder.appending(path: "B.SchDoc")
    let board = folder.appending(path: "Board.PcbDoc"), project = folder.appending(path: "P.PrjPcb")
    let schematic = Data("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n".utf8)
    try schematic.write(to: input)
    try schematic.write(to: sheet)
    try Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top"))]).bytes).write(to: board)
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n[Document3]\nDocumentPath=Board.PcbDoc\n".utf8).write(to: project)
    let sources = try [input, sheet, board, project].map { ($0, try Data(contentsOf: $0)) }
    let target = folder.appending(path: member)
    let output = alias ? folder.appending(path: "member-link.png") : target
    if alias { try FileManager.default.createSymbolicLink(at: output, withDestinationURL: target) }
    let result = try swiftium("render", input.path, "--project", project.path, "--backend", "cg",
                              "--width", "32", "--height", "32", "--output", output.path)
    #expect(result.status == 1)
    #expect(result.err.contains("source project or document"))
    for (url, bytes) in sources { #expect(try Data(contentsOf: url) == bytes) }
    for url in [input, sheet, board] { #expect(try swiftium("stats", url.path, "--json").status == 0) }
}

@Test func schematicProjectContextCannotBeOverwrittenByRender() throws {
    let sheet = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=4|TEXT==Engineer\n"
    let file = try temporaryFile("fixture.SchDoc", Array(sheet.utf8))
    let directory = file.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at:directory) }
    let project = directory.appendingPathComponent("fixture.PrjPcb")
    let bytes = Data("[Design]\n[Parameter1]\nName=Engineer\nValue=Ada\n".utf8)
    try bytes.write(to:project)
    let link = directory.appendingPathComponent("project-link")
    try FileManager.default.createSymbolicLink(at:link,withDestinationURL:project)
    for output in [project,link] {
        let result = try swiftium("render",file.path,"--project",project.path,"--backend","cg","--output",output.path)
        #expect(result.status == 1)
        #expect(result.err.contains("source project"))
        #expect(try Data(contentsOf:project) == bytes)
    }
    let result = try swiftium("render",file.path,"--project",project.path,"--backend","cg",
                              "--width","100","--height","100","--output",directory.appendingPathComponent("image.png").path,"--json")
    #expect(result.status == 0)
    #expect(!result.out.contains("Unresolved parameter text"))
    #expect(try Data(contentsOf:project) == bytes)
}
#endif

#if os(macOS)
@Test func libraryCLIListsCountsAndRendersSelectedSymbol() throws {
    func property(_ text:String) -> [UInt8] {
        let bytes = Array(text.utf8)+[0], length = bytes.count
        return (0..<4).map{UInt8(truncatingIfNeeded:length >> (8*$0))}+bytes
    }
    let bytes = TestCFB([
        ("FileHeader",property("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=Fixture")),
        ("Fixture/Data",property("|RECORD=1|LIBREFERENCE=Fixture|PARTCOUNT=2")+property("|RECORD=13|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=10|CORNER.Y=10"))
    ]).bytes
    let file = try temporaryFile("fixture.SchLib",bytes)
    defer { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
    let listed = try swiftium("list",file.path,"--json"), counted = try swiftium("stats",file.path,"--item","Fixture","--json")
    #expect(listed.status == 0); #expect(counted.status == 0)
    let items = try #require(try json(listed)["items"] as? [[String:Any]])
    #expect(items.first?["name"] as? String == "Fixture")
    #expect((try json(counted)["counts"] as? [String:Int])?["13"] == 1)
    let png = file.deletingLastPathComponent().appendingPathComponent("preview.png")
    let rendered = try swiftium("render",file.path,"--item","Fixture","--backend","cg","--width","64","--height","64","--output",png.path,"--json")
    #expect(rendered.status == 0); #expect(try Data(contentsOf:png).starts(with:[137,80,78,71,13,10,26,10]))
    #expect(try Data(contentsOf:file) == Data(bytes))
    #expect(try swiftium("render",file.path,"--backend","cg","--output",png.path,"--json").status == 1)
}
@Test func extractCLIWritesReopenedSourcesAndLibPkg() throws {
    func le(_ value:Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded:value >> (8*$0)) } }
    func name(_ text:String) -> [UInt8] { le(text.utf8.count+1)+[UInt8(text.utf8.count)]+Array(text.utf8) }
    func intLib(schLib:[UInt8]) -> [UInt8] {
        let crossref = le(1)+name("Symbol")+name(":\\SchLib\\0.schlib")+le(1)+name("")+name("C:\\src\\Fixture.SchLib")
            + le(1)+name("FP")+name("PCBLIB")+le(1)+name(":\\PCBLib\\0.pcblib")+name("C:\\src\\Fixture.PcbLib")
        let params = Array("Library Reference=Symbol\0".utf8)
        return TestCFB([("Version.Txt",[0,2,0,0,0]),("LibCrossRef.Txt",[0]+crossref),("Parameters   .bin",[0]+le(params.count)+params),
            ("SchLib/0.schlib",[0]+schLib),("PCBLib/0.pcblib",[0]+Array(LibraryFixture.pcb()))]).bytes
    }
    let file = try temporaryFile("Lib.IntLib",intLib(schLib:Array(LibraryFixture.schematic())))
    let folder = file.deletingLastPathComponent(), out = folder.appending(path:"out")
    defer { try? FileManager.default.removeItem(at:folder) }
    let run = try swiftium("extract",file.path,"--out",out.path,"--json")
    try #require(run.status == 0, "\(run.out)\(run.err)")
    let report = try json(run), files = try #require(report["files"] as? [[String:Any]])
    #expect(files.map { $0["path"] as? String } == ["Fixture.SchLib","Fixture.PcbLib"])
    #expect(files.allSatisfy { ($0["items"] as? Int ?? 0) >= 1 } && report["components"] as? Int == 1)
    #expect(try Data(contentsOf:out.appending(path:"Fixture.SchLib")) == LibraryFixture.schematic())
    #expect(try String(contentsOf:out.appending(path:"Lib.LibPkg"),encoding:.utf8).contains("[Document2]\nDocumentPath=Fixture.PcbLib\n"))
    #expect(try swiftium("extract",file.path,"--out",out.path).status != 0) // existing --out refused
    let broken = try temporaryFile("Broken.IntLib",intLib(schLib:Array(cfbMagic)+[UInt8](repeating:0,count:600)))
    defer { try? FileManager.default.removeItem(at:broken.deletingLastPathComponent()) }
    let brokenOut = broken.deletingLastPathComponent().appending(path:"out")
    #expect(try swiftium("extract",broken.path,"--out",brokenOut.path).status != 0) // reopen failure
    #expect(try FileManager.default.contentsOfDirectory(atPath:broken.deletingLastPathComponent().path) == ["Broken.IntLib"]) // no out, no stage left
}
@Test func compileIntLibCLIPublishesCheckedLibraryAndRefusesExistingOutput() throws {
    let schLib = try temporaryFile("Parts.SchLib", Array(LibraryFixture.schematic()))
    let folder = schLib.deletingLastPathComponent(), package = folder.appending(path: "Lib.LibPkg"), out = folder.appending(path: "Lib.IntLib")
    defer { try? FileManager.default.removeItem(at: folder) }
    try LibraryFixture.pcb().write(to: folder.appending(path: "Pads.PcbLib"))
    try Data("[Design]\nVersion=1.0\n[Document1]\nDocumentPath=Parts.SchLib\n[Document2]\nDocumentPath=Pads.PcbLib\n[Document3]\nDocumentPath=Readme.txt\n".utf8).write(to: package)
    let run = try swiftium("compile-intlib", package.path, "--out", out.path, "--json")
    try #require(run.status == 0, "\(run.out)\(run.err)")
    let report = try json(run)
    #expect(report["libraries"] as? [String] == ["PCBLib/0.pcblib", "SchLib/0.schlib"])
    #expect((report["problems"] as? [String])?.contains { $0.contains("Readme.txt") } == true)
    let listed = try json(swiftium("list", out.path, "--json"))
    #expect((listed["components"] as? [Any])?.count == report["components"] as? Int && listed["embeddedStreams"] as? [String] == ["PCBLib/0.pcblib", "SchLib/0.schlib"])
    let bytes = try Data(contentsOf: out)
    #expect(try swiftium("compile-intlib", package.path, "--out", out.path).status != 0) // existing --out refused
    #expect(try Data(contentsOf: out) == bytes)
    try Data("[Design]\n[Document1]\nDocumentPath=Gone.SchLib\n".utf8).write(to: package)
    let missing = try swiftium("compile-intlib", package.path, "--out", folder.appending(path: "Other.IntLib").path)
    #expect(missing.status != 0 && "\(missing.out)\(missing.err)".contains("Gone.SchLib") && !FileManager.default.fileExists(atPath: folder.appending(path: "Other.IntLib").path))
}
@Test func projectCLIReportsMissingDocumentWithoutOpeningScript() throws {
    let bytes = Array("[Design]\nVersion=1.0\n[Document1]\nDocumentPath=missing.SchDoc\n[Document2]\nDocumentPath=never-run.pas\n".utf8)
    let file = try temporaryFile("fixture.PrjPcb",bytes)
    defer { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
    let result = try swiftium("resolve",file.path,"--json")
    #expect(result.status == 0)
    let docs = try #require(try json(result)["documents"] as? [[String:Any]])
    #expect(docs.count == 2); #expect(docs[0]["status"] as? String == "missing")
    #expect(docs[1]["issue"] as? String == "Document type is retained but unsupported for preview")
}
@Test func asciiPcbCLIPadShapesAndAcceptedTypesMessages() throws {
    let bytes = Array("""
        |RECORD=Board|KIND=Protel_Advanced_PCB|VERSION=5.00\r
        |RECORD=Pad|LAYER=TOP|NAME=1|X=0mil|Y=0mil|XSIZE=10mil|YSIZE=10mil|SHAPE=ROUND\r
        |RECORD=Pad|LAYER=TOP|NAME=2|X=0mil|Y=0mil|XSIZE=10mil|YSIZE=10mil|SHAPE=ROUNDEDRECTANGLE|TOPLAYERCRPCT=25\r

        """.utf8)
    let file = try temporaryFile("ascii.PcbDoc", bytes)
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let dump = try swiftium("dump", file.path, "--kind", "pads", "--json")
    let pads = try #require(try json(dump)["objects"] as? [[String: Any]])
    #expect(pads.compactMap { $0["effectiveShape"] as? Int } == [1, 9])
    let rebuild = try swiftium("rebuild", file.path, "--output", file.deletingLastPathComponent().appending(path: "r.PcbDoc").path)
    #expect(rebuild.status != 0 && (rebuild.err + rebuild.out).contains("accepts OLE compound files only"))
    let text = try temporaryFile("notes.PcbDoc", Array("hello".utf8))
    defer { try? FileManager.default.removeItem(at: text.deletingLastPathComponent()) }
    let preserve = try swiftium("preserve", text.path, "--output", text.deletingLastPathComponent().appending(path: "p.PcbDoc").path)
    #expect(preserve.status != 0 && (preserve.err + preserve.out).contains("preserve accepts SchDoc and PcbDoc"))
    let schematic = try temporaryFile("notes.SchDoc", Array("hello".utf8))
    defer { try? FileManager.default.removeItem(at: schematic.deletingLastPathComponent()) }
    let fake = try swiftium("preserve", schematic.path, "--output", schematic.deletingLastPathComponent().appending(path: "p.SchDoc").path)
    #expect(fake.status != 0 && (fake.err + fake.out).contains("preserve accepts SchDoc and PcbDoc"))
    let body = try temporaryFile("arc.PcbDoc", Array("|RECORD=Board|KIND=Protel_Advanced_PCB|VERSION=5.00\r\nRECORD=ComponentBody|LAYER=MECHANICAL13|MAINCONTOURVERTEXCOUNT=3|KIND0=1|VX0=0|VY0=0|KIND1=0|VX1=10mil|VY1=0|KIND2=0|VX2=0|VY2=10mil\r\n".utf8))
    defer { try? FileManager.default.removeItem(at: body.deletingLastPathComponent()) }
    let bodies = try json(try swiftium("dump", body.path, "--kind", "bodies", "--json"))
    #expect((bodies["problems"] as? [String])?.contains { $0.contains("straight chords") } == true)
}
@Test func asciiPcbCLIReadOnlyDispatch() throws {
    let bytes = Array("|RECORD=Board|KIND=Protel_Advanced_PCB|VERSION=5.00\r\n|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=10mil|Y2=10mil|WIDTH=1mil\r\n".utf8)
    let file = try temporaryFile("ascii.PcbDoc", bytes)
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let stats = try swiftium("stats", file.path, "--json")
    #expect(stats.status == 0)
    #expect(try json(stats)["format"] as? String == "asciiPCB")
    let dump = try swiftium("dump", file.path, "--kind", "tracks", "--json")
    #expect(dump.status == 0)
    #expect(try json(dump)["total"] as? Int == 1)
    let saved = file.deletingLastPathComponent().appending(path: "copy.PcbDoc")
    #expect(try swiftium("preserve", file.path, "--output", saved.path, "--json").status == 0)
    #expect(try Data(contentsOf: saved) == Data(bytes))
    let png = file.deletingLastPathComponent().appending(path: "preview.png")
    #expect(try swiftium("render", file.path, "--backend", "cg", "--output", png.path, "--width", "100", "--height", "100", "--json").status == 0)
    #expect(try Data(contentsOf: png).starts(with: [137,80,78,71]))
    #expect(try swiftium("preserve", file.path, "--output", file.path).status != 0)
}

/// `pick` lists what a click selects (by shape: inside a via's drill only the via) and `inspect` describes one object by the id
/// pick prints, both as the selection bar's ObjectInfo JSON.
@Test func pickAndInspectReturnObjectInfo() throws {
    let board = """
        |RECORD=Board|KIND=Protel_Advanced_PCB|VERSION=5.00|
        |RECORD=Net|ID=0|NAME=GND|
        |RECORD=Track|LAYER=TOP|NET=0|X1=0mil|Y1=0mil|X2=5000mil|Y2=0mil|WIDTH=10mil|
        |RECORD=Via|NET=0|X=3000mil|Y=0mil|DIAMETER=40mil|HOLESIZE=20mil|STARTLAYER=TOP|ENDLAYER=BOTTOM|

        """
    let file = try temporaryFile("pick.PcbDoc", Array(board.utf8))
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    func ids(_ arguments: String...) throws -> [String] {
        let run = try swiftium(["pick", file.path, "--json"] + arguments)
        #expect(run.status == 0, "\(run.err)")
        return try #require(try json(run)["candidates"] as? [[String: Any]]).compactMap { $0["id"] as? String }
    }
    #expect(try ids("--at", "3000,0") == ["Via(0)"])
    #expect(try ids("--at", "3015,0") == ["Via(0)", "Track(0)"])
    #expect(try ids("--at", "4000,0", "--layer", "0x0100FFFF").isEmpty)
    let first = try #require(try json(try swiftium("pick", file.path, "--at", "4000,0", "--json"))["candidates"] as? [[String: Any]]).first
    #expect((first?["title"] as? String)?.hasPrefix("Track · GND · ") == true && (first?["info"] as? [String: Any])?["kind"] as? String == "Track")
    let inspected = try swiftium("inspect", file.path, "--object", "Via(0)", "--json")
    let info = try #require(try json(inspected)["info"] as? [String: Any])
    #expect(info["kind"] as? String == "Via" && info["title"] as? String == "Via")
    #expect((info["properties"] as? [[String: Any]])?.first { $0["name"] as? String == "Net" }?["value"] as? String == "GND")
    // Measurements are machine-readable whatever the user's region.
    let diameter = (info["properties"] as? [[String: Any]])?.first { $0["name"] as? String == "Diameter" }?["value"] as? String
    #expect(diameter == "1.016 mm")
    #expect(try swiftium("inspect", file.path, "--object", "Via(7)").status == 1)
    #expect(try swiftium("pick", file.path).status == 64)
    #expect(try swiftium("pick", file.path, "--at", "1,junk,2").status == 64 && swiftium("pick", file.path, "--at", "1").status == 64)

    // K1 picks actual ink: the connected wire runs through the label glyphs, above their baseline.
    let sheet = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=27|LOCATIONCOUNT=3|X1=50|Y1=100|X2=50|Y2=105|X3=300|Y3=105\n|RECORD=25|LOCATION.X=50|LOCATION.Y=100|TEXT=SIG\n"
    let sch = file.deletingLastPathComponent().appending(path: "pick.SchDoc")
    try Data(sheet.utf8).write(to: sch)
    let picked = try #require(try json(try swiftium("pick", sch.path, "--at", "525,1050", "--json"))["candidates"] as? [[String: Any]])
    #expect(picked.compactMap { $0["title"] as? String } == ["Net label SIG", "Wire SIG"])
    let label = try #require(picked.first?["id"] as? String)
    let described = try json(try swiftium("inspect", sch.path, "--object", label, "--json"))
    #expect((described["info"] as? [String: Any])?["kind"] as? String == "Net label")
    let text = try swiftium("pick", sch.path, "--at", "525,1050")
    #expect(text.status == 0 && text.out.hasPrefix("pick.SchDoc at 525.0,1050.0 mil: 2 objects\n\(label)\tNet label SIG\n"))
}

/// `connected` is the app's Tab on copper: the track run stops at the via, level 2 crosses it to the bottom, and a same-net
/// track that touches nothing stays out.
@Test func connectedCopperFollowsContactNotNets() throws {
    let board = """
        |RECORD=Board|KIND=Protel_Advanced_PCB|VERSION=5.00|
        |RECORD=Net|ID=0|NAME=GND|
        |RECORD=Track|LAYER=TOP|NET=0|X1=0mil|Y1=0mil|X2=1000mil|Y2=0mil|WIDTH=10mil|
        |RECORD=Track|LAYER=TOP|NET=0|X1=1000mil|Y1=0mil|X2=2000mil|Y2=0mil|WIDTH=10mil|
        |RECORD=Via|NET=0|X=2000mil|Y=0mil|DIAMETER=40mil|HOLESIZE=20mil|STARTLAYER=TOP|ENDLAYER=BOTTOM|
        |RECORD=Track|LAYER=BOTTOM|NET=0|X1=2000mil|Y1=0mil|X2=3000mil|Y2=0mil|WIDTH=10mil|
        |RECORD=Track|LAYER=TOP|NET=0|X1=5000mil|Y1=0mil|X2=6000mil|Y2=0mil|WIDTH=10mil|

        """
    let file = try temporaryFile("connected.PcbDoc", Array(board.utf8))
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    func objects(_ level: String) throws -> [String] {
        let run = try swiftium("connected", file.path, "--seed", "Track(0)", "--level", level, "--json")
        #expect(run.status == 0, "\(run.err)")
        return try #require(try json(run)["objects"] as? [String])
    }
    #expect(try objects("1") == ["Track(0)", "Track(1)"])
    #expect(try objects("2") == ["Track(0)", "Track(1)", "Track(2)", "Via(0)"])
    #expect(try swiftium("connected", file.path, "--seed", "Track(9)", "--level", "1").status == 1)
    #expect(try swiftium("connected", file.path, "--seed", "Track(0)", "--level", "3").status == 64)
}

@Test func schematicRenderVariantRequiresKnownProjectVariant() throws {
    let source = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=1|UNIQUEID=ABCDEFGH\n|RECORD=13|OWNERINDEX=1|CORNER.X=100|CORNER.Y=100\n"
    let file = try temporaryFile("variant.SchDoc",Array(source.utf8))
    defer { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
    let project = file.deletingLastPathComponent().appendingPathComponent("fixture.PrjPcb")
    try Data("[Design]\nVersion=1.0\n[ProjectVariant1]\nDescription=Build\nVariationCount=1\nVariation1=Designator=R1|UniqueId=\\ABCDEFGH|Kind=1\n".utf8).write(to:project)
    let output = file.deletingLastPathComponent().appendingPathComponent("variant.png")
    let args = ["render",file.path,"--output",output.path,"--backend","cg","--width","100","--height","100","--variant","Build"]
    let missing = try swiftium(args)
    #expect(missing.status != 0 && missing.err.contains("--variant requires --project"))
    let unknown = try swiftium(Array(args.dropLast())+["Unknown","--project",project.path])
    #expect(unknown.status != 0 && unknown.err.contains("Variant missing or ambiguous"))
    let success = try swiftium(args+["--project",project.path])
    #expect(success.status == 0 && success.out.contains("1 Not Fitted symbols"))
    #expect(FileManager.default.fileExists(atPath:output.path))
}
/// goomba (altium_monkey's examples; its AGPL code is never read, only this exported Altium output is used as data).
private let goomba = Corpus.root.appending(path: "goomba-sb0041b")

/// `netlist` writes goomba's Altium Wire List byte for byte (component list, nets of two or more pins numbered over every
/// net, Latin-1); `--format json` gives the same nets.
@Test(.enabled(if: FileManager.default.fileExists(atPath: goomba.path)))
func netlistWritesAltiumsWireList() throws {
    let output = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".NET")
    defer { try? FileManager.default.removeItem(at: output) }
    let project = goomba.appending(path: "design/SB0040B.PrjPCB").path
    #expect(try swiftium("netlist", project, "--output", output.path).status == 0)
    #expect(try Data(contentsOf: output) == Data(contentsOf: goomba.appending(path: "fab/NETLIST/SB0040B.NET")))
    let list = try json(try swiftium("netlist", project, "--format", "json"))
    let nets = try #require(list["nets"] as? [[String: Any]]), components = try #require(list["components"] as? [[String: Any]])
    #expect(nets.count == 36 && nets.first?["number"] as? Int == 40 && nets.first?["name"] as? String == "TXP_0" && components.count == 52)
    #expect(try swiftium("netlist", project, "--format", "edif").status != 0)
}

@Suite struct ProjectCLITests {
    @Test func createAddRemoveJSON() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("Test.PrjPcb"), document = folder.appendingPathComponent("Output.OutJob")
        try Data("[Output]\r\nUnknown=keep\r\n".utf8).write(to: document)
        #expect(try swiftium("project", project.path, "--action", "create", "--json").status == 0)
        let added = try swiftium("project", project.path, "--action", "add", "--path", document.path, "--json")
        #expect(added.status == 0)
        #expect((try json(added)["documents"] as? [[String: Any]])?.first?["path"] as? String == "Output.OutJob")
        let removed = try swiftium("project", project.path, "--action", "remove", "--section", "Document1", "--json")
        let remaining = try json(removed)["documents"] as? [Any]
        #expect(removed.status == 0 && remaining?.isEmpty == true)
        #expect(FileManager.default.fileExists(atPath: document.path))
    }
}
#endif

#if os(macOS)
@Test func projectParameterCLIListsSetsRemovesAndRejectsInvalidWrites() throws {
    let root = Corpus.package.appending(path: ".build/a1-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Parameters.PrjPcb")
    #expect(try swiftium("project", file.path, "--action", "create").status == 0)
    let original = try Data(contentsOf: file)
    let listed = try swiftium("project", "param", "list", file.path, "--json")
    #expect(listed.status == 0)
    #expect(try Data(contentsOf: file) == original)
    let rows = try #require(JSONSerialization.jsonObject(with: Data(listed.out.utf8)) as? [[String: Any]])
    #expect(rows.compactMap { $0["name"] as? String } == ["PRJ_Revision", "ProjectName", "Author", "CheckedBy", "PRJ_Status"])
    for (name, value) in [("Author", "Ada"), ("author", "Renée"), ("Added", "a=b|c")] {
        #expect(try swiftium("project", "param", "set", file.path, "--name", name, "--value", value, "--json").status == 0)
    }
    #expect(try swiftium("project", "param", "list", file.path).out.contains("Author\tRenée"))
    #expect(try swiftium("project", "param", "remove", file.path, "--name", "AUTHOR").status == 0)
    let before = try Data(contentsOf: file)
    #expect(try swiftium("project", "param", "set", file.path, "--name", "Bad", "--value", "one\n[Injected]").status != 0)
    #expect(try Data(contentsOf: file) == before)
    #expect(try swiftium("project", "param", "remove", file.path, "--name", "Absent").status != 0)
    #expect(try Data(contentsOf: file) == before)
    let final = try swiftium("project", "param", "list", file.path)
    #expect(!final.out.contains("Author\t"))
    #expect(final.out.contains("Added\ta=b|c"))
}

@Test func syntheticRenderAndBenchmarkNeedNoInputFile() throws {
    let folder = Corpus.package.appending(path: ".build/l3-render/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let output = folder.appending(path: "synthetic.png")
    for command in ["render", "render-bench"] {
        let result = try swiftium(command, "--synthetic", "100k", "--backend", "cg", "--width", "32", "--height", "32", "--frames", "1", "--output", output.path, "--json")
        #expect(result.status == 0, "\(result.err)")
        #expect(try json(result)["objects"] as? Int != nil)
    }
    #expect(try Data(contentsOf: output).starts(with: [137,80,78,71,13,10,26,10]))
}
#endif

/// G1b recipe 3: `--component Something` names the SOURCEDESIGNATOR of the part whose designator text is `Designator9`;
/// a unique source name is the fallback when no physical designator matches. The output must keep the manifest hash.
@Test func moveFallsBackToAUniqueSourceDesignatorForTheG1bRecipe() throws {
    let source = Corpus.root.appending(path: "fixtures/design/thesourcerer8_altium2kicad/footprint_without_schematic_designator.PcbDoc")
    guard let bytes = try? Data(contentsOf: source), BenchHistory.sha256(of: bytes) == "f91d9ef68f13fbcc8879e5c4849e34c1a9cbac964009852507080ee80d564523" else {
        try Test.cancel("G1b recipe 3 source (footprint_without_schematic_designator.PcbDoc, sha256 f91d9ef6) absent")
    }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let output = directory.appending(path: "moved.PcbDoc")
    let moved = try swiftium("move", source.path, "--component", "Something", "--delta-ticks", "10000,10000", "--output", output.path)
    try #require(moved.status == 0, "\(moved.err)")
    #expect(BenchHistory.sha256(of: try Data(contentsOf: output)) == "1e91ea5174f949eb576b1b8b8d82106616b8d14e394847631a7c84d83ff7ad6b")
    let physical = directory.appending(path: "physical.PcbDoc")
    #expect(try swiftium("move", source.path, "--component", "Designator9", "--delta-ticks", "10000,10000", "--output", physical.path).status == 0)
    #expect(try Data(contentsOf: physical) == Data(contentsOf: output))
    // Component(0) has an empty SOURCEDESIGNATOR and text Designator10; an unknown name still refuses.
    #expect(try swiftium("move", source.path, "--component", "Nothing", "--delta-ticks", "1,1", "--output", directory.appending(path: "x.PcbDoc").path).status != 0)
}
