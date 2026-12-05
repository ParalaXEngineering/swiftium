import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

/// A BOM derived from the selected compile, without a BomDoc. Multi-part units count once per physical reference.
public struct ProjectBOM: Codable, Sendable, Equatable {
    public struct Line: Codable, Sendable, Equatable {
        public var libraryReference, comment, footprint: String
        public var fitted: Bool
        public var designators: [String]
        /// Distinct values in the group; differing part parameters are retained rather than silently choosing one.
        public var parameters: [String: [String]]
        /// A BomDoc manual line's stored quantity (its placements' QUANTITY sum); nil: one per designator.
        public var manualQuantity: Int? = nil
        public var quantity: Int { manualQuantity ?? designators.count }
        /// The parts' component descriptions (`COMPONENTDESCRIPTION`), distinct and ", " joined: Altium's `Description` column (B1882).
        public var description = ""
        // `description` is not encoded: `bom --json` keeps its keys.
        enum CodingKeys: String, CodingKey { case libraryReference, comment, footprint, fitted, designators, parameters, manualQuantity }
    }
    public static func workbookPreview(_ data: Data, limit: Int = 12) throws -> [[String]] { try BOMWorkbook.preview(data, limit: limit) }
    public static let fixedColumns = ["Quantity", "Designators", "Library Reference", "Comment", "Footprint", "Fitted"]
    public let variant: String?
    public let parameterNames: [String]
    public private(set) var lines: [Line]

