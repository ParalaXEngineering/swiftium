import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumRender
import SwiftiumSTEP

func outjob(_ arguments: ArraySlice<String>) throws {
    let arguments = parse(arguments)
    let job = try OutputJob(contentsOf: arguments.file)
    if arguments.json { return print(try jsonLine(job)) }
    for group in job.groups {
        print("Group \(group.index): \(group.name) · target \(group.targetMedium) · variant \(group.variantName.isEmpty ? "-" : group.variantName)")
        for medium in group.media { print("  medium \(medium.index)\t\(medium.name)\t\(medium.type)") }
        for output in group.outputs {
            let media = output.media.compactMap { m in group.media.first { $0.index == m }?.name }.joined(separator: ",")
            print(["  " + String(output.index), output.enabled ? "on" : "off", output.category, output.type, output.name,
                   output.documentPath, output.variantName, media].joined(separator: "\t"))
        }
    }
    for problem in job.problems { print(problem) }
}

func outjobCommand(_ arguments: ArraySlice<String>) async throws {
    if let first = arguments.first, ["create", "generators", "add-output", "rename-output", "delete-output", "move-output", "add-medium", "set-medium", "delete-medium", "move-medium", "move-in-medium", "set-group"].contains(first) {
        try await outjobAuthoring(arguments); return
    }
    if arguments.first == "layers" { try await outjobLayers(arguments.dropFirst()); return }
    if let command = arguments.first, ["plan", "run", "status"].contains(command) {
        try await outjobRunCommand(arguments); return
    }
    guard arguments.first == "set" else { try outjob(arguments); return }
    var rest = Array(arguments.dropFirst())
    guard !rest.isEmpty, !rest[0].hasPrefix("--") else { throw CommandError.invalidArgument("Use outjob set FILE [--enable N…] [--disable N…] [--variant V|--no-variant] [--output-variant N=V] [--project FILE]") }
    let url = URL(filePath: rest.removeFirst())
    var edits: [OutputJobCommand] = [], projectURL: URL?, groupVariant = false
    while !rest.isEmpty {
        let option = rest.removeFirst()
        func value() throws -> String {
            guard !rest.isEmpty, !rest[0].hasPrefix("--") else { throw CommandError.invalidArgument("Missing value for \(option)") }
            return rest.removeFirst()
        }
        switch option {
        case "--enable", "--disable":
            var count = 0
            while let next = rest.first, !next.hasPrefix("--") {
                guard let n = Int(rest.removeFirst()), n > 0 else { throw CommandError.invalidArgument("Output indices must be positive integers") }
                edits.append(.init(.setEnabled(output: n, option == "--enable"))); count += 1
            }
            guard count > 0 else { throw CommandError.invalidArgument("Missing output index") }
        case "--variant", "--no-variant":
            guard !groupVariant else { throw CommandError.invalidArgument("Choose one group variant") }
            groupVariant = true
            edits.append(.init(.setGroupVariant(option == "--variant" ? try value() : nil)))
        case "--output-variant":
            let pair = try value().split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, let n = Int(pair[0]), n > 0 else { throw CommandError.invalidArgument("Use --output-variant N=V") }
            edits.append(.init(.setOutputVariant(output: n, String(pair[1]))))
        case "--source", "--settings":
            let pair = try value().split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, let n = Int(pair[0]), n > 0 else { throw CommandError.invalidArgument("Use \(option) N=VALUE") }
            if option == "--source" { edits.append(.init(.setSource(output: n, String(pair[1])))) }
            else {
                let settings = try JSONDecoder().decode(OutputGenerationSettings.self, from: Data(contentsOf: URL(filePath: String(pair[1]))))
                edits.append(.init(.setGenerationSettings(output: n, try settings.validated())))
            }
        case "--project": projectURL = URL(filePath: try value())
        default: throw CommandError.invalidArgument("Unknown outjob option: \(option)")
        }
    }
    guard !edits.isEmpty else { throw CommandError.invalidArgument("No OutJob edits supplied") }
    var project: ProjectDocument?
    if let projectURL { project = try await checkedProject(projectURL) }
    let editor = try await DocumentStore.shared.outputJobEditor(at: url, variantNames: project?.variantNames)
    let lease = try await editor.acquireControl(client: "outjob set")
    do {
        let checked = edits.map { OutputJobCommand($0.edit, group: $0.group, variantNames: project?.variantNames) }
        _ = try await editor.apply(checked, base: await editor.current.token, label: "OutJob outputs", as: lease)
        try await editor.save(as: lease)
        try await editor.releaseControl(lease)
    } catch { try? await editor.releaseControl(lease); throw error }
}

