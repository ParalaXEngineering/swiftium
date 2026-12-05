import Foundation
import Testing
import AltiumFormats
import simd
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import SwiftiumSTEP

private let goomba = Corpus.root.appending(path: "goomba-sb0041b/design/SB0041B.PCBDOC")
private let hasGoomba = FileManager.default.fileExists(atPath: goomba.path)

private func bounds(_ points: [SIMD3<Double>]) -> (min: SIMD3<Double>, max: SIMD3<Double>) {
    points.reduce((SIMD3(repeating: .infinity), SIMD3(repeating: -.infinity))) { (simd_min($0.0, $1), simd_max($0.1, $1)) }
}
private func close(_ a: (min: SIMD3<Double>, max: SIMD3<Double>), _ b: (min: SIMD3<Double>, max: SIMD3<Double>), _ tolerance: Double) -> Bool {
    simd_reduce_max(simd_abs(a.min - b.min)) <= tolerance && simd_reduce_max(simd_abs(a.max - b.max)) <= tolerance
}

@Suite struct BoardSTEPExportTests {
    /// goomba: the board prism spans the outline over the 3D stack thickness, every through hole of the drill files is cut,
    /// STEP bodies are placed as the 3D view places them, components without a 3D body are listed.
    @Test(.enabled(if: hasGoomba)) func goombaPlanFollowsThe3DView() async throws {
        let input = try await PcbDocument(contentsOf: goomba).input3D
        let plan = try PCB3DScene.exportPlan(board: input.board, parameters: input.parameters)
        let scene = PCB3DScene.bare(board: input.board, parameters: input.parameters)
        #expect(plan.board.low == 0 && plan.board.high == scene.thicknessMillimetres && plan.board.high > 0.5)
        #expect(plan.holes.count == 89)
        #expect(plan.parts.filter { $0.modelID != nil }.count == 39 && plan.parts.count == 40)
        #expect(plan.skipped.contains("FID1") && !plan.skipped.contains("R3"))
        // Rings are counter-clockwise (positive area) for OCCT's prisms.
        for ring in plan.board.rings + plan.parts.compactMap(\.envelope).flatMap(\.rings) {
            let area = ring.indices.reduce(0.0) { let a = ring[$1], b = ring[($1 + 1) % ring.count]; return $0 + a.x * b.y - b.x * a.y }
            #expect(area > 0)
        }
    }

    /// Re-read with the OCCT reader: the board body first with the outline x thickness box, then one located part per placed
    /// model root whose box is the placed model mesh's box.
    @Test(.enabled(if: hasGoomba)) func goombaBoardSTEPReReadsBoardAndPlacedModels() async throws {
        let input = try await PcbDocument(contentsOf: goomba).input3D
        let export = try STEPModelLoader.writeBoard(input, boardName: "SB0041B")
        #expect(export.models == 39 && export.envelopes == 1 && export.holes == 89)
        #expect(export.skipped.contains("FID1"))
        let boxes = try STEPModelLoader.partBounds(export.data)
        let plan = try PCB3DScene.exportPlan(board: input.board, parameters: input.parameters)
        let outline = plan.board.rings[0]
        let expectedBoard = (min: SIMD3(outline.map(\.x).min()!, outline.map(\.y).min()!, 0), max: SIMD3(outline.map(\.x).max()!, outline.map(\.y).max()!, plan.board.high))
        #expect(close(boxes[0], expectedBoard, 0.01))
        #expect(boxes.count >= 1 + export.models + export.envelopes)
        let payload = try input.stepPayload.get()
        var meshes: [String: PCB3DModelGeometry] = [:]
        for part in plan.parts {
            let expected: (min: SIMD3<Double>, max: SIMD3<Double>)
            if let id = part.modelID {
                let mesh = try meshes[id] ?? STEPModelLoader.read(try payload(id))
                meshes[id] = mesh
                expected = bounds(mesh.vertices.map { let v = part.transform * SIMD4($0, 1); return SIMD3(v.x, v.y, v.z) })
            } else {
                let envelope = try #require(part.envelope)
                let xy = envelope.rings[0]
                expected = (SIMD3(xy.map(\.x).min()!, xy.map(\.y).min()!, envelope.low), SIMD3(xy.map(\.x).max()!, xy.map(\.y).max()!, envelope.high))
            }
            #expect(boxes.contains { close($0, expected, 0.1) }, "\(part.name)")
        }
    }

