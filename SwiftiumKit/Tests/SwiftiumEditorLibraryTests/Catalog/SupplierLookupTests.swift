import Foundation
import SwiftiumEditorLibrary
import SwiftiumSession
import Testing

/// A supplier answering after `delay` seconds whatever its task's cancellation (a stale answer still arrives).
private struct StubClient: SupplierClient {
    let provider: SupplierProvider
    var delay: @Sendable (String) -> Double = { _ in 0 }
    var error: (any Error)?
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] {
        let seconds = delay(keyword)
        await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { done.resume() } }
        if let error { throw error }
        return (1...2).map { SupplierPart(provider: provider, manufacturer: "M", manufacturerPartNumber: "\(provider.rawValue)-\(keyword)-\($0)", description: "") }
    }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? { nil }
    func part(supplierPartNumber: String) async throws -> SupplierPart? { nil }
}
private struct Leaky: Error, CustomStringConvertible { let description: String }

@MainActor private func settle(_ lookup: SupplierLookup) async throws {
    for _ in 0..<500 where lookup.isLoading { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!lookup.isLoading)
}
private func store(_ credentials: SupplierCredential...) throws -> InMemorySupplierCredentialStore {
    let store = InMemorySupplierCredentialStore()
    for credential in credentials { try store.save(credential) }
    return store
}

/// Both providers are asked; DigiKey's results come first even when Mouser answers first. One provider searches only itself.
@MainActor @Test func supplierLookupMergesResultsInProviderOrder() async throws {
    let lookup = SupplierLookup(query: " RC0603 ", store: try store(.mouser(apiKey: "k"), .digikey(clientID: "i", clientSecret: "s"))) { credential in
        StubClient(provider: credential.provider, delay: { _ in credential.provider == .digikey ? 0.1 : 0 })
    }
    await lookup.load()
    #expect(lookup.providers == [.digikey, .mouser] && lookup.message == nil)
    lookup.search()
    #expect(lookup.isLoading)
    try await settle(lookup)
    #expect(lookup.results.map(\.manufacturerPartNumber) == ["digikey-RC0603-1", "digikey-RC0603-2", "mouser-RC0603-1", "mouser-RC0603-2"])
    lookup.choice = .one(.mouser); lookup.search()
    try await settle(lookup)
    #expect(lookup.results.map(\.provider) == [.mouser, .mouser])
}

/// A newer search replaces a slower older one; the older answer arriving later is dropped, as is one after cancel().
@MainActor @Test func supplierLookupDropsStaleResults() async throws {
    let lookup = SupplierLookup(query: "slow", store: try store(.mouser(apiKey: "k"))) { credential in
        StubClient(provider: credential.provider, delay: { $0 == "slow" ? 0.3 : 0 })
    }
    lookup.search()
    lookup.query = "fast"; lookup.search()
    try await settle(lookup)
    #expect(lookup.results.map(\.manufacturerPartNumber) == ["mouser-fast-1", "mouser-fast-2"])
    try await Task.sleep(for: .milliseconds(500))
    #expect(lookup.results.map(\.manufacturerPartNumber) == ["mouser-fast-1", "mouser-fast-2"])
    lookup.query = "slow"; lookup.search(); lookup.cancel()
    #expect(!lookup.isLoading && lookup.results.isEmpty)
    try await Task.sleep(for: .milliseconds(500))
    #expect(lookup.results.isEmpty)
}

/// Starting a search clears the previous results at once: a stale part cannot be picked while the new search runs.
@MainActor @Test func supplierLookupClearsResultsWhenASearchStarts() async throws {
    let lookup = SupplierLookup(query: "a", store: try store(.mouser(apiKey: "k"))) { credential in
        StubClient(provider: credential.provider, delay: { $0 == "b" ? 0.3 : 0 })
    }
    lookup.search()
    try await settle(lookup)
    #expect(lookup.results.count == 2)
    lookup.query = "b"; lookup.search()
    #expect(lookup.isLoading && lookup.results.isEmpty)
    try await settle(lookup)
    #expect(lookup.results.count == 2)
}

/// A store answering after `delay` seconds, like a slow Keychain read.
private struct SlowStore: SupplierCredentialStore {
    let base: InMemorySupplierCredentialStore
    func credential(for provider: SupplierProvider) throws -> SupplierCredential? { Thread.sleep(forTimeInterval: 0.3); return try base.credential(for: provider) }
    func save(_ credential: SupplierCredential) throws { try base.save(credential) }
    func delete(_ provider: SupplierProvider) throws { try base.delete(provider) }
    func all() throws -> [SupplierCredential] { try base.all() }
}

