import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel

extension FindSimilar {
    public struct ComponentSelection: Equatable, Codable, Sendable {
        public var references: [String]
        public var mode: Mode
        public init(references: [String], mode: Mode = .same) { self.references = references; self.mode = mode }
    }
    public struct Probe: Encodable, Sendable {
        public let matches: [Match]
        public let probe: NetProbe
        public let snapshot: CompiledSnapshot.ID
        enum CodingKeys: String, CodingKey { case matches, probe }
    }
}

extension ProjectSession {
    /// Property schemas and comparison values for each physical instance of this exact compile; `kind`: only that kind
    /// (`FindSimilar.requiredKind`), the others skipped before their properties are built.
    public func similarProbeObjects(for snapshot: CompiledSnapshot, paths: Set<String>? = nil, components: Set<String>? = nil, kind: String? = nil) async throws -> [FindSimilar.Object] {
        guard try await self.snapshot(variant: snapshot.variant).id == snapshot.id else { throw ProbeSearch.Error.staleSnapshot }
        let paths = paths.map { Set($0.map(DocumentStore.locator)) }
        let cacheKey = [snapshot.id.description, kind ?? "", paths.map { $0.sorted().joined(separator: ",") } ?? "*", components.map { $0.sorted().joined(separator: ",") } ?? "*"].joined(separator: "|")
        if let kept = similarProbeCache, kept.key == cacheKey { return kept.objects }
        if let paths, !paths.isSubset(of: Set(sheets.map { DocumentStore.locator($0.path) })) { throw CommandError.invalidArgument("The sheet is not in this project") }
        if paths == nil, let lost = references.first(where: { $0.kind == "schdoc" && $0.status != .found }) {
            throw CommandError.refused(reason: "\(lost.path) is \(lost.status): search needs every project sheet")
        }
        var sources: [Int: Schematic] = [:]
        for (index, input) in snapshot.sheets.enumerated() where paths?.contains(DocumentStore.locator(input.path)) ?? true {
            try Task.checkCancellation()
            let current = try await sheetEditor(at: input.path).current
            guard current.token == input.version else { throw ProbeSearch.Error.changedInput(input.path) }
            sources[index] = current.document.schematic
        }
        let kept = sources
        let objects = try await cancellableDetached {
            var objects: [FindSimilar.Object] = []
            let references = components.map { Set($0.map { $0.uppercased() }) }
            let selected = Dictionary(grouping: snapshot.compiled.components.filter { references?.contains($0.reference.uppercased()) ?? true }, by: \.instance)
            for instance in snapshot.compiled.instances.indices {
                try Task.checkCancellation()
                let source = snapshot.compiled.graph.sheetOf[instance]
                guard let sheet = kept[source] else { continue }
                let ids = references.map { _ in Set((selected[instance] ?? []).map(\.id)) }
                if ids?.isEmpty == true { continue }
                objects += FindSimilar.objects(in: sheet, path: snapshot.sheets[source].path, compiled: snapshot.compiled, instance: instance, selected: ids, kind: kind)
            }
            return objects
        }
        guard try await self.snapshot(variant: snapshot.variant).id == snapshot.id else { throw ProbeSearch.Error.staleSnapshot }
        similarProbeCache = (cacheKey, objects)
        return objects
    }

