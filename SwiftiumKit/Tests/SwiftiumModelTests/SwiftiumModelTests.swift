import Foundation
import Synchronization
import Testing
import SwiftiumModel

private struct Counter: Equatable { var value = 0 }

private struct Add: Command {
    var amount: Int
    func apply(to document: Counter) throws(CommandError) -> Counter {
        guard amount != 0 else { throw .invalidArgument("amount is zero") }
        return Counter(value: document.value + amount)
    }
}

private struct Value: Query {
    func run(on document: Counter) -> Int { document.value }
}

@Test func transactionAppliesCommandsInOrder() throws {
    let transaction = Transaction<Counter>("add", base: VersionToken(1), commands: [Add(amount: 2), Add(amount: 3)])
    #expect(try Value().run(on: transaction.apply(to: Counter())) == 5)
}

@Test func refusalAnywhereThrowsTypedError() {
    let transaction = Transaction<Counter>("add", base: VersionToken(1), commands: [Add(amount: 2), Add(amount: 0)])
    #expect(throws: CommandError.invalidArgument("amount is zero")) { try transaction.apply(to: Counter()) }
}

@Test func resultAndErrorsRoundTripThroughJSON() throws {
    let result = TransactionResult(label: "add", version: VersionToken(7))
    let json = try JSONEncoder().encode(result)
    #expect(String(decoding: json, as: UTF8.self).contains(#""version":7"#))
    #expect(try JSONDecoder().decode(TransactionResult.self, from: json) == result)

    let errors: [CommandError] = [
        .staleVersion(base: VersionToken(1), current: VersionToken(2)), .refused(reason: "r"),
        .invalidArgument("a"), .nothingToUndo, .nothingToRedo, .controlHeld(client: "c"),
        .controlRevoked, .notController,
    ]
    #expect(try JSONDecoder().decode([CommandError].self, from: JSONEncoder().encode(errors)) == errors)
}

/// The layer stack and rules decode on first read, once, and board versions copied from one another share the result.
private final class Runs: Sendable { let count = Mutex(0) }

@Test func boardDecodesItsLayerStackOnFirstReadOnce() {
    let runs = Runs()
    var board = Board()
    board.decodeLater(layerStack: {
        runs.count.withLock { $0 += 1 }
        return PcbLayerStack(source: "LAYER_V8_", layers: [], drillPairs: [], raw: [], issues: [])
    }, rules: { PcbRules(rules: [], issues: []) })
    let copy = board
    #expect(runs.count.withLock { $0 } == 0)
    #expect(board.layerStack.source == "LAYER_V8_" && copy.layerStack.source == "LAYER_V8_")
    #expect(runs.count.withLock { $0 } == 1)
    board.layerStack.issues = ["edited"]
    #expect(copy.layerStack.issues.isEmpty && board.layerStack.issues == ["edited"])
}

/// Probing 20 nets of eight 1 MB tiles each through a 64 MB cache: it never holds more than its limit, drops the least
/// recently used first and refuses a value larger than the whole limit.
@Test func byteLRUStaysUnderItsLimit() {
    var cache = ByteLRU<String, Int>(limit: 64 << 20)
    for net in 0..<20 {
        for tile in 0..<8 { cache.insert(tile, for: "net\(net)|tile\(tile)", bytes: 1 << 20); #expect(cache.bytes <= cache.limit) }
        _ = cache["net0|tile0"] // shown again: stays
    }
    #expect(cache.count == 64 && cache.bytes == 64 << 20)
    #expect(cache["net0|tile0"] == 0 && cache["net0|tile1"] == nil && cache["net19|tile7"] == 7)
    #expect(cache.insert(9, for: "huge", bytes: (64 << 20) + 1) == ["huge"] && cache["huge"] == nil)
    #expect(cache.insert(1, for: "half", bytes: 32 << 20).count == 32 && cache.bytes <= cache.limit)
    cache.removeAll { $0.hasPrefix("net") }
    #expect(cache.count == 1 && cache.bytes == 32 << 20)
}
