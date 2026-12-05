import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession

func variantEdit(_ arguments: ArraySlice<String>) async throws {
    guard let action = arguments.first else { fail("Use variant create|rename|duplicate|delete|fit|unfit|alternate|param FILE --name VARIANT") }
    let a = parse(arguments.dropFirst(), options: ["--name", "--to", "--designator", "--uid", "--library", "--symbol", "--parameter", "--value"], flags: ["--remove"])
    func required(_ key: String) throws -> String {
        guard let value = a.options[key] else { throw CommandError.invalidArgument("Missing \(key)") }; return value
    }
    let name = try required("--name"), edit: VariantEdit
    switch action {
    case "create": edit = .create(name)
    case "rename": edit = .rename(name, to: try required("--to"))
    case "duplicate": edit = .duplicate(name, as: try required("--to"))
    case "delete": edit = .delete(name)
    case "fit", "unfit", "alternate":
        let designator = try required("--designator"), path = try required("--uid")
        if action == "fit" { edit = .fit(name, designator: designator, path: path) }
        else if action == "unfit" { edit = .unfit(name, designator: designator, path: path) }
        else {
            let library = URL(filePath: try required("--library")), symbol = try required("--symbol")
            let store = DocumentStore(), owner = DocumentStore.Owner.make()
            do {
                let source = try await PartCatalog.load(library, store: store, owner: owner)
                let results = try await PartCatalog.search(symbol, in: [source.source])
                guard let result = results.first(where: { $0.name == symbol }) else { throw CommandError.invalidArgument("Library symbol missing") }
                let part = try await PartCatalog.prepare(result)
                edit = .alternate(name, designator: designator, path: path, part: try VariantAlternate(part))
                await store.releaseLibraryOwner(owner)
            } catch { await store.releaseLibraryOwner(owner); throw error }
        }
    case "param": edit = .parameter(name, designator: try required("--designator"), name: try required("--parameter"), value: a.flags.contains("--remove") ? nil : try required("--value"), path: a.options["--uid"])
    default: throw CommandError.invalidArgument("Unknown variant action: \(action)")
    }
    let document = try await checkedProject(a.file), editor = ProjectParameterEditingSession.openProject(at: a.file, document: document)
    let lease = try await editor.acquireControl(client: "variant")
    do {
        let next = try await editor.editVariant(edit, base: await editor.current.token, as: lease)
        try await editor.save(as: lease)
        try await editor.releaseControl(lease)
        if a.json { print(try jsonLine(next.variantNames)) } else { print(next.variantNames.joined(separator: "\n")) }
    } catch { try? await editor.releaseControl(lease); throw error }
}
