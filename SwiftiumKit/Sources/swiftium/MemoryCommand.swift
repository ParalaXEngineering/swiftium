import CoreGraphics
import Darwin
import Foundation
import SwiftiumBench
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession

/// `memory <PrjPcb> [--nets 20] [--rounds 2] [--tile-limit-mb 64] [--json]`: the app's memory pattern without the app, in
/// rounds. Each round opens every sheet and the PCB as tabs would (scenes, picker), probes the most connected nets with
/// their tiles in a byte-bounded tile cache, then closes everything and evicts as memory pressure does. Reports the bytes the allocator holds live (what eviction frees) and the physical footprint (what
/// iOS limits count; the allocator keeps freed pages for reuse, so it stays at its peak, but a second round reuses them).
func memory(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(arguments, options: ["--nets", "--tile-limit-mb", "--rounds"])
    func number(_ option: String, _ fallback: Int, least: Int) -> Int {
        guard let text = arguments.options[option] else { return fallback }
        guard let value = Int(text), value >= least else { fail("swiftium: \(option) takes a whole number of at least \(least), not \(text)") }
        return value
    }
    let count = number("--nets", 20, least: 0), limit = number("--tile-limit-mb", 64, least: 1) << 20, rounds = number("--rounds", 2, least: 1)
    struct Step: Codable { var step: String; var liveMB, footprintMB, peakMB, tileCacheMB, sceneCacheMB: Double }
    var steps: [Step] = []
    let project = try await ProjectSession.open(arguments.file)
    var tiles = ByteLRU<String, CGImage>(limit: limit)
    func mark(_ name: String) async {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        let f = Machine.footprint() ?? (0, 0), mb = { (bytes: Int) in Double(bytes) / 1_048_576 }
        steps.append(.init(step: name, liveMB: mb(Int(stats.size_in_use)), footprintMB: mb(f.current), peakMB: mb(f.peak),
                           tileCacheMB: mb(tiles.bytes), sceneCacheMB: mb(await project.sceneBytes)))
    }
    await mark("start")
    var compiled = try await project.compiled()
    await mark("open + compile")
    // The most connected nets: the most tiles.
    let nets = compiled.nets.indices.sorted { compiled.nets[$0].members.count > compiled.nets[$1].members.count }.prefix(count).map { compiled.nets[$0].name }
    for round in 1...rounds {
        for sheet in project.sheets { _ = try await project.sheetScene(at: sheet.path, variant: nil) }
        if let pcb = project.mainPCB { _ = try await project.pcbPicker(at: pcb.path) }
        await mark("round \(round): every sheet and the PCB shown")
        var rendered = 0
        for net in nets {
            guard let probe = compiled.probe(net: net) else { continue }
            for tile in probe.tiles {
                let scene = try await project.scene(for: tile, variant: nil)
                let key = probe.tileKey(scene: scene.key, tile: tile.id, width: 640, height: 400)
                if tiles[key] != nil { continue }
                let image = try await probeTile(project, tile, variant: nil, width: 640, height: 400)
                tiles.insert(image, for: key, bytes: image.bytesPerRow * image.height)
                rendered += 1
            }
        }
        await mark("round \(round): \(nets.count) nets probed, \(rendered) tiles")
        // Every tab closed and memory pressure: the tile cache and every session no tab shows go.
        tiles.removeAll()
        await project.evict(keeping: [])
        await mark("round \(round): evicted")
        compiled = try await project.compiled()
        await mark("round \(round): recompiled after eviction")
    }
    if arguments.json { return print(try jsonLine(steps)) }
    for s in steps {
        print(String(format: "%@: live %.1f MB, footprint %.1f MB (peak %.1f), tile cache %.1f MB, scene cache %.1f MB",
                     s.step, s.liveMB, s.footprintMB, s.peakMB, s.tileCacheMB, s.sceneCacheMB))
    }
}