private func outjobAuthoring(_ arguments: ArraySlice<String>) async throws {
    var rest = Array(arguments)
    let command = rest.removeFirst()
    if command == "generators" {
        guard rest.isEmpty || rest == ["--json"] else { throw CommandError.invalidArgument("Use outjob generators [--json]") }
        struct Generator: Encodable { let type, name, category, source: String }
        let rows = OutputJobGenerator.allCases.map { Generator(type: $0.rawValue, name: $0.displayName, category: $0.category, source: $0.defaultSource) }
        if rest.isEmpty { for row in rows { print("\(row.type)\t\(row.category)\t\(row.source)") } }
        else { print(try jsonLine(rows)) }
        return
    }
    guard !rest.isEmpty, !rest[0].hasPrefix("--") else { throw CommandError.invalidArgument("Use outjob \(command) FILE [options]") }
    let url = URL(filePath: rest.removeFirst())
    let specific = switch command {
    case "create": ["--name", "--description", "--variant"]
    case "add-output": ["--type", "--name", "--source", "--medium"]
    case "rename-output": ["--output", "--name"]
    case "delete-output": ["--output"]
    case "move-output": ["--output", "--to"]
    case "add-medium": ["--name", "--folder"]
    case "set-medium": ["--medium", "--name", "--folder", "--outputs"]
    case "delete-medium": ["--medium"]
    case "move-medium": ["--medium", "--to"]
    case "move-in-medium": ["--output", "--medium", "--to"]
    default: ["--name", "--description", "--variant", "--target-medium"]
    }
    let allowed = ["--project"] + specific
    var options: [String: String] = [:], json = false, noVariant = false, noTarget = false
    while !rest.isEmpty {
        let option = rest.removeFirst()
        if option == "--json" { json = true; continue }
        if option == "--no-variant", command == "set-group" {
            guard !noVariant, options["--variant"] == nil else { throw CommandError.invalidArgument("Choose one default variant") }; noVariant = true; continue
        }
        if option == "--no-target-medium", command == "set-group" {
            guard !noTarget, options["--target-medium"] == nil else { throw CommandError.invalidArgument("Choose one target medium") }; noTarget = true; continue
        }
        guard !(option == "--variant" && noVariant), !(option == "--target-medium" && noTarget) else { throw CommandError.invalidArgument("Conflicting output job options") }
        guard allowed.contains(option), options[option] == nil, !rest.isEmpty, !rest[0].hasPrefix("--") else { throw CommandError.invalidArgument("Unknown, duplicate or missing outjob option: \(option)") }
        options[option] = rest.removeFirst()
    }
    func required(_ name: String) throws -> String {
        guard let value = options[name] else { throw CommandError.invalidArgument("Missing \(name)") }; return value
    }
    func index(_ name: String) throws -> Int {
        guard let value = Int(try required(name)), value > 0 else { throw CommandError.invalidArgument("\(name) must be a positive index") }; return value
    }
    let project: ProjectSession?
    if let path = options["--project"] { project = try await ProjectSession.open(URL(filePath: path)) } else { project = nil }
    do {
        let editor: OutputJobEditingSession
        if command == "create" {
            guard let project, project.url.pathExtension.lowercased() == "prjpcb" else { throw CommandError.invalidArgument("outjob create requires --project FILE") }
            editor = try await OutputJobFile.create(at: url, settings: .init(name: options["--name"] ?? url.lastPathComponent, description: options["--description"] ?? "", variant: options["--variant"]), variantNames: project.variantNames)
            do { _ = try await ProjectFile.add(url, to: project.url, document: project.document) }
            catch { throw CommandError.refused(reason: "Created \(url.path), but could not attach it to \(project.url.path). The new file was kept: \(error)") }
        } else {
            editor = try await DocumentStore.shared.outputJobEditor(at: url, variantNames: project?.variantNames)
            let lease = try await editor.acquireControl(client: "outjob \(command)")
            do {
                let current = await editor.current, job = try OutputJob(data: current.document.originalData)
                var edits: [OutputJobEdit] = []
                switch command {
                case "add-output":
                    guard let generator = OutputJobGenerator(rawValue: try required("--type")), let project else { throw CommandError.invalidArgument("add-output requires --project FILE and a supported --type (outjob generators)") }
                    let source = try project.outputJobSource(options["--source"], for: generator)
                    edits = [.addOutput(generator: generator, name: options["--name"] ?? generator.displayName, source: source, medium: try options["--medium"].map { _ in try index("--medium") })]
                case "rename-output": edits = [.renameOutput(output: try index("--output"), try required("--name"))]
                case "delete-output": edits = [.deleteOutput(try index("--output"))]
                case "move-output": edits = [.moveOutput(output: try index("--output"), to: try index("--to"))]
                case "add-medium": edits = [.addGeneratedFilesMedium(name: try required("--name"), folder: options["--folder"] ?? "Project Outputs")]
                case "set-medium":
                    let medium = try index("--medium")
                    if let name = options["--name"] { edits.append(.renameMedium(medium: medium, name)) }
                    if let folder = options["--folder"] { edits.append(.setGeneratedFilesFolder(medium: medium, folder)) }
                    if let raw = options["--outputs"] {
                        let order: [Int] = raw.isEmpty ? [] : try raw.split(separator: ",", omittingEmptySubsequences: false).map { part in
                            guard let value = Int(part), value > 0 else { throw CommandError.invalidArgument("--outputs needs comma-separated positive indices") }; return value
                        }
                        edits.append(.setMediumOutputs(medium: medium, outputs: order))
                    }
                case "delete-medium": edits = [.deleteMedium(try index("--medium"))]
                case "move-in-medium": edits = [.moveInMedium(output: try index("--output"), medium: try index("--medium"), to: try index("--to"))]
                case "move-medium": edits = [.moveMedium(medium: try index("--medium"), to: try index("--to"))]
                default:
                    guard let group = job.groups.first else { throw CommandError.refused(reason: "Missing output group") }
                    guard noVariant || noTarget || options.keys.contains(where: { $0 != "--project" }) else { throw CommandError.invalidArgument("No group settings supplied") }
                    let target = noTarget ? nil : try options["--target-medium"].map { _ in try index("--target-medium") } ?? group.targetMediumIndex
                    let variant = noVariant ? nil : options["--variant"] ?? (group.variantName == "[No Variations]" ? nil : group.variantName)
                    edits = [.setGroup(.init(name: options["--name"] ?? group.name, description: options["--description"] ?? group.description ?? "", variant: variant, targetMedium: target))]
                }
                guard !edits.isEmpty else { throw CommandError.invalidArgument("No output job changes supplied") }
                _ = try await editor.apply(edits.map { OutputJobCommand($0, variantNames: project?.variantNames) }, base: current.token, label: "Output Job Structure", as: lease)
                try await editor.save(as: lease); try await editor.releaseControl(lease)
            } catch { try? await editor.releaseControl(lease); throw error }
        }
        let job = try await editor.outputJob()
        if json { print(try jsonLine(job)) } else { print("\(command == "create" ? "Created and attached" : "Updated") \(url.path)") }
        await project?.close()
    } catch { await project?.close(); throw error }
}

