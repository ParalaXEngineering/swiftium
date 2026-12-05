import Foundation
import SwiftiumEditor
import SwiftiumDerived
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
@testable import SwiftiumApp
import SwiftiumEditorWorkspace
#if os(macOS)
import AppKit
#endif

@MainActor private func until(_ ready: () -> Bool, seconds: Int = 30, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    try #require(ready(), sourceLocation: sourceLocation)
}

/// The P1 fixture board (`PcbPrimitiveFixture`: free Track(0), polygon-owned Track(1), locked Track(3), free vias and fill) in a
/// project, its PCB tab open and its editor loaded.
/// `clean` leaves out the tracks that make component moves refuse (`PcbPrimitiveFixture.board`).
@MainActor private func openPrimitives(clean: Bool = false, data: Data? = nil) async throws -> (model: BoardViewModel, folder: URL, viewer: PcbViewer, board: PcbConstraintsModel) {
    let folder = try pcbProject(Array(data ?? (clean ? PcbPrimitiveFixture.board(clean: true) : PcbPrimitiveFixture.data))).folder
    let url = folder.appending(path: "P.PrjPcb")
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    await model.openProject(url)
    let tab = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
    model.open(tab)
    let viewer = try #require(model.pcbViewers[tab]), board = try #require(model.pcbConstraints(for: tab))
    try await until { viewer.model != nil && board.editor != nil }
    return (model, folder, viewer, board)
}

@MainActor private func closeDiscarding(_ model: BoardViewModel) async -> Bool {
    let answering = Task { while !Task.isCancelled { model.closePrompt?.finish(.discard); model.closePrompt = nil; try? await Task.sleep(for: .milliseconds(20)) } }
    defer { answering.cancel() }
    return await model.closeAll()
}

@MainActor @Suite struct PcbPropertiesModalTests {
    private let posix = Locale(identifier: "en_US_POSIX")
    private func ref(_ text: String, _ viewer: PcbViewer) throws -> ObjectRef {
        let board = try #require(viewer.model)
        return try #require(ObjectRef(text, document: board.document))
    }
    private func draft(_ refs: [String], _ viewer: PcbViewer, _ board: PcbConstraintsModel) async throws -> PcbPropertiesDraft {
        let draft = try #require(PcbPropertiesDraft(Set(try refs.map { try ref($0, viewer) }), editor: board, unit: .mil, locale: posix))
        await draft.load()
        try #require(!draft.properties.isEmpty)
        return draft
    }
    private func field(_ draft: PcbPropertiesDraft, _ key: String) -> LibraryProperty? { draft.properties.first { $0.key == key } }
    private func track(_ viewer: PcbViewer, _ slot: UInt32) -> Track? { viewer.model.flatMap { board in TrackID(board.document, slot).flatMap { board.tracks[$0] } } }

