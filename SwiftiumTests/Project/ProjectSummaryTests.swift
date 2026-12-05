import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import SwiftUI
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace
@testable import SwiftiumApp
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor @Suite struct ProjectSummaryTests {
    @Test(.isolatedSettings) func projectRowShowsItsParametersAndOpensPropertiesWithDocumentTabsOpen() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        let sheet = folder.appending(path: "Sheet.SchDoc"), first = folder.appending(path: "First.PrjPcb"), last = folder.appending(path: "Last.PrjPcb")
        try await SheetFile.create(at: sheet, size: .a4)
        for (url, value) in [(first, "First project"), (last, "Last project")] {
            let document = try await ProjectFile.create(at: url, parameters: [.init(name: "Author", value: value)])
            _ = try await ProjectFile.add(sheet, to: url, document: document)
            await model.openProject(url)
        }
        let tab = try #require(model.sheetTab(named: "Sheet.SchDoc", in: last))
        model.open(tab)
        let viewer = try #require(model.viewers[tab])
        let shell = EditorShell(model: model)
        #expect(shell.projectSummary == nil)
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: shell)
        window.contentView = host; window.orderFrontRegardless()
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.contentView = nil; window.close()
        }
        func presented() -> Bool { window.attachedSheet != nil }
        #else
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        let host = UIHostingController(rootView: shell)
        window.rootViewController = host; window.isHidden = false
        defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        func presented() -> Bool { host.presentedViewController != nil }
        #endif
        await Task.yield()
        model.navigatorSelection = .project(first)
        let summary = try #require(shell.projectSummary)
        #expect(model.navigatorSelection == .project(first) && model.selectedTab == nil)
        #expect(model.tabs == [tab] && model.viewers[tab] === viewer)
        #expect(summary.project.url == first && summary.project.session.parameters == ["AUTHOR": "First project"])
        #expect(model.windowTitle == "First")
        #expect(model.textProject?.url == first)

        // The summary cluster's Project Properties remains usable during an unrelated file load; edits wait for that mutation
        // to finish.
        model.isLoading = true
        let context = CommandContext(model: model)
        try #require(EditorCommand.cluster(context).first { $0.id == "projectProperties" }).run(context)
        let draft = try #require(model.projectProperties)
        let deadline = ContinuousClock.now + .seconds(5)
        while (!presented() || draft.editor == nil || draft.rows.isEmpty), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(presented() && draft.editor != nil)
        #expect(draft.project == first && draft.rows == [.init(name: "Author", value: "First project", section: "Parameter1")])
        model.isLoading = false
        model.projectProperties = nil
        model.navigatorSelection = .document(tab)
        #expect(shell.projectSummary == nil && model.selectedTab == tab)
        #expect(model.windowTitle == "Last" && model.tabs == [tab] && model.viewers[tab] === viewer)
        model.navigatorSelection = .project(last)
        #expect(shell.projectSummary?.project.session.parameters == ["AUTHOR": "Last project"])
        #expect(await model.closeAll())
    }


    @Test(.isolatedSettings) func summaryEditsParametersThroughTheSharedDraft() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Summary.PrjPcb"), sheetURL = folder.appending(path: "Sheet.SchDoc")
        let original = try SchematicDocument.newSheet()
        var label = SchematicNode.altiumDefault(.label)
        label.content = .text("=Revision"); label.location = .init(x: 10_000_000, y: 10_000_000)
        try original.preservingData(SchematicEdit.add(label).apply(to: original.schematic)).write(to: sheetURL)
        let document = try await ProjectFile.create(at: url, parameters: [.init(name: "Revision", value: "A")])
        _ = try await ProjectFile.add(sheetURL, to: url, document: document)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(url)
        let project = try #require(model.projects.first)
        model.open(try #require(project.references.compactMap { DocumentTab(project: url, reference: $0) }.first))
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        func wait(_ done: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while !done(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            return done()
        }
        try #require(await wait { viewer.isCurrent && viewer.document != nil })
        let id = try #require(viewer.document?.nodes.ids.first { viewer.document?.nodes[$0]?.content == .text("=Revision") })
        func shown(_ value: String) -> Bool {
            viewer.scene?.objects.contains { object in
                guard object.identity.schematic == id, case let .text(text) = object.geometry else { return false }
                return text.text == value
            } == true
        }
        try #require(await wait { shown("A") })
        let shell = EditorShell(model: model)
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: shell); window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        #else
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        let host = UIHostingController(rootView: shell)
        window.rootViewController = host; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        #endif
        model.navigatorSelection = .project(url)
        let draft = try #require(shell.projectSummary).draft
        // The summary loads its own draft.
        #expect(await wait { draft.editor != nil && !draft.rows.isEmpty })
        #expect(draft.rows.map(\.value) == ["A"] && !draft.dirty)

        draft.rows[0].value = "B"
        #expect(draft.dirty)
        #expect(await draft.save())
        #expect(await wait { shown("B") })
        #expect(!draft.dirty && draft.undoCount == 1)

        draft.rows[0].value = "C"
        await draft.cancel()
        #expect(draft.rows.map(\.value) == ["B"] && !draft.dirty)

        // The modal opens on the summary's draft.
        draft.rows[0].value = "Pending"
        model.showProjectProperties(url)
        #expect(model.projectProperties === draft)
        await draft.load()
        #expect(draft.rows.map(\.value) == ["Pending"] && draft.saved.map(\.value) == ["B"])
        await draft.cancel(); model.projectProperties = nil
        #expect(await model.closeAll())
    }
}
