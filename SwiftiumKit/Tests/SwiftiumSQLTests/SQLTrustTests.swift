import Foundation
import Security
import Testing
@testable import SwiftiumSQL

@Suite struct SQLTrustTests {
    @Test func certificatePinAndSystemTrust() throws {
        let url = Bundle.module.url(forResource: "localhost", withExtension: "der", subdirectory: "Fixtures")!
        let data = try Data(contentsOf: url)
        let certificate = try #require(SecCertificateCreateWithData(nil, data as CFData))
        var trust: SecTrust?
        #expect(SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, "localhost" as CFString), &trust) == errSecSuccess)
        let peer = try #require(trust)
        let fingerprint = SHA256Digest.hex(Array(data))
        #expect(fingerprint.count == 64)
        try TDSChannel.verify(peer, host: "localhost", trust: .certificateSHA256(fingerprint))
        let colonPin = stride(from: 0, to: fingerprint.count, by: 2).map { offset in
            let start = fingerprint.index(fingerprint.startIndex, offsetBy: offset)
            return String(fingerprint[start..<fingerprint.index(start, offsetBy: 2)])
        }.joined(separator: ":").uppercased()
        try TDSChannel.verify(peer, host: "localhost", trust: .certificateSHA256(colonPin))
        #expect(throws: SQLServerError.trustFailure(fingerprint: fingerprint)) {
            try TDSChannel.verify(peer, host: "localhost", trust: .certificateSHA256(String(repeating: "0", count: 64)))
        }
        #expect(throws: SQLServerError.trustFailure(fingerprint: fingerprint)) {
            try TDSChannel.verify(peer, host: "localhost", trust: .system)
        }
    }
}