    /// The hole cut reached the solid: the re-read mesh has vertices on the largest round hole's circle on both board faces
    /// (an uncut prism has vertices only on the outline).
    @Test(.enabled(if: hasGoomba)) func goombaBoardSolidHasItsHolesRemoved() async throws {
        let input = try await PcbDocument(contentsOf: goomba).input3D
        let export = try STEPModelLoader.writeBoard(input, boardName: "SB0041B")
        let plan = try PCB3DScene.exportPlan(board: input.board, parameters: input.parameters)
        let hole = try #require(plan.holes.filter { $0.start == $0.end }.max { $0.diameter < $1.diameter })
        let vertices = try STEPModelLoader.read(export.data, maximumTriangles: 2_000_000).vertices
        func onCircle(_ z: Double) -> Int {
            vertices.filter { abs($0.z - z) < 1e-3 && abs(hypot($0.x - hole.start.x, $0.y - hole.start.y) - hole.diameter / 2) < 2e-3 }.count
        }
        #expect(onCircle(0) >= 3 && onCircle(plan.board.high) >= 3)
    }

    /// Unreadable embedded models fall back to the envelopes the 3D view draws; a body with neither is listed as skipped.
    @Test(.enabled(if: hasGoomba)) func unreadableModelsFallBackToEnvelopes() async throws {
        let original = try await PcbDocument(contentsOf: goomba).input3D
        struct Unreadable: Error {}
        let input = PCB3DInput(board: original.board, parameters: original.parameters, stepPayload: .failure(Unreadable()))
        let export = try STEPModelLoader.writeBoard(input, boardName: "SB0041B")
        let plan = try PCB3DScene.exportPlan(board: input.board, parameters: input.parameters)
        #expect(export.models == 0 && export.envelopes == plan.parts.filter { $0.envelope != nil }.count)
        #expect(try STEPModelLoader.partBounds(export.data).count == 1 + export.envelopes)
        #expect(export.issues.contains { $0.contains("envelope written") })
    }

    /// OutJob ExportSTEPView keys: the TI record (Altium's defaults) is honoured as is (mechanical pad holes cut); Phaser's pad hole flags (False) keep
    /// only the via holes; a variant's omitted components leave the plan and the skipped list; keys the export cannot honour
    /// are listed one issue each.
    @Test(.enabled(if: hasGoomba)) func exportSTEPViewKeysMapToOptionsAndIssues() async throws {
        let input = try await PcbDocument(contentsOf: goomba).input3D, board = input.board
        func record(_ text: String) -> [String: String] {
            Dictionary(text.split(separator: "|").map { let pair = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false); return (pair[0].uppercased(), pair.count > 1 ? String(pair[1]) : "") }) { $1 }
        }
        let ti = "Record=ExportSTEPView|ExportComponentOptions=0|ExportModelsOption=2|ExportHolesOption=0|CanSelectPrimitives=False|IncludeMechanicalPadHoles=True|IncludeElectricalPadHoles=True|IncludeFreePadHoles=True|ExportFoldedBoard=True|ExportFoldedBoardRate=100|ComponentSuffixType=0|ComponentSuffix= |ExportCopperOption=0|ExportCopperLayer=0"
        let defaults = PCB3DExportPlan.Options.exportSTEPView(record(ti), board: board)
        var tiOptions = PCB3DExportPlan.Options(); tiOptions.mechanicalPadHoles = true
        #expect(defaults.options == tiOptions && defaults.issues.isEmpty, "\(defaults.issues)")
        let phaser = PCB3DExportPlan.Options.exportSTEPView(record(ti.replacingOccurrences(of: "PadHoles=True", with: "PadHoles=False") + "|ExportAsSinglePart=False|SkipFreeBodies=True"), board: board)
        #expect(!phaser.options.componentPadHoles && !phaser.options.freePadHoles && !phaser.options.mechanicalPadHoles && phaser.options.skipFreeBodies && phaser.issues.isEmpty)
        let all = try PCB3DScene.exportPlan(board: board, parameters: input.parameters)
        let vias = try PCB3DScene.exportPlan(board: board, parameters: input.parameters, options: phaser.options)
        #expect(vias.holes.count <= board.vias.ids.count { board.vias[$0]!.holeSize > 0 } && vias.holes.count < all.holes.count)
        var omitted = PCB3DExportPlan.Options(); omitted.omitted = Set(board.components.ids.map(\.slot))
        let none = try PCB3DScene.exportPlan(board: board, parameters: input.parameters, options: omitted)
        #expect(none.parts.allSatisfy { $0.name.hasPrefix("Body ") } && none.skipped.isEmpty && none.holes == all.holes)
        let unhonoured = PCB3DExportPlan.Options.exportSTEPView(record(ti.replacingOccurrences(of: "ExportModelsOption=2", with: "ExportModelsOption=0")
            .replacingOccurrences(of: "ExportCopperOption=0", with: "ExportCopperOption=1") + "|ExportAsSinglePart=True"), board: board)
        #expect(unhonoured.options == tiOptions && unhonoured.issues.count == 3, "\(unhonoured.issues)")
        #expect(unhonoured.issues.contains { $0.hasPrefix("ExportCopperOption=1 not applied") } && unhonoured.issues.contains { $0.hasPrefix("ExportModelsOption=0 not applied") })
    }
}
