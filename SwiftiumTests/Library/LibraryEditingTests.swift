import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorPCB
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@MainActor private func libraryWait(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(),ContinuousClock.now < deadline { try await Task.sleep(for:.milliseconds(10)) }
    #expect(predicate())
}
private func libraryFixture(_ schematic: Bool = false) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let url = folder.appendingPathComponent(schematic ? "Generated.SchLib" : "Generated.PcbLib")
    try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb()).write(to:url)
    return url
}
@MainActor private func libraryEditor(_ url: URL,store: DocumentStore,scopes: SecurityScopes = SecurityScopes()) async throws -> LibraryViewer {
    let project = try await ProjectSession.open(document:url)
    let reference = try #require(project.references.first)
    let tab = try #require(DocumentTab(project:project.url,reference:reference))
    let editor = LibraryViewer(tab:tab,pickedURL:url,store:store,scopes:scopes)
    await editor.waitUntilLoaded()
    try await libraryWait { editor.scene != nil || editor.error != nil }
    #expect(editor.error == nil)
    await project.close()
    return editor
}

/// Opt-in public generated files for simulator screenshot/gesture QA; no shipped fixture mode.
@MainActor @Test func exportGeneratedLibraryUIFixtures() throws {
    guard ProcessInfo.processInfo.environment["LIBRARY_UI_FIXTURE_EXPORT"] == "1" else { return }
    let documents = try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
    try LibraryFixture.pcb().write(to:documents.appendingPathComponent("Generated-UI.PcbLib"))
    try LibraryFixture.schematic().write(to:documents.appendingPathComponent("Generated-UI.SchLib"))
}

@MainActor @Test func libraryLaunchPathExpandsTheCurrentAppHome() async throws {
    let documents = try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
    let name = UUID().uuidString+".PcbLib",url = documents.appendingPathComponent(name),domain = UserDefaults.testSuite("LibraryLaunch-")
    let defaults = try #require(UserDefaults(suiteName:domain))
    defer { UserDefaults.removeSuite(domain); try? FileManager.default.removeItem(at:url) }
    try LibraryFixture.pcb().write(to:url)
    defaults.set("~/Documents/"+name,forKey:"openProject")
    let settingsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".json")
    let model = BoardViewModel(scopes:SecurityScopes(),librarySettings:LibrarySettingsModel(url:settingsURL))
    await model.openLaunchProject(defaults:defaults)
    let editor = try #require(model.libraryViewers.values.first)
    await editor.waitUntilLoaded()
    #expect(editor.name == name && editor.error == nil && editor.items.count == 1)
    #expect(await model.closeAll())
}

/// Drives the same pointer adapter used by NSEvent without launching the native Mac app.
@MainActor @Test func libraryPointerClickSlopPreservesPickingAndDefaultPlacement() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    let item = try #require(editor.selectedItem)
    var original = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }).flatMap { editor.item?.board?.tracks[$0] })
    original.startX = 0; original.endX = 100; original.startY = 30; original.endY = 30; original.width = 2
    let originalID = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))
    #expect(await editor.perform([.replaceObject(item,.track(originalID),.track(original)), .insertObject(item,.track(original))],label:"Overlap fixture"))
    #expect(await editor.save())
    try await libraryWait { !editor.isSceneLoading }
    let scene = try #require(editor.scene), baselineUndo = try #require(editor.editState?.undoCount)
    editor.grid = 100; editor.snap = true
    editor.select(.track(try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))))
    let version = try #require(editor.editState?.version)
    var pressed: ScenePoint?,picked: ScenePoint?,pickCalls = 0,overlapChoices = 0
    let begin = editor.controls.onEditBegin,pick = editor.controls.onPick
    editor.controls.onEditBegin = { p,t,d in pressed = p; return begin?(p,t,d) ?? false }
    editor.controls.onPick = { p,t,extend in
        picked = p; pickCalls += 1
        let choices = pick?(p,t,extend) ?? []; overlapChoices = choices.count
        return [] // Observe the real chooser candidates without presenting native UI in a unit test.
    }
    editor.controls.retainedCamera = (scene.document,PCBViewState(center:.init(x:49,y:30),ticksPerPixel:1),editor.controls.fit,editor.controls.zoom,editor.controls.focus)
    let canvas = BoardCanvasView(scene:scene,controls:editor.controls)
    defer { canvas.stop() }
    canvas.frame.size = .init(width:400,height:360)
    #if os(macOS)
    canvas.layout()
    #else
    canvas.layoutSubviews()
    #endif
    let down = CGPoint(x:200,y:180),jitter = CGPoint(x:202,y:180)
    canvas.pointerDown(down); canvas.pointerDragged(jitter,delta:.init(x:2,y:0)); canvas.pointerUp(jitter)
    #expect(editor.editState?.version == version && editor.editState?.undoCount == baselineUndo)
    // Editor-ux F5: the click is on both tracks' ink, so the first selects at once (no chooser); a double-click there lists both.
    #expect(pickCalls == 1)
    #expect(overlapChoices == 0)
    #expect(editor.selection.count == 1)
    #expect(editor.controls.spotChoices.count >= 2) // both tracks (the fixture footprint has one more object under the spot)
    #expect(editor.controls.editOverlay.isEmpty)
    #expect(editor.snapped(try #require(pressed))?.x != editor.snapped(try #require(picked))?.x)
    // The near-miss chooser rule itself is covered by PickingTests (PickSpot); here a second click only must not edit.
    let nearMiss = CGPoint(x:200,y:183)
    canvas.pointerDown(nearMiss); canvas.pointerUp(nearMiss)
    #expect(pickCalls == 2)
    #expect(editor.editState?.version == version && editor.controls.editOverlay.isEmpty)
    // Placing (editor-ux D1): a jittery click is one vertex, a second click the next, the second click of a double click ends the
    // chain (one transaction); a drag pans and places nothing.
    editor.tool = .track
    canvas.pointerDown(down); canvas.pointerDragged(jitter,delta:.init(x:2,y:0)); canvas.pointerUp(jitter)
    #expect(editor.placing.points.count == 1 && editor.editState?.undoCount == baselineUndo)
    let next = CGPoint(x:380,y:340)
    canvas.pointerDown(next); canvas.pointerUp(next); canvas.pointerDown(next); canvas.pointerUp(next,opening:true)
    await editor.editsApplied()
    #expect(editor.editState?.undoCount == baselineUndo+1 && !editor.placing.inProgress && editor.tool == .track)
    let track = try #require(editor.item?.board?.tracks.ids.map { editor.item?.board?.tracks[$0] }.compactMap { $0 }.last)
    #expect(track.startX != track.endX && track.startY != track.endY)
    canvas.pointerDown(down)
    for x in 205...208 { canvas.pointerDragged(.init(x:CGFloat(x),y:180),delta:.init(x:1,y:0)) }
    canvas.pointerUp(.init(x:208,y:180))
    await editor.editsApplied()
    #expect(editor.editState?.undoCount == baselineUndo+1 && !editor.placing.inProgress && editor.item?.board?.tracks.count == 3)
    await editor.undo()
    #expect(editor.editState?.dirty == false && editor.editState?.undoCount == baselineUndo)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
}
