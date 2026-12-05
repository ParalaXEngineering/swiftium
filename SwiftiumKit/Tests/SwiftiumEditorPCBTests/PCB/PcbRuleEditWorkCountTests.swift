import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorPCB

/// DF-226: without the `capability` pre-check the apply's own writer check still refuses, and a stale base reads as before.
@MainActor @Suite struct PcbRuleRefusalTests {
    @Test func refusalAndStaleBaseChangeNothing() async throws {
        let (folder, file) = try pcbProject(RuleEditorBoard.bytes)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let model = PcbConstraintsModel(path: file.path)
        model.showsRules = true
        model.start(project)
        let deadline = ContinuousClock.now + .seconds(30)
        while model.constraints == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let rule = try #require(try model.constraints?.get().index.entries.values.first { $0.rule.name == "USB_Power_Clearance" }).rule
        let ref = PcbConstraintEdit.RuleRef(rule)
        let editor = try #require(model.editor)
        let before = await editor.state()
        // A multi-edit draft whose later edit the writer refuses (no such key): nothing of it applies.
        #expect(await model.apply([.ruleEnabled(ref, false), .ruleValue(rule: ref, key: "NOSUCHKEY", value: "1mil")], label: "Edit Rule") == false)
        #expect(model.error?.isEmpty == false)
        var after = await editor.state()
        #expect(after.version == before.version && after.board.rules.rules == before.board.rules.rules)
        #expect(after.undoCount == before.undoCount && after.dirty == before.dirty)
        // A real edit moves the version; an edit on the old one reads as the former capability text.
        #expect(await model.apply([.ruleEnabled(ref, false)], label: "Edit Rule"))
        let moved = await editor.state()
        #expect(await model.run { _ = try await $0.apply([PcbEdit.constraints([.ruleEnabled(ref, true)])], base: before.version, label: "Edit Rule") } == false)
        #expect(model.error == PcbConstraintsModel.staleBase)
        after = await editor.state()
        #expect(after.version == moved.version && after.undoCount == moved.undoCount)
        model.cancel()
        await project.close()
    }
}

#if DEBUG
/// DF-226: the rule editor's OK is one writer run (`PcbEdit.constraints` encodes and verifies once; no `capability` first),
/// checked against the `pcb-rule-edit` entry of `tools/perf-baseline.json` as `commit.<kind>`.
@MainActor @Suite struct PcbRuleEditWorkCountTests {
    @Test func ruleOkWork() async throws {
        let (folder, file) = try pcbProject(RuleEditorBoard.bytes)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let model = PcbConstraintsModel(path: file.path)
        model.showsRules = true
        model.start(project)
        let deadline = ContinuousClock.now + .seconds(30)
        while model.constraints == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let saved = try #require(try model.constraints?.get().index.entries.values.first { $0.rule.name == "USB_Power_Clearance" }).rule
        let document = try #require(model.board).document
        var draft = RuleDraft(saved)
        draft.enabled = false
        // The open-time background index build counts as work; under load it can still run after the reset below (B124).
        _ = try await #require(model.editor).session.derived(DerivedKey<SpatialIndex>()) { SpatialIndex($0.board) }
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        WorkCount.reset(document)
        let start = ContinuousClock.now
        #expect(await model.commit(draft))
        let elapsed = ContinuousClock.now - start
        PerfBaseline.check("pcb-rule-edit", .interactive, elapsed, PerfBaseline.work(document, prefix: "commit."))
        model.cancel()
        await project.close()
    }
}
#endif
