import AltiumFormats
import SwiftiumEditorLibrary
import SwiftiumEditor
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace
@testable import SwiftiumApp

@MainActor @Suite(.serialized) struct VariantEditingAppTests {
}

extension VariantEditingAppTests {
}

extension VariantEditingAppTests {
    private func fixture(multipart: Bool = false) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var records = ["|RECORD=31"]
        for unit in 1...(multipart ? 2 : 1) {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=PART000\(unit)|LIBREFERENCE=DUAL|PARTCOUNT=\(multipart ? 3 : 2)|CURRENTPARTID=\(unit)|LOCATION.X=100|LOCATION.Y=100",
                "|RECORD=34|OWNERINDEX=\(owner)|TEXT=U1", "|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=Base",
                "|RECORD=14|OWNERINDEX=\(owner)|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200"]
        }
        try schematicFixture(records).write(to: folder.appending(path: "S.SchDoc"))
        let file = folder.appending(path: "P.PrjPcb")
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Lite").originalData.write(to: file)
        return file
    }
    private func wait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }
}

/// Q10: the part Properties modal's Variants tab replaces the selection bar's Variants menu.
extension VariantEditingAppTests {
    @Test(.isolatedSettings, .hostedWindow) func partPropertiesVariantsTabEditsFittingWhileTheModalStaysOpen() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=RES|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=100|LOCATION.Y=100",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k",
            "|RECORD=14|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200"]).write(to: folder.appending(path: "S.SchDoc"))
        let file = folder.appending(path: "P.PrjPcb")
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Low-cost").creatingVariant("Full").originalData.write(to: file)
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        await model.openProject(file)
        let tab = try #require(model.sheetTab(named: "S.SchDoc", in: file)); model.open(tab)
        let viewer = try #require(model.viewers[tab])
        try await wait { viewer.schematic != nil && viewer.canEdit && model.projects.first?.variantMatrix != nil }
        viewer.select(try #require(SchematicObjects(try #require(viewer.schematic)).components.first?.id))
        viewer.beginProperties()
        let draft = try #require(viewer.draft)
        defer { viewer.cancelEditing() }
        let variants = try #require(model.partVariants())
        #expect(variants.matrix.variants.map(\.name) == ["Low-cost", "Full"] && variants.component.fitting == [.fitted, .fitted])
        #expect(PartVariantsTab.differing(variants.component) == 0)
        let modal = LibraryEditBar(viewer: viewer, draft: draft, model: model, tab: "Variants")
        #if os(macOS)
        let window = try await modalWindow(modal, size: CGSize(width: 1200, height: 800))
        defer { closeModalWindow(window) }
        let content = try #require(window.attachedSheet?.contentView)
        try await waitForIdentifiers(in: content) { ids in ids.contains("part-variant-row-Low-cost") && ids.contains("part-variant-row-Full") && ids.contains("part-variants-note") }
        #else
        let window = try await modalWindow(modal)
        defer { window.rootViewController?.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        #endif
        // One variant edit while the modal is open: the matrix updates, the draft and the modal stay (QB3, no reload).
        #expect(await model.editVariant(.unfit("Low-cost", designator: variants.component.reference, path: variants.component.uniqueID), project: file))
        try await wait { !model.isLoading && model.partVariants()?.component.fitting == [.notFitted, .fitted] }
        #expect(viewer.draft === draft && model.error == nil)
        #expect(PartVariantsTab.differing(try #require(model.partVariants()).component) == 1)
        #expect(model.variantHistory[file]?.dirty == true && model.variantHistory[file]?.undoCount == 1)
        // A failed operation is the tab's to show (taken from the window's error, behind the modal); the draft stays for a retry.
        let failed = await model.editVariant(.unfit("Missing", designator: variants.component.reference, path: variants.component.uniqueID), project: file)
        #expect(!failed && model.takeVariantFailure(failed) != nil && model.error == nil && viewer.draft === draft)
        #expect(model.takeVariantFailure(true) == nil && model.variantHistory[file]?.undoCount == 1)
        #if os(macOS)
        #expect(window.attachedSheet != nil)
        try await Task.sleep(for: .milliseconds(400))
        try modalShot(window, name: "Q10-ui-mac-variants")
        #else
        #expect(window.rootViewController?.presentedViewController != nil)
        try await Task.sleep(for: .milliseconds(600))
        try modalShot(window, name: "Q10-ui-ipad-variants")
        #endif
        // Cancel discards only the property draft: the variant edit and its history stay.
        viewer.cancelEditing()
        #expect(viewer.draft == nil && model.partVariants()?.component.fitting == [.notFitted, .fitted])
        #expect(model.variantHistory[file]?.dirty == true && model.variantHistory[file]?.undoCount == 1)
        #expect(await model.editVariant(nil, project: file, history: false))
        try await wait { !model.isLoading && model.partVariants()?.component.fitting == [.fitted, .fitted] }
        // The selection bar no longer carries a Variants menu for the selected part.
        #expect(viewer.draft == nil && viewer.selectedParts.count == 1)
        #if os(macOS)
        let host = NSHostingView(rootView: EditorShell(model: model))
        let shell = NSWindow(contentRect: .init(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        shell.isReleasedWhenClosed = false; shell.contentView = host; shell.orderFrontRegardless()
        defer { shell.contentView = nil; shell.close() }
        try await waitForIdentifiers(in: host) { $0.contains("selection-bar") }
        #expect(!(try await identifiers(in: host)).contains("sheet-variant-actions"))
        #endif
        // Undo left nothing pending: the project closes without a prompt.
        #expect(model.variantHistory[file]?.dirty == false)
        #expect(await model.closeAll())
    }
}

#if os(macOS)
/// The accessibility identifiers under `root` (SwiftUI builds them only while the enhanced interface is requested).
@MainActor func identifiers(in root: NSView) async throws -> Set<String> {
    let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    let previous = NSApp.legacyAccessibilityValue(enhanced) ?? false
    NSApp.setLegacyAccessibilityValue(true, forAttribute: enhanced)
    defer { NSApp.setLegacyAccessibilityValue(previous, forAttribute: enhanced) }
    root.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(50))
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
@MainActor func waitForIdentifiers(in root: NSView, _ condition: (Set<String>) -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    var ids = try await identifiers(in: root)
    while !condition(ids), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)); ids = try await identifiers(in: root) }
    try #require(condition(ids), "\(ids.sorted())")
}
#endif
