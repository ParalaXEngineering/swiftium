import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

/// Where a component probe's physical references appear in the project's tables (Design Probe destination cards, CLI
/// `probe --destinations`): their BomDoc lines and their Variant Manager rows, one per placed part and channel copy, with the
/// compiled variant's fitting. Read from one compile; navigation only (BomDoc authoring is DF-16).
public struct ProbeDestinations: Codable, Sendable, Equatable {
    public struct BomRow: Codable, Sendable, Equatable, Identifiable {
        /// The BomDoc's path; the line's table ID (`BomTable.Line.id`, negative for a line the BomDoc does not store) and number.
        public var bom: String
        public var line: Int
        public var number: Int
        /// The line's catalog identity (`BomTable.Line.catalogID`): a derived ID can name another line after another join.
        public var catalogID: String
        /// Every designator of the line, natural order (the probed ones and the others it lists).
        public var designators: [String]
        /// Fitted units in the compiled variant (Base: every unit).
        public var quantity: Int
        public var comment, footprint: String
        /// A live line the BomDoc does not store yet ("Not in BomDoc").
        public var derived: Bool
        /// Each BomDoc numbers its own lines: a row is its document and line.
        public var id: String { bom + "|\(line)" }
    }
    public struct VariantRow: Codable, Sendable, Equatable {
        /// `VariantMatrix.Component.id`: the sheet copy's path, the sheet and the part, so channel copies stay distinct.
        public var id: String
        public var designator, sheet, comment: String
        /// The compiled variant's fitting; nil for Base (fitted as drawn).
        public var fitting: VariantMatrix.Fitting?
        /// The alternate part the variant fits instead, when it does.
        public var alternate: String?
    }
    /// The compiled variant (nil: Base).
    public var variant: String?
    public var bom: [BomRow]
    /// Why `bom` is empty: no BomDoc in the project, one that cannot be read, or no line lists these parts.
    public var bomUnavailable: String?
    public var variants: [VariantRow]
    /// Why `variants` is empty: a project without variants, or parts the Variant Manager has no row for (PCB-only).
    public var variantsUnavailable: String?

    /// `boms`: each BomDoc reference's path and its table joined with `matrix` (or why it cannot be read); empty without one.
    public init(references: [String], variant: String?, boms: [(path: String, table: Result<BomTable, any Error>)], matrix: VariantMatrix) {
        let wanted = Set(references.map { $0.uppercased() }), shown = references.sorted(by: CompiledProject.natural).joined(separator: ", ")
        self.variant = variant
        let v = variant.flatMap { name in matrix.variants.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
        bom = boms.flatMap { path, table in
            ((try? table.get())?.lines ?? []).filter { $0.designators.contains { wanted.contains($0.uppercased()) } }.map { line in
                BomRow(bom: path, line: line.id, number: line.number, catalogID: line.catalogID, designators: line.designators,
                       quantity: v.flatMap(line.quantity(inVariant:)) ?? line.quantity, comment: line.comment, footprint: line.footprint, derived: line.derived)
            }
        }
        let unreadable = boms.compactMap { path, table -> String? in
            guard case .failure(let error) = table else { return nil }
            return "\(URL(filePath: path).lastPathComponent) cannot be read: \(error)"
        }
        bomUnavailable = !bom.isEmpty ? nil : boms.isEmpty ? "The project has no BomDoc." : unreadable.first ?? "No BomDoc line lists \(shown)."
        // Without variants the Variant Manager has nothing to show for a part (as BOM Show in Variant Manager).
        variants = matrix.variants.isEmpty ? [] : matrix.components.filter { wanted.contains($0.reference.uppercased()) }.map { row in
            VariantRow(id: row.id, designator: row.designator, sheet: row.sheet, comment: row.comment,
                       fitting: v.map { row.fitting.indices.contains($0) ? row.fitting[$0] : .unknown }, alternate: v.flatMap { row.alternates?[$0] })
        }
        variantsUnavailable = matrix.variants.isEmpty ? "The project has no variants."
            : variants.isEmpty ? "The Variant Manager has no row for \(shown) (placed on the PCB only)." : nil
    }
}

extension ProjectSession {
    /// The BomDoc lines and Variant Manager rows of physical references in `snapshot`'s compile, built off the actor: each
    /// found BomDoc is read and joined with that compile's parts as the BOM tab joins them, so line IDs agree with its rows.
    public func probeDestinations(_ references: [String], in snapshot: CompiledSnapshot) async throws -> ProbeDestinations {
        let boms = self.references.filter { $0.kind == "bomdoc" }, parsed = projectVariants, compiled = snapshot.compiled
        return try await cancellableDetached {
            let matrix = VariantMatrix(variants: parsed, compiled: compiled)
            let tables = boms.map { reference -> (path: String, table: Result<BomTable, any Error>) in
                guard reference.status == .found, let path = reference.candidates.first else {
                    return (reference.path, .failure(LibraryError.malformed("the file is \(reference.status.rawValue)")))
                }
                return (path, Result { BomTable(bom: try ActiveBom(contentsOf: URL(filePath: path)), parts: matrix) })
            }
            try Task.checkCancellation()
            return ProbeDestinations(references: references, variant: snapshot.variant, boms: tables, matrix: matrix)
        }
    }
}
