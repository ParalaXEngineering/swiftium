import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumRender
import SwiftiumDerived

func exportPDF(_ arguments: ArraySlice<String>) async throws {
    // A bare --sheet selects the first project sheet; an optional name selects another sheet explicitly.
    var values = Array(arguments), selection: String?
    if let index = values.firstIndex(of: "--sheet"), index + 1 < values.count, !values[index + 1].hasPrefix("--") {
        selection = values.remove(at: index + 1)
    }
    let a = parse(values[...], options: ["--out", "--theme", "--variant", "--copy"], flags: ["--sheet", "--mono"])
    guard let out = a.options["--out"], URL(filePath: out).pathExtension.lowercased() == "pdf",
          ["prjpcb", "schdoc"].contains(a.file.pathExtension.lowercased()) else {
        throw CommandError.invalidArgument("export-pdf <PrjPcb|SchDoc> --out <new.pdf> [--sheet [name]] [--mono]")
    }
    let project = try await a.file.pathExtension.lowercased() == "prjpcb" ? ProjectSession.open(a.file) : ProjectSession.open(document: a.file)
    do {
        guard let theme = SchematicTheme(rawValue: a.options["--theme"] ?? "altium") else { throw CommandError.invalidArgument("Unknown schematic theme") }
        await project.display(theme)
        var sheet: String?
        if let selection {
            let matches = project.sheets.filter { $0.lastPathComponent.caseInsensitiveCompare(selection) == .orderedSame || $0.path == URL(filePath: selection).path }
            guard matches.count == 1 else { throw CommandError.invalidArgument("Sheet name must match exactly one project sheet") }
            sheet = matches[0].path
        } else if a.flags.contains("--sheet") { sheet = project.sheets.first?.path }
        if a.options["--copy"] != nil, sheet == nil {
            guard project.sheets.count == 1 else { throw CommandError.invalidArgument("A channel copy needs --sheet") }
            sheet = project.sheets[0].path
        }
        let pages = try await project.schematicOutput(sheet: sheet, variant: a.options["--variant"], copy: a.options["--copy"])
        let data = try CoreGraphicsPCBRenderer.pdf(pages: pages, monochrome: a.flags.contains("--mono"))
        try SafeWrite.write(data, to: URL(filePath: out), replacing: false)
        if a.json { print(try jsonLine(["output": out, "pages": String(pages.count)])) }
        else { print("Exported \(pages.count) page(s) to \(out)") }
        await project.close()
    } catch { await project.close(); throw error }
}
