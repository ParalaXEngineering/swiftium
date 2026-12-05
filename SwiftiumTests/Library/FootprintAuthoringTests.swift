import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftUI
import Testing
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport
@testable import SwiftiumApp

/// QM-U4 screenshots (SWIFTIUM_SHOTS=1): Footprint and Component Properties presented as sheets, into `modalShot`'s folder.
@MainActor @Test(.hostedWindow, .enabled(if: shotsEnabled)) func libraryPropertySheetsScreenshots() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("qm-u4-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for schematic in [false, true] {
        let url = folder.appendingPathComponent(schematic ? "Parts.SchLib" : "Parts.PcbLib")
        try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb(body: true)).write(to: url)
        let project = try await ProjectSession.open(document: url)
        let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
        let store = DocumentStore(), editor = LibraryViewer(tab: tab, pickedURL: url, store: store, scopes: SecurityScopes())
        await editor.waitUntilLoaded()
        let deadline = ContinuousClock.now + .seconds(10)
        while editor.scene == nil, editor.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        editor.unit = .mil
        let modal: AnyView
        if schematic {
            editor.beginComponentProperties()
            let setup = try #require(editor.componentDraft)
            setup.properties.designItemID = "LM358DR"; setup.properties.comment = "LM358"; setup.properties.description = "Dual operational amplifier"
            for (name, value, visible) in [("Manufacturer", "Texas Instruments", true), ("MPN", "LM358DR", false), ("Supply", "3-32 V", false)] {
                setup.addParameter(); let n = setup.parameters.count - 1
                setup.parameters[n].name = name; setup.parameters[n].value = value; setup.parameters[n].visible = visible
            }
            setup.addFootprint(); setup.footprints[0].value.name = "SOIC-8"; setup.footprints[0].value.library = "Parts.PcbLib"
            #expect(await setup.commit(viewer: editor))
            editor.beginComponentProperties()
            let draft = try #require(editor.componentDraft)
            draft.selectedUnit = 1
            modal = AnyView(SchLibComponentEditor(viewer: editor, draft: draft))
        } else {
            editor.beginFootprintProperties()
            let draft = try #require(editor.footprintDraft)
            draft.description = "Small outline, 8 leads"
            modal = AnyView(FootprintEditor(viewer: editor, draft: draft))
        }
        let name = "QM-U4-\(shotPlatform)-" + (schematic ? "component" : "footprint")
        #if os(macOS)
        let window = try await modalWindow(modal, size: CGSize(width: 1200, height: 800))
        try modalShot(window, name: name)
        closeModalWindow(window)
        #else
        let window = try await modalWindow(modal)
        try modalShot(window, name: name)
        await closeModalWindow(window)
        #endif
        editor.componentDraft = nil; editor.footprintDraft = nil; editor.cancel()
        await store.releaseLibraryOwner(editor.owner)
        await project.close()
    }
}
