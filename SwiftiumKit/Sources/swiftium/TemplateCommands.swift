import Foundation
import SwiftiumModel
import SwiftiumSession

/// template list|check <folder.PrjTpl> [--json], template starter <new.PrjTpl>, template builtin "Swiftium Default"|Empty <new.PrjTpl>, template duplicate <src.PrjTpl> <new.PrjTpl>,
/// template create <template.PrjTpl> <parent-folder> --name <Name> [--stackup <path>|none] [--board <path>|none] [--git] [--dry-run] [--json],
/// template stackup <template.PrjTpl> include <path> | exclude <path> | default <path|none> | add (--pcbdoc <file> | --starter <name> | --copy <path>) --name <Name> [--json],
/// template rules <template.PrjTpl> list [--json] | include <path> | exclude <path> | move <path> <index, 0 = first> | add (--rul <file> | --pcbdoc <file>) --name <Name> [--json],
/// template library <template.PrjTpl> list [--json] | add <file> [--mode link|copy] | remove <path> | mode <path> link|copy | local on|off,
/// template import-project <project.PrjPcb> <name> --to <parent-folder> [--content <sheet>|none]... [--dry-run] [--json],
/// template sheet-template <template.PrjTpl> generate [--company s] [--logo file] [--size A4] [--portrait] [--fields a,b] [--font system|times] [--name file] | import <file.SchDot> [--name file] | remove [path] | add <file.SchDot> | duplicate <path> | use <path> <kind,kind|none> [--exclude] | locate <path> <image name> <file>,
/// template sheets <template.PrjTpl> list [--json] | add <name> [--kind k] [--size s] [--template p] [--content file.SchDoc] [--at n] | remove <name> | move <name> <index> | rename <old> <new> | kind <name> <kind|none> | size <name> <size|none> | content <name> <file|none> | template <name> <path|none>
func templateCommand(_ arguments: ArraySlice<String>) async throws {
    let use = "Use template list|check <folder.PrjTpl> [--json], template starter <new.PrjTpl>, template builtin \"Swiftium Default\"|Empty <new.PrjTpl>, template duplicate <source.PrjTpl> <new.PrjTpl>, "
        + "template create <template.PrjTpl> <parent-folder> --name <Name> [--stackup <manifest-path>|none] [--board <manifest-path>|none] [--git] [--dry-run] [--json], "
        + "template stackup <template.PrjTpl> include <path> | exclude <path> | default <path|none> | add (--pcbdoc <file> | --starter <2-layer|4-layer|6-layer> | --copy <path>) --name <Name> [--json], "
        + "template rules <template.PrjTpl> list [--json] | include <path> | exclude <path> | move <path> <index, 0 = first> | add (--rul <file> | --pcbdoc <file>) --name <Name> [--json], "
        + "template sheets <template.PrjTpl> list [--json] | add <name> [--kind k] [--size s] [--template p] [--content file.SchDoc] [--at n] | remove <name> | move <name> <index> | rename <old> <new> | kind <name> <kind|none> | size <name> <size|none> | content <name> <file|none> | template <name> <path|none>, "
        + "template fab list [--json] | template fab add <template.PrjTpl> <fab>-<profile> --layers n [--thickness mm] [--build-up name] [--dry-run] [--json], "
        + "template library <template.PrjTpl> list [--json] | add <file> [--mode link|copy] | remove <path> | mode <path> link|copy | local on|off, "
        + "template import-project <project.PrjPcb> <name> --to <parent-folder> [--content <sheet>|none]... [--dry-run] [--json], "
        + "template sheet-template <template.PrjTpl> generate [--company s] [--logo file] [--size A4] [--portrait] [--fields a,b] [--font system|times] [--name file] | import <file.SchDot> [--name file] | remove [path] | add <file.SchDot> | duplicate <path> | use <path> <kind,kind|none> [--exclude] | locate <path> <image name> <file>"
    guard let action = arguments.first else { fail(use) }
    let rest = arguments.dropFirst()
    switch action {
    case "list":
        let a = parse(rest), template = try ProjectTemplate.load(from: a.file)
        struct Listing: Encodable {
            var name: String, revision: Int, sheetSize: String, sheets: [ProjectTemplate.Sheet], createLocalLibrary: Bool
            var counts: [String: Int], resources: [ProjectTemplate.Entry]
        }
        let entries = template.entries
        var counts = Dictionary(uniqueKeysWithValues: ProjectTemplate.Category.allCases.map { category in (category.rawValue, entries.filter { $0.category == category }.count) })
        counts["sheets"] = template.schematic.sheets.count
        if a.json {
            print(try jsonLine(Listing(name: template.name, revision: template.revision, sheetSize: template.schematic.sheetSize.rawValue, sheets: template.schematic.sheets,
                                       createLocalLibrary: template.library.createLocalLibrary, counts: counts, resources: entries)))
        } else {
            print("\(template.name)\trevision \(template.revision)\t\(template.schematic.sheetSize.rawValue)")
            for sheet in template.schematic.sheets { print("sheet\t\(sheet.name)\t\(sheet.role.rawValue)") }
            for entry in entries { print("\(entry.category.rawValue)\t\(entry.path)\t\(entry.include ? "included" : "excluded")\(entry.isDefault ? "\tdefault" : "")") }
        }
    case "check":
        let a = parse(rest), issues = await ProjectTemplate.check(folder: a.file)
        if a.json { print(try jsonLine(issues)) } else { for issue in issues { print("\(issue.severity.rawValue)\t\(issue.message)") } }
        if issues.contains(where: { $0.severity == .error }) { exit(1) }
    case "starter": try ProjectTemplate.writeStarter(to: parse(rest).file)
    case "builtin":
        guard rest.count == 2, let builtIn = ProjectTemplate.BuiltIn(rawValue: rest.first!), let destination = rest.last, !destination.hasPrefix("-") else { fail(use) }
        try await ProjectTemplate.writeBuiltIn(builtIn, to: URL(filePath: destination))
    case "duplicate":
        guard rest.count == 2, let source = rest.first, let destination = rest.last, !source.hasPrefix("-"), !destination.hasPrefix("-") else { fail(use) }
        try ProjectTemplate.duplicate(from: URL(filePath: source), to: URL(filePath: destination))
    case "create":
        guard rest.count >= 2, let source = rest.first, let parent = rest.dropFirst().first, !source.hasPrefix("-"), !parent.hasPrefix("-") else { fail(use) }
        let a = parse(rest.dropFirst(2), options: ["--name", "--stackup", "--board"], flags: ["--git", "--dry-run"], fileRequired: false)
        guard a.path == nil, let name = a.options["--name"], !a.options.values.contains(where: { $0.hasPrefix("--") }) else { fail(use) }
        let folder = URL(filePath: source), template = try ProjectTemplate.load(from: folder)
        var options = template.defaultOptions(named: name)
        options.gitInit = a.flags.contains("--git")
        if let stackup = a.options["--stackup"] { options.stackup = stackup == "none" ? nil : stackup }
        if let board = a.options["--board"] { options.board = board == "none" ? nil : board }
        // A real run lists what createProject wrote from its own manifest read; a dry run, the plan of this one.
        let result = a.flags.contains("--dry-run") ? nil : try await ProjectTemplate.createProject(from: folder, in: URL(filePath: parent), options: options)
        let project = result?.project, created = try result?.paths ?? template.plan(options, in: folder)
        struct Creation: Encodable {
            var project: String?, created: [String]
            enum CodingKeys: CodingKey { case project, created }
            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(project, forKey: .project); try container.encode(created, forKey: .created)
            }
        }
        if a.json { print(try jsonLine(Creation(project: project?.absoluteURL.standardizedFileURL.path, created: created))) } else { for path in created { print(path) } }
    case "stackup":
        guard rest.count >= 2, let source = rest.first, let edit = rest.dropFirst().first, !source.hasPrefix("-") else { fail(use) }
        let folder = URL(filePath: source), tail = rest.dropFirst(2)
        if edit == "add" {
            let a = parse(tail, options: ["--name", "--pcbdoc", "--starter", "--copy"], fileRequired: false)
            let sources: [ProjectTemplate.StackupSource] = [a.options["--pcbdoc"].map { .pcbDoc(URL(filePath: $0)) }, a.options["--starter"].map { .starter($0) },
                                                            a.options["--copy"].map { .copy($0) }].compactMap { $0 }
            guard a.path == nil, sources.count == 1, let name = a.options["--name"], !a.options.values.contains(where: { $0.hasPrefix("--") }) else { fail(use) }
            let path = try await ProjectTemplate.addStackup(sources[0], named: name, to: folder)
            print(try a.json ? jsonLine(["path": path]) : path)
            return
        }
        guard tail.count == 1, let path = tail.first, !path.hasPrefix("-") else { fail(use) }
        switch edit {
        case "include", "exclude": try ProjectTemplate.setStackupIncluded(path, edit == "include", in: folder)
        case "default": try ProjectTemplate.setDefaultStackup(path == "none" ? nil : path, in: folder)
        default: fail(use)
        }
    case "rules":
        guard rest.count >= 2, let source = rest.first, let edit = rest.dropFirst().first, !source.hasPrefix("-") else { fail(use) }
        let folder = URL(filePath: source), tail = rest.dropFirst(2)
        switch edit {
        case "list":
            let a = parse(tail, fileRequired: false)
            guard a.path == nil else { fail(use) }
            let template = try ProjectTemplate.load(from: folder)
            printRuleReport(await ProjectTemplate.readRules(template, issues: await ProjectTemplate.check(folder: folder), in: folder), json: a.json)
        case "add":
            let a = parse(tail, options: ["--name", "--rul", "--pcbdoc"], fileRequired: false)
            let sources: [ProjectTemplate.RuleSource] = [a.options["--rul"].map { .file(URL(filePath: $0)) }, a.options["--pcbdoc"].map { .pcbDoc(URL(filePath: $0)) }].compactMap { $0 }
            guard a.path == nil, sources.count == 1, let name = a.options["--name"], !a.options.values.contains(where: { $0.hasPrefix("--") }) else { fail(use) }
            let path = try await ProjectTemplate.addRuleFile(sources[0], named: name, to: folder)
            print(try a.json ? jsonLine(["path": path]) : path)
        case "include", "exclude":
            guard tail.count == 1, let path = tail.first, !path.hasPrefix("-") else { fail(use) }
            try ProjectTemplate.setRuleFileIncluded(path, edit == "include", in: folder)
        case "move":
            guard tail.count == 2, let path = tail.first, !path.hasPrefix("-"), let index = tail.last.flatMap({ Int($0) }) else { fail(use) }
            try ProjectTemplate.moveRuleFile(path, to: index, in: folder)
        default: fail(use)
        }
    case "sheets":
        guard rest.count >= 2, let source = rest.first, let edit = rest.dropFirst().first, !source.hasPrefix("-") else { fail(use) }
        let folder = URL(filePath: source), tail = Array(rest.dropFirst(2))
        func size(_ text: String) throws -> SchematicSheetSize {
            guard let size = SchematicSheetSize(rawValue: text) else { throw CommandError.invalidArgument("Unknown sheet size \(text); use \(SchematicSheetSize.allCases.map(\.rawValue).joined(separator: ", "))") }
            return size
        }
        func none(_ text: String) -> String? { text == "none" ? nil : text }
        switch (edit, tail.count) {
        case ("list", _):
            let a = parse(tail[...], fileRequired: false)
            guard a.path == nil else { fail(use) }
            let sheets = try ProjectTemplate.load(from: folder).schematic.sheets
            if a.json { print(try jsonLine(sheets)) } else {
                for sheet in sheets { print([sheet.name, sheet.role.rawValue, sheet.kind ?? "-", sheet.size?.rawValue ?? "-", sheet.template ?? "-", sheet.content ?? "-"].joined(separator: "\t")) }
            }
        case ("add", 1...):
            let a = parse(tail.dropFirst(), options: ["--kind", "--size", "--template", "--content", "--at"], fileRequired: false)
            guard a.path == nil, !tail[0].hasPrefix("-"), !a.options.values.contains(where: { $0.hasPrefix("--") }) else { fail(use) }
            let at = try a.options["--at"].map { text in
                guard let n = Int(text) else { throw CommandError.invalidArgument("--at needs a position, not \(text)") }
                return n
            }
            try await ProjectTemplate.addSheet(name: tail[0], kind: a.options["--kind"], size: a.options["--size"].map(size), template: a.options["--template"],
                                               content: a.options["--content"].map { URL(filePath: $0) }, at: at, in: folder)
        case ("remove", 1): try ProjectTemplate.removeSheet(tail[0], in: folder)
        case ("move", 2):
            guard let to = Int(tail[1]) else { fail(use) }
            let sheets = try ProjectTemplate.load(from: folder).schematic.sheets
            guard let from = sheets.firstIndex(where: { $0.name.lowercased() == tail[0].lowercased() }) else { throw CommandError.invalidArgument("Not a sheet of this template: \(tail[0])") }
            try ProjectTemplate.moveSheet(from: from, to: to, in: folder)
        case ("rename", 2): try ProjectTemplate.renameSheet(tail[0], to: tail[1], in: folder)
        case ("kind", 2): try ProjectTemplate.setSheetKind(tail[0], none(tail[1]), in: folder)
        case ("size", 2): try ProjectTemplate.setSheetSize(tail[0], try none(tail[1]).map(size), in: folder)
        case ("template", 2): try ProjectTemplate.setSheetTemplate(tail[0], none(tail[1]), in: folder)
        case ("content", 2): try ProjectTemplate.setSheetContent(tail[0], none(tail[1]).map { URL(filePath: $0) }, in: folder)
        default: fail(use)
        }
    case "vias": try viaTemplateCommand(rest)
    case "fab": try await fabTemplateCommand(rest)
    case "library": try libraryTemplateCommand(rest)
    case "import-project": try await importProjectTemplateCommand(rest)
    case "sheet-template": try await sheetTemplateTemplateCommand(rest)
    default: fail(use)
    }
}

