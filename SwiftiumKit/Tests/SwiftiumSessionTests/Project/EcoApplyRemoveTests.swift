import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// eco-remove A1: the ECO apply removes a component the schematic no longer has (`BoardDelta.rows(ofComponents:in:)`, behind
/// `savesComponentRemovals`), on a corpus copy whose board side unlinks one capacitor (the compare then lists it as
/// Component removed and its part as Component added). Einsy saves a removal (board); bunny-brain stores PrimitiveGuids
/// and `ID=Component#n` groups, renumbered since DF-1442: it holds the placement case.
@Suite(.serialized) struct EcoApplyRemoveTests {
    static let einsy = "einsy-rambo/design/Einsy_Rambo.PrjPcb"

    /// The copy of `path` with its first unlocked linked capacitor (natural order, an owned designator text) given a designator,
    /// SOURCEDESIGNATOR, designator text and link no part has (same lengths), saved: the project, the removed designator, the part's.
    static func unlinked(_ path: String) async throws -> (prj: URL, removed: String, part: String) {
        let prj = try EcoApplyTests.copy(path)
        return try await PcbDocument.$savesEcoChanges.withValue(true) {
            let project = try await ProjectSession.open(prj, store: DocumentStore())
            let editor = try await project.pcbEditor(at: try #require(project.mainPCB?.path))
            let current = await editor.current, b = current.document.board
            let texts = b.designatorTexts()
            let taken = Set(b.components.ids.map { b.components[$0]!.designator })
            let cid = try #require(b.components.ids.filter {
                let c = b.components[$0]!
                return c.designator.hasPrefix("C") && !taken.contains("Z" + c.designator.dropFirst()) && !c.locked && !c.sourceUniqueID.isEmpty && texts[$0.slot] != nil
            }.min { CompiledProject.natural(b.components[$0]!.designator, b.components[$1]!.designator) })
            var c = b.components[cid]!, delta = BoardDelta()
            delta.ecoFields = true  // the designator text of a component
            let part = c.designator
            c.designator = "Z" + c.designator.dropFirst(); c.sourceDesignator = c.designator
            c.sourceUniqueID = String(c.sourceUniqueID.dropLast()) + (c.sourceUniqueID.last == "Z" ? "Y" : "Z")
            delta.changedComponents[cid.slot] = c
            let textSlot = try #require((0..<b.texts.slotCount).first { b.texts.isLive($0) && b.texts.columns.isDesignator[$0] && b.texts.header.component[$0] == cid.slot })
            guard case var .text(text)? = BoardDelta.row(PrimitiveRef(.texts, UInt32(textSlot)), in: b) else { throw CommandError.invalidArgument("no designator text") }
            text.text = c.designator
            delta.changed[PrimitiveRef(.texts, UInt32(textSlot))] = .text(text)
            _ = try await editor.apply([.delta(delta)], base: current.token, label: "Unlink")
            try await editor.save()
            await project.close()
            return (prj, c.designator, part)
        }
    }

    static func line(_ plan: EcoPlan, _ kind: EcoChange.Kind, _ subject: String) throws -> EcoChange {
        try #require(plan.lines.first { $0.kind == kind && $0.subject == subject }, "\(kind) \(subject)")
    }
    static func remove(_ prj: URL) { try? FileManager.default.removeItem(at: prj.deletingLastPathComponent().deletingLastPathComponent()) }

    /// (b) gate off: the removal line has the reason, the delta removes nothing. (a) gate on: the line applies (one undo
    /// step), saves and reopens without the component and its rows; the compare no longer lists it.
    @Test func aRemovedComponentAppliesWithItsGate() async throws {
        let (prj, removed, part) = try await Self.unlinked(Self.einsy)
        defer { Self.remove(prj) }
        try await PcbDocument.$savesComponentRemovals.withValue(false) {
            let project = try await ProjectSession.open(prj, store: DocumentStore())
            let plan = try await project.ecoEvaluate()
            #expect(try Self.line(plan, .componentRemoved, removed).reason == EcoApply.componentRemovalRefusal)
            #expect(plan.delta.removedComponents.isEmpty && plan.delta.removed.isEmpty)
            await project.close()
        }
        try await PcbDocument.$savesEcoPlacements.withValue(false) {
            let project = try await ProjectSession.open(prj, store: DocumentStore())
            let editor = try await project.pcbEditor(at: try #require(project.mainPCB?.path))
            let before = await editor.current.document.board
            let cid = try #require(EcoApplyPlaceTests.component(before, removed))
            let owned = BoardDelta.rows(ofComponents: [cid.slot], in: before)
            let plan = try await project.ecoEvaluate()
            #expect(try Self.line(plan, .componentRemoved, removed).reason == nil)
            // Placement gate off: the part waits for, not for the removal.
            #expect(try Self.line(plan, .componentAdded, part).reason == PcbDocument.ecoPlacementRefusal)
            #expect(!owned.isEmpty && plan.delta.removedComponents == [cid.slot] && plan.delta.removed == owned)
            _ = try await project.ecoApply(plan)
            #expect(await editor.current.document.board.components[cid] == nil)
            _ = try await editor.undo()
            #expect(await editor.current.document.board.components[cid] != nil)
            _ = try await editor.redo()
            try await editor.save()
            await project.close()

            let reopened = try await ProjectSession.open(prj, store: DocumentStore())
            let b = try await reopened.pcb(at: try #require(reopened.mainPCB?.path)).current.document.board
            #expect(EcoApplyPlaceTests.component(b, removed) == nil && b.components.count == before.components.count - 1)
            #expect(b.pads.count == before.pads.count - owned.filter { $0.kind == .pads }.count)
            #expect(b.texts.count == before.texts.count - owned.filter { $0.kind == .texts }.count)
            #expect(!(try await reopened.ecoDiff()).changes.contains { $0.kind == .componentRemoved && $0.subject == removed })
            await reopened.close()
        }
    }

    /// (c) Removal and placement, both gates on and `savesComponentRemoveAndPlace` off: the removal applies and saves, the Component
    /// added line waits with its reason, also while the unsaved removal stands.
    @Test func removalsWinOverPlacements() async throws {
        let (prj, removed, part) = try await Self.unlinked(Self.einsy)
        defer { Self.remove(prj) }
        try await PcbDocument.$savesComponentRemoveAndPlace.withValue(false) { try await PcbDocument.$savesComponentRemovals.withValue(true) {
            try await PcbDocument.$savesEcoPlacements.withValue(true) {
                let project = try await ProjectSession.open(prj, store: DocumentStore())
                let editor = try await project.pcbEditor(at: try #require(project.mainPCB?.path))
                let plan = try await project.ecoEvaluate()
                #expect(try Self.line(plan, .componentRemoved, removed).reason == nil)
                #expect(try Self.line(plan, .componentAdded, part).reason == EcoApply.placementWithRemovalRefusal)
                #expect(plan.delta.removedComponents.count == 1 && plan.delta.addedComponents.isEmpty)
                _ = try await project.ecoApply(plan)
                #expect(try Self.line(try await project.ecoEvaluate(), .componentAdded, part).reason == EcoApply.placementWithRemovalRefusal)
                try await editor.save()

                // save-base: the save rebases the board, so the placement (bunny-brain's 0402 footprint: Einsy has no project
                // PcbLib) applies and saves with no reopen in between (`placementWithRemovalRefusal`, `placedWithRemovalRefusal`).
                let next = try await project.ecoEvaluate()
                #expect(!next.lines.contains { $0.kind == .componentRemoved && $0.subject == removed })
                #expect(try Self.line(next, .componentAdded, part).reason != EcoApply.placementWithRemovalRefusal)
                let lib = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PcbLib")
                let placing = FileManager.default.fileExists(atPath: lib.path)
                if placing {
                    let f = try await PcbLibrary(contentsOf: lib).footprint(named: EcoApplyPlaceTests.resistor)
                    let diff = try await project.ecoDiff(), current = await editor.current
                    let added = try #require(diff.changes.first { $0.kind == .componentAdded && $0.subject == part })
                    var footprints = EcoFootprints()
                    footprints.found[added.after.uppercased()] = (added.after, f.board)
                    let placed = EcoApply.plan(EcoDiff(changes: [added], parts: diff.parts, changedParts: diff.changedParts), current.document, footprints: footprints)
                    #expect(placed.lines.first?.reason == nil && placed.delta.addedComponents.count == 1, "\(placed.lines.first?.reason ?? "")")
                    _ = try await editor.apply([.delta(placed.delta)], base: current.token, label: "Place")
                    try await editor.save()
                }
                await project.close()

                let reopened = try await ProjectSession.open(prj, store: DocumentStore())
                let after = try await reopened.ecoEvaluate()
                #expect(!after.lines.contains { $0.kind == .componentRemoved && $0.subject == removed })
                #expect(after.lines.contains { $0.kind == .componentAdded && $0.subject == part } != placing)
                await reopened.close()
            }
        } }
    }

    /// A placement standing unsaved makes a removal line wait (Einsy has no project PcbLib: the part placed with bunny-brain's
    /// 0402 resistor footprint). On bunny-brain the removal line applies (DF-1442: its ordinal side streams are renumbered).
    @Test func aStandingPlacementMakesARemovalWait() async throws {
        let lib = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PcbLib")
        guard FileManager.default.fileExists(atPath: lib.path) else { try Test.cancel("bunny-brain unavailable (SWIFTIUM_CORPUS)") }
        let f = try await PcbLibrary(contentsOf: lib).footprint(named: EcoApplyPlaceTests.resistor)
        let (prj, removed, part) = try await Self.unlinked(Self.einsy)
        defer { Self.remove(prj) }
        try await PcbDocument.$savesComponentRemoveAndPlace.withValue(false) { try await PcbDocument.$savesComponentRemovals.withValue(true) {
            try await PcbDocument.$savesEcoPlacements.withValue(true) {
                let project = try await ProjectSession.open(prj, store: DocumentStore())
                let editor = try await project.pcbEditor(at: try #require(project.mainPCB?.path))
                let diff = try await project.ecoDiff(), current = await editor.current
                let removal = try #require(diff.changes.first { $0.kind == .componentRemoved && $0.subject == removed })
                let added = try #require(diff.changes.first { $0.kind == .componentAdded && $0.subject == part })
                var footprints = EcoFootprints()
                footprints.found[added.after.uppercased()] = (added.after, f.board)
                let placed = EcoApply.plan(EcoDiff(changes: [added], parts: diff.parts, changedParts: diff.changedParts), current.document, footprints: footprints)
                #expect(placed.lines.first?.reason == nil && placed.delta.addedComponents.count == 1)
                _ = try await editor.apply([.delta(placed.delta)], base: current.token, label: "Place")
                let lines = EcoApply.plan(EcoDiff(changes: [removal]), await editor.current.document).lines
                #expect(lines.first?.reason == EcoApply.removalWithPlacementRefusal)
                // save-base: once the placement is saved (the save rebases the board) the removal line no longer waits.
                try await editor.save()
                let after = EcoApply.plan(EcoDiff(changes: [removal]), await editor.current.document).lines
                #expect(after.first?.reason != EcoApply.removalWithPlacementRefusal, "\(after.first?.reason ?? "")")
                await project.close()
            }
        } }
        let (bunny, bunnyRemoved, _) = try await Self.unlinked(EcoApplyPlaceTests.project)
        defer { Self.remove(bunny) }
        try await PcbDocument.$savesComponentRemovals.withValue(true) {
            let project = try await ProjectSession.open(bunny, store: DocumentStore())
            let plan = try await project.ecoEvaluate()
            // DF-1442: bunny-brain's PrimitiveGuids and `ID=Component#n` groups are renumbered, so the removal applies.
            let line = try Self.line(plan, .componentRemoved, bunnyRemoved)
            #expect(line.reason == nil, "\(line.reason ?? "")")
            #expect(plan.delta.removedComponents.count == 1)
            await project.close()
        }
    }

    /// save-base: with `savesComponentRemoveAndPlace` on at open, one plan holding a Component removed and a Component added line
    /// gives neither its waiting reason, applies both and saves them in one save (Einsy: the part placed with bunny-brain's 0402).
    @Test func theRemoveAndPlaceGateAppliesBothInOnePlan() async throws {
        let lib = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PcbLib")
        guard FileManager.default.fileExists(atPath: lib.path) else { try Test.cancel("bunny-brain unavailable (SWIFTIUM_CORPUS)") }
        let f = try await PcbLibrary(contentsOf: lib).footprint(named: EcoApplyPlaceTests.resistor)
        let (prj, removed, part) = try await Self.unlinked(Self.einsy)
        defer { Self.remove(prj) }
        try await PcbDocument.$savesComponentRemoveAndPlace.withValue(true) {
            let project = try await ProjectSession.open(prj, store: DocumentStore())
            let editor = try await project.pcbEditor(at: try #require(project.mainPCB?.path))
            let diff = try await project.ecoDiff(), current = await editor.current, before = current.document.board
            #expect(current.document.savesComponentRemoveAndPlaceAtOpen)
            let removal = try #require(diff.changes.first { $0.kind == .componentRemoved && $0.subject == removed })
            let added = try #require(diff.changes.first { $0.kind == .componentAdded && $0.subject == part })
            var footprints = EcoFootprints()
            footprints.found[added.after.uppercased()] = (added.after, f.board)
            let plan = EcoApply.plan(EcoDiff(changes: [removal, added], parts: diff.parts, changedParts: diff.changedParts), current.document, footprints: footprints)
            #expect(plan.lines.allSatisfy { $0.reason == nil }, "\(plan.lines.map { $0.reason ?? "" })")
            #expect(plan.delta.removedComponents.count == 1 && plan.delta.addedComponents.count == 1)
            _ = try await editor.apply([.delta(plan.delta)], base: current.token, label: "Update PCB")
            try await editor.save()
            await project.close()

            let reopened = try await ProjectSession.open(prj, store: DocumentStore())
            let b = try await reopened.pcb(at: try #require(reopened.mainPCB?.path)).current.document.board
            #expect(b.components.count == before.components.count)
            #expect(EcoApplyPlaceTests.component(b, removed) == nil && EcoApplyPlaceTests.component(b, part) != nil)
            let after = try await reopened.ecoDiff().changes
            #expect(!after.contains { ($0.kind == .componentRemoved && $0.subject == removed) || ($0.kind == .componentAdded && $0.subject == part) })
            await reopened.close()
        }
    }
}
