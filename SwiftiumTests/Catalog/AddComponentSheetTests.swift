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

/// A supplier answering every keyword with one part.
private struct OnePart: SupplierClient {
    let provider = SupplierProvider.digikey
    let found: SupplierPart
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] { [found] }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? { nil }
    func part(supplierPartNumber: String) async throws -> SupplierPart? { nil }
}

/// Add Component S1, hosted: `catalog.add` opens the record editor's sheet on the Add Component step; a picked result routes to the record
/// editor (S2) with the supplier fields filled. Model rules are in the package (`AddComponentTests`); identifiers are checked on the Mac only.
@MainActor @Suite(.serialized) struct AddComponentSheetTests {
    private func until(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done(), sourceLocation: sourceLocation)
    }

    @Test(.hostedWindow) func catalogAddOpensTheAddComponentStepAndAPickRoutesToTheRecordEditor() async throws {
        let url = try CatalogFixture.make()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore()), context = CommandContext(model: model)
        let browser = try #require(await model.openCatalog(url))
        try await until { browser.page?.rows.isEmpty == false && !browser.isSearching && browser.editState != nil }
        _ = try await #require(browser.session).apply([.addColumn(schema: "dbo", table: "Parts", name: "Manufacturer")])
        try await until { browser.table?.columns.count == 11 && !browser.isSearching }
        let part = SupplierPart(provider: .digikey, manufacturer: "Texas Instruments", manufacturerPartNumber: "TPS7A2033PDBVR", description: "LDO")
        let store = InMemorySupplierCredentialStore()
        try store.save(.digikey(clientID: "id", clientSecret: "secret"))
        browser.supplierCredentials = store; browser.supplierClientFactory = { _ in OnePart(found: part) }

        AddComponent.lastSource = .supplier
        try #require(EditorCommand.all.first { $0.id == "catalog.add" }).run(context)
        let draft = try #require(browser.draft), add = try #require(draft.addStep)
        #expect(draft.isAdding && add.source == .supplier)
        #if os(macOS)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: CatalogRecordEditor(draft: draft, model: browser))
        window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        try await until { identifiers(in: host).isSuperset(of: ["add-component", "add-component-query", "add-component-source"]) }
        #endif
        add.lookup.query = "TPS7A2033PDBVR"; await add.lookup.load(); add.lookup.search()
        try await until { !add.lookup.isLoading && add.lookup.results == [part] }
        await browser.markResults(add)
        #expect(add.marks[0]?.isEmpty == true)
        draft.pick(part)
        #expect(draft.addStep == nil && draft.opensComponent && draft.column("Manufacturer").map { draft.text[$0] } == "Texas Instruments")
        #if os(macOS)
        // The form is the component page's views over the draft (sqlform): the rail and the Manufacturer row show.
        try await until { identifiers(in: host).contains("record-editor") && !identifiers(in: host).contains("add-component") }
        try await until { identifiers(in: host).contains("component-rail") && identifiers(in: host).contains("component-row-Manufacturer") }
        #endif
        browser.cancelDraft()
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
        var visited = Set<ObjectIdentifier>(), ids = Set<String>()
        func visit(_ element: NSObject) {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return }
            if let id = element.legacyAccessibilityValue(.identifier) as? String, !id.isEmpty { ids.insert(id) }
            (element.legacyAccessibilityValue(.children) as? [NSObject] ?? []).forEach(visit)
        }
        visit(root)
        return ids
    }
    #endif
}
