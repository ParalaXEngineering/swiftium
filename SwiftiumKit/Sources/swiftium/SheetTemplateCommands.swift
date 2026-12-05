import Foundation
import SwiftiumModel
import SwiftiumSession

/// sheet-template generate <out.SchDot> [--company <name>] [--logo <png|jpeg|bmp>] [--size A4] [--portrait] [--fields title,project,...] [--font system|times] [--replace] [--json]
func sheetTemplateCommand(_ arguments: ArraySlice<String>) async throws {
    guard arguments.first == "generate" else { fail(usage) }
    let a = parse(arguments.dropFirst(), options: ["--company", "--logo", "--size", "--fields", "--font"], flags: ["--portrait", "--replace"])
    let options = try sheetTemplateOptions(a)
    try await SheetTemplateGenerator.write(options, to: a.file, replacing: a.flags.contains("--replace"))
    if a.json { print(try jsonLine(["created": a.file.path])) } else { print("Created \(a.file.path)") }
}

/// The title block options of `--company --logo --size --portrait --fields --font` (shared with `template sheet-template`).
func sheetTemplateOptions(_ a: Arguments) throws -> SheetTemplateGenerator.Options {
    var options = SheetTemplateGenerator.Options(company: a.options["--company"] ?? "", landscape: !a.flags.contains("--portrait"))
    if let size = a.options["--size"] {
        guard let found = SchematicSheetSize(rawValue: size) else { throw CommandError.invalidArgument("Unknown sheet size \(size)") }
        options.size = found
    }
    if let fields = a.options["--fields"] {
        options.fields = try fields.split(separator: ",").map { name in
            guard let field = SheetTemplateGenerator.Field(rawValue: String(name)) else { throw CommandError.invalidArgument("Unknown title block field \(name)") }
            return field
        }
    }
    switch a.options["--font"] {
    case nil, "times": options.font = .timesNewRoman
    case "system": options.font = .system
    default: fail(usage)
    }
    if let logo = a.options["--logo"] {
        let handle = try FileHandle(forReadingFrom: URL(filePath: logo)); defer { try? handle.close() }
        options.logo = try handle.read(upToCount: SheetTemplateGenerator.logoByteLimit + 1) ?? Data()
    }
    return options
}
