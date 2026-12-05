import AltiumFormats
import CryptoKit
import Foundation
import SwiftiumDerived
import SwiftiumFileIO
import SwiftiumModel

/// The executable subset of an existing job. Native generator settings remain inspection values;
/// generation uses Swiftium's supported profiles, with notices where their formats differ.
public struct OutputJobPlan: Sendable, Codable {
    public typealias Generator = OutputJobGenerator.Kind
    public enum Support: Sendable, Codable, Equatable {
        case supported(Generator, notice: String?)
        case altiumOnly
        case blocked(String)
    }
    public enum Folder: Sendable, Codable, Equatable {
        case resolved(URL)
        case needsFolder(String)
    }
    public struct Output: Sendable, Codable, Identifiable {
        public let index: Int
        public let type, name, category, format: String
        public let enabled: Bool
        public let support: Support
        public let sources: [URL]
        public let variant: String?
        public let folders: [Folder]
        public let configuration: [String: String]
        public let settings: OutputGenerationSettings
        public var id: Int { index }
    }
    public let outputs: [Output]

    /// `canWriteSTEP`: the runner has a STEP writer (a build with OCCT); without one an ExportSTEP output is blocked.
    public init(job: OutputJob, project: ProjectSession, variant: String? = nil, sourceOverrides: [Int: String] = [:], canWriteSTEP: Bool = true) {
        let today = Self.today()
        outputs = job.groups.flatMap { group in
            let section = job.sections.first { $0.name.caseInsensitiveCompare("OutputGroup\(group.index)") == .orderedSame }
            return group.outputs.map { output in
                var settings = OutputGenerationSettings()
                var settingsError: String?
                if let raw = section?.value("SwiftiumSettings\(output.index)") {
                    do {
                        guard let data = Data(base64Encoded: raw) else { throw CommandError.invalidArgument("Invalid saved output settings") }
                        settings = try JSONDecoder().decode(OutputGenerationSettings.self, from: data).validated()
                    } catch { settingsError = String(describing: error) }
                }
                let configuration = Self.configuration(output.index, in: section)
                // Every generator (prints, BOM, Pick Place, drawings, STEP, wire list) runs with this one choice (B1894).
                let selected = variant ?? group.appliedVariant(output)
                let requestedVariant = selected.isEmpty || selected == "[No Variations]" ? nil : selected
                let resolvedVariant = requestedVariant.flatMap { try? project.document.variant(named: $0) }
                let selectedVariant = resolvedVariant?.name ?? requestedVariant
                var support: Support
                let generator = OutputJobGenerator(rawValue: output.type)
                if let generator { support = .supported(generator.kind, notice: generator.notice) } else { support = .altiumOnly }
                let pcb = generator?.usesPCB == true
                let kind = pcb ? "pcbdoc" : "schdoc"
                // A wire list takes only OutputDocumentPath: goomba's output 6 (empty, a stray record naming the PcbDoc) is the project list.
                let stored = output.type == "WireListNetlist" ? nil : configuration["DOCUMENTPATH"].flatMap { $0.isEmpty ? nil : $0 }
                let named = sourceOverrides[output.index] ?? stored ?? output.documentPath
                // Altium's every-sheet print source (a real board SchPrintView record) is the project's sheets (B1896).
                let source = named == "All SCH Documents" && output.type == "Schematic Print" ? "[Project Physical Documents]" : named
                let references = project.references.filter { $0.kind == kind
                    || (output.type == "BOM_PartType" && ["pcbdoc", "bomdoc"].contains($0.kind))
                    || (output.type == "WireListNetlist" && $0.kind == "pcbdoc") }
                let matches: [ProjectReference]
                if source == "[ActiveBOM Document]", output.type == "BOM_PartType" {
                    matches = references.filter { $0.kind == "bomdoc" }
                } else if source.isEmpty || source == "[Project Physical Documents]" || (source == "[Project]" && output.type == "BOM_PartType") {
                    matches = references.filter { $0.kind == kind }
                } else if source == "[PCB Document 1]" {
                    matches = Array(references.filter { $0.kind == "pcbdoc" }.prefix(1))
                } else {
                    let normalized = source.replacingOccurrences(of: "\\", with: "/")
                    let exact = (try? OutputGenerationSettings.path(normalized, relativeTo: project.url)).map { url in
                        references.filter { ref in ref.candidates.contains { URL(filePath: $0).standardizedFileURL.resolvingSymlinksInPath() == url.resolvingSymlinksInPath() } }
                    } ?? []
                    let name = URL(filePath: normalized).lastPathComponent
                    matches = exact.isEmpty && !normalized.contains("/") && !normalized.contains(":") ? references.filter { URL(filePath: $0.path.replacingOccurrences(of: "\\", with: "/")).lastPathComponent.caseInsensitiveCompare(name) == .orderedSame } : exact
                }
                let sources = matches.filter { $0.status == .found }.compactMap { $0.candidates.first.map { URL(filePath: $0) } }
                // The project's BomDoc ([ActiveBOM Document] or its path): the output's columns over the compiled project plus its manual lines (B1881).
                let activeBOM = output.type == "BOM_PartType" && !matches.isEmpty && matches.allSatisfy { $0.kind == "bomdoc" }
                if case .supported = support {
                    if project.url.pathExtension.lowercased() != "prjpcb" { support = .blocked("Open this output job in a .PrjPcb project to resolve sources or generate outputs") }
                    else if let settingsError { support = .blocked(settingsError) }
                    else if matches.isEmpty, source.contains(":") || source.hasPrefix("\\\\") || source.hasPrefix("//") {
                        // Owner decision: never map a stored foreign (Windows drive, UNC) path onto a project document.
                        support = .blocked("Stored source \(source) is not in this project; choose a source in Settings")
                    } else if matches.isEmpty || sources.count != matches.count || (!source.isEmpty && !source.hasPrefix("[") && matches.count != 1) {
                        support = .blocked("Cannot resolve source: \(source.isEmpty ? kind : source)")
                    } else if let selectedVariant, resolvedVariant == nil {
                        support = .blocked("Unknown variant: \(selectedVariant)")
                    } else if output.type == "BOM_PartType", !activeBOM, Set(sources) != Set(project.sheets) {
                        // ponytail: the BOM generator compiles every project sheet; other resolved scopes must refuse.
                        support = .blocked("\(output.type) supports the complete project schematics only; unsupported source scope: \(source)")
                    } else if output.type == "WireListNetlist", Set(sources) != Set(project.sheets), sources.count != 1 {
                        // The wire list also takes one member sheet or one PcbDoc; other subsets refuse.
                        support = .blocked("\(output.type) supports the complete project schematics, one member sheet or one PcbDoc; unsupported source scope: \(source)")
                    } else if output.type == "BOM_PartType", let reason = Self.bomBatchModeRefusal(configuration["BATCHMODE"]) {
                        support = .blocked(reason)
                    } else if job.groups.count != 1 || !job.problems.isEmpty {
                        support = .blocked("Resolve OutJob import problems; only one output group is supported")
                    } else if activeBOM, sources.count != 1 {
                        support = .blocked("The project has \(sources.count) BomDocs; choose one as the BOM source in Settings")
                    } else if generator == .exportSTEP, !canWriteSTEP {
                        support = .blocked("no STEP writer")
                    }
                }
                if case let .supported(.bom, notice) = support, ["1", "2", "3", "5"].contains(configuration["BATCHMODE"] ?? "") {
                    let note = "BatchMode \(configuration["BATCHMODE"]!) meaning unverified; written as \(settings.bomFormat == .xlsx ? "Excel (.xlsx)" : "CSV")"
                    support = .supported(.bom, notice: [notice, note].compactMap { $0 }.joined(separator: "; "))
                }
                let keys = output.type.hasPrefix("Gerber") ? ["GERBERUNIT", "NUMBEROFDECIMALS"] : ["UNITS"]
                let format = keys.compactMap { configuration[$0] }.joined(separator: ", ")
                // Print outputs Swiftium writes as files (Schematic Print, Assembly and Drill drawing PDFs) also take their folder from a linked Publish medium (B63).
                let media = group.media.filter { output.media.contains($0.index) && ($0.type == "GeneratedFiles" || ["Schematic Print", "Assembly", "Drill"].contains(output.type) && $0.type == "Publish") }
                var folders: [Folder] = media.isEmpty
                    ? [.needsFolder("No linked GeneratedFiles medium")]
                    : media.map { medium in
                        let generated = job.sections.first { $0.name.caseInsensitiveCompare("GeneratedFilesSettings") == .orderedSame }
                        let published = job.sections.first { $0.name.caseInsensitiveCompare("PublishSettings") == .orderedSame }
                        // Native jobs also keep GeneratedFiles media's base/subpath keys in PublishSettings.
                        func setting(_ key: String) -> String? { generated?.value(key) ?? published?.value(key) }
                        let n = medium.index
                        let base = setting("OutputBasePath\(n)") ?? setting("RelativeOutputPath\(n)") ?? ""
                        let outputPath = setting("OutputPathOutputer\(n)") == "[Output Custom]" ? setting("OutputPathOutputerValue\(n)") ?? "[Output Custom]" : setting("OutputPathOutputer\(n)") ?? ""
                        let evaluate: (String) -> String? = { Self.expand($0, project: project.url.deletingPathExtension().lastPathComponent,
                            variant: selectedVariant ?? "", date: today, parameters: project.parameters(variant: selectedVariant), output: output, medium: medium.name) }
                        let defaultBase = "Project Outputs for \(project.url.deletingPathExtension().lastPathComponent)"
                        let components = [base,
                            setting("OutputPathMedia\(n)") == "[Media Name]" ? "[Media Name]" : (setting("OutputPathMediaValue\(n)").flatMap { $0.isEmpty ? nil : $0 } ?? setting("OutputPathMedia\(n)") ?? ""),
                            outputPath]
                        var expanded: [String] = []
                        for (index, component) in components.enumerated() {
                            guard var value = index == 0 && component.isEmpty ? defaultBase : evaluate(component) else { return .needsFolder(component) }
                            if index == 2, !value.isEmpty {
                                let raw = setting("OutputPathOutputerPrefix\(n)") ?? ""
                                guard let prefix = evaluate(raw) else { return .needsFolder(raw) }
                                value = prefix + value
                            }
                            if index == 0, value.isEmpty { expanded.append(defaultBase) }
                            else if !value.isEmpty { expanded.append(value) }
                        }
                        let path = expanded.joined(separator: "/").replacingOccurrences(of: "\\", with: "/")
                        // ponytail: foreign drive and UNC paths require a local folder choice.
                        guard !path.contains(":"), !path.hasPrefix("//") else { return .needsFolder(path) }
                        // Expanded parameters and literals must not lead outside the project folder.
                        guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return .needsFolder(path + " (leaves the project folder)") }
                        return .resolved(outputJobCanonicalURL(URL(filePath: path, relativeTo: project.url.deletingLastPathComponent())))
                    }
                if !settings.folder.isEmpty {
                    do { folders = [.resolved(outputJobCanonicalURL(try OutputGenerationSettings.path(settings.folder, relativeTo: project.url)))] }
                    catch { support = .blocked(String(describing: error)) }
                }
                return Output(index: output.index, type: output.type, name: output.name, category: output.category,
                    format: format.isEmpty ? output.type : format, enabled: output.enabled, support: support,
                    sources: sources, variant: selectedVariant, folders: folders, configuration: configuration, settings: settings)
            }
        }
    }

    /// A Files medium's folder part as a run expands it (CurrentDate, ProjectName, VariantName, project parameters, quoted
    /// literals, [Media Name]); the per-output tokens [Output Type] and [Output Name] stay as written. Nil when invalid.
    public static func folderPart(_ value: String, project: ProjectSession, variant: String?, medium: String) -> String? {
        expand(value, project: project.url.deletingPathExtension().lastPathComponent, variant: variant ?? "", date: today(),
               parameters: project.parameters(variant: variant), output: nil, medium: medium)
    }
    /// Altium resolves CurrentDate as yyyy-MM-dd in local time (a saved path ends `2026-09-28_<project>_1.2`).
    private static func today() -> String { Date.ISO8601FormatStyle(timeZone: .current).year().month().day().format(Date()) }

    /// BatchMode: 0 = CSV, 4 = XML. 1, 2, 3 and 5 occur with unknown meaning; the Swiftium profile format applies with a plan/run notice. Anything else refuses.
    public static func bomBatchModeRefusal(_ value: String?) -> String? {
        switch value ?? "" {
        case "", "0", "1", "2", "3", "5": return nil
        case "4": return "BOM output format XML (BatchMode 4) is not supported; Swiftium writes CSV or Excel only"
        default: return "BOM output BatchMode \(value!) is not a known format; Swiftium writes CSV or Excel only"
        }
    }

    /// Altium's BOM column names against Swiftium's (`ColumnNameFormat=CaptionAsName` prints the first).
    static let altiumColumnNames = ["Quantity": "Quantity", "Designators": "Designator", "Library Reference": "LibRef", "Comment": "Comment", "Footprint": "Footprint", "Fitted": "Fitted"]

    /// The columns of the output's `VisibleOrder` (or `VisibleOrder_Flat`) in order; empty (the full set) without one.
    /// `Description` without such a part parameter is the component description (B1882, goomba output 7).
    /// ponytail: a column that is neither a fixed one, `Description` nor a part parameter is skipped; Altium's other built-in columns are not computed.
    static func bomColumns(_ configuration: [String: String], bom: ProjectBOM) -> [String] {
        let native = Dictionary(uniqueKeysWithValues: altiumColumnNames.map { ($0.value.uppercased(), $0.key) })
        let columns = (configuration["VISIBLEORDER"] ?? "").split(separator: "|").compactMap { name -> String? in
            native[name.uppercased()] ?? bom.parameterNames.first { $0.caseInsensitiveCompare(String(name)) == .orderedSame }
                ?? (name.caseInsensitiveCompare("Description") == .orderedSame ? "Description" : nil)
        }
        return Array(NSOrderedSet(array: columns)) as? [String] ?? columns
    }

    static func configuration(_ output: Int, in section: ProjectSection?) -> [String: String] {
        let prefix = "configuration\(output)_item"
        let entries = section?.entries ?? []
        var result: [String: String] = [:]
        // The ordered BOM column list and the header format keep their order and value under their own names (B1769).
        for item in entries where item.key.lowercased().hasPrefix(prefix) {
            let name = entries.last { $0.key.caseInsensitiveCompare("configuration\(output)_name" + item.key.dropFirst(prefix.count)) == .orderedSame }?.value.lowercased()
            if name == "columnnameformat" { result["COLUMNNAMEFORMAT"] = item.value }
            // The BOM's grouping and sort, raw (an empty GroupOrder lists one line per unit, B1882).
            if name == "grouporder" { result["GROUPORDER"] = item.value }
            if name == "sortorder" { result["SORTORDER"] = item.value }
            if name == "visibleorder" || (name == "visibleorder_flat" && result["VISIBLEORDER"] == nil) {
                result["VISIBLEORDER"] = item.value.split(separator: "|").map { String($0.split(separator: "=", maxSplits: 1)[0]) }.joined(separator: "|")
            }
        }
        var sides = (top: false, bottom: false), printouts = 0
        let merged = entries.filter { $0.key.lowercased().hasPrefix(prefix) }.reduce(into: result) { result, item in
            var fields: [String: String] = [:]
            for field in item.value.split(separator: "|") {
                let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if pair.count == 2 { result[pair[0].uppercased()] = String(pair[1]); fields[pair[0].uppercased()] = String(pair[1]) }
            }
            if fields["RECORD"] == "PcbPrintOut" {
                printouts += 1
                sides.top = sides.top || fields["INCLUDETOPLAYERCOMPONENTS"]?.caseInsensitiveCompare("False") != .orderedSame
                sides.bottom = sides.bottom || fields["INCLUDEBOTTOMLAYERCOMPONENTS"]?.caseInsensitiveCompare("False") != .orderedSame
            }
        }
        // A side counts when any printout of the output includes it, so several printouts are not decided by the last one.
        guard printouts > 0 else { return merged }
        var out = merged
        out["INCLUDETOPLAYERCOMPONENTS"] = sides.top ? "True" : "False"; out["INCLUDEBOTTOMLAYERCOMPONENTS"] = sides.bottom ? "True" : "False"
        return out
    }

    private static func expand(_ value: String, project: String, variant: String, date: String, parameters: [String: String],
                               output: OutputJob.Output?, medium: String) -> String? {
        func template(_ text: String) -> String? {
            // Scan only the original template; inserted names may themselves contain literal brackets or token spellings.
            let replacements = ["[Output Type]": output?.type ?? "[Output Type]", "[Output Name]": output?.name ?? "[Output Name]", "[Media Name]": medium]
            var result = "", cursor = text.startIndex
            while cursor < text.endIndex {
                if text[cursor] == "[" {
                    guard let end = text[cursor...].firstIndex(of: "]"), let replacement = replacements[String(text[cursor...end])] else { return nil }
                    result += replacement
                    cursor = text.index(after: end)
                } else {
                    guard text[cursor] != "]" else { return nil }
                    result.append(text[cursor]); cursor = text.index(after: cursor)
                }
            }
            return result.contains("\0") ? nil : result
        }
        if value.hasPrefix("=") {
            // Split only outside quoted literals, so '+' remains usable in a folder name.
            var terms: [String] = [], term = "", quoted = false
            for character in value.dropFirst() {
                if character == "'" { quoted.toggle() }
                if character == "+", !quoted { terms.append(term); term = "" } else { term.append(character) }
            }
            guard !quoted else { return nil }
            terms.append(term)
            var result = ""
            for term in terms.map({ $0.trimmingCharacters(in: .whitespaces) }) {
                switch term.lowercased() {
                case "projectname": result += project
                case "variantname": result += variant
                case "currentdate": result += date
                case let name where parameters.keys.contains { $0.lowercased() == name }:
                    // Project parameters (PRJ_Project, PRJ_Revision); names compare case-insensitively, as Altium's do. An empty value
                    // writes the parameter's name (PRJ_Revision empty gives `<date>_<name>_PRJ_Revision`).
                    let value = parameters.first { $0.key.lowercased() == name }!.value
                    result += value.isEmpty ? term : value
                default:
                    guard term.count >= 2, term.first == "'", term.last == "'", !term.dropFirst().dropLast().contains("'") else { return nil }
                    guard let literal = template(String(term.dropFirst().dropLast())) else { return nil }
                    result += literal
                }
            }
            return result.contains("\0") ? nil : result
        }
        return template(value)
    }
}

