import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// eco-place E3 P3 (eco-sync-plan "P3"): the ECO apply places a part the board lacks and changes a footprint in place, from the
/// project PcbLib (bunny-brain, `bunny_brain_D.PcbLib`), on a corpus copy. The board side is mutated through the producers and the
/// planner's own delta fields, saved, then the schematic compare reverses it.
@Suite(.serialized) struct EcoApplyPlaceTests {
    static let project = "bunny-brain/design/bunny_brain_D.PrjPcb"
    /// the 0402 resistor and the footprint it changes to.
    static let resistor = "R0402_0.40MM_HD", nx08b = "R0603_0.55MM_HD"

    /// Pad designator to net name of component `slot`'s pads.
    static func padNets(_ b: Board, _ slot: UInt32) -> [String: String] {
        var out: [String: String] = [:]
        for id in b.pads.ids {
            let p = b.pads[id]!
            guard p.header.component?.slot == slot else { continue }
            out[p.designator] = p.header.net.flatMap { b.nets[$0]?.name } ?? ""
        }
        return out
    }
    static func component(_ b: Board, _ designator: String) -> ComponentID? { b.components.ids.first { b.components[$0]!.designator == designator } }
    static func key(_ c: EcoChange) -> String { "\(c.kind.rawValue) \(c.subject)" }

