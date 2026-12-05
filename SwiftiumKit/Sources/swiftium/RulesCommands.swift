import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession

func printRules(_ board: Board, json: Bool) throws {
    let rules = board.rules, classes = board.classes
    if json {
        struct Classes: Encodable {
            var netClasses: [PcbClasses.Class]
            var differentialPairClasses: [PcbClasses.Class]
            var componentClasses: [PcbClasses.Class]
        }
        struct Output: Encodable {
            var rules: [PcbRules.Rule]
            var issues: [String]
            var classes: Classes
            var differentialPairs: [PcbClasses.Pair]
        }
        return print(try jsonLine(Output(rules: rules.rules, issues: rules.issues + classes.issues,
            classes: Classes(netClasses: classes.netClasses, differentialPairClasses: classes.differentialPairClasses,
                             componentClasses: classes.componentClasses), differentialPairs: classes.differentialPairs)))
    }
    printRuleRows(rules)
    for (kind, rows) in [("net class", classes.netClasses), ("component class", classes.componentClasses), ("differential pair class", classes.differentialPairClasses)] {
        for row in rows { print([kind, row.name, row.builtIn ? "built-in" : "user", row.members.joined(separator: ", ")].joined(separator: "\t")) }
    }
    for pair in classes.differentialPairs { print(["differential pair", pair.name, pair.positiveNet, pair.negativeNet].joined(separator: "\t")) }
    for issue in rules.issues + classes.issues { print(issue) }
}

func printRuleRows(_ rules: PcbRules) {
    print("\(rules.rules.count) rules: " + PcbRules.Category.allCases.map { "\($0.rawValue) \(rules.count($0))" }.joined(separator: ", "))
    for rule in rules.rules {
        print([rule.category.rawValue, rule.kind, rule.priority.map(String.init) ?? "-", rule.enabled ? "on" : "off", rule.name,
               rule.scope1, rule.scope2, rule.summary].joined(separator: "\t"))
    }
}

/// `rules FILE.RUL [--json]`: the rules of an Export Rules file (no classes).
func printRuleFile(_ url: URL, json: Bool) throws {
    let rules = try RuleFile.read(url).rules
    if json {
        struct Output: Encodable { var rules: [PcbRules.Rule]; var issues: [String] }
        return print(try jsonLine(Output(rules: rules.rules, issues: rules.issues)))
    }
    printRuleRows(rules)
    for issue in rules.issues { print(issue) }
}

/// `rules export FILE --output NEW.RUL [--json]`.
func ruleExport(_ arguments: ArraySlice<String>) async throws {
    let a = try editArguments(arguments, usage: "rules export <PcbDoc> --output <new.RUL> [--json]", options: [])
    let file = try await RuleFile.export(fromPcbDoc: a.file), output = try a.required("--output")
    try await RuleFile.write(file, to: URL(filePath: output))
    struct Output: Encodable { var saved: String; var rules: Int }
    print(a.json ? try jsonLine(Output(saved: output, rules: file.records.count)) : "saved \(output)")
}

