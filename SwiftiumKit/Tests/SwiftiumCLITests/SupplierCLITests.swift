#if os(macOS)
import Foundation
import Testing
import SwiftiumSession
import SwiftiumTestSupport

private final class SupplierCLIMarker {}
@Test func supplierSearchValidatesArgumentsAndNamesTheMissingCredentialVariables() throws {
    let cli = Bundle(for: SupplierCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
    #expect(try TestProcess.run(cli, ["supplier-search", "--provider", "farnell", "--mpn", "X"]).status == 64)
    #expect(try TestProcess.run(cli, ["supplier-search", "--provider", "mouser"]).status == 64)
    #expect(try TestProcess.run(cli, ["supplier-search", "--provider", "mouser", "--mpn", "X", "--keyword", "Y"]).status == 64)
    // The child inherits this environment; with a real key it would reach the network, which default tests never do.
    guard ProcessInfo.processInfo.environment["SWIFTIUM_MOUSER_API_KEY"] == nil else { try Test.cancel("SWIFTIUM_MOUSER_API_KEY is set") }
    // A stored Keychain credential would also reach the network.
    guard (try? KeychainSupplierCredentialStore().credential(for: .mouser)) == nil else { try Test.cancel("a Mouser credential is in the Keychain") }
    let missing = try TestProcess.run(cli, ["supplier-search", "--provider", "mouser", "--mpn", "X", "--json"])
    #expect(missing.status == 1 && missing.out.isEmpty)
    #expect(missing.err.contains("SWIFTIUM_MOUSER_API_KEY"))
}
#endif
