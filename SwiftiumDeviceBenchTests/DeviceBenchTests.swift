import Foundation
import Testing
import SwiftiumBench

/// The script bundles private samples into this test target, never the shipping app.
private final class BenchBundle {}
private let bundled = Bundle(for: BenchBundle.self).resourceURL!.appending(path: "Corpus")
/// Nil when no scripted run bundled a selection.
private let manifest = (try? String(contentsOf: bundled.appending(path: "manifest.txt"), encoding: .utf8))
    .map { $0.split(whereSeparator: \.isNewline).map(String.init) }
private let selection = manifest ?? []

/// The benchmark scheme and script require a selection, so missing inputs fail instead of skipping.
private let required = ProcessInfo.processInfo.environment["SWIFTIUM_BENCH_REQUIRED"] == "1"

@Test func scriptedRunHasASelection() throws {
    if !required && manifest == nil { try Test.cancel("nothing bundled; run tools/ios-bench.sh") }
    let manifest = try #require(manifest, "Corpus/manifest.txt missing or unreadable")
    #expect(!manifest.isEmpty, "Corpus/manifest.txt selects no files")
}

/// A selected file must be bundled; a scripted run never skips one.
private func benchFile(_ path: String) throws -> URL {
    let url = bundled.appending(path: path)
    try #require(FileManager.default.fileExists(atPath: url.path), "\(path) selected but not bundled")
    return url
}

// shortcut: measures file reading only; wire the full G1 harness before claiming device gate results.
@Test(arguments: selection)
func benchFileRead(_ path: String) throws {
    let file = try benchFile(path)
    var data = Data()
    let elapsed = try ContinuousClock().measure { data = try Data(contentsOf: file) }
    let record = BenchRecord(
        date: Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down)),  // ISO 8601 keeps whole seconds
        commit: ProcessInfo.processInfo.environment["SWIFTIUM_COMMIT"] ?? "unknown",
        file: file.lastPathComponent, fileSHA256: BenchHistory.sha256(of: data),
        metric: "file.read", value: elapsed / .milliseconds(1), unit: "ms")

    let history = FileManager.default.temporaryDirectory
        .appending(path: UUID().uuidString).appending(path: "history.jsonl")
    defer { try? FileManager.default.removeItem(at: history.deletingLastPathComponent()) }
    try BenchHistory.append([record], to: history)
    #expect(try BenchHistory.read(history) == [record])
    print("BENCH " + (try BenchHistory.line(record)))
}

import SwiftiumDerived
import SwiftiumRender
import AltiumFormats
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Runs the real retained GPU renderer on the selected device, at its native display dimensions.
/// Missing GPU is a failure for a scripted run; no fallback substitutes CPU time for GPU time.
@Test(arguments: selection)
@MainActor func benchPCBRendering(_ path: String) async throws {
    let file = try benchFile(path)
    let scene = try await Task.detached { PCBScene(board: try await PcbDocument(contentsOf: file).board) }.value
    #if os(iOS)
    let size = UIScreen.main.nativeBounds.size
    #else
    let screen = try #require(NSScreen.main)
    let size = CGSize(width: screen.frame.width*screen.backingScaleFactor, height: screen.frame.height*screen.backingScaleFactor)
    #endif
    let width = Int(size.width), height = Int(size.height)
    let b = scene.bounds
    let view = PCBViewState(center:b.center,
                            ticksPerPixel:max(1,max(b.width/Double(width),b.height/Double(height))*1.1))
    let report = try PCBRendering.benchmark(scene:scene,view:view,width:width,height:height,frames:240,backend:.metal)
    let encoder = JSONEncoder();encoder.outputFormatting=[.sortedKeys]
    var metadata = try #require(JSONSerialization.jsonObject(with: encoder.encode(report)) as? [String: Any])
    metadata["file"] = path
    metadata["fileSHA256"] = BenchHistory.sha256(of: try Data(contentsOf: file))
    metadata["machine"] = Machine.model
    metadata["os"] = ProcessInfo.processInfo.operatingSystemVersionString
    metadata["configuration"] = Machine.config
    metadata["commit"] = ProcessInfo.processInfo.environment["SWIFTIUM_COMMIT"] ?? "unknown"
    if let memory = Machine.footprint() { metadata["processFootprintBytes"] = memory.current; metadata["lifetimePeakBytes"] = memory.peak }
    let json = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
    print("RENDER_BENCH " + String(decoding:json,as:UTF8.self))
    let destination=FileManager.default.temporaryDirectory.appendingPathComponent("render-\(file.lastPathComponent).json")
    try json.write(to:destination,options:.atomic)
    #expect(report.frames==240)
    #expect(report.gpuP99Milliseconds != nil,"GPU timestamps were unavailable; GPU timing remains unproven")
}

