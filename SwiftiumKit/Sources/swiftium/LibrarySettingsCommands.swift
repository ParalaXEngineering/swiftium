import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumSession

func dbLibCommand(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args, options: ["--catalog"])
    let definition = try DbLibReader.read(arguments.file)
    if let catalog = arguments.options["--catalog"] {
        let session = try await CatalogSession.open(URL(filePath: catalog))
        try DbLibReader.validate(definition, catalog: await session.definition())
    }
    if arguments.json { print(try jsonLine(definition)) }
    else {
        print("DbLib · read-only mappings · source connection is not used")
        for table in definition.tables { print(table.value("tablename") ?? "Unnamed table") }
        print("\(definition.mappings.count) field mappings")
    }
}

/// The mapping edits, in order, as one transaction; prints only the changed values and the sanitized definition. With `--catalog` the DbLib and
/// that bound snapshot change together, after repairing an interrupted save (alone when no edit is given).
func dbLibEdit(_ args: ArraySlice<String>) async throws {
    var rest = Array(args)
    guard let path = rest.first, !path.hasPrefix("--") else { throw CommandError.invalidArgument("dblib-edit <file.DbLib> [edits] [--catalog file.sqlite | --output path] [--json]") }
    rest.removeFirst()
    var edits: [DbLibEdit] = [], output: String?, catalogPath: String?, json = false
    // `--connection server|port|database|user=VALUE`: one setConnection edit, last; the password is never a command-line value (it is kept).
    var connection: [String: String] = [:]
    while !rest.isEmpty {
        let option = rest.removeFirst()
        if option == "--json" { json = true; continue }
        guard !rest.isEmpty, !rest[0].hasPrefix("--") else { throw CommandError.invalidArgument("Missing value for \(option)") }
        let value = rest.removeFirst()
        if option == "--output" {
            guard output == nil else { throw CommandError.invalidArgument("Duplicate --output") }
            output = value; continue
        }
        if option == "--catalog" {
            guard catalogPath == nil else { throw CommandError.invalidArgument("Duplicate --catalog") }
            catalogPath = value; continue
        }
        if option == "--remove-field-map" { edits.append(.removeFieldMap(mapping: value)); continue }
        guard let equal = value.firstIndex(of: "=") else { throw CommandError.invalidArgument("\(option) needs TARGET=VALUE") }
        let target = String(value[..<equal]), argument = String(value[value.index(after: equal)...])
        func flag() throws -> Bool {
            switch argument.lowercased() { case "true": return true; case "false": return false; default: throw CommandError.invalidArgument("\(option) needs true or false") }
        }
        switch option {
        case "--rename-parameter": edits.append(.renameParameter(mapping: target, to: argument))
        case "--visible": edits.append(.setVisibleOnAdd(mapping: target, try flag()))
        case "--enable": edits.append(.setTableEnabled(table: target, try flag()))
        case "--key": edits.append(.setKeyField(table: target, mapping: argument))
        case "--remap-field": edits.append(.remapField(mapping: target, column: argument))
        case "--connection":
            guard ["server", "port", "database", "user"].contains(target.lowercased()) else { throw CommandError.invalidArgument("--connection needs server, port, database or user") }
            connection[target.lowercased()] = argument
        case "--add-field-map":
            guard let split = argument.firstIndex(of: "=") else { throw CommandError.invalidArgument("--add-field-map needs TABLE=COLUMN=PARAMETER") }
            edits.append(.addFieldMap(table: target, column: String(argument[..<split]), parameter: String(argument[argument.index(after: split)...])))
        default: throw CommandError.invalidArgument("Unknown dblib-edit option: \(option)")
        }
    }
    guard catalogPath == nil || output == nil else { throw CommandError.invalidArgument("--catalog saves the DbLib in place with its snapshot: it excludes --output") }
    guard !edits.isEmpty || !connection.isEmpty || catalogPath != nil else { throw CommandError.invalidArgument("No DbLib edits supplied") }
    // With --catalog: the bound transaction, after repairing an interrupted one (alone when no edit is given).
    var bound: CatalogSession?, repair: MappingRepair?
    if let catalogPath {
        let catalog = try await CatalogSession.open(URL(filePath: catalogPath))
        repair = try await catalog.repairInterruptedMapping(dbLib: URL(filePath: path))
        try await DatabaseLibrary.validate(try await DatabaseLibrary.definition(at: URL(filePath: path)), session: catalog)
        bound = catalog
        if let repair, !json { print(repair.notice) }
    }
    let editor = try await DocumentStore.shared.dbLibEditor(at: URL(filePath: path))
    let lease = try await editor.acquireControl(client: "dblib-edit")
    do {
        let current = await editor.current
        var document = current.document, changes: [DbLibChange] = []
        if !connection.isEmpty {
            var fields = try document.connectionFields()
            if let server = connection["server"] { fields.server = server }
            if let port = connection["port"] {
                guard port.isEmpty || Int(port) != nil else { throw CommandError.invalidArgument("--connection port needs a number (empty: none)") }
                fields.port = Int(port)
            }
            if let database = connection["database"] { fields.database = database }
            if let user = connection["user"] { fields.user = user }
            edits.append(.setConnection(fields))
        }
        for edit in edits { let result = try DbLibCommand.verified(edit, to: document); document = result.text; changes += result.changes }
        if !edits.isEmpty {
            _ = try await editor.apply(edits.map(DbLibCommand.init), base: current.token, label: "DbLib Edit", as: lease)
            if let bound { try await bound.saveMapping(editor, as: lease) }
            else if let output { try await editor.save(to: URL(filePath: output), as: lease) } else { try await editor.save(as: lease) }
        }
        try await editor.releaseControl(lease)
        struct Report: Encodable { let file: String; let repair: String?; let changes: [DbLibChange]; let definition: DbLibDefinition }
        if json { print(try jsonLine(Report(file: output ?? path, repair: repair?.rawValue, changes: changes, definition: try await editor.definition()))) }
        else { for change in changes { print("[\(change.section)] \(change.key): \(change.old ?? "(absent)") -> \(change.new)") } }
    } catch { try? await editor.releaseControl(lease); throw error }
}

