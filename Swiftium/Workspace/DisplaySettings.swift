import SwiftiumDerived
import SwiftiumRender
import Synchronization
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftiumEditor

extension DisplaySettings {
    /// At launch: the Swiftium theme's selection colour is the platform accent colour.
    @MainActor static func installAccent() {
        #if os(macOS)
        accent = { SceneColor(NSColor.controlAccentColor.cgColor) }
        #else
        accent = { SceneColor(UIColor.tintColor.cgColor) }
        #endif
    }
}

extension EditorSettings {
    /// At launch and on each Settings > Editor > GPU toggle: full DRC passes started from now on use Metal when "DRC on GPU"
    /// is on and the device has one, else the CPU (silently). ponytail: one process-wide phase; a pass already running keeps
    /// the one it started with, which needs no invalidation because both engines give equal results.
    static func applyGpuFeatures() {
        let phase: (any PcbNarrowPhase)? = gpuFeatures().contains(.drc) ? MetalNarrowPhase.make() : nil
        PcbDrc.narrowPhase.withLock { $0 = phase }
    }
}
