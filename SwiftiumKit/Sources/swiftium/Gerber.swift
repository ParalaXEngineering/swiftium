import Foundation
import SwiftiumSession
import SwiftiumModel
import SwiftiumDerived

func gerber(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--project", "--out", "--solder-default-ticks", "--paste-default-ticks"], flags: ["--exclude-unconnected-mid-layer-pads"])
    guard a.file.pathExtension.lowercased() == "pcbdoc", let output = a.options["--out"] else {
        throw CommandError.invalidArgument("gerber <PcbDoc> --out <new-directory> [--project <PrjPcb>] [--solder-default-ticks INT] [--paste-default-ticks INT] [--exclude-unconnected-mid-layer-pads] [--json]")
    }
    guard let solder = Int64(a.options["--solder-default-ticks"] ?? "40000"),
          let paste = Int64(a.options["--paste-default-ticks"] ?? "0") else {
        throw CommandError.invalidArgument("Mask defaults must be integer ticks (10000 ticks per mil)")
    }
    guard !FileManager.default.fileExists(atPath: output) else { throw CommandError.invalidArgument("Fabrication output directory already exists") }
    let project: ProjectSession
    if let path = a.options["--project"] { project = try await ProjectSession.open(URL(filePath: path)) }
    else { project = try await ProjectSession.open(document: a.file) }
    await project.useMaskDefaults(solder: solder, paste: paste)
    do {
        let result = try await project.fabricationOutput(at: a.file.path, includeUnconnectedMidLayerPads: !a.flags.contains("--exclude-unconnected-mid-layer-pads"))
        try result.write(to: URL(filePath: output))
        struct Report: Encodable { let output: String; let files, warnings: [String]; let drills: [PCBFabrication.DrillTool] }
        if a.json { print(try jsonLine(Report(output: output, files: result.files.map(\.name), warnings: result.warnings, drills: result.drills))) }
        else {
            print("Exported \(result.files.count) fabrication files to \(output)")
            for warning in result.warnings { print("Warning: " + warning) }
        }
        await project.close()
    } catch { await project.close(); throw error }
}