public struct OutputJobStatus: Sendable, Codable {
    public enum State: Sendable, Codable, Equatable {
        case upToDate, stale(String), neverGenerated, altiumOnly
    }
    public struct Record: Sendable, Codable {
        public let generatedAt: Date
        public let files: [String]
        public let fingerprint: String
        public let fileDigests: [String: String]?
    }
    public private(set) var records: [Int: Record] = [:]
    public init() {}
    public static func load(cacheURL: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: cacheURL.path) else { return .init() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: cacheURL))
    }
    public static func cacheURL(for job: URL) -> URL {
        SupportFolder.url
            .appending(path: "Outputs/" + outputJobDigest(Data(job.standardizedFileURL.resolvingSymlinksInPath().path.utf8)) + ".json")
    }
    public mutating func record(output: Int, files: [URL], fingerprint: String, fileDigests: [String: String], cacheURL: URL) async throws {
        var next = self
        next.records[output] = .init(generatedAt: Date(), files: files.map(\.path), fingerprint: fingerprint, fileDigests: fileDigests)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stage = try SafeWrite.Stage(encoder.encode(next), to: cacheURL)
        defer { stage.remove() }
        try await stage.commitAsync()
        self = next
    }
    public func status(for output: OutputJobPlan.Output, fingerprint: String) throws -> State {
        if case .altiumOnly = output.support { return .altiumOnly }
        if case let .blocked(reason) = output.support { return .stale(reason) }
        guard let record = records[output.index] else { return .neverGenerated }
        guard record.fingerprint == fingerprint else { return .stale("Inputs or generator settings changed") }
        guard record.files.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) else { return .stale("Generated file is missing") }
        guard let digests = record.fileDigests else { return .stale("Generated file contents need verification") }
        do {
            for path in record.files {
                guard let expected = digests[path], try outputJobFileDigest(URL(filePath: path)) == expected else {
                    return .stale("Generated file contents changed or are unreadable")
                }
            }
        } catch is CancellationError { throw CancellationError() }
        catch { return .stale("Generated file contents changed or are unreadable") }
        return .upToDate
    }
}

