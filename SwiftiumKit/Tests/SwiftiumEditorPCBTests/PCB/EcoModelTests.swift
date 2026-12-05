import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorPCB

/// The ECO popup's model (eco-sync-plan EC6) on a copy of openrex-v1i1 (small; never SWIFTIUM_CORPUS itself).
@MainActor @Suite(.serialized) struct EcoModelTests {
    static let openrex = "openrex-v1i1/design/OpenRex_V1I1.PrjPcb"

    static func copy() throws -> URL {
        let url = Corpus.root.appending(path: openrex)
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("\(openrex) unavailable (SWIFTIUM_CORPUS)") }
        let folder = url.deletingLastPathComponent()
        let dir = FileManager.default.temporaryDirectory.appending(path: "eco-model-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder, to: dir.appending(path: folder.lastPathComponent))
        return dir.appending(path: folder.lastPathComponent).appending(path: url.lastPathComponent)
    }

    @Test func inSyncBoardOpensEvaluatingThenReadyWithNothingToApply() async throws {
        let prj = try Self.copy()
        defer { try? FileManager.default.removeItem(at: prj.deletingLastPathComponent().deletingLastPathComponent()) }
        try await PcbDocument.$savesEcoChanges.withValue(true) {
            let project = try await ProjectSession.open(prj, store: DocumentStore())
            let model = EcoModel(project: project, path: try #require(project.mainPCB?.path))
            #expect(model.state == .evaluating)
            await model.settled()
            #expect(model.state == .ready)
            #expect(model.list.blocked == 0 && !model.canApply && model.applicableCount == 0 && model.list.total == 0)
            // Info lines are their own section, never blocked.
            #expect(model.sections.allSatisfy { $0.isInfo })
            await project.close()
        }
    }

    @Test func mutatedBoardGroupsByKindAndAppliesInOneUndoStep() async throws {
        let prj = try Self.copy()
        defer { try? FileManager.default.removeItem(at: prj.deletingLastPathComponent().deletingLastPathComponent()) }
        try await PcbDocument.$savesEcoChanges.withValue(true) {
            // The board side: two designators changed through the planner, saved on the copy.
            do {
                let project = try await ProjectSession.open(prj, store: DocumentStore())
                let editor = try await project.pcbEditor(at: try #require(project.mainPCB?.path))
                let current = await editor.current, b = current.document.board
                let parts = b.components.ids.filter { !b.components[$0]!.sourceUniqueID.isEmpty }.map { b.components[$0]!.designator }.sorted()
                let lines = parts.prefix(2).map { EcoChange(.designator, $0, after: $0 + "X") }
                #expect(lines.count == 2)
                let (_, delta) = EcoApply.plan(EcoDiff(changes: lines), current.document)
                _ = try await editor.apply([.delta(delta)], base: current.token, label: "Mutate")
                try await editor.save()
                await project.close()
            }
            let project = try await ProjectSession.open(prj, store: DocumentStore())
            let path = try #require(project.mainPCB?.path)
            let editor = try await project.pcbEditor(at: path)
            let mutated = await editor.current.document.board
            let model = EcoModel(project: project, path: path)
            await model.settled()
            #expect(model.state == .ready)
            let parameters = try #require(model.sections.first { $0.title == "Parameters" })
            #expect(parameters.rows.filter { $0.tag == "Designator" }.count == 2)
            #expect(model.list.blocked == 0 && model.canApply && model.applicableCount == 2 && model.list.applicable == 2)
            model.grouping = .component
            #expect(model.sections.filter { $0.rows.contains { $0.tag == "Designator" } }.count == 2)
            let version = await editor.current.token
            model.apply()
            await model.settled()
            #expect(model.state == .done)
            #expect(await editor.current.token != version)
            let after = await editor.current.document.board
            #expect(after.components.ids.map { after.components[$0]!.designator } != mutated.components.ids.map { mutated.components[$0]!.designator })
            // One undo restores the board as opened.
            _ = try await editor.undo()
            let restored = await editor.current.document.board
            #expect(restored.components.ids.map { restored.components[$0]!.designator } == mutated.components.ids.map { mutated.components[$0]!.designator })
            await project.close()
        }
    }

    /// DF-1435, F2: the apply's commit check refuses a net removal evaluate passed (VCC's free fill holds a NaN rotation: only the
    /// writer's record encoder refuses it once the fill goes no-net). Nothing is committed; the popup shows the re-plan, that line
    /// now a problem, ready again. A board-only project (no schematic): the compare removes the board's nets.
    @Test func aRefusalOnlyTheCommitCheckFindsShowsTheNewProblemLines() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "eco-model-replan-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try PcbPrimitiveFixture.board(streams: [("Nets6/Header", [2, 0, 0, 0])], clean: true, headers: true, fillRotation: .nan).write(to: folder.appending(path: "B.PcbDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
        try await PcbDocument.$savesEcoChanges.withValue(true) {
            let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
            let path = try #require(project.mainPCB?.path)
            let editor = try await project.pcbEditor(at: path)
            let model = EcoModel(project: project, path: path)
            await model.settled()
            @MainActor func vcc() -> EcoChange? { model.plan?.lines.first { $0.kind == .netRemoved && $0.subject == "VCC" } }
            #expect(model.state == .ready && model.canApply)
            #expect(vcc() != nil && vcc()?.reason == nil, "\(model.plan?.lines ?? [])")
            let version = await editor.current.token
            model.apply()
            await model.settled()
            #expect(model.state == .ready && model.reevaluated)
            #expect(vcc()?.reason != nil, "\(vcc()?.reason ?? "applied")")
            // The list is rebuilt from the re-plan.
            model.onlyBlocked = true
            #expect(model.sections.flatMap(\.rows).contains { $0.line.subject == "VCC" })
            #expect(await editor.current.token == version)
            await project.close()
        }
    }

    @Test func aBoardThatMovedIsEvaluatedAgainOnApply() async throws {
        let prj = try Self.copy()
        defer { try? FileManager.default.removeItem(at: prj.deletingLastPathComponent().deletingLastPathComponent()) }
        try await PcbDocument.$savesEcoChanges.withValue(true) {
            let project = try await ProjectSession.open(prj, store: DocumentStore())
            let path = try #require(project.mainPCB?.path)
            let editor = try await project.pcbEditor(at: path)
            let current = await editor.current, b = current.document.board
            let first = try #require(b.components.ids.first { !b.components[$0]!.sourceUniqueID.isEmpty })
            let name = b.components[first]!.designator
            let (_, delta) = EcoApply.plan(EcoDiff(changes: [.init(.designator, name, after: name + "X")]), current.document)
            _ = try await editor.apply([.delta(delta)], base: current.token, label: "Mutate")
            let model = EcoModel(project: project, path: path)
            await model.settled()
            #expect(model.canApply)
            // Another edit lands after the evaluation: the plan's version is stale.
            let moved = await editor.current
            let (_, again) = EcoApply.plan(EcoDiff(changes: [.init(.designator, name + "X", after: name + "Y")]), moved.document)
            _ = try await editor.apply([.delta(again)], base: moved.token, label: "Move")
            model.apply()
            await model.settled()
            #expect(model.state == .ready && model.reevaluated && model.canApply)
            model.apply()
            await model.settled()
            #expect(model.state == .done)
            await project.close()
        }
    }

    /// DF-1437: the ECO apply calls the board's session directly, not the canvas's edit queue (`PcbConstraintsModel.run`). A canvas
    /// commit on the version the ECO was evaluated on, sent with the apply, cannot interleave with it: the session takes one, the
    /// other is refused as stale (the canvas's movedBoard, or the popup evaluates again); nothing is lost or merged.
    @Test func aCanvasEditRacingTheApplyLeavesOneOfThemApplied() async throws {
        let prj = try Self.copy()
        defer { try? FileManager.default.removeItem(at: prj.deletingLastPathComponent().deletingLastPathComponent()) }
        try await PcbDocument.$savesEcoChanges.withValue(true) {
            let project = try await ProjectSession.open(prj, store: DocumentStore())
            let path = try #require(project.mainPCB?.path)
            let editor = try await project.pcbEditor(at: path)
            let canvas = PcbConstraintsModel(path: path)
            defer { canvas.cancel() }
            canvas.start(project)
            for _ in 0..<400 where canvas.editor == nil { try await Task.sleep(for: .milliseconds(25)) }
            let current = await editor.current, b = current.document.board
            let first = try #require(b.components.ids.first { !b.components[$0]!.sourceUniqueID.isEmpty })
            let name = b.components[first]!.designator
            let (_, delta) = EcoApply.plan(EcoDiff(changes: [.init(.designator, name, after: name + "X")]), current.document)
            _ = try await editor.apply([.delta(delta)], base: current.token, label: "Mutate")
            let model = EcoModel(project: project, path: path)
            await model.settled()
            #expect(model.canApply)
            let evaluated = await editor.current
            let (_, edit) = EcoApply.plan(EcoDiff(changes: [.init(.designator, name + "X", after: name + "Y")]), evaluated.document)
            let made = Task { await canvas.commit(edit, base: evaluated.token, label: "Move") }
            model.apply()
            await model.settled()
            let landed = await made.value
            if landed == nil {
                #expect(model.state == .done && canvas.error == PcbConstraintsModel.movedBoard)
            } else {
                #expect(model.state == .ready && model.reevaluated && model.canApply)
            }
            let board = await editor.current.document.board
            #expect(board.components[first]!.designator == (landed == nil ? name : name + "Y"))
            await project.close()
        }
    }
}
