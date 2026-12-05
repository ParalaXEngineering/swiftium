import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
@testable import SwiftiumApp
#if os(macOS)
import AppKit
#endif

/// D2 component page, hosted: the table's primary action opens it, the shell shows its identifiers, Back returns to Records with the record selected.
/// The package covers the model (`ComponentDetailTests`); iPad hosted accessibility is unavailable (iOS 27), so the identifiers are checked on the Mac only.
@MainActor @Suite(.serialized) struct ComponentPageTests {
    private func until(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done(), sourceLocation: sourceLocation)
    }

    @Test(.hostedWindow) func primaryActionOpensThePageWithItsIdentifiersAndBackKeepsTheSelection() async throws {
        let url = try CatalogFixture.make()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        let browser = try #require(await model.openCatalog(url))
        try await until { browser.page?.rows.isEmpty == false && !browser.isSearching }
        let key = try #require(browser.page?.rows.first).record.key
        browser.selection = key
        try await until { browser.selected?.record.key == key }
        // The route the records table's primary action (double-click) and Return call.
        browser.openComponents([key])
        #expect(browser.visiblePage == .component && browser.component?.keys == [key])
        #if os(macOS)
        let expected: Set<String> = ["component-page", "component-rail", "component-symbol", "component-footprint-change", "cluster-component.apply"]
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1440, height: 900), styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: EditorShell(model: model))
        window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        let root = try #require(host.superview)
        var found = Set<String>()
        let deadline = ContinuousClock.now + .seconds(10)
        while !expected.isSubset(of: found), ContinuousClock.now < deadline { found = identifiers(in: root); try await Task.sleep(for: .milliseconds(100)) }
        #expect(expected.isSubset(of: found), "missing: \(expected.subtracting(found))")
        #endif
        // Back: Records again, the shown record selected.
        browser.selection = nil
        browser.closeComponent()
        #expect(browser.visiblePage == .records && browser.component == nil && browser.selection == key)
        #expect(await model.closeAll())
    }

    #if os(macOS)
    /// The accessibility identifiers under `root` (SwiftUI builds them only while the enhanced interface is requested).
    private func identifiers(in root: NSView) -> Set<String> {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.legacyAccessibilityValue(enhanced) ?? false
        NSApp.setLegacyAccessibilityValue(true, forAttribute: enhanced)
        defer { NSApp.setLegacyAccessibilityValue(previous, forAttribute: enhanced) }
        root.layoutSubtreeIfNeeded()
        func attribute(_ element: NSObject, _ name: String, _ legacy: NSAccessibility.Attribute) -> Any? {
            let getter = NSSelectorFromString(name)
            if element.responds(to: getter), let value = element.perform(getter)?.takeUnretainedValue() { return value }
            return element.legacyAccessibilityValue(legacy)
        }
        var visited = Set<ObjectIdentifier>(), ids = Set<String>()
        func visit(_ element: NSObject) {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return }
            if let id = attribute(element, "accessibilityIdentifier", .identifier) as? String, !id.isEmpty { ids.insert(id) }
            (attribute(element, "accessibilityChildren", .children) as? [NSObject] ?? []).forEach(visit)
        }
        visit(root)
        return ids
    }
    #endif
}
