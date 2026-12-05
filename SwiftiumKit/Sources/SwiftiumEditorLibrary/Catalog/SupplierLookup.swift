import Foundation
import Observation
import SwiftiumSession

/// The Add Component sheet's supplier lookup (plan L7, add-component S1): asks the chosen providers that have a stored credential for the typed
/// text only (a DigiKey number or URL is tried as such first, `AddComponent.lookups`), results merged in provider order. Picked results are suggestions the draft's Save commits (D4).
@MainActor @Observable public final class SupplierLookup {
    public enum Choice: Hashable { case all, one(SupplierProvider) }
    nonisolated public static let missingCredential = "No supplier credential: add one in Settings > Suppliers."
    nonisolated public static let limit = 20
    public var query: String
    public var choice: Choice = .all
    /// Providers with a stored credential, in `SupplierProvider` order (`load()`).
    public private(set) var providers: [SupplierProvider] = []
    public private(set) var results: [SupplierPart] = []
    public private(set) var isLoading = false
    /// Text-free: the missing-credential hint or `<Provider>: <SupplierError>`; never supplier text or credentials.
    public private(set) var message: String?
    /// The trimmed query and provider choice of the search that produced `results`.
    @ObservationIgnored private var searched: (query: String, choice: Choice)?
    /// The trimmed query of the search that produced `results`, unaffected by later edits of `query`.
    public var searchedQuery: String? { searched?.query }
    @ObservationIgnored private let store: any SupplierCredentialStore
    @ObservationIgnored private let makeClient: @Sendable (SupplierCredential) -> any SupplierClient
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    public init(query: String = "", store: any SupplierCredentialStore = KeychainSupplierCredentialStore(),
                makeClient: @escaping @Sendable (SupplierCredential) -> any SupplierClient = { makeSupplierClient($0) }) {
        self.query = query; self.store = store; self.makeClient = makeClient
    }

    /// Lists the providers with a stored credential; the Keychain is read off the main actor.
    public func load() async {
        let store = store
        do {
            providers = try await Task.detached { try SupplierProvider.allCases.filter { try store.credential(for: $0) != nil } }.value
            message = providers.isEmpty ? Self.missingCredential : nil
        } catch { providers = []; message = Self.text(error) }
    }

    /// Opens the panel: lists the providers, then searches a prefilled query. Closing (`cancel()`) while the Keychain is read
    /// stops it before any search or client call.
    /// Results kept from an earlier search are reused only when the query and provider still match (back from Map Fields...).
    public func start() async {
        if !results.isEmpty, searched?.query == query.trimmingCharacters(in: .whitespacesAndNewlines), searched?.choice == choice { return }
        let id = generation
        await load()
        guard id == generation, !Task.isCancelled, !providers.isEmpty, !query.isEmpty else { return }
        search()
    }

    /// Cancels the running search; its result, if any still arrives, is dropped.
    public func cancel() { task?.cancel(); task = nil; generation += 1; isLoading = false }

    /// Searches the trimmed query; replaces any running search, whose result is then dropped. The previous results are cleared
    /// at once so a stale part cannot be picked while the new search runs.
    public func search() {
        cancel()
        results = []
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searched = (keyword, choice)
        guard !keyword.isEmpty else { return }
        let wanted: [SupplierProvider] = switch choice { case .all: SupplierProvider.allCases; case let .one(provider): [provider] }
        let id = generation, store = store, makeClient = makeClient
        isLoading = true; message = nil
        task = Task { [weak self] in
            let (parts, message) = await Self.run(AddComponent.lookups(keyword), wanted, store, makeClient)
            guard let self, id == self.generation, !Task.isCancelled else { return }
            // The query was edited (or the provider changed) after submitting: the results belong to another search.
            guard keyword == self.query.trimmingCharacters(in: .whitespacesAndNewlines), self.choice == self.searched?.choice else {
                isLoading = false; task = nil; return
            }
            results = parts; self.message = message; isLoading = false; task = nil
        }
    }

    /// Nonisolated: credentials are read and the providers queried off the main actor; credentials never leave this function.
    nonisolated private static func run(_ lookups: [AddComponentLookup], _ wanted: [SupplierProvider], _ store: any SupplierCredentialStore,
                                        _ makeClient: @escaping @Sendable (SupplierCredential) -> any SupplierClient) async -> ([SupplierPart], String?) {
        var credentials: [SupplierCredential] = []
        for provider in wanted {
            do { if let credential = try store.credential(for: provider) { credentials.append(credential) } } catch {
                return ([], "\(provider.title): \(text(error))")
            }
        }
        guard !credentials.isEmpty else { return ([], missingCredential) }
        let outcomes = await withTaskGroup(of: (Int, Result<[SupplierPart], any Error>).self) { group in
            for (index, credential) in credentials.enumerated() {
                group.addTask {
                    do { return (index, .success(try await find(lookups, makeClient(credential)))) } catch { return (index, .failure(error)) }
                }
            }
            var outcomes = [Result<[SupplierPart], any Error>?](repeating: nil, count: credentials.count)
            for await (index, outcome) in group { outcomes[index] = outcome }
            return outcomes
        }
        var parts: [SupplierPart] = [], failure: String?
        for (credential, outcome) in zip(credentials, outcomes) {
            switch outcome {
            case let .success(found)?: parts += found
            case let .failure(error)?: failure = failure ?? "\(credential.provider.title): \(text(error))"
            case nil: break
            }
        }
        return (parts, failure)
    }

    /// The first lookup that finds something (a DigiKey number or a URL's MPN, then the keyword: `AddComponent.lookups`).
    nonisolated static func find(_ lookups: [AddComponentLookup], _ client: any SupplierClient) async throws -> [SupplierPart] {
        for lookup in lookups {
            let found: [SupplierPart]
            switch lookup {
            case let .supplierNumber(number): found = try await client.part(supplierPartNumber: number).map { [$0] } ?? []
            case let .mpn(mpn): found = try await client.part(manufacturerPartNumber: mpn).map { [$0] } ?? []
            case let .keyword(keyword): found = try await client.search(keyword: keyword, limit: limit)
            }
            if !found.isEmpty { return found }
        }
        return []
    }

    /// Only `SupplierError` descriptions (text-free by contract) are shown; any other error gets a generic text.
    nonisolated static func text(_ error: any Error) -> String { ((error as? SupplierError) ?? .transport).description }
}

extension SupplierProvider {
    /// The provider's display name.
    public var title: String { switch self { case .digikey: "DigiKey"; case .mouser: "Mouser" } }
}
