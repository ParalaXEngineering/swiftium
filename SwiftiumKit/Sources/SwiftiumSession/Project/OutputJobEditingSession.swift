import AltiumFormats
import Foundation
import SwiftiumFileIO
import SwiftiumModel

public struct OutputJobCommand: Command {
    public let edit: OutputJobEdit
    public let group: Int
    /// The project's variants now, which variant edits are checked against; nil keeps the names the editor opened with.
    /// A shared editor outlives variant changes, so each caller passes its project's current names (bytes and history stay).
    public let variantNames: [String]?
    public init(_ edit: OutputJobEdit, group: Int = 1, variantNames: [String]? = nil) {
        self.edit = edit; self.group = group; self.variantNames = variantNames
    }
    public func apply(to document: OutputJobText) throws(CommandError) -> OutputJobText {
        let checked = variantNames.map { OutputJobText(originalData: document.originalData, variantNames: $0, usesWindows1252: document.usesWindows1252, document: document.document) } ?? document
        do { return try checked.replacing(edit, group: group) }
        catch { throw .refused(reason: String(describing: error)) }
    }
}

public struct OutputJobArchive: EditingArchive {
    public typealias Document = OutputJobText
    public typealias Edit = OutputJobCommand
    let variantNames: [String]?
    let usesWindows1252: Bool
    /// The opened job's `OutputJobText.document`: a recovered job keeps it.
    let document: DocumentID
    public func check(_ next: OutputJobText, from current: OutputJobText) async throws { _ = try await savedData(next) }
    public func savedData(_ document: OutputJobText) async throws -> Data {
        _ = try OutputJobText(data: document.originalData, usesWindows1252: document.usesWindows1252)
        WorkCount.record(.verify, document.document)
        return document.originalData
    }
    public func recoveryArchive(_ data: Data, assets: [String: Data], url: URL) async throws -> (Self, OutputJobText) {
        let recovered = try OutputJobText(data: data, variantNames: variantNames, usesWindows1252: usesWindows1252, document: document)
        WorkCount.record(.parse, document)
        return (self, recovered)
    }
}

public typealias OutputJobEditingSession = EditingSession<OutputJobArchive>

/// A private, byte-preserving modal draft. Preparing it consumes no authoritative history or output identities.
public struct OutputJobDraft: Sendable {
    public let base: VersionToken
    public private(set) var job: OutputJob
    public private(set) var commands: [OutputJobCommand] = []
    /// Effective native sources of the draft's first group, using the runner's record-over-envelope precedence.
    public private(set) var sources: [Int: String] = [:]
    private var document: OutputJobText
    init(base: VersionToken, document: OutputJobText) throws {
        self.base = base; self.document = document; job = try OutputJob(data: document.originalData)
        refreshSources()
    }
    public func applying(_ edits: [OutputJobEdit], variantNames: [String]?) async throws -> Self {
        try await cancellableDetached {
            var next = self
            for edit in edits {
                try Task.checkCancellation()
                let command = OutputJobCommand(edit, variantNames: variantNames)
                next.document = try command.apply(to: next.document); next.commands.append(command)
            }
            next.job = try OutputJob(data: next.document.originalData)
            next.refreshSources()
            return next
        }
    }
    private mutating func refreshSources() {
        guard let group = job.groups.first else { sources = [:]; return }
        let section = job.sections.first { $0.name.caseInsensitiveCompare("OutputGroup\(group.index)") == .orderedSame }
        sources = Dictionary(uniqueKeysWithValues: group.outputs.map { output in
            let stored = OutputJobPlan.configuration(output.index, in: section)["DOCUMENTPATH"] ?? ""
            return (output.index, stored.isEmpty ? output.documentPath : stored)
        })
    }
}

extension EditingSession where Archive == OutputJobArchive {
    public static func open(at url: URL, variantNames: [String]? = nil, document id: DocumentID = DocumentID()) async throws -> OutputJobEditingSession {
        let backing = URL(filePath: DocumentStore.locator(url.path)), backups = SafeWrite.backupDirectory
        let document = try await Task.detached {
            let document = try OutputJobText(data: InterruptedSave.read(url, backups: backups), variantNames: variantNames, document: id)
            WorkCount.record(.parse, id)
            return document
        }.value
        let session = DocumentSession(document, historyLimit: 100, historyCost: { $0.originalData.count + $1.originalData.count },
            changes: { _, _ in .init(categories: ["outputs"]) }, equal: { $0.originalData == $1.originalData })
        return .init(archive: OutputJobArchive(variantNames: variantNames, usesWindows1252: document.usesWindows1252, document: id), session: session, url: url, backingURL: backing, diskBytes: document.originalData)
    }
    /// Model-only query for the Outputs tab; the app never needs a format import.
    public func outputJob() async throws -> OutputJob { try OutputJob(data: await current.document.originalData) }
    public func outputJob(_ document: OutputJobText) throws -> OutputJob { try OutputJob(data: document.originalData) }
    public func outputJobStructureChanged(from before: OutputJobText, to after: OutputJobText) throws -> Bool { try !before.hasSameOutputStructure(as: after) }
    public func outputJobDraft(base: VersionToken) async throws -> OutputJobDraft {
        let current = await current
        guard current.token == base else { throw CommandError.staleVersion(base: base, current: current.token) }
        return try await cancellableDetached { try OutputJobDraft(base: base, document: current.document) }
    }
    public func outputJobAuthoringIssue() async -> String? { await current.document.authoringIssue() }
    public func outputJobAuthoringIssue(_ document: OutputJobText) -> String? { document.authoringIssue() }
}

extension ProjectSession {
    /// Stored sources are exact member paths relative to this project's file; whole-project generators have one scope.
    public nonisolated func outputJobSourceChoices(for generator: OutputJobGenerator) -> [String] {
        if generator.usesWholeProject { return [generator.defaultSource] }
        var result = generator.usesPCB ? [] : [generator.defaultSource], seen = Set<String>()
        let kinds: Set = generator == .wirelist ? ["schdoc", "pcbdoc"] : [generator.usesPCB ? "pcbdoc" : "schdoc"]
        for reference in references where kinds.contains(reference.kind) && reference.status == .found {
            guard let candidate = reference.candidates.first else { continue }
            let path = OutputGenerationSettings.relativePath(URL(filePath: candidate), to: url)
            if seen.insert(path).inserted { result.append(path) }
        }
        return result
    }
    public nonisolated func outputJobSource(_ source: String?, for generator: OutputJobGenerator) throws(CommandError) -> String {
        guard url.pathExtension.lowercased() == "prjpcb" else { throw .refused(reason: "Output authoring needs a .PrjPcb project") }
        let choices = outputJobSourceChoices(for: generator)
        if let source {
            let normalized = source.replacingOccurrences(of: "\\", with: "/")
            guard choices.contains(normalized) else { throw .invalidArgument("Choose an exact project-relative source; \(generator.rawValue) offers: \(choices.joined(separator: ", "))") }
            return normalized
        }
        guard let first = choices.first else { throw .refused(reason: "No readable project source for \(generator.rawValue)") }
        return first
    }
}
