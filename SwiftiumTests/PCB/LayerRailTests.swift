import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import Testing
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@MainActor private func until(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(predicate())
}

private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), overlay = PcbLayer(0x0103_0006), mechanical = PcbLayer(0x0102_0001)

@MainActor @Test func railShortNames() {
    #expect(LayerRail.shortName(top, "Top Layer") == "TL" && LayerRail.shortName(top, "L1") == "L1" && LayerRail.shortName(PcbLayer(0x0100_0004), "L4 (PWR)") == "L4")
    #expect(LayerRail.shortName(PcbLayer(0x0100_0003), "GND") == "ML2" && LayerRail.shortName(overlay, "Top Overlay") == "TO" && LayerRail.shortName(mechanical, "Mech1") == "M1")
    #expect(LayerRail.standardName(PCBViewState.multiLayer) == "Multi-Layer" && LayerRail.standardName(overlay) == "Top Overlay")
}

#if os(iOS)
import SwiftUI
/// iPad: the canvas runs under the rail at the window's full width and learns the covered width, so the capsule (and its Layers
/// button that collapses the rail) is inset clear of it, however narrow the window.
@MainActor @Test func theWidenedRailNeverCoversTheCanvasCapsule() async throws {
    let controls = CanvasControls()
    final class Seen { var width: CGFloat = 0; var inset: CGFloat = -1 }
    struct Probe: View {
        let seen: Seen
        @Environment(\.canvasTrailingInset) private var inset
        var body: some View { Color.clear.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { seen.width = $0; seen.inset = inset } }
    }
    func measure(_ window: CGFloat) async throws -> Seen {
        let seen = Seen()
        let view = Probe(seen: seen).layerRail([top, bottom], name: LayerRail.standardName, controls: controls)
        let host = UIWindow(frame: CGRect(x: 0, y: 0, width: window, height: 600))
        host.rootViewController = UIHostingController(rootView: view); host.isHidden = false
        try await until { seen.width > 0 }
        host.isHidden = true
        return seen
    }
    for window: CGFloat in [1000, 400] {
        controls.railExpanded = false
        var seen = try await measure(window)
        #expect(seen.width == window && seen.inset == LayerRail.narrow + LayerRail.inset)
        controls.railExpanded = true
        seen = try await measure(window)
        #expect(seen.width == window && seen.inset == LayerRail.wide + LayerRail.inset)
    }
}
#endif

import SwiftUI
#if os(macOS)
import AppKit
#endif
/// F10: a small tab content (the 3D view's progress while it loads) still fills the tab, so the rail stays at its right edge.
@MainActor @Test func theRailStaysAtTheEdgeWhileThe3DViewLoads() async throws {
    final class Edge { var value: CGFloat = 0 }
    let edge = Edge()
    let view = ProgressView("Building 3D view…").layerRail([top, bottom], name: LayerRail.standardName, controls: CanvasControls())
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxX } action: { edge.value = $0 }
    #if os(macOS)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: view)
    defer { window.contentView = nil; window.close() }
    #else
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
    window.rootViewController = UIHostingController(rootView: view); window.isHidden = false
    defer { window.isHidden = true }
    #endif
    try await until { edge.value > 0 }
    #expect(edge.value == 900)
}

