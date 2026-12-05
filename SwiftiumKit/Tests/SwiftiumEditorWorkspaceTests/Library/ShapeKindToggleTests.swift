import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

/// QM-U3: the Properties modal's kind toggle converts the draft's object within its family, previews it and commits one
/// `convert`; while placing it switches the tool; a PcbLib arc has its own family.
@MainActor @Suite struct ShapeKindToggleTests {
    @MainActor private final class Box { var done: Bool? }
    /// `operation` within `seconds`, else an issue: a hung await fails the test rather than holding the test host.
    private func within(_ what: String, _ seconds: Int = 20, _ operation: @escaping @MainActor () async -> Bool) async -> Bool {
        let box = Box(); Task { box.done = await operation() }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while box.done == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        if box.done == nil { Issue.record("\(what) did not finish within \(seconds) s") }
        return box.done ?? false
    }
    private func ready(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    private static let records = ["|RECORD=31|SYSTEMFONT=1|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial",
        "|RECORD=14|LOCATION.X=100|LOCATION.Y=100|CORNER.X=300|CORNER.Y=200|LINEWIDTH=1|COLOR=128|AREACOLOR=11599871|ISSOLID=T|OWNERPARTID=-1",
        "|RECORD=12|LOCATION.X=500|LOCATION.Y=150|RADIUS=50|STARTANGLE=30|ENDANGLE=120|LINEWIDTH=1|COLOR=128|OWNERPARTID=-1",
        "|RECORD=6|LOCATIONCOUNT=3|X1=100|Y1=300|X2=200|Y2=350|X3=300|Y3=300|LINEWIDTH=1|COLOR=128|OWNERPARTID=-1"]
    /// A generated sheet with a rectangle, an arc and a polyline, its record at `index` selected and its draft begun.
    private func open(_ folder: URL, selecting index: Int) async throws -> (BoardViewModel, SheetViewer, LibraryPrimitiveDraft) {
        let file = folder.appending(path: "S.SchDoc")
        try schematicFixture(Self.records).write(to: file)
        let model = BoardViewModel(); _ = await within("open") { await model.openDocument(file); return true }
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        #expect(await ready { viewer.document != nil && viewer.canEdit && viewer.isCurrent })
        let id = try #require(viewer.document?.drawingOrder[index])
        viewer.applyFindSimilar([id], select: true, clear: true, zoom: false, mask: false)
        viewer.beginProperties()
        return (model, viewer, try #require(viewer.draft))
    }
    private func node(_ draft: LibraryPrimitiveDraft) throws -> SchematicNode {
        guard case let .node(n) = try draft.value() else { throw CommandError.invalidArgument("Expected a record") }
        return n
    }

    @Test(.isolatedSettings) func rectangleToRoundRectangleCommitsOneConvertAndReselects() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, draft) = try await open(folder, selecting: 1)
        #expect(viewer.shapeKinds(draft) == ["Rectangle", "Round Rectangle"] && draft.shapeKind == "Rectangle")
        let old = try #require(viewer.document), id = old.drawingOrder[1], undo = viewer.undoCount
        viewer.pickKind("Round Rectangle", draft: draft)
        #expect(draft.shapeKind == "Round Rectangle" && draft.converts && draft.error == nil)
        #expect(draft.keys.contains("Corner X radius") && draft.keys.contains("Corner Y radius"))
        // Live preview: the converted record is drawn in place of the original.
        #expect(await ready { !viewer.controls.editOverlay.isEmpty })
        await viewer.applyDraft()
        #expect(viewer.draft == nil && viewer.undoCount == undo + 1)
        #expect(await ready { viewer.document?.drawingOrder != old.drawingOrder })
        let sheet = try #require(viewer.document), new = sheet.drawingOrder[1]
        #expect(new != id && sheet.nodes[new]?.record == .roundRectangle && sheet.nodes[id] == nil && viewer.selection == [new])
        #expect(sheet.nodes[new]?.properties["UNIQUEID"] == old.nodes[id]?.properties["UNIQUEID"])
        // One undo step brings the rectangle back (and leaves nothing unsaved to close over).
        _ = await within("undo") { await viewer.undo(); return true }
        #expect(await ready { viewer.isCurrent && viewer.undoCount == undo && viewer.document?.hasSameContent(as: old) == true })
        #expect(await within("close") { await model.closeAll() })
    }