/// One run owns its task; cancelling stream consumption cancels generation and SafeWrite publication.
/// The caller supplies the existing renderer and STEP writer, keeping Session independent of Render and SwiftiumSTEP.
public struct OutputJobRun: Sendable {
    public typealias PDFRenderer = @Sendable ([SchematicOutputPage]) throws -> Data
    /// Writes one board's STEP file (input, board name, options): the file and its notes (`STEPModelLoader.boardFile`).
    public typealias STEPWriter = @Sendable (PCB3DInput, String, PCB3DExportPlan.Options) async throws -> (data: Data, notes: [String])
    public struct Progress: Sendable, Codable {
        public enum Phase: String, Sendable, Codable { case started, written, skipped, failed, cancelled, finished }
        public let phase: Phase
        public let output: Int?
        public var files: [URL] = []
        public var notices: [String] = []
        public var error: String?
        /// Destination being written when a file operation failed; nil for source/cache failures.
        public var accessFolder: URL?
    }
    public let job: OutputJob
    public let url: URL
    public let project: ProjectSession
    private let pdf: PDFRenderer
    private let step: STEPWriter?
    /// `step` nil: ExportSTEP outputs are blocked.
    public init(job: OutputJob, url: URL, project: ProjectSession, pdf: @escaping PDFRenderer, step: STEPWriter? = nil) {
        self.job = job; self.url = url; self.project = project; self.pdf = pdf; self.step = step
    }
    public func plan(variant: String? = nil) -> OutputJobPlan { .init(job: job, project: project, variant: variant, canWriteSTEP: step != nil) }

