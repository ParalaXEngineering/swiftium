import AltiumFormats
import Foundation
@testable import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// Q-P1: a scene patched from the previous version's (`PCBScene(patching:)`) is exactly the full build, through an edit, its undo
/// and its redo; a change the patch cannot express falls back (nil).
@Suite struct PCBScenePatchTests {
    private let posix = Locale(identifier: "en_US_POSIX")

    /// Every stored field: objects in order, layers, bounds, issues, drill-only objects, text knock-outs, stroke lines, text context.
    static func expectEqual(_ patched: PCBScene, _ full: PCBScene, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
        func issues(_ scene: PCBScene) -> [String] { scene.issues.map { "\($0.object.map { String(describing: $0) } ?? "-") \($0.message)" } }
        #expect(patched.objects.count == full.objects.count, "\(label) object count", sourceLocation: sourceLocation)
        #expect(patched.objects == full.objects, "\(label) objects", sourceLocation: sourceLocation)
        #expect(patched.layers == full.layers, "\(label) layers", sourceLocation: sourceLocation)
        #expect(patched.bounds == full.bounds, "\(label) bounds", sourceLocation: sourceLocation)
        #expect(issues(patched) == issues(full), "\(label) issues", sourceLocation: sourceLocation)
        #expect(patched.drillOnly == full.drillOnly, "\(label) drill-only", sourceLocation: sourceLocation)
        #expect(patched.document == full.document, "\(label) document", sourceLocation: sourceLocation)
        #expect(patched.textKnockouts == full.textKnockouts, "\(label) text knock-outs", sourceLocation: sourceLocation)
        #expect(patched.strokeLines == full.strokeLines, "\(label) stroke lines", sourceLocation: sourceLocation)
        #expect(patched.textContext == full.textContext, "\(label) text context", sourceLocation: sourceLocation)
    }

    private func board(_ document: PcbDocument) -> Board { document.board.withMaskDefaults(solder: 40_000, paste: 0) }

    private func edit(_ text: String, _ values: [String: String], _ document: PcbDocument) throws -> PcbDocument {
        try PcbPrimitiveEdit(try #require(ObjectRef(text, document: document.board.document)), values, unit: .mil, locale: posix).apply(to: document)
    }

    /// Edit, undo and redo as the session's scene builder sees them: each patches the scene of the version before.
    private func patches(_ text: String, _ values: [String: String], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let before = board(opened), after = board(try edit(text, values, opened))
        var scene = PCBScene(before)
        for (label, old, new) in [("edit", before, after), ("undo", after, before), ("redo", before, after)] {
            let patched = try #require(PCBScene(patching: scene, from: old, to: new), "\(text) \(values) \(label) fell back", sourceLocation: sourceLocation)
            Self.expectEqual(patched, PCBScene(new), "\(text) \(values) \(label)", sourceLocation: sourceLocation)
            scene = patched
        }
    }

    /// The full build's parallel parts (tracks in four slot ranges, the other kinds in three more) against the same parts run in
    /// order on one thread.
    private func expectPartsEqual(_ board: Board, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let parallel = PCBSceneBuilder.build(board, text: .init()), serial = PCBSceneBuilder.build(board, text: .init(), parallelParts: false)
        #expect(!parallel.objects.isEmpty, sourceLocation: sourceLocation)
        Self.expectEqual(parallel, serial, label, sourceLocation: sourceLocation)
    }

    @Test func parallelFullBuildEqualsSerialOnAGeneratedBoard() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        var board = self.board(opened)
        let id = try #require(TrackID(board.document, 0))
        let template = try #require(board.tracks[id])
        for i in 0..<60 {
            var t = template
            t.startY += Int64(i) * 10_000; t.endY = t.startY + Int64(i % 7) * 5_000
            if i == 30 { t.endX = .max / 2 } // an issue: outside the supported coordinate range
            board.tracks.append(t)
        }
        let first = board.contours.append([ContourPoint(x: 0, y: 0), ContourPoint(x: 3_000_000, y: 0), ContourPoint(x: 3_000_000, y: 3_000_000), ContourPoint(x: 0, y: 3_000_000)])
        board.regions.append(Region(header: template.header, kind: 0, contours: first..<first + 1))
        let serial = PCBSceneBuilder.build(board, text: .init(), parallelParts: false)
        #expect(Set(serial.objects.map(\.identity.kind)).isSuperset(of: [.tracks, .pads, .vias, .texts, .regions]) && serial.issues.contains { $0.object != nil })
        expectPartsEqual(board, "generated")
    }