    @Test func bunnyAddedAndChangedFootprintsApply() async throws {
        let prj = try EcoApplyTests.copy(Self.project)
        defer { try? FileManager.default.removeItem(at: prj.deletingLastPathComponent().deletingLastPathComponent()) }
        let lib = prj.deletingLastPathComponent().appending(path: "bunny_brain_D.PcbLib")
        try await PcbDocument.$savesEcoChanges.withValue(true) {
            try await PcbDocument.$savesEcoPlacements.withValue(true) {
                // 1. The board side: the resistor changed to R0603, one capacitor unlinked (designator, SOURCEDESIGNATOR and
                // link to an unused value of the same length, its designator text along; out of the top side class), saved in place.
                let original: (capacitor: String, link: String, nets: [String: String], resistor: String, resistorNets: [String: String])
                do {
                    let project = try await ProjectSession.open(prj, store: DocumentStore())
                    let editor = try await project.pcbEditor(at: try #require(project.mainPCB?.path))
                    let current = await editor.current, b = current.document.board
                    let rid = try #require(b.components.ids.first { b.components[$0]!.pattern == Self.resistor })
                    let texts = b.designatorTexts()
                    let caps = b.components.ids.filter { b.components[$0]!.pattern == "C0402_0.55MM_HD" && texts[$0.slot] != nil }
                        .sorted { CompiledProject.natural(b.components[$0]!.designator, b.components[$1]!.designator) }
                    let cid = try #require(caps.first { !Self.padNets(b, $0.slot).values.contains("") })
                    var c = b.components[cid]!
                    original = (c.designator, c.sourceUniqueID, Self.padNets(b, cid.slot), b.components[rid]!.designator, Self.padNets(b, rid.slot))
                    let f = try await PcbLibrary(contentsOf: lib).footprint(named: Self.nx08b)
                    var delta = try PcbFootprintPlacement.changed(rid, to: f.board, name: f.name, in: current.document)
                    c.designator = "X" + c.designator.dropFirst(); c.sourceDesignator = c.designator
                    c.sourceUniqueID = String(c.sourceUniqueID.dropLast()) + (c.sourceUniqueID.last == "Z" ? "Y" : "Z")
                    delta.changedComponents[cid.slot] = c
                    let textSlot = try #require((0..<b.texts.slotCount).first { b.texts.isLive($0) && b.texts.columns.isDesignator[$0] && b.texts.header.component[$0] == cid.slot })
                    guard case var .text(text)? = BoardDelta.row(PrimitiveRef(.texts, UInt32(textSlot)), in: b) else { Issue.record("no designator text"); return }
                    text.text = c.designator
                    delta.changed[PrimitiveRef(.texts, UInt32(textSlot))] = .text(text)
                    var classes = b.classes
                    if let k = classes.componentClasses.firstIndex(where: { $0.name == EcoApply.topSideClass }) { classes.componentClasses[k].members.removeAll { $0 == original.capacitor } }
                    delta.classes = classes
                    _ = try await editor.apply([.delta(delta)], base: current.token, label: "Mutate")
                    try await editor.save()
                    await project.close()
                }
                // 2. Gate off: both placement lines are problems with the sentence.
                try await PcbDocument.$savesEcoPlacements.withValue(false) {
                    let project = try await ProjectSession.open(prj, store: DocumentStore())
                    let plan = try await project.ecoEvaluate()
                    for subject in [original.capacitor, original.resistor] {
                        let placement: Set<EcoChange.Kind> = [.componentAdded, .footprintChanged]
                        let line = try #require(plan.lines.first { placement.contains($0.kind) && $0.subject == subject })
                        #expect(line.reason == PcbDocument.ecoPlacementRefusal, "\(Self.key(line))")
                    }
                    #expect(plan.delta.addedComponents.isEmpty)
                    await project.close()
                }
                // 3. Evaluate, apply, save, reopen, compare again.
                let project = try await ProjectSession.open(prj, store: DocumentStore())
                let path = try #require(project.mainPCB?.path)
                let editor = try await project.pcbEditor(at: path)
                let before = await editor.current.document.board
                _ = try await project.ecoDiff()
                #if DEBUG
                for id in [project.compileDocument, before.document] { WorkCount.track(id) }
                #endif
                let clock = ContinuousClock(), start = clock.now
                let plan = try await project.ecoEvaluate()
                let elapsed = start.duration(to: clock.now)
                #if DEBUG
                PerfBaseline.check("eco-apply-place", .background, elapsed,
                                   PerfBaseline.work(project.compileDocument).merging(PerfBaseline.work(before.document, prefix: "board.")) { $0 + $1 })
                #endif
                for line in plan.lines where line.reason != nil { print("problem: \(Self.key(line)): \(line.reason!)") }
                let added = try #require(plan.lines.first { $0.kind == .componentAdded && $0.subject == original.capacitor })
                let changed = try #require(plan.lines.first { $0.kind == .footprintChanged && $0.subject == original.resistor })
                #expect(added.reason == nil && changed.reason == nil && changed.after == Self.resistor)
                #expect(plan.delta.addedComponents.count == 1)
                // The re-plan after a commit refusal keeps the placement inputs: the placement lines stay applicable.
                let replanned = ProjectSession.replan(plan, await editor.current.document)
                let readded = try #require(replanned.lines.first { $0.kind == .componentAdded && $0.subject == original.capacitor })
                #expect(readded.reason == nil && replanned.delta.addedComponents.count == 1)
                #expect(replanned.lines.first { $0.kind == .footprintChanged && $0.subject == original.resistor }?.reason == nil)
                // A footprint no library has: a problem line.
                let missing = EcoDiff(changes: [.init(.componentAdded, "C999", after: "NO_SUCH_FOOTPRINT")])
                let refused = EcoApply.plan(missing, await editor.current.document, footprints: try await project.ecoFootprints(missing, gate: true)).lines
                #expect(refused.first?.reason == EcoDiff.notFound("NO_SUCH_FOOTPRINT"))
                _ = try await project.ecoApply(plan)
                try await editor.save()
                await project.close()

                let reopened = try await ProjectSession.open(prj, store: DocumentStore())
                let diff = try await reopened.ecoDiff()
                for line in diff.changes { print("after: \(Self.key(line)) \(line.before)>\(line.after) \(line.reason ?? "")") }
                #expect(!diff.changes.contains { [.componentAdded, .footprintChanged, .pinNet].contains($0.kind) })
                #expect(!diff.changes.contains { $0.kind == .parameter && $0.subject.hasPrefix(original.capacitor + " ") })
                let board = try #require(reopened.mainPCB?.path)
                let b = try await reopened.pcb(at: board).current.document.board
                let cid = try #require(Self.component(b, original.capacitor)), rid = try #require(Self.component(b, original.resistor))
                #expect(b.components[cid]!.sourceUniqueID.uppercased() == original.link.uppercased() && b.components[cid]!.pattern == "C0402_0.55MM_HD")
                #expect(Self.padNets(b, cid.slot) == original.nets && Self.padNets(b, rid.slot) == original.resistorNets)
                #expect(b.components[rid]!.pattern == Self.resistor)
                #expect(!(b.componentParameters[cid.slot] ?? [:]).isEmpty)
                #expect(b.classes.componentClasses.first { $0.name == EcoApply.topSideClass }?.members.contains(original.capacitor) == true)
                await reopened.close()
            }
        }
    }
}
