import AltiumFormats
import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
@testable import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@MainActor private func until(_ ready: () -> Bool, seconds: Int = 30, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    try #require(ready(), sourceLocation: sourceLocation)
}

/// The P1 fixture board (`PcbPrimitiveFixture`: free Track(0), polygon-owned Track(1), locked Track(3), free vias and fill) in a
/// project, its PCB tab open and its editor loaded.
/// `clean` leaves out the tracks that make component moves refuse (`PcbPrimitiveFixture.board`); `data` replaces the board.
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

/// Holds a queued board edit until opened (`PcbConstraintsModel.beforeEdit`).
@MainActor private final class Gate { var open = false }

/// A stand-in for the well's renderer (`PcbViewer.draftPreview()`): records each track width it is asked to draw and returns a
/// new 1-pixel image per render.
private actor Drawn {
    private(set) var widths: [[Int64]] = []
    func draw(_ input: [(ref: PrimitiveRef, value: LibraryPrimitive)]) -> CGImage? {
        widths.append(input.compactMap { if case let .track(t) = $0.value { t.width } else { nil } })
        return CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
    }
}

/// The Dimension modal's stand-in renderer (`PcbViewer.dimensionPreview()`): records the dimensions' texts it is asked to draw.
private actor DrawnDimensions {
    private(set) var texts: [[String]] = []
    func draw(_ input: [PCBDimension]) -> CGImage? {
        texts.append(input.map(\.text))
        return CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
    }
}

/// The Polygon modal's stand-in renderer (`PcbViewer.pourPreview()`): records the pieces it is asked to draw (nil: the stored
/// copper) with the new 1-pixel image it returns for them.
private actor DrawnPours {
    private(set) var calls: [(pieces: [PcbPour.Piece]?, image: CGImage)] = []
    func draw(_ pieces: [PcbPour.Piece]?) -> CGImage? {
        guard let image = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage() else { return nil }
        calls.append((pieces, image))
        return image
    }
}

/// Holds `renderPour` until opened: a test sees the draft while its draw is running.
private actor PourGate {
    private var isOpen = false
    func open() { isOpen = true }
    func close() { isOpen = false }
    func wait() async { while !isOpen, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) } }
}

@MainActor @Suite struct BoardViewModelPcbPropertiesTests {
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

