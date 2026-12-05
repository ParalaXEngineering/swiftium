import Foundation
import Metal
import SwiftiumDerived
import SwiftiumModel
import Testing
@testable import SwiftiumRender

@MainActor private final class GlyphGate {
    private(set) var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async { entered = true; guard !released else { return }; await withCheckedContinuation { continuation = $0 } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
/// A hang guard, not a speed bound: 15 s was missed at a load average of 500 (full SwiftPM run, 2026-11-07).
@MainActor private func glyphUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(120)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
    try #require(condition())
}
private func glyphScene(_ count: Int = 100) -> (scene: PCBScene, view: PCBViewState, width: Int, height: Int) {
    let document = DocumentID(), rows = (count + 9) / 10
    let objects = (0..<count).map { index in
        let position = index * 37 % count
        return PCBSceneObject(identity: .schematic(SchematicNodeID(document, UInt32(index))!), layer: .schematic,
            geometry: .text(.init(anchor: .init(x: Double(position % 10) * 2_000_000, y: Double(position / 10) * 1_500_000), height: 1_000_000,
                strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: String(format: "R%02d", index), justification: 0)), color: .init(red: 0, green: 0, blue: 0))
    }
    return (.init(objects: objects, semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 20_000_000, maxY: Double(rows) * 1_500_000), document: document),
        .init(center: .init(x: 9_000_000, y: Double(rows - 1) * 750_000), ticksPerPixel: 20_000), 1100, max(200, rows * 75 + 50))
}
@MainActor private func glyphFrame(_ renderer: MetalPCBRenderer, _ view: PCBViewState, width: Int = 300, height: Int = 200) throws -> (bytes: Data, milliseconds: Double) {
    let target = try renderer.makeTarget(width: width, height: height)
    var style = PCBRenderStyle(); style.background = .init(1, 1, 1, 1)
    let frame = try renderer.draw(to: target, view: view, style: style)
    frame.commandBuffer.commit(); frame.commandBuffer.waitUntilCompleted()
    try #require(frame.commandBuffer.status == .completed)
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    target.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    return (Data(bytes), frame.cpuEncodeMilliseconds)
}
private func glyphCell(_ bytes: Data, index: Int, width: Int, height: Int, count: Int) -> Data {
    let position = index * 37 % count, rows = (count + 9) / 10
    let x = width / 2 + (position % 10) * 100 - 450
    let y = Int(Double(height) / 2 - Double(position / 10) * 75 + Double(rows - 1) * 37.5)
    var result = Data()
    for row in max(0, y - 60)..<min(height, y + 5) {
        let start = (row * width + max(0, x - 2)) * 4, end = (row * width + min(width, x + 96)) * 4
        result.append(bytes[start..<end])
    }
    return result
}
private func oneGlyphScene(_ text: SceneText, alpha: Float = 1, darken: Bool = false) -> PCBScene {
    let document = DocumentID()
    var object = PCBSceneObject(identity: .schematic(SchematicNodeID(document, 0)!), layer: .schematic, geometry: .text(text), color: .init(red: 1, green: 0, blue: 0, alpha: alpha))
    if darken { object.blendMode = .darken }
    return .init(objects: [object], semanticLayers: [.schematic], bounds: .init(minX: -2_000_000, minY: -2_000_000, maxX: 2_000_000, maxY: 2_000_000), document: document)
}

@Test func boundedOutlineSharesExportGeometryAndRejectsTinyWorkBudgets() throws {
    for mode in 0..<4 {
        var text = SceneText(anchor: .init(x: 0, y: 0), height: 1_000_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "B8", justification: 0)
        if mode == 1 { text.rotation = 37; text.mirrored = true }
        if mode == 2 { text.clipBounds = .init(minX: 0, minY: 0, maxX: 900_000, maxY: 800_000) }
        if mode == 3 { text.underline = true }
        let expected = try #require(text.outlineMesh())
        let actual = try #require(text.limitedOutlineMesh(glyphs: 128, points: 4096, work: 1 << 20))
        #expect(actual.mesh.vertices == expected.mesh.vertices && actual.mesh.indices == expected.mesh.indices && actual.rings == expected.rings)
        #expect(text.limitedOutlineMesh(glyphs: 1, points: 4096, work: 1 << 20) == nil)
        #expect(text.limitedOutlineMesh(glyphs: 128, points: 1, work: 1 << 20) == nil)
        #expect(text.limitedOutlineMesh(glyphs: 128, points: 4096, work: 1) == nil)
    }
}

