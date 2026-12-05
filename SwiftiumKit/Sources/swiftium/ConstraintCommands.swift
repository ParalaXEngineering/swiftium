import Foundation
import SwiftiumSession
import SwiftiumModel

func constraints(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--filter"], flags: ["--by-rule", "--overridden-only"])
    let project = try await ProjectSession.open(document: a.file)
    var view: PcbConstraintView
    do { view = try await project.constraints(at: a.file.path) }
    catch { await project.close(); throw error }
    await project.close()
    let filter = a.options["--filter"] ?? ""
    view.rows = view.rows(matching: filter, overriddenOnly: a.flags.contains("--overridden-only"))
    if a.flags.contains("--by-rule") {
        var groups = view.byRule
        if !filter.isEmpty {
            for i in groups.indices {
                groups[i].rules = groups[i].rules.filter { entry in
                    entry.rule.name.localizedCaseInsensitiveContains(filter)
                        || entry.appliesTo.contains { ($0.name ?? $0.text).localizedCaseInsensitiveContains(filter) }
                }
            }
            groups.removeAll { $0.rules.isEmpty }
        }
        if a.json { return print(try jsonLine(groups)) }
        for group in groups {
            print("\(group.category.rawValue) / \(group.kind)")
            for entry in group.rules {
                let rule = entry.rule
                let scopes = entry.appliesTo.map { "\($0.kind.rawValue): \($0.name ?? $0.text)" }.joined(separator: " / ")
                print("  \(rule.priority.map(String.init) ?? "—")\t\(rule.name)\t\(rule.enabled ? "on" : "off")\t\(scopes)\t\(entry.definedIn)\tobjects: \(entry.objectCount.map(String.init) ?? "—")")
                print("    \(rule.summary.isEmpty ? "—" : rule.summary)")
                if !entry.maskedFor.isEmpty { print("    masked for: " + entry.maskedFor.map(\.name).joined(separator: ", ")) }
            }
        }
        return
    }
    if a.json { return print(try jsonLine(view)) }
    func source(_ source: PcbConstraintView.Source) -> String {
        switch source {
        case .definedHere: "defined here"
        case .overrides: "overrides"
        case .inherited(let row): "inherited from \(row.name)"
        }
    }
    func tree(_ row: PcbConstraintView.Row, depth: Int) {
        let indent = String(repeating: "  ", count: depth)
        print(indent + row.name + (row.alsoIn.isEmpty ? "" : " (also in \(row.alsoIn.joined(separator: ", ")))") )
        for column in view.columns {
            let cell = row.cells[column.id]
            let values = column.labels.map { "\($0): \(cell?.value($0) ?? "—")" }.joined(separator: ", ")
            print("\(indent)  \(column.domain.rawValue) / \(column.kind): \(values)" + (cell.map { " [\($0.ruleName); \(source($0.source))]" } ?? ""))
        }
        for child in row.children { tree(child, depth: depth + 1) }
    }
    for row in view.rows { tree(row, depth: 0) }
    for entry in view.otherScopes { print("Other scopes: \(entry.rule.name)\t\(entry.rule.scope1)\t\(entry.rule.scope2)") }
    for issue in view.issues { print(issue) }
}
