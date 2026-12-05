import Foundation
import SwiftiumSession
import SwiftiumModel

func pickPlace(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--project", "--variant", "--units", "--output"])
    guard a.file.pathExtension.lowercased() == "pcbdoc" else { throw CommandError.invalidArgument("pickplace requires a PcbDoc") }
    guard a.options["--variant"] == nil || a.options["--project"] != nil else { throw CommandError.invalidArgument("--variant requires --project") }
    guard let units = PickPlace.Units(rawValue: a.options["--units"] ?? "mm") else { throw CommandError.invalidArgument("pickplace: --units mm|mil") }
    var options = PickPlace.Options(); options.units = units
    let project: ProjectSession
    if let path = a.options["--project"] { project = try await ProjectSession.open(URL(filePath: path)) }
    else { project = try await ProjectSession.open(document: a.file) }
    do {
        let destination = a.options["--output"].map { URL(filePath: $0) }
        if let destination { try project.validateOutputDestination(destination, additionalSources: [a.file]) }
        let data = try await project.pickPlaceTable(at: a.file.path, variant: a.options["--variant"], options: options).csv()
        if let destination { try SafeWrite.write(data, to: destination, replacing: false) }
        else { FileHandle.standardOutput.write(data) }
        await project.close()
    } catch { await project.close(); throw error }
}