/// `rules merge A.RUL [B.RUL ...] [--board PcbDoc] [--output NEW.RUL] [--json]`: sources in argument order, first wins.
func ruleMerge(_ arguments: ArraySlice<String>) async throws {
    let files = arguments.prefix { !$0.hasPrefix("--") }
    let use = "rules merge <a.RUL> [<b.RUL> ...] [--board <PcbDoc>] [--output <new.RUL>] [--json]"
    guard !files.isEmpty else { throw CommandError.invalidArgument("Use \(use)") }
    let a = try editArguments(arguments.dropFirst(files.count), usage: use, options: ["--board"], fileRequired: false)
    let merge = try RuleMerge(files.map { path in
        let url = URL(filePath: path)
        return RuleMerge.Source(name: url.lastPathComponent, file: try RuleFile.read(url))
    })
    var missing: [RuleMerge.ClassName]?
    if let board = a.one("--board") { missing = merge.missingClasses(on: try await binaryBoard(URL(filePath: board))) }
    if let output = a.one("--output") { try await RuleFile.write(merge.merged, to: URL(filePath: output)) }
    if a.json {
        struct Row: Encodable { var source: String, kind: String, name: String, status: String; var priority: Int? }
        struct Output: Encodable {
            var rows: [Row]; var requiredClasses: [RuleMerge.ClassName]; var missingClasses: [RuleMerge.ClassName]?; var saved: String?
        }
        return print(try jsonLine(Output(rows: merge.rows.map { row in
            var priority: Int?
            if case .used(let p) = row.status { priority = p }
            return Row(source: row.source, kind: row.rule.kind, name: row.rule.name, status: row.status.description, priority: priority)
        }, requiredClasses: merge.requiredClasses, missingClasses: missing, saved: a.one("--output"))))
    }
    for row in merge.rows { print([row.source, row.rule.kind, row.rule.name, row.status.description].joined(separator: "\t")) }
    for name in merge.requiredClasses { print("required class \(name.kind.rawValue) \(name.name)") }
    for name in missing ?? [] { print("missing class \(name.kind.rawValue) \(name.name)") }
    if let output = a.one("--output") { print("saved \(output)") }
}

/// `rules import FILE --rules A.RUL [--rules B.RUL ...] [--replace] [--output COPY]`: `RuleMerge.importEdit` as one
/// transaction under a lease (what `PcbEditingSession.importRules` applies).
func ruleImport(_ arguments: ArraySlice<String>) async throws {
    let a = try editArguments(arguments, usage: "rules import <PcbDoc> --rules <a.RUL> [--rules <b.RUL> ...] [--replace] [--output <copy.PcbDoc>] [--json]",
                              options: [], repeating: ["--rules"], flags: ["--replace"])
    guard let paths = a.values["--rules"] else { throw CommandError.invalidArgument("Missing --rules") }
    let merge = try RuleMerge(paths.map { path in
        let url = URL(filePath: path)
        return RuleMerge.Source(name: url.lastPathComponent, file: try RuleFile.read(url))
    })
    try await editPcb(a, label: "Import Rules", command: { board in
        for name in merge.missingClasses(on: board) {
            let line = "warning: missing class \(name.kind.rawValue) \(name.name)\n"
            if a.json { FileHandle.standardError.write(Data(line.utf8)) } else { print(line, terminator: "") }
        }
        return .constraints([merge.importEdit(onto: board, replace: a.flags.contains("--replace"))])
    }, result: { await $0.board().rules })
}

