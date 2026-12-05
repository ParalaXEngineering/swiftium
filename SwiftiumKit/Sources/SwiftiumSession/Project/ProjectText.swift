import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived

public enum ProjectTextKind: String, CaseIterable, Codable, Sendable {
    case text, designator, comment, parameter, netLabel, port, powerPort
}

public struct ProjectFindOptions: Equatable, Sendable {
    public var text: String
    public var matchCase = false
    public var wholeWord = false
    /// Nil searches every sheet; otherwise the absolute path of one project sheet.
    public var sheet: String?
    public var kinds = Set(ProjectTextKind.allCases)
    public init(text: String) { self.text = text }

    func ranges(in value: String, firstOnly: Bool = false) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
        var result: [Range<String.Index>] = [], start = value.startIndex
        func word(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        while start < value.endIndex, let range = value.range(of: text, options: matchCase ? [.literal] : [.caseInsensitive, .literal], range: start..<value.endIndex) {
            if !wholeWord || ((range.lowerBound == value.startIndex || !word(value[value.index(before: range.lowerBound)]))
                             && (range.upperBound == value.endIndex || !word(value[range.upperBound]))) {
                result.append(range)
                if firstOnly { return result }
            }
            start = range.upperBound
        }
        return result
    }
}

public struct ProjectTextMatch: Equatable, Codable, Sendable {
    public let path: String
    public let id: SchematicNodeID
    public let kind: ProjectTextKind
    public let name: String
    public let value: String
    public let occurrences: Int
}

public struct ProjectValueChange: Equatable, Codable, Sendable {
    public let path: String
    public let id: SchematicNodeID
    public let name: String
    public let before: String?
    public let after: String?
}

/// A reviewed edit against exact sheet versions; constructed only by project queries.
public struct ProjectTextPlan: Sendable {
    public let changes: [ProjectValueChange]
    public var paths: [String] { edits.keys.sorted() }
    let project: URL
    let label: String
    let versions: [String: VersionToken]
    let edits: [String: [SchematicEdit]]
}

public struct ProjectPart: Hashable, Codable, Sendable {
    public let path: String
    public let id: SchematicNodeID
    public let designator: String
    public let libraryReference: String
    public let parameters: [String: String]
}

public struct ProjectParameterTable: Sendable {
    public let parts: [ProjectPart]
    public let names: [String]
    let project: URL
    let versions: [String: VersionToken]

    public func rows(filter: String = "", sort: String = "Designator", ascending: Bool = true) -> [ProjectPart] {
        func value(_ part: ProjectPart) -> String {
            if sort == "Designator" { return part.designator }
            if sort == "Sheet" { return part.path }
            return part.parameters.first { $0.key.caseInsensitiveCompare(sort) == .orderedSame }?.value ?? ""
        }
        return parts.filter { part in
            filter.isEmpty || ([part.designator, part.libraryReference, part.path] + Array(part.parameters.values)).contains { $0.localizedCaseInsensitiveContains(filter) }
        }.sorted {
            let a = value($0), b = value($1)
            if a != b { return a.localizedStandardCompare(b) == (ascending ? .orderedAscending : .orderedDescending) }
            if $0.path != $1.path { return $0.path < $1.path }
            return $0.id.slot < $1.id.slot
        }
    }
}

public struct PartParameterEdit: Sendable {
    public enum Action: String, Sendable { case set, add, remove }
    public var parts: [ProjectPart]
    public var name: String
    public var value: String
    public var action: Action
    public init(_ action: Action, parts: [ProjectPart], name: String, value: String = "") {
        self.action = action; self.parts = parts; self.name = name; self.value = value
    }
}

extension SchematicNode {
    var projectText: (ProjectTextKind, String, String)? {
        let kind: ProjectTextKind
        switch record {
        case .label, .textFrame, .note: kind = .text
        case .designator: kind = .designator
        case .parameter: kind = properties["NAME"]?.caseInsensitiveCompare("Comment") == .orderedSame ? .comment : .parameter
        case .netLabel: kind = .netLabel
        case .port: kind = .port
        case .powerPort: kind = .powerPort
        default: return nil
        }
        let value: String
        switch content {
        case let .text(text): value = text
        case let .power(name, _), let .port(name, _, _, _): value = name
        default:
            guard record == .textFrame || record == .note else { return nil }
            value = (properties["TEXT"] ?? "").replacingOccurrences(of: "~1", with: "\n")
        }
        return (kind, properties["NAME"] ?? kind.rawValue, value)
    }

    fileprivate func replacingProjectText(_ value: String) -> SchematicNode {
        var node = self
        switch content {
        case .text: node.content = .text(value); node.properties["TEXT"] = value
        case let .power(_, style): node.content = .power(name: value, style: style); node.properties["TEXT"] = value
        case let .port(_, width, height, style): node.content = .port(name: value, width: width, height: height, style: style); node.properties["NAME"] = value
        default:
            if record == .textFrame || record == .note { node.properties["TEXT"] = value.replacingOccurrences(of: "\n", with: "~1") }
        }
        return node
    }

