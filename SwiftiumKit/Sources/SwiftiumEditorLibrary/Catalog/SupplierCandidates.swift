import Foundation
import SwiftiumSession

/// Candidate parts for a record the suppliers have no exact MPN for: which of a keyword search's parts is meant, judged by the MPN and the
/// record's footprint names. Pure; `SupplierSync` asks the suppliers and decides what to propose.
public enum SupplierCandidates {
    /// The values of the part's package parameters (name contains "package" or begins with "case"; "Packaging" is neither), sorted by name,
    /// duplicates dropped, joined with ", "; nil when there is none.
    public nonisolated static func packageText(_ part: SupplierPart) -> String? {
        var values: [String] = []
        for (name, value) in part.parameters.sorted(by: { $0.key < $1.key }) {
            let lower = name.lowercased()
            guard lower.contains("package") || lower.hasPrefix("case"), !value.isEmpty, !values.contains(value) else { continue }
            values.append(value)
        }
        return values.isEmpty ? nil : values.joined(separator: ", ")
    }
    nonisolated static func normalised(_ text: String) -> String { String(text.uppercased().filter { $0.isLetter || $0.isNumber }) }

    /// Whether `needle` occurs in `haystack` with no digit right before or after it ("SOT23" is not in "SOT235", "LM358" not in "LM3580"),
    /// so a shorter name never stands for a longer one. Both normalised.
    private nonisolated static func containsAtBoundary(_ haystack: String, _ needle: String) -> Bool {
        var from = haystack.startIndex
        while !needle.isEmpty, let found = haystack.range(of: needle, range: from..<haystack.endIndex) {
            let before = found.lowerBound == haystack.startIndex ? nil : haystack[haystack.index(before: found.lowerBound)]
            let after = found.upperBound == haystack.endIndex ? nil : haystack[found.upperBound]
            if before?.isNumber != true, after?.isNumber != true { return true }
            from = haystack.index(after: found.lowerBound)
        }
        return false
    }

    /// Whether a package token (the package text split on `,`, `(` and `)`) and a footprint name agree: normalised, both at least 4
    /// characters, one containing the other at a digit boundary ("SOT-23-5" and "SOT23-5_L2.9", "0603 (1608 Metric)" and "R0603"; not
    /// "SOT-23" and "SOT-23-5"). Text only: "8-SOIC" and "SOIC-8" stay undecided. A token naming a metric size ("0603 Metric") is dropped:
    /// the same digits are another size in inches.
    public nonisolated static func matches(_ part: SupplierPart, footprints: [String]) -> Bool {
        let names = footprints.map(normalised).filter { $0.count >= 4 }
        guard !names.isEmpty, let text = packageText(part) else { return false }
        return text.split(whereSeparator: { ",()".contains($0) }).map { normalised(String($0)) }.filter { $0.count >= 4 && !$0.contains("METRIC") }
            .contains { token in names.contains { containsAtBoundary($0, token) || containsAtBoundary(token, $0) } }
    }
    /// The part's MPN and `mpn` contain one another at a digit boundary once normalised ("LP5907MFX-3.3/NOPB" is related to "LP5907MFX-3.3").
    public nonisolated static func related(_ part: SupplierPart, mpn: String) -> Bool {
        let own = normalised(part.manufacturerPartNumber), wanted = normalised(mpn)
        return !own.isEmpty && !wanted.isEmpty && (containsAtBoundary(own, wanted) || containsAtBoundary(wanted, own))
    }
    /// The one related candidate whose package matches a footprint, nil when none or several do. A keyword search can return unrelated parts
    /// with the same package, so an unrelated part never settles; a single related candidate without a footprint match is not settled either.
    public nonisolated static func settled(_ candidates: [SupplierPart], mpn: String, footprints: [String]) -> SupplierPart? {
        let matching = candidates.filter { related($0, mpn: mpn) && matches($0, footprints: footprints) }
        return matching.count == 1 ? matching[0] : nil
    }
}
