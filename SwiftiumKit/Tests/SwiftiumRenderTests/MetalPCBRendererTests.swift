import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Metal
import SwiftiumDerived
import SwiftiumModel
import Testing
@testable import SwiftiumRender

/// DF-225/DF-46: a renderer patched from the drawn one (`patching:`) equals a full build of the new scene pixel for pixel, and
/// buffer for buffer when no group was patched (else instance for instance: a patch keeps the drawn order and cells); it
/// builds only the layer groups whose objects changed, or patches only the changed objects into them; a changed text group
/// falls back to a full build.
@Suite struct MetalPCBRendererTests {
    static let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), overlay = PcbLayer(0x0100_0021)

    /// A pour and a track on Top, a track on Bottom, a through via and two through pads on both with their holes, a text on Top
    /// Overlay. `pads: 1` leaves the second pad out (hidden, as the library's edit mode hides the edited object).
    static func scene(via diameter: Double = 40, hole: Double = 20, track width: Double = 10, text: String = "U1", pad size: Double = 24,
                      padAt center: ScenePoint = .init(x: -50, y: 30), corner: ScenePoint = .init(x: -10, y: -10), pads: Int = 2, bottomTrack: Bool = true) -> PCBScene {
        func through(_ layer: PcbLayer, _ identity: PrimitiveRef, _ center: ScenePoint, _ size: Double, _ hole: Double) -> PCBSceneObject {
            var object = PCBSceneObject(identity: identity, layer: layer, geometry: .pad(center: center, size: .init(x: size, y: size), rotation: 0, shape: 1, cornerRadius: 0),
                                        holes: [.init(center: center, size: .init(x: hole, y: hole))])
            object.multiLayer = true
            return object
        }
        func copper(_ layer: PcbLayer) -> [PCBSceneObject] {
            [through(layer, .init(.vias, 0), .init(x: 30, y: 20), diameter, hole), through(layer, .init(.pads, 0), center, size, 10)]
                + (pads > 1 ? [through(layer, .init(.pads, 1), .init(x: 70, y: -20), 20, 8)] : [])
        }
        let pour = [ScenePoint(x: -90, y: -90), .init(x: -10, y: -90), corner, .init(x: -90, y: -10)]
        let objects = [
            PCBSceneObject(identity: .init(.regions, 0), layer: top, geometry: .polygon(contours: [pour], mesh: .init(vertices: pour, indices: [0, 1, 2, 0, 2, 3]))),
            PCBSceneObject(identity: .init(.tracks, 0), layer: top, geometry: .track(start: .init(x: -80, y: 50), end: .init(x: 80, y: 50), width: width)),
        ] + copper(top) + (bottomTrack ? [PCBSceneObject(identity: .init(.tracks, 1), layer: bottom, geometry: .track(start: .init(x: 0, y: -80), end: .init(x: 80, y: -80), width: 12))] : [])
          + copper(bottom) + [
            PCBSceneObject(identity: .init(.texts, 0), layer: overlay, geometry: .text(.init(anchor: .init(x: 20, y: -40), height: 24, strokeWidth: 0, rotation: 0,
                                                                                            mirrored: false, kind: 0, font: "", text: text, justification: 4))),
        ]
        return PCBScene(objects: objects, layers: [top, bottom, overlay], bounds: .init(minX: -100, minY: -100, maxX: 100, maxY: 100), document: DocumentID())
    }

    /// The patched renderer of `new` from `drawn` against a full build: geometry, the shared atlas and both views' pixels.
    @MainActor static func patch(_ drawn: MetalPCBRenderer, to new: PCBScene, built: Int, patched patchedCount: Int = 0, _ label: String,
                                 text: MetalPCBRenderer.TextPreparation = .synchronous) throws -> MetalPCBRenderer {
        let view = PCBViewState(ticksPerPixel: 1), digest = drawn.geometryDigest, pixels = try drawn.png(view: view, width: 200, height: 200)
        let patched = try MetalPCBRenderer(scene: new, textPreparation: text, patching: drawn), full = try MetalPCBRenderer(scene: new, textPreparation: text)
        defer { #expect(drawn.geometryDigest == digest && (try? drawn.png(view: view, width: 200, height: 200)) == pixels, "\(label): the patched-from renderer changed") }
        #expect(full.reusedGroups == 0, "\(label): a build without patching reuses nothing")
        #expect(patched.builtGroups == built && patched.patchedGroups == patchedCount && patched.reusedGroups == full.builtGroups - built - patchedCount,
                "\(label): built \(patched.builtGroups), patched \(patched.patchedGroups), reused \(patched.reusedGroups)")
        if patchedCount == 0 { #expect(patched.geometryDigest == full.geometryDigest, "\(label): geometry differs from the full build") }
        else { #expect(patched.geometryInstances == full.geometryInstances, "\(label): instances differ from the full build") }
        for view in [PCBViewState(ticksPerPixel: 1), PCBViewState(center: .init(x: 30, y: 20), ticksPerPixel: 0.25)] {
            #expect(try patched.png(view: view, width: 200, height: 200) == full.png(view: view, width: 200, height: 200), "\(label): pixels differ at \(view.ticksPerPixel)")
        }
        return patched
    }

    @Test @MainActor func viaAndTrackEditsPatchOnlyTheirLayerGroups() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        let drawn = try MetalPCBRenderer(scene: Self.scene())
        #expect(drawn.builtGroups == 5 && drawn.reusedGroups == 0) // Top, Bottom, Top Overlay, Pad Holes, Via Holes
        // The via's copper patched into Top and Bottom; Top Overlay (the text, the atlas) and the unchanged holes reused.
        let via = try Self.patch(drawn, to: Self.scene(via: 60), built: 0, patched: 2, "via diameter")
        let undone = try Self.patch(via, to: Self.scene(), built: 0, patched: 2, "via diameter undo")
        let track = try Self.patch(undone, to: Self.scene(track: 20), built: 0, patched: 1, "track width")
        _ = try Self.patch(track, to: Self.scene(), built: 0, patched: 1, "track width undo")
        // Nothing changed: everything reused.
        _ = try Self.patch(drawn, to: Self.scene(), built: 0, "unchanged")
    }

    /// A stroke text edit changes its layer's track count: only that group is built, the others (the drill holes after it, at
    /// shifted indices) are reused. Before, any count change was a full build (seconds on large boards in Debug).
    @Test @MainActor func objectCountChangeBuildsOnlyItsLayerGroup() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        let drawn = try MetalPCBRenderer(scene: Self.scene())
        var more = Self.scene()
        let at = try #require(more.objects.firstIndex { $0.layer == .pcb(Self.bottom) })
        more.objects.insert(PCBSceneObject(identity: .init(.texts, 1), layer: Self.bottom, geometry: .track(start: .init(x: -50, y: -60), end: .init(x: -20, y: -60), width: 5)), at: at + 1)
        let added = try Self.patch(drawn, to: more, built: 0, patched: 1, "stroke added on Bottom")
        _ = try Self.patch(added, to: Self.scene(), built: 0, patched: 1, "stroke removed on Bottom")
        // A track moved to another layer: both its groups.
        var moved = Self.scene(); moved.objects[at].layer = .pcb(Self.top)
        _ = try Self.patch(drawn, to: moved, built: 0, patched: 2, "track moved from Bottom to Top")
    }

    /// Per-object patches (DF-225, DF-46): each edit patches only the groups holding a changed object; a one-object group (a
    /// lone drill hole) is built. Chained from one renderer to the next, then undone back to the original.
    @Test @MainActor func objectEditsPatchTheirGroups() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        let drawn = try MetalPCBRenderer(scene: Self.scene())
        // Pad size: its copper on Top and Bottom, in place; its hole unchanged.
        var shown = try Self.patch(drawn, to: Self.scene(pad: 40), built: 0, patched: 2, "pad size")
        // Pad move (into the zoomed view): its copper and its hole move, the cells grow to take them.
        shown = try Self.patch(shown, to: Self.scene(pad: 40, padAt: .init(x: 40, y: 30)), built: 0, patched: 3, "pad move")
        // Via hole size: the via's copper (its cut-out) and the lone via hole, built.
        shown = try Self.patch(shown, to: Self.scene(hole: 30, pad: 40, padAt: .init(x: 40, y: 30)), built: 1, patched: 2, "via hole size")
        // A pour vertex moved: the same triangles, rewritten in place.
        shown = try Self.patch(shown, to: Self.scene(hole: 30, pad: 40, padAt: .init(x: 40, y: 30), corner: .init(x: 20, y: 10)), built: 0, patched: 1, "pour vertex")
        // Bottom's track removed: a hidden instance.
        shown = try Self.patch(shown, to: Self.scene(hole: 30, pad: 40, padAt: .init(x: 40, y: 30), corner: .init(x: 20, y: 10), bottomTrack: false), built: 0, patched: 1, "track removed")
        // The second pad hidden (the library's edit mode): its copper hidden, the remaining pad hole built.
        shown = try Self.patch(shown, to: Self.scene(hole: 30, pad: 40, padAt: .init(x: 40, y: 30), corner: .init(x: 20, y: 10), pads: 1, bottomTrack: false), built: 1, patched: 2, "pad hidden")
        // Back to the original: every change undone in the patched copper groups (the lone holes built again).
        _ = try Self.patch(shown, to: Self.scene(), built: 2, patched: 2, "undo all")
        _ = try Self.patch(drawn, to: Self.scene(pads: 1), built: 1, patched: 2, "pad hidden from the original")
    }

    /// A board scene patched from the drawn one (`PCBScene.lineage`): a via's edit patches only the via's copper and its hole,
    /// without comparing the other objects; through the undo too.
    @Test @MainActor func patchedBoardScenesPatchViaRuns() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        var board = Board()
        for i in 0..<10 {
            board.tracks.append(Track(header: PrimitiveHeader(layer: [Self.top, Self.bottom][i % 2]), startX: Int64(i) * 8 - 80, startY: 0, endX: Int64(i) * 8 - 80, endY: 50, width: 2))
        }
        for i in 0..<3 { board.vias.append(Via(header: PrimitiveHeader(layer: PcbLayer(0x0103_000F)), x: Int64(i) * 30 - 30, y: -30, diameter: 12, holeSize: 6, startLayer: Self.top, endLayer: Self.bottom)) }
        let scene = PCBScene(board), drawn = try MetalPCBRenderer(scene: scene)
        let id = try #require(ID<Via>(board.document, 1)), via = try #require(board.vias[id])
        var bigger = via; bigger.diameter = 20; bigger.holeSize = 10
        var edited = board; try edited.vias.update(id, to: bigger)
        let patched = try #require(PCBScene(patching: scene, from: board, to: edited))
        #expect(patched.lineage?.base === scene.lineage)
        // Top and Bottom copper and the Via Holes.
        let shown = try Self.patch(drawn, to: patched, built: 0, patched: 3, "via edit")
        #expect(shown.patchedByLineage)
        let back = try #require(PCBScene(patching: patched, from: edited, to: board))
        #expect(try Self.patch(shown, to: back, built: 0, patched: 3, "via edit undo").patchedByLineage)
        // A size change that leaves the via's hole identical: its replaced hole is not encoded, so Via Holes stays reused.
        var wider = via; wider.diameter = 20
        var widened = board; try widened.vias.update(id, to: wider)
        let sized = try #require(PCBScene(patching: scene, from: board, to: widened))
        #expect(try Self.patch(drawn, to: sized, built: 0, patched: 2, "via diameter only").patchedByLineage)
        // A tint group (DF-1250, an unpoured polygon's fill; here Top's first track) beside the via's Top copper: reused moved, the rest patched.
        var withPolygon = board
        let ring = withPolygon.shapeOutlines.append([(-90, 60), (-60, 60), (-60, 90), (-90, 60)].map { ShapeVertex(x: $0.0, y: $0.1) })
        withPolygon.polygons.append(Polygon(layer: Self.top, net: nil, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: ring))
        var editedPolygon = withPolygon; try editedPolygon.vias.update(id, to: bigger)
        let tintScene = PCBScene(withPolygon), tintDrawn = try MetalPCBRenderer(scene: tintScene)
        #expect(tintDrawn.geometryDigest.count == drawn.geometryDigest.count + 1)
        let tintPatched = try #require(PCBScene(patching: tintScene, from: withPolygon, to: editedPolygon))
        #expect(try Self.patch(tintDrawn, to: tintPatched, built: 0, patched: 3, "via edit beside a tint group").patchedByLineage)
        // The same with a stroke text lengthened after the tracks (its layer's object count changes, the later objects and the holes
        // shift): every patched or reused group keeps a full build's indices.
        var texted = board; texted.texts.append(PcbText(header: PrimitiveHeader(layer: Self.top), x: 0, y: 60, height: 20, strokeWidth: 2, rotation: 0, mirrored: false, kind: 0, font: "", text: "I", strokeFont: 1))
        let textScene = PCBScene(texted), textDrawn = try MetalPCBRenderer(scene: textScene)
        var both = texted; try both.vias.update(id, to: wider)
        let textID = try #require(ID<PcbText>(texted.document, 0)), row = try #require(both.texts[textID])
        var longer = row; longer.text = "WWWW"; try both.texts.update(textID, to: longer)
        let shifted = try #require(PCBScene(patching: textScene, from: texted, to: both))
        #expect(shifted.objects.count != textScene.objects.count)
        let reshaped = try Self.patch(textDrawn, to: shifted, built: 0, patched: 2, "via diameter and a longer stroke text")
        #expect(reshaped.patchedByLineage)
        func indices(_ renderer: MetalPCBRenderer) -> [Substring] { // each group's `objects`, the digest's first bracketed list
            renderer.geometryDigest.map { let text = String(decoding: $0, as: UTF8.self); return text[text.firstIndex(of: "[")!...text.firstIndex(of: "]")!] }
        }
        #expect(indices(reshaped) == indices(try MetalPCBRenderer(scene: shifted)), "patched groups' object indices differ from the full build")
    }

    /// C2: a board scene patched across an added via (a run with no old objects, placed by the patch), an added track and a removed
    /// via (a run with no new objects) renders by lineage, equal to a full build (instances, pixels and each group's object indices);
    /// the undo of the append too.
    @Test @MainActor func patchedBoardScenesPatchAddedAndRemovedRuns() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        var board = Board()
        for i in 0..<10 {
            board.tracks.append(Track(header: PrimitiveHeader(layer: [Self.top, Self.bottom][i % 2]), startX: Int64(i) * 8 - 80, startY: 0, endX: Int64(i) * 8 - 80, endY: 50, width: 2))
        }
        for i in 0..<3 { board.vias.append(Via(header: PrimitiveHeader(layer: PcbLayer(0x0103_000F)), x: Int64(i) * 30 - 30, y: -30, diameter: 12, holeSize: 6, startLayer: Self.top, endLayer: Self.bottom)) }
        func indices(_ renderer: MetalPCBRenderer) -> [Substring] { // each group's `objects`, the digest's first bracketed list
            renderer.geometryDigest.map { let text = String(decoding: $0, as: UTF8.self); return text[text.firstIndex(of: "[")!...text.firstIndex(of: "]")!] }
        }
        func expectLineagePatch(_ drawn: MetalPCBRenderer, _ scene: PCBScene, patched: Int, _ label: String) throws -> MetalPCBRenderer {
            let shown = try Self.patch(drawn, to: scene, built: 0, patched: patched, label)
            #expect(shown.patchedByLineage, "\(label): not patched by lineage")
            #expect(indices(shown) == indices(try MetalPCBRenderer(scene: scene)), "\(label): patched groups' object indices differ from the full build")
            return shown
        }
        let scene = PCBScene(board), drawn = try MetalPCBRenderer(scene: scene)
        var added = board
        added.vias.append(Via(header: PrimitiveHeader(layer: PcbLayer(0x0103_000F)), x: 60, y: -30, diameter: 12, holeSize: 6, startLayer: Self.top, endLayer: Self.bottom))
        let addedScene = try #require(PCBScene(patching: scene, from: board, to: added))
        #expect(addedScene.objects.count == scene.objects.count + 2)
        // Top and Bottom copper and the Via Holes.
        let shown = try expectLineagePatch(drawn, addedScene, patched: 3, "via added")
        var more = added
        more.tracks.append(Track(header: PrimitiveHeader(layer: Self.top), startX: 70, startY: 0, endX: 70, endY: 50, width: 2))
        let moreScene = try #require(PCBScene(patching: addedScene, from: added, to: more))
        let shownMore = try expectLineagePatch(shown, moreScene, patched: 1, "track added")
        var fewer = more
        try fewer.vias.remove(try #require(ID<Via>(board.document, 1)))
        let fewerScene = try #require(PCBScene(patching: moreScene, from: more, to: fewer))
        let shownFewer = try expectLineagePatch(shownMore, fewerScene, patched: 3, "via removed")
        // Undo of the appends and the removal: back to the first scene, by lineage.
        let back = try #require(PCBScene(patching: fewerScene, from: fewer, to: board))
        _ = try expectLineagePatch(shownFewer, back, patched: 3, "undone")
    }

    /// DF-1460: a polygon run (an unpoured polygon's tint fill and outline) patches by lineage: a move of a poured polygon adds Top's
    /// tint group (built) and patches Top's other group; another move rebuilds the one-fill tint group; the undo and a delete drop
    /// it; the undone delete adds it again. Each equal to a full build (instances, pixels, each group's object indices).
    @Test @MainActor func polygonRunsPatchTheTintGroup() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        var board = Board()
        for i in 0..<10 {
            board.tracks.append(Track(header: PrimitiveHeader(layer: [Self.top, Self.bottom][i % 2]), startX: Int64(i) * 8 - 80, startY: 0, endX: Int64(i) * 8 - 80, endY: 50, width: 2))
        }
        let ring = board.shapeOutlines.append([(-90, 60), (-60, 60), (-60, 90), (-90, 60)].map { ShapeVertex(x: $0.0, y: $0.1) })
        let pour = board.polygons.append(Polygon(layer: Self.top, net: nil, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: ring))
        board.tracks.append(Track(header: PrimitiveHeader(layer: Self.top, polygon: pour), startX: -85, startY: 65, endX: -65, endY: 65, width: 2))
        let moved = try BoardDelta.polygonMoved(pour, by: 10, 0, in: board).applied(to: board).board
        let again = try BoardDelta.polygonMoved(pour, by: 0, 10, in: moved).applied(to: moved).board
        let deleted = try BoardDelta.polygonRemoved(pour, in: moved).applied(to: moved).board
        func indices(_ renderer: MetalPCBRenderer) -> [Substring] { // each group's `objects`, the digest's first bracketed list
            renderer.geometryDigest.map { let text = String(decoding: $0, as: UTF8.self); return text[text.firstIndex(of: "[")!...text.firstIndex(of: "]")!] }
        }
        var scene = PCBScene(board), shown = try MetalPCBRenderer(scene: scene)
        for (label, a, b, built) in [("poured to unpoured", board, moved, 1), ("unpoured moved", moved, again, 1), ("undo move", again, moved, 1),
                                     ("undo first move", moved, board, 0), ("redo", board, moved, 1), ("delete unpoured", moved, deleted, 0),
                                     ("undo delete", deleted, moved, 1)] {
            let next = try #require(PCBScene(patching: scene, from: a, to: b), "\(label): scene not patched")
            shown = try Self.patch(shown, to: next, built: built, patched: 1, label)
            #expect(shown.patchedByLineage, "\(label): compare path taken")
            #expect(indices(shown) == indices(try MetalPCBRenderer(scene: next)), "\(label): patched groups' object indices differ from the full build")
            scene = next
        }
    }

    /// A staged open (`openStages`, `only`): visible copper with the holes, the overlay, a mechanical layer, then hidden Bottom.
    /// Each stage draws exactly the layers built so far, the last equals a full build without encoding any object twice, and
    /// an edit patched from the first stage builds the pending groups (equal to a full build of the edited scene).
    @Test @MainActor func stagedOpenEndsEqualToAFullBuild() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; staged open unproven") }
        let silk = PcbLayer(0x0103_0006), mechanical = PcbLayer(0x0102_0001)
        func staged(_ scene: PCBScene) -> PCBScene {
            var out = scene
            out.objects = scene.objects.map { var o = $0; if o.layer == .pcb(Self.overlay) { o.layer = .pcb(silk) }; return o }
            out.objects.append(PCBSceneObject(identity: .init(.tracks, 9), layer: mechanical, geometry: .track(start: .init(x: -90, y: 90), end: .init(x: 90, y: 90), width: 4)))
            out.layers = [Self.top, Self.bottom, silk, mechanical].map(SceneLayer.pcb)
            return out
        }
        let scene = staged(Self.scene())
        var hidden = PCBViewState(); hidden.hiddenLayers = [Self.bottom]
        let stages = MetalPCBRenderer.openStages(of: scene, view: hidden)
        #expect(stages == [[.pcb(Self.top), .pcb(PCBViewState.padHoles), .pcb(PCBViewState.viaHoles)], [.pcb(silk)], [.pcb(mechanical)], [.pcb(Self.bottom)]])
        #expect(MetalPCBRenderer.openStages(of: scene, view: PCBViewState()).count == 3, "all visible: copper, overlay, mechanical")
        let full = try MetalPCBRenderer(scene: scene)
        var renderers: [MetalPCBRenderer] = []
        for stage in stages { renderers.append(try MetalPCBRenderer(scene: scene, patching: renderers.last, only: stage)) }
        let views = [PCBViewState(ticksPerPixel: 1), PCBViewState(center: .init(x: 30, y: 20), ticksPerPixel: 0.25)]
        for (k, renderer) in renderers.enumerated() {
            let pending = Set(stages[(k + 1)...].joined().compactMap(\.pcb))
            #expect(renderer.pendingGroups == pending.count, "stage \(k): pending \(renderer.pendingGroups)")
            for view in views {
                var built = view; built.hiddenLayers = pending
                #expect(try renderer.png(view: view, width: 200, height: 200) == full.png(view: built, width: 200, height: 200), "stage \(k) draws its built layers at \(view.ticksPerPixel)")
            }
        }
        let last = try #require(renderers.last)
        #expect(last.geometryDigest == full.geometryDigest)
        #expect(renderers.reduce(0) { $0 + $1.builtObjects } == full.builtObjects && full.builtObjects == scene.withDrillHoles().objects.count, "no object encoded twice")
        for view in views { #expect(try last.png(view: view, width: 200, height: 200) == full.png(view: view, width: 200, height: 200)) }
        // An edit mid-load: patched from the first stage, the pending groups built.
        let edited = staged(Self.scene(via: 60)), patched = try MetalPCBRenderer(scene: edited, patching: renderers[0]), editedFull = try MetalPCBRenderer(scene: edited)
        #expect(patched.pendingGroups == 0 && patched.geometryInstances == editedFull.geometryInstances)
        for view in views { #expect(try patched.png(view: view, width: 200, height: 200) == editedFull.png(view: view, width: 200, height: 200)) }
        // A board scene (`lineage`): the second stage goes through it.
        var board = Board()
        for i in 0..<10 { board.tracks.append(Track(header: PrimitiveHeader(layer: [Self.top, Self.bottom][i % 2]), startX: Int64(i) * 8 - 80, startY: 0, endX: Int64(i) * 8 - 80, endY: 50, width: 2)) }
        for i in 0..<3 { board.vias.append(Via(header: PrimitiveHeader(layer: PcbLayer(0x0103_000F)), x: Int64(i) * 30 - 30, y: -30, diameter: 12, holeSize: 6, startLayer: Self.top, endLayer: Self.bottom)) }
        let boardScene = PCBScene(board), boardStages = MetalPCBRenderer.openStages(of: boardScene, view: hidden)
        #expect(boardStages.count == 2)
        let first = try MetalPCBRenderer(scene: boardScene, only: boardStages[0]), second = try MetalPCBRenderer(scene: boardScene, patching: first, only: boardStages[1])
        let boardFull = try MetalPCBRenderer(scene: boardScene)
        #expect(first.pendingGroups == 1 && second.patchedByLineage && second.pendingGroups == 0 && second.geometryDigest == boardFull.geometryDigest)
        #expect(first.builtObjects + second.builtObjects == boardFull.builtObjects)
    }

    @Test @MainActor func textOrStructureChangesBuildInFull() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch fallback unproven") }
        let drawn = try MetalPCBRenderer(scene: Self.scene())
        _ = try Self.patch(drawn, to: Self.scene(text: "U2"), built: 5, "text edit")
        var fewer = Self.scene(); fewer.objects.removeLast()
        _ = try Self.patch(drawn, to: fewer, built: 5, "text removed")
        #expect(try MetalPCBRenderer(scene: Self.scene(), objectColors: true, patching: drawn).reusedGroups == 0, "net colour groups never reuse plain ones")
        // Layer order: the groups are paired by their first object, the texts keep their order.
        var reordered = Self.scene(); reordered.layers = [.pcb(Self.bottom), .pcb(Self.top), .pcb(Self.overlay)]
        _ = try Self.patch(drawn, to: reordered, built: 0, "layer order")
        // A group added before the others (an object on a new layer, as a junction a drag adds): only it is built.
        var added = Self.scene(); added.layers.insert(.pcb(PcbLayer(0x0100_0002)), at: 0)
        added.objects.insert(PCBSceneObject(identity: .init(.tracks, 2), layer: PcbLayer(0x0100_0002), geometry: .track(start: .init(x: -80, y: 0), end: .init(x: 80, y: 0), width: 6)), at: 0)
        _ = try Self.patch(drawn, to: added, built: 1, "group added")
    }

    #if DEBUG  // reads WorkCount, which counts only in Debug
    /// A group patched before a later text change forces a full build still counts its work (the discarded patch plus the build).
    @Test @MainActor func fallbackCountsTheDiscardedPatchWork() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch fallback unproven") }
        let document = DocumentID()
        func scene(track: Double, text: String) -> PCBScene { var s = Self.scene(track: track, text: text); s.document = document; return s }
        let drawn = try MetalPCBRenderer(scene: scene(track: 10, text: "U1"))
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        _ = try MetalPCBRenderer(scene: scene(track: 10, text: "U2"), patching: drawn)
        let groups = WorkCount.count(.renderGroups, document), objects = WorkCount.count(.renderObjects, document)
        WorkCount.reset(document)
        _ = try MetalPCBRenderer(scene: scene(track: 20, text: "U2"), patching: drawn) // Top patched (the track), then the text: full build
        #expect(WorkCount.count(.renderGroups, document) == groups + 1 && WorkCount.count(.renderObjects, document) == objects + 1)
    }
    #endif

    /// A zero-triangle polygon has no mesh chunk: replacing it by another patches without growing a chunk.
    @Test @MainActor func zeroTrianglePolygonReplacementPatches() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        func scene(_ x: Double) -> PCBScene {
            var s = Self.scene(), points = [ScenePoint(x: x, y: 0), .init(x: x + 5, y: 0), .init(x: x, y: 5)]
            s.objects.insert(PCBSceneObject(identity: .init(.regions, 1), layer: Self.top, geometry: .polygon(contours: [points], mesh: .init(vertices: points, indices: []))), at: 1)
            return s
        }
        let drawn = try MetalPCBRenderer(scene: scene(0))
        _ = try Self.patch(drawn, to: scene(10), built: 0, patched: 1, "zero-triangle polygon")
    }

    /// A drill-only object whose hole changed, with the scenes' lineage and objects otherwise equal, is not reused as it was.
    @Test @MainActor func drillOnlyChangesReachTheHoles() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        var board = Board()
        for i in 0..<10 {
            board.tracks.append(Track(header: PrimitiveHeader(layer: [Self.top, Self.bottom][i % 2]), startX: Int64(i) * 8 - 80, startY: 0, endX: Int64(i) * 8 - 80, endY: 50, width: 2))
        }
        for i in 0..<3 { board.vias.append(Via(header: PrimitiveHeader(layer: PcbLayer(0x0103_000F)), x: Int64(i) * 30 - 30, y: -30, diameter: 12, holeSize: 6, startLayer: Self.top, endLayer: Self.bottom)) }
        func only(_ hole: Double) -> PCBSceneObject {
            PCBSceneObject(identity: .init(.pads, 99), layer: Self.top, geometry: .pad(center: .init(x: 0, y: 0), size: .init(x: 8, y: 8), rotation: 0, shape: 1, cornerRadius: 0),
                           holes: [.init(center: .init(x: 0, y: 0), size: .init(x: hole, y: hole))])
        }
        var scene = PCBScene(board); scene.drillOnly = [only(4)]
        let drawn = try MetalPCBRenderer(scene: scene)
        let id = try #require(ID<Via>(board.document, 1)), via = try #require(board.vias[id])
        var bigger = via; bigger.diameter = 14
        var edited = board; try edited.vias.update(id, to: bigger)
        var patched = try #require(PCBScene(patching: scene, from: board, to: edited))
        patched.drillOnly = [only(7)]
        let shown = try MetalPCBRenderer(scene: patched, patching: drawn), full = try MetalPCBRenderer(scene: patched)
        #expect(shown.geometryInstances == full.geometryInstances)
        let view = PCBViewState(ticksPerPixel: 0.25)
        #expect(try shown.png(view: view, width: 200, height: 200) == full.png(view: view, width: 200, height: 200))
    }

    /// A board scene patched from the drawn one (`PCBScene.lineage`): the edited stroke text's layer group is built, the others
    /// (Bottom after it, at shifted indices) reused without comparing their objects, like a full build; through its undo too.
    /// A scene changed after its patch is no longer described by its lineage.
    @Test @MainActor func patchedBoardScenesBuildOnlyTheEditedLayer() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        var board = Board()
        for i in 0..<40 {
            board.tracks.append(Track(header: PrimitiveHeader(layer: [Self.top, Self.bottom][i % 2]), startX: Int64(i) * 4 - 80, startY: 0,
                                      endX: Int64(i) * 4 - 80, endY: 50, width: 2))
        }
        var text = PcbText(header: PrimitiveHeader(layer: Self.overlay), x: -80, y: -60, height: 20, strokeWidth: 2, rotation: 0,
                           mirrored: false, kind: 0, font: "", text: "AB")
        text.strokeFont = 1
        board.texts.append(text)
        let scene = PCBScene(board), drawn = try MetalPCBRenderer(scene: scene)
        var edited = board
        let id = try #require(ID<PcbText>(board.document, 0)), row = try #require(board.texts[id])
        var longer = row; longer.text = "ABCD"
        try edited.texts.update(id, to: longer)
        let patched = try #require(PCBScene(patching: scene, from: board, to: edited))
        #expect(patched.lineage?.base === scene.lineage && patched.objects.count > scene.objects.count)
        let shown = try Self.patch(drawn, to: patched, built: 0, patched: 1, "stroke text edit")
        #expect(shown.patchedByLineage)
        let undone = try #require(PCBScene(patching: patched, from: edited, to: board))
        _ = try Self.patch(shown, to: undone, built: 0, patched: 1, "stroke text undo")
        var changed = patched
        changed.objects[0].net = NetID(board.document, 0)
        #expect(changed.lineage?.describes(changed.objects) == false && patched.lineage?.describes(patched.objects) == true)
    }

    /// A text moved (a dragged part's designator) is laid out again in the drawn atlas: only its group is built, with the text
    /// ids and atlas of a full build (a text in an earlier group counts first); moved back, too.
    @Test @MainActor func movedTextBuildsOnlyItsGroup() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        func scene(_ dx: Double) -> PCBScene {
            var scene = Self.scene()
            scene.objects.insert(PCBSceneObject(identity: .init(.texts, 1), layer: Self.bottom, geometry: .text(.init(anchor: .init(x: -60, y: 60), height: 20, strokeWidth: 0,
                                 rotation: 0, mirrored: false, kind: 0, font: "", text: "R7", justification: 4))), at: 3)
            let last = scene.objects.count - 1 // the Top Overlay text
            if case var .text(text) = scene.objects[last].geometry { text.anchor.x += dx; scene.objects[last].geometry = .text(text) }
            return scene
        }
        let drawn = try MetalPCBRenderer(scene: scene(0))
        let moved = try Self.patch(drawn, to: scene(15), built: 1, "text moved")
        _ = try Self.patch(moved, to: scene(0), built: 1, "text moved back")
    }

    @Test @MainActor func interactiveTextPatchesLikeAFullBuild() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        let drawn = try MetalPCBRenderer(scene: Self.scene(), textPreparation: .interactive)
        _ = try Self.patch(drawn, to: Self.scene(via: 60), built: 0, patched: 2, "interactive via", text: .interactive)
        _ = try Self.patch(drawn, to: Self.scene(text: "U2"), built: 5, "interactive text edit", text: .interactive)
    }

    /// Top holds an ordinary pour and track and a Multi-Layer text; both groups paint in the first object's colour, which an edit may change.
    static func splitScene(color: Float) -> PCBScene {
        var scene = Self.scene()
        scene.objects[0].color = .init(red: color, green: 0, blue: 1 - color)
        var text = scene.objects.removeLast()
        text.layer = .pcb(top); text.multiLayer = true; text.color = .init(red: 0, green: 1, blue: 0)
        scene.objects.append(text)
        return scene
    }

    @Test @MainActor func splitLayerColourChangeReachesTheUnchangedTextGroup() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        let drawn = try MetalPCBRenderer(scene: Self.splitScene(color: 1))
        // Top's two groups take the new colour (the unchanged one without encoding anything), the others are reused.
        _ = try Self.patch(drawn, to: Self.splitScene(color: 0.25), built: 0, patched: 2, "split layer colour")
    }

    @Test @MainActor func imageChangesBuildInFull() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; renderer patch unproven") }
        func pixels() throws -> SceneImagePixels {
            let bytes = Data([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 0, 0, 0, 0])
            let image = CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: CGDataProvider(data: bytes as CFData)!,
                                decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
            let data = NSMutableData(), destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, image, nil); #expect(CGImageDestinationFinalize(destination))
            return try SceneImagePixels(encoded: data as Data)
        }
        let document = DocumentID()
        func scene(_ pixels: SceneImagePixels) -> PCBScene {
            let track = PCBSceneObject(identity: .schematic(SchematicNodeID(document, 0)!), layer: .schematic,
                                       geometry: .track(start: .init(x: -80, y: 0), end: .init(x: 80, y: 0), width: 10), color: .init(red: 0, green: 0, blue: 0))
            let image = PCBSceneObject(identity: .schematic(SchematicNodeID(document, 1)!), layer: .schematic,
                                       geometry: .image(.init(pixels: pixels, center: .init(x: 0, y: 40), size: .init(x: 40, y: 40))))
            return .init(objects: [track, image], semanticLayers: [.schematic], bounds: .init(minX: -100, minY: -100, maxX: 100, maxY: 100), document: document)
        }
        let first = try pixels(), drawn = try MetalPCBRenderer(scene: scene(first))
        _ = try Self.patch(drawn, to: scene(first), built: 0, "same image")
        _ = try Self.patch(drawn, to: scene(try pixels()), built: drawn.geometryDigest.count, "another image instance")
    }

    /// The bytes of a frame of `renderer` with the net `overlay` renderer or the `overlays` batches above it.
    @MainActor static func frame(_ renderer: MetalPCBRenderer, view: PCBViewState, overlay: MetalPCBRenderer? = nil, overlays: [MetalOverlayBatch] = []) throws -> [UInt8] {
        let target = try renderer.makeTarget(width: 200, height: 200)
        let frame = try renderer.draw(to: target, view: view, overlay: overlay, overlays: overlays)
        frame.commandBuffer.commit(); frame.commandBuffer.waitUntilCompleted()
        try #require(frame.commandBuffer.status == .completed, "\(String(describing: frame.commandBuffer.error))")
        var bytes = [UInt8](repeating: 0, count: 200 * 200 * 4)
        target.getBytes(&bytes, bytesPerRow: 200 * 4, from: MTLRegionMake2D(0, 0, 200, 200), mipmapLevel: 0)
        return bytes
    }

    /// C6: `hidden` draws the objects of those identities as absent (shapes, a mesh polygon, a pad's copper and hole, a text, a
    /// Multi-Layer via through the split, a drill-only pad's hole), pixel for pixel the filtered scene, with no rebuild; cleared,
    /// the original pixels are back.
    @Test @MainActor func hiddenIdentitiesDrawAsTheFilteredScene() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; hide mask unproven") }
        var scene = Self.scene()
        scene.drillOnly = [PCBSceneObject(identity: .init(.pads, 7), layer: Self.top, geometry: .pad(center: .init(x: -60, y: -60), size: .init(x: 0, y: 0), rotation: 0, shape: 1, cornerRadius: 0),
                                          holes: [.init(center: .init(x: -60, y: -60), size: .init(x: 12, y: 12))])]
        let renderer = try MetalPCBRenderer(scene: scene), digest = renderer.geometryDigest
        var eye = PCBViewState(ticksPerPixel: 1); eye.hiddenLayers = [PCBViewState.multiLayer] // the Multi-Layer split: plain parts only
        let views = [PCBViewState(ticksPerPixel: 1), eye, PCBViewState(center: .init(x: 30, y: 20), ticksPerPixel: 0.25)]
        let original = try views.map { try renderer.png(view: $0, width: 200, height: 200) }
        for hidden in [[SceneIdentity.pcb(.init(.pads, 1))], [.pcb(.init(.regions, 0)), .pcb(.init(.texts, 0))], [.pcb(.init(.vias, 0)), .pcb(.init(.pads, 7))],
                       [.pcb(.init(.tracks, 0)), .pcb(.init(.tracks, 1)), .pcb(.init(.pads, 0))]] as [[SceneIdentity]] {
            var filtered = scene
            filtered.objects.removeAll { hidden.contains($0.identity) }; filtered.drillOnly.removeAll { hidden.contains($0.identity) }
            let expected = try MetalPCBRenderer(scene: filtered)
            renderer.hidden = Set(hidden)
            for (view, image) in zip(views, original) {
                let shown = try renderer.png(view: view, width: 200, height: 200), filteredImage = try expected.png(view: view, width: 200, height: 200)
                #expect(shown == filteredImage, "\(hidden) at \(view.ticksPerPixel) \(view.hiddenLayers)")
                if view.ticksPerPixel == 1, view.hiddenLayers.isEmpty { #expect(shown != image, "\(hidden) hides nothing") } // the other views may not show them
            }
            #expect(renderer.geometryDigest == digest, "a hide changed the geometry")
            renderer.hidden = []
            let restored = try views.map { try renderer.png(view: $0, width: 200, height: 200) }
            #expect(restored == original, "\(hidden) not shown again")
        }
        // A renderer patched from the drawn one (a widened track) hides as the full build of the filtered scene does.
        var edited = Self.scene(track: 20); edited.drillOnly = scene.drillOnly
        let patched = try MetalPCBRenderer(scene: edited, patching: renderer), gone: Set<SceneIdentity> = [.pcb(.init(.tracks, 0)), .pcb(.init(.pads, 1)), .pcb(.init(.pads, 7))]
        #expect(patched.patchedGroups > 0)
        var filtered = edited
        filtered.objects.removeAll { gone.contains($0.identity) }; filtered.drillOnly.removeAll { gone.contains($0.identity) }
        let expected = try MetalPCBRenderer(scene: filtered)
        patched.hidden = gone
        for view in views { #expect(try patched.png(view: view, width: 200, height: 200) == expected.png(view: view, width: 200, height: 200), "patched renderer at \(view.ticksPerPixel)") }
        // A patch removing the first object of its group (the bottom track) moves the group's identity positions after it.
        var shorter = Self.scene(bottomTrack: false); shorter.drillOnly = scene.drillOnly
        let removed = try MetalPCBRenderer(scene: shorter, patching: renderer), hide: Set<SceneIdentity> = [.pcb(.init(.pads, 1)), .pcb(.init(.vias, 0))]
        #expect(removed.patchedGroups > 0)
        var remaining = shorter
        remaining.objects.removeAll { hide.contains($0.identity) }
        let expectedRemaining = try MetalPCBRenderer(scene: remaining)
        removed.hidden = hide
        for view in views { #expect(try removed.png(view: view, width: 200, height: 200) == expectedRemaining.png(view: view, width: 200, height: 200), "removal patch at \(view.ticksPerPixel)") }
    }

    /// A 30-tick square polygon from (`x`, `y`) the mesh path leaves to contour coverage (`SceneTriangulation.coverageFallback`).
    static func fallback(_ id: UInt32, _ layer: PcbLayer, _ x: Double, _ y: Double, color: SceneColor? = nil) throws -> PCBSceneObject {
        let square = [ScenePoint(x: x, y: y), .init(x: x + 30, y: y), .init(x: x + 30, y: y + 30), .init(x: x, y: y + 30)]
        return PCBSceneObject(identity: .pcb(.init(.regions, id)), layer: .pcb(layer), geometry: .polygon(contours: [square], mesh: try SceneTriangulation.coverageFallback([square])), color: color)
    }

    /// DF-771: a hidden coverage-fallback polygon draws as absent, pixel for pixel the filtered scene, with no group rebuild; only
    /// the coverage raster of its group is made again (another group's is kept); shown again, the original pixels are back.
    @Test @MainActor func hiddenCoverageFallbackPolygonsDrawAsTheFilteredScene() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; coverage hide unproven") }
        var scene = Self.scene()
        scene.objects += [try Self.fallback(10, Self.top, 20, -90), try Self.fallback(11, Self.top, 55, 50), try Self.fallback(12, Self.bottom, -85, 45)]
        let renderer = try MetalPCBRenderer(scene: scene), digest = renderer.geometryDigest
        let views = [PCBViewState(ticksPerPixel: 1), PCBViewState(center: .init(x: 30, y: -70), ticksPerPixel: 0.25)]
        let original = try views.map { try renderer.png(view: $0, width: 200, height: 200) }
        for hidden in [[SceneIdentity.pcb(.init(.regions, 10))], [.pcb(.init(.regions, 10)), .pcb(.init(.regions, 12))]] as [[SceneIdentity]] {
            var filtered = scene
            filtered.objects.removeAll { hidden.contains($0.identity) }
            let expected = try MetalPCBRenderer(scene: filtered)
            renderer.hidden = Set(hidden)
            for (view, image) in zip(views, original) {
                #expect(try renderer.png(view: view, width: 200, height: 200) == expected.png(view: view, width: 200, height: 200), "\(hidden) at \(view.ticksPerPixel)")
                #expect(try renderer.png(view: view, width: 200, height: 200) != image, "\(hidden) hides nothing at \(view.ticksPerPixel)")
            }
            #expect(renderer.geometryDigest == digest, "a hide changed the geometry")
            renderer.hidden = []
            #expect(try views.map { try renderer.png(view: $0, width: 200, height: 200) } == original, "\(hidden) not shown again")
        }
        // Only the hidden polygon's group rasterizes again: the Bottom group's raster stays.
        _ = try renderer.png(view: views[0], width: 200, height: 200)
        let kept = renderer.coverageCache.mapValues { $0.texture }
        #expect(kept.count == 2 && kept.values.allSatisfy { $0 != nil })
        renderer.hidden = [.pcb(.init(.regions, 11))]
        _ = try renderer.png(view: views[0], width: 200, height: 200)
        let same = kept.filter { renderer.coverageCache[$0.key]?.texture === $0.value }.count
        #expect(same == 1, "\(same) of 2 group rasters kept")
    }

    /// DF-771: an overlay batch holding coverage-fallback polygons (alone in a run and beside a track in one) draws them as an
    /// overlay renderer holding them does, pixel for pixel.
    @Test @MainActor func overlayBatchDrawsCoverageFallbackPolygons() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; batched coverage polygons unproven") }
        let scene = Self.scene(), renderer = try MetalPCBRenderer(scene: scene)
        let tint = SceneColor(red: 1, green: 1, blue: 1, alpha: 0.45)
        let track = PCBSceneObject(identity: .pcb(.init(.tracks, 9)), layer: .pcb(Self.top), geometry: .track(start: .init(x: -60, y: 80), end: .init(x: 60, y: 80), width: 6), color: tint)
        let objects = [try Self.fallback(10, Self.top, 20, -90, color: tint), track, try Self.fallback(11, Self.bottom, -85, 45)]
        let batch = MetalOverlayBatch(device: renderer.device)
        batch.set(objects)
        #expect(!batch.isEmpty && batch.lastError == nil)
        let reference = try MetalPCBRenderer(scene: PCBScene(objects: objects, semanticLayers: scene.layers, bounds: scene.bounds, document: scene.document),
                                             device: renderer.device, objectColors: true)
        for view in [PCBViewState(ticksPerPixel: 1), PCBViewState(center: .init(x: 30, y: -70), ticksPerPixel: 0.25)] {
            for _ in 0..<2 { // the second frame reuses the batch's raster
                let batched = try Self.frame(renderer, view: view, overlays: [batch]), rendered = try Self.frame(renderer, view: view, overlay: reference)
                let differing = batched.indices.filter { abs(Int(batched[$0]) - Int(rendered[$0])) > 2 }.count
                #expect(differing == 0, "\(differing) bytes differ at \(view.ticksPerPixel)")
                #expect(batched != (try Self.frame(renderer, view: view)), "the batch drew nothing at \(view.ticksPerPixel)")
            }
        }
    }

    /// C6: an overlay batch set from objects (tinted copper through the mask, opaque schematic shapes directly, a text from the
    /// shared atlas, a pixel-sized handle) draws the same pixels as an overlay renderer of the same objects (the text's edges
    /// within the sampling phase of its atlas tier), builds no renderer
    /// and takes a new set without one.
    @Test @MainActor func overlayBatchDrawsLikeAnOverlayRenderer() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; overlay batch unproven") }
        let scene = Self.scene(), renderer = try MetalPCBRenderer(scene: scene), document = scene.document
        #if DEBUG
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        #endif
        func overlay(_ dx: Double) -> [PCBSceneObject] {
            let tint = SceneColor(red: 1, green: 1, blue: 1, alpha: 0.45), green = SceneColor(red: 0, green: 0.9, blue: 0)
            var tinted = scene.objects.filter { $0.identity.pcb?.kind == .pads || $0.identity.pcb?.kind == .tracks }
            for i in tinted.indices { tinted[i].color = tint }
            let id = SceneIdentity.schematic(SchematicNodeID(document, 0)!)
            var handle = PCBSceneObject(identity: id, layer: .schematic, geometry: .pad(center: .init(x: dx, y: 0), size: .init(x: 8, y: 8), rotation: 0, shape: 2, cornerRadius: 0), color: green)
            handle.pixelSized = true
            let text = PCBSceneObject(identity: id, layer: .schematic, geometry: .text(.init(anchor: .init(x: dx - 40, y: 60), height: 20, strokeWidth: 0, rotation: 0, mirrored: false,
                                                                                            kind: 1, font: "Arial", text: "NET1", justification: 1)), color: green)
            // A fill opening its own run (a moved part's body), drawn before its outline as the scene builder emits it.
            let square = [ScenePoint(x: dx + 60, y: -40), .init(x: dx + 90, y: -40), .init(x: dx + 90, y: -10), .init(x: dx + 60, y: -10)]
            let fill = PCBSceneObject(identity: id, layer: .schematic, geometry: .polygon(contours: [square], mesh: try! SceneTriangulation.triangulate([square])),
                                      color: SceneColor(red: 0, green: 0, blue: 0.9))
            return tinted + [fill, PCBSceneObject(identity: id, layer: .schematic, geometry: .track(start: .init(x: dx - 50, y: -70), end: .init(x: dx + 50, y: -70), width: 3), color: green), handle, text]
        }
        let batch = MetalOverlayBatch(device: renderer.device), lone = MetalOverlayBatch(device: renderer.device)
        #expect(batch.isEmpty)
        let views = [PCBViewState(ticksPerPixel: 1), PCBViewState(center: .init(x: 30, y: 20), ticksPerPixel: 0.5)]
        for dx in [0.0, 25.0] {
            let objects = overlay(dx)
            batch.set(objects); lone.set([objects[objects.count - 1]])
            #expect(!batch.isEmpty && batch.lastError == nil)
            let reference = try MetalPCBRenderer(scene: PCBScene(objects: objects, semanticLayers: scene.layers + [.schematic], bounds: scene.bounds, document: document),
                                                 device: renderer.device, objectColors: true)
            for view in views {
                let batched = try Self.frame(renderer, view: view, overlays: [batch]), rendered = try Self.frame(renderer, view: view, overlay: reference)
                let bare = try Self.frame(renderer, view: view), text = try Self.frame(renderer, view: view, overlays: [lone])
                /// Next to the text's pixels: the batch rasterizes it at the overlay tier (256 px, DF-770), the reference at the scene's
                /// 64 px, so their filtered edges differ by the sampling phase (seen up to about 56 a byte; bound 70).
                func nearText(_ x: Int, _ y: Int) -> Bool {
                    for v in max(0, y - 1)...min(199, y + 1) { for u in max(0, x - 1)...min(199, x + 1) {
                        let p = (v * 200 + u) * 4
                        if (0..<4).contains(where: { abs(Int(text[p + $0]) - Int(bare[p + $0])) > 2 }) { return true }
                    } }
                    return false
                }
                var differing: [(x: Int, y: Int, a: UInt8, b: UInt8)] = []
                for i in batched.indices {
                    let d = abs(Int(batched[i]) - Int(rendered[i]))
                    if d > 2 && (d > 70 || !nearText(i / 4 % 200, i / 4 / 200)) { differing.append((i / 4 % 200, i / 4 / 200, batched[i], rendered[i])) }
                }
                #expect(differing.isEmpty, "dx \(dx) at \(view.ticksPerPixel): \(differing.count) bytes differ: \(differing.prefix(12))")
                #expect(batched != bare, "the overlay drew nothing")
            }
        }
        #if DEBUG
        #expect(WorkCount.counts(document)[.renderGroups, default: 0] == 0 && WorkCount.counts(document)[.renderObjects, default: 0] == 0)
        #endif
        batch.set([])
        #expect(batch.isEmpty)
    }

    /// DF-770: overlay batch texts rasterize at the 256 px tier, whose level 2 has the scene tier's 64 px cells, so a 160 px text
    /// keeps sharp edges; the scene renderers keep their 64 px atlas (`metalSmallTextUsesTheMipmappedGlyphAtlas`).
    @Test @MainActor func overlayBatchLargeTextIsSharp() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; overlay text tier unproven") }
        let document = DocumentID(), id = SceneIdentity.schematic(SchematicNodeID(document, 0)!)
        let renderer = try MetalPCBRenderer(scene: PCBScene(objects: [], semanticLayers: [.schematic], bounds: .init(minX: -100, minY: -100, maxX: 100, maxY: 100), document: document))
        let batch = MetalOverlayBatch(device: renderer.device), atlas = batch.atlas
        #expect(atlas.pixelHeight == GlyphAtlasBuilder.overlayPixelHeight && atlas.builder.levels == GlyphAtlasBuilder.overlayLevels)
        #expect(GlyphAtlasBuilder.overlayPixelHeight / 4 == GlyphAtlasBuilder.pixelHeight && GlyphAtlasBuilder.overlayLevels - 2 == GlyphAtlasBuilder.levels)
        let text = SceneText(anchor: .init(x: 0, y: 0), height: 160, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "O", justification: 4)
        batch.set([PCBSceneObject(identity: id, layer: .schematic, geometry: .text(text), color: .init(red: 1, green: 1, blue: 1))])
        #expect(batch.lastError == nil && atlas.texture?.mipmapLevelCount == GlyphAtlasBuilder.overlayLevels)
        let bytes = try Self.frame(renderer, view: PCBViewState(ticksPerPixel: 1), overlays: [batch])
        let row = (0..<200).map { Int(bytes[(100 * 200 + $0) * 4 + 1]) }, low = row.min() ?? 0, high = row.max() ?? 0
        #expect(high - low > 150, "the text drew nothing")
        // Four edges crossed, between 10 and 90 % at most six pixels together (the 64 px tier: 9 or more, already between 17 and 83 %).
        let grey = row.filter { $0 > low + (high - low) / 10 && $0 < high - (high - low) / 10 }.count
        #expect(grey <= 6, "\(grey) grey pixels: \(row)")
    }

    /// DF-770 fix 1: the cell's ink margin scales with the tier (the cell reaches as far beyond the ink, relative to the text, at
    /// 256 px as at 64 px), and a small (12 px) overlay text keeps its coverage: within 12 % of the scene renderer's 64 px raster
    /// (the rest is the two rasters' own antialiasing, 9 % measured with either margin).
    @Test @MainActor func glyphCellMarginScalesWithTheTier() throws {
        let font = CTFontCreateWithName("Arial" as CFString, 64, nil)
        var scene = GlyphAtlasBuilder(), overlay = GlyphAtlasBuilder(levels: GlyphAtlasBuilder.overlayLevels)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "O", attributes: [kCTFontAttributeName as NSAttributedString.Key: font]))
        let a = try #require(scene.layout(line).glyphs.first?.cell), b = try #require(overlay.layout(line).glyphs.first?.cell)
        // Same font size in both, so the ink is the same: the margins differ by 8 - 2 texels each side.
        #expect(Int(a.origin.x - b.origin.x) == 6 && b.width - a.width == 12 && b.height - a.height == 12)
    }

    @Test @MainActor func overlayBatchSmallTextKeepsItsCoverage() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; overlay text tier unproven") }
        let document = DocumentID(), id = SceneIdentity.schematic(SchematicNodeID(document, 0)!)
        let renderer = try MetalPCBRenderer(scene: PCBScene(objects: [], semanticLayers: [.schematic], bounds: .init(minX: -100, minY: -100, maxX: 100, maxY: 100), document: document))
        let text = SceneText(anchor: .init(x: 0, y: 0), height: 12, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "Hello", justification: 4)
        let objects = [PCBSceneObject(identity: id, layer: .schematic, geometry: .text(text), color: .init(red: 1, green: 1, blue: 1))]
        let batch = MetalOverlayBatch(device: renderer.device)
        batch.set(objects)
        let reference = try MetalPCBRenderer(scene: PCBScene(objects: objects, semanticLayers: [.schematic], bounds: .init(minX: -100, minY: -100, maxX: 100, maxY: 100), document: document), device: renderer.device, objectColors: true)
        let view = PCBViewState(ticksPerPixel: 1)
        func coverage(_ bytes: [UInt8]) -> Int { stride(from: 1, to: bytes.count, by: 4).reduce(0) { $0 + Int(bytes[$1]) } }
        let bare = coverage(try Self.frame(renderer, view: view))
        let batched = coverage(try Self.frame(renderer, view: view, overlays: [batch])) - bare, rendered = coverage(try Self.frame(renderer, view: view, overlay: reference)) - bare
        #expect(rendered > 1000 && abs(batched - rendered) * 100 <= rendered * 12, "coverage \(batched) against \(rendered)")
    }

    /// C6: a pixel-sized object's width, radius and pad size are device pixels at any zoom; its positions are world ticks.
    @Test @MainActor func pixelSizedObjectsKeepTheirSizeAcrossZooms() throws {
        guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; pixel sizes unproven") }
        let document = DocumentID(), id = SceneIdentity.schematic(SchematicNodeID(document, 0)!), red = SceneColor(red: 1, green: 0, blue: 0)
        var handle = PCBSceneObject(identity: id, layer: .schematic, geometry: .pad(center: .init(x: 0, y: 0), size: .init(x: 10, y: 10), rotation: 0, shape: 2, cornerRadius: 0), color: red)
        var line = PCBSceneObject(identity: id, layer: .schematic, geometry: .track(start: .init(x: -60, y: 40), end: .init(x: 60, y: 40), width: 4), color: red)
        var ring = PCBSceneObject(identity: id, layer: .schematic, geometry: .arc(center: .init(x: 0, y: -40), radius: 12, startAngle: 0, endAngle: 360, width: 2), color: red)
        handle.pixelSized = true; line.pixelSized = true; ring.pixelSized = true
        let scene = PCBScene(objects: [handle, line, ring], semanticLayers: [.schematic], bounds: .init(minX: -100, minY: -100, maxX: 100, maxY: 100), document: document)
        let renderer = try MetalPCBRenderer(scene: scene)
        /// Red pixels of the square around the handle (its pixel size is the same at every zoom) and of the whole frame.
        func count(_ bytes: [UInt8], width: Int) -> (handle: Int, all: Int) {
            var handle = 0, all = 0
            for y in 0..<width { for x in 0..<width where bytes[(y * width + x) * 4 + 2] > 200 && bytes[(y * width + x) * 4 + 1] < 60 {
                all += 1
                if abs(x - width / 2) <= 8 && abs(y - width / 2) <= 8 { handle += 1 }
            } }
            return (handle, all)
        }
        var counts: [(handle: Int, all: Int)] = []
        for zoom in [1.0, 4.0] {
            let view = PCBViewState(ticksPerPixel: zoom), target = try renderer.makeTarget(width: 200, height: 200)
            let frame = try renderer.draw(to: target, view: view); frame.commandBuffer.commit(); frame.commandBuffer.waitUntilCompleted()
            var bytes = [UInt8](repeating: 0, count: 200 * 200 * 4)
            target.getBytes(&bytes, bytesPerRow: 200 * 4, from: MTLRegionMake2D(0, 0, 200, 200), mipmapLevel: 0)
            counts.append(count(bytes, width: 200))
        }
        // The 10-pixel handle covers about 100 pixels at both zooms; the line's length and the ring's reach shrink four times, so
        // the whole frame loses red (the line is 120 then 30 pixels long).
        #expect(abs(counts[0].handle - 100) <= 12 && abs(counts[1].handle - 100) <= 12, "\(counts)")
        #expect(counts[0].all > counts[1].all + 200, "\(counts)")
        // Core Graphics agrees on the sizes.
        var cg: [Int] = []
        for zoom in [1.0, 4.0] {
            let image = try CoreGraphicsPCBRenderer.image(scene: scene, view: PCBViewState(ticksPerPixel: zoom), width: 200, height: 200)
            let context = try #require(CGContext(data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 800, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: .init(x: 0, y: 0, width: 200, height: 200))
            let bytes = Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: 200 * 200 * 4))
            var handle = 0
            for y in 0..<200 { for x in 0..<200 where bytes[(y * 200 + x) * 4] > 200 && bytes[(y * 200 + x) * 4 + 1] < 60 && abs(x - 100) <= 8 && abs(y - 100) <= 8 { handle += 1 } }
            cg.append(handle)
        }
        #expect(cg.allSatisfy { abs($0 - 100) <= 12 }, "\(cg)")
    }
}
