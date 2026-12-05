import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import Synchronization

/// `drc FILE [--rule NAME] [--all] [--json] [--gpu]`: Clearance, Width, hole, placement (Height, ComponentClearance) and copper-graph design rule check of a PcbDoc: every enabled rule by priority, or
/// with `--rule` that rule alone (enabled or not). Other rule kinds report not checked.
/// Each rule keeps its worst 500 violation details (the count is always complete); `--all` keeps every detail.
/// `--gpu`: the full pass's narrow phase on Metal (`MetalNarrowPhase`; no device: the CPU, silently); equal results, the text
/// output's `checked in` line adds `(GPU)`.
func drc(_ arguments: ArraySlice<String>) async throws {
    if let verb = arguments.first, verb == "waive" || verb == "unwaive" { return try await drcWaiver(arguments.dropFirst(), waive: verb == "waive") }
    let usage = "Use drc <PcbDoc> [--rule NAME] [--all] [--json] [--gpu]"
    var rest = Array(arguments), positional: [String] = [], json = false, all = false, gpu = false, name: String?
    while !rest.isEmpty {
        let argument = rest.removeFirst()
        if argument == "--json" { json = true } else if argument == "--all" { all = true } else if argument == "--gpu" { gpu = true }
        else if argument == "--rule", name == nil, !rest.isEmpty { name = rest.removeFirst() }
        else { positional.append(argument) }
    }
    guard positional.count == 1 else { throw CommandError.invalidArgument(usage) }
    let phase = gpu ? MetalNarrowPhase.make() : nil
    PcbDrc.narrowPhase.withLock { $0 = phase }
    let (session, _) = try await load(URL(filePath: positional[0]))
    var rules: [PcbRules.Rule]?
    if let name {
        let saved = await session.current.document.board.rules.rules
        guard let rule = saved.first(where: { $0.name == name }) ?? saved.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw CommandError.invalidArgument("No rule named \(name)")
        }
        rules = [rule]
    }
    let start = ContinuousClock.now
    let report = await session.checkRules(rules, cap: all ? .max : PcbRuleCheck.violationCap,
                                         text: .init(boardName: URL(filePath: positional[0]).lastPathComponent))
    let elapsed = ContinuousClock.now - start
    let rows = report.results.map(DrcResult.init)
    if json { return print(try jsonLine(rows)) }
    for r in rows {
        let status = r.status + (r.reason.map { ": \($0)" } ?? "")
        let tested = PcbRuleCheck.unary(r.kind) ? "\(r.objectsTested) objects" : "\(r.pairsTested) pairs"
        print([r.kind, r.rule, status].joined(separator: "\t") + (r.status == "not checked" ? "" : "\t\(tested) tested · \(r.violationCount) violations")
              + (r.waivedCount > 0 ? " · \(r.waivedCount) waived" : ""))
        for v in r.violations.prefix(all ? .max : 20) {
            print("  \(v.objects.joined(separator: " ")) on \(v.layer): \(v.message) at (\(v.xMil), \(v.yMil))mil")
        }
        let shown = all ? r.violations.count : min(20, r.violations.count)
        if r.violationCount > shown { print("  … \(r.violationCount - shown) more") }
    }
    print("checked in \(elapsed)" + (phase == nil ? "" : " (GPU)"))
}

/// One rule's result as `drc` prints it; lengths in mil, rounded to 0.001.
private struct DrcResult: Encodable {
    struct Violation: Encodable {
        var objects: [String], layer: String
        var xMil, yMil: Double
        /// Lengths in mil; AcuteAngle measures degrees instead (`measuredDegrees`, nil here and omitted), a delay rule
        /// (`Violation.delay`) picoseconds (`measuredPs`).
        var measuredMil, requiredMil: Double?
        var measuredDegrees, requiredDegrees: Double?
        var measuredPs, requiredPs: Double?
        /// `PcbRuleCheck.sentence`: "Hole 8 mil is below the 10 mil minimum".
        var message: String
        /// `Violation.closest` in mil, `[[ax, ay], [bx, by]]` (the measured length's two ends); omitted when nil.
        var closestMil: [[Double]]?
    }
    var rule: String, kind: String, status: String, reason: String?
    var pairsTested: Int, objectsTested: Int, violationCount: Int
    var violations: [Violation]
    /// The violations a saved waiver names (`Result.waived`): never in `violationCount` or `violations`.
    var waivedCount: Int
    var waived: [Violation]