/// `rules set|add|delete|priority FILE …`: one transaction under a lease, saved in place or as a copy (`--output`).
func ruleEdit(_ arguments: ArraySlice<String>) async throws {
    let command = arguments.first!
    let a = try editArguments(arguments.dropFirst(), usage: "rules \(command) FILE --name N …", options: [
        "set": ["--name", "--scope1", "--scope2", "--rename", "--comment"], "add": ["--from", "--name"],
        "delete": ["--name"], "priority": ["--name", "--to"]][command]!,
        repeating: command == "set" ? ["--key", "--matrix"] : [], flags: command == "set" ? ["--enable", "--disable"] : [])
    try await editPcb(a, label: "Rules \(command)", edits: { board in
        func rule(_ option: String) throws -> PcbConstraintEdit.RuleRef {
            let name = try a.required(option), rules = board.rules.rules
            guard let rule = rules.first(where: { $0.name == name }) ?? rules.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw CommandError.invalidArgument("No rule named \(name)")
            }
            return .init(rule)
        }
        switch command {
        case "add": return [.ruleDuplicate(from: try rule("--from"), name: try a.required("--name"))]
        case "delete": return [.ruleDelete(try rule("--name"))]
        case "priority":
            guard let to = Int(try a.required("--to")), to > 0 else { throw CommandError.invalidArgument("--to must be a positive priority") }
            return [.rulePriority(try rule("--name"), to: to)]
        default:
            let ref = try rule("--name")
            guard !(a.flags.contains("--enable") && a.flags.contains("--disable")) else { throw CommandError.invalidArgument("Choose --enable or --disable") }
            var edits: [PcbConstraintEdit] = try (a.values["--key"] ?? []).map { pair in
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, !parts[0].isEmpty else { throw CommandError.invalidArgument("Use --key KEY=VALUE") }
                return .ruleValue(rule: ref, key: String(parts[0]), value: String(parts[1]))
            }
            // `--matrix Track-Via=8mil`: one saved OBJECTCLEARANCES cell (object words as saved, that order).
            edits += try (a.values["--matrix"] ?? []).map { pair in
                let parts = pair.split(separator: "=", maxSplits: 1), cell = parts.first?.split(separator: "-") ?? []
                guard parts.count == 2, cell.count == 2 else { throw CommandError.invalidArgument("Use --matrix A-B=VALUE, such as Track-Via=8mil") }
                return .ruleClearance(rule: ref, first: String(cell[0]), second: String(cell[1]), value: String(parts[1]))
            }
            if a.flags.contains("--enable") || a.flags.contains("--disable") { edits.append(.ruleEnabled(ref, a.flags.contains("--enable"))) }
            if a.one("--scope1") != nil || a.one("--scope2") != nil { edits.append(.ruleScopes(ref, scope1: a.one("--scope1"), scope2: a.one("--scope2"))) }
            if let comment = a.one("--comment") { edits.append(.ruleComment(ref, comment)) }
            // The rename last: every earlier reference names the rule as it was.
            if let name = a.one("--rename") { edits.append(.ruleName(ref, name)) }
            return edits
        }
    }, result: { await $0.board().rules })
}

/// `rules schema [KIND] [--json]`: every kind with its field counts, or one kind's fields in dialog order.
func printRuleSchema(_ arguments: ArraySlice<String>) throws {
    let json = arguments.contains("--json"), names = arguments.filter { $0 != "--json" }
    guard names.count <= 1 else { throw CommandError.invalidArgument("Use rules schema [KIND] [--json]") }
    if let name = names.first {
        guard let kind = PcbRuleSchema.kind(name) else { throw CommandError.invalidArgument("No documented rule kind \(name)") }
        if json { return print(try jsonLine(kind)) }
        print([kind.kind, kind.title, kind.category.rawValue, kind.arity?.rawValue ?? "-", kind.documentation].joined(separator: "\t"))
        for field in kind.fields {
            print([field.label, field.control.rawValue, field.keys.isEmpty ? "-" : field.keys.joined(separator: ", "), field.confidence.rawValue,
                   field.editable ? "editable" : "read-only", field.choices.map(\.value).joined(separator: ", ")].joined(separator: "\t"))
        }
        return
    }
    if json { return print(try jsonLine(PcbRuleSchema.kinds)) }
    for kind in PcbRuleSchema.kinds {
        print([kind.kind, kind.title, kind.category.rawValue, kind.storageOnly ? "storage-only" : "\(kind.fields.count) fields",
               "\(kind.fields.count(where: \.editable)) editable"].joined(separator: "\t"))
    }
}

struct EditArguments {
    var file: URL
    var values: [String: [String]] = [:]
    var flags: Set<String> = []
    var json = false
    func one(_ option: String) -> String? { values[option]?.last }
    func required(_ option: String) throws -> String {
        guard let value = one(option) else { throw CommandError.invalidArgument("Missing \(option)") }
        return value
    }
}

