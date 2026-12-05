import Foundation
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
@testable import SwiftiumApp

/// Naming plan 4.2: Settings > Libraries shows the Naming section for a registered SQLite library (identifiers on the Mac; the setting also round-trips through the model).
@MainActor @Test func settingsShowsTheNamingSection() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([url])
    #expect(settings.selection != nil && settings.namingDetection(for: url) == nil)
    #if os(macOS)
    let host = NSHostingView(rootView: LibrarySettingsView(model: settings, open: { _ in }))
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 700, height: 1400), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
    defer { window.contentView = nil; window.close() }
    try await waitForIdentifiers(in: host) {
        $0.isSuperset(of: ["library-settings-naming-convention", "library-settings-naming-convention-auto", "library-settings-naming-micro", "library-settings-naming-kilo"])
    }
    #endif
    try await settings.setNaming(NamingSetting(convention: .swiftium, micro: .u, kilo: .lower), for: url)
    #expect(await settings.naming(for: url) == NamingSetting(convention: .swiftium, micro: .u, kilo: .lower))
}