    fileprivate func checkProjectTextUnlocked() throws {
        if (record == .parameter || record == .designator), (Int(properties["READONLYSTATE"] ?? "0") ?? 0) & 2 != 0 {
            throw CommandError.refused(reason: "\(properties["NAME"] ?? "Parameter") value is locked")
        }
    }
}

extension ProjectSession {
    private func textSheets(_ selected: String? = nil) throws -> [URL] {
        if let selected {
            guard let url = sheets.first(where: { DocumentStore.locator($0.path) == DocumentStore.locator(selected) }) else {
                throw CommandError.invalidArgument("The sheet is not in this project")
            }
            return [url]
        }
        if let lost = references.first(where: { $0.kind == "schdoc" && $0.status != .found }) {
            throw CommandError.refused(reason: "\(lost.path) is \(lost.status): this operation needs every project sheet")
        }
        var seen: Set<String> = []
        return sheets.filter { seen.insert(DocumentStore.locator($0.path)).inserted }
    }

    public func find(_ options: ProjectFindOptions) async throws -> [ProjectTextMatch] {
        guard !options.text.isEmpty else { throw CommandError.invalidArgument("Enter text to find") }
        var matches: [ProjectTextMatch] = []
        for url in try textSheets(options.sheet) {
            let sheet = try await sheetEditor(at: url.path).current.document.schematic
            for id in sheet.drawingOrder {
                guard let (kind, name, value) = sheet.nodes[id]?.projectText, options.kinds.contains(kind) else { continue }
                let count = options.ranges(in: value).count
                if count > 0 { matches.append(.init(path: url.path, id: id, kind: kind, name: name, value: value, occurrences: count)) }
            }
        }
        return matches
    }

    public func replacementPlan(_ options: ProjectFindOptions, with replacement: String) async throws -> ProjectTextPlan {
        guard !replacement.contains("~1") else { throw CommandError.invalidArgument("Replacement cannot contain the reserved line-break token ~1") }
        guard !options.text.isEmpty else { throw CommandError.invalidArgument("Enter text to find") }
        var edits: [String: [SchematicEdit]] = [:], versions: [String: VersionToken] = [:], changes: [ProjectValueChange] = []
        for url in try textSheets(options.sheet) {
            let version = try await sheetEditor(at: url.path).current, sheet = version.document.schematic
            versions[url.path] = version.token
            for id in sheet.drawingOrder {
                guard let node = sheet.nodes[id], let (kind, name, value) = node.projectText, options.kinds.contains(kind) else { continue }
                var next = value
                for range in options.ranges(in: value).reversed() { next.replaceSubrange(range, with: replacement) }
                if next == value { continue }
                if (node.record == .textFrame || node.record == .note), next.contains("~1") {
                    throw CommandError.invalidArgument("Replacement cannot create the reserved line-break token ~1")
                }
                try node.checkProjectTextUnlocked()
                edits[url.path, default: []].append(.replace(id, node.replacingProjectText(next)))
                changes.append(.init(path: url.path, id: id, name: name, before: value, after: next))
            }
        }
        let plan = ProjectTextPlan(changes: changes, project: url, label: "Replace All", versions: versions, edits: edits)
        try await checkTextPlan(plan)
        return plan
    }

