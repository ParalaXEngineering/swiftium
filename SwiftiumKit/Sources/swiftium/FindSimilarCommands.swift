import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession

func findSimilar(_ args: ArraySlice<String>) async throws {
    var arguments = args, remaining: [String] = [], parts: [String] = []
    while let argument = arguments.popFirst() {
        if argument == "--part" {
            guard let value = arguments.popFirst(), !value.isEmpty, !value.hasPrefix("--") else { throw CommandError.invalidArgument("--part requires a reference") }
            parts.append(value)
        } else { remaining.append(argument) }
    }
    let a = parse(remaining[...], options: ["--criteria", "--sheet", "--item", "--part-mode", "--variant"], flags: ["--probe"])
    guard a.options["--variant"] == nil || a.flags.contains("--probe") else { throw CommandError.invalidArgument("--variant requires --probe") }
    guard a.options["--part-mode"] == nil || !parts.isEmpty else { throw CommandError.invalidArgument("--part-mode requires --part") }
    guard parts.isEmpty || a.flags.contains("--probe") else { throw CommandError.invalidArgument("--part requires --probe") }
    let selection: FindSimilar.ComponentSelection?
    if parts.isEmpty { selection = nil }
    else {
        guard let mode = FindSimilar.Mode(rawValue: a.options["--part-mode"] ?? "same"), mode != .range else { throw CommandError.invalidArgument("Use part mode any, same or different") }
        selection = .init(references: parts, mode: mode)
    }
    guard let file = a.options["--criteria"] else { throw CommandError.invalidArgument("Use --criteria JSON (array of key, mode, value, minimum, maximum rules)") }
    let rules = try JSONDecoder().decode([FindSimilar.Rule].self, from: Data(contentsOf: URL(filePath: file)))
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    let matches: [FindSimilar.Match]
    var probeResult: FindSimilar.Probe?
    if ["schlib", "pcblib"].contains(a.file.pathExtension.lowercased()) {
        guard !a.flags.contains("--probe") else { throw CommandError.invalidArgument("--probe requires a schematic project") }
        guard a.options["--sheet"] == nil else { throw CommandError.invalidArgument("--sheet requires a schematic project") }
        let editor = try await store.library(at: a.file, for: owner)
        let library = await editor.current.document
        let item = a.options["--item"].flatMap { name in library.order.first { library.items[$0]?.name == name } }
        if a.options["--item"] != nil && item == nil { await store.releaseLibraryOwner(owner); throw CommandError.invalidArgument("Unknown library item") }
        do { matches = try FindSimilar.matches(FindSimilar.objects(in: library, path: a.file.path, item: item), rules: rules) }
        catch { await store.releaseLibraryOwner(owner); throw error }
        await store.releaseLibraryOwner(owner)
    } else {
        guard a.options["--item"] == nil else { throw CommandError.invalidArgument("--item requires a library") }
        let project = a.file.pathExtension.lowercased() == "schdoc" ? try await ProjectSession.open(document: a.file, store: store) : try await ProjectSession.open(a.file, store: store)
        do {
            let paths = a.options["--sheet"].map { Set([DocumentStore.locator($0)]) }
            if let paths, !project.sheets.contains(where: { paths.contains(DocumentStore.locator($0.path)) }) { throw CommandError.invalidArgument("The sheet is not in this project") }
            if a.flags.contains("--probe") {
                let result = try await project.similarProbe(rules, paths: paths, variant: a.options["--variant"], components: selection)
                probeResult = result; matches = result.matches
            } else { matches = try await project.findSimilar(rules, paths: paths) }
        } catch { await project.close(); throw error }
        await project.close()
    }
    if a.json, let probeResult { print(try jsonLine(probeResult)) }
    else if a.json { print(try jsonLine(matches)) }
    else { for m in matches { print("\(m.path): \(m.kind): \(m.name)") } }
}