    /// With no text or one, the text parts must not both emit the board's embedded-font issues.
    @Test func embeddedFontIssuesAreEmittedOnceWithFewTexts() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        var board = self.board(opened)
        let textID = try #require(TextID(board.document, 0)), template = try #require(board.texts[textID])
        board.embeddedFontIssues = ["embedded font issue"]
        board.texts = Table(document: board.document)
        for count in 0...1 {
            if count == 1 { board.texts.append(template) }
            let parallel = PCBSceneBuilder.build(board, text: .init()), serial = PCBSceneBuilder.build(board, text: .init(), parallelParts: false)
            #expect(serial.issues.filter { $0.message == "embedded font issue" }.count == 1, "\(count) texts")
            Self.expectEqual(parallel, serial, "\(count) texts")
        }
    }

    @Test func parallelFullBuildEqualsSerialOnTheTIBoard() async throws {
        let source = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("TI board missing: \(source.path)") }
        expectPartsEqual(board(try await PcbDocument(data: Data(contentsOf: source))), "TI")
    }

    /// A polygon's name draws nothing (pcb-editing `#polygon-fields`): the scene patches (to itself) instead of a full build.
    @Test func polygonNameEditPatches() async throws {
        try await patches("Polygon(0)", ["Name": "Pour"])
    }

    @Test func viaEditsPatch() async throws {
        try await patches("Via(0)", ["Diameter": "60mil"])
        try await patches("Via(0)", ["X": "310mil", "Y": "-5mil"])
        try await patches("Via(0)", ["Net": "VCC"])
    }

    /// Track(0) sits on the scene's edge: its edits also recompute the bounds.
    @Test func trackEditsPatch() async throws {
        try await patches("Track(0)", ["Width": "20mil"])
        try await patches("Track(0)", ["Start X": "1mil", "End Y": "2mm"])
        try await patches("Fill(0)", ["Center X": "500mil", "Width": "80mil"])
        try await patches("Arc(0)", ["Radius": "60mil", "Start angle": "45", "Width": "12mil"])
        try await patches("Arc(0)", ["Center X": "210mil"])
    }

    /// A pad's lock (no drawn field), size and place, free (Pad(1), Top SMD) and owned (Pad(0), Multi-Layer with a hole and its
    /// own stack): its copper, holes and mask and paste openings replace its old ones.
    @Test func padEditsPatch() async throws {
        try await patches("Pad(1)", ["Locked": "Yes"])
        try await patches("Pad(1)", ["Size X": "50mil"])
        try await patches("Pad(1)", ["X": "1500mil", "Rotation": "30"])
        try await patches("Pad(0)", ["Locked": "Yes"])
        try await patches("Pad(0)", ["X": "900mil"])
        // Its own stack's sizes change with the row (`PcbProperties.store`).
        try await patches("Pad(0)", ["Size X": "41mil"])
    }

    /// The TI board's first pad (of the first 200) whose Properties Size X edit the preflight accepts, as the large-board timing
    /// scenario picks it: the session's next scene patches and equals the full build.
    @Test func tiPadSizeEditPatches() async throws {
        let source = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("TI board missing: \(source.path)") }
        let folder = Corpus.package.appending(path: ".build/pcb-scene-patch-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.pcbEditor(at: file.path)
        _ = try await project.pcbPicker(at: file.path)
        let state = await editor.state(), board = state.document.board, values = ["Size X": "41mil"]
        let ref = try #require(board.pads.ids.lazy.compactMap { ObjectRef("Pad(\($0.slot))", document: board.document) }
            .prefix(200).first { state.preflight([$0], setting: values, unit: .mil, locale: posix) == nil })
        #if DEBUG
        WorkCount.track(board.document); defer { WorkCount.untrack(board.document) }
        #endif
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit([ref], values, unit: .mil, locale: posix))], base: state.version, label: "Pad Properties")
        let picker = try await project.pcbPicker(at: file.path).value
        #if DEBUG
        #expect(WorkCount.count(.scene, board.document) == 0 && WorkCount.count(.scenePatch, board.document) == 1, "\(ref) patched")
        #expect(WorkCount.count(.index, board.document) == 0, "\(ref) index patched")
        #expect(WorkCount.count(.pickerScan, board.document) == 0, "\(ref) picker reused")
        #endif
        Self.expectEqual(picker.scene, PCBScene(picker.board, text: picker.scene.textContext), "TI \(ref)")
        Self.expectSamePicker(picker, PCBPicker(scene: picker.scene, board: picker.board, index: picker.index), "TI \(ref)")
        await project.close()
    }

    /// C2: an added row of each kind (an append; a Multi-Layer pad with its openings and hole), its removal and the undo of the
    /// append (the older snapshot has fewer slots) each patch the scene of the version before, equal to a full build; the picker
    /// reuses the previous one across them (equal to a fresh picker, no scan), and the index patches (equal queries).
    @Test func addedAndRemovedRowsPatch() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let before = board(opened), document = before.document
        var pads: [Pad] = []
        for slot: UInt32 in [1, 0] { var pad = try #require(before.pads[PadID(document, slot)!]); pad.x += 2_500_000; pad.designator = "9"; pads.append(pad) }
        var track = try #require(before.tracks[TrackID(document, 0)!]); track.startY += 4_000_000; track.endY = track.startY
        var arc = try #require(before.arcs[ArcID(document, 0)!]); arc.centerX += 3_000_000
        var fill = try #require(before.fills[FillID(document, 0)!]); fill.x1 += 3_000_000; fill.x2 += 3_000_000
        var via = try #require(before.vias[ViaID(document, 0)!]); via.x += 2_000_000
        var text = try #require(before.texts[TextID(document, 2)!]); text.x += 2_000_000; text.text = "ADDED"
        var textOnNewLayer = text; textOnNewLayer.header.layer = PcbLayer(0x0102_0005)
        let additions: [(String, (inout Board) -> PrimitiveRef)] = [
            ("track", { .init(.tracks, $0.tracks.append(track).slot) }), ("arc", { .init(.arcs, $0.arcs.append(arc).slot) }),
            ("fill", { .init(.fills, $0.fills.append(fill).slot) }), ("SMD pad", { .init(.pads, $0.pads.append(pads[0]).slot) }),
            ("Multi-Layer pad", { .init(.pads, $0.pads.append(pads[1]).slot) }), ("via", { .init(.vias, $0.vias.append(via).slot) }),
            ("text", { .init(.texts, $0.texts.append(text).slot) }), ("text on a new layer", { .init(.texts, $0.texts.append(textOnNewLayer).slot) }),
            // Its stack is appended with it: the undo's dead gap slot keeps the index (`samePadStacks` reads live slots only).
            ("pad with its own stack", {
                var pad = pads[1]
                if let s = pad.stack { $0.padStacks.append($0.padStacks[Int(s)]); pad.stack = UInt32($0.padStacks.count - 1) }
                return .init(.pads, $0.pads.append(pad).slot)
            }),
        ]
        for (label, add) in additions {
            var added = before
            let ref = add(&added)
            var removed = added
            switch ref.kind {
            case .tracks: try removed.tracks.remove(TrackID(document, ref.slot)!)
            case .arcs: try removed.arcs.remove(ArcID(document, ref.slot)!)
            case .fills: try removed.fills.remove(FillID(document, ref.slot)!)
            case .pads: try removed.pads.remove(PadID(document, ref.slot)!)
            case .vias: try removed.vias.remove(ViaID(document, ref.slot)!)
            default: try removed.texts.remove(TextID(document, ref.slot)!)
            }
            var picker = PCBPicker(scene: PCBScene(before), board: before, index: SpatialIndex(before))
            for (step, old, new) in [("added", before, added), ("removed", added, removed), ("added again", removed, added), ("undone", added, before)] {
                let scene = try #require(PCBScene(patching: picker.scene, from: old, to: new), "\(label) \(step) fell back")
                Self.expectEqual(scene, PCBScene(new), "\(label) \(step)")
                let index = try #require(SpatialIndex(patching: picker.index, from: old, to: new), "\(label) \(step) index fell back")
                #if DEBUG
                WorkCount.track(document); defer { WorkCount.untrack(document) }
                #endif
                let next = PCBPicker(scene: scene, board: new, index: index, reusing: picker)
                #if DEBUG
                // A removed pad or via whose openings reached as far as the slack (the via here; the pads reach less), and a row on
                // a layer the menus did not list, rebuild the picker's facts by a scan; everything else reuses them.
                let gone = old.table(ref.kind).isLive(Int(ref.slot)) && !new.table(ref.kind).isLive(Int(ref.slot))
                let mayScan = (ref.kind == .pads || ref.kind == .vias) && gone || label.hasSuffix("new layer")
                let scans = WorkCount.count(.pickerScan, document)
                #expect(scans == 0 || mayScan && scans == 1, "\(label) \(step) picker scans: \(scans)")
                #endif
                let fresh = PCBPicker(scene: scene, board: new, index: SpatialIndex(new))
                Self.expectSamePicker(next, fresh, "\(label) \(step)")
                let rect = BoundingBox(minX: .min / 2, minY: .min / 2, maxX: .max / 2, maxY: .max / 2)
                #expect(index.layers == fresh.index.layers && fresh.index.layers.map { LayerRectQuery(layer: $0, rect: rect).run(on: index) } == fresh.index.layers.map { LayerRectQuery(layer: $0, rect: rect).run(on: fresh.index) }, "\(label) \(step) index")
                picker = next
            }
        }
    }

    /// Review finding 1: one primitive adding runs on several layers with no objects between them (the first through via of a board
    /// with Top tracks only) orders the runs by layer, as the full build does; Dictionary order is random, so fresh boards repeat it.
    @Test func firstThroughViaAddsRunsInLayerOrder() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        for masks in [false, true] {
            let full = masks ? board(opened) : opened.board.withMaskDefaults(solder: 0, paste: 0)
            let document = full.document
            let via = try #require(full.vias[ViaID(document, 0)!])
            for round in 0..<8 {
                var before = full
                for slot in 0..<before.pads.slotCount where before.pads.isLive(slot) { try before.pads.remove(PadID(document, UInt32(slot))!) }
                for slot in 0..<before.vias.slotCount where before.vias.isLive(slot) { try before.vias.remove(ViaID(document, UInt32(slot))!) }
                for slot in 0..<before.fills.slotCount where before.fills.isLive(slot) { try before.fills.remove(FillID(document, UInt32(slot))!) }
                for slot in 0..<before.arcs.slotCount where before.arcs.isLive(slot) { try before.arcs.remove(ArcID(document, UInt32(slot))!) }
                var after = before
                after.vias.append(via)
                try expectPatch(before, after, "first via, masks \(masks), round \(round)")
            }
        }
    }

    /// Review finding 1: a delete in the middle of a layer's slots (not its last), and its undo, of a track, a via, an SMD pad and a
    /// through pad.
    @Test func middleSlotDeletesPatch() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let base = board(opened), document = base.document
        var grown = base
        for _ in 0..<2 {
            grown.tracks.append(try #require(base.tracks[TrackID(document, 0)!]))
            grown.vias.append(try #require(base.vias[ViaID(document, 0)!]))
            grown.pads.append(try #require(base.pads[PadID(document, 0)!]))
            grown.pads.append(try #require(base.pads[PadID(document, 1)!]))
        }
        let deletions: [(String, (inout Board) throws -> Void)] = [
            ("track", { try $0.tracks.remove(TrackID(document, 0)!) }), ("via", { try $0.vias.remove(ViaID(document, 0)!) }),
            ("SMD pad", { try $0.pads.remove(PadID(document, 0)!) }), ("through pad", { try $0.pads.remove(PadID(document, 1)!) }),
        ]
        for (label, delete) in deletions {
            var removed = grown
            try delete(&removed)
            try expectPatch(grown, removed, "\(label) deleted")
            try expectPatch(removed, grown, "\(label) undone")
        }
    }

    /// A text reading a count of the rows a structural change touches (.Track_Count, .Pad_Count, .Hole_Count): a full build.
    @Test func countReadingTextsFallBackOnStructuralChanges() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        var before = board(opened)
        let id = try #require(TextID(before.document, 2))
        var counting = try #require(before.texts[id]); counting.text = ".Track_Count"
        try before.texts.update(id, to: counting)
        let scene = PCBScene(before)
        #expect(scene.textReads.contains("TRACK_COUNT"))
        var added = before
        added.tracks.append(try #require(before.tracks[TrackID(before.document, 0)!]))
        #expect(PCBScene(patching: scene, from: before, to: added) == nil, "an added track")
        var moreVias = before
        moreVias.vias.append(try #require(before.vias[ViaID(before.document, 0)!]))
        #expect(PCBScene(patching: scene, from: before, to: moreVias) != nil, "an added via leaves .Track_Count as it was")
    }

    /// A pad other primitives or board-wide issues read: a full build.
    @Test func padChangesFallBack() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let before = board(opened), scene = PCBScene(before)
        func with(_ slot: UInt32, _ change: (inout Pad, inout Board) -> Void) throws -> Board {
            var board = before, id = try #require(PadID(before.document, slot)), pad = try #require(before.pads[id])
            change(&pad, &board)
            try board.pads.update(id, to: pad)
            return board
        }
        #expect(PCBScene(patching: scene, from: before, to: try with(0) { pad, _ in pad.holeSize = 0 }) == nil, "hole to 0 (.Hole_Count)")
        #expect(PCBScene(patching: scene, from: before, to: try with(1) { pad, _ in pad.header.layer = PcbLayer(0x0100_FFFF) }) == nil, "layer")
        #expect(PCBScene(patching: scene, from: before, to: try with(1) { pad, _ in pad.header.component = before.pads.ids.compactMap { before.pads[$0]?.header.component }.first }) == nil, "component (.Pad_Count)")
        #expect(PCBScene(patching: scene, from: before, to: try with(0) { pad, _ in pad.top.sizeX = 0; pad.top.sizeY = 0; pad.middle = pad.top; pad.bottom = pad.top }) == nil, "zero land (B93)")
        var custom = before
        custom.customMaskShapes[1] = []
        var moved = custom, id = try #require(PadID(before.document, 1)), pad = try #require(before.pads[id])
        pad.x += 10_000
        try moved.pads.update(id, to: pad)
        #expect(PCBScene(patching: PCBScene(custom), from: custom, to: moved) == nil, "custom mask shapes")
        // A changed stack another pad also uses: that pad's objects and index box change too.
        let id0 = try #require(PadID(before.document, 0)), index = try #require(before.pads[id0]?.stack)
        let shared = try with(1) { pad, _ in pad.stack = index }
        var resized = shared, pad0 = try #require(shared.pads[id0])
        pad0.x += 10_000
        try resized.pads.update(id0, to: pad0)
        resized.padStacks[Int(index)].innerSizeX = resized.padStacks[Int(index)].innerSizeX.map { $0 + 10_000 }
        #expect(PCBScene(patching: PCBScene(shared), from: shared, to: resized) == nil, "shared stack")
        #expect(SpatialIndex(patching: SpatialIndex(shared), from: shared, to: resized) == nil, "shared stack index")
        var notDrawn = scene
        notDrawn.issues.append(.init(message: "Solder opening not drawn: \(PrimitiveRef(.pads, 1))"))
        #expect(PCBScene(patching: notDrawn, from: before, to: try with(1) { pad, _ in pad.x += 10_000 }) == nil, "opening-not-drawn summary")
    }

    /// The identities changed since a shown scene: none for the same build, every changed primitive of each patch along the lineage (drawn or not), nil when unrelated.
    @Test func changedIdentitiesFollowTheLineage() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let widened = try edit("Track(0)", ["Width": "20mil"], opened)
        let a = board(opened), b = board(widened), c = board(try edit("Via(0)", ["Diameter": "60mil"], widened))
        let s0 = PCBScene(a), s1 = try #require(PCBScene(patching: s0, from: a, to: b)), s2 = try #require(PCBScene(patching: s1, from: b, to: c))
        let track = SceneIdentity.pcb(.init(.tracks, 0)), via = SceneIdentity.pcb(.init(.vias, 0))
        #expect(s0.changedIdentities(since: s0) == [])
        #expect(s1.changedIdentities(since: s0) == [track])
        #expect(s2.changedIdentities(since: s1) == [via])
        #expect(s2.changedIdentities(since: s0) == [track, via], "two patches in a row")
        #expect(s0.changedIdentities(since: s2) == nil, "an older scene")
        #expect(PCBScene(c).changedIdentities(since: s0) == nil, "a full build")
        // A primitive with no objects before and after (a stroke text of spaces) is still changed.
        let blank = try edit("PcbText(2)", ["Text": "  "], opened), blanker = try edit("PcbText(2)", ["Text": "   "], blank)
        let d = board(blank), e = board(blanker)
        let sd = PCBScene(d), se = try #require(PCBScene(patching: sd, from: d, to: e))
        #expect(se.changedIdentities(since: sd) == [.pcb(.init(.texts, 2))], "a changed primitive without objects")
        var copied = s2
        copied.objects.append(copied.objects[0])
        #expect(copied.changedIdentities(since: s0) == nil, "objects changed after the build")
    }

    /// A text's content, place and size: its new objects replace its old ones (a stroke text's track count changes with its content).
    @Test func textEditsPatch() async throws {
        try await patches("PcbText(2)", ["Text": "WORLD WIDE"])
        try await patches("PcbText(2)", ["X": "10mil", "Height": "80mil", "Rotation": "90"])
        try await patches("PcbText(3)", ["Text": "R"])
    }

    /// The board view's picker after an edit, its undo and its redo: patched scenes (no full build) equal to full builds;
    /// in Debug also by work count.
    @Test func sessionPatchesEditUndoRedo() async throws {
        try await sessionPatches("Via(0)", ["X": "310mil", "Diameter": "60mil"])
    }

    /// Pads and tracks, free and owned: the picker reuses the previous object lists, footprints and opening slack (no scan of
    /// every scene object) unless an owned shape shrinks, equal to a fresh picker either way.
    @Test func sessionPatchesPadAndTrackEdits() async throws {
        try await sessionPatches("Pad(1)", ["Locked": "Yes"])
        try await sessionPatches("Pad(0)", ["Locked": "Yes"])
        try await sessionPatches("Pad(0)", ["X": "900mil"], scans: [0, 0, 0])
        try await sessionPatches("Pad(0)", ["Size X": "41mil"], scans: [0, 0, 0])
        try await sessionPatches("Track(0)", ["Width": "20mil"])
    }

    /// A picker reusing the previous one on a patched scene, against a fresh picker: an owned track (Track(2), U1's; the editor
    /// refuses its edits) that grows keeps the facts, one that shrinks scans; a free via that moves keeps them (its openings reach as far).
    @Test func pickerReusesGrownShapes() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let before = board(opened), id = try #require(TrackID(before.document, 2)), track = try #require(before.tracks[id])
        var wide = before, widened = track
        widened.width += 50_000
        try wide.tracks.update(id, to: widened)
        try expectPickerReuse(before, wide, scans: 0, "owned track grows")
        try expectPickerReuse(wide, before, scans: 0, "owned track shrinks")
        try expectPickerReuse(before, board(try edit("Via(0)", ["X": "310mil"], opened)), scans: 0, "via moves")
        // A pad's index box reaches its full size every way: a wider pad's openings reach less far past it in Y, a scan.
        try expectPickerReuse(before, board(try edit("Pad(1)", ["Size X": "50mil"], opened)), scans: 0, "free pad grows")
        let widePad = board(try edit("Pad(1)", ["Size X": "50mil"], opened)), bigPad = board(try edit("Pad(1)", ["Size X": "150mil"], opened))
        try expectPickerReuse(widePad, before, scans: 0, "free pad shrinks")
        try expectPickerReuse(bigPad, widePad, scans: 0, "free pad shrinks again")
        try expectPickerReuse(board(try edit("Pad(0)", ["Size X": "150mil"], opened)), board(try edit("Pad(0)", ["Size X": "20mil"], opened)), scans: 0, "owned pad shrinks")
        try expectPickerReuse(before, board(try edit("Pad(0)", ["Locked": "Yes"], opened)), scans: 0, "owned pad locked")
    }

    /// Many changed primitives at once: the one-pass splice of the object lists equals the scan.
    @Test func pickerManyEditsEqualFullBuild() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let before = board(opened)
        var document = opened
        for (object, values) in [("Track(0)", ["Width": "20mil"]), ("Track(0)", ["Start X": "1mil"]),("Via(0)", ["X": "310mil"]),
                                 ("Pad(1)", ["Size X": "50mil"]), ("Arc(0)", ["Radius": "60mil"]), ("Fill(0)", ["Width": "80mil"])] {
            document = try edit(object, values, document)
        }
        try expectPickerReuse(before, board(document), scans: 0, "six primitives of four kinds change")
    }

    private func expectPickerReuse(_ old: Board, _ new: Board, scans: Int, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let previous = PCBPicker(scene: PCBScene(old), board: old, index: SpatialIndex(old))
        let scene = try #require(PCBScene(patching: previous.scene, from: old, to: new), "\(label) fell back", sourceLocation: sourceLocation)
        #if DEBUG
        WorkCount.track(new.document); defer { WorkCount.untrack(new.document) }
        #endif
        let picker = PCBPicker(scene: scene, board: new, index: SpatialIndex(new), reusing: previous)
        #if DEBUG
        #expect(WorkCount.count(.pickerScan, new.document) == scans, "\(label) picker scans", sourceLocation: sourceLocation)
        #endif
        Self.expectSamePicker(picker, PCBPicker(scene: scene, board: new, index: SpatialIndex(new)), label, sourceLocation: sourceLocation)
    }

    /// Object lists, footprints, opening slack and the other board-wide facts.
    static func expectSamePicker(_ picker: PCBPicker, _ fresh: PCBPicker, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(picker.layerChoices == fresh.layerChoices && picker.polygonPieces == fresh.polygonPieces && picker.copper == fresh.copper
                && picker.slack == fresh.slack, "\(label) picker facts", sourceLocation: sourceLocation)
        func footprints(_ picker: PCBPicker) -> [String: SceneBounds] {
            Dictionary(uniqueKeysWithValues: picker.footprints.map { ("\($0.component) \($0.layer.rawValue)", $0.bounds) })
        }
        #expect(footprints(picker) == footprints(fresh), "\(label) footprints", sourceLocation: sourceLocation)
        let refs = PrimitiveKind.allCases.flatMap { kind in (0..<picker.board.table(kind).slotCount).map { PrimitiveRef(kind, UInt32($0)) } }
        #expect(refs.map { Array(picker.objects(of: $0)) } == refs.map { Array(fresh.objects(of: $0)) }, "\(label) picker objects", sourceLocation: sourceLocation)
    }

    /// PCB Properties' Text field: the canvas's new scene is a patch, not a full build (seconds on large boards in Debug, the old
    /// text drawn meanwhile).
    @Test func sessionPatchesTextEdit() async throws {
        try await sessionPatches("PcbText(2)", ["Text": "WORLD WIDE"])
        // Two texts: two replaced runs, the later objects shifted by both (the picker's patched object lists).
        try await sessionPatches("PcbText(2)", and: ["PcbText(3)"], ["Text": "WORLD WIDE"])
        // Two texts swapping contents (HELLO and REF): one run grows by as many objects as the other shrinks, so the net shift is
        // zero while the objects between the runs still move.
        try await sessionPatches([("PcbText(2)", ["Text": "REF"]), ("PcbText(3)", ["Text": "HELLO"])])
        // A text box edit (pcb-editing `#text-frame`) redraws the text in its new box.
        let framed = PcbPrimitiveFixture.board(textLength: 252, hello: PcbPrimitiveFixture.helloFrame(valid: 1))
        try await sessionPatches([("PcbText(2)", ["Justification": "Top Right", "Box width": "300"])], data: framed)
    }

    private func sessionPatches(_ object: String, and others: [String] = [], _ values: [String: String], scans: [Int] = [0, 0, 0], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await sessionPatches(([object] + others).map { ($0, values) }, scans: scans, sourceLocation: sourceLocation)
    }

    /// Each (object, values) pair is one primitive edit; all of them are one transaction. `scans`: the picker's scans of every
    /// scene object at the edit, the undo and the redo.
    private func sessionPatches(_ changes: [(object: String, values: [String: String])], scans: [Int] = [0, 0, 0], data: Data = PcbPrimitiveFixture.data,
                                sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let object = changes[0].object
        let folder = Corpus.package.appending(path: ".build/pcb-scene-patch-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder, data: data)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, document = opened.document.board.document
        _ = try await project.pcbPicker(at: file.path)
        #if DEBUG
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        #endif
        let edits = try changes.map { change in
            PcbEdit.primitive(PcbPrimitiveEdit([try #require(ObjectRef(change.object, document: document))], change.values, locale: posix))
        }
        for (step, scans) in zip(["edit", "undo", "redo"], scans) {
            switch step {
            case "edit": _ = try await editor.apply(edits, base: opened.token, label: "Edit")
            case "undo": _ = try await editor.undo()
            default: _ = try await editor.redo()
            }
            let picker = try await project.pcbPicker(at: file.path).value
            #if DEBUG
            #expect(WorkCount.count(.scene, document) == 0 && WorkCount.count(.scenePatch, document) == 1, "\(object) \(step) patched", sourceLocation: sourceLocation)
            #expect(WorkCount.count(.index, document) == 0, "\(object) \(step) index patched", sourceLocation: sourceLocation)
            // The picker takes the previous object lists through the scene lineage.
            #expect(WorkCount.count(.pickerScan, document) == scans, "\(object) \(step) picker scans", sourceLocation: sourceLocation)
            #endif
            Self.expectEqual(picker.scene, PCBScene(picker.board, text: picker.scene.textContext), "session \(object) \(step)", sourceLocation: sourceLocation)
            // The patched index and the picker reusing the last one's board-wide facts, against fresh builds.
            let fresh = PCBPicker(scene: picker.scene, board: picker.board, index: SpatialIndex(picker.board))
            Self.expectSamePicker(picker, fresh, "session \(object) \(step)", sourceLocation: sourceLocation)
            let refs = PrimitiveKind.allCases.flatMap { kind in (0..<picker.board.table(kind).slotCount).map { PrimitiveRef(kind, UInt32($0)) } }
            let rects = [BoundingBox(minX: .min / 2, minY: .min / 2, maxX: .max / 2, maxY: .max / 2)]
                + refs.prefix(50).map { PrimitiveBounds.reader($0.kind, of: picker.board)(Int($0.slot)) }
            let queries = fresh.index.layers.flatMap { layer in rects.map { LayerRectQuery(layer: layer, rect: $0) } }
            #expect(picker.index.layers == fresh.index.layers && queries.map { $0.run(on: picker.index) } == queries.map { $0.run(on: fresh.index) },
                    "session \(object) \(step) index", sourceLocation: sourceLocation)
            #if DEBUG
            WorkCount.reset(document)
            #endif
        }
        await project.close()
    }

    @Test func otherChangesFallBack() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let before = board(opened), scene = PCBScene(before)
        #expect(PCBScene(patching: scene, from: before, to: board(try edit("Via(0)", ["End layer": "Mid-Layer 1"], opened))) == nil, "via span")
        // A layer change (C2): the run on the old layer removed, a run on the new layer inserted; equal to the full build.
        for (text, values) in [("Track(0)", ["Layer": "Bottom Layer"]), ("PcbText(2)", ["Layer": "Bottom Layer"])] {
            try expectPatch(before, board(try edit(text, values, opened)), "\(text) \(values)")
        }
        // Track(4) has a solder mask side-table entry (its Width is read-only in the editor).
        var masked = before, id = try #require(TrackID(before.document, 4)), track = try #require(before.tracks[id])
        track.width += 10_000
        try masked.tracks.update(id, to: track)
        #expect(PCBScene(patching: scene, from: before, to: masked) == nil)
        // A comment text: other texts' `.Comment` strings read it.
        var comment = before, textID = try #require(TextID(before.document, 1)), row = try #require(before.texts[textID])
        row.text = "SO8"
        try comment.texts.update(textID, to: row)
        #expect(PCBScene(patching: scene, from: before, to: comment) == nil, "comment text")
        // A scene built with other mask defaults is another input.
        #expect(PCBScene(patching: scene, from: before, to: opened.board.withMaskDefaults(solder: 0, paste: 0)) == nil)
    }

    /// A patch that must equal the full build of `new`, on a scene built from `old`.
    private func expectPatch(_ old: Board, _ new: Board, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let patched = try #require(PCBScene(patching: PCBScene(old), from: old, to: new), "\(label) fell back", sourceLocation: sourceLocation)
        Self.expectEqual(patched, PCBScene(new), label, sourceLocation: sourceLocation)
    }

    /// (a) A track on a layer that holds an inverted text composes with its knock-out: a full build.
    @Test func invertedTextLayerFallsBack() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        var before = board(opened)
        let id = try #require(TextID(before.document, 0))
        var text = try #require(before.texts[id])
        text.inverted = .init(margin: 10_000, width: 600_000, height: 200_000, fixed: false)
        text.kind = 1; text.font = "Arial"  // unframed stroke text ignores inversion
        try before.texts.update(id, to: text)
        #expect(!PCBScene(before).textKnockouts.isEmpty, "the fixture text is knocked out")
        let trackID = try #require(TrackID(before.document, 0))
        var moved = before, track = try #require(before.tracks[trackID])
        track.width += 10_000
        try moved.tracks.update(trackID, to: track)
        #expect(PCBScene(patching: PCBScene(before), from: before, to: moved) == nil)
    }

    /// (c) An arc with a primitive mask entry (its board-wide mask issues read the row): a full build.
    @Test func primitiveMaskFallsBack() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let before = board(opened)
        // (Track(4)'s mask entry: `otherChangesFallBack`; the editor refuses its edits.)
        var withArc = before
        withArc.primitiveMasks["Arc", default: [:]][0] = .init(solder: .manual(10_000))
        var moved = withArc, id = try #require(ArcID(before.document, 0)), arc = try #require(before.arcs[id])
        arc.centerX += 10_000
        try moved.arcs.update(id, to: arc)
        #expect(PCBScene(patching: PCBScene(withArc), from: withArc, to: moved) == nil, "arc")
    }

    /// (d) A via's hole to or from 0 changes the .Hole_Count special string and the mask: a full build; a hole size that stays
    /// positive, or a via mask change, patches.
    @Test func viaHoleAndMask() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let before = board(opened), id = try #require(ViaID(before.document, 0)), via = try #require(before.vias[id])
        func with(_ change: (inout Via) -> Void) throws -> Board {
            var board = before, edited = via
            change(&edited)
            try board.vias.update(id, to: edited)
            return board
        }
        let scene = PCBScene(before)
        #expect(PCBScene(patching: scene, from: before, to: try with { $0.holeSize = 0 }) == nil, "to 0")
        let closed = try with { $0.holeSize = 0 }
        #expect(PCBScene(patching: PCBScene(closed), from: closed, to: before) == nil, "from 0")
        #expect(PCBScene(patching: scene, from: before, to: try with { $0.endLayer = PcbLayer(0x0100_0002) }) == nil, "span")
        try expectPatch(before, try with { $0.holeSize = 200_000 }, "hole size")
        try expectPatch(before, try with { $0.mask = .init(solder: 20_000, solderMode: 2) }, "via mask")
    }

    /// P6: an edited dimension patches (its objects replaced, no full build), through undo and redo, equal to the full build; a
    /// layer change falls back.
    @Test func dimensionEditsPatch() async throws {
        let fixture = StackFixture()
        let opened = try await PcbDocument(data: fixture.data(fixture.boardText, dimensions: [StackFixture.dimensions[0], PcbPropertiesTests.unlockedDimension]))
        let before = board(opened)
        #expect(PCBScene(before).objects.contains { $0.identity == .dimension(1) })
        for values in [["Text height": "70"], ["From X": "20", "From Y": "5"], ["Suffix": " mm"]] {
            let after = board(try edit("Dimension(1)", values, opened))
            var scene = PCBScene(before)
            for (label, old, new) in [("edit", before, after), ("undo", after, before), ("redo", before, after)] {
                #if DEBUG
                WorkCount.track(new.document); defer { WorkCount.untrack(new.document) }
                #endif
                let patched = try #require(PCBScene(patching: scene, from: old, to: new), "\(values) \(label) fell back")
                #if DEBUG
                #expect(WorkCount.count(.scene, new.document) == 0 && WorkCount.count(.scenePatch, new.document) == 1 && WorkCount.count(.patchScan, new.document) == 0, "\(values) \(label) patched, no object scan")
                #endif
                Self.expectEqual(patched, PCBScene(new), "\(values) \(label)")
                scene = patched
            }
        }
        let moved = board(try edit("Dimension(1)", ["Layer": "Top Overlay"], opened))
        #expect(PCBScene(patching: PCBScene(before), from: before, to: moved) == nil, "layer change")
    }

    /// (e) Another mask rule or primitive mask table than the scene was built with: a full build.
    @Test func maskInputsFallBack() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.data)
        let before = board(opened), scene = PCBScene(before)
        #expect(PCBScene(patching: scene, from: before, to: opened.board.withMaskDefaults(solder: 50_000, paste: 0)) == nil, "rule")
        var masks = before
        masks.primitiveMasks["Via", default: [:]][0] = .init(solder: .manual(10_000))
        #expect(PCBScene(patching: scene, from: before, to: masks) == nil, "primitive masks")
    }
}
