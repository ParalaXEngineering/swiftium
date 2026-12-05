import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumDerived

public struct VariantAlternate: Codable, Sendable, Equatable {
    public var comment, symbol, library, footprint, designItemID, databaseTable, itemGUID, revisionGUID: String
    public var parameters: [ProjectParameter]
    public init(comment: String = "", symbol: String, library: String, footprint: String = "", designItemID: String? = nil,
                databaseTable: String = "", itemGUID: String = "", revisionGUID: String = "", parameters: [ProjectParameter] = []) {
        self.comment = comment; self.symbol = symbol; self.library = library; self.footprint = footprint
        self.designItemID = designItemID ?? symbol; self.databaseTable = databaseTable; self.itemGUID = itemGUID; self.revisionGUID = revisionGUID
        self.parameters = parameters
    }
    public init(_ part: PlacingPart) throws {
        guard case let .insert(sheet, _) = try part.edit(at: .init()), let component = SchematicObjects(sheet).components.first else {
            throw CommandError.refused(reason: "Alternate requires a valid library component")
        }
        self.init(comment: component.parameters.first(where: { $0.name.caseInsensitiveCompare("Comment") == .orderedSame })?.value ?? component.comment,
            symbol: component.libraryReference, library: part.library,
            footprint: component.footprint ?? "",
            designItemID: component.designItemID.isEmpty ? part.item.name : component.designItemID,
            databaseTable: component.databaseTable, itemGUID: component.itemGUID, revisionGUID: component.revisionGUID,
            parameters: component.parameters.map { .init(name: $0.name, value: $0.value) })
    }
}

/// Project edits share the parameter session's history, recovery and preserving safe writer.
public enum VariantEdit: Sendable {
    case create(String), rename(String, to: String), duplicate(String, as: String), delete(String)
    case fit(String, designator: String, path: String), unfit(String, designator: String, path: String)
    case alternate(String, designator: String, path: String, part: VariantAlternate)
    case parameters(String, designator: String, values: [ProjectParameter], path: String? = nil)
    case parameter(String, designator: String, name: String, value: String?, path: String? = nil)

    public func apply(to document: ProjectDocument) throws -> ProjectDocument {
        switch self {
        case .create(let name): return try document.creatingVariant(name)
        case let .rename(name, next): return try document.renamingVariant(name, to: next)
        case let .duplicate(name, next): return try document.creatingVariant(next, copying: name)
        case .delete(let name): return try document.deletingVariant(name)
        case let .fit(name, designator, path): return try document.fittingVariant(name, designator: designator, path: path, kind: 0)
        case let .unfit(name, designator, path): return try document.fittingVariant(name, designator: designator, path: path, kind: 1)
        case let .alternate(name, designator, path, part):
            try ProjectFile.checkParameters(part.parameters)
            let alternate = ProjectVariant.AlternatePart(comment: part.comment, libraryReference: part.symbol, designItemID: part.designItemID,
                sourceLibrary: part.library, databaseTable: part.databaseTable, itemGUID: part.itemGUID, revisionGUID: part.revisionGUID, footprint: part.footprint, sameFootprint: false)
            var result = try document.fittingVariant(name, designator: designator, path: path, kind: 2, alternate: alternate)
            for row in part.parameters {
                result = try result.varyingParameter(name, designator: designator, parameter: row.name, value: row.value, path: path)
            }
            return result
        case let .parameters(name, designator, values, path):
            try ProjectFile.checkParameters(values)
            var result = document
            let old = try document.variant(named: name).parameterVariations[designator.uppercased()] ?? [:]
            for key in old.keys where !values.contains(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame }) {
                result = try result.varyingParameter(name, designator: designator, parameter: key, value: nil)
            }
            for row in values { result = try result.varyingParameter(name, designator: designator, parameter: row.name, value: row.value, path: path) }
            return result
        case let .parameter(name, designator, parameter, value, path): return try document.varyingParameter(name, designator: designator, parameter: parameter, value: value, path: path)
        }
    }
}

extension EditingSession where Archive == ProjectParameterArchive {
    @discardableResult public func editVariant(_ edit: VariantEdit, base: VersionToken, as lease: ControlLease? = nil, project supplied: ProjectSession? = nil) async throws -> ProjectDocument {
        let identity: (String, String?)?
        switch edit {
        case let .fit(_, designator, path), let .unfit(_, designator, path), let .alternate(_, designator, path, _): identity = (designator, path)
        case let .parameter(_, designator, _, _, path), let .parameters(_, designator, _, path): identity = (designator, path)
        default: identity = nil
        }
        var edits = [edit]
        if let (designator, path) = identity {
            let project: ProjectSession
            if let supplied { project = supplied }
            else { project = try await ProjectSession.open(url, document: await current.document, store: DocumentStore()) }
            do {
                let compiled = try await project.compiled()
                // Bare projects can still author native UID rows before sheets are available.
                if !project.sheets.isEmpty {
                    let matches = compiled.components.filter { part in
                        if let path { return part.uniqueIDPath.caseInsensitiveCompare(path) == .orderedSame }
                        return [part.reference, part.designator].contains { $0.caseInsensitiveCompare(designator) == .orderedSame }
                    }
                    guard (path == nil ? Set(matches.map(\.reference)).count == 1 : matches.count == 1), let part = matches.first,
                          [part.reference, part.designator].contains(where: { $0.caseInsensitiveCompare(designator) == .orderedSame }),
                          !compiled.duplicateDesignators.contains(part.reference) else {
                        throw CommandError.refused(reason: "Variant component UID or physical package is ambiguous or stale")
                    }
                    edits = compiled.components.filter { $0.reference == part.reference }.map { unit in
                        switch edit {
                        case .fit(let name, _, _): return .fit(name, designator: unit.reference, path: unit.uniqueIDPath)
                        case .unfit(let name, _, _): return .unfit(name, designator: unit.reference, path: unit.uniqueIDPath)
                        case let .alternate(name, _, _, alternate): return .alternate(name, designator: unit.reference, path: unit.uniqueIDPath, part: alternate)
                        default: return edit
                        }
                    }
                }
                if supplied == nil { await project.close() }
            } catch { if supplied == nil { await project.close() }; throw error }
        }
        _ = try await apply(edits.map { .variant($0) }, base: base, label: "Variant", as: lease)
        return await current.document
    }
}

public struct VariantParameterDraft: Sendable {
    public let version: VersionToken
    public let rows: [ProjectParameter]
}
extension EditingSession where Archive == ProjectParameterArchive {
    public func variantParameterDraft(_ variant: String, designator: String) async throws -> VariantParameterDraft {
        let current = await current
        let values = try current.document.variant(named: variant).parameterVariations[designator.uppercased()] ?? [:]
        return .init(version: current.token, rows: values.sorted { $0.key < $1.key }.map { .init(name: $0.key, value: $0.value) })
    }
}

extension ProjectSession {
    /// Keep the selected column through a rename and its history; deleting it selects Base.
    public nonisolated func retainedVariant(_ name: String?, from previous: ProjectSession) -> String? {
        guard let name else { return nil }
        if variantNames.contains(name) { return name }
        guard variantNames.count == previous.variantNames.count,
              let section = previous.document.sections.first(where: { $0.name.lowercased().hasPrefix("projectvariant") && $0.value("Description") == name }) else { return nil }
        return document.sections.first { $0.name == section.name }?.value("Description")
    }
}