    /// The request carries a draft only for one editable kind alone: a component with a track, or a track with a via, stays read-only facts.
    @Test(.isolatedSettings) func requestDraftsOnlyOneEditableKind() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        viewer.selection = [try ref("Track(0)", viewer)]
        let request = try #require(CommandContext(model: model).pcbPropertiesRequest)
        #expect(request.draft?.objects == [try ref("Track(0)", viewer)] && request.draft?.board == "Track")
        #expect(PcbPropertiesDraft([try ref("Track(0)", viewer), try ref("Via(0)", viewer)], editor: board, unit: .mil) == nil)
        let component = try #require(viewer.model?.components.ids.first { _ in true })
        #expect(PcbPropertiesDraft([.component(component)], editor: board, unit: .mil)?.board == "Component")
        #expect(PcbPropertiesDraft([.component(component), try ref("Track(0)", viewer)], editor: board, unit: .mil) == nil)
        #expect(PcbPropertiesDraft([try ref("Pad(1)", viewer)], editor: board, unit: .mil)?.board == "Pad")
        #expect(PcbPropertiesDraft([try ref("PcbText(2)", viewer)], editor: board, unit: .mil)?.board == "PCB String")
        #expect(PcbPropertiesDraft([try ref("Track(0)", viewer)], editor: nil, unit: .mil) == nil)
        #expect(await closeDiscarding(model))
    }

    /// Owner 2026-11-04: the well shows only the draft's own render from open to Done: the unedited draft once listed, each valid
    /// edit, and nothing (nil, an empty well, no render) for a value the session refuses (width 0, no length); undoing the edits
    /// shows the unedited render again. The selection as opened is never asked for.
    @Test(.isolatedSettings) func previewWellShowsOnlyTheDraft() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        let drawn = Drawn()
        let draft = try #require(PcbPropertiesDraft([try ref("Track(0)", viewer)], editor: board, unit: .mil, locale: posix, render: { await drawn.draw($0) }))
        #expect(draft.drawsPreview && draft.previewImage == nil)
        await draft.load()
        let unedited = try #require(draft.previewImage)
        #expect(await drawn.widths == [[100_000]])
        draft.edit("Width", "40 mil")
        await draft.refreshPreview(after: .zero)
        let wide = try #require(draft.previewImage)
        #expect(wide !== unedited)
        #expect(await drawn.widths.last == [400_000])
        for invalid in ["0", "wide", "-1 mil"] {
            draft.edit("Width", invalid)
            await draft.refreshPreview(after: .zero)
            #expect(draft.previewImage == nil && draft.preflight != nil, "\(invalid)")
        }
        #expect(await drawn.widths.count == 2)
        draft.edit("Width", "10 mil")
        await draft.refreshPreview(after: .zero)
        #expect(draft.previewImage === unedited && draft.preflight == nil)
        #expect(await drawn.widths.count == 2)
        // No renderer: the well shows the selection as opened, and the draft is never drawn.
        let plain = try await self.draft(["Track(0)"], viewer, board)
        #expect(!plain.drawsPreview && plain.previewImage == nil && plain.showsOpenedSelection)
        plain.edit("Width", "40 mil")
        #expect(!plain.showsOpenedSelection)  // an edited draft that cannot be drawn: empty well
        #expect(!draft.showsOpenedSelection)
        #expect(await closeDiscarding(model))
    }

    /// The Dimension modal's well shows only the draft, as the primitives' does: the unedited dimension once listed, each
    /// valid edit (the prefix is in the drawn text), nothing for a value the session refuses, the unedited render after undoing.
    @Test(.isolatedSettings) func dimensionDraftWellShowsOnlyTheDraft() async throws {
        let fixture = StackFixture()
        let unlocked = StackFixture.dimensions[1].replacingOccurrences(of: "|DIMENSIONLOCKED=TRUE", with: "|TEXTX=130mil|TEXTY=400mil")
        let (model, folder, viewer, board) = try await openPrimitives(data: fixture.data(fixture.boardText, dimensions: [StackFixture.dimensions[0], unlocked]))
        defer { try? FileManager.default.removeItem(at: folder) }
        let drawn = DrawnDimensions()
        let document = try #require(viewer.model).document
        let id = try #require(DimensionID(document, 1))
        let render: PcbPropertiesDraft.RenderDimensions = { await drawn.draw($0) }
        let draft = try #require(PcbPropertiesDraft([.dimension(id)], editor: board, unit: .mil, locale: posix, renderDimensions: render))
        #expect(draft.drawsPreview && !draft.showsOpenedSelection && draft.previewImage == nil)
        await draft.load()
        let unedited = try #require(draft.previewImage)
        let first = await drawn.texts.first?.first
        let original = try #require(first)
        draft.edit("Prefix", "W=")
        await draft.refreshPreview(after: .zero)
        let prefixed = try #require(draft.previewImage)
        let last = await drawn.texts.last?.first
        #expect(prefixed !== unedited && last?.hasPrefix("W=") == true && original.hasPrefix("W=") == false)
        draft.edit("Prefix", "")
        draft.edit("Text height", "wide")
        await draft.refreshPreview(after: .zero)
        let count = await drawn.texts.count
        #expect(draft.previewImage == nil && count == 2)
        let height = try #require(field(draft, "Text height")?.value)
        draft.edit("Text height", height)
        await draft.refreshPreview(after: .zero)
        #expect(draft.previewImage === unedited)
        // No renderer: the well shows the selection as opened until edited.
        let plain = try await self.draft(["Dimension(1)"], viewer, board)
        #expect(!plain.drawsPreview && plain.showsOpenedSelection)
        plain.edit("Prefix", "W=")
        #expect(!plain.drawsPreview && !plain.showsOpenedSelection)
        #expect(await closeDiscarding(model))
    }

    /// Cancel and Esc drop the draft: nothing is applied. A length off the tick grid says what is saved before Done.
    @Test(.isolatedSettings) func cancelDiscardsAndRoundingShowsBeforeDone() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await draft(["Track(0)"], viewer, board)
        draft.edit("Width", "0.1 mm")
        // 0.1 mm is 39370.08 ticks: saved as 39370, shown back in mm and mil.
        let saved = PropertyFormat.number(39_370 / LengthUnit.mm.ticks, digits: 8, locale: posix)
        #expect(draft.rounding("Width") == "Saved as \(saved) mm (3.937 mil), the nearest 0.0001 mil step")
        draft.edit("Start X", "wide")
        #expect(draft.rounding("Start X")?.hasPrefix("Enter a length") == true)
        _ = draft
        try await Task.sleep(for: .milliseconds(200))
        let state = try #require(await board.editor?.state())
        #expect(state.undoCount == 0 && !state.dirty && track(viewer, 0)?.width == 100_000)
        #expect(await closeDiscarding(model))
    }

    /// While Done's commit is queued or running the draft holds: typed text and a repeated Done are refused, so nothing is lost
    /// when the sheet closes on the first commit's answer.
    @Test(.isolatedSettings) func commitInFlightHoldsTheDraft() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await draft(["Track(0)"], viewer, board), gate = Gate()
        board.beforeEdit = { while !gate.open { try? await Task.sleep(for: .milliseconds(10)) } }
        defer { board.beforeEdit = nil }
        draft.edit("Width", "20 mil")
        let first = draft.submit()
        #expect(draft.committing)
        draft.edit("Width", "30 mil")
        await draft.setLocked(true)
        #expect(draft.fields["Width"] == "20 mil" && draft.fields["Locked"] == "No")
        #expect(await !draft.commit())
        gate.open = true
        #expect(await first.value && !draft.committing)
        try await until { track(viewer, 0)?.width == 200_000 }
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        #expect(await closeDiscarding(model))
    }

    /// A refused Done shows the session's reason and keeps the draft; a draft of a version another edit replaced is refused with
    /// the base-version conflict message.
    @Test(.isolatedSettings) func refusalAndStaleDraftKeepTheDraft() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await draft(["Track(0)"], viewer, board)
        draft.edit("Width", "-1 mil")
        #expect(await !draft.commit())
        #expect(draft.error == "Width must be greater than zero" && draft.fields["Width"] == "-1 mil" && !board.dirty)
        let stale = try await self.draft(["Via(0)"], viewer, board)
        draft.edit("Width", "20 mil")
        #expect(await draft.commit())
        stale.edit("Hole size", "20 mil")
        #expect(await !stale.commit())
        #expect(stale.error == PcbConstraintsModel.changedBoard && stale.fields["Hole size"] == "20 mil")
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        #expect(await closeDiscarding(model))
    }

    /// Several tracks: mixed fields stay empty and unwritten; unlocking lists the locked track's fields editable; Done writes only
    /// the changed fields, to each track, in one transaction.
    @Test(.isolatedSettings) func multiSelectionEditsOnlyChangedFields() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await draft(["Track(0)", "Track(3)"], viewer, board)
        #expect(field(draft, "Start Y")?.mixed == true && draft.fields["Start Y"] == "" && field(draft, "Locked")?.mixed == true)
        #expect(field(draft, "Width")?.editable == false)
        await draft.setLocked(false)
        #expect(field(draft, "Width")?.editable == true && draft.fields["Locked"] == "No")
        draft.edit("Width", "20 mil")
        #expect(draft.changes == ["Locked": "No", "Width": "20 mil"])
        #expect(await draft.commit())
        // The draft keeps the version its own edit produced: the editor's current one.
        #expect(draft.committedVersion != nil && draft.committedVersion == board.shownVersion)
        try await until { track(viewer, 0)?.width == 200_000 && track(viewer, 3)?.width == 200_000 }
        #expect(track(viewer, 0)?.startY == 0 && track(viewer, 3)?.startY == 1_500_000 && (track(viewer, 3)?.header.flags ?? 0) & 0x0004 != 0)
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        // One Undo reverts every selected track and leaves the board clean.
        try #require(EditorCommand.command("undo")).run(CommandContext(model: model))
        try await until { track(viewer, 0)?.width == 100_000 && track(viewer, 3)?.width == 100_000 && !board.dirty }
        #expect((track(viewer, 3)?.header.flags ?? 0) & 0x0004 == 0)
        let undone = try #require(await board.editor?.state())
        #expect(undone.undoCount == 0 && !undone.dirty)
        #expect(await closeDiscarding(model))
    }

    /// A text without a box lists Box width / Box height; turning the box on with both sizes commits one edit, one Undo back to clean.
    @Test(.isolatedSettings) func textBoxTurnsOnWithSizesInOneCommit() async throws {
        let (model, folder, viewer, board) = try await openPrimitives(data: PcbPrimitiveFixture.board(clean: true, textLength: 252, hello: [132: [5], 240: [0]]))
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await self.draft(["PcbText(2)"], viewer, board)
        #expect(field(draft, "Text box")?.editable == true && field(draft, "Box width")?.editable == true && field(draft, "Box height")?.editable == true)
        draft.edit("Text box", "Yes"); draft.edit("Box width", "200"); draft.edit("Box height", "100")
        #expect(await draft.commit() && draft.error == nil)
        let d = try #require(viewer.model).document
        try await until { viewer.model?.texts[TextID(d, 2)!]?.frame?.width == 2_000_000 }
        #expect(viewer.model?.texts[TextID(d, 2)!]?.frame?.height == 1_000_000)
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        try #require(EditorCommand.command("undo")).run(CommandContext(model: model))
        try await until { viewer.model?.texts[TextID(d, 2)!]?.frame == nil && !board.dirty }
        #expect(await closeDiscarding(model))
    }

    /// A size edit with Text box = No on a text without a box refuses and commits nothing.
    @Test(.isolatedSettings) func textBoxSizeWithBoxOffRefuses() async throws {
        let (model, folder, viewer, board) = try await openPrimitives(data: PcbPrimitiveFixture.board(clean: true, textLength: 252, hello: [132: [5], 240: [0]]))
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await self.draft(["PcbText(2)"], viewer, board)
        draft.edit("Text box", "No"); draft.edit("Box width", "200")
        #expect(await draft.commit() == false)
        #expect(try #require(await board.editor?.state()).undoCount == 0)
        #expect(await closeDiscarding(model))
    }

    /// A text edit commits once; one outside Windows-1252 shows the writer's refusal as soon as the preview pause ends (before
    /// Done) and clears when the draft is back in range; a component's designator or comment text lists read-only with the reason.
    @Test(.isolatedSettings) func textEditPreflightsBeforeDone() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        let long = try await draft(["PcbText(2)"], viewer, board)
        long.edit("Text", "HELLO\u{2192}")
        await long.refreshPreview(after: .zero)
        #expect(long.preflight?.contains("cannot save") == true)
        long.edit("Text", "HELLO!")
        await long.refreshPreview(after: .zero)
        #expect(long.preflight == nil)
        let draft = try await self.draft(["PcbText(3)"], viewer, board)
        draft.edit("Text", "RFE")
        #expect(await draft.commit())
        let d = try #require(viewer.model).document
        try await until { viewer.model?.texts[TextID(d, 3)!]?.text == "RFE" }
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        let comment = try await self.draft(["PcbText(1)"], viewer, board)
        #expect(field(comment, "Text")?.editable == false && field(comment, "Text")?.reason?.contains("comment of component U1") == true)
        #expect(await closeDiscarding(model))
    }

    /// Show name / Show comment read the stored NAMEON=T / COMMENTON=F as on / off, are enabled on an unlocked component, and toggling
    /// writes the Yes / No the session accepts.
    @Test(.isolatedSettings) func componentShowTogglesReadAndWriteTheStoredFlags() async throws {
        let (model, folder, viewer, board) = try await openPrimitives(clean: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await draft(["Component(0)"], viewer, board)
        #expect(field(draft, "Show name")?.editable == true && field(draft, "Show comment")?.editable == true)
        #expect(draft.fields["Show name"] == "Yes" && draft.fields["Show comment"] == "No")
        draft.edit("Show name", "No"); draft.edit("Show comment", "Yes")
        await draft.refreshPreview(after: .zero)
        #expect(draft.preflight == nil)
        #expect(await draft.commit())
        let d = try #require(viewer.model).document
        try await until { viewer.model?.components[ComponentID(d, 0)!]?.nameVisible == false }
        #expect(viewer.model?.components[ComponentID(d, 0)!]?.commentVisible == true)
        #expect(await closeDiscarding(model))
    }

    /// Done applies the typed fields once (a repeated Done applies nothing) as one undo step; the canvas, selection and its info
    /// follow the edited version, and Undo through the command table redraws the original.
    @Test(.isolatedSettings) func doneCommitsOnceAsOneUndoStepAndTheCanvasFollows() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        let object = try ref("Track(0)", viewer)
        viewer.selection = [object]
        let draft = try await draft(["Track(0)"], viewer, board), revision = viewer.revision
        #expect(field(draft, "Width")?.editable == true && field(draft, "Length")?.editable == false && field(draft, "Net")?.value == "GND")
        // The box shows the number; the unit is the field's (a typed one is kept).
        let width = try #require(field(draft, "Width"))
        #expect(draft.numericText(width) == "10")
        draft.setNumericText(width, "20")
        draft.edit("End X", "0.508mm")
        #expect(draft.changes == ["Width": "20 mil", "End X": "0.508mm"])
        #expect(draft.rounding("Width") == nil && draft.rounding("End X") == nil)
        async let first = draft.commit()
        async let second = draft.commit()
        let results = await [first, second]
        #expect(results.contains(true))
        #expect(await draft.commit() && draft.changes.isEmpty && draft.error == nil)
        let state = try #require(await board.editor?.state())
        #expect(state.undoCount == 1 && state.dirty)
        try await until { track(viewer, 0)?.width == 200_000 && viewer.revision > revision }
        #expect(track(viewer, 0)?.endX == 200_000 && viewer.selection == [object])
        #expect(viewer.selectionInfo?.properties.contains { $0.name == "Width" && $0.value.hasPrefix("0\(Locale.current.decimalSeparator ?? ".")508") } == true)
        try #require(EditorCommand.command("undo")).run(CommandContext(model: model))
        try await until { track(viewer, 0)?.width == 100_000 && !board.dirty }
        #expect(viewer.selection == [object])
        #expect(await closeDiscarding(model))
    }

    /// A polygon-owned track lists every field read-only with the reason; Done applies nothing.
    @Test(.isolatedSettings) func ownedPrimitiveIsReadOnlyWithItsReason() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await draft(["Track(1)"], viewer, board)
        #expect(draft.properties.allSatisfy { !$0.editable })
        #expect(field(draft, "Width")?.reason?.hasPrefix("Part of a polygon pour") == true)
        #expect(PcbPropertiesDraft.recordReason(draft.properties) == field(draft, "Width")?.reason)
        #expect(await draft.commit())
        #expect(try #require(await board.editor?.state()).undoCount == 0)
        #expect(await closeDiscarding(model))
    }

    /// A free pad lists its fields (with its net) and a Size X edit commits once.
    @Test(.isolatedSettings) func padFieldsAreEditable() async throws {
        let (model, folder, viewer, board) = try await openPrimitives()
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await draft(["Pad(1)"], viewer, board)
        #expect(field(draft, "Net")?.editable == true && field(draft, "Size X")?.editable == true && field(draft, "Designator")?.editable == true)
        #expect(PcbPropertiesDraft.blocks("Pad", draft.properties).first?.rows.contains { $0.keys == ["Net"] } == true)
        draft.edit("Size X", "45 mil")
        #expect(await draft.commit())
        let d = try #require(viewer.model).document
        try await until { viewer.model?.pads[PadID(d, 1)!]?.top.sizeX == 450_000 }
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        #expect(await closeDiscarding(model))
    }

    /// A polygon selection opens an editable draft (Name, Pour order, Ignore violations where its record stores them), with no
    /// drawn preview without a pour renderer (`polygonDraftDrawsTheRepouredDraft`); a Name edit commits once, one Undo back to clean.
    @Test(.isolatedSettings) func polygonDraftEditsNameOnce() async throws {
        let (model, folder, viewer, board) = try await openPrimitives(data: PcbPrimitiveFixture.board(clean: true, polygons: PcbPrimitiveFixture.polygonRecords))
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try #require(viewer.model).document
        let planeID = try #require(PolygonID(document, 3))
        let planeDraft = PcbPropertiesDraft([.polygon(planeID)], editor: board, unit: .mil, locale: posix, render: { _ in nil })
        let plane = try #require(planeDraft)
        await plane.load()
        #expect(field(plane, "Name")?.editable == false && field(plane, "Pour order")?.editable == false)
        let id = try #require(PolygonID(document, 1))
        let polygonDraft = PcbPropertiesDraft([.polygon(id)], editor: board, unit: .mil, locale: posix, render: { _ in nil })
        let draft = try #require(polygonDraft)
        await draft.load()
        #expect(draft.board == "PCB Polygon" && draft.kind == "Polygon" && !draft.drawsPreview && draft.showsOpenedSelection)
        #expect(field(draft, "Name")?.editable == true && field(draft, "Pour order")?.editable == true && field(draft, "Ignore violations")?.editable == true)
        #expect(PcbPropertiesDraft.blocks(draft.board, draft.properties).first?.rows.contains { $0.keys == ["Name"] } == true)
        draft.edit("Name", "Ground")
        #expect(await draft.commit())
        #expect(await draft.commit() && draft.error == nil)
        try await until { viewer.model?.polygons[id]?.name == "Ground" }
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        try #require(EditorCommand.command("undo")).run(CommandContext(model: model))
        try await until { viewer.model?.polygons[id]?.name == "GND" && !board.dirty }
        #expect(await closeDiscarding(model))
    }

    /// Pour-fields P4b: the modal's Repour applies the draft, then repours the polygon once: with "Repour polygons after
    /// modification" off, as a "Repour" step of its own (2 undo steps, the command's status line); with it on, the edit's own
    /// automatic repour is the only one (1 step, no command line); with no edit it just repours; a refused draft repours nothing.
    @Test(.isolatedSettings) func polygonDraftRepourRepoursOnce() async throws {
        var records = PcbPrimitiveFixture.polygonRecords
        records[1] = records[1].replacingOccurrences(of: "REMOVEDEAD=TRUE", with: "REMOVEDEAD=FALSE")
            + "|VX0=0mil|VY0=-1000mil|VX1=400mil|VY1=-1000mil|VX2=400mil|VY2=-800mil|VX3=0mil|VY3=-800mil"
        let (model, folder, viewer, board) = try await openPrimitives(data: PcbPrimitiveFixture.board(clean: true, polygons: records, headers: true))
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try #require(viewer.model).document
        let id = try #require(PolygonID(document, 1))
        func draft() async throws -> PcbPropertiesDraft {
            let made = PcbPropertiesDraft([.polygon(id)], editor: board, unit: .mil, locale: posix, render: { _ in nil })
            let draft = try #require(made)
            await draft.load()
            return draft
        }
        board.repoursAfterEdits = { false }
        let off = try await draft()
        let solid = viewer.model?.polygons[id]?.hatchStyle
        off.edit("Fill", "45 Degree")
        let offDone = await off.repour()
        #expect(offDone, "\(String(describing: off.error)) \(off.changes) \(String(describing: off.base))")
        let steps = await board.editor?.state().undoCount ?? -1
        #expect(viewer.model?.polygons[id]?.hatchStyle != solid && board.repourMessage?.hasPrefix("Repoured") == true, "\(String(describing: board.repourMessage)) \(String(describing: board.error)) \(steps)")
        #expect(try #require(await board.editor?.state()).undoCount == 2, "the edit, then the Repour step")
        let none = try await draft()
        #expect(await none.repour() && board.repourMessage?.hasPrefix("Repoured") == true, "no edit: it just repours")
        let refused = try await draft()
        refused.edit("Track width", "0")
        #expect(await !refused.repour() && refused.error != nil)
        board.repoursAfterEdits = { true }
        let on = try await draft()
        let before = try #require(await board.editor?.state()).undoCount
        on.edit("Fill", "Solid")
        #expect(await on.repour())
        await board.settleRepour()
        #expect(try #require(await board.editor?.state()).undoCount == before + 1, "the automatic repour joined the edit's step: no Repour step")
        #expect(await board.editor?.needsRepour() == [], "the automatic repour rebuilt the edited pour")
        // A Name edit is no pour setting: the automatic run skips it, so the explicit Repour repours (a Pour order edit is the same).
        let named = try await draft()
        named.edit("Name", "Renamed")
        #expect(await named.repour(), "\(String(describing: named.error))")
        #expect(board.repourMessage?.hasPrefix("Repoured") == true, "a Name edit with the setting on still repours: \(String(describing: board.repourMessage)) \(named.changes)")
        #expect(await closeDiscarding(model))
    }

    #if DEBUG
    /// U3: Done after the preview drew, the setting on: the automatic repour lands the drawn pieces (the landed board stores
    /// exactly them) and rebuilds nothing; a Done whose changes were not drawn rebuilds the pour.
    @Test(.isolatedSettings) func polygonDraftDoneLandsThePreview() async throws {
        var records = PcbPrimitiveFixture.polygonRecords
        records[1] = records[1].replacingOccurrences(of: "REMOVEDEAD=TRUE", with: "REMOVEDEAD=FALSE")
            + "|VX0=0mil|VY0=-1000mil|VX1=400mil|VY1=-1000mil|VX2=400mil|VY2=-800mil|VX3=0mil|VY3=-800mil"
        let (model, folder, viewer, board) = try await openPrimitives(data: PcbPrimitiveFixture.board(clean: true, polygons: records, headers: true))
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try #require(viewer.model).document
        let id = try #require(PolygonID(document, 1))
        board.repoursAfterEdits = { true }
        let drawn = DrawnPours()
        func done(_ fill: String, draws: Bool) async throws -> (rebuilds: Int, pieces: [PcbPour.Piece]?) {
            let made = PcbPropertiesDraft([.polygon(id)], editor: board, unit: .mil, locale: posix, renderPour: { await drawn.draw($1) })
            let draft = try #require(made)
            await draft.load()
            draft.edit("Fill", fill)
            if draws { await draft.refreshPreview(after: .zero) }
            let pieces = draws ? await drawn.calls.last?.pieces : nil
            WorkCount.reset(document)
            #expect(await draft.commit(), "\(String(describing: draft.error))")
            await board.settleRepour()
            #expect(await board.editor?.needsRepour() == [], "the automatic repour landed")
            return (PerfBaseline.work(document)["work.pourRebuilds"] ?? -1, pieces)
        }
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        let landed = try await done("45 Degree", draws: true)
        let pieces = try #require(landed.pieces), stored = try #require(await board.editor?.state().board)
        let b = try #require(PcbPour.delta(id, pieces: pieces, on: stored))
        #expect(!pieces.isEmpty && PcbPour.stores(b, on: stored), "the drawn pieces landed")
        #expect(landed.rebuilds == 0, "Done after the preview rebuilds nothing")
        let undrawn = try await done("90 Degree", draws: false).rebuilds
        #expect(undrawn == 1, "an undrawn Done rebuilds once: \(undrawn)")
        #expect(await closeDiscarding(model))
    }
    #endif

    /// Pour-fields P2: a polygon draft relists its fields with the draft's values, so Track width and Grid size grey out and back as Fill is picked.
    @Test(.isolatedSettings) func polygonDraftRelistsFillFields() async throws {
        let (_, folder, viewer, board) = try await openPrimitives(data: PcbPrimitiveFixture.board(clean: true, polygons: PcbPrimitiveFixture.polygonRecords))
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try #require(viewer.model).document
        let id = try #require(PolygonID(document, 1))
        let made = PcbPropertiesDraft([.polygon(id)], editor: board, unit: .mil, locale: posix, render: { _ in nil })
        let draft = try #require(made)
        await draft.load()
        draft.edit("Fill", "Solid")
        await draft.refreshPreview(after: .zero)
        #expect(field(draft, "Track width")?.editable == false && field(draft, "Grid size")?.editable == false)
        draft.edit("Fill", "45 Degree")
        await draft.refreshPreview(after: .zero)
        #expect(field(draft, "Track width")?.editable == true && field(draft, "Grid size")?.editable == true)
    }

    /// Pour-fields P4a: a polygon draft's well shows its stored copper before any edit, then each pour-setting draft repoured
    /// by the engine (never landed): Solid to 45 Degree draws 8 mil hatch tracks in a new image; a refused Track width keeps the
    /// last image; of two quick Track width edits, the shown image is the last one's.
    @Test(.isolatedSettings) func polygonDraftDrawsTheRepouredDraft() async throws {
        var records = PcbPrimitiveFixture.polygonRecords
        // An outline, and no dead copper removal: nothing of GND reaches this pour, which would leave no piece.
        records[1] = records[1].replacingOccurrences(of: "REMOVEDEAD=TRUE", with: "REMOVEDEAD=FALSE")
            + "|VX0=0mil|VY0=-1000mil|VX1=400mil|VY1=-1000mil|VX2=400mil|VY2=-800mil|VX3=0mil|VY3=-800mil"
        let (_, folder, viewer, board) = try await openPrimitives(data: PcbPrimitiveFixture.board(clean: true, polygons: records))
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try #require(viewer.model).document
        let id = try #require(PolygonID(document, 1))
        let drawn = DrawnPours()
        let made = PcbPropertiesDraft([.polygon(id)], editor: board, unit: .mil, locale: posix, renderPour: { await drawn.draw($1) })
        let draft = try #require(made)
        await draft.load()
        #expect(draft.drawsPreview && !draft.showsOpenedSelection)
        let stored = try #require(draft.previewImage)
        let opened = await drawn.calls
        #expect(opened.count == 1 && opened.first?.pieces == nil, "the stored copper first")
        draft.edit("Fill", "45 Degree")
        await draft.refreshPreview(after: .zero)
        let hatched = try #require(draft.previewImage)
        let poured = await drawn.calls.last?.pieces
        let widths = poured?.map(\.width) ?? []
        #expect(hatched !== stored && !widths.isEmpty && widths.allSatisfy { $0 == 80_000 }, "\(String(describing: poured))")
        let count = await drawn.calls.count
        draft.edit("Track width", "0")
        await draft.refreshPreview(after: .zero)
        let after = await drawn.calls.count
        #expect(draft.previewImage === hatched && after == count, "a refused value keeps the last image")
        draft.edit("Track width", "10mil")
        let first = Task { await draft.refreshPreview(after: .zero) }
        try await Task.sleep(for: .milliseconds(5))
        draft.edit("Track width", "12mil")
        first.cancel()
        await draft.refreshPreview(after: .zero)
        await first.value
        let calls = await drawn.calls
        let last = try #require(calls.last { $0.pieces?.first?.width == 120_000 })
        #expect(draft.previewImage === last.image, "the last edit's repour is shown")
        #expect(viewer.model?.polygons[id]?.hatchStyle == "Solid" && !board.dirty, "the draft repour never lands")
    }

    /// The well's spinner flag: `repouring` is up while a polygon draw runs (also two at once, a cancelled one ending while the
    /// newer draws) and down after both.
    @Test(.isolatedSettings) func polygonDraftRepouringFollowsTheDraw() async throws {
        let (_, folder, viewer, board) = try await openPrimitives(data: PcbPrimitiveFixture.board(clean: true, polygons: PcbPrimitiveFixture.polygonRecords))
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try #require(viewer.model).document
        let id = try #require(PolygonID(document, 1))
        let gate = PourGate(), drawn = DrawnPours()
        let made = PcbPropertiesDraft([.polygon(id)], editor: board, unit: .mil, locale: posix, renderPour: { await gate.wait(); return await drawn.draw($1) })
        let draft = try #require(made)
        await gate.open()
        await draft.load()
        await gate.close()
        #expect(!draft.repouring)
        draft.edit("Fill", "45 Degree")
        let first = Task { await draft.refreshPreview(after: .zero) }
        try await until { draft.repouring }
        first.cancel()
        draft.edit("Track width", "12mil")
        let second = Task { await draft.refreshPreview(after: .zero) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(draft.repouring)
        await gate.open()
        await first.value; await second.value
        #expect(!draft.repouring)
    }

    /// Pcb-properties P4: a free region (its Regions6 row) gets a draft listing Outline editable; an Outline edit commits once,
    /// one Undo back to clean. Its shape twin, what a canvas click selects, drafts the same row.
    @Test(.isolatedSettings) func regionOutlineDraftCommitsOnce() async throws {
        let (model, folder, viewer, board) = try await openPrimitives(data: PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(), clean: true, owned: true))
        defer { try? FileManager.default.removeItem(at: folder) }
        // A canvas click selects the shape twin (same slot): its draft is the region row's.
        let document = try #require(viewer.model).document
        let twin = try #require(PcbPropertiesDraft([.primitive(document, PrimitiveRef(.shapeBasedRegions, 0))], editor: board, unit: .mil))
        #expect(twin.objects == [.primitive(document, PrimitiveRef(.regions, 0))])
        await twin.load()
        #expect(field(twin, "Outline")?.editable == true)
        let draft = try await draft(["Region(0)"], viewer, board)
        #expect(draft.board == "Region" && draft.kind == "Region")
        let shown = try #require(field(draft, "Outline"))
        #expect(shown.editable && shown.value == "0, 0; 100, 0; 100, 100; 0, 100 mil")
        var outline = try #require(PcbOutlineText(shown.value))
        outline.makeArc(vertex: 1)
        draft.edit("Outline", outline.text)
        #expect(await draft.commit())
        try await until { viewer.model?.regionOutline(0)?[1].isArc == true }
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        try #require(EditorCommand.command("undo")).run(CommandContext(model: model))
        try await until { viewer.model?.regionOutline(0)?[1].isArc == false && !board.dirty }
        #expect(await closeDiscarding(model))
    }
    /// P6: a dimension drafts the Dimension modal: the mockup's sections, editable Units, read-only span with its reason, no
    /// drawn preview only with a renderer (`dimensionDraftWellShowsOnlyTheDraft`); Done commits one transaction; a locked record lists everything read-only.
    @Test(.isolatedSettings) func dimensionDraftsAndCommitsUnits() async throws {
        let fixture = StackFixture()
        let unlocked = StackFixture.dimensions[1].replacingOccurrences(of: "|DIMENSIONLOCKED=TRUE", with: "|TEXTX=130mil|TEXTY=400mil")
        let (model, folder, viewer, board) = try await openPrimitives(data: fixture.data(fixture.boardText, dimensions: [StackFixture.dimensions[0], unlocked]))
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = try await draft(["Dimension(1)"], viewer, board)
        #expect(draft.board == "Dimension" && draft.kind == "Dimension" && !draft.drawsPreview && draft.showsOpenedSelection)
        #expect(field(draft, "Units")?.editable == true && field(draft, "To X")?.editable == false && field(draft, "To X")?.reason?.contains("span") == true)
        let blocks = PcbPropertiesDraft.blocks("Dimension", draft.properties)
        #expect(blocks.map(\.title) == ["Kind", "Placement", "Value", "Text", "Lines & Arrows"])
        #expect(blocks.flatMap(\.rows).contains { $0.label == "Decimals" && $0.keys == ["Precision"] } && blocks.flatMap(\.rows).contains { $0.label == "Beyond" && $0.keys == ["Extension offset"] })
        let opened = try #require(viewer.model)
        let before = opened.dimensionRecords
        let id = try #require(DimensionID(opened.document, 1))
        #expect(draft.objects == [.dimension(id)])
        draft.edit("Units", "Mils")
        #expect(!draft.showsOpenedSelection)
        #expect(await draft.commit())
        try await until { viewer.model?.dimensionRecords[1].values.unit == "Mils" }
        // The commit changes only Units of that record: the other record and the rest of this one are untouched, and the selection stays.
        let after = try #require(viewer.model).dimensionRecords
        var expected = before[1]
        expected.values.unit = "Mils"
        #expect(after[0] == before[0] && after[1].values == expected.values && after[1].slot == 1 && after.count == before.count)
        #expect(draft.objects == [.dimension(id)])
        #expect(try #require(await board.editor?.state()).undoCount == 1)
        // The undecoded radial record lists Kind and Layer only, read-only.
        let radial = try await self.draft(["Dimension(0)"], viewer, board)
        #expect(radial.properties.map(\.key) == ["Kind", "Layer"] && radial.properties.allSatisfy { !$0.editable })
        #expect(await closeDiscarding(model))
    }
}