    public func parameterTable() async throws -> ProjectParameterTable {
        var parts: [ProjectPart] = [], versions: [String: VersionToken] = [:], names: [String: String] = [:]
        for url in try textSheets() {
            let version = try await sheetEditor(at: url.path).current, sheet = version.document.schematic
            versions[url.path] = version.token
            let objects = SchematicObjects(sheet)
            for id in sheet.drawingOrder {
                guard let part = objects.component(id), !part.isGraphical else { continue }
                var values: [String: String] = [:]
                for child in objects.children(of: id) {
                    guard let node = sheet.nodes[child], node.record == .parameter, case let .text(value) = node.content, let name = node.properties["NAME"] else { continue }
                    guard !values.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                        throw CommandError.refused(reason: "\(part.designator) has duplicate parameter \(name). Resolve it before using Parameter Manager.")
                    }
                    values[name] = value; names[name.uppercased()] = names[name.uppercased()] ?? name
                }
                parts.append(.init(path: url.path, id: id, designator: part.designator, libraryReference: part.libraryReference, parameters: values))
            }
        }
        return .init(parts: parts, names: names.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, project: url, versions: versions)
    }

    public func parameterPlan(_ requests: [PartParameterEdit], in table: ProjectParameterTable) async throws -> ProjectTextPlan {
        guard table.project == url else { throw CommandError.invalidArgument("Parameters belong to another project") }
        var documents: [String: Schematic] = [:], edits: [String: [SchematicEdit]] = [:], changes: [ProjectValueChange] = []
        for (path, token) in table.versions {
            let version = try await sheetEditor(at: path).current
            guard token == version.token else { throw CommandError.staleVersion(base: token, current: version.token) }
            documents[path] = version.document.schematic
        }
        // Each cell has one final request; conflicting drafts refuse rather than depend on request order.
        var cells: Set<String> = []
        let known = Set(table.parts), objects = documents.mapValues { SchematicObjects($0) }
        for request in requests {
            let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains(where: { "|=\0\r\n".contains($0) }), !request.value.contains(where: { "|\0".contains($0) }) else {
                throw CommandError.invalidArgument("Invalid parameter name or value")
            }
            for part in Set(request.parts).sorted(by: { ($0.path, $0.id.slot) < ($1.path, $1.id.slot) }) {
                guard known.contains(part), let objects = objects[part.path], let owner = objects.sheet.nodes[part.id] else { throw CommandError.invalidArgument("Part is not in this parameter table") }
                guard cells.insert(part.path + "|\(part.id.slot)|" + name.uppercased()).inserted else { throw CommandError.invalidArgument("Parameter cell appears twice") }
                let existing = objects.children(of: part.id).first { objects.sheet.nodes[$0]?.record == .parameter && objects.sheet.nodes[$0]?.properties["NAME"]?.caseInsensitiveCompare(name) == .orderedSame }
                if let existing, let node = objects.sheet.nodes[existing], case let .text(value) = node.content {
                    if request.action == .add || (request.action == .set && value == request.value) { continue }
                    try node.checkProjectTextUnlocked()
                    edits[part.path, default: []].append(request.action == .remove ? .remove([existing]) : .replace(existing, node.replacingProjectText(request.value)))
                    changes.append(.init(path: part.path, id: part.id, name: node.properties["NAME"] ?? name, before: value, after: request.action == .remove ? nil : request.value))
                } else if request.action != .remove {
                    var node = SchematicNode.altiumDefault(.parameter)
                    node.parent = part.id; node.location = owner.location; node.hidden = true
                    node.properties["NAME"] = name; node.properties["TEXT"] = request.value; node.content = .text(request.value)
                    edits[part.path, default: []].append(.add(node))
                    changes.append(.init(path: part.path, id: part.id, name: name, before: nil, after: request.value))
                }
            }
        }
        let plan = ProjectTextPlan(changes: changes, project: url, label: "Parameter Manager", versions: table.versions, edits: edits)
        try await checkTextPlan(plan)
        return plan
    }

    private func checkTextPlan(_ plan: ProjectTextPlan, as leases: [String: ControlLease] = [:]) async throws {
        guard plan.project == url, !isClosed else { throw CommandError.refused(reason: "This project's edit preview is no longer available") }
        for path in plan.versions.keys.sorted() {
            let editor = try await sheetEditor(at: path), current = await editor.current
            guard current.token == plan.versions[path] else { throw CommandError.refused(reason: "Sheets changed since the preview. Refresh before applying.") }
            guard let edits = plan.edits[path] else { continue }
            try await editor.session.authorizeMutation(as: leases[path])
            let state = await editor.state()
            guard !state.saving && !state.closing else { throw CommandError.refused(reason: "\(URL(filePath: path).lastPathComponent) is saving or closing") }
            if let reason = await editor.capability(edits, base: current.token) { throw CommandError.refused(reason: reason) }
        }
    }

    /// Preflight every destination before publishing the first sheet; later I/O failures identify the saved split.
    public func saveTextPlan(_ plan: ProjectTextPlan, as leases: [String: ControlLease] = [:]) async throws {
        try await saveTextPlan(plan, as: leases, beforeSave: nil)
    }
    func saveTextPlan(_ plan: ProjectTextPlan, as leases: [String: ControlLease] = [:], beforeSave: (@Sendable (String) async throws -> Void)?) async throws {
        guard plan.project == url, !isClosed else { throw CommandError.refused(reason: "This project's edit preview is no longer available") }
        for path in plan.paths { try await sheetEditor(at: path).preflightSave(as: leases[path]) }
        var saved: [String] = []
        for path in plan.paths {
            do { try await beforeSave?(path); try await sheetEditor(at: path).save(as: leases[path]); saved.append(path) }
            catch { throw CommandError.refused(reason: "Saved sheets: \(saved.joined(separator: ", ")). Unsaved sheets: \(plan.paths.filter { !saved.contains($0) }.joined(separator: ", ")). Save failed: \(error)") }
        }
    }

    /// One undo transaction per changed sheet; all versions and writer capabilities checked before the first publication.
    /// ponytail: sheets commit separately; a concurrent edit can refuse a later sheet after earlier sheets applied.
    @discardableResult public func apply(_ plan: ProjectTextPlan, as leases: [String: ControlLease] = [:]) async throws -> [String] {
        try await checkTextPlan(plan, as: leases)
        var applied: [String] = []
        for path in plan.paths {
            do {
                _ = try await sheetEditor(at: path).apply(plan.edits[path]!, base: plan.versions[path]!, label: plan.label, as: leases[path])
                applied.append(path)
            } catch { throw CommandError.refused(reason: "Applied sheets: \(applied.joined(separator: ", ")). Unapplied sheets: \(plan.paths.filter { !applied.contains($0) }.joined(separator: ", ")). Apply failed: \(error)") }
        }
        return applied
    }
}
