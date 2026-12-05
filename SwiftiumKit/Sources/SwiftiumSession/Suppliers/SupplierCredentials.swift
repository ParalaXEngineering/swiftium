import Foundation
import Security
import Synchronization

/// Supplier API secrets. Not Codable on purpose; `print`, `dump`, interpolation and mirrors show only the provider.
public enum SupplierCredential: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    case digikey(clientID: String, clientSecret: String)
    case mouser(apiKey: String)

    public var provider: SupplierProvider {
        switch self { case .digikey: .digikey; case .mouser: .mouser }
    }
    public var description: String { "SupplierCredential(\(provider.rawValue), redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["provider": provider], displayStyle: .enum) }

    /// Keychain payload; private so no CLI/JSON path can encode a credential.
    fileprivate struct Stored: Codable { var clientID: String?; var clientSecret: String?; var apiKey: String? }
    fileprivate var stored: Stored {
        switch self {
        case .digikey(let id, let secret): Stored(clientID: id, clientSecret: secret)
        case .mouser(let key): Stored(apiKey: key)
        }
    }
    fileprivate init?(_ provider: SupplierProvider, _ s: Stored) {
        switch provider {
        case .digikey: guard let id = s.clientID, let secret = s.clientSecret else { return nil }; self = .digikey(clientID: id, clientSecret: secret)
        case .mouser: guard let key = s.apiKey else { return nil }; self = .mouser(apiKey: key)
        }
    }
}

/// Where supplier credentials live: the Keychain in the app and CLI, memory in tests.
public protocol SupplierCredentialStore: Sendable {
    func credential(for provider: SupplierProvider) throws -> SupplierCredential?
    func save(_ credential: SupplierCredential) throws
    func delete(_ provider: SupplierProvider) throws
    func all() throws -> [SupplierCredential]
}

extension SupplierCredentialStore {
    public func all() throws -> [SupplierCredential] { try SupplierProvider.allCases.compactMap { try credential(for: $0) } }
}

public final class InMemorySupplierCredentialStore: SupplierCredentialStore {
    private let items = Mutex<[SupplierProvider: SupplierCredential]>([:])
    public init() {}
    public func credential(for provider: SupplierProvider) throws -> SupplierCredential? { items.withLock { $0[provider] } }
    public func save(_ credential: SupplierCredential) throws { items.withLock { $0[credential.provider] = credential } }
    public func delete(_ provider: SupplierProvider) throws { _ = items.withLock { $0.removeValue(forKey: provider) } }
}

/// Generic-password items (service + provider account, JSON value). iOS/iPadOS: this device only, readable after first
/// unlock. macOS: the default (login) keychain and search list, because the data-protection keychain needs an application-identifier entitlement
/// that a locally signed build lacks (errSecMissingEntitlement, -34018).
public struct KeychainSupplierCredentialStore: SupplierCredentialStore {
    public static let defaultService = "engineering.paralax.swiftium.suppliers"
    let service: String
    public init(service: String = Self.defaultService) { self.service = service }
    /// A test host (or a CLI child of one) never touches the login keychain: one in-memory store per service and process, shared by every instance.
    private static let isolatedItems = Mutex<[String: InMemorySupplierCredentialStore]>([:])
    private var isolated: InMemorySupplierCredentialStore? {
        SessionSupport.isolated ? Self.isolatedItems.withLock { items in
            if let store = items[service] { return store }
            let store = InMemorySupplierCredentialStore(); items[service] = store; return store
        } : nil
    }

    private func query(_ provider: SupplierProvider) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: provider.rawValue]
    }

    public func credential(for provider: SupplierProvider) throws -> SupplierCredential? {
        if let isolated { return try isolated.credential(for: provider) }
        var q = query(provider)
        q[kSecReturnData] = true; q[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw SupplierError.keychain(status: status) }
        guard let stored = try? JSONDecoder().decode(SupplierCredential.Stored.self, from: data), let credential = SupplierCredential(provider, stored) else {
            throw SupplierError.invalidResponse("stored \(provider.rawValue) credential")
        }
        return credential
    }

    public func save(_ credential: SupplierCredential) throws {
        if let isolated { return try isolated.save(credential) }
        let data = try JSONEncoder().encode(credential.stored), q = query(credential.provider)
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = q
            add[kSecValueData] = data
            #if !os(macOS)
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            #endif
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SupplierError.keychain(status: status) }
    }

    public func delete(_ provider: SupplierProvider) throws {
        if let isolated { return try isolated.delete(provider) }
        let status = SecItemDelete(query(provider) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SupplierError.keychain(status: status) }
    }
}
