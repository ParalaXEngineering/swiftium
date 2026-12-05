import SwiftiumModel
import Testing
@testable import SwiftiumEditorLibrary

/// Plan section 7: the most common prefix among the highest numbers, the next number zero-padded to the common width, n consecutive keys;
/// MPN keys propose the MPN; mixed keys or a server-generated key propose nothing; the collision check is one `anyOf` statement.
@MainActor @Test func keyPatternProposesTheNextNumberAndRefusesCollisions() async throws {
    let recent = ["REG-0097", "REG-0098", "CAP-0400", "REG-0099", "REG-0100"].map { (key: $0, mpn: "MPN-\($0)") }
    let proposal = KeyPattern.proposal(recent: recent, generatesKey: false)
    #expect(proposal == .pattern(KeyPattern(prefix: "REG-", start: 101, width: 4)))
    #expect(KeyPattern(prefix: "REG-", start: 101, width: 4).keys(3) == ["REG-0101", "REG-0102", "REG-0103"])
    #expect(KeyPattern(prefix: "R", start: 9998, width: 4).keys(3) == ["R9998", "R9999", "R10000"])
    #expect(KeyPattern.proposal(recent: ["8", "9", "10"].map { (key: $0, mpn: "") }, generatesKey: false) == .pattern(KeyPattern(prefix: "", start: 11, width: 1)))
    // Keys equal to their MPN (over half): the MPN; mixed keys (a digit in the prefix, no trailing number): nothing; server-generated: nothing.
    #expect(KeyPattern.proposal(recent: [("LM358", "LM358"), ("LM2904", "lm2904"), ("R-1", "")], generatesKey: false) == .mpn)
    #expect(KeyPattern.proposal(recent: [("TPS7A2033", ""), ("6f1c-ab", ""), ("R-1", "")], generatesKey: false) == .none)
    #expect(KeyPattern.proposal(recent: recent, generatesKey: true) == .none)
    #expect(KeyPattern.proposal(recent: [], generatesKey: false) == .none)

    var statements: [CatalogPredicate] = []
    let taken = try await KeyPattern.collisions(["REG-0101", "reg-0102", "REG-0103"], column: "Key") { predicate in
        statements.append(predicate); return ["REG-0102 "]
    }
    #expect(taken == ["reg-0102"])
    #expect(statements == [.anyOf(column: "Key", values: ["REG-0101", "reg-0102", "REG-0103", "REG-0102", "reg-0101", "reg-0103"].map { .text($0) })])
}