private func outjobRunCommand(_ arguments: ArraySlice<String>) async throws {
    var rest = Array(arguments)
    let command = rest.removeFirst()
    guard !rest.isEmpty, !rest[0].hasPrefix("--") else { throw CommandError.invalidArgument("outjob \(command) FILE --project FILE [--json]") }
    let url = URL(filePath: rest.removeFirst())
    var options: [String: String] = [:], json = false
    let allowed = command == "run" ? ["--project", "--only", "--variant", "--output", "--cache"] : command == "status" ? ["--project", "--cache"] : ["--project"]
    while !rest.isEmpty {
        let option = rest.removeFirst()
        if option == "--json" { json = true; continue }
        guard allowed.contains(option), options[option] == nil, !rest.isEmpty, !rest[0].hasPrefix("--") else {
            throw CommandError.invalidArgument("Invalid or missing outjob option: \(option)")
        }
        options[option] = rest.removeFirst()
    }
    guard let path = options["--project"] else { throw CommandError.invalidArgument("OutJob requires --project FILE") }
    if command == "status", options["--cache"] == nil { throw CommandError.invalidArgument("OutJob status requires --cache FILE") }
    let only = try options["--only"].map { value in
        try value.split(separator: ",", omittingEmptySubsequences: false).map { part in
            guard let index = Int(part), index > 0 else { throw CommandError.invalidArgument("--only requires comma-separated positive indices") }
            return index
        }
    }
    let project = try await ProjectSession.open(URL(filePath: path))
    do {
        let editor = try await project.store.outputJobEditor(at: url, variantNames: project.variantNames)
        let runner = OutputJobRun(job: try await editor.outputJob(), url: url, project: project,
            pdf: { try CoreGraphicsPCBRenderer.pdf(pages: $0) }, step: STEPModelLoader.boardFile)
        switch command {
        case "plan":
            let plan = runner.plan()
            if json { print(try jsonLine(plan)) }
            else { for output in plan.outputs { print("\(output.index)\t\(output.type)\t\(output.name)\t\(output.format)\t\(output.support)\t\(output.folders)") } }
        case "status":
            let status = try await runner.status(cacheURL: URL(filePath: options["--cache"]!))
            if json { print(try jsonLine(status)) }
            else { for index in status.keys.sorted() { print("\(index)\t\(status[index]!)") } }
        default:
            let cache = options["--cache"].map { URL(filePath: $0) } ?? OutputJobStatus.cacheURL(for: url)
            var failed = false
            for await progress in runner.run(outputs: only, variant: options["--variant"],
                destination: options["--output"].map { URL(filePath: $0) }, cacheURL: cache) {
                if json { print(try jsonLine(progress)) }
                else { print("\(progress.output.map(String.init) ?? "-")\t\(progress.phase.rawValue)\t\(progress.files.map(\.path).joined(separator: ", "))\t\((progress.notices + (progress.error.map { [$0] } ?? [])).joined(separator: "; "))") }
                failed = failed || progress.phase == .failed || progress.phase == .cancelled
            }
            if failed { throw CommandError.refused(reason: "One or more OutJob outputs failed") }
        }
        await project.close()
    } catch { await project.close(); throw error }
}

private func outjobLayers(_ arguments: ArraySlice<String>) async throws {
    let args = parse(arguments, options: ["--project", "--output"])
    guard let path = args.options["--project"], let raw = args.options["--output"], let index = Int(raw), index > 0 else {
        throw CommandError.invalidArgument("Use outjob layers FILE --project PROJECT --output N [--json]")
    }
    let project = try await ProjectSession.open(URL(filePath: path))
    do {
        let plan = OutputJobPlan(job: try OutputJob(contentsOf: args.file), project: project)
        guard let output = plan.outputs.first(where: { $0.index == index }), case let .supported(generator, _) = output.support, generator == .gerber else {
            throw CommandError.invalidArgument("Choose a supported Gerber output")
        }
        let boards = try await project.gerberLayerCatalogue(sources: output.sources.map(\.path))
        if args.json { print(try jsonLine(boards)) }
        else {
            for board in boards {
                print(board.board)
                for layer in board.layers { print("  \(layer.group.rawValue)\t\(layer.number.map(String.init) ?? "—")\t\(layer.name)") }
            }
        }
        await project.close()
    } catch { await project.close(); throw error }
}
