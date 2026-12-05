import Foundation
import CoreGraphics
import SwiftiumRender
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession

/// Repeated part/line options share the existing probe timing, rendering and JSON path.
func probeCommand(_ arguments: ArraySlice<String>) async throws {
    var rest = arguments, remaining: [String] = [], parts: [String] = [], lines: [Int] = [], bom: String?
    var find: String?, kinds = Set(ProbeSearch.Kind.allCases), matchCase = false, wholeWord = false, hasKinds = false
    while let argument = rest.popFirst() {
        switch argument {
        case "--match-case": matchCase = true
        case "--whole-word": wholeWord = true
        case "--part", "--line", "--bom", "--find", "--kinds":
            guard let value = rest.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                throw CommandError.invalidArgument("\(argument) requires a value")
            }
            switch argument {
            case "--find":
                guard find == nil else { throw CommandError.invalidArgument("Repeated --find") }
                find = value
            case "--kinds":
                let names = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                let parsed = names.compactMap(ProbeSearch.Kind.init(rawValue:))
                guard parsed.count == names.count else { throw CommandError.invalidArgument("Unknown probe search kind") }
                kinds = Set(parsed); hasKinds = true
            case "--part": parts.append(value)
            case "--line":
                guard let number = Int(value), number > 0 else { throw CommandError.invalidArgument("Invalid BOM line number") }
                lines.append(number)
            default:
                guard bom == nil else { throw CommandError.invalidArgument("Repeated --bom") }
                bom = value
            }
        default: remaining.append(argument)
        }
    }
    guard (bom == nil) == lines.isEmpty else { throw CommandError.invalidArgument("--bom requires --line and --line requires --bom") }
    guard !remaining.contains("--net") || (parts.isEmpty && bom == nil) else {
        throw CommandError.invalidArgument("Use --net or component selection")
    }
    guard find != nil || (!hasKinds && !matchCase && !wholeWord) else { throw CommandError.invalidArgument("Search options require --find") }
    let query = find.map { ProbeSearch.Query(text: $0, kinds: kinds, matchCase: matchCase, wholeWord: wholeWord) }
    try await probe(remaining[...], parts: parts, bom: bom, lines: lines, query: query)
}

func probeReferences(_ parts: [String], bom: String?, lines: [Int], project: ProjectSession, compiled: CompiledProject) throws -> [String] {
    guard let bom else { return parts }
    let table = BomTable(bom: try project.bom(at: bom).bom, parts: VariantMatrix(variants: project.projectVariants, compiled: compiled))
    guard lines.allSatisfy({ number in table.lines.contains { $0.number == number } }) else {
        throw CommandError.invalidArgument("Unknown BOM line number")
    }
    return parts + table.probeReferences(Set(table.lines.filter { lines.contains($0.number) }.map(\.id)), in: compiled)
}

/// Query and preview timing shared by net and component probes.
struct ProbeTimings: Codable {
    /// Open and first compile (parsing, PCB load); then the probe query on the warm compiled project.
    var openAndCompileMS, warmCompileMS, probeMS: Double
    /// The first `tiles` tiles rendered concurrently at `tileWidth`x`tileHeight` px, scenes built (first) and shared (warm).
    var firstTilesColdMS, firstTilesWarmMS: Double
    var tiles, tileWidth, tileHeight: Int
    /// Warm compile + probe + first tiles with shared scenes: what opening the modal costs once the project is open.
    var modalOpenMS: Double
}

/// One tile image, off the caller's actor: its scene from the project session, then the probe renderer.
func probeTile(_ project: ProjectSession, _ tile: NetProbe.Tile, variant: String?, width: Int, height: Int) async throws -> CGImage {
    let scene = try await project.scene(for: tile, variant: variant).scene
    let view = NetProbeRenderer.view(tile.bounds, width: width, height: height, minimumSpan: tile.kind == .sheet ? 10_000_000 : 3_000_000)
    return try NetProbeRenderer.image(scene: scene, highlight: tile.identities, layer: tile.layer, view: view, width: width, height: height, componentArtwork: tile.side != nil, planes: tile.planes)
}

