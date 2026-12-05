import Foundation
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Test func catalogStorePoolsByCanonicalLocatorAndClosesOwners() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore(), a = DocumentStore.Owner.make(), b = DocumentStore.Owner.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    async let first = store.catalog(at: url, for: a)
    async let second = store.catalog(at: url.deletingLastPathComponent().appending(path: "./catalog.sqlite"), for: b)
    let (one, two) = try await (first, second)
    #expect(one === two)
    #expect(await store.releaseCatalog(a))
    #expect(try await store.catalog(at: url, for: b) === two)
    await #expect(throws: (any Error).self) { try await store.catalog(at: url, for: a) }
    #expect(await store.releaseCatalog(b))
    let c = DocumentStore.Owner.make()
    let reopened = try await store.catalog(at: url, for: c)
    #expect(reopened !== one)
    #expect(await store.releaseCatalog(c))
}

@Test func failedCatalogStoreLoadCanBeRetriedAfterRepair() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore(), owner = DocumentStore.Owner.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let original = try Data(contentsOf: url)
    try Data("invalid".utf8).write(to: url)
    await #expect(throws: (any Error).self) { try await store.catalog(at: url, for: owner) }
    try original.write(to: url)
    let session = try await store.catalog(at: url, for: owner)
    #expect(await session.summary().counts == [3])
    #expect(await store.releaseCatalog(owner))
}

private actor CatalogStoreGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private func waitForCatalogStore(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    #expect(await condition())
}

@Test func catalogCloseDuringOpenNeverReregistersItsOwner() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore(), owner = DocumentStore.Owner.make(), gate = CatalogStoreGate()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    await store.setCatalogLoadCheckpoint { await gate.wait() }
    let load = Task { try await store.catalog(at: url, for: owner) }
    try await waitForCatalogStore { await store.catalogOwnerCount(url) == 1 }
    let close = Task { await store.releaseCatalog(owner) }
    try await waitForCatalogStore { await store.catalogIsClosing(owner) }
    let again = Task { await store.releaseCatalog(owner) }
    await gate.release()
    #expect(await close.value)
    #expect(await again.value)
    _ = await load.result
    await #expect(throws: (any Error).self) { try await store.catalog(at: url, for: owner) }
    let other = DocumentStore.Owner.make()
    #expect(await (try store.catalog(at: url, for: other)).summary().counts == [3])
    #expect(await store.releaseCatalog(other))
}

@Test func cancellingOneCatalogWaiterPreservesTheOtherOwnersLoad() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore(), a = DocumentStore.Owner.make(), b = DocumentStore.Owner.make(), gate = CatalogStoreGate()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    await store.setCatalogLoadCheckpoint { await gate.wait() }
    let first = Task { try await store.catalog(at: url, for: a) }
    let second = Task { try await store.catalog(at: url, for: b) }
    try await waitForCatalogStore { await store.catalogOwnerCount(url) == 2 }
    first.cancel(); await gate.release()
    do { _ = try await first.value; Issue.record("Cancelled waiter returned a session") } catch is CancellationError {}
    let shared = try await second.value
    #expect(await shared.summary().counts == [3])
    #expect(await store.releaseCatalog(a))
    #expect(try await store.catalog(at: url, for: b) === shared)
    #expect(await store.releaseCatalog(b))
}