/// Closing the panel (cancel) while the credential read runs starts no search and makes no client call.
@MainActor @Test func supplierLookupStartStopsWhenCancelledDuringLoad() async throws {
    let lookup = SupplierLookup(query: "RC0603", store: SlowStore(base: try store(.mouser(apiKey: "k")))) { _ in
        Issue.record("no client after cancel"); return StubClient(provider: .mouser)
    }
    let opening = Task { await lookup.start() }
    try await Task.sleep(for: .milliseconds(50))
    lookup.cancel()
    await opening.value
    try await Task.sleep(for: .milliseconds(200))
    #expect(!lookup.isLoading && lookup.results.isEmpty)
}

/// No stored credential: the hint to Settings, no request, no results.
@MainActor @Test func supplierLookupWithoutCredentialPointsToSettings() async throws {
    let lookup = SupplierLookup(query: "RC0603", store: InMemorySupplierCredentialStore()) { _ in
        Issue.record("no client without a credential"); return StubClient(provider: .mouser)
    }
    await lookup.load()
    #expect(lookup.providers.isEmpty && lookup.message == SupplierLookup.missingCredential)
    lookup.search()
    try await settle(lookup)
    #expect(lookup.results.isEmpty && lookup.message == SupplierLookup.missingCredential)
}

/// Errors show only text-free `SupplierError` descriptions: an error carrying the key is replaced; the other provider's parts stay.
@MainActor @Test func supplierLookupErrorTextHasNoSecret() async throws {
    let secret = "SECRET-KEY-123"
    let lookup = SupplierLookup(query: "RC0603", store: try store(.mouser(apiKey: secret), .digikey(clientID: "i", clientSecret: "s"))) { credential in
        guard case let .mouser(key) = credential else { return StubClient(provider: credential.provider) }
        return StubClient(provider: .mouser, error: Leaky(description: "bad key \(key)"))
    }
    lookup.search()
    try await settle(lookup)
    #expect(lookup.message == "Mouser: supplier request failed" && lookup.results.map(\.provider) == [.digikey, .digikey])
    #expect(lookup.message?.contains(secret) == false)
    let refused = SupplierLookup(query: "RC0603", store: try store(.mouser(apiKey: secret))) { _ in
        StubClient(provider: .mouser, error: SupplierError.http(status: 401))
    }
    refused.search()
    try await settle(refused)
    #expect(refused.message == "Mouser: supplier HTTP 401" && refused.results.isEmpty)
}

/// Back from Map Fields..., results are reused only for the query and provider that produced them; otherwise a new search starts.
@MainActor @Test func supplierLookupReusesResultsOnlyForTheSameSearch() async throws {
    let lookup = SupplierLookup(query: "A", store: try store(.mouser(apiKey: "k"), .digikey(clientID: "i", clientSecret: "s"))) { StubClient(provider: $0.provider) }
    await lookup.start(); try await settle(lookup)
    let first = lookup.results
    #expect(first.count == 4)
    await lookup.start()
    #expect(lookup.results == first && !lookup.isLoading)
    lookup.query = "B"
    await lookup.start(); #expect(lookup.isLoading || lookup.results.isEmpty); try await settle(lookup)
    #expect(lookup.results.allSatisfy { $0.manufacturerPartNumber.contains("-B-") })
    lookup.choice = .one(.mouser)
    await lookup.start(); try await settle(lookup)
    #expect(lookup.results.map(\.provider) == [.mouser, .mouser])
}

/// Editing the query (or provider) after submitting, without a new search, drops the running search's results.
@MainActor @Test func supplierLookupDropsResultsOfAnEditedQuery() async throws {
    let lookup = SupplierLookup(query: "A", store: try store(.mouser(apiKey: "k"))) { StubClient(provider: $0.provider, delay: { _ in 0.1 }) }
    await lookup.start()
    lookup.query = " B "
    try await settle(lookup)
    #expect(lookup.results.isEmpty && lookup.searchedQuery == "A")
    lookup.query = "A"; lookup.search(); lookup.choice = .one(.digikey)
    try await settle(lookup)
    #expect(lookup.results.isEmpty)
}