    /// An OutJob BOM's `GroupOrder` / `SortOrder` item (`Column=True|...`, `Column=Up|Column=Down|...`) as (column, flag) pairs, in order.
    public static func orderItems(_ value: String) -> [(column: String, flag: String)] {
        value.split(separator: "|").map { field in
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(pair[0]), pair.count == 2 ? String(pair[1]) : "")
        }.filter { !$0.column.isEmpty }
    }

    /// `groupOrder` / `sortOrder`: the output's `GroupOrder` and `SortOrder` items; nil = the fixed ones (`LibRef=True|Comment=True|Footprint=True`,
    /// first designator), which einsy's and every Swiftium-added output store. Lines group on the `True` columns (and always on fitted);
    /// an empty GroupOrder lists one line per unit, and `SortOrder` sorts on its columns in order (`Down` descending, natural order),
    /// then on the first designator (goomba-sb0041b output 7, `GroupOrder=` and `SortOrder=Comment=Up`, versus Altium's
    /// `fab/CSV-BOM/CSV-BOM-SB0040B.csv`, B1882). A column is `LibRef`, `Comment`, `Footprint`, `Designator`, `Quantity`, `Fitted`, else a
    /// part parameter by name (empty when absent; `Description` without such a parameter is the component description). Differing LibRef,
    /// Comment, Footprint or Description values in one line print distinct, natural, ", " joined (ponytail: Altium's form is unknown).
    /// An empty GroupOrder groups on the designator alone.
    public init(_ compiled: CompiledProject, groupOrder: String? = nil, sortOrder: String? = nil) throws {
        guard compiled.duplicateDesignators.isEmpty else {
            throw CommandError.invalidArgument("Resolve duplicate designators before exporting the BOM: " + compiled.duplicateDesignators.joined(separator: ", "))
        }
        variant = compiled.variant
        let parts = compiled.components.filter(\.includedInBOM)
        let reserved = Set(Self.fixedColumns.map { $0.uppercased() })
        let names = Dictionary(grouping: parts.flatMap { $0.parameters.keys }, by: { $0.uppercased() })
            .filter { !reserved.contains($0.key) }.mapValues { $0.sorted().first! }
        parameterNames = names.values.sorted(by: CompiledProject.natural)
        let grouping = groupOrder.map { Self.orderItems($0).filter { $0.flag.caseInsensitiveCompare("True") == .orderedSame }.map { $0.column.uppercased() } }
            .map { $0.isEmpty ? ["DESIGNATOR"] : $0 } ?? ["LIBREF", "COMMENT", "FOOTPRINT"]
        let sorting = Self.orderItems(sortOrder ?? "").map { ($0.column.uppercased(), $0.flag.caseInsensitiveCompare("Down") != .orderedSame) }
        struct Key: Hashable { let values: [String]; let fitted: Bool }
        var groups: [Key: [CompiledProject.Component]] = [:]
        for unit in Dictionary(grouping: parts, by: \.reference).values {
            let part = unit[0]
            guard unit.allSatisfy({ $0.libraryReference == part.libraryReference && $0.comment == part.comment && $0.footprint == part.footprint }) else {
                throw CommandError.invalidArgument("Resolve conflicting library references, comments or footprints for \(part.reference) before exporting the BOM")
            }
            let fitted = unit.contains { $0.fitted }
            let values = grouping.map { column -> String in
                switch column {
                case "LIBREF": part.bomLibraryReference
                case "COMMENT": part.comment
                case "FOOTPRINT": part.footprint
                case "DESIGNATOR": part.reference
                case "FITTED": fitted ? "Fitted" : "Not Fitted"
                default: part.parameters.first { $0.key.uppercased() == column }?.value ?? (column == "DESCRIPTION" ? part.componentDescription : "")
                }
            }
            groups[Key(values: values, fitted: fitted), default: []] += unit
        }
        func distinct(_ values: [String]) -> String { Set(values).sorted(by: CompiledProject.natural).joined(separator: ", ") }
        lines = groups.map { key, members in
            var parameters: [String: Set<String>] = [:]
            for part in members {
                for (name, value) in part.parameters {
                    if let name = names[name.uppercased()] { parameters[name, default: []].insert(value) }
                }
            }
            return Line(libraryReference: distinct(members.map(\.bomLibraryReference)), comment: distinct(members.map(\.comment)),
                        footprint: distinct(members.map(\.footprint)), fitted: key.fitted,
                        designators: Set(members.map(\.reference)).sorted(by: CompiledProject.natural),
                        parameters: parameters.mapValues { $0.sorted(by: CompiledProject.natural) },
                        description: distinct(members.map(\.componentDescription).filter { !$0.isEmpty }))
        }
        func value(_ line: Line, _ column: String) -> String {
            switch column {
            case "LIBREF": line.libraryReference
            case "COMMENT": line.comment
            case "FOOTPRINT": line.footprint
            case "DESIGNATOR": line.designators[0]
            case "QUANTITY": String(line.quantity)
            case "FITTED": line.fitted ? "Fitted" : "Not Fitted"
            default: line.parameters.first { $0.key.uppercased() == column }?.value.joined(separator: "; ") ?? (column == "DESCRIPTION" ? line.description : "")
            }
        }
        lines.sort { a, b in
            for (column, up) in sorting {
                let x = value(a, column), y = value(b, column)
                if x != y, CompiledProject.natural(x, y) || CompiledProject.natural(y, x) { return CompiledProject.natural(x, y) == up }
            }
            return CompiledProject.natural(a.designators[0], b.designators[0])
        }
    }

    /// An OutJob BOM whose source is a BomDoc, as Altium 26.1.1 writes it (B1881): the [Project] BOM of
    /// `compiled` (the output's columns, `groupOrder` and `sortOrder` apply as for a `[Project]` source; no stored cell of the BomDoc
    /// is read), units not fitted in the compiled variant only with `includeNotFitted` (the output's `NotFitted`), plus the
    /// BomDoc's manual lines first: LibRef = DESIGNITEMID, Comment = USERCOMMENTS, no footprint, designators in natural
    /// order (`_1, _2, _3`), quantity = the placements' QUANTITY sum. A stored line filter with criteria refuses.
    /// ponytail: manual lines lead because their `_` / empty designators sort first in Altium's file; a placed designator
    /// starting with punctuation is not interleaved with them.
    public init(_ compiled: CompiledProject, bomDoc: ActiveBom, includeNotFitted: Bool, groupOrder: String? = nil, sortOrder: String? = nil) throws {
        if let reason = BomTable.filterRefusal(bomDoc) { throw CommandError.refused(reason: reason) }
        self = try ProjectBOM(compiled, groupOrder: groupOrder, sortOrder: sortOrder)
        let manual = bomDoc.items.filter { $0.isManual && !$0.placements.isEmpty }.map { item in
            Line(libraryReference: item.designItemID, comment: item.comment, footprint: "", fitted: true,
                 designators: item.placements.map(\.designator).sorted(by: CompiledProject.natural), parameters: [:],
                 manualQuantity: item.placements.reduce(0) { $0 + $1.quantity })
        }
        lines = manual.sorted { CompiledProject.natural($0.designators.joined(separator: ", "), $1.designators.joined(separator: ", ")) }
            + lines.filter { includeNotFitted || $0.fitted }
    }


    /// `notFittedCountZero`: a Not Fitted line's quantity is 0, as Altium's OutJob BOM prints it (B1895).
    public func table(columns selected: [String] = [], fittedOnly: Bool = false, notFittedCountZero: Bool = false) throws -> (columns: [String], rows: [[String]]) {
        let available = Self.fixedColumns + parameterNames
        // `Description` (the component description) is selectable by name but not in the full set.
        let columns = try (selected.isEmpty ? available : selected).map { name in
            guard let column = (available + ["Description"]).first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { throw CommandError.invalidArgument("Unknown BOM column: \(name)") }
            return column
        }
        guard Set(columns).count == columns.count else { throw CommandError.invalidArgument("Duplicate BOM columns") }
        let rows = lines.filter { !fittedOnly || $0.fitted }.map { line in
            columns.map { column in
                switch column {
                case "Quantity": return String(notFittedCountZero && !line.fitted ? 0 : line.quantity)
                case "Designators": return line.designators.joined(separator: ", ")
                case "Library Reference": return line.libraryReference
                case "Comment": return line.comment
                case "Footprint": return line.footprint
                case "Fitted": return line.fitted ? "Fitted" : "Not Fitted"
                default: return line.parameters[column]?.joined(separator: "; ") ?? (column == "Description" ? line.description : "")
                }
            }
        }
        return (columns, rows)
    }

    /// UTF-8, comma separated, every cell quoted, CRLF rows. nil selects every available part parameter.
    public func csv(columns: [String]? = nil) throws -> Data {
        let columns = try (columns ?? parameterNames).map { name in
            guard let found = parameterNames.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw CommandError.invalidArgument("Unknown BOM parameter column: \(name)")
            }
            return found
        }
        guard Set(columns).count == columns.count else { throw CommandError.invalidArgument("Duplicate BOM parameter columns") }
        func row(_ cells: [String]) -> String { cells.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",") + "\r\n" }
        var text = row(Self.fixedColumns + columns)
        for line in lines {
            text += row([String(line.quantity), line.designators.joined(separator: ", "), line.libraryReference, line.comment,
                         line.footprint, line.fitted ? "Fitted" : "Not Fitted"] + columns.map { line.parameters[$0]?.joined(separator: "; ") ?? "" })
        }
        return Data(text.utf8)
    }
}

