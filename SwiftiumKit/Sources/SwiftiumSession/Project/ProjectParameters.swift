import AltiumFormats
import Foundation
import SwiftiumModel

public enum ProjectParameterEdit: Command {
    case replace([ProjectParameter])
    case variant(VariantEdit)
    case erc(ProjectERCOptions)
    case properties([ProjectParameter], ProjectERCOptions)
    case set(name: String, value: String)
    case remove(name: String)
    public init(_ rows: [ProjectParameter]) { self = .replace(rows) }
    public func apply(to document: ProjectDocument) throws(CommandError) -> ProjectDocument {
        var rows = document.parameterRows
        func index(named name: String) throws(CommandError) -> Int? {
            let matches = rows.indices.filter { rows[$0].name.caseInsensitiveCompare(name) == .orderedSame }
            guard matches.count < 2 else { throw .invalidArgument("Ambiguous project parameter: \(name)") }
            return matches.first
        }
        switch self {
        case let .properties(rows, options):
            do { return try document.replacingParameters(rows).replacingERCOptions(options) } catch { throw .refused(reason: String(describing: error)) }
        case .erc(let options):
            do { return try document.replacingERCOptions(options) } catch { throw .refused(reason: String(describing: error)) }
        case .variant(let edit):
            do { return try edit.apply(to: document) } catch { throw .refused(reason: String(describing: error)) }
        case .replace(let replacement): rows = replacement
        case let .set(name, value):
            if let index = try index(named: name) { rows[index].value = value }
            else { rows.append(.init(name: name, value: value)) }
        case .remove(let name):
            guard let index = try index(named: name) else { throw .invalidArgument("Project parameter missing: \(name)") }
            rows.remove(at: index)
        }
        do { return try document.replacingParameters(rows) }
        catch { throw .refused(reason: String(describing: error)) }
    }
}

public struct ProjectParameterArchive: EditingArchive {
    public typealias Document = ProjectDocument
    public typealias Edit = ProjectParameterEdit
    public func check(_ next: ProjectDocument, from current: ProjectDocument) async throws {
        _ = try await savedData(next)
    }
    public func savedData(_ document: ProjectDocument) async throws -> Data {
        let data = document.preservingData(), reopened = try ProjectDocument(data: document.originalData)
        guard reopened.parameterRows == document.parameterRows, reopened.ercOptions == document.ercOptions else { throw CommandError.refused(reason: "Project parameter verification failed") }
        return data
    }
    public func recoveryArchive(_ data: Data, assets: [String: Data], url: URL) async throws -> (Self, ProjectDocument) { (self, try ProjectDocument(data: data)) }
}
public typealias ProjectParameterEditingSession = EditingSession<ProjectParameterArchive>

public enum ProjectParameterAction: Sendable {
    case edit(ProjectParameterEdit), undo, redo
}

public struct ProjectParameterState: Sendable {
    public let rows: [ProjectParameter]
    public let options: ProjectERCOptions
    public let version: VersionToken
    public let dirty: Bool
    public let undoCount, redoCount: Int
}

extension EditingSession where Archive == ProjectParameterArchive {
    public func parameterState() async -> ProjectParameterState {
        let state = await state()
        return .init(rows: state.document.parameterRows, options: state.document.ercOptions, version: state.version, dirty: state.dirty, undoCount: state.undoCount, redoCount: state.redoCount)
    }
    public func matchesProject(_ project: ProjectSession) async -> Bool {
        await current.document.originalData == project.document.originalData
    }

    /// Saves one transaction (or history step). Failed saves retain the draft for retry or explicit discard.
    public func saveParameters(_ action: ProjectParameterAction, base: VersionToken, as supplied: ControlLease? = nil) async throws -> ProjectDocument {
        let lease: ControlLease
        if let supplied { lease = supplied } else { lease = try await acquireControl(client: "Project Parameters") }
        do {
            let current = await current.token
            guard base == current else { throw CommandError.staleVersion(base: base, current: current) }
            switch action {
            case .edit(let edit): _ = try await apply([edit], base: base, label: "Project Parameters", as: lease)
            case .undo: _ = try await undo(as: lease)
            case .redo: _ = try await redo(as: lease)
            }
            try await save(as: lease)
            let document = await self.current.document
            if supplied == nil { try await releaseControl(lease) }
            return document
        } catch {
            if supplied == nil { try? await releaseControl(lease) }
            throw error
        }
    }

    public static func openProject(at url: URL, document: ProjectDocument) -> ProjectParameterEditingSession {
        let session = DocumentSession(document, historyLimit: 100, historyCost: { $0.originalData.count + $1.originalData.count },
            changes: { old, next in
                func variants(_ document: ProjectDocument) -> [[String]] {
                    document.sections.filter { $0.name.lowercased().hasPrefix("projectvariant") }.map { [$0.name] + $0.entries.map { $0.key + "=" + $0.value } }
                }
                return .init(categories: (old.parameterRows == next.parameterRows ? [] : ["projectParameters"]) + (variants(old) == variants(next) ? [] : ["variants"]) + (old.ercOptions == next.ercOptions ? [] : ["ercOptions"]))
            }, equal: { $0.originalData == $1.originalData }, control: ProjectFile.control(at: url))
        return .init(archive: ProjectParameterArchive(), session: session, url: url,
                     backingURL: URL(filePath: DocumentStore.locator(url.path)), diskBytes: document.originalData)
    }
}

extension ProjectSession {
    /// True when `next` changes only this project's ProjectVariant sections: the sheets and their open property drafts stay
    /// valid (Q10). A rename or delete that rewrites variant references elsewhere is not variant-only.
    public nonisolated func changesOnlyVariants(_ next: ProjectDocument) -> Bool {
        func rest(_ document: ProjectDocument) -> [[String]] {
            document.sections.filter { !$0.name.lowercased().hasPrefix("projectvariant") }.map { [$0.name] + $0.entries.map { $0.key + "=" + $0.value } }
        }
        return rest(document) == rest(next)
    }
}