    init(_ r: PcbRuleCheck.Result) {
        rule = r.rule; kind = r.kind
        switch r.status {
        case .checked: status = "checked"
        case .partial(let why): status = "partial"; reason = why
        case .notChecked(let why): status = "not checked"; reason = why
        }
        pairsTested = r.pairsTested; objectsTested = r.objectsTested; violationCount = r.violationCount
        func mil(_ ticks: Double) -> Double { (ticks / 10).rounded() / 1000 }
        let degrees = r.kind.caseInsensitiveCompare("AcuteAngle") == .orderedSame
        waivedCount = r.waivedCount
        func row(_ v: PcbRuleCheck.Violation) -> Violation {
            let length = !degrees && !v.delay
            func ps(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
            return Violation(objects: v.objects.map(\.description), layer: Board.standardLayerName(v.layer), xMil: mil(v.location.x), yMil: mil(v.location.y),
                      measuredMil: length ? mil(v.measured) : nil, requiredMil: length ? mil(v.required) : nil,
                      measuredDegrees: degrees ? v.measured : nil, requiredDegrees: degrees ? v.required : nil,
                      measuredPs: v.delay ? ps(v.measured) : nil, requiredPs: v.delay ? ps(v.required) : nil, message: PcbRuleCheck.sentence(v, kind: r.kind),
                      closestMil: v.closest.map { [[mil($0.a.x), mil($0.a.y)], [mil($0.b.x), mil($0.b.y)]] })
        }
        violations = r.violations.map(row)
        waived = r.waived.map(row)
    }
}

/// `drc waive|unwaive <PcbDoc> --rule NAME --objects ID,ID [--comment TEXT] [--author NAME] [--output PATH] [--json]`: the Mac
/// app's Waive / Unwaive of one violation (`PcbDrc.waiverEdits`) on the pass `drc` reports (`PcbRuleCheck.state`), saved under a lease
/// (`editPcb`). The violation is the reported open (waive) or waived (unwaive) one of that rule whose objects are the ids
/// `drc --json` prints (either order). `--author` defaults to the user's full name, as the app saves it.
func drcWaiver(_ arguments: ArraySlice<String>, waive: Bool) async throws {
    let verb = waive ? "waive" : "unwaive"
    let a = try editArguments(arguments, usage: "drc \(verb) <PcbDoc> --rule <name> --objects <id,id> [--comment <text>] [--author <name>] [--output <copy.PcbDoc>] [--json]",
                              options: ["--rule", "--objects", "--comment", "--author"])
    let name = try a.required("--rule"), objects = try a.required("--objects").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    struct Output: Encodable { var rule: String; var objects: [String]; var waived: Bool; var waiverRecords: Int }
    try await editPcb(a, label: waive ? "Waive" : "Unwaive", commands: { document, _ in
        // The pass `drc` reports (`DocumentSession.checkRules`: enabled rules, batch Rules To Check, the file name for special strings).
        let board = document.board, rules = board.rules.rules.filter(\.enabled)
        let state = PcbRuleCheck.state(board, scene: PCBScene(board, triangulates: false, text: .init(boardName: a.file.lastPathComponent)), rules: rules,
                                       boardOutline: document.boardOutline(), unreported: board.rulesToCheck.off(rules, online: false))
        guard let v = state.violations(rule: name, objects: objects, waived: !waive).first else {
            let named = (waive ? state.reportedViolations : state.reportedWaived).filter { $0.rule.caseInsensitiveCompare(name) == .orderedSame }
            throw CommandError.refused(reason: "No \(waive ? "open" : "waived") violation of \(name) names \(objects.joined(separator: ","))"
                                       + " (\(named.count) listed\(named.isEmpty ? "" : ", e.g. " + named.prefix(3).map { $0.objects.map(\.description).joined(separator: ",") }.joined(separator: "; ")))")
        }
        guard let edits = state.waiverEdits(v, author: a.one("--author") ?? NSFullUserName(), comment: a.one("--comment")) else {
            throw CommandError.refused(reason: "No saved waiver form names this violation's objects.")
        }
        return [.constraints(edits)]
    }, result: { editor, _ in
        Output(rule: name, objects: objects, waived: waive, waiverRecords: await editor.current.document.board.waivedViolations.count)
    })
}