@MainActor @Test(arguments: [false, true]) func interactiveAtlasAndReadyVectorsPreserveSingleOpacity(darken: Bool) async throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; glyph opacity unproven") }
    let text = SceneText(anchor: .init(x: 0, y: 0), height: 1_000_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "OO", justification: 0)
    let scene = oneGlyphScene(text, alpha: 0.4, darken: darken), renderer = try MetalPCBRenderer(scene: scene, textPreparation: .interactive), gate = GlyphGate()
    defer { gate.release() }
    renderer.glyphPreparationCheckpoint = { await gate.pause() }
    let view = PCBViewState(center: .init(x: 0, y: 0), ticksPerPixel: 20_000)
    let pending = try glyphFrame(renderer, view)
    let green = stride(from: 1, to: pending.bytes.count, by: 4).map { pending.bytes[$0] }.min()!
    #expect(green >= 145 && green <= 165 && renderer.lastTextureTexts == 1 && renderer.lastVectorTexts == 0)
    try await glyphUntil { gate.entered }; gate.release()
    try await glyphUntil { renderer.glyphCompletionCount == 1 }
    let ready = try glyphFrame(renderer, view), reference = try glyphFrame(MetalPCBRenderer(scene: scene), view)
    #expect(renderer.lastVectorTexts == 1 && renderer.lastTextureTexts == 0 && ready.bytes == reference.bytes)
    var boundary = view; boundary.ticksPerPixel = 1_000_000 / 48.0000001
    let edge = try glyphFrame(renderer, boundary)
    let edgeGreen = stride(from: 1, to: edge.bytes.count, by: 4).map { edge.bytes[$0] }.min()!
    #expect(edgeGreen >= 145 && edgeGreen <= 165 && renderer.lastVectorTexts == 0 && renderer.lastAtlasFallbackTexts == 0)
}

@MainActor @Test(arguments: [0, 1, 2, 3]) func interactiveCurvesClipMirrorAndUnderlineMatchSynchronousVectors(mode: Int) async throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; glyph geometry handoff unproven") }
    var text = SceneText(anchor: .init(x: 0, y: 0), height: 1_000_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "B8", justification: 0)
    if mode == 1 { text.rotation = 37; text.mirrored = true }
    if mode == 2 { text.clipBounds = .init(minX: 0, minY: 0, maxX: 900_000, maxY: 800_000) }
    if mode == 3 { text.underline = true }
    let scene = oneGlyphScene(text), renderer = try MetalPCBRenderer(scene: scene, textPreparation: .interactive)
    let view = PCBViewState(center: .init(x: 0, y: 0), ticksPerPixel: 20_000)
    _ = try glyphFrame(renderer, view)
    try await glyphUntil { renderer.glyphCompletionCount == 1 }
    let ready = try glyphFrame(renderer, view), reference = try glyphFrame(MetalPCBRenderer(scene: scene), view)
    #expect(renderer.lastVectorTexts == 1 && ready.bytes == reference.bytes)
}

@MainActor @Test(arguments: ["🙂", "  "]) func interactiveBitmapGlyphsAndSpacesKeepTheirAtlasAndUnderline(value: String) async throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; bitmap glyph/underline fallback unproven") }
    var text = SceneText(anchor: .init(x: 0, y: 0), height: 1_000_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: value, justification: 0)
    text.underline = true
    let scene = oneGlyphScene(text), renderer = try MetalPCBRenderer(scene: scene, textPreparation: .interactive)
    let view = PCBViewState(center: .init(x: 0, y: 0), ticksPerPixel: 20_000)
    let actual = try glyphFrame(renderer, view), reference = try glyphFrame(MetalPCBRenderer(scene: scene), view)
    #expect(actual.bytes == reference.bytes && renderer.lastVectorTexts == 0)
    #expect(renderer.glyphWorkerStartCount == 0)
    #expect(stride(from: 1, to: actual.bytes.count, by: 4).contains { actual.bytes[$0] < 240 })
}