    /// A free region lists its Outline editable (the table's field) and its Properties block has the Outline row; a canvas click's
    /// shape twin drafts the same row.
    @Test(.isolatedSettings) func regionListsOutlineTable() async throws {
        let (model, folder, viewer, board) = try await openPrimitives(data: PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(), clean: true, owned: true))
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await draft(["Region(0)"], viewer, board)
        #expect(draft.board == "Region" && field(draft, "Outline")?.editable == true)
        #expect(PcbObjectProperties.blocks("Region", draft.properties).contains { $0.title == "Outline" && $0.rows.contains { $0.keys == ["Outline"] } })
        let document = try #require(viewer.model).document
        let twin = try #require(PcbPropertiesDraft([.primitive(document, PrimitiveRef(.shapeBasedRegions, 0))], editor: board, unit: .mil, locale: posix))
        await twin.load()
        #expect(field(twin, "Outline")?.editable == true)
        #expect(await closeDiscarding(model))
    }

    /// A component lists its Location and Show toggles editable; an X/Y edit moves it with its children in one undo step.
    @Test(.isolatedSettings) func componentMoveCommitsAndChildrenFollow() async throws {
        let (model, folder, viewer, board) = try await openPrimitives(clean: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let object = try ref("Component(0)", viewer)
        viewer.selection = [object]
        // The real preview renderer: the moved children include the netted, component-owned Pad(0) and the texts.
        let draft = try #require(PcbPropertiesDraft([object], editor: board, unit: .mil, locale: posix, render: viewer.draftPreview()))
        await draft.load()
        #expect(field(draft, "X")?.editable == true && field(draft, "Show name")?.kind == .flag && field(draft, "Designator")?.editable == false)
        #expect(PcbObjectProperties.blocks("Component", draft.properties).flatMap(\.rows).contains { $0.keys == ["Designator", "Show name"] })
        #expect(PcbObjectProperties.blocks("Component", draft.properties).flatMap(\.rows).contains { $0.label == "Lock" && $0.keys == ["Lock primitives"] })
        draft.edit("X", "1010")
        await draft.refreshPreview(after: .zero)
        #expect(draft.error == nil && draft.previewImage != nil)
        // The preview's input: the component's children at their moved positions.
        let input = try #require(await board.editor?.state()).edited([object], setting: ["X": "1010"], unit: .mil, locale: posix)
        let moved = input.compactMap { entry -> Int64? in if case let .pad(pad) = entry.value { pad.x } else { nil } }
        #expect(moved.contains(1_100_000) && input.count >= 4)
        #expect(await draft.commit())
        let d = try #require(viewer.model).document
        try await until { viewer.model?.pads[PadID(d, 0)!]?.x == 1_100_000 }
        #expect(viewer.model?.components[ComponentID(d, 0)!]?.x == 10_100_000)
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        #expect(await closeDiscarding(model))
    }

    /// The preview well draws the draft (a wider GND track: its net is dropped from the preview's copy only), on a private copy: the session's version is unchanged.
    /// Owner 2026-11-04: from open to Done the well shows only the draft's render: the unedited draft once listed, nothing for a
    /// refused value, the unedited render again when the edit is undone.
    @Test(.isolatedSettings) func previewDrawsTheDraftWithoutPublishing() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        let object = try ref("Track(0)", viewer)
        viewer.selection = [object]
        let draft = try #require(PcbPropertiesDraft([object], editor: board, unit: .mil, locale: posix, render: viewer.draftPreview()))
        await draft.load()
        #expect(field(draft, "Net")?.value == "GND")
        let unedited = try #require(draft.previewImage)
        let opened = try #require(await viewer.propertiesPreview()?())
        let before = try #require(await board.editor?.state())
        func pixels(_ image: CGImage) -> Data? { image.dataProvider?.data as Data? }
        draft.edit("Width", "40 mil")
        await draft.refreshPreview(after: .zero)
        let drawn = try #require(draft.previewImage)
        #expect(pixels(drawn) != nil && pixels(drawn) != pixels(opened))
        for refused in ["-1 mil", "0"] {
            draft.edit("Width", refused)
            await draft.refreshPreview(after: .zero)
            #expect(draft.previewImage == nil)
        }
        draft.edit("Width", "10 mil")
        await draft.refreshPreview(after: .zero)
        #expect(draft.previewImage === unedited)
        let after = try #require(await board.editor?.state())
        #expect(after.version == before.version && !after.dirty && after.undoCount == 0 && track(viewer, 0)?.width == 100_000)
        #expect(await closeDiscarding(model))
    }

    private func dimensionBoard() -> Data {
        let fixture = StackFixture()
        let unlocked = StackFixture.dimensions[1].replacingOccurrences(of: "|DIMENSIONLOCKED=TRUE", with: "|TEXTX=130mil|TEXTY=400mil")
        return fixture.data(fixture.boardText, dimensions: [StackFixture.dimensions[0], unlocked])
    }

    /// P6: a selected dimension opens the editable Dimension modal (the request carries the draft, with the mockup's sections); a
    /// read-only field shows its reason; a Units change and Done commit one transaction.
    @Test(.isolatedSettings) func dimensionOpensTheEditableModalAndCommitsUnits() async throws {
        let (model, folder, viewer, board) = try await openPrimitives(data: dimensionBoard())
        defer { try? FileManager.default.removeItem(at: folder) }
        viewer.selection = [try ref("Dimension(1)", viewer)]
        let request = try #require(CommandContext(model: model).pcbPropertiesRequest)
        let draft = try #require(request.draft)
        await draft.load()
        #expect(request.info.kind == "Dimension" && draft.board == "Dimension" && field(draft, "Units")?.editable == true)
        #expect(PcbObjectProperties.blocks("Dimension", draft.properties).map(\.title) == ["Kind", "Placement", "Value", "Text", "Lines & Arrows"])
        #expect(field(draft, "To X")?.editable == false && field(draft, "To X")?.reason?.contains("span") == true)
        draft.edit("Units", "Mils")
        #expect(await draft.commit())
        try await until { viewer.model?.dimensionRecords[1].values.unit == "Mils" }
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        #expect(await closeDiscarding(model))
    }

    /// P6: Units, Prefix and From X typed on the unlocked dimension commit together: one answer, one undo step, the record shows
    /// all three. Done = `draft.submit()` then the view's environment `dismiss()` on a true answer (the sheet itself has no model
    /// state to read without a window), so the commit's answer is the closing condition asserted here.
    @Test(.isolatedSettings) func dimensionUnitsPrefixAndFromXCommitOnce() async throws {
        let (model, folder, viewer, board) = try await openPrimitives(data: dimensionBoard())
        defer { try? FileManager.default.removeItem(at: folder) }
        viewer.selection = [try ref("Dimension(1)", viewer)]
        let draft = try #require(CommandContext(model: model).pcbPropertiesRequest?.draft)
        await draft.load()
        #expect(field(draft, "Prefix")?.editable == true && field(draft, "From X")?.editable == true)
        draft.edit("Units", "Mils"); draft.edit("Prefix", "L="); draft.edit("From X", "50mil")
        #expect(await draft.commit())
        #expect(draft.error == nil)
        try await until { viewer.model?.dimensionRecords[1].values.prefix == "L=" }
        let values = try #require(viewer.model?.dimensionRecords[1].values)
        #expect(values.unit == "Mils" && values.references.first??.x == 500_000)
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        #expect(await closeDiscarding(model))
    }

    /// DF-517: the Dimension modal's preview well draws the draft (a taller text), on a private copy.
    @Test(.isolatedSettings) func dimensionPreviewDrawsTheDraftWithoutPublishing() async throws {
        let (model, folder, viewer, board) = try await openPrimitives(data: dimensionBoard())
        defer { try? FileManager.default.removeItem(at: folder) }
        let object = try ref("Dimension(1)", viewer)
        viewer.selection = [object]
        let draft = try #require(PcbPropertiesDraft([object], editor: board, unit: .mil, locale: posix, render: viewer.draftPreview(), renderDimensions: viewer.dimensionPreview()))
        await draft.load()
        let opened = try #require(draft.previewImage)
        let before = try #require(await board.editor?.state())
        func pixels(_ image: CGImage) -> Data? { image.dataProvider?.data as Data? }
        draft.edit("Text height", "200 mil"); draft.edit("Prefix", "WIDE ")
        await draft.refreshPreview(after: .zero)
        let drawn = try #require(draft.previewImage)
        #expect(pixels(drawn) != nil && pixels(drawn) != pixels(opened))
        let after = try #require(await board.editor?.state())
        #expect(after.version == before.version && !after.dirty && after.undoCount == 0)
        #expect(await closeDiscarding(model))
    }

    /// P5: a pad's Hole shape / Stack mode (Slot length is listed only once the hole is a Slot, so it is typed with the shape change), a polygon's Name / Pour order / Ignore violations and a text box's rows are
    /// in the modal's blocks, and a draft edit of each commits as one transaction.
    @Test(.isolatedSettings) func padPolygonAndTextBoxRowsCommit() async throws {
        let data = PcbPrimitiveFixture.board(plainHole: true, polygons: PcbPrimitiveFixture.polygonRecords, textLength: 252, hello: PcbPrimitiveFixture.helloFrame(valid: 1))
        let (model, folder, viewer, board) = try await openPrimitives(data: data)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cases: [(object: String, rows: [String], edit: [String: String])] = [
            ("Pad(0)", ["Stack mode", "Hole shape"], ["Hole shape": "Slot", "Slot length": "50mil"]),
            ("Pad(1)", ["Stack mode", "Hole shape"], ["Stack mode": "Top-Middle-Bottom"]),
            ("Polygon(0)", ["Name", "Pour order", "Ignore violations"], ["Name": "Pour A", "Ignore violations": "Yes"]),
            ("PcbText(2)", ["Text box", "Box width", "Box height", "Justification", "Border margin"], ["Box width": "250", "Box height": "150"]),
        ]
        for (index, test) in cases.enumerated() {
            let draft = try await draft([test.object], viewer, board)
            let keys = Set(PcbObjectProperties.blocks(draft.board, draft.properties).flatMap(\.rows).flatMap(\.keys))
            #expect(Set(test.rows).isSubset(of: keys), "\(test.object): \(test.rows.filter { !keys.contains($0) })")
            #expect(test.edit.keys.allSatisfy { $0 == "Slot length" || field(draft, $0)?.editable == true }, "\(test.object) edits")
            for (key, value) in test.edit { draft.edit(key, value) }
            #expect(await draft.commit(), "\(test.object): \(draft.error ?? "")")
            #expect(try #require(await board.editor?.state()).undoCount == index + 1)
        }
        let d = try #require(viewer.model).document
        // The edits publish one by one: wait for the last one (the text box), not the third.
        try await until { viewer.model?.texts[TextID(d, 2)!]?.frame?.width == 2_500_000 }
        let board2 = try #require(viewer.model)
        #expect(board2.polygons[PolygonID(d, 0)!]?.ignoreViolations == true)
        #expect(board2.pads[PadID(d, 0)!]?.stack.map { board2.padStacks[Int($0)].slotLength } == 500_000)
        #expect(board2.pads[PadID(d, 1)!]?.stackMode == 1)
        #expect(board2.texts[TextID(d, 2)!]?.frame?.width == 2_500_000)
        #expect(await closeDiscarding(model))
    }

    #if os(macOS)
    /// The modal's ids: the preview, one per editable field, the lock toggle and Done.
    @Test(.isolatedSettings, .hostedWindow) func accessibilityIdentifiers() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        viewer.selection = [try ref("Track(0)", viewer)]
        let request = try #require(CommandContext(model: model).pcbPropertiesRequest)
        _ = board
        let host = NSHostingView(rootView: PcbObjectProperties(info: request.info, preview: request.preview, draft: request.draft))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 480, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        try await waitForIdentifiers(in: host) { ids in
            ["pcb-properties-preview", "pcb-field-Width", "pcb-field-Start X", "pcb-field-Net", "pcb-field-Layer", "pcb-field-Locked", "pcb-field-Length", "pcb-properties-done"].allSatisfy(ids.contains)
        }
        #expect(await closeDiscarding(model))
    }

    /// The Dimension modal's ids: the kind gallery, Layer, From X, Units, Precision, the lock toggle and Done.
    @Test(.isolatedSettings, .hostedWindow) func dimensionAccessibilityIdentifiers() async throws {
        let (model, folder, viewer, _) = try await openPrimitives(data: dimensionBoard())
        defer { try? FileManager.default.removeItem(at: folder) }
        viewer.selection = [try ref("Dimension(1)", viewer)]
        let request = try #require(CommandContext(model: model).pcbPropertiesRequest)
        let host = NSHostingView(rootView: PcbObjectProperties(info: request.info, preview: request.preview, draft: request.draft))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 480, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        try await waitForIdentifiers(in: host) { ids in
            ["pcb-properties-preview", "pcb-field-Kind", "pcb-field-Layer", "pcb-field-From X", "pcb-field-Units", "pcb-field-Precision", "pcb-field-Locked", "pcb-properties-done"].allSatisfy(ids.contains)
        }
        #expect(await closeDiscarding(model))
    }
    #endif
}