    /// `version` is the generator-behaviour tag mixed into the digest; tests pass an older one to build pre-change cache records.
    public func fingerprint(for output: OutputJobPlan.Output, version: String = "Q8a-3") async throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(output)
        data += try encoder.encode(job)
        data += project.document.originalData
        if let template = try templateURL(output) { data += try await cancellableDetached { try Self.readTemplate(template) } }
        // Compilation, variants, linked images and harnesses can affect more than the named source.
        let paths = Set(output.sources + project.sheets + project.references.filter { $0.kind == "harness" }.flatMap(\.candidates).map { URL(filePath: $0) }).sorted { $0.path < $1.path }
        for path in paths {
            try Task.checkCancellation()
            data += Data(path.path.utf8)
            if path.pathExtension.lowercased() == "schdoc" {
                let sheet = try await project.schematic(at: path.path).current.document
                data += try await cancellableDetached { try sheet.isASCII ? sheet.originalData : sheet.preservingData(sheet.schematic) }
                for name in sheet.schematic.imageAssets.keys.sorted() { data += Data(name.utf8); data += sheet.schematic.imageAssets[name]! }
            } else if path.pathExtension.lowercased() == "pcbdoc" {
                let board = try await project.pcb(at: path.path).current.document
                data += try await cancellableDetached { try board.preservingData() }
            } else { data += try Data(contentsOf: path) }
        }
        let theme = await project.schematicTheme, mask = await project.maskDefaults
        data += Data("\(version):\(theme.rawValue):\(mask.solder):\(mask.paste)".utf8)
        return outputJobDigest(data)
    }

    public func status(cacheURL: URL) async throws -> [Int: OutputJobStatus.State] {
        let cache = try await cancellableDetached { try OutputJobStatus.load(cacheURL: cacheURL) }
        var result: [Int: OutputJobStatus.State] = [:]
        for output in plan().outputs {
            if case .altiumOnly = output.support { result[output.index] = .altiumOnly; continue }
            do {
                let fingerprint = try await fingerprint(for: output)
                result[output.index] = try await cancellableDetached { try cache.status(for: output, fingerprint: fingerprint) }
                try Task.checkCancellation()
            }
            catch is CancellationError { throw CancellationError() }
            catch { result[output.index] = .stale(String(describing: error)) }
        }
        return result
    }

    public func run(outputs: [Int]? = nil, variant: String? = nil, destination: URL? = nil, cacheURL: URL? = nil) -> AsyncStream<Progress> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    guard project.url.pathExtension.lowercased() == "prjpcb" else {
                        throw CommandError.refused(reason: "Output generation requires a .PrjPcb project; standalone output jobs are read-only")
                    }
                    guard job.groups.count == 1 else { throw CommandError.refused(reason: "Generation requires one output group; inspect multiple groups without generating") }
                    let plan = plan(variant: variant)
                    if let outputs, !Set(outputs).isSubset(of: Set(plan.outputs.map(\.index))) {
                        throw CommandError.invalidArgument("Unknown output index")
                    }
                    if let cacheURL {
                        try project.validateOutputDestination(cacheURL, additionalSources: [url])
                        let root = project.url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path + "/"
                        guard !cacheURL.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(root) else {
                            throw CommandError.refused(reason: "Output status cache must be outside the project folder")
                        }
                    }
                    var cache = try cacheURL.map { try OutputJobStatus.load(cacheURL: $0) } ?? .init()
                    var publishedTargets = Set<String>()
                    for output in plan.outputs where outputs?.contains(output.index) ?? output.enabled {
                        try Task.checkCancellation()
                        var notices: [String] = []
                        switch output.support {
                        case .altiumOnly:
                            continuation.yield(.init(phase: .skipped, output: output.index, error: "Output not run by Swiftium")); continue
                        case let .blocked(reason):
                            continuation.yield(.init(phase: .failed, output: output.index, error: reason)); continue
                        case let .supported(_, notice): notices = notice.map { [$0] } ?? []
                        }
                        continuation.yield(.init(phase: .started, output: output.index, notices: notices))
                        var written: [URL] = []
                        var accessFolder: URL?
                        do {
                            let folders = try output.folders.map { folder -> URL in
                                if let destination { return destination }
                                switch folder {
                                case let .resolved(url): return url
                                case let .needsFolder(expression): throw CommandError.refused(reason: "Choose an output folder: \(expression)")
                                }
                            }
                            // Names are checked against every other planned output so separate or --only runs cannot replace each other's files.
                            if let mine = plannedNames(output) {
                                // macOS volumes are case-insensitive by default: compare folded identities.
                                let fold = Self.fold
                                let places = Set(folders.map { fold($0.standardizedFileURL.path) }), folded = Set(mine.map(fold))
                                for other in plan.outputs where other.index != output.index {
                                    guard let names = plannedNames(other), !Set(names.map(fold)).isDisjoint(with: folded) else { continue }
                                    let theirs = other.folders.compactMap { folder -> String? in
                                        if let destination { return fold(destination.standardizedFileURL.path) }
                                        if case let .resolved(url) = folder { return fold(url.standardizedFileURL.path) }
                                        return nil
                                    }
                                    if !places.isDisjoint(with: theirs) { throw CommandError.refused(reason: "Output \(output.index) and output \(other.index) would write the same file name; set distinct filenames in Settings") }
                                }
                            }
                            let before = try await fingerprint(for: output)
                            let generated = try await generate(output)
                            notices += generated.notices
                            guard try await fingerprint(for: output) == before else { throw CommandError.refused(reason: "Inputs changed during generation; run again") }
                            let targets = Set(folders).flatMap { folder in generated.files.map { (folder.appending(path: $0.name), $0.data) } }
                            let digests = try await cancellableDetached {
                                try targets.reduce(into: [String: String]()) { digests, target in
                                    try Task.checkCancellation()
                                    digests[target.0.path] = outputJobDigest(target.1)
                                }
                            }
                            let canonicalTargets = Set(targets.map { Self.fold($0.0.standardizedFileURL.resolvingSymlinksInPath().path) })
                            guard canonicalTargets.count == targets.count else { throw CommandError.refused(reason: "Output file names collide") }
                            guard publishedTargets.isDisjoint(with: canonicalTargets) else { throw CommandError.refused(reason: "Outputs in this job target the same file; choose distinct filenames or folders") }
                            publishedTargets.formUnion(canonicalTargets)
                            var inputs = [url] + output.sources + (cacheURL.map { [$0] } ?? [])
                            if let template = try templateURL(output) { inputs.append(template) }
                            for path in project.sheets {
                                let sheet = try await project.schematic(at: path.path).current.document
                                inputs += Self.linkedImages(sheet, at: path)
                            }
                            for (target, _) in targets {
                                try project.validateOutputDestination(target, additionalSources: inputs)
                            }
                            let fabrication: Bool
                            if case let .supported(generator, _) = output.support { fabrication = generator == .gerber || generator == .drill }
                            else { fabrication = false }
                            if fabrication {
                                // Refuse obsolete files before publication; never delete files based on cache ownership.
                                let expected = Set(targets.map { DocumentStore.locator($0.0.path) })
                                var directories = Set(targets.map { $0.0.deletingLastPathComponent() })
                                let stem = output.settings.filename.isEmpty ? "Output-\(output.index)" : output.settings.filename
                                for folder in Set(folders) where FileManager.default.fileExists(atPath: folder.path) {
                                    directories.formUnion(try Self.listing(folder).filter { $0.lastPathComponent.hasPrefix(stem + "-") })
                                }
                                for directory in directories where FileManager.default.fileExists(atPath: directory.path) {
                                    let existing = try Self.listing(directory)
                                    let extra = existing.filter { !expected.contains(DocumentStore.locator($0.path)) }.map(\.lastPathComponent).sorted()
                                    guard extra.isEmpty else {
                                        let listed = extra.prefix(10).joined(separator: ", ") + (extra.count > 10 ? ", and \(extra.count - 10) more" : "")
                                        throw CommandError.refused(reason: "Obsolete fabrication files or unrelated files in \(directory.path): \(listed); nothing was deleted. Choose a fresh output folder before rerunning")
                                    }
                                }
                            }
                            if fabrication {
                                var staged: [(stage: URL, destination: URL)] = []
                                defer { for set in staged { try? FileManager.default.removeItem(at: set.stage) } }
                                let sets = Dictionary(grouping: targets, by: { $0.0.deletingLastPathComponent() })
                                for directory in sets.keys.sorted(by: { $0.path < $1.path }) {
                                    accessFolder = directory.deletingLastPathComponent()
                                    try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
                                    let stage = directory.deletingLastPathComponent().appending(path: ".swiftium-fabrication-" + UUID().uuidString)
                                    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                                    staged.append((stage, directory))
                                    for (target, bytes) in sets[directory]! {
                                        try Task.checkCancellation()
                                        try project.validateOutputDestination(target, additionalSources: inputs)
                                        try SafeWrite.write(bytes, to: stage.appending(path: target.lastPathComponent), replacing: false)
                                    }
                                }
                                let publishing = staged
                                staged = [] // SafeWrite owns cleanup and retains old sets if rollback fails.
                                accessFolder = nil // Batch publication may fail in any set; do not blame the last staged folder.
                                try SafeWrite.replaceDirectories(publishing)
                                written = targets.map(\.0)
                            } else {
                                for (target, bytes) in targets {
                                    try Task.checkCancellation()
                                    accessFolder = target.deletingLastPathComponent()
                                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                                    try project.validateOutputDestination(target, additionalSources: inputs)
                                    let stage = try SafeWrite.Stage(bytes, to: target)
                                    defer { stage.remove() }
                                    try await stage.commitAsync()
                                    written.append(target)
                                }
                            }
                            accessFolder = nil
                            try Task.checkCancellation()
                            guard try await fingerprint(for: output) == before else { throw CommandError.refused(reason: "Inputs changed during publication; outputs are stale") }
                            try await cancellableDetached {
                                for (target, _) in targets {
                                    guard try outputJobFileDigest(target) == digests[target.path] else {
                                        throw CommandError.refused(reason: "Generated file changed during publication; outputs are stale")
                                    }
                                }
                            }
                            try Task.checkCancellation()
                            if let cacheURL { try await cache.record(output: output.index, files: written, fingerprint: before, fileDigests: digests, cacheURL: cacheURL) }
                            continuation.yield(.init(phase: .written, output: output.index, files: written, notices: notices))
                        } catch is CancellationError {
                            continuation.yield(.init(phase: .cancelled, output: output.index, files: written, notices: notices)); continuation.finish(); return
                        } catch {
                            continuation.yield(.init(phase: .failed, output: output.index, files: written, notices: notices, error: String(describing: error), accessFolder: accessFolder))
                        }
                    }
                    continuation.yield(.init(phase: .finished, output: nil))
                } catch is CancellationError { continuation.yield(.init(phase: .cancelled, output: nil)) }
                catch { continuation.yield(.init(phase: .failed, output: nil, error: String(describing: error))) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One generated file; `name` is relative to the output folder (fabrication files sit in a per-board subfolder).
    public struct File: Sendable { public let name: String; public let data: Data }

    /// Generates one planned output in memory for a live preview: nothing is written, no folder is needed and no status
    /// record changes. `settings` previews unsaved drafts (e.g. a Gerber layer selection). Runs detached; cancelling the
    /// calling task cancels generation.
    public func preview(_ output: OutputJobPlan.Output, settings: OutputGenerationSettings? = nil) async throws -> (files: [File], notices: [String]) {
        var output = output
        switch output.support {
        case .altiumOnly: throw CommandError.refused(reason: "Output not run by Swiftium")
        case let .blocked(reason): throw CommandError.refused(reason: reason)
        case let .supported(_, notice):
            if let settings { output = .init(index: output.index, type: output.type, name: output.name, category: output.category, format: output.format,
                enabled: output.enabled, support: output.support, sources: output.sources, variant: output.variant, folders: output.folders,
                configuration: output.configuration, settings: try settings.validated()) }
            let generated = try await cancellableDetached { [self, output] in try await generate(output) }
            return (generated.files, (notice.map { [$0] } ?? []) + generated.notices)
        }
    }
    /// Lists a user-chosen folder that may itself be a symlink (listing the link URL fails).
    private static func listing(_ folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: nil)
    }
    private static func linkedImages(_ sheet: SchematicDocument, at url: URL) -> [URL] {
        sheet.schematic.drawingOrder.compactMap { id in
            guard let node = sheet.schematic.nodes[id], case .image = node.content,
                !["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""), let name = node.properties["FILENAME"] else { return nil }
            return try? SchematicLinkedImages.resolve(name, relativeTo: url.deletingLastPathComponent().resolvingSymlinksInPath())
        }
    }
    private static func readTemplate(_ url: URL) throws -> Data {
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        guard bytes.count <= 64*1024*1024 else { throw CommandError.invalidArgument("Excel template exceeds 64 MB limit") }
        return bytes
    }
    private func templateURL(_ output: OutputJobPlan.Output) throws -> URL? {
        guard !output.settings.template.isEmpty else { return nil }
        let url = try OutputGenerationSettings.path(output.settings.template, relativeTo: project.url)
        guard ["xlsx", "xltx"].contains(url.pathExtension.lowercased()) else { throw CommandError.invalidArgument("Use an .xlsx or .xltx template; legacy .xls/.xlt templates are unsupported") }
        return url
    }
    /// Default names follow Altium's; other generators stay unverified (`Output-<index>`).
    private func projectStem() -> String { project.url.deletingPathExtension().lastPathComponent }
    /// The runner's file stem, shared with the app's folder tree.
    /// A wire list of one document (member sheet or PcbDoc; `sheets` = the project's sheets) is named after that document.
    public static func stem(_ output: OutputJobPlan.Output, _ generator: OutputJobPlan.Generator, project: String, sheets: [URL] = []) -> String {
        let named = output.settings.filename
        let scoped = output.sources.count == 1 && Set(output.sources) != Set(sheets) ? output.sources[0].deletingPathExtension().lastPathComponent : project
        return !named.isEmpty ? named : generator == .bom ? "\(output.name)-\(project)" : generator == .wirelist ? scoped : "Output-\(output.index)"
    }
    /// One drawing PDF per source board: `<stem>.pdf`, or `<stem>-<n>.pdf` for several boards.
    public static func drawingNames(_ stem: String, count: Int) -> [String] { count == 1 ? [stem + ".pdf"] : (1...max(1, count)).map { "\(stem)-\($0).pdf" } }
    /// One STEP file per source board: `<PcbDoc name>.step` (as Altium's STEP export names it), or `<filename>[-<n>].step` when set.
    public static func stepNames(_ output: OutputJobPlan.Output) -> [String] {
        let named = output.settings.filename
        if named.isEmpty { return output.sources.map { $0.deletingPathExtension().lastPathComponent + ".step" } }
        return output.sources.count == 1 ? [named + ".step"] : output.sources.indices.map { "\(named)-\($0 + 1).step" }
    }
    public static func pickPlaceName(_ output: OutputJobPlan.Output, _ source: URL, _ index: Int) -> String {
        output.settings.filename.isEmpty ? "Pick Place for \(source.deletingPathExtension().lastPathComponent).csv" : "\(output.settings.filename)-\(index + 1).csv"
    }
    /// macOS volumes are case-insensitive and Unicode-normalising by default: target identity is compared folded.
    static func fold(_ text: String) -> String { text.precomposedStringWithCanonicalMapping.lowercased() }
    /// A generated name must be one plain path component: imported output names and PCB names are not trusted.
    private static func checkComponent(_ name: String) throws {
        guard OutputJobText.isValidWindowsComponent(name), !name.contains(where: { "/\\:\0".contains($0) || $0.isNewline }) else {
            throw CommandError.refused(reason: "Unsafe output file name: \(name.isEmpty ? "(empty)" : name); set a filename in Settings")
        }
    }
    /// File names a single-file output will publish, or nil when they depend on generated content (fabrication).
    private func plannedNames(_ output: OutputJobPlan.Output) -> [String]? {
        guard case let .supported(generator, _) = output.support else { return nil }
        let stem = Self.stem(output, generator, project: projectStem(), sheets: project.sheets)
        switch generator {
        case .bom: return [stem + (output.settings.bomFormat == .xlsx ? ".xlsx" : ".csv")]
        case .wirelist: return [stem + (output.settings.netlist == .json ? ".json" : ".NET")]
        // ponytail: separate pages are planned one per source sheet; extra pages of a multi-page sheet are not predicted.
        case .schematicPDF: return output.settings.separateSheets ? output.sources.indices.map { "\(stem)-\($0 + 1).pdf" } : [stem + ".pdf"]
        case .pickPlace: return output.sources.indices.map { Self.pickPlaceName(output, output.sources[$0], $0) }
        case .assemblyDrawing, .fabricationDrawing: return Self.drawingNames(stem, count: output.sources.count)
        case .step: return Self.stepNames(output)
        case .gerber, .drill: return nil
        }
    }
    private func generate(_ output: OutputJobPlan.Output) async throws -> (files: [File], notices: [String]) {
        guard case let .supported(generator, _) = output.support else { return ([], []) }
        var files: [File] = [], notices: [String] = []
        let stem = Self.stem(output, generator, project: projectStem(), sheets: project.sheets)
        try Self.checkComponent(stem)
        switch generator {
        case .bom:
            // A BomDoc source: the output's own columns over the compile plus the BomDoc's manual lines, the output's NotFitted
            // keeping not-fitted units, as Altium 26.1.1 writes it (B1881).
            let bomDoc = output.sources.count == 1 && output.sources[0].pathExtension.lowercased() == "bomdoc" ? output.sources[0] : nil
            // Either source: the variant's Not Fitted units only with the output's `NotFitted=True`, on their own lines with
            // quantity 0, as Altium 26.1.1 writes them (B1895, owner's native PROD01 BOMs: NotFitted=False leaves them out).
            let keepNotFitted = output.configuration["NOTFITTED"]?.caseInsensitiveCompare("True") == .orderedSame
            let bom = try await project.billOfMaterials(variant: output.variant, bomDoc: bomDoc, includeNotFitted: keepNotFitted,
                                                        groupOrder: output.configuration["GROUPORDER"], sortOrder: output.configuration["SORTORDER"])
            let native = output.settings.columns.isEmpty ? OutputJobPlan.bomColumns(output.configuration, bom: bom) : []
            let table = try bom.table(columns: output.settings.columns + native, fittedOnly: output.settings.fittedOnly || !keepNotFitted, notFittedCountZero: true)
            if output.settings.bomFormat == .xlsx {
                let template = try templateURL(output)
                let fields = project.parameters(variant: output.variant).merging(["ProjectName": project.url.deletingPathExtension().lastPathComponent, "ProjectFileName": project.url.lastPathComponent,
                              "VariantName": output.variant ?? "", "Title": project.url.deletingPathExtension().lastPathComponent], uniquingKeysWith: { _, reserved in reserved })
                let (bytes, warnings) = try await cancellableDetached {
                    var warnings: [String] = []
                    let bytes = try BOMWorkbook.write(columns: table.columns, rows: table.rows, fields: fields, template: template.map { try Self.readTemplate($0) }, warnings: &warnings)
                    return (bytes, warnings)
                }
                files = [File(name: stem + ".xlsx", data: bytes)]
                notices += warnings
            } else {
                // Altium's header names are for the CSV only: the xlsx keeps Swiftium's names, which BOMWorkbook's template columns map.
                var header = table.columns
                if !native.isEmpty, output.configuration["COLUMNNAMEFORMAT"]?.caseInsensitiveCompare("CaptionAsName") == .orderedSame {
                    // A BomDoc-sourced BOM captions Comment "Name", as ActiveBOM does; a [Project] one "Comment".
                    header = header.map { bomDoc != nil && $0 == "Comment" ? "Name" : OutputJobPlan.altiumColumnNames[$0] ?? $0 }
                }
                let text = ([header] + table.rows).map { row in row.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",") + "\r\n" }.joined()
                files = [File(name: stem + ".csv", data: Data(text.utf8))]
            }
        case .wirelist:
            let json = output.settings.netlist == .json
            let scope = Set(output.sources) == Set(project.sheets) ? nil : output.sources.first
            files = [File(name: stem + (json ? ".json" : ".NET"), data: try await project.netlistOutput(variant: output.variant, format: json ? .json : .wirelist, source: scope))]
        case .schematicPDF:
            var pages: [SchematicOutputPage] = []
            for source in output.sources { pages += try await project.schematicOutput(sheet: source.path, variant: output.variant) }
            if output.settings.separateSheets {
                files = try pages.enumerated().map { File(name: "\(stem)-\($0.offset+1).pdf", data: try pdf([$0.element])) }
            } else { files = [File(name: stem + ".pdf", data: try pdf(pages))] }
        case .pickPlace:
            var configuration = output.configuration
            if let units = output.settings.pickPlaceUnits { configuration["UNITS"] = units }
            if let flip = output.settings.pickPlaceYFlip { configuration["YFLIP"] = flip ? "True" : "False" }
            if let variations = output.settings.pickPlaceVariations { configuration["INCLUDEVARIATIONS"] = variations ? "True" : "False" }
            let options = try PickPlace.Options(pickPlaceView: configuration)
            for (index, source) in output.sources.enumerated() {
                let name = Self.pickPlaceName(output, source, index)
                try Self.checkComponent(name)
                files.append(File(name: name, data: try await project.pickPlaceTable(at: source.path, variant: output.variant, options: options).csv()))
            }
        case .assemblyDrawing, .fabricationDrawing:
            let names = Self.drawingNames(stem, count: output.sources.count)
            for (source, name) in zip(output.sources, names) {
                var pages = try await project.boardDrawing(at: source.path, kind: generator == .assemblyDrawing ? .assembly : .fabrication,
                                                           notes: output.settings.fabNotes ?? [], variant: output.variant)
                // A native PcbPrintOut that excludes one side's components (limesdr's separate TOP and BOT outputs) writes only the other page.
                if generator == .assemblyDrawing {
                    let off = { (key: String) in output.configuration[key]?.caseInsensitiveCompare("False") == .orderedSame }
                    let kept = pages.filter { !($0.name == "Assembly Top" && off("INCLUDETOPLAYERCOMPONENTS")) && !($0.name == "Assembly Bottom" && off("INCLUDEBOTTOMLAYERCOMPONENTS")) }
                    if !kept.isEmpty { pages = kept }
                }
                files.append(File(name: name, data: try pdf(pages)))
            }
        case .step:
            guard let step else { throw CommandError.refused(reason: "no STEP writer") }
            for (source, name) in zip(output.sources, Self.stepNames(output)) {
                try Self.checkComponent(name)
                let (input, notFitted) = try await project.stepExportInput(at: source.path, variant: output.variant)
                var (options, issues) = PCB3DExportPlan.Options.exportSTEPView(output.configuration, board: input.board)
                options.omitted = notFitted
                let written = try await step(input, source.deletingPathExtension().lastPathComponent, options)
                files.append(File(name: name, data: written.data))
                notices += issues + written.notes
            }
        case .gerber, .drill:
            notices.append("Uses Swiftium's metric fabrication profile; native layer and precision settings are not applied")
            var explicitLayers: [String: Set<GerberLayerID>]?
            if generator == .gerber, output.settings.gerberLayers != nil {
                let available = try await project.gerberLayerCatalogue(sources: output.sources.map(\.path))
                explicitLayers = try output.settings.resolvedGerberLayers(available, relativeTo: project.url)
            }
            // Native GerberView `IncludeUnconnectedMidLayerPads=False` (OpenRex OutJob) removes unused inner lands; absent keeps them.
            let includeUnconnected = generator != .gerber || output.configuration["INCLUDEUNCONNECTEDMIDLAYERPADS"]?.caseInsensitiveCompare("False") != .orderedSame
            if !includeUnconnected { notices.append("Applies the job's IncludeUnconnectedMidLayerPads=False: unconnected inner pad and via lands are removed") }
            for (index, source) in output.sources.enumerated() {
                let fabrication = try await project.fabricationOutput(at: source.path, absoluteOrigin: output.settings.absoluteOrigin,
                                                                      includeUnconnectedMidLayerPads: includeUnconnected)
                notices += fabrication.warnings
                let board = OutputGenerationSettings.relativePath(source, to: project.url)
                let chosenLayers = explicitLayers?[board]
                if let chosenLayers, !chosenLayers.isSubset(of: Set(fabrication.files.compactMap(\.layer))) {
                    throw CommandError.invalidArgument("Gerber layers changed while generating \(board)")
                }
                let selected = fabrication.files.filter { file in
                    let settings = output.settings
                    if generator == .drill { return file.name.hasSuffix(".drl") }
                    if file.name.hasSuffix(".drl") { return settings.includeDrill }
                    if file.name.hasSuffix(".gbrjob") { return false }
                    if let chosenLayers { return file.layer.map(chosenLayers.contains) ?? false }
                    if file.function.hasPrefix("Copper,") { return settings.includeCopper }
                    if file.function.hasPrefix("Soldermask,") { return settings.includeMask }
                    if file.function.hasPrefix("Paste,") { return settings.includePaste }
                    if file.function.hasPrefix("Legend,") { return settings.includeLegend }
                    if file.function.hasPrefix("OtherDrawing,") { return settings.includeMechanical }
                    if file.function.hasPrefix("Profile,") { return settings.includeProfile }
                    return false
                }
                guard !selected.isEmpty else { throw CommandError.invalidArgument("Select at least one fabrication layer") }
                if generator == .gerber, let original = fabrication.files.first(where: { $0.name.hasSuffix(".gbrjob") }) {
                    guard var manifest = try JSONSerialization.jsonObject(with: original.data) as? [String: Any],
                          let attributes = manifest["FilesAttributes"] as? [[String: Any]] else { throw CommandError.invalidArgument("Invalid fabrication manifest") }
                    let names = Set(selected.map(\.name))
                    manifest["FilesAttributes"] = attributes.filter { ($0["Path"] as? String).map(names.contains) == true }
                    files.append(File(name: "\(stem)-\(index + 1)/" + original.name, data: try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) + Data([10])))
                }
                for file in selected {
                    // Keep the job's relative paths valid by retaining the fabrication file names in a board subfolder.
                    files.append(File(name: "\(stem)-\(index + 1)/" + file.name, data: file.data))
                }
            }
        }
        return (files, notices)
    }
}

private func outputJobDigest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

private func outputJobFileDigest(_ url: URL) throws -> String {
    guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
        throw CommandError.refused(reason: "Generated output is not a regular file")
    }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var hash = SHA256()
    while true {
        try Task.checkCancellation()
        let bytes = try file.read(upToCount: 65536) ?? Data()
        if bytes.isEmpty { break }
        hash.update(data: bytes)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

func outputJobCanonicalURL(_ url: URL) -> URL {
    var ancestor = url, descendants: [String] = []
    while !FileManager.default.fileExists(atPath: ancestor.path),
          (try? FileManager.default.attributesOfItem(atPath: ancestor.path)[.type]) as? FileAttributeType != .typeSymbolicLink, ancestor.path != "/" {
        descendants.append(ancestor.lastPathComponent)
        ancestor.deleteLastPathComponent()
    }
    return descendants.reversed().reduce(ancestor.resolvingSymlinksInPath().standardizedFileURL) { $0.appending(path: $1) }
}
