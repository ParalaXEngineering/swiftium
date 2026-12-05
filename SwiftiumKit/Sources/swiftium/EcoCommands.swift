import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// `swiftium eco <PrjPcb> [--pcb <PcbDoc>] [--apply --output <new PcbDoc>] [--json]`: the schematic-to-PCB changes
/// (eco-sync-plan E1). Text: the problem lines, then the count per kind; `--json` the full list. `--apply` (E2) applies every
/// applicable line as one transaction and saves the board as a new file at `--output`, never in place: an existing file or
/// the board itself is refused. Problem lines are reported, not errors.
func eco(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(arguments, options: ["--pcb", "--output"], flags: ["--apply"])
    let pcb = arguments.options["--pcb"].map { URL(filePath: $0).standardizedFileURL.path }
    guard arguments.flags.contains("--apply") else {
        guard arguments.options["--output"] == nil else { fail(usage) }
        let project = try await ProjectSession.open(arguments.file)
        let start = ContinuousClock.now
        let diff = try await project.ecoDiff(pcb: pcb)
        if arguments.json { return print(try jsonLine(diff)) }
        print("\(arguments.file.lastPathComponent): \(diff.changes.count) lines, \(diff.problems.count) problems (\(String(format: "%.0f", CompiledProject.ms(since: start))) ms)")
        printProblems(diff.problems)
        let counts = diff.counts
        for kind in EcoChange.Kind.allCases { if let n = counts[kind] { print("\(kind.rawValue)\(kind.isInfo ? " (info)" : ""): \(n)") } }
        return
    }
    guard let output = arguments.options["--output"].map({ URL(filePath: $0).standardizedFileURL }) else { fail(usage) }
    guard !FileManager.default.fileExists(atPath: output.path) else { throw CommandError.invalidArgument("\(output.path) exists: --output names a new file") }
    let project = try await ProjectSession.open(arguments.file)
    do {
        // The writer check on each attempt: the report lists every refusal and the apply never re-plans.
        let plan = try await project.ecoEvaluate(pcb: pcb, writerCheck: true)
        guard URL(filePath: plan.pcb).standardizedFileURL.path != output.path else { throw CommandError.invalidArgument("--output is the board itself: ECO never saves in place") }
        if !plan.delta.isEmpty {
            let editor = try await project.pcbEditor(at: plan.pcb)
            let lease = try await editor.acquireControl(client: "swiftium eco")
            do {
                _ = try await project.ecoApply(plan, as: lease)
                try await editor.save(to: output, as: lease)
                try await editor.releaseControl(lease)
            } catch { try? await editor.releaseControl(lease); throw error }
        }
        let applied = plan.applied
        if arguments.json {
            print(try jsonLine(EcoApplied(saved: plan.delta.isEmpty ? nil : output.path,
                                          applied: Dictionary(uniqueKeysWithValues: applied.map { ($0.key.rawValue, $0.value) }), problems: plan.problems)))
        } else {
            printProblems(plan.problems)
            for kind in EcoChange.Kind.allCases { if let n = applied[kind] { print("\(kind.rawValue) applied: \(n)") } }
            print(plan.delta.isEmpty ? "nothing to apply, nothing saved" : "saved \(output.path)")
        }
        await project.close()
    } catch { await project.close(); throw error }
}

struct EcoApplied: Encodable { var saved: String?; var applied: [String: Int]; var problems: [EcoChange] }

private func printProblems(_ problems: [EcoChange]) {
    for c in problems {
        print("\(c.kind.rawValue) \(c.subject)" + (c.before.isEmpty && c.after.isEmpty ? "" : " [\(c.before) -> \(c.after)]") + ": \(c.reason ?? "")")
    }
}