/// template fab list [--json] | template fab add <template.PrjTpl> <fab>-<profile> --layers n [--thickness mm] [--build-up name] [--dry-run] [--json]
private func fabTemplateCommand(_ arguments: ArraySlice<String>) async throws {
    let use = "Use template fab list [--json] | template fab add <template.PrjTpl> <fab>-<profile> --layers n [--thickness mm] [--build-up name] [--dry-run] [--json]"
    switch arguments.first {
    case "list":
        let a = parse(arguments.dropFirst(), fileRequired: false)
        guard a.path == nil else { fail(use) }
        struct Stack: Encodable { var name: String, layers: Int, thickness: Double, total: Double, provenance: String }
        struct Profile: Encodable { var profile: String, display: String, via: String, values: [FabProfile.Value], stackups: [Stack] }
        let profiles = FabProfile.all.map { p in
            Profile(profile: p.tag, display: p.display, via: p.viaName, values: p.values,
                    stackups: p.stackups.map { Stack(name: $0.name, layers: $0.layers, thickness: $0.thickness, total: ($0.total * 1000).rounded() / 1000, provenance: $0.provenance.rawValue) })
        }
        if a.json { print(try jsonLine(profiles)); return }
        for p in profiles {
            print("\(p.profile)\t\(p.display)\t\(p.via)")
            print("  " + p.values.map { "\($0.key) \($0.value)\($0.provenance == .sourced ? "" : " (\($0.provenance.rawValue))")" }.joined(separator: ", "))
            for stack in p.stackups { print("  stackup\t\(stack.name)\t\(stack.layers)L \(stack.thickness) mm (total \(stack.total))\t\(stack.provenance)") }
        }
    case "add":
        let rest = arguments.dropFirst()
        guard rest.count >= 2, let source = rest.first, let tag = rest.dropFirst().first, !source.hasPrefix("-"), !tag.hasPrefix("-") else { fail(use) }
        let a = parse(rest.dropFirst(2), options: ["--layers", "--thickness", "--build-up"], flags: ["--dry-run"], fileRequired: false)
        guard a.path == nil, let layers = a.options["--layers"].flatMap({ Int($0) }) else { fail(use) }
        let thickness = try a.options["--thickness"].map { text in
            guard let value = Double(text), value.isFinite else { throw CommandError.invalidArgument("--thickness needs a number of mm, not \(text)") }
            return value
        }
        let profile = try FabProfile.named(tag, layers: layers), folder = URL(filePath: source)
        let buildUp = a.options["--build-up"]
        let items = a.flags.contains("--dry-run") ? try ProjectTemplate.fabProfilePlan(profile, layers: layers, thickness: thickness, buildUp: buildUp, in: folder)
            : try await ProjectTemplate.addFabProfile(profile, layers: layers, thickness: thickness, buildUp: buildUp, to: folder)
        if a.json { print(try jsonLine(items)) } else { for item in items { print("\(item.kind.rawValue)\t\(item.path)\t\(item.state.rawValue)") } }
    default: fail(use)
    }
}