    /// Current sheet values and geometry from the same compile; zero matches is a valid empty result.
    public func similarProbe(_ rules: [FindSimilar.Rule], paths: Set<String>? = nil, variant: String? = nil, components selection: FindSimilar.ComponentSelection? = nil) async throws -> FindSimilar.Probe {
        try Task.checkCancellation()
        if let selection {
            guard selection.mode != .range, !selection.references.isEmpty, selection.references.allSatisfy({ !$0.isEmpty }) else {
                throw CommandError.invalidArgument("Component identity requires references and Any, Same or Different")
            }
        }
        let snapshot = try await snapshot(variant: variant)
        let partKind = rules.contains { $0.key == "Kind" && $0.mode == .same && $0.value == "Part" }
        let noProperties = rules.allSatisfy { $0.mode == .any || $0.key == "Kind" && $0.mode == .same && $0.value == "Part" }
        if let selection, paths == nil, noProperties, partKind {
            if let lost = references.first(where: { $0.kind == "schdoc" && $0.status != .found }) {
                throw CommandError.refused(reason: "\(lost.path) is \(lost.status): search needs every project sheet")
            }
            let result: FindSimilar.Probe = try await cancellableDetached {
                let wanted = Set(selection.references.map { $0.uppercased() })
                let all = snapshot.compiled.components.map(\.reference) + (snapshot.compiled.pcb?.components.map(\.designator) ?? [])
                let references = selection.mode == .same ? selection.references : all.filter { selection.mode == .any || !wanted.contains($0.uppercased()) }
                let probe = try snapshot.compiled.probe(parts: references) ?? snapshot.compiled.probe(objects: [])
                let included = Dictionary(uniqueKeysWithValues: probe.tiles.compactMap { tile in tile.instance.map { ($0, Set(tile.schematicObjects)) } })
                let matches: [FindSimilar.Match] = snapshot.compiled.components.compactMap { part in
                    guard included[part.instance]?.contains(part.id) == true else { return nil }
                    let instance = snapshot.compiled.instances[part.instance]
                    return .init(path: snapshot.sheets[snapshot.compiled.graph.sheetOf[part.instance]].path, id: .node(part.id), kind: "Part", name: part.designator,
                        instance: part.instance, copy: instance.channel == nil ? nil : instance.path)
                }
                return .init(matches: matches, probe: probe, snapshot: snapshot.id)
            }
            guard try await self.snapshot(variant: variant).id == snapshot.id else { throw ProbeSearch.Error.staleSnapshot }
            try Task.checkCancellation()
            return result
        }
        let objects = try await similarProbeObjects(for: snapshot, paths: paths, kind: FindSimilar.requiredKind(rules))
        var matches = try await cancellableDetached { try FindSimilar.matches(objects, rules: rules) }
        for input in snapshot.sheets {
            let current = try await sheetEditor(at: input.path).current
            guard current.token == input.version else { throw ProbeSearch.Error.changedInput(input.path) }
        }
        let selected = Set(matches.compactMap { if case let .node(id) = $0.id { id } else { nil } })
        var byInstance: [Int: Set<SchematicNodeID>] = [:]
        for match in matches { if let instance = match.instance, case let .node(id) = match.id { byInstance[instance, default: []].insert(id) } }
        let selections = byInstance
        let probe = try await cancellableDetached {
            if let selection, paths == nil, noProperties, selection.mode != .any || rules.isEmpty {
                let wanted = Set(selection.references.map { $0.uppercased() })
                let all = snapshot.compiled.components.map(\.reference) + (snapshot.compiled.pcb?.components.map(\.designator) ?? [])
                let references = selection.mode == .same ? selection.references : all.filter { selection.mode == .any || !wanted.contains($0.uppercased()) }
                return try snapshot.compiled.probe(parts: references) ?? snapshot.compiled.probe(objects: [])
            }
            let references = selection.flatMap { $0.mode == .any ? nil : Set($0.references) }
            return try snapshot.compiled.probe(objects: selected, componentReferences: references, excludingComponents: selection?.mode == .different, inInstances: selections)
        }
        let included = Dictionary(uniqueKeysWithValues: probe.tiles.compactMap { tile in tile.instance.map { ($0, Set(tile.schematicObjects)) } })
        matches.removeAll { match in
            guard let instance = match.instance, case let .node(id) = match.id else { return true }
            return included[instance]?.contains(id) != true
        }
        guard try await self.snapshot(variant: variant).id == snapshot.id else { throw ProbeSearch.Error.staleSnapshot }
        try Task.checkCancellation()
        return .init(matches: matches, probe: probe, snapshot: snapshot.id)
    }
}
