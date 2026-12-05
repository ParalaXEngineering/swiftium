import AltiumFormats
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import SwiftUI
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorPCB
@testable import SwiftiumApp
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor @Suite struct RecentDocumentsTests {
    private func fixture() throws -> (URL, BoardViewModel) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "q5-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore()))
    }

    @Test(.isolatedSettings, .hostedWindow) func commandFFocusesSidebarSearchFromCollapsedEmptyWindow() async throws {
        let (folder, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let content = EditorShell(model: model, columnVisibility: .detailOnly)
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: content)
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.contentView = nil; window.close() }
        func layout() { host.layoutSubtreeIfNeeded() }
        func focused() -> Bool {
            recentNativeViews(host, NSSearchField.self).contains { $0.currentEditor() != nil && window.firstResponder === $0.currentEditor() }
        }
        #else
        func activeScene() -> UIWindowScene? {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
        }
        let sceneDeadline = ContinuousClock.now + .seconds(10)
        while activeScene() == nil && ContinuousClock.now < sceneDeadline { try await Task.sleep(for: .milliseconds(10)) }
        let scene = try #require(activeScene())
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene), host = UIHostingController(rootView: content)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func layout() { window.layoutIfNeeded(); host.view.layoutIfNeeded() }
        func focused() -> Bool { recentNativeViews(host.view, UISearchBar.self).contains { $0.searchTextField.isFirstResponder } }
        #endif
        layout()
        let find = try #require(EditorCommand.all.first { $0.id == "find-similar" })
        #expect(find.title == "Find…" && find.isAvailable(CommandContext(model: model)) && find.isEnabled(CommandContext(model: model)))
        find.run(CommandContext(model: model))
        let deadline = ContinuousClock.now + .seconds(10)
        while (!model.navigatorSearchFocused || !focused()) && ContinuousClock.now < deadline { layout(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.navigatorSearchFocused && focused() && model.projectFind == nil && model.findSimilar == nil)
    }
}

#if os(macOS)
@MainActor private func recentNativeViews<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
    (root as? T).map { [$0] } ?? root.subviews.flatMap { recentNativeViews($0, type) }
}
#else
@MainActor private func recentNativeViews<T: UIView>(_ root: UIView, _ type: T.Type) -> [T] {
    (root as? T).map { [$0] } ?? root.subviews.flatMap { recentNativeViews($0, type) }
}
#endif