/// `template rules list`: a tab line per file (1-based priority), the merge rows, then the class check.
private func printRuleReport(_ report: ProjectTemplate.RuleReport, json: Bool) {
    func status(_ row: RuleMerge.Row) -> String { row.status.description }
    if json {
        struct File: Encodable { var priority: Int, path: String, include: Bool, ruleCount: Int?, error: String? }
        struct Row: Encodable { var source: String, kind: String, category: String, name: String, status: String, scope1: String, summary: String }
        struct Output: Encodable {
            var files: [File], rows: [Row]?, mergeError: String?, requiredClasses: [RuleMerge.ClassName]?
            var board: String?, missingClasses: [RuleMerge.ClassName]?, boardError: String?
        }
        let output = Output(files: report.files.enumerated().map { File(priority: $0 + 1, path: $1.path, include: $1.include, ruleCount: $1.ruleCount, error: $1.error) },
                            rows: report.merge?.rows.map { Row(source: $0.source, kind: $0.rule.kind, category: $0.rule.category.rawValue, name: $0.rule.name,
                                                               status: status($0), scope1: $0.rule.scope1, summary: $0.rule.summary) },
                            mergeError: report.mergeError, requiredClasses: report.merge?.requiredClasses, board: report.board,
                            missingClasses: report.missingClasses, boardError: report.boardError)
        print((try? jsonLine(output)) ?? "{}")
        return
    }
    for (i, file) in report.files.enumerated() {
        print([String(i + 1), file.include ? "on" : "off", file.path, file.ruleCount.map { "\($0) rule\($0 == 1 ? "" : "s")" } ?? file.error ?? "-"].joined(separator: "\t"))
    }
    for row in report.merge?.rows ?? [] {
        print([row.source, row.rule.kind, row.rule.category.rawValue, row.rule.name, status(row), row.rule.scope1, row.rule.summary].joined(separator: "\t"))
    }
    if let error = report.mergeError { print("merge error: \(error)") }
    for name in report.merge?.requiredClasses ?? [] { print("required class \(name.kind.rawValue) \(name.name)") }
    if let error = report.boardError { print("class check: \(error)") } else if report.board == nil { print("class check: no default board") }
    else if report.merge == nil { print("class check: not checked, the rules are not merged") }
    for name in report.missingClasses ?? [] { print("missing class \(name.kind.rawValue) \(name.name)") }
}

