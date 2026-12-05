import Foundation
import Metal
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorSchematic
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorWorkspace

/// A colour override on a real sheet (CW308T): the wire and its halo reach the overlay.
@MainActor @Test func aColourOverridePaintsHalosOnARealSheet() async throws {
    let source = Corpus.root.appending(path: "cw308t-stm32f/design/altium_src")
    guard FileManager.default.fileExists(atPath: source.appending(path: "CW308T_STM32F415.PrjPcb").path) else { try Test.cancel("CW308T missing") }
    let folder = FileManager.default.temporaryDirectory.appending(path: "colour-" + UUID().uuidString)
    try FileManager.default.copyItem(at: source, to: folder)
    defer { try? FileManager.default.removeItem(at: folder) }
    func until(_ done: () -> Bool) async { for _ in 0..<2400 where !done() { try? await Task.sleep(for: .milliseconds(25)) } }
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "CW308T_STM32F415.PrjPcb"))
    await until { model.projects.first?.compiled != nil }
    let project = try #require(model.projects.first)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .schematic })
    model.open(tab)
    let viewer = try #require(model.viewers[tab])
    await until { viewer.scene != nil && viewer.schematic != nil }
    let compiled = try #require(project.compiled)
    let sheet = try #require(viewer.schematic)
    let wire = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.record == .wire && compiled.netKey(at: $0, sheet: tab.file) != nil })
    let key = try #require(compiled.netKey(at: wire, sheet: tab.file))
    model.setColor(SceneColor(red: 1, green: 0, blue: 0), forNet: key, in: project.url)
    let overlay = viewer.controls.netOverlayObjects ?? []
    let halos = overlay.filter { $0.blendMode == .darken }
    #expect(overlay.contains { $0.identity.schematic == wire })
    #expect(!halos.isEmpty, "overlay \(overlay.count), objects(ofNet) \(compiled.objects(ofNet: key, onSheet: tab.file).count)")
    // The canvas's draw: the shown sheet, then the overlay as `CanvasOverlayPublication` builds it, on the GPU; the pale red
    // band reaches the pixels beside the wire.
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; halo pixels unproven") }
    let scene = try #require(viewer.scene)
    guard case let .track(a, b, _)? = halos.first(where: { $0.identity.schematic == wire })?.geometry else { Issue.record("no wire halo"); return }
    let renderer = try MetalPCBRenderer(scene: scene)
    let overlayRenderer = try MetalPCBRenderer(scene: PCBScene(objects: overlay, semanticLayers: scene.layers, bounds: scene.bounds, document: scene.document),
                                               device: renderer.device, objectColors: true, textPreparation: .interactive)
    let view = PCBViewState(center: .init(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), ticksPerPixel: 25_000) // 2.5 mil per pixel
    func pale(_ withOverlay: Bool) throws -> Int {
        let target = try renderer.makeTarget(width: 64, height: 64)
        let frame = try renderer.draw(to: target, view: view, style: PCBRenderStyle(palette: viewer.controls.palette), overlay: withOverlay ? overlayRenderer : nil,
                                      overlayMinimumLineWidth: viewer.controls.netMinimumLineWidth)
        frame.commandBuffer.commit(); frame.commandBuffer.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: 64 * 64 * 4) // BGRA
        target.getBytes(&bytes, bytesPerRow: 64 * 4, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
        return stride(from: 0, to: bytes.count, by: 4).count { bytes[$0 + 2] > 230 && (100...160).contains(bytes[$0 + 1]) && (100...160).contains(bytes[$0]) }
    }
    let before = try pale(false), after = try pale(true)
    #expect(before == 0 && after > 64, "pale red pixels: \(before) without, \(after) with the overlay")
}

/// A bus colour on a real sheet (LimeSDR): the bus lines and their halos reach the overlay.
@MainActor @Test func aBusColourPaintsHalosOnARealSheet() async throws {
    guard let folder = try LimeSDRCopy.make("bus-colour") else { return }
    defer { try? FileManager.default.removeItem(at: folder) }
    func until(_ done: () -> Bool) async { for _ in 0..<12000 where !done() { try? await Task.sleep(for: .milliseconds(25)) } }
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: LimeSDRCopy.project))
    await until { model.projects.first?.compiled != nil }
    let project = try #require(model.projects.first)
    let compiled = try #require(project.compiled)
    let tabs = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.filter { $0.kind == .schematic }
    var found: (DocumentTab, String)?
    for tab in tabs where found == nil {
        if let name = compiled.groups.keys.sorted().first(where: { !compiled.objects(ofGroup: $0, onSheet: tab.file).isEmpty }) { found = (tab, name) }
    }
    let (tab, name) = try #require(found)
    model.open(tab)
    let viewer = try #require(model.viewers[tab])
    await until { viewer.scene != nil && viewer.schematic != nil }
    model.setColor(SceneColor(red: 0, green: 1, blue: 0), forGroup: name, in: project.url)
    let overlay = viewer.controls.netOverlayObjects ?? []
    #expect(overlay.contains { $0.blendMode == .darken }, "group \(name) overlay \(overlay.count) objects \(compiled.objects(ofGroup: name, onSheet: tab.file).count)")
}
