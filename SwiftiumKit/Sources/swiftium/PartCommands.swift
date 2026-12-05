import Foundation
import SwiftiumModel
import SwiftiumSession

func partSearch(_ args: ArraySlice<String>) async throws {
    var rest = args, legacy: [String] = [], rawFilters: [String] = []
    while let argument = rest.popFirst() {
        if argument == "--filter" {
            guard let value = rest.popFirst() else { throw CatalogError.invalid("--filter needs Column=value or Column>=value") }
            rawFilters.append(value)
        } else {
            legacy.append(argument)
            if ["--query", "--catalog", "--root", "--table", "--group", "--sort", "--trust"].contains(argument), let value = rest.popFirst() { legacy.append(value) }
        }
    }
    let arguments = parse(legacy[...], options: ["--query", "--catalog", "--root", "--table", "--group", "--sort", "--trust"], flags: ["--live", "--allow-unencrypted"])
    if arguments.flags.contains("--live"), arguments.file.pathExtension.lowercased() != "dblib" || arguments.options["--catalog"] != nil {
        throw CatalogError.invalid("--live expects a DbLib without --catalog")
    }
    var filters: [String: [PartFilter]] = [:]
    for raw in rawFilters {
        if let range = raw.range(of: ">=") ?? raw.range(of: "<=") {
            let column = String(raw[..<range.lowerBound]), value = String(raw[range.upperBound...])
            guard !column.isEmpty, let number = parseEngineeringValue(value) else { throw CatalogError.invalid("Invalid engineering filter: " + raw) }
            filters[column, default: []].append(raw[range] == ">=" ? .atLeast(number.number) : .atMost(number.number))
        } else if let separator = raw.firstIndex(of: "=") {
            let column = String(raw[..<separator])
            guard !column.isEmpty else { throw CatalogError.invalid("Empty filter column") }
            filters[column, default: []].append(.anyOf(raw[raw.index(after: separator)...].split(separator: ",", omittingEmptySubsequences: false).map { $0.isEmpty ? "(empty)" : String($0) }))
        } else { throw CatalogError.invalid("Invalid part filter: " + raw) }
    }
    if arguments.file.pathExtension.lowercased() == "dblib", arguments.options["--catalog"] == nil, !arguments.flags.contains("--live") {
        throw CatalogError.invalid("part-search on DbLib requires an offline --catalog")
    }
    let url = arguments.file, store = DocumentStore(), owner = DocumentStore.Owner.make()
    do {
        let loaded = try await PartCatalog.load(url, catalog: arguments.options["--catalog"].map { URL(filePath: $0) },
                                               root: arguments.options["--root"].map { URL(filePath: $0) }, store: store, owner: owner,
                                               connectionOptions: databaseOptions(arguments.options, flags: arguments.flags))
        for issue in loaded.issues { FileHandle.standardError.write(Data((url.lastPathComponent + ": " + issue + "\n").utf8)) }
        if !rawFilters.isEmpty || ["--table", "--group", "--sort"].contains(where: { arguments.options[$0] != nil }) {
            let categories = try await PartCatalog.categories(in: [loaded.source])
            let selected = categories.filter { category in
                guard let name = arguments.options["--table"] else { return true }
                return category.name == name || category.id.schema.map { $0 + "." + category.name == name } == true
            }
            guard selected.count == 1, let category = selected.first else { throw CatalogError.invalid("Select one category with --table") }
            var sort: CatalogSort?
            if let raw = arguments.options["--sort"] {
                let descending = raw.hasSuffix(":desc"), ascending = raw.hasSuffix(":asc")
                sort = .init(column: descending ? String(raw.dropLast(5)) : ascending ? String(raw.dropLast(4)) : raw,
                             direction: descending ? .descending : .ascending)
            }
            let query = PartQuery(category: category.id, text: arguments.options["--query"] ?? "", filters: filters,
                                  grouping: arguments.options["--group"]?.components(separatedBy: ",") ?? [], sort: sort)
            let result = try await PartCatalog.query(query, in: [loaded.source])
            if arguments.json { print(try jsonLine(result)) }
            else {
                func printGroup(_ group: PartQueryGroup) {
                    if !group.path.isEmpty { print(group.path.joined(separator: " / ") + " (\(group.count))") }
                    for row in group.rows { print("\(row.key)\t\(row.description)\t\(row.refusal ?? "")") }
                    for child in group.groups { printGroup(child) }
                    if group.groups.isEmpty, group.remaining > 0 { print("\(group.remaining) more") }
                }
                printGroup(result.tree)
            }
        } else {
            let results = try await PartCatalog.search(arguments.options["--query"] ?? "", in: [loaded.source])
            if arguments.json { print(try jsonLine(results)) }
            else { for result in results { print("\(result.name)\t\(result.description)\t\(result.library)") } }
        }
    } catch {
        _ = await store.releaseCatalog(owner); await store.releaseLibraryOwner(owner); throw error
    }
    _ = await store.releaseCatalog(owner); await store.releaseLibraryOwner(owner)
}

func databaseOptions(_ options: [String: String], flags: Set<String>) -> DatabaseConnectionOptions {
    .init(encryption: flags.contains("--allow-unencrypted") ? .allowUnencrypted : .required,
          pinnedCertificateSHA256: options["--trust"])
}
func dbLibConnect(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args, options: ["--trust"], flags: ["--allow-unencrypted"])
    do {
        let session = try await DatabaseLibrary.connect(arguments.file, options: databaseOptions(arguments.options, flags: arguments.flags))
        if let status = await session.connectionStatus { print(try jsonLine(status)) }
    } catch let error as DatabaseConnectionError {
        print(try jsonLine(error.status)); throw error
    }
}