@MainActor @Test(.timeLimit(.minutes(3))) func interactive100LabelEncodeTiming() async throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; interactive text timing unmeasured") }
    let f = glyphScene(), synchronous = try MetalPCBRenderer(scene: f.scene)
    let oldCold = try glyphFrame(synchronous, f.view, width: f.width, height: f.height)
    let renderer = try MetalPCBRenderer(scene: f.scene, textPreparation: .interactive), gate = GlyphGate()
    defer { gate.release() }
    renderer.glyphPreparationCheckpoint = { await gate.pause() }
    let cold = try glyphFrame(renderer, f.view, width: f.width, height: f.height)
    #expect(renderer.lastTextureTexts == 100 && renderer.lastVectorTexts == 0 && renderer.glyphCacheBytes == 0)
    try await glyphUntil { gate.entered }; gate.release()
    let deadline = ContinuousClock.now + .seconds(120)
    var ready = cold
    repeat {
        try await Task.sleep(for: .milliseconds(2))
        ready = try glyphFrame(renderer, f.view, width: f.width, height: f.height)
    } while renderer.lastVectorTexts < 100 && ContinuousClock.now < deadline
    #expect(renderer.lastVectorTexts == 100 && renderer.lastTextureTexts == 0 && renderer.glyphFailureCount == 0)
    #expect(ready.bytes == oldCold.bytes)
    print("100 labels/300 atlas glyphs, Debug CPU encode: synchronous cold \(oldCold.milliseconds) ms; interactive first \(cold.milliseconds) ms; final vector \(ready.milliseconds) ms; batches \(renderer.glyphWorkerStartCount), cache \(renderer.glyphCacheBytes) bytes")
}

