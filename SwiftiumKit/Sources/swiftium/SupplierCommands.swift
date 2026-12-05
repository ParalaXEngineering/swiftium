import Foundation
import SwiftiumSession

/// `supplier-search`: one DigiKey or Mouser lookup. Credentials come from the environment, then the Keychain; output is parts only.
func supplierSearch(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--provider", "--mpn", "--keyword", "--limit"], fileRequired: false)
    guard a.path == nil, let provider = a.options["--provider"].flatMap(SupplierProvider.init(rawValue:)),
          (a.options["--mpn"] == nil) != (a.options["--keyword"] == nil), let limit = Int(a.options["--limit"] ?? "10"), limit > 0 else { fail(usage) }
    let client = makeSupplierClient(supplierCredential(provider, environment: ProcessInfo.processInfo.environment))
    let parts = if let mpn = a.options["--mpn"] { try await client.part(manufacturerPartNumber: mpn).map { [$0] } ?? [] }
        else { try await client.search(keyword: a.options["--keyword"]!, limit: limit) }
    if a.json { print(try jsonLine(parts)); return }
    for p in parts {
        print([p.manufacturer, p.manufacturerPartNumber, p.lifecycle.rawValue, p.supplierPartNumber ?? "", p.description].joined(separator: "\t"))
    }
}

func supplierCredential(_ provider: SupplierProvider, environment env: [String: String]) -> SupplierCredential {
    let names = provider == .digikey ? ["SWIFTIUM_DIGIKEY_CLIENT_ID", "SWIFTIUM_DIGIKEY_CLIENT_SECRET"] : ["SWIFTIUM_MOUSER_API_KEY"]
    let values = names.compactMap { env[$0].flatMap { $0.isEmpty ? nil : $0 } }
    if values.count == names.count { return provider == .digikey ? .digikey(clientID: values[0], clientSecret: values[1]) : .mouser(apiKey: values[0]) }
    // An unsigned CLI cannot reach the data-protection keychain (errSecMissingEntitlement); treat that like no item.
    if let stored = try? KeychainSupplierCredentialStore().credential(for: provider) { return stored }
    fail("swiftium: no \(provider.rawValue) credential: set \(names.joined(separator: " and ")) or save it in Swiftium Settings > Suppliers", code: 1)
}
