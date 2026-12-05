import Foundation
import Testing
import SwiftiumSession

@Test func supplierCredentialNeverPrintsSecrets() {
    for credential in [SupplierCredential.digikey(clientID: "CID-1", clientSecret: "CSECRET-1"), .mouser(apiKey: "MKEY-1")] {
        var dumped = ""
        dump(credential, to: &dumped)
        let text = "\(credential) \(String(describing: credential)) \(String(reflecting: credential)) \(dumped) \(Mirror(reflecting: credential).children.map { "\($0.value)" })"
        #expect(!text.contains("CID-1") && !text.contains("CSECRET-1") && !text.contains("MKEY-1"))
        #expect(text.contains(credential.provider.rawValue))
    }
}

@Test func inMemoryStoreSavesReplacesListsAndDeletes() throws {
    let store = InMemorySupplierCredentialStore()
    #expect(try store.credential(for: .mouser) == nil && store.all().isEmpty)
    try store.save(.mouser(apiKey: "a"))
    try store.save(.mouser(apiKey: "b"))
    try store.save(.digikey(clientID: "i", clientSecret: "s"))
    #expect(try store.credential(for: .mouser) == .mouser(apiKey: "b"))
    #expect(try store.all() == [.digikey(clientID: "i", clientSecret: "s"), .mouser(apiKey: "b")])
    try store.delete(.mouser)
    try store.delete(.mouser)
    #expect(try store.all() == [.digikey(clientID: "i", clientSecret: "s")])
}

@Test func keychainStoreRoundTripWhenTheHostHasAKeychain() throws {
    let store = KeychainSupplierCredentialStore(service: "engineering.paralax.swiftium.suppliers.tests.\(UUID().uuidString)")
    do { try store.save(.mouser(apiKey: "test-key")) } catch SupplierError.keychain(let status) {
        // Missing entitlement (-34018, iOS hosts) or a locked/absent login keychain (-25308, -25291, -25294). Any other status fails.
        guard [-34018, -25308, -25291, -25294].contains(status) else { throw SupplierError.keychain(status: status) }
        try Test.cancel("Keychain unavailable in this test host (OSStatus \(status))")
    }
    defer { try? store.delete(.mouser); try? store.delete(.digikey) }
    try store.save(.mouser(apiKey: "test-key-2"))
    try store.save(.digikey(clientID: "id", clientSecret: "secret"))
    #expect(try store.credential(for: .mouser) == .mouser(apiKey: "test-key-2"))
    #expect(try store.all() == [.digikey(clientID: "id", clientSecret: "secret"), .mouser(apiKey: "test-key-2")])
    try store.delete(.mouser)
    #expect(try store.credential(for: .mouser) == nil)
}