@MainActor @Test(.timeLimit(.minutes(3))) func interactiveGlyphAtlasRangesSurviveSpatialPermutationAndMixedReadiness() async throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; interactive glyph visibility unproven") }
    let f = glyphScene(), renderer = try MetalPCBRenderer(scene: f.scene, textPreparation: .interactive)
    let first = GlyphGate(), later = GlyphGate(); defer { first.release(); later.release() }
    renderer.glyphPreparationCheckpoint = { await first.pause() }
    var redraws = 0
    let token = UUID(); renderer.observeTextPreparation(id: token, owner: first) { redraws += 1 }
    defer { renderer.removeTextPreparationObserver(id: token) }
    let cold = try glyphFrame(renderer, f.view, width: f.width, height: f.height)
    #expect(renderer.lastTextureTexts == 100 && renderer.lastVectorTexts == 0 && renderer.lastAtlasFallbackTexts == 100)
    #expect(renderer.glyphCacheBytes == 0 && renderer.pendingGlyphCount <= 4)
    try await glyphUntil { first.entered }
    let reference = try MetalPCBRenderer(scene: f.scene)
    let vector = try glyphFrame(reference, f.view, width: f.width, height: f.height)
    renderer.glyphPreparationCheckpoint = { await later.pause() }
    first.release(); try await glyphUntil { renderer.glyphCompletionCount == 1 }
    #expect(redraws == 1)
    let mixed = try glyphFrame(renderer, f.view, width: f.width, height: f.height)
    #expect(renderer.lastVectorTexts == 4 && renderer.lastTextureTexts == 96)
    for index in [0, 1, 2, 3] { #expect(glyphCell(mixed.bytes, index: index, width: f.width, height: f.height, count: 100) == glyphCell(vector.bytes, index: index, width: f.width, height: f.height, count: 100)) }
    for index in [4, 13, 57, 99] { #expect(glyphCell(mixed.bytes, index: index, width: f.width, height: f.height, count: 100) == glyphCell(cold.bytes, index: index, width: f.width, height: f.height, count: 100)) }
    try await glyphUntil { later.entered }
    var small = f.view; small.ticksPerPixel = 200_000
    _ = try glyphFrame(renderer, small, width: f.width, height: f.height)
    #expect(renderer.lastVectorTexts == 0 && renderer.pendingGlyphCount <= 4 && renderer.glyphWorkerStartCount == 2)
    later.release(); try await glyphUntil { renderer.glyphCompletionCount == 2 }
    _ = try glyphFrame(renderer, small, width: f.width, height: f.height)
    #expect(renderer.pendingGlyphCount == 0 && renderer.glyphWorkerStartCount == 2)
}

@MainActor @Test(.timeLimit(.minutes(3))) func interactivePNGIsSynchronousWhilePreparationIsSuspendedAndObserversAreTokenOwned() async throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; interactive PNG unproven") }
    let f = glyphScene(10), renderer = try MetalPCBRenderer(scene: f.scene, textPreparation: .interactive), gate = GlyphGate()
    defer { gate.release() }
    renderer.glyphPreparationCheckpoint = { await gate.pause() }
    var oldRedraws = 0, newRedraws = 0
    let old = UUID(), new = UUID()
    renderer.observeTextPreparation(id: old, owner: gate) { oldRedraws += 1 }
    _ = try glyphFrame(renderer, f.view, width: f.width, height: f.height)
    try await glyphUntil { gate.entered }
    let expected = try MetalPCBRenderer(scene: f.scene).png(view: f.view, width: f.width, height: f.height)
    let actual = try renderer.png(view: f.view, width: f.width, height: f.height)
    #expect(actual == expected && renderer.lastVectorTexts == 10 && renderer.glyphWorkerStartCount == 1)
    renderer.observeTextPreparation(id: new, owner: gate) { newRedraws += 1 }
    var abandoned: GlyphGate? = GlyphGate()
    renderer.observeTextPreparation(id: UUID(), owner: abandoned!) { oldRedraws += 100 }
    abandoned = nil
    renderer.removeTextPreparationObserver(id: old); renderer.removeTextPreparationObserver(id: old)
    #expect(renderer.textObserverCount == 1)
    gate.release(); try await glyphUntil { renderer.glyphCompletionCount == 1 }
    #expect(oldRedraws == 0 && newRedraws == 1)
    renderer.removeTextPreparationObserver(id: new)
    #expect(renderer.textObserverCount == 0)
}

@MainActor @Test(.timeLimit(.minutes(3))) func interactiveGlyphBudgetAndTinyCacheSettleWithoutReadmissionLoops() async throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; glyph budgets unproven") }
    let f = glyphScene(20), baseline = try MetalPCBRenderer(scene: f.scene)
    _ = try glyphFrame(baseline, f.view, width: f.width, height: f.height)
    let cost = baseline.glyphCacheBytes / 20
    try #require(cost > 0)
    let renderer = try MetalPCBRenderer(scene: f.scene, textPreparation: .interactive)
    renderer.glyphLimits.cacheBytes = cost * 2
    let deadline = ContinuousClock.now + .seconds(120)
    repeat {
        _ = try glyphFrame(renderer, f.view, width: f.width, height: f.height)
        try await Task.sleep(for: .milliseconds(2))
    } while renderer.pendingGlyphCount != 0 && ContinuousClock.now < deadline
    try #require(renderer.pendingGlyphCount == 0)
    let started = renderer.glyphWorkerStartCount
    for _ in 0..<12 { _ = try glyphFrame(renderer, f.view, width: f.width, height: f.height) }
    #expect(renderer.glyphWorkerStartCount == started && started <= 5)
    #expect(renderer.glyphCacheBytes <= cost * 2 && renderer.lastVectorTexts < 20 && renderer.lastTextureTexts > 0)
    let failed = try MetalPCBRenderer(scene: f.scene, textPreparation: .interactive)
    failed.glyphLimits.points = 1; failed.glyphLimits.failures = 1
    let failureDeadline = ContinuousClock.now + .seconds(120)
    repeat {
        _ = try glyphFrame(failed, f.view, width: f.width, height: f.height)
        try await Task.sleep(for: .milliseconds(2))
    } while failed.pendingGlyphCount != 0 && ContinuousClock.now < failureDeadline
    try #require(failed.pendingGlyphCount == 0)
    let failedStarted = failed.glyphWorkerStartCount
    for _ in 0..<12 { _ = try glyphFrame(failed, f.view, width: f.width, height: f.height) }
    #expect(failed.glyphFailureCount == 1 && failed.glyphWorkerStartCount == failedStarted && failedStarted <= 5 && failed.glyphCacheBytes == 0)
    #expect(failed.lastTextureTexts == 20 && failed.lastVectorTexts == 0)
    let disabled = try MetalPCBRenderer(scene: f.scene, textPreparation: .interactive)
    disabled.glyphLimits.cacheBytes = 0
    for _ in 0..<4 { _ = try glyphFrame(disabled, f.view, width: f.width, height: f.height) }
    #expect(disabled.glyphWorkerStartCount == 0 && disabled.lastTextureTexts == 20 && disabled.glyphCacheBytes == 0)
}