func probe(_ arguments: ArraySlice<String>, parts: [String] = [], bom: String? = nil, lines: [Int] = [], query: ProbeSearch.Query? = nil) async throws {
    let arguments = parse(arguments, options: ["--net", "--variant", "--render"], flags: ["--time", "--destinations"])
    guard arguments.options["--net"] != nil || !parts.isEmpty || bom != nil else { fail(usage) }
    let variant = arguments.options["--variant"]
    var start = ContinuousClock.now
    let project = try await ProjectSession.open(arguments.file)
    var snapshot = try await project.snapshot(variant: variant)
    let openMS = CompiledProject.ms(since: start)
    start = ContinuousClock.now
    snapshot = try await project.snapshot(variant: variant)
    let compiled = snapshot.compiled
    let warmMS = CompiledProject.ms(since: start)
    start = ContinuousClock.now
    let references = try probeReferences(parts, bom: bom, lines: lines, project: project, compiled: compiled)
    let result = if let name = arguments.options["--net"] { compiled.probe(net: name) } else { compiled.probe(parts: references) }
    guard let result else {
        if let name = arguments.options["--net"] { fail("swiftium: no net named \(name)", code: 1) }
        throw CommandError.invalidArgument("No matching components")
    }
    let probeMS = CompiledProject.ms(since: start)
    // The Design Probe's BOM and Variant Manager cards of a component probe.
    let destinations = arguments.flags.contains("--destinations") && !result.components.isEmpty
        ? try await project.probeDestinations(result.components, in: snapshot) : nil
    var search: ProbeSearch.Result?
    if let query {
        let index = try await project.probeSearchIndex(for: snapshot)
        search = try index.matches(query, tiles: result.tiles, snapshot: snapshot.id)
    }
    // The modal's first screen: about eight 320x200 pt tiles at 2x.
    let (count, width, height) = (min(8, result.tiles.count), 640, 400)
    func renderFirst() async throws -> Double {
        let start = ContinuousClock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for tile in result.tiles.prefix(count) { group.addTask { _ = try await probeTile(project, tile, variant: variant, width: width, height: height) } }
            try await group.waitForAll()
        }
        return CompiledProject.ms(since: start)
    }
    var timings: ProbeTimings?
    if arguments.flags.contains("--time") {
        let cold = try await renderFirst(), warm = try await renderFirst()
        timings = .init(openAndCompileMS: openMS, warmCompileMS: warmMS, probeMS: probeMS, firstTilesColdMS: cold, firstTilesWarmMS: warm,
                        tiles: count, tileWidth: width, tileHeight: height, modalOpenMS: warmMS + probeMS + warm)
    }
    if let directory = arguments.options["--render"] {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for (i, tile) in result.tiles.enumerated() {
            let image = try await probeTile(project, tile, variant: variant, width: width, height: height)
            let file = URL(filePath: directory).appending(path: String(format: "%02d-%@.png", i, tile.title.filter { $0.isLetter || $0.isNumber || $0 == "-" }))
            try SafeWrite.write(NetProbeRenderer.png(image), to: file)
        }
    }
    if arguments.json {
        struct Output: Codable { var probe: NetProbe; var timings: ProbeTimings?; var search: ProbeSearch.Result?; var destinations: ProbeDestinations? }
        var probe = result
        probe.key = stableKey(probe.key); probe.memberKeys = probe.memberKeys.map(stableKey)
        return print(try jsonLine(Output(probe: probe, timings: timings, search: search, destinations: destinations)))
    }
    func mil(_ v: Int64) -> String { String(format: "%.0f", Double(v) / 10_000) }
    print("\(result.net): \(result.pins) pins, \(result.sheets) sheets, \(result.layers) PCB layers" + (result.pcbNets.isEmpty ? "" : "  PCB: " + result.pcbNets.joined(separator: ", ")))
    if result.components.isEmpty {
        if !result.aliases.isEmpty { print("aliases: " + result.aliases.joined(separator: ", ")) }
    } else {
        if !result.comments.isEmpty { print("comments: " + result.comments.joined(separator: ", ")) }
        if !result.footprints.isEmpty { print("footprints: " + result.footprints.joined(separator: ", ")) }
    }
    for tile in result.tiles {
        let b = tile.bounds
        let unit = result.components.isEmpty ? (tile.kind == .sheet ? "pins" : "primitives") : "components"
        print("\(tile.kind.rawValue) \(tile.title): \(tile.members) \(unit), bounds \(mil(b.minX)),\(mil(b.minY)) .. \(mil(b.maxX)),\(mil(b.maxY)) mil")
    }
    if let destinations {
        for row in destinations.bom { print("bom \(URL(filePath: row.bom).lastPathComponent) line \(row.number): \(row.designators.joined(separator: ", ")) ×\(row.quantity)" + (row.derived ? " (not in BomDoc)" : "")) }
        if let reason = destinations.bomUnavailable { print("bom: " + reason) }
        for row in destinations.variants { print("variant \(destinations.variant ?? "Base") \(row.designator) \(row.sheet): " + (row.fitting?.label ?? "Fitted") + (row.alternate.map { " · " + $0 } ?? "")) }
        if let reason = destinations.variantsUnavailable { print("variants: " + reason) }
    }
    if let search {
        print("Find: \(search.total) objects")
        for tile in search.tiles { print("\(tile.id): \(tile.count) matches") }
        for group in search.elsewhere { print("elsewhere \(group.name): \(group.count) matches") }
    }
    if let t = timings {
        print(String(format: "Timing: open+compile %.1f ms; warm compile %.2f ms; probe %.2f ms; first %d tiles (%dx%d px) %.1f ms cold scenes, %.1f ms shared scenes; modal open %.1f ms",
                     t.openAndCompileMS, t.warmCompileMS, t.probeMS, t.tiles, t.tileWidth, t.tileHeight, t.firstTilesColdMS, t.firstTilesWarmMS, t.modalOpenMS))
    }
}
