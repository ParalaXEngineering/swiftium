import Foundation
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumSTEP

/// `pcb assembly-pdf|fab-pdf <PcbDoc> --output <new.pdf> [--project <PrjPcb>] [--notes <file>]`: the board drawing pages as one vector PDF.
func boardOutput(_ verb: String, _ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--project", "--output", "--notes"])
    guard a.file.pathExtension.lowercased() == "pcbdoc", let out = a.options["--output"] else {
        throw CommandError.invalidArgument("pcb \(verb) <PcbDoc> --output <new file> [--project <PrjPcb>]")
    }
    let project: ProjectSession
    if let path = a.options["--project"] { project = try await ProjectSession.open(URL(filePath: path)) }
    else { project = try await ProjectSession.open(document: a.file) }
    do {
        let destination = URL(filePath: out)
        try project.validateOutputDestination(destination, additionalSources: [a.file])
        guard destination.pathExtension.lowercased() == "pdf" else { throw CommandError.invalidArgument("pcb \(verb) writes a .pdf") }
        let notes = try a.options["--notes"].map { try String(contentsOf: URL(filePath: $0), encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init) } ?? []
        let pages = try await project.boardDrawing(at: a.file.path, kind: verb == "assembly-pdf" ? .assembly : .fabrication, notes: notes)
        try SafeWrite.write(try CoreGraphicsPCBRenderer.pdf(pages: pages), to: destination, replacing: false)
        if a.json { print(try jsonLine(["output": out, "pages": String(pages.count)])) }
        else { print("Exported \(pages.count) page(s) to \(out)") }
        await project.close()
    } catch { await project.close(); throw error }
}

/// `pcb export-step <PcbDoc> --output <new.step> [--project <PrjPcb>]`: the whole board (body, holes, placed STEP models or
/// extruded envelopes) as one STEP assembly.
func boardSTEP(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--project", "--output"])
    guard a.file.pathExtension.lowercased() == "pcbdoc", let out = a.options["--output"] else {
        throw CommandError.invalidArgument("pcb export-step <PcbDoc> --output <new.step> [--project <PrjPcb>]")
    }
    let project: ProjectSession
    if let path = a.options["--project"] { project = try await ProjectSession.open(URL(filePath: path)) }
    else { project = try await ProjectSession.open(document: a.file) }
    do {
        let destination = URL(filePath: out)
        try project.validateOutputDestination(destination, additionalSources: [a.file])
        guard ["step", "stp"].contains(destination.pathExtension.lowercased()) else { throw CommandError.invalidArgument("pcb export-step writes a .step or .stp file") }
        let input = try await project.input3D(at: a.file.path).input
        let name = a.file.deletingPathExtension().lastPathComponent
        let export = try await Task.detached { try STEPModelLoader.writeBoard(input, boardName: name) }.value
        try SafeWrite.write(export.data, to: destination, replacing: false)
        if a.json {
            print(try jsonLine(["output": out, "models": String(export.models), "envelopes": String(export.envelopes), "holes": String(export.holes),
                                "skipped": export.skipped.joined(separator: ","), "issues": String(export.issues.count)]))
        } else {
            print("Exported \(export.models) STEP model(s), \(export.envelopes) extruded bodies and \(export.holes) holes to \(out)")
            if !export.skipped.isEmpty { print("Skipped (no 3D body): \(export.skipped.joined(separator: ", "))") }
            for issue in export.issues { print("Note: \(issue)") }
        }
        await project.close()
    } catch { await project.close(); throw error }
}