/// FILE then options (each once, except `repeating`), `flags`, `--output PATH` and `--json`. Values may start with `-` (a
/// negative number) but not `--`.
func editArguments(_ arguments: ArraySlice<String>, usage: String, options: Set<String>, repeating: Set<String> = [],
                   flags: Set<String> = [], fileRequired: Bool = true) throws -> EditArguments {
    var rest = Array(arguments), result = EditArguments(file: URL(filePath: "/"))
    if fileRequired {
        guard let file = rest.first, !file.hasPrefix("--") else { throw CommandError.invalidArgument("Use \(usage)") }
        result.file = URL(filePath: rest.removeFirst())
    }
    while !rest.isEmpty {
        let option = rest.removeFirst()
        if option == "--json" { result.json = true; continue }
        if option == "--no-repour" { result.flags.insert(option); continue }
        if flags.contains(option) { result.flags.insert(option); continue }
        guard options.union(repeating).union(["--output"]).contains(option), repeating.contains(option) || result.values[option] == nil,
              let value = rest.first, !value.hasPrefix("--") else { throw CommandError.invalidArgument("Unknown, duplicate or missing option \(option); use \(usage)") }
        result.values[option, default: []].append(rest.removeFirst())
    }
    return result
}

/// Applies `edits` of the current board as one transaction under a lease and saves: in place, or a new copy at `--output`
/// (the file stays as it was). Prints the saved path, or with `--json` it and `result` of the edited session.
struct SavedEdit<R: Encodable>: Encodable { var saved: String; var result: R }

func editPcb<R: Encodable & Sendable>(_ a: EditArguments, label: String, edits: (Board) throws -> [PcbConstraintEdit],
                                      result: (PcbEditingSession) async throws -> R) async throws {
    try await editPcb(a, label: label, command: { board in
        let list = try edits(board)
        guard !list.isEmpty else { throw CommandError.invalidArgument("No changes supplied") }
        return .constraints(list)
    }, result: result)
}

func editPcb<R: Encodable & Sendable>(_ a: EditArguments, label: String, command: (Board) throws -> PcbEdit,
                                      result: (PcbEditingSession) async throws -> R) async throws {
    try await editPcb(a, label: label, commands: { document, _ in [try command(document.board)] }, result: { editor, _ in try await result(editor) })
}

/// The same with `commands` of the current version (one transaction; the session is there for its derived index) and the
/// transaction's result (its change set) given to `result`; `note` is one more line printed before `saved` without `--json`
/// (the new object's id).
func editPcb<R: Encodable & Sendable>(_ a: EditArguments, label: String, commands: (PcbDocument, PcbEditingSession) async throws -> [PcbEdit],
                                      result: (PcbEditingSession, TransactionResult) async throws -> R, note: (PcbEditingSession, TransactionResult) async -> String? = { _, _ in nil }) async throws {
    let project = try await ProjectSession.open(document: a.file)
    do {
        let editor = try await project.pcbEditor(at: a.file.path)
        let lease = try await editor.acquireControl(client: "swiftium \(label.lowercased())")
        let saved = a.one("--output") ?? a.file.path
        let applied: TransactionResult
        do {
            let current = await editor.current
            let edits = try await commands(current.document, editor)
            applied = try await editor.apply(edits, base: current.token, label: label, as: lease)
            // Pour R2c: Altium's "Repour polygons after modification" (default on): the pours the edit left stale, unless --no-repour.
            // Never fatal: a repour the writer cannot save (or any other failure) leaves the edit saved unpoured, as before R2c.
            if !a.flags.contains("--no-repour") {
                let stale = await editor.needsRepour()
                do { if !stale.isEmpty { _ = try await editor.repourSettling(stale, as: lease) } }
                catch { FileHandle.standardError.write(Data("Repour skipped, saved without it: \(error)\n".utf8)) }
            }
            if let output = a.one("--output") { try await editor.save(to: URL(filePath: output), as: lease) } else { try await editor.save(as: lease) }
            try await editor.releaseControl(lease)
        } catch { try? await editor.releaseControl(lease); throw error }
        if a.json { print(try jsonLine(SavedEdit(saved: saved, result: try await result(editor, applied)))) } else {
            if let line = await note(editor, applied) { print(line) }
            print("saved \(saved)")
        }
        await project.close()
    } catch { await project.close(); throw error }
}