func librarySettingsCommand(_ args: ArraySlice<String>) async throws {
    let a = parse(args, options: ["--action", "--path", "--id", "--role", "--trust"], flags: ["--enabled-only", "--disabled", "--allow-unencrypted"])
    let registry = try LibraryRegistry(url: a.file)
    let action = a.options["--action"] ?? "list"
    if action != "list" && action != "add", a.options["--id"].flatMap(UUID.init(uuidString:)) == nil {
        throw LibrarySettingsError.invalid("action requires --id UUID")
    }
    switch action {
    case "list": break
    case "add":
        guard let path = a.options["--path"] else { throw LibrarySettingsError.invalid("add requires --path") }
        _ = try await registry.add([URL(filePath: path)], enabled: !a.flags.contains("--disabled"))
    case "remove": try await registry.remove(UUID(uuidString: a.options["--id"]!)!)
    case "enable", "disable": try await registry.setEnabled(UUID(uuidString: a.options["--id"]!)!, enabled: action == "enable")
    case "encryption":
        try await registry.setEncryption(UUID(uuidString: a.options["--id"]!)!, a.flags.contains("--allow-unencrypted") ? .allowUnencrypted : .required)
    case "connection":
        try await registry.setConnectionOptions(UUID(uuidString: a.options["--id"]!)!,
            encryption: a.flags.contains("--allow-unencrypted") ? .allowUnencrypted : .required, pinnedCertificateSHA256: a.options["--trust"])
    case "location":
        guard let path = a.options["--path"], let rawRole = a.options["--role"], let role = LibraryLocationRole(rawValue: rawRole) else {
            throw LibrarySettingsError.invalid("location requires --path and --role source|catalog|libraryRoot|catalogFolder")
        }
        try await registry.setLocation(UUID(uuidString: a.options["--id"]!)!, role: role, url: URL(filePath: path))
    case "clear-location":
        guard let rawRole = a.options["--role"], let role = LibraryLocationRole(rawValue: rawRole) else { throw LibrarySettingsError.invalid("clear-location requires --role") }
        try await registry.clearLocation(UUID(uuidString: a.options["--id"]!)!, role: role)
    case "resolve":
        guard let role = LibraryLocationRole(rawValue: a.options["--role"] ?? "source") else { throw LibrarySettingsError.invalid("unknown location role") }
        let url = try await registry.resolve(UUID(uuidString: a.options["--id"]!)!, role: role)
        if a.json { print(try jsonLine(["path": url.path])) } else { print(url.path) }
        return
    case "resolve-all":
        let result = try await registry.resolveLocations(UUID(uuidString: a.options["--id"]!)!)
        if a.json { print(try jsonLine(result)) }
        else { for role in LibraryLocationRole.allCases { if let url = result.urls[role] { print("\(role.rawValue): \(url.path)") } } }
        return
    default: throw LibrarySettingsError.invalid("unknown action")
    }
    let statuses = await registry.statuses().filter { !a.flags.contains("--enabled-only") || $0.library.enabled }
    if a.json { print(try jsonLine(statuses)) }
    else { for status in statuses { print("\(status.library.id)\t\(status.library.enabled ? "enabled" : "disabled")\t\(status.library.name)\t\(status.locations.map { $0.state.rawValue }.joined(separator: ", "))") } }
}
