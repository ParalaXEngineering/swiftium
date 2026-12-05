import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumSession
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@MainActor @Suite struct AppRecoveryTests {
    @Test func launchOffersValidRecoveryAlongsideDamagedSnapshotError() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), directory = folder.appending(path: "Recovery")
        try await SheetFile.create(at: file, size: .a4)
        let recovery = RecoveryStore(directory: directory, delay: .seconds(3600)), store = DocumentStore(recovery: recovery)
        let project = try await ProjectSession.open(document: file, store: store)
        let editor = try await project.sheetEditor(at: file.path)
        _ = try await editor.apply([.size(.a3)], base: await editor.current.token)
        try await store.snapshotUnsavedWork(); await project.close()
        let damaged = directory.appending(path: "damaged.recovery"), bytes = Data("corrupt snapshot".utf8)
        try bytes.write(to: damaged)
        let relaunched = RecoveryStore(directory: directory)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore(recovery: relaunched))
        await model.offerRecovery()
        #expect(model.recoveryCandidates.filter { !$0.damaged }.map(\.path) == [DocumentStore.locator(file.path)])
        #expect(model.recoveryCandidates.count == 2)
        #expect(model.error?.contains(damaged.path) == true)
        let candidate = try #require(model.recoveryCandidates.first { !$0.damaged })
        await model.decideRecovery(candidate, recover: false)
        let bad = try #require(model.recoveryCandidates.first { $0.damaged })
        await model.decideRecovery(bad, recover: false)
        #expect(model.recoveryCandidates.isEmpty)
        let archived = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first { $0.pathExtension == "damaged" })
        #expect(try Data(contentsOf: archived) == bytes)
        #expect(try await relaunched.candidates().isEmpty)
    }
    @Test(.isolatedSettings) func recoveredProjectPropertiesDisappearanceKeepsDirtySnapshot() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600)), store = DocumentStore(recovery: recovery)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: store)
        let file = folder.appending(path: "Recovered.PrjPcb")
        let document = try await ProjectFile.create(at: file)
        let initial = ProjectParameterEditingSession.openProject(at: file, document: document)
        await initial.enableRecovery(recovery)
        _ = try await initial.apply([.set(name: "Title", value: "Keep recovered work")], base: await initial.current.token)
        try await recovery.flush()
        await model.offerRecovery()
        await model.decideRecovery(try #require(model.recoveryCandidates.first), recover: true)
        let project = try #require(model.projects.first), editor = try #require(await model.projectParameterEditor(for: project.url))
        model.showProjectProperties(project.url)
        let draft = try #require(model.projectProperties)
        var removed = false
        let view = AnyView(ProjectProperties(draft: draft).onDisappear { removed = true })
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 450), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view); window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        #else
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 450))
        let host = UIHostingController(rootView: view); window.rootViewController = host; window.isHidden = false
        defer { window.isHidden = true }
        #endif
        let loaded = ContinuousClock.now + .seconds(5)
        while draft.editor == nil, ContinuousClock.now < loaded { try await Task.sleep(for: .milliseconds(10)) }
        #expect(draft.editor != nil)
        host.rootView = AnyView(EmptyView())
        let dismissed = ContinuousClock.now + .seconds(5)
        while !removed, ContinuousClock.now < dismissed { try await Task.sleep(for: .milliseconds(10)) }
        #expect(removed)
        #expect(model.projectProperties == nil)
        await model.snapshotUnsavedWork()
        #expect(await editor.state().dirty)
        #expect(try await recovery.candidates().count == 1)
        #expect(await editor.parameterState().rows.contains { $0.value == "Keep recovered work" })
        await draft.cancel(); #expect(await editor.state().dirty)
        _ = try await editor.discard()
        let discardedData = await editor.current.document.originalData, refreshed = ContinuousClock.now + .seconds(5)
        while (model.isLoading || model.projects.first?.session.document.originalData != discardedData), ContinuousClock.now < refreshed { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await model.closeAll())
    }

    @Test(.isolatedSettings) func projectWindowsShareThePendingParameterEditorAndRecovery() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600)), store = DocumentStore(recovery: recovery)
        let settings = LibrarySettingsModel(url: folder.appending(path: "libraries.json"))
        let first = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings, store: store)
        await first.createProject(in: folder, named: "Shared")
        let project = try #require(first.projects.first)
        let editor = try #require(await first.projectParameterEditor(for: project.url))
        _ = try await editor.apply([.set(name: "Title", value: "Keep")], base: await editor.current.token)
        let second = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings, store: store)
        await second.openProject(project.url)
        let other = try #require(await second.projectParameterEditor(for: project.url))
        #expect(editor === other)
        await second.snapshotUnsavedWork()
        #expect(try await recovery.candidates().count == 1)
        #expect(await other.state().dirty)
        #expect(await other.parameterState().rows.contains { $0.name == "Title" && $0.value == "Keep" })
        _ = try await editor.discard()
        let document = await editor.current.document.originalData, refreshed = ContinuousClock.now + .seconds(5)
        while ([first, second].contains { $0.isLoading || $0.projects.first?.session.document.originalData != document }), ContinuousClock.now < refreshed { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await first.closeAll())
        #expect(await second.closeAll())
    }
    @Test func launchOffersRecoveryAndRestoresDirtySheetWithUndo() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), directory = folder.appending(path: "Recovery")
        try await SheetFile.create(at: file, size: .a4)
        let recovery = RecoveryStore(directory: directory, delay: .seconds(3600)), store = DocumentStore(recovery: recovery)
        let project = try await ProjectSession.open(document: file, store: store)
        let editor = try await project.sheetEditor(at: file.path)
        _ = try await editor.apply([.size(.a3)], base: await editor.current.token)
        try await store.snapshotUnsavedWork()
        await project.close()
        let nextRecovery = RecoveryStore(directory: directory, delay: .seconds(3600))
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore(recovery: nextRecovery))
        await model.offerRecovery()
        let candidate = try #require(model.recoveryCandidates.first)
        #expect(!candidate.externalChange)
        await model.decideRecovery(candidate, recover: true)
        #expect(model.recoveryCandidates.isEmpty && model.error == nil)
        let opened = try #require(model.projects.first)
        let recovered = try await opened.session.sheetEditor(at: file.path)
        #expect(await recovered.state().dirty)
        #expect(await recovered.state().undoCount == 1)
        _ = try await recovered.undo()
        #expect(await !recovered.state().dirty)
        _ = try await recovered.redo(); try await recovered.save()
        await model.snapshotUnsavedWork()
        #expect(try await nextRecovery.candidates().isEmpty)
        #expect(await model.closeAll())
    }
    @Test func launchDiscardRemovesOnlyRecoveryAndReportsExternalChange() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), directory = folder.appending(path: "Recovery")
        try await SheetFile.create(at: file, size: .a4)
        let recovery = RecoveryStore(directory: directory, delay: .seconds(3600)), store = DocumentStore(recovery: recovery)
        let project = try await ProjectSession.open(document: file, store: store)
        let editor = try await project.sheetEditor(at: file.path)
        _ = try await editor.apply([.size(.a3)], base: await editor.current.token)
        try await store.snapshotUnsavedWork(); await project.close()
        let external = Data("external change".utf8)
        try external.write(to: file)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore(recovery: recovery))
        await model.offerRecovery()
        let candidate = try #require(model.recoveryCandidates.first)
        #expect(candidate.externalChange)
        await model.decideRecovery(candidate, recover: true)
        #expect(model.recoveryCandidates.count == 1 && model.error != nil)
        #expect(try Data(contentsOf: file) == external)
        await model.decideRecovery(candidate, recover: false)
        #expect(model.recoveryCandidates.isEmpty)
        #expect(try await recovery.candidates().isEmpty)
        #expect(try Data(contentsOf: file) == external)
    }
}