import SwiftiumSTEP
import Metal

/// Actual on-device STEP transfer, retained native mesh upload and cold/warm GPU snapshots.
/// These offscreen checks do not substitute for touch/presentation or sustained-frame gates.
@Test(arguments: selection)
@MainActor func benchEmbeddedSTEPRendering(_ path: String) async throws {
    let file = try benchFile(path)
    let document = try await PcbDocument(contentsOf:file)
    let baseline = Machine.footprint()?.current
    let start = ContinuousClock.now
    let source = try await PCB3DLoader.build(document:document)
    let buildMilliseconds = (ContinuousClock.now-start) / .milliseconds(1)
    #expect(!source.models.isEmpty,"Selected STEP board produced no real model instances")
    let device = try #require(MTLCreateSystemDefaultDevice(),"STEP rendering requires the device GPU")
    let nativeStart = ContinuousClock.now
    let renderer = try MetalPCB3DRenderer(scene:source,device:device)
    let nativeMilliseconds = (ContinuousClock.now-nativeStart) / .milliseconds(1)
    var camera = PCB3DViewState(); camera.reset(radius:source.radiusMillimetres)
    var durations: [Double] = []
    var captures: [Data] = []
    for frame in 0..<4 {
        camera.orbit(dx:frame == 0 ? 0 : 0.15,dy:0)
        // Offscreen frame including readback (single-sampled, unlike the 4x MSAA canvas).
        let frameStart = ContinuousClock.now
        captures.append(try renderer.png(frame:.init(view:camera),width:1024,height:768))
        durations.append((ContinuousClock.now-frameStart) / .milliseconds(1))
    }
    #expect(captures[0] != captures[1],"Orbiting must change the rendered STEP view")
    let unique = Dictionary(grouping:source.models,by:{ ObjectIdentifier($0.geometry) }).values.compactMap(\.first)
    var metadata: [String:Any] = ["file":path,"fileSHA256":BenchHistory.sha256(of:try Data(contentsOf:file)),
        "machine":Machine.model,"os":ProcessInfo.processInfo.operatingSystemVersionString,"configuration":Machine.config,
        "commit":ProcessInfo.processInfo.environment["SWIFTIUM_COMMIT"] ?? "unknown", "width":1024,"height":768,
        "sceneBuildMilliseconds":buildMilliseconds,"metalUploadMilliseconds":nativeMilliseconds,
        "coldFrameMilliseconds":durations[0],"warmFrameMedianMilliseconds":durations.dropFirst().sorted()[1],
        "stepInstances":source.models.count,"uniqueSTEPModels":unique.count,
        "uniqueSTEPGeometryBytes":unique.reduce(0) { $0+$1.geometry.byteCount },
        "instancedTriangles":source.models.reduce(0) { $0+$1.geometry.indices.count/3 },"issues":source.issues]
    if let memory = Machine.footprint() {
        metadata["processFootprintBytes"] = memory.current; metadata["lifetimePeakBytes"] = memory.peak
        if let baseline { metadata["footprintDeltaBytes"] = memory.current-baseline }
    }
    let json = try JSONSerialization.data(withJSONObject:metadata,options:[.sortedKeys])
    print("STEP_BENCH " + String(decoding:json,as:UTF8.self))
    let destination = FileManager.default.temporaryDirectory.appendingPathComponent("step-\(file.lastPathComponent)")
    try json.write(to:destination.appendingPathExtension("json"),options:.atomic)
    try captures[0].write(to:destination.appendingPathExtension("png"),options:.atomic)
}
