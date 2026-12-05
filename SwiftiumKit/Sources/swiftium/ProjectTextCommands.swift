import Foundation
import SwiftiumModel
import SwiftiumSession

func projectFind(_ args: ArraySlice<String>) async throws { try await projectTextCommand(args, action: "find") }
func projectReplace(_ args: ArraySlice<String>) async throws { try await projectTextCommand(args, action: "replace") }
func projectParams(_ args: ArraySlice<String>) async throws {
    guard let action = args.first, ["list", "set", "add", "remove"].contains(action) else {
        throw CommandError.invalidArgument("Use params list|set|add|remove FILE")
    }
    try await projectTextCommand(args.dropFirst(), action: action)
}

private func projectTextCommand(_ args: ArraySlice<String>, action: String) async throws {
    let searching = action == "find" || action == "replace"
    let a = parse(args, options: searching ? ["--text", "--with", "--sheet", "--kinds"] : ["--name", "--value", "--parts", "--sheet"],
                  flags: searching ? ["--match-case", "--whole-word", "--preview", "--save"] : ["--preview", "--save"])
    guard !(a.flags.contains("--preview") && a.flags.contains("--save")) else { throw CommandError.invalidArgument("A preview cannot be saved") }
    if let sheet = a.options["--sheet"], !sheet.hasPrefix("/") { throw CommandError.invalidArgument("--sheet requires an absolute path") }
    if action == "find" || action == "list", !a.flags.isDisjoint(with: ["--preview", "--save"]) {
        throw CommandError.invalidArgument("Read-only queries do not take --preview or --save")
    }
    let store = DocumentStore()
    let project = a.file.pathExtension.lowercased() == "schdoc" ? try await ProjectSession.open(document: a.file, store: store) : try await ProjectSession.open(a.file, store: store)
    var leases: [String: ControlLease] = [:]
    do {
        let plan: ProjectTextPlan
        if searching {
            guard let text = a.options["--text"] else { throw CommandError.invalidArgument("Use --text TEXT") }
            var options = ProjectFindOptions(text: text)
            options.matchCase = a.flags.contains("--match-case"); options.wholeWord = a.flags.contains("--whole-word")
            options.sheet = a.options["--sheet"]
            if let kinds = a.options["--kinds"] {
                options.kinds = []
                for name in kinds.split(separator: ",", omittingEmptySubsequences: false) {
                    guard let kind = ProjectTextKind(rawValue: name.trimmingCharacters(in: .whitespaces)) else { throw CommandError.invalidArgument("Unknown text kind: \(name)") }
                    options.kinds.insert(kind)
                }
            }
            if action == "find" {
                let matches = try await project.find(options)
                await project.close()
                if a.json { print(try jsonLine(matches)) }
                else { for match in matches { print("\(match.path): \(match.kind.rawValue): \(match.value) (\(match.occurrences))") } }
                return
            }
            guard let replacement = a.options["--with"] else { throw CommandError.invalidArgument("Use --with TEXT") }
            plan = try await project.replacementPlan(options, with: replacement)
        } else {
            let table = try await project.parameterTable()
            var parts = table.parts
            if let sheet = a.options["--sheet"] {
                guard project.sheets.contains(where: { DocumentStore.locator($0.path) == DocumentStore.locator(sheet) }) else { throw CommandError.invalidArgument("The sheet is not in this project") }
                parts = parts.filter { DocumentStore.locator($0.path) == DocumentStore.locator(sheet) }
            }
            if let filter = a.options["--parts"] {
                let names = Set(filter.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) })
                let unknown = names.subtracting(parts.map(\.designator))
                guard unknown.isEmpty else { throw CommandError.invalidArgument("Unknown part designators: " + unknown.sorted().joined(separator: ", ")) }
                parts = parts.filter { names.contains($0.designator) }
            }
            if action == "list" {
                await project.close()
                if a.json { print(try jsonLine(parts)) }
                else { for part in parts { print("\(part.path): \(part.designator): " + part.parameters.keys.sorted().map { "\($0)=\(part.parameters[$0]!)" }.joined(separator: ", ")) } }
                return
            }
            guard let name = a.options["--name"], let operation = PartParameterEdit.Action(rawValue: action) else { throw CommandError.invalidArgument("Use --name NAME") }
            guard action == "remove" || a.options["--value"] != nil else { throw CommandError.invalidArgument("Use --value VALUE") }
            plan = try await project.parameterPlan([PartParameterEdit(operation, parts: parts, name: name, value: a.options["--value"] ?? "")], in: table)
        }
        if a.flags.contains("--save") {
            for path in plan.paths { leases[path] = try await project.sheetEditor(at: path).acquireControl(client: "swiftium project text") }
            _ = try await project.apply(plan, as: leases)
            try await project.saveTextPlan(plan, as: leases)
            for path in leases.keys.sorted() { try await project.sheetEditor(at: path).releaseControl(leases[path]!) }
            leases.removeAll()
        }
        await project.close()
        if a.json { print(try jsonLine(plan.changes)) }
        else {
            for change in plan.changes { print("\(change.path): \(change.name): \(change.before ?? "<missing>") -> \(change.after ?? "<removed>")") }
            print(a.flags.contains("--save") ? "Saved" : "Preview (--save writes the sheets)")
        }
    } catch {
        for path in leases.keys.sorted() { if let editor = try? await project.sheetEditor(at: path) { try? await editor.releaseControl(leases[path]!) } }
        await project.close()
        throw error
    }
}
