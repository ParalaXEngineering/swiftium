import Foundation
import SwiftiumModel

/// The key proposal of new records (add-component plan section 7), pure: a prefix and a zero-padded number (`REG-0101`), from the table's
/// last keys. `ComponentSeries` reads the keys and checks the proposal; the series page edits `prefix` and `start`.
public struct KeyPattern: Equatable, Sendable {
    public var prefix: String
    public var start: Int
    public var width: Int
    public init(prefix: String, start: Int, width: Int) { self.prefix = prefix; self.start = start; self.width = width }

    /// `count` consecutive keys from `start`, the number zero-padded to `width` (a longer number is never cut).
    public func keys(_ count: Int) -> [String] {
        (0..<max(count, 0)).map { offset in
            let digits = String(start + offset)
            return prefix + String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
    }

    public enum Proposal: Equatable, Sendable {
        /// Rules 2-3: the next numbers of the pattern.
        case pattern(KeyPattern)
        /// Rule 4: the table's keys are MPNs; each record takes its own MPN.
        case mpn
        /// No pattern, or a server-generated key (rule 5): no proposal.
        case none
    }

    /// Rules 1-5 over the table's last keys (at most 50, any order) with each record's MPN cell (empty when none).
    /// Rule 4 is checked first: MPN keys (`LM358`, `LM2904`) also split into prefix and number and would give a meaningless next number.
    public static func proposal(recent: [(key: String, mpn: String)], generatesKey: Bool) -> Proposal {
        guard !generatesKey else { return .none }
        let pairs = recent.map { (key: $0.key.trimmingCharacters(in: .whitespaces), mpn: $0.mpn.trimmingCharacters(in: .whitespaces)) }.filter { !$0.key.isEmpty }
        guard !pairs.isEmpty else { return .none }
        if pairs.filter({ !$0.mpn.isEmpty && $0.key.caseInsensitiveCompare($0.mpn) == .orderedSame }).count * 2 > pairs.count { return .mpn }
        let split = pairs.compactMap { split($0.key) }
        // Mixed keys (GUIDs, MPNs, a few numbered ones): no pattern.
        guard split.count * 2 > pairs.count else { return .none }
        // Rule 2: the most common prefix among the highest numbers; a tie goes to the prefix holding the highest number.
        // ponytail: "the highest" = the top 10 numbers; widen it if tables interleave many prefixes.
        let top = split.sorted { $0.number > $1.number }.prefix(10)
        var counts: [String: Int] = [:]
        for key in top { counts[key.prefix, default: 0] += 1 }
        guard let prefix = top.max(by: { (counts[$0.prefix]!, $0.number) < (counts[$1.prefix]!, $1.number) })?.prefix else { return .none }
        let own = split.filter { $0.prefix == prefix }
        // Rule 3: the common width is the most frequent digit count of that prefix's keys (the larger on a tie).
        var widths: [Int: Int] = [:]
        for key in own { widths[key.width, default: 0] += 1 }
        let width = widths.max { ($0.value, $0.key) < ($1.value, $1.key) }?.key ?? 1
        return .pattern(KeyPattern(prefix: prefix, start: (own.map(\.number).max() ?? 0) + 1, width: width))
    }

    /// A key as prefix (no digit: letters and separators, possibly empty) and trailing number; nil when it has no trailing number or a digit in its prefix.
    static func split(_ key: String) -> (prefix: String, number: Int, width: Int)? {
        let digits = key.reversed().prefix { $0.isASCII && $0.isNumber }
        let prefix = key.dropLast(digits.count)
        guard !digits.isEmpty, digits.count <= 18, !prefix.contains(where: \.isNumber), let number = Int(String(digits.reversed())) else { return nil }
        return (String(prefix), number, digits.count)
    }

    /// The proposed keys already in the table (case-insensitive): ONE statement, `anyOf` on the key column over every key as given, uppercased and lowercased.
    /// `rows` runs the predicate and returns the key cells of the rows it matches.
    /// Runs on the caller's actor (`isolation`), so `rows` may read its state.
    public static func collisions(_ keys: [String], column: String, isolation: isolated (any Actor)? = #isolation,
                                  rows: (CatalogPredicate) async throws -> [String]) async throws -> [String] {
        let keys = keys.filter { !$0.isEmpty }
        guard !keys.isEmpty else { return [] }
        var values: [String] = []
        for value in keys + keys.map({ $0.uppercased() }) + keys.map({ $0.lowercased() }) where !values.contains(value) { values.append(value) }
        let found = Set(try await rows(.anyOf(column: column, values: values.map { .text($0) })).map { $0.trimmingCharacters(in: .whitespaces).uppercased() })
        return keys.filter { found.contains($0.uppercased()) }
    }
}