@MainActor @Test(arguments: [0, 1]) func interactiveFailureHistoryNeverBlocksNewVisibleValidText(failureCapacity: Int) async throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; failure admission unproven") }
    let document = DocumentID()
    let objects = [String(repeating: "O", count: 129), "O"].enumerated().map { index, value in
        PCBSceneObject(identity: .schematic(SchematicNodeID(document, UInt32(index))!), layer: .schematic,
            geometry: .text(.init(anchor: .init(x: Double(index) * 200_000_000, y: 0), height: 1_000_000, strokeWidth: 0,
                rotation: 0, mirrored: false, kind: 1, font: "Arial", text: value, justification: 0)), color: .init(red: 0, green: 0, blue: 0))
    }
    let scene = PCBScene(objects: objects, semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 202_000_000, maxY: 1_000_000), document: document)
    let renderer = try MetalPCBRenderer(scene: scene, textPreparation: .interactive)
    renderer.glyphLimits.failures = failureCapacity
    var view = PCBViewState(center: .init(x: 0, y: 0), ticksPerPixel: 20_000)
    _ = try glyphFrame(renderer, view)
    try await glyphUntil { renderer.glyphCompletionCount == 1 }
    _ = try glyphFrame(renderer, view)
    let attempts = renderer.glyphWorkerStartCount
    for _ in 0..<8 { _ = try glyphFrame(renderer, view) }
    #expect(renderer.glyphFailureCount <= failureCapacity && renderer.glyphWorkerStartCount == attempts && renderer.lastTextureTexts == 1)
    view.center.x = 200_000_000
    _ = try glyphFrame(renderer, view)
    try await glyphUntil { renderer.glyphCompletionCount == 2 }
    _ = try glyphFrame(renderer, view)
    #expect(renderer.lastVectorTexts == 1 && renderer.lastTextureTexts == 0 && renderer.glyphWorkerStartCount == attempts + 1)
}

@MainActor @Test func cachedGlyphEvictionLeavesAnEncodedFrameValid() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; in-flight glyph retention unproven") }
    let f = glyphScene(10), renderer = try MetalPCBRenderer(scene: f.scene)
    let expected = try glyphFrame(renderer, f.view, width: f.width, height: f.height).bytes
    let target = try renderer.makeTarget(width: f.width, height: f.height)
    var style = PCBRenderStyle(); style.background = .init(1, 1, 1, 1)
    let frame = try renderer.draw(to: target, view: f.view, style: style)
    renderer.glyphLimits.cacheBytes = 0
    #expect(renderer.glyphCacheBytes == 0)
    frame.commandBuffer.commit(); frame.commandBuffer.waitUntilCompleted()
    #expect(frame.commandBuffer.status == .completed)
    var pixels = [UInt8](repeating: 0, count: f.width * f.height * 4)
    target.getBytes(&pixels, bytesPerRow: f.width * 4, from: MTLRegionMake2D(0, 0, f.width, f.height), mipmapLevel: 0)
    #expect(Data(pixels) == expected)
}
