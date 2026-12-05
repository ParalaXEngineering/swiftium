#if os(macOS)
import AppKit
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumApp

/// Opt-in private input; the app test sandbox must have access to both paths.
@MainActor @Test func openRexNativeOwnerSelectionTiming() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let projectPath = environment["SWIFTIUM_SELECTION_TIMING_PROJECT"],
          let sheetPath = environment["SWIFTIUM_SELECTION_TIMING_SHEET"] else {
        try Test.cancel("Set SWIFTIUM_SELECTION_TIMING_PROJECT and SWIFTIUM_SELECTION_TIMING_SHEET for native timing")
    }
    let projectURL = URL(fileURLWithPath: projectPath), sheetURL = URL(fileURLWithPath: sheetPath)
    let model = BoardViewModel()
    await model.openProject(projectURL)
    let project = try #require(model.projects.first)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
        .first { URL(fileURLWithPath: $0.path).standardizedFileURL == sheetURL.standardizedFileURL })
    model.open(tab)
    let viewer = try #require(model.viewers[tab])
    let deadline = ContinuousClock.now + .seconds(120)
    while ContinuousClock.now < deadline && (viewer.scene == nil || model.projects.first?.snapshot == nil) {
        try await Task.sleep(for: .milliseconds(100))
    }
    let scene = try #require(viewer.scene), sheet = try #require(viewer.schematic)
    try #require(model.projects.first?.snapshot != nil)
    try #require(sheet.nodes.count == 9_785, "Expected the owner's OpenRex DDR3 sheet")
    try #require(viewer.onSelect != nil)
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
    let canvas = BoardCanvasView(scene: scene, controls: viewer.controls)
    defer { canvas.stop() }
    canvas.frame = try #require(window.contentView).bounds
    window.contentView?.addSubview(canvas); canvas.layout()
    try #require(window.makeFirstResponder(canvas))
    let clock = ContinuousClock()
    var elapsed: [Double] = []
    for _ in 0..<5 {
        viewer.select(nil)
        try #require(viewer.selection.isEmpty && viewer.controls.selection == nil)
        let start = clock.now
        let handled = window.firstResponder?.tryToPerform(#selector(NSResponder.selectAll(_:)), with: nil)
        let info = viewer.selectionInfo
        let duration = clock.now - start
        elapsed.append(Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15)
        #expect(handled == true && viewer.selection.count == 1_976)
        #expect(info?.title == "1976 objects")
        #expect(viewer.controls.selection?.boxes.isEmpty == false || viewer.controls.selection?.shapes.isEmpty == false)
    }
    #if DEBUG
    let configuration = "Debug"
    #else
    let configuration = "Release"
    #endif
    print("K1 \(configuration) native selectAll + overlay construction + project cross-selection + info: \(elapsed) ms; median \(elapsed.sorted()[2]) ms; \(sheet.nodes.count) records, \(viewer.selection.count) owners. Excludes rendering and display presentation.")
    _ = await model.closeAll()
}
#endif