    @Test(.isolatedSettings) func arcFamilyPresetsFullCircleAndCancelKeepsNothing() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, draft) = try await open(folder, selecting: 2)
        #expect(viewer.shapeKinds(draft) == ["Arc", "Full Circle", "Elliptical Arc", "Ellipse", "Pie"] && draft.shapeKind == "Arc")
        viewer.pickKind("Full Circle", draft: draft)
        guard case let .arc(_, _, s0, e0) = try node(draft).content else { Issue.record("Expected an arc"); return }
        #expect(s0 == 0 && e0 == 360 && draft.shapeKind == "Full Circle" && !draft.converts)
        viewer.pickKind("Ellipse", draft: draft)
        #expect(try node(draft).record == .ellipse && !draft.keys.contains("Start angle"))
        // Back to a partial kind: the last partial sweep returns.
        viewer.pickKind("Elliptical Arc", draft: draft)
        guard case let .arc(rx, ry, s1, e1) = try node(draft).content else { Issue.record("Expected an elliptical arc"); return }
        #expect(try node(draft).record == .ellipticalArc && rx == ry && s1 == 30 && e1 == 120)
        let undo = viewer.undoCount, id = try #require(viewer.document?.drawingOrder[2])
        viewer.cancelEditing()
        #expect(viewer.draft == nil && viewer.undoCount == undo && viewer.document?.nodes[id]?.record == .arc)
        #expect(await within("close") { await model.closeAll() })
    }

    @Test(.isolatedSettings) func pathFamilyOffersOnlyConversionsThatHold() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, draft) = try await open(folder, selecting: 3)
        #expect(viewer.shapeKinds(draft) == ["Polyline", "Polygon", "Bezier"])
        viewer.pickKind("Bezier", draft: draft)
        guard case let .path(points, _) = try node(draft).content else { Issue.record("Expected a path"); return }
        #expect(try node(draft).record == .bezier && points.count == 7)
        await viewer.applyDraft()
        #expect(await ready { viewer.document?.nodes[viewer.document!.drawingOrder[3]]?.record == .bezier })
        _ = await within("undo") { await viewer.undo(); return true }
        #expect(await ready { viewer.isCurrent && viewer.undoCount == 0 })
        #expect(await within("close") { await model.closeAll() })
    }

    /// Tab while placing: another kind switches the tool and its draft; a schematic Full Circle is the Arc tool preset.
    @Test(.isolatedSettings) func placementDraftSwitchesTheTool() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, _) = try await open(folder, selecting: 1)
        viewer.cancelEditing(); viewer.tool = .rectangle; viewer.toggleEditing()
        let draft = try #require(viewer.draft)
        #expect(draft.object == nil)
        // The values entered so far go with the switch: a colour, and a typed radius (D6).
        draft.edit("Color", "#0000FF"); draft.refresh()
        let blue = try node(draft).color
        viewer.pickKind("Round Rectangle", draft: draft)
        #expect(viewer.tool == .roundRectangle && viewer.draft?.shapeKind == "Round Rectangle")
        #expect(try viewer.draft.map(node)?.color == blue)
        viewer.cancelEditing(); viewer.tool = .arc; viewer.toggleEditing()
        let arc = try #require(viewer.draft)
        arc.edit("Radius", "800"); arc.edit("Color", "#0000FF"); arc.refresh()
        guard case let .arc(radius, _, _, _) = try node(arc).content else { Issue.record("Expected an arc"); return }
        viewer.pickKind("Ellipse", draft: arc)
        let ellipse = try #require(viewer.draft)
        #expect(try viewer.tool == .ellipse && ellipse !== arc && node(ellipse).color == blue)
        #expect(try node(ellipse).content == .ellipse(radiusX: radius, radiusY: radius))
        #expect(viewer.shapeKinds(ellipse) == ["Arc", "Full Circle", "Elliptical Arc", "Ellipse", "Pie"])
        viewer.pickKind("Full Circle", draft: ellipse)
        #expect(viewer.tool == .arc && viewer.draft?.shapeKind == "Full Circle")
        guard case let .arc(back, _, _, _) = try viewer.draft.map(node)?.content else { Issue.record("Expected an arc"); return }
        #expect(back == radius)
        viewer.cancelEditing(); viewer.tool = .select
        #expect(await within("close") { await model.closeAll() })
    }

    /// A multipart SchLib rectangle moved to another part and display mode, then converted: one transaction keeps both.
    @Test(.isolatedSettings) func schLibConversionKeepsAnEditedPartAndDisplayMode() async throws {
        var rectangle = SchematicNode.altiumDefault(.rectangle); rectangle.part = 1
        rectangle.content = .rectangle(.init(x: 3_000_000, y: 2_000_000))
        let (editor, url) = try await libraryEditor(schematic: true, inserting: .node(rectangle))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let draft = try #require(editor.draft), undo = editor.editState?.undoCount ?? 0
        draft.edit("Part", "Part B"); draft.edit("Display mode", "Alternate 1"); draft.refresh()
        #expect(draft.error == nil)
        editor.pickKind("Round Rectangle", draft: draft)
        await editor.applyDraft()
        guard case let .node(id)? = editor.selection.first, let node = editor.item?.schematic?.nodes[id] else { Issue.record("Expected the new record selected"); return }
        #expect(editor.draft == nil && node.record == .roundRectangle && node.part == 2 && node.displayMode == 1)
        #expect(editor.editState?.undoCount == undo + 1)
        editor.cancelEditing()
    }

    /// A PcbLib arc: the PCB family (not the schematic one); Full Circle is an angle preset.
    @Test(.isolatedSettings) func pcbArcHasItsOwnFamily() async throws {
        let (editor, url) = try await pcbArcEditor(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let draft = try #require(editor.draft)
                #expect(editor.shapeKinds(draft) == ["Arc", "Full Circle"] && draft.shapeKind == "Arc")
        editor.pickKind("Full Circle", draft: draft)
        guard case let .arc(arc) = try draft.value() else { Issue.record("Expected a PCB arc"); return }
        #expect(arc.startAngle == 0 && arc.endAngle == 360 && draft.shapeKind == "Full Circle")
        editor.pickKind("Arc", draft: draft)
        guard case let .arc(back) = try draft.value() else { Issue.record("Expected a PCB arc"); return }
        #expect(back.startAngle == 0 && back.endAngle == 90)
        editor.cancelEditing()
    }

    /// A SchLib rectangle: `convertObject` through the library session, the new record selected.
    @Test(.isolatedSettings) func schLibRectangleConvertsThroughTheLibrarySession() async throws {
        var rectangle = SchematicNode.altiumDefault(.rectangle); rectangle.part = 1
        rectangle.content = .rectangle(.init(x: 3_000_000, y: 2_000_000))
        let (editor, url) = try await libraryEditor(schematic: true, inserting: .node(rectangle))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let draft = try #require(editor.draft), old = try #require(editor.selection.first)
                #expect(editor.shapeKinds(draft) == ["Rectangle", "Round Rectangle"])
        editor.pickKind("Round Rectangle", draft: draft)
        #expect(!editor.controls.editOverlay.isEmpty)
        await editor.applyDraft()
        let new = try #require(editor.selection.first)
        guard case let .node(id) = new else { Issue.record("Expected a record"); return }
        #expect(editor.draft == nil && new != old && editor.item?.schematic?.nodes[id]?.record == .roundRectangle)
        editor.cancelEditing()
    }

    /// A generated PcbLib with one inserted arc, selected, its draft begun.
    private func pcbArcEditor() async throws -> (LibraryViewer, URL) {
        let arc = Arc(header: PrimitiveHeader(layer: PcbLayer(0x0100_0001)), centerX: 0, centerY: 0, radius: 100_000, startAngle: 0, endAngle: 90, width: 10_000)
        return try await libraryEditor(schematic: false, inserting: .arc(arc))
    }
    /// A generated library with `primitive` inserted, selected, its draft begun.
    private func libraryEditor(schematic: Bool, inserting primitive: LibraryPrimitive) async throws -> (LibraryViewer, URL) {
        let folder = try temporaryFolder()
        let url = folder.appendingPathComponent(schematic ? "Generated.SchLib" : "Generated.PcbLib")
        try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb(stackPads: true)).write(to: url)
        let project = try await ProjectSession.open(document: url)
        let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
        let editor = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes(), defaults: EditorSettings.store)
        await editor.waitUntilLoaded()
        #expect(await ready { editor.scene != nil || editor.error != nil })
        await project.close()
        let item = try #require(editor.selectedItem)
        #expect(await editor.perform([.insertObject(item, primitive)], label: "Insert"))
        editor.beginProperties()
        return (editor, url)
    }
}