/// board generate <out.PcbDoc> [--width mm --height mm | --standard rpi-hat|arduino-uno|feather] [--radius mm] [--holes <diameter-mm> --hole-inset mm]
/// [--margin mm] [--stackup <file.stackup> | --starter 2-layer|4-layer|6-layer] [--rules <file.RUL>]... [--fab <fab>-<profile> --layers n [--thickness mm] [--build-up name]]
/// [--no-templates-layer] [--json]: a new empty board (`BoardGenerator`).
func boardCommand(_ arguments: ArraySlice<String>) async throws {
    let use = "Use board generate <out.PcbDoc> [--width mm --height mm | --standard \(BoardGenerator.Standard.allCases.map(\.rawValue).joined(separator: "|"))] [--radius mm] "
        + "[--holes <diameter-mm> --hole-inset mm] [--margin mm] [--stackup <file.stackup> | --starter 2-layer|4-layer|6-layer] [--rules <file.RUL>]... "
        + "[--fab <fab>-<profile> --layers n [--thickness mm] [--build-up name]] [--no-templates-layer] [--json]"
    guard arguments.first == "generate" else { fail(use) }
    // `--rules` repeats, so it is taken out before `parse`, which keeps each option once.
    var rulePaths: [String] = [], rest: [String] = [], tail = arguments.dropFirst()
    while let argument = tail.popFirst() {
        if argument == "--rules" {
            guard let path = tail.popFirst(), !path.hasPrefix("--") else { throw CommandError.invalidArgument("--rules needs a .RUL file") }
            rulePaths.append(path)
        } else { rest.append(argument) }
    }
    let a = parse(rest[...], options: ["--width", "--height", "--standard", "--radius", "--holes", "--hole-inset", "--margin", "--stackup", "--starter",
                                       "--fab", "--layers", "--thickness", "--build-up"], flags: ["--no-templates-layer"])
    func mm(_ key: String) throws -> Double? {
        try a.options[key].map { text in
            guard let value = Double(text), value.isFinite else { throw CommandError.invalidArgument("\(key) needs a number of mm, not \(text)") }
            return value
        }
    }
    var options = BoardGenerator.Options(width: try mm("--width"), height: try mm("--height"), cornerRadius: try mm("--radius"),
                                         holeDiameter: try mm("--holes"), holeInset: try mm("--hole-inset"))
    options.rules = try rulePaths.map { try RuleFile.read(URL(filePath: $0)) }
    if let margin = try mm("--margin") { options.edgeMargin = margin }
    if let name = a.options["--standard"] {
        guard let standard = BoardGenerator.Standard(rawValue: name) else { throw CommandError.invalidArgument("Unknown standard \(name); \(use)") }
        options.standard = standard
    }
    switch (a.options["--stackup"], a.options["--starter"]) {
    case (let path?, nil): options.stackup = try StackupFile.read(URL(filePath: path))
    case (nil, let name?):
        guard let file = try StackupFile.starterProfiles().first(where: { $0.name == name })?.file else { throw CommandError.invalidArgument("Unknown starter \(name)") }
        options.stackup = file
    case (nil, nil): break
    default: throw CommandError.invalidArgument("Give --stackup or --starter, not both")
    }
    options.templatesLayer = !a.flags.contains("--no-templates-layer")
    if let tag = a.options["--fab"] {
        guard options.stackup == nil, rulePaths.isEmpty, a.options["--margin"] == nil, let layers = a.options["--layers"].flatMap({ Int($0) }) else {
            throw CommandError.invalidArgument("--fab needs --layers and sets the stackup, rules and margin itself (no --stackup, --starter, --rules or --margin)")
        }
        let profile = try FabProfile.named(tag, layers: layers)
        options.stackup = try profile.stackup(layers: layers, thickness: try mm("--thickness"), buildUp: a.options["--build-up"]).file(fab: profile.fab)
        options.rules = [try RuleFile.fab(profile)]
        options.edgeMargin = profile.rules.copperToEdge
    } else if a.options["--layers"] != nil || a.options["--thickness"] != nil || a.options["--build-up"] != nil {
        throw CommandError.invalidArgument("--layers, --thickness and --build-up go with --fab")
    }
    try await BoardGenerator.write(options, to: a.file)
    let board = try BoardGenerator.resolved(options)
    let stack = try options.stackup?.stack ?? StackupFile.starterProfiles().first { $0.name == "4-layer" }!.file.stack
    struct Output: Encodable { var file: String; var widthMM: Double; var heightMM: Double; var cornerRadiusMM: Double; var holes: Int; var copperLayers: Int }
    let output = Output(file: a.file.path, widthMM: board.width, heightMM: board.height, cornerRadiusMM: board.cornerRadius, holes: board.holes.count,
                        copperLayers: stack.copperLayerCount)
    if a.json { print(try jsonLine(output)) } else { print("\(output.file)\t\(board.width) x \(board.height) mm\t\(output.copperLayers) copper layers\t\(output.holes) holes") }
}

