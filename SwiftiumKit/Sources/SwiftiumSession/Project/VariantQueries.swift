import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

/// Base and per-variant fitting of every placed part per sheet copy (channel), with its physical designator, read from the
/// compiled project (`CompiledProject.Component.fitting`, `alternates`, `parameterVariations`); the project file adds each
/// variant's raw counts and issues. Base fits every part.
public struct VariantMatrix: Codable, Sendable, Equatable {
    public enum Fitting: String, Codable, Sendable {
        case fitted, notFitted, alternate, unknown
        public var label: String { switch self { case .fitted: "Fitted"; case .notFitted: "Not Fitted"; case .alternate: "Alternate"; case .unknown: "Unknown" } }
    }
    public struct Component: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        /// Physical designator (with the multi-part letter), its sheet file with the channel letter, its unique-ID path.
        public var designator, comment, footprint, sheet, uniqueID: String
        /// The physical designator without a multi-part letter: one BOM unit.
        public var reference: String
        public var includedInBOM = true
        /// Upper-cased ActiveBOM catalog IDs this part may have, best first.
        public var catalogKeys: [String]
        public var parameters: [String: String] = [:]
        /// One entry per variant, in `variants` order.
        public var fitting: [Fitting]
        /// Per variant, the alternate part fitted instead (its design item ID); nil when no variant fits one.
        public var alternates: [String?]?
        /// Per variant, the parameter values it varies (name to value, as written); nil when no variant varies one.
        public var parameterVariations: [[String: String]]?
        /// Per variant, the alternate part's catalog IDs (the BOM counts it on that item); not encoded.
        var alternateKeys: [[String]?] = []
        /// Variant `v`'s cell as sort text (fitting, then the alternate part); "" when `v` is out of range, as a table may
        /// still hold rows of the previous matrix after a variant is deleted.
        public subscript(fittingText v: Int) -> String {
            guard fitting.indices.contains(v) else { return "" }
            let alternate = alternates.flatMap { $0.indices.contains(v) ? $0[v] : nil }
            return fitting[v].label + (alternate.map { " · \($0)" } ?? "")
        }
        /// True when any variant differs from Base (fitted, as drawn).
        public var differs: Bool { fitting.contains { $0 != .fitted } || parameterVariations != nil }
        enum CodingKeys: String, CodingKey {
            case id, designator, comment, footprint, sheet, uniqueID, reference, includedInBOM, catalogKeys, parameters, fitting, alternates, parameterVariations
        }
    }
    public struct Variant: Codable, Sendable, Equatable {
        public var name: String
        public var fitted = 0, notFitted = 0
        /// Not Fitted identities that match no placed part.
        public var unmatched = 0
        /// Raw counts from the project file; parameter variations are not decoded.
        public var variations = 0, parameterVariations = 0
        public var issues: [String] = []
        /// False when the project file's variant cannot be parsed (its fitting is unknown).
        public var parsed = true
    }
    public var variants: [Variant]
    public var components: [Component]

    /// A project's variants by name, each parsed or its parse error.
    public typealias Parsed = [(name: String, variant: Result<ProjectVariant, any Error>)]
    public static func parse(_ project: ProjectDocument) -> Parsed { project.variantNames.map { name in (name, Result { try project.variant(named: name) }) } }

    /// `variants` parsed once per project (`ProjectSession.projectVariants`); the rest is a pass over the compiled components.
    public init(variants parsed: Parsed, compiled: CompiledProject) {
        var rows = compiled.components.map { c in
            let instance = compiled.instances[c.instance]
            // A row is the placed part (Base), whatever variant the project was compiled for; each variant's view follows.
            var row = Component(id: "\(instance.path)|\(instance.sheet)|\(c.id)", designator: c.designator, comment: c.placedComment, footprint: c.placedFootprint,
                             sheet: instance.sheet + (instance.channel.map { " (\(CompiledProject.alpha($0)))" } ?? ""), uniqueID: c.uniqueIDPath,
                             reference: c.reference, includedInBOM: c.includedInBOM, catalogKeys: c.placedCatalogKeys, parameters: c.placedParameters, fitting: [])
            row.parameters["LibRef"] = c.placedPart.designItemID  // the Design Item ID, else the library reference (B1880)
            return row
        }
        var alternates = Array(repeating: [String?](), count: rows.count), parameters = Array(repeating: [[String: String]](), count: rows.count)
        variants = parsed.map { name, result in
            var column = Variant(name: name)
            do {
                let variant = try result.get()
                column.variations = variant.variationCount; column.parameterVariations = variant.parameterVariationCount
                // The compiled project fits hierarchical (channel) identities.
                column.issues = variant.issues.filter { !$0.contains("hierarchical component identity") }
                guard let v = compiled.variants.firstIndex(where: { $0 == variant.name }) else { throw LibraryError.malformed("not compiled") }
                column.unmatched = compiled.unmatchedNotFitted[v]
                for i in rows.indices {
                    let c = compiled.components[i], alternate = c.fitting[v] ? c.alternates[v] : nil
                    rows[i].fitting.append(!c.fitting[v] ? .notFitted : alternate != nil ? .alternate : .fitted)
                    alternates[i].append(alternate.map { $0.designItemID.isEmpty ? $0.libraryReference : $0.designItemID })
                    rows[i].alternateKeys.append(alternate?.catalogKeys)
                    parameters[i].append(c.parameterVariations[v])
                }
            } catch {
                column.issues = ["Variant \(name) cannot be parsed: \(error)"]; column.parsed = false
                for i in rows.indices { rows[i].fitting.append(.unknown); alternates[i].append(nil); rows[i].alternateKeys.append(nil); parameters[i].append([:]) }
            }
            return column
        }
        for i in rows.indices {
            if alternates[i].contains(where: { $0 != nil }) { rows[i].alternates = alternates[i] }
            if parameters[i].contains(where: { !$0.isEmpty }) { rows[i].parameterVariations = parameters[i] }
        }
        for v in variants.indices {
            variants[v].notFitted = rows.count { $0.fitting[v] == .notFitted }
            variants[v].fitted = rows.count { $0.fitting[v] == .fitted || $0.fitting[v] == .alternate }
        }
        components = rows.sorted { $0.designator == $1.designator ? $0.sheet < $1.sheet : CompiledProject.natural($0.designator, $1.designator) }
    }

    /// The selection bar's view of one row: identity, footprint and its fitting per variant.
    public func info(_ component: Component) -> ObjectInfo {
        var info = ObjectInfo(kind: "Variant part", title: component.designator.isEmpty ? "Unannotated" : component.designator,
                              subtitle: component.comment.isEmpty ? nil : component.comment)
        info.properties = [.init("Footprint", component.footprint.isEmpty ? "None" : component.footprint),
                           .init("Sheet", component.sheet), .init("Unique ID", component.uniqueID.isEmpty ? "None" : component.uniqueID)]
        info.parameters = [.init("Base design", "Fitted")] + variants.indices.flatMap { v -> [ObjectInfo.Field] in
            let alternate = component.alternates?[v].flatMap { $0 }.map { " · \($0)" } ?? ""
            return [.init(variants[v].name, component.fitting[v].label + alternate)]
                + (component.parameterVariations?[v] ?? [:]).sorted { $0.key < $1.key }.map { .init("\(variants[v].name) · \($0.key)", $0.value) }
        }
        return info
    }
}