public enum NetlistFormat: String, CaseIterable, Sendable {
    case wirelist, json
}

extension ProjectSession {
    /// Exports must not replace the project, any resolved member, or an additional input document.
    public nonisolated func validateOutputDestination(_ output: URL, additionalSources: [URL] = []) throws {
        let destination = output.standardizedFileURL.resolvingSymlinksInPath()
        let sources = [url] + references.flatMap(\.candidates).map { URL(filePath: $0) } + additionalSources
        guard !sources.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath() == destination }) else {
            throw CommandError.refused(reason: "Output would overwrite a source project or document")
        }
    }

    /// `bomDoc`: an OutJob BOM sourced on that BomDoc (`ProjectBOM(_:bomDoc:includeNotFitted:)`, B1881); `groupOrder` / `sortOrder`:
    /// the OutJob output's items (nil: the fixed ones, B1882).
    public func billOfMaterials(variant: String? = nil, bomDoc: URL? = nil, includeNotFitted: Bool = false,
                                groupOrder: String? = nil, sortOrder: String? = nil) async throws -> ProjectBOM {
        try requireOutputSheets()
        let compiled = try await outputCompilation(variant: variant)
        guard let bomDoc else { return try ProjectBOM(compiled, groupOrder: groupOrder, sortOrder: sortOrder) }
        return try await cancellableDetached {
            try ProjectBOM(compiled, bomDoc: try ActiveBom(contentsOf: bomDoc), includeNotFitted: includeNotFitted, groupOrder: groupOrder, sortOrder: sortOrder)
        }
    }

    /// The same serializers as the CLI, including its JSON key order and trailing newline.
    /// `source`: one member SchDoc (that sheet compiled on its own) or a PcbDoc (its pad nets) instead of the whole project,
    /// as Altium's OutJob generates a Wire List for such a source.
    public func netlistOutput(variant: String? = nil, format: NetlistFormat = .wirelist, source: URL? = nil) async throws -> Data {
        let list: WireList
        if let source, source.pathExtension.lowercased() == "pcbdoc" {
            list = WireList(pcb: try await pcb(at: source.path).side().value)
        } else if let source {
            let connectivity = try await schematic(at: source.path).connectivity().value
            let variant = try variant.map { try document.variant(named: $0) }.map(Self.compileVariant)
            let harnesses = await harnessDefinitions().types
            let options = compileOptions, parameters = document.parameters, variants = variants
            let project = url.lastPathComponent, name = source.lastPathComponent, path = source.path
            list = try await cancellableDetached {
                WireList(CompiledProject(sheets: [(name, connectivity)], options: options, parameters: parameters, variant: variant, variants: variants,
                                         harnesses: harnesses, projectName: project, documentPaths: [connectivity.objects.sheet.document: path]), sheet: true)
            }
        } else {
            try requireOutputSheets()
            list = WireList(try await outputCompilation(variant: variant))
        }
        if format == .wirelist { return list.data }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(list) + Data([10])
    }

    func outputCompilation(variant: String?) async throws -> CompiledProject {
        let result = try await compiled(variant: variant)
        guard result.graph.missing.allSatisfy(\.isEmpty) else {
            throw CommandError.invalidArgument("Resolve every hierarchy child schematic before exporting the BOM or netlist")
        }
        guard result.graph.cut.isEmpty else {
            throw CommandError.invalidArgument("Resolve hierarchy cycles before exporting the BOM or netlist")
        }
        return result
    }

    func requireOutputSheets() throws {
        guard !sheets.isEmpty, !references.contains(where: { $0.kind == "schdoc" && $0.status != .found }) else {
            throw CommandError.invalidArgument("Resolve every project schematic before exporting the BOM or netlist")
        }
    }
}