/// template library <template.PrjTpl> list [--json] | add <file> [--mode link|copy] | remove <path> | mode <path> link|copy | local on|off
private func libraryTemplateCommand(_ arguments: ArraySlice<String>) throws {
    let use = "Use template library <template.PrjTpl> list [--json] | add <file> [--mode link|copy] | remove <path> | mode <path> link|copy | local on|off"
    guard arguments.count >= 2, let source = arguments.first, let edit = arguments.dropFirst().first, !source.hasPrefix("-") else { fail(use) }
    let folder = URL(filePath: source), tail = Array(arguments.dropFirst(2))
    func mode(_ text: String?) throws -> ProjectTemplate.Link.Mode {
        guard let text, let mode = ProjectTemplate.Link.Mode(rawValue: text) else { throw CommandError.invalidArgument("Mode must be link or copy") }
        return mode
    }
    switch (edit, tail.count) {
    case ("list", _):
        let a = parse(tail[...], fileRequired: false)
        guard a.path == nil else { fail(use) }
        let rows = try ProjectTemplate.load(from: folder).libraryStatus(in: folder)
        if a.json { print(try jsonLine(rows)) } else { for row in rows { print([row.path, row.mode.rawValue, row.found ? "found" : "missing", row.note ?? "-"].joined(separator: "\t")) } }
    case ("add", 1...):
        let a = parse(tail.dropFirst(), options: ["--mode"], fileRequired: false)
        guard a.path == nil, !tail[0].hasPrefix("-") else { fail(use) }
        print(try ProjectTemplate.addLibraryLink(URL(filePath: tail[0]), mode: a.options["--mode"] == nil ? .copy : mode(a.options["--mode"]), in: folder))
    case ("remove", 1): try ProjectTemplate.removeLibraryLink(path: tail[0], in: folder)
    case ("mode", 2): print(try ProjectTemplate.setLibraryLinkMode(path: tail[0], mode: mode(tail[1]), in: folder))
    case ("local", 1):
        guard ["on", "off"].contains(tail[0]) else { fail(use) }
        try ProjectTemplate.setCreateLocalLibrary(tail[0] == "on", in: folder)
    default: fail(use)
    }
}

