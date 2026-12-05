import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorPCB

/// B1794: the Constraint Manager's Add creates a rule of any `PcbNewRule` kind from Altium's default record, one undo step
/// each, at the lowest priority of its kind; the saved board rereads with every new rule and the full rule check runs.
@MainActor @Suite struct PcbNewRuleTests {
    static func board() throws -> [UInt8] {
        func layer(_ row: Int, _ name: String, _ id: UInt32, _ kind: PcbLayerStack.Kind, _ ticks: Int64) -> PcbLayerStack.Layer {
            .init(row: row, name: name, layerID: id, kind: kind, material: kind.isCopper ? nil : "FR-4", thicknessTicks: ticks,
                  dielectricConstant: kind.isCopper ? nil : 4.5, componentPlacement: nil, copperOrientation: nil, raw: [])
        }
        let stack = PcbLayerStack(source: "LAYER_V8_", layers: [layer(0, "Top Layer", 0x0100_0001, .signal, 14_000), layer(1, "Core", 0x0104_0001, .core, 600_000),
                                                               layer(2, "Bottom Layer", 0x0100_FFFF, .signal, 14_000)], drillPairs: [], raw: [], issues: [])
        return [UInt8](try PcbDocument.newBoard(x: 0, y: 0, width: 1_000_000, height: 500_000, stack: stack))
    }

    @Test func everyKindIsCreatedSavedAndReread() async throws {
        let (folder, file) = try pcbProject(Self.board())
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let model = PcbConstraintsModel(path: file.path)
        model.showsRules = true
        model.start(project)
        let deadline = ContinuousClock.now + .seconds(30)
        while model.constraints == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let editor = try #require(model.editor)
        let before = try #require(model.board).rules.rules
        let kinds = PcbNewRule.defaults.keys.sorted()
        for kind in kinds {
            let undo = await editor.state().undoCount, had = model.count(kind)
            let id = await model.create(kind)
            #expect(id != nil, "\(kind): \(model.error ?? "")")
            #expect(await editor.state().undoCount == undo + 1, "\(kind)")
            let rule = try #require(model.board?.rules.rules.first { $0.id == id }, "\(kind)")
            #expect(rule.kind == kind && rule.priority == had + 1 && rule.enabled, "\(kind)")
            #expect(rule.name == PcbNewRule.name(kind, taken: before.map(\.name)), "\(kind)")
        }
        // Altium's naming: the generated board's Clearance makes the new one Clearance_1, at priority 2.
        #expect(model.board?.rules.rules.contains { $0.name == "Clearance_1" && $0.priority == 2 } == true)
        try await editor.save()
        let reread = try await PcbDocument(data: Data(contentsOf: file))
        let rules: [PcbRules.Rule] = reread.board.rules.rules
        #expect(rules.count == before.count + kinds.count)
        let ids: [String] = rules.compactMap { r in r.native.first { $0.key == "UNIQUEID" }?.value }
        let uid8 = ids.allSatisfy { id in id.count == 8 && id.unicodeScalars.allSatisfy { (65...90).contains($0.value) } }
        #expect(Set(ids).count == rules.count && uid8)
        for kind in kinds {
            let defaults = try #require(PcbNewRule.defaults[kind])
            let mine: [PcbRules.Rule] = rules.filter { $0.kind == kind }
            let rule = try #require(mine.max { ($0.priority ?? 0) < ($1.priority ?? 0) }, "\(kind)")
            #expect(rule.scope1 == defaults.scope1 && rule.scope2 == "All", "\(kind)")
            for pair in defaults.keys.split(separator: "|").prefix(3) {
                let kv: [String] = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                let saved: String? = rule.native.first { $0.key == kv[0] }?.value
                #expect(saved == kv[1], "\(kind) \(kv[0])")
            }
        }
        // Creepage: Altium's distance, both options at their defaults (no option key), and the full check measures it.
        let creepage = try #require(rules.first { $0.kind == "Creepage" })
        #expect(!creepage.native.contains { ["IGNOREINTERNALLAYERS", "APPLYTOPOLYGONPOUR"].contains($0.key) })
        let check = try #require(await model.fullCheck())
        #expect(check.state.unreported[creepage.index] == nil)
        model.cancel()
        await project.close()
    }

    /// Default columns: Add creates Altium's values, not the board generator's.
    @Test func valuesAreAltiumDefaults() {
        #expect(PcbNewRule.defaults["Clearance"]?.keys.hasPrefix("GAP=10mil|GENERICCLEARANCE=10mil") == true)
        #expect(PcbNewRule.defaults["Width"]?.keys == "MAXLIMIT=10mil|MINLIMIT=10mil|PREFEREDWIDTH=10mil")
        #expect(PcbNewRule.defaults["HoleSize"]?.keys.contains("MAXLIMIT=100mil|MINLIMIT=1mil") == true)
    }

    @Test func namesFollowAltium() {
        #expect(PcbNewRule.name("Creepage", taken: ["Clearance"]) == "Creepage")
        #expect(PcbNewRule.name("Creepage", taken: ["creepage", "Creepage_1"]) == "Creepage_2")
        #expect(PcbNewRule.defaults["SilkToBoardRegionClearance"] == nil)
    }
}
