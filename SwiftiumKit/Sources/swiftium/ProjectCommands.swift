import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession

func projectEdit(_ arguments: ArraySlice<String>) async throws {
    if arguments.first == "close" {
        let a = parse(arguments.dropFirst())
        let session = try await ProjectSession.open(a.file)
        await session.close()
        if a.json { print(try jsonLine(["closed": await session.isClosed])) }
        return
    }
    if arguments.first == "erc" { try await projectERC(arguments.dropFirst()); return }
    if arguments.first == "param" { try await projectParameters(arguments.dropFirst()); return }
    var rest = Array(arguments), cleaned: [String] = [], parameters: [ProjectParameter] = []
    while !rest.isEmpty {
        let value = rest.removeFirst()
        if value == "--param" {
            guard !rest.isEmpty else { throw CommandError.invalidArgument("Use --param NAME=VALUE") }
            let pair = rest.removeFirst().split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { throw CommandError.invalidArgument("Use --param NAME=VALUE") }
            parameters.append(.init(name: String(pair[0]), value: String(pair[1])))
        } else { cleaned.append(value) }
    }
    let a = parse(cleaned[...], options: ["--action", "--path", "--section"])
    guard parameters.isEmpty || a.options["--action"] == "create" else { throw CommandError.invalidArgument("--param is only valid for project creation") }
    let document: ProjectDocument
    switch a.options["--action"] ?? "list" {
    case "create": document = try await ProjectFile.create(at: a.file, parameters: parameters.isEmpty ? ProjectParameter.defaults : parameters)
    case "add":
        guard let path = a.options["--path"] else { fail("Use --path <existing file>") }
        document = try await ProjectFile.add(URL(filePath: path), to: a.file, document: checkedProject(a.file))
    case "remove":
        guard let section = a.options["--section"] else { fail("Use --section DocumentN") }
        document = try await ProjectFile.remove(section: section, from: a.file, document: checkedProject(a.file))
    case "list": document = try await checkedProject(a.file)
    default: fail("Use --action create|add|remove|list")
    }
    let result = ProjectResolution(file: a.file.path, documents: document.resolveDocuments(relativeTo: a.file.deletingLastPathComponent()), problems: document.problems)
    if a.json { print(try jsonLine(result)) } else { for ref in result.documents { print("\(ref.section)\t\(ref.path)") } }
}

/// project param list|set|remove FILE [--name NAME] [--value VALUE]
private func projectParameters(_ arguments: ArraySlice<String>) async throws {
    guard let action = arguments.first, ["list", "set", "remove"].contains(action) else { fail("Use project param list|set|remove FILE [--name NAME] [--value VALUE]") }
    let a = parse(arguments.dropFirst(), options: ["--name", "--value"])
    let document = try await checkedProject(a.file)
    var rows = document.parameterRows
    if action != "list" {
        guard let name = a.options["--name"] else { fail("Use --name NAME") }
        let edit: ProjectParameterEdit
        if action == "set" {
            guard let value = a.options["--value"] else { fail("Use --value VALUE") }
            edit = .set(name: name, value: value)
        } else { edit = .remove(name: name) }
        let editor = ProjectParameterEditingSession.openProject(at: a.file, document: document)
        let lease = try await editor.acquireControl(client: "project param")
        _ = try await editor.saveParameters(.edit(edit), base: await editor.current.token, as: lease)
        rows = await editor.current.document.parameterRows
        try await editor.releaseControl(lease)
    }
    if a.json { print(try jsonLine(rows)) } else { for row in rows { print("\(row.name)\t\(row.value)") } }
}

/// project erc list|set|matrix FILE --key TypeN --level 0...3, or --row 1...17 --column 1...17 --level N|W|E|F.
private func projectERC(_ arguments: ArraySlice<String>) async throws {
    guard let action = arguments.first, ["list", "set", "matrix"].contains(action) else { throw CommandError.invalidArgument("Use project erc list|set|matrix FILE") }
    let a = parse(arguments.dropFirst(), options: ["--key", "--level", "--row", "--column"])
    let document = try await checkedProject(a.file)
    var options = document.ercOptions
    if action == "set" {
        guard let key = a.options["--key"], let level = a.options["--level"].flatMap(Int.init), (0...3).contains(level) else { throw CommandError.invalidArgument("Use --key TypeN --level 0...3") }
        options.levels[key] = level
    } else if action == "matrix" {
        guard let row = a.options["--row"].flatMap(Int.init), let column = a.options["--column"].flatMap(Int.init),
              (1...17).contains(row), (1...17).contains(column), let value = a.options["--level"], value.count == 1,
              let letter = value.first, "NWEF".contains(letter), options.matrix.count == 17, options.matrix[row - 1].count == 17 else {
            throw CommandError.invalidArgument("Use --row 1...17 --column 1...17 --level N|W|E|F")
        }
        guard options.setConnectionLevel(letter, row: row - 1, column: column - 1) else { throw CommandError.invalidArgument("Invalid ERC connection matrix") }
    }
    if action != "list" {
        let editor = ProjectParameterEditingSession.openProject(at: a.file, document: document)
        _ = try await editor.saveParameters(.edit(.erc(options)), base: await editor.current.token)
    }
    if a.json { print(try jsonLine(options)) } else {
        for rule in ProjectERCOptions.violations { print("\(rule.key)\t\(options.level(for: rule.name))\t\(rule.name)") }
        for key in options.levels.keys.sorted() where !ProjectERCOptions.violations.contains(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame }) {
            print("\(key)\t\(options.levels[key]!)")
        }
        for (i, row) in options.matrix.enumerated() { print("L\(i + 1)\t\(row)") }
    }
}