/// template import-project <project.PrjPcb> <name> --to <parent-folder> [--content <sheet>|none]... [--dry-run] [--json]
private func importProjectTemplateCommand(_ arguments: ArraySlice<String>) async throws {
    let use = "Use template import-project <project.PrjPcb> <name> --to <parent-folder> [--content <sheet>|none]... [--dry-run] [--json]"
    // `--content` repeats, so it is taken out before `parse`, which keeps each option once.
    var content: [String] = [], rest: [String] = [], tail = arguments
    while let argument = tail.popFirst() {
        if argument == "--content" {
            guard let sheet = tail.popFirst(), !sheet.hasPrefix("--") else { throw CommandError.invalidArgument("--content needs a sheet name") }
            content.append(sheet)
        } else { rest.append(argument) }
    }
    guard rest.count >= 2, let project = rest.first, let name = rest.dropFirst().first, !project.hasPrefix("-"), !name.hasPrefix("-") else { fail(use) }
    let a = parse(rest.dropFirst(2)[...], options: ["--to"], flags: ["--dry-run"], fileRequired: false)
    guard a.path == nil, let parent = a.options["--to"], !parent.hasPrefix("--") else { fail(use) }
    let plan = try ProjectTemplate.importPlan(from: URL(filePath: project))
    // No --content: the plan's defaults (lettered structure sheets); `--content none` copies no content.
    let chosen = Set(content.isEmpty ? plan.sheets.filter(\.content).map(\.name) : content.filter { $0 != "none" })
    if a.flags.contains("--dry-run") {
        if a.json {
            struct Dry: Encodable { var plan: ProjectTemplate.ImportPlan, content: [String] }
            print(try jsonLine(Dry(plan: plan, content: chosen.sorted())))
        } else {
            for sheet in plan.sheets { print(["sheet", sheet.name, sheet.kind ?? "-", sheet.size.rawValue, chosen.contains(sheet.name) ? "content" : "empty"].joined(separator: "\t")) }
            print("sheet-template\t" + (plan.sheetTemplate?.lastPathComponent ?? plan.sheetTemplateName.map { "\($0) (not found)" } ?? "none"))
            print("board\t" + (plan.board?.lastPathComponent ?? "none"))
            for job in plan.outJobs { print("outjob\t\(job.lastPathComponent)") }
            for library in plan.libraries { print("library\t\(library.path)\t\(library.url == nil ? "not found" : "found")") }
            for note in plan.notes { print("note\t\(note)") }
        }
        return
    }
    let made = try await ProjectTemplate.importProject(plan, contentSheets: chosen, name: name, to: URL(filePath: parent))
    print(try a.json ? jsonLine(["template": made.path]) : made.path)
}

