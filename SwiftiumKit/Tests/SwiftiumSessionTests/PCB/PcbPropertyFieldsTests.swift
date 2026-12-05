import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// Pcb-properties P2: the Properties modal's field listing of an editing state, and the private re-listing of an unlocked draft.
@Suite struct PcbPropertyFieldsTests {
    @Test func unlockedDraftListsEditableFieldsWithoutPublishing() async throws {
        let folder = Corpus.package.appending(path: ".build/pcb-property-fields-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let state = await editor.state(), board = state.board, posix = Locale(identifier: "en_US_POSIX")
        func ref(_ text: String) throws -> ObjectRef { try #require(ObjectRef(text, document: board.document)) }
        func field(_ text: String, _ key: String, _ values: [String: String] = [:]) throws -> LibraryProperty? {
            try state.properties(of: ref(text), setting: values, unit: .mil, locale: posix)?.first { $0.key == key }
        }
        #expect(try field("Track(0)", "Width")?.editable == true)
        let locked = try #require(try field("Track(3)", "Width"))
        #expect(!locked.editable && locked.reason?.hasPrefix("Locked") == true)
        #expect(try field("Track(3)", "Width", ["Locked": "No"])?.editable == true)
        #expect(try field("Track(3)", "Locked", ["Locked": "No"])?.value == "No")
        // Polygon-owned stays read-only; a refused value lists the version's fields.
        #expect(try field("Track(1)", "Width", ["Locked": "No"])?.editable == false)
        #expect(try field("Track(3)", "Width", ["Width": "-1"])?.editable == false)
        let component = try #require(board.components.ids.first { _ in true }), polygon = try #require(board.polygons.ids.first { _ in true })
        #expect(state.properties(of: .component(component), unit: .mil)?.first { $0.key == "X" }?.editable == true)
        #expect(state.properties(of: .polygon(polygon), unit: .mil)?.first { $0.key == "Name" }?.editable == true)
        // The preview's input: the draft's values on this version, nothing applied; a refused value throws.
        let edited = try state.edited(try [ref("Track(0)")], setting: ["Width": "20mil"], unit: .mil, locale: posix)
        if case let .track(track)? = edited.first?.value { #expect(track.width == 200_000) } else { Issue.record("no track") }
        #expect(throws: CommandError.self) { try state.edited(try [ref("Track(0)")], setting: ["Width": "-1mil"], unit: .mil, locale: posix) }
        #expect(throws: CommandError.self) { try state.edited(try [ref("Track(1)")], setting: ["Width": "20mil"], unit: .mil, locale: posix) }
        let after = await editor.state()
        #expect(after.version == state.version && !after.dirty)
        await project.close()
    }

    /// The Dimension Properties preview's input: the dimensions as the edit sets them on a private copy; a refused value
    /// (a radial From X, a read-only key) throws and the version is untouched.
    @Test func editedDimensionsPreviewWithoutPublishing() async throws {
        let folder = Corpus.package.appending(path: ".build/pcb-property-fields-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Dimensions.PcbDoc")
        let fixture = StackFixture()
        let unlocked = StackFixture.dimensions[1].replacingOccurrences(of: "|DIMENSIONLOCKED=TRUE", with: "|TEXTX=130mil|TEXTY=400mil")
        try fixture.data(fixture.boardText, dimensions: [StackFixture.dimensions[0], unlocked]).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let state = await editor.state(), posix = Locale(identifier: "en_US_POSIX")
        func ref(_ text: String) throws -> ObjectRef { try #require(ObjectRef(text, document: state.board.document)) }
        let plain = try state.editedDimensions([ref("Dimension(1)")], setting: [:], unit: .mil, locale: posix)
        #expect(plain == [try #require(state.board.dimension(slot: 1))])
        let units = try state.editedDimensions([ref("Dimension(1)")], setting: ["Units": "Mils"], unit: .mil, locale: posix)
        #expect(units.count == 1 && units[0].slot == 1 && units[0].text != plain[0].text)
        let prefixed = try state.editedDimensions([ref("Dimension(1)")], setting: ["Prefix": "W="], unit: .mil, locale: posix)
        #expect(prefixed[0].text.hasPrefix("W="))
        let moved = try state.editedDimensions([ref("Dimension(1)")], setting: ["From X": "20"], unit: .mil, locale: posix)
        #expect(moved[0] != plain[0])
        #expect(throws: CommandError.self) { try state.editedDimensions([ref("Dimension(0)")], setting: ["From X": "20"], unit: .mil, locale: posix) }
        #expect(throws: CommandError.self) { try state.editedDimensions([ref("Dimension(1)")], setting: ["To X": "20"], unit: .mil, locale: posix) }
        let after = await editor.state()
        #expect(after.version == state.version && !after.dirty && after.board.dimensionRecords == state.board.dimensionRecords)
        await project.close()
    }

    /// A component draft previews its children as `MoveComponent` moves them; the preflight returns the writer's refusal of a
    /// text outside Windows-1252 and nil for a longer one. Nothing is published.
    @Test func componentPreviewAndDraftPreflight() async throws {
        let folder = Corpus.package.appending(path: ".build/pcb-property-fields-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Clean.PcbDoc")
        try PcbPrimitiveFixture.board(clean: true).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let state = await editor.state(), posix = Locale(identifier: "en_US_POSIX")
        func ref(_ text: String) throws -> ObjectRef { try #require(ObjectRef(text, document: state.board.document)) }
        let children = try state.edited([ref("Component(0)")], setting: ["X": "1010"], unit: .mil, locale: posix)
        #expect(Set(children.map(\.ref.description)) == ["Track(2)", "Pad(0)", "PcbText(0)", "PcbText(1)", "PcbText(3)"])
        if case let .pad(pad)? = children.first(where: { $0.ref.kind == .pads })?.value { #expect(pad.x == 1_100_000) } else { Issue.record("no pad") }
        #expect(try state.properties(of: ref("Component(0)"), setting: ["X": "1010"], unit: .mil, locale: posix)?.first { $0.key == "X" }?.value == "1010 mil")
        #expect(throws: CommandError.self) { try state.edited([ref("Component(1)")], setting: ["X": "1010"], unit: .mil, locale: posix) }
        // An unlocking draft previews the move and lists the lock-guarded fields editable.
        _ = try state.edited([ref("Component(1)")], setting: ["Locked": "No", "X": "1010"], unit: .mil, locale: posix)
        #expect(try state.properties(of: ref("Component(1)"), setting: ["Locked": "No"], unit: .mil, locale: posix)?.first { $0.key == "Show name" }?.editable == true)
        #expect(state.preflight([try ref("Component(1)")], setting: ["Locked": "No", "X": "1010"], unit: .mil, locale: posix) == nil)
        #expect(state.preflight([try ref("PcbText(2)")], setting: ["Text": "HELLO\u{2192}"], unit: .mil, locale: posix)?.contains("Windows-1252 characters only") == true)
        #expect(state.preflight([try ref("PcbText(2)")], setting: ["Text": "HELLO!"], unit: .mil, locale: posix) == nil)
        #expect(state.preflight([try ref("Component(1)")], setting: ["X": "1010"], unit: .mil, locale: posix)?.contains("locked") == true)
        #expect(state.preflight([try ref("Pad(3)")], setting: ["Size X": "40mil"], unit: .mil, locale: posix)?.contains("shared") == true)
        let after = await editor.state()
        #expect(after.version == state.version && !after.dirty)
        await project.close()
    }

    /// One command edits several objects as one undo step; one refused object refuses the whole edit.
    @Test func severalObjectsInOneEdit() async throws {
        let folder = Corpus.package.appending(path: ".build/pcb-property-fields-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let board = await editor.state().board, posix = Locale(identifier: "en_US_POSIX")
        func refs(_ texts: String...) throws -> [ObjectRef] { try texts.map { try #require(ObjectRef($0, document: board.document)) } }
        func widths() async -> [Int64?] { let b = await editor.state().board; return [0, 3].map { TrackID(b.document, $0).flatMap { b.tracks[$0]?.width } } }
        let values = ["Locked": "No", "Width": "20mil"]
        await #expect(throws: CommandError.self) {
            try await editor.apply([.primitive(PcbPrimitiveEdit(try refs("Track(0)", "Track(1)"), values, locale: posix))], base: await editor.current.token)
        }
        #expect(await widths() == [100_000, 100_000])
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit(try refs("Track(0)", "Track(3)"), values, locale: posix))], base: await editor.current.token)
        #expect(await widths() == [200_000, 200_000])
        #expect(await editor.state().undoCount == 1)
        _ = try await editor.undo()
        #expect(await widths() == [100_000, 100_000])
        #expect(await !editor.state().dirty)
        await project.close()
    }

    /// Pcb-properties P4: a region draft previews its outline as `setRegion` sets it (plain contour), a refused outline throws, and
    /// the preflight passes a valid edit and gives the locked refusal. Nothing is published.
    @Test func regionPreviewAndPreflight() async throws {
        let folder = Corpus.package.appending(path: ".build/pcb-property-fields-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Regions.PcbDoc")
        try PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(), clean: true, owned: true).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let state = await editor.state(), posix = Locale(identifier: "en_US_POSIX")
        let region = try #require(ObjectRef("Region(1)", document: state.board.document))
        let outline = try #require(state.properties(of: region, unit: .mil, locale: posix)?.first { $0.key == "Outline" })
        #expect(outline.editable && outline.value == "200, 2000 arc 300, 2000 cw; 300, 2100; 300, 2000 mil")
        // The last vertex moved 10 mil right: the plain ring ends there; the shown text set back is the version's region.
        let moved = "200, 2000 arc 300, 2000 cw; 300, 2100; 310, 2000 mil"
        let edited = try state.edited([region], setting: ["Outline": moved], unit: .mil, locale: posix)
        guard edited.count == 1, case let .region(_, _, ring, holes) = edited[0].value else { Issue.record("no region"); return }
        #expect(edited[0].ref == PrimitiveRef(.regions, 1) && holes.isEmpty && ring.contains(SchematicPoint(x: 3_100_000, y: 20_000_000)))
        let unchanged = try state.edited([region], setting: ["Outline": outline.value], unit: .mil, locale: posix)
        if case let .region(_, _, ring, _)? = unchanged.first?.value { #expect(!ring.contains(SchematicPoint(x: 3_100_000, y: 20_000_000))) } else { Issue.record("no region") }
        for refused in ["0, 0; 1, 1 mil", "200, 2000 arc 300, 2000 cw; 300, 2150; 300, 2000 mil", "junk"] {
            #expect(throws: CommandError.self, "\(refused)") { try state.edited([region], setting: ["Outline": refused], unit: .mil, locale: posix) }
        }
        #expect(state.preflight([region], setting: ["Outline": moved], unit: .mil, locale: posix) == nil)
        let locked = try #require(ObjectRef("Region(4)", document: state.board.document))
        #expect(state.preflight([locked], setting: ["Outline": "0, 0; 1, 0; 1, 1 mil"], unit: .mil, locale: posix)?.contains("Locked") == true)
        #expect(throws: CommandError.self) { try state.edited([locked], setting: ["Outline": "0, 0; 1, 0; 1, 1 mil"], unit: .mil, locale: posix) }
        let after = await editor.state()
        #expect(after.version == state.version && !after.dirty)
        await project.close()
    }

    /// Screenshot support (not a check): `SWIFTIUM_WRITE_REGION_FIXTURE=<folder>` writes the region fixture board and a project
    /// listing it, to open with `-openProject <folder>/regionfix.PrjPcb -select 'region:#1'` (Region(0) a square with a hole,
    /// Region(1) a quarter disc with a clockwise arc, Region(4) locked; U1 owns children, U2 is locked).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTIUM_WRITE_REGION_FIXTURE"] != nil))
    func writeRegionFixture() throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SWIFTIUM_WRITE_REGION_FIXTURE"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(), clean: true, owned: true).write(to: folder.appending(path: "regionfix.PcbDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=regionfix.PcbDoc\n".utf8).write(to: folder.appending(path: "regionfix.PrjPcb"))
    }

    #if DEBUG
    /// Done after the draft's preflight: the commit of exactly the preflighted edit on the preflighted version publishes the
    /// preflight's checked document (no commit check, encode or verify); a changed draft, a moved base or a refused preflight runs the
    /// commit check as before (1e: `check` 1, the full writer in the background), with the same result. Undo still returns to clean.
    @Test func commitReusesTheMatchingPreflight() async throws {
        let folder = Corpus.package.appending(path: ".build/pcb-property-fields-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let document = await editor.state().board.document, posix = Locale(identifier: "en_US_POSIX")
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        let track = [try #require(ObjectRef("Track(0)", document: document))]
        func edit(_ width: String) -> PcbEdit { .primitive(PcbPrimitiveEdit(track, ["Width": width], unit: .mil, locale: posix)) }
        func width() async -> Int64? { let b = await editor.state().board; return TrackID(b.document, 0).flatMap { b.tracks[$0]?.width } }
        /// The writer work (check + encode + verify) of one commit of `width` on the current version, after `preflight` on that state.
        func commit(_ width: String, after preflight: String?, on state: PcbEditingState? = nil) async throws -> Int {
            let current = await editor.state(), state = state ?? current
            if let preflight { _ = state.preflight(track, setting: ["Width": preflight], unit: .mil, locale: posix) }
            WorkCount.reset(document)
            _ = try await editor.apply([edit(width)], base: current.version, label: "Track Properties")
            return WorkCount.count(.check, document) + WorkCount.count(.encode, document) + WorkCount.count(.verify, document)
        }

        #expect(try await commit("20mil", after: "20mil") == 0)
        #expect(await width() == 200_000)
        // A changed draft, then no preflight at all (the entry was taken by the commit above).
        #expect(try await commit("21mil", after: "30mil") == 1)
        #expect(await width() == 210_000)
        #expect(try await commit("22mil", after: nil) == 1)
        #expect(await width() == 220_000)
        // A preflight on a version the board has left; a refused preflight.
        let stale = await editor.state()
        _ = try await editor.apply([edit("23mil")], base: stale.version, label: "Track Properties")
        #expect(try await commit("24mil", after: "24mil", on: stale) == 1)
        #expect(await width() == 240_000)
        #expect(try await commit("25mil", after: "-1mil") == 1)
        #expect(await width() == 250_000)
        // The stale base is refused even with a matching preflight entry.
        _ = stale.preflight(track, setting: ["Width": "26mil"], unit: .mil, locale: posix)
        await #expect(throws: CommandError.self) { try await editor.apply([edit("26mil")], base: stale.version, label: "Track Properties") }
        // A reused commit is one undo step back to clean.
        let undos = await editor.state().undoCount
        #expect(try await commit("27mil", after: "27mil") == 0)
        #expect(await editor.state().undoCount == undos + 1)
        for _ in 0..<(undos + 1) { _ = try await editor.undo() }
        #expect(await width() == 100_000)
        #expect(await !editor.state().dirty)
        await project.close()
    }
    #endif
}