/// template sheet-template <template.PrjTpl> generate [--company s] [--logo file] [--size A4] [--portrait] [--fields a,b] [--font system|times] [--name file] | import <file.SchDot> [--name file] | remove [path] | add <file.SchDot> | duplicate <path> | use <path> <kind,kind|none> [--exclude] | locate <path> <image name> <file>
private func sheetTemplateTemplateCommand(_ arguments: ArraySlice<String>) async throws {
    let use = "Use template sheet-template <template.PrjTpl> generate [--company s] [--logo file] [--size A4] [--portrait] [--fields a,b] [--font system|times] [--name file] | import <file.SchDot> [--name file] | remove [path] | add <file.SchDot> | duplicate <path> | use <path> <kind,kind|none> [--exclude] | locate <path> <image name> <file>"
    guard arguments.count >= 2, let source = arguments.first, let edit = arguments.dropFirst().first, !source.hasPrefix("-") else { fail(use) }
    let folder = URL(filePath: source), tail = arguments.dropFirst(2)
    func fileName(_ a: Arguments) -> String? {
        a.options["--name"].map { $0.lowercased().hasSuffix(".schdot") ? String($0.dropLast(7)) : $0 }
    }
    let path: String?
    switch edit {
    case "generate":
        let a = parse(tail, options: ["--company", "--logo", "--size", "--fields", "--font", "--name"], flags: ["--portrait"], fileRequired: false)
        guard a.path == nil, !a.options.values.contains(where: { $0.hasPrefix("--") }) else { fail(use) }
        path = try await ProjectTemplate.setSheetTemplate(.generate(try sheetTemplateOptions(a)), fileName: fileName(a), in: folder)
    case "import":
        let a = parse(tail, options: ["--name"], fileRequired: false)
        guard let file = a.path, !a.options.values.contains(where: { $0.hasPrefix("--") }) else { fail(use) }
        path = try await ProjectTemplate.setSheetTemplate(.importFile(file), fileName: fileName(a), in: folder)
    case "remove" where tail.isEmpty: path = try await ProjectTemplate.setSheetTemplate(nil, fileName: nil, in: folder)
    // Further sheet templates (`schematic.sheetTemplates`).
    case "remove" where tail.count == 1: try ProjectTemplate.removeSheetTemplate(tail[tail.startIndex], in: folder); path = nil
    case "add" where tail.count == 1: path = try ProjectTemplate.addSheetTemplate(importing: URL(filePath: tail[tail.startIndex]), in: folder)
    case "duplicate" where tail.count == 1: path = try ProjectTemplate.duplicateSheetTemplate(tail[tail.startIndex], in: folder)
    case "use" where tail.count == 2 || (tail.count == 3 && tail.last == "--exclude"):
        let target = tail[tail.startIndex], kinds = tail[tail.startIndex + 1]
        try ProjectTemplate.setSheetTemplateUse(target, usedBy: kinds == "none" ? [] : kinds.split(separator: ",").map(String.init), include: tail.count == 2, in: folder)
        path = target
    case "locate" where tail.count == 3:
        let target = tail[tail.startIndex]
        try ProjectTemplate.locateLinkedImage(tail[tail.startIndex + 1], for: target, from: URL(filePath: tail[tail.startIndex + 2]), in: folder)
        path = target
    default: fail(use)
    }
    if let path { print(path) }
}
