import Foundation
import Synchronization
import Testing
@testable import SwiftiumSession

/// Records requests and answers from a queue (status, body); no network.
final class StubSupplierTransport: SupplierTransport {
    let requests = Mutex<[URLRequest]>([])
    private let replies: Mutex<[(Int, Data)]>
    init(_ replies: [(Int, String)]) { self.replies = Mutex(replies.map { ($0.0, Data($0.1.utf8)) }) }
    init(data replies: [(Int, Data)]) { self.replies = Mutex(replies) }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.withLock { $0.append(request) }
        let (status, body) = try replies.withLock { r in
            guard !r.isEmpty else { throw SupplierError.invalidResponse("stub exhausted") }
            return r.removeFirst()
        }
        return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    var sent: [URLRequest] { requests.withLock { $0 } }
}

@Test func lifecycleNormalizesSupplierStatusText() {
    #expect(SupplierLifecycle(supplierStatus: "Active") == .active)
    #expect(SupplierLifecycle(supplierStatus: "Not For New Designs") == .nrnd)
    #expect(SupplierLifecycle(supplierStatus: "Not Recommended for New Designs") == .nrnd)
    #expect(SupplierLifecycle(supplierStatus: "Last Time Buy") == .lastTimeBuy)
    #expect(SupplierLifecycle(supplierStatus: "End of Life") == .lastTimeBuy)
    #expect(SupplierLifecycle(supplierStatus: " obsolete ") == .obsolete)
    #expect(SupplierLifecycle(supplierStatus: "Discontinued at Digi-Key") == .unknown)
    #expect(SupplierLifecycle(supplierStatus: "Inactive") == .unknown)
    #expect(SupplierLifecycle(supplierStatus: nil) == .unknown)
    #expect(SupplierLifecycle.allCases.map(\.rawValue) == ["Active", "NRND", "Last Time Buy", "Obsolete", "Unknown"])
}

@Test func redactingCoversLifecycleAndTheMarkItself() throws {
    let secrets = ["Active", "redacted"]
    let part = SupplierPart(provider: .mouser, manufacturer: "Active Co", manufacturerPartNumber: "redacted1", description: "d",
                            rawLifecycle: "Active", supplierPartNumber: "Active", productURL: "https://x/redacted")
    let out = part.redacting(secrets)
    let json = String(decoding: try JSONEncoder().encode(out), as: UTF8.self)
    for s in secrets { #expect(!"\(out)".contains(s)); #expect(!json.contains(s)) }
    #expect(out.lifecycle == .unknown)
}

@Test func supplierSendRefusesLargeBodiesAndRedactsHTTPErrors() async throws {
    let request = URLRequest(url: URL(string: "https://example.invalid/x")!)
    await #expect(throws: SupplierError.responseTooLarge(limit: 10)) {
        try await supplierSend(request, StubSupplierTransport(data: [(200, Data(count: 11))]), limit: 10)
    }
    let body = "denied for key SECRET-KEY " + String(repeating: "x", count: 500)
    await #expect(throws: SupplierError.http(status: 403)) { try await supplierSend(request, StubSupplierTransport([(403, body)])) }
    #expect(try await supplierSend(request, StubSupplierTransport([(204, "")])).isEmpty)
}

private struct LeakyError: Error, CustomStringConvertible {
    let description: String
}

private struct ThrowingTransport: SupplierTransport {
    let error: any Error
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw error }
}

@Test func supplierSendMapsEveryTransportErrorToATextFreeError() async {
    let request = URLRequest(url: URL(string: "https://example.invalid/x?apiKey=SECRET-KEY")!)
    let leaky = LeakyError(description: "failed \(request.url!.absoluteString) \(request)")
    do { _ = try await supplierSend(request, ThrowingTransport(error: leaky)); Issue.record("must throw") } catch {
        #expect(error as? SupplierError == .transport)
        #expect(!"\(error) \(String(reflecting: error)) \(error.localizedDescription)".contains("SECRET-KEY"))
    }
    await #expect(throws: SupplierError.network(code: URLError.timedOut.rawValue)) {
        try await supplierSend(request, ThrowingTransport(error: URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: request.url!.absoluteString])))
    }
}

@Test func supplierSendDropsTextFromTransportThrownSupplierErrors() async {
    let request = URLRequest(url: URL(string: "https://example.invalid/x?apiKey=SECRET-KEY")!)
    do { _ = try await supplierSend(request, ThrowingTransport(error: SupplierError.invalidResponse("bad ?apiKey=SECRET-KEY"))); Issue.record("must throw") } catch {
        #expect(error as? SupplierError == .transport)
        #expect(!"\(error)".contains("SECRET"))
    }
    await #expect(throws: SupplierError.http(status: 500)) { try await supplierSend(request, ThrowingTransport(error: SupplierError.http(status: 500))) }
}

@Test func supplierDecodeReportsOnlyTheKeyPath() {
    struct T: Decodable { var a: Int }
    #expect(throws: SupplierError.invalidResponse("missing a")) { try supplierDecode(T.self, Data("{}".utf8)) }
    #expect(throws: SupplierError.invalidResponse("not JSON")) { try supplierDecode(T.self, Data("<html>".utf8)) }
}

@Test func factoryBuildsTheProviderClient() {
    let stub = StubSupplierTransport([])
    #expect(makeSupplierClient(.digikey(clientID: "i", clientSecret: "s"), transport: stub).provider == .digikey)
    #expect(makeSupplierClient(.mouser(apiKey: "k"), transport: stub).provider == .mouser)
}

@Test func liveSupplierSearchWhenEnabled() async throws {
    let env = ProcessInfo.processInfo.environment
    guard env["SWIFTIUM_SUPPLIER_LIVE"] == "1" else { try Test.cancel("live supplier test needs SWIFTIUM_SUPPLIER_LIVE=1") }
    var ran = false
    if let id = env["SWIFTIUM_DIGIKEY_CLIENT_ID"], let secret = env["SWIFTIUM_DIGIKEY_CLIENT_SECRET"] {
        #expect(try await DigiKeyClient(clientID: id, clientSecret: secret).part(manufacturerPartNumber: "LM358DR")?.manufacturerPartNumber == "LM358DR")
        ran = true
    }
    if let key = env["SWIFTIUM_MOUSER_API_KEY"] {
        #expect(try await !MouserClient(apiKey: key).search(keyword: "LM358DR", limit: 3).isEmpty)
        ran = true
    }
    if !ran { try Test.cancel("SWIFTIUM_SUPPLIER_LIVE=1 but no supplier credential in the environment") }
}

/// A non-2xx status wins over an oversized body: a 429 with a huge body is `.http(429)`, so sync stops instead of continuing.
@Test func supplierSendReportsStatusBeforeBodySize() async {
    let big = Data(repeating: 65, count: 100)
    for status in [429, 500] {
        await #expect(throws: SupplierError.http(status: status)) {
            _ = try await supplierSend(URLRequest(url: URL(string: "https://example.invalid")!), StubSupplierTransport(data: [(status, big)]), limit: 10)
        }
    }
    await #expect(throws: SupplierError.responseTooLarge(limit: 10)) {
        _ = try await supplierSend(URLRequest(url: URL(string: "https://example.invalid")!), StubSupplierTransport(data: [(200, big)]), limit: 10)
    }
}

/// Data saved before `parameters` existed decodes with none; parameters round-trip and redaction reaches names and values.
@Test func supplierPartParametersDefaultAndRedact() throws {
    let old = #"{"provider":"mouser","manufacturer":"M","manufacturerPartNumber":"P","description":"d","lifecycle":"Active"}"#
    #expect(try JSONDecoder().decode(SupplierPart.self, from: Data(old.utf8)).parameters.isEmpty)
    let part = SupplierPart(provider: .mouser, manufacturer: "M", manufacturerPartNumber: "P", description: "d", parameters: ["K SECRET": "v SECRET"])
    #expect(try JSONDecoder().decode(SupplierPart.self, from: JSONEncoder().encode(part)) == part)
    #expect(part.redacting(["SECRET"]).parameters == ["K <redacted>": "v <redacted>"])
}

/// Data saved before the series fields existed decodes with none; a full part round-trips; the saved form has no stock or pricing key (owner, 2026-11-15).
@Test func supplierPartDecodesOldJSONWithoutNewKeys() throws {
    let old = #"{"provider":"digikey","manufacturer":"M","manufacturerPartNumber":"P","description":"d","lifecycle":"Active","parameters":{"a":"b"},"rohs":"RoHS Compliant"}"#
    let part = try JSONDecoder().decode(SupplierPart.self, from: Data(old.utf8))
    #expect(part.series == nil && part.seriesID == nil && part.baseNumber == nil && part.category == nil && part.photoURL == nil && part.manufacturerID == nil)
    #expect(part.variations.isEmpty && part.parameterIDs.isEmpty && part.parameters == ["a": "b"] && part.lifecycle == .active)
    let full = SupplierPart(provider: .digikey, manufacturer: "M", manufacturerPartNumber: "P", description: "d", manufacturerID: "18", series: "S", seriesID: "9", baseNumber: "B",
                            category: "C > D", photoURL: "https://x.invalid/p.jpg", variations: [SupplierVariation(packageType: "CT", digiKeyNumber: "1-ND")],
                            parameterIDs: ["K": SupplierParameterID(parameterID: 16, valueID: "5")])
    let json = String(decoding: try JSONEncoder().encode(full), as: UTF8.self)
    #expect(try JSONDecoder().decode(SupplierPart.self, from: Data(json.utf8)) == full)
    #expect(!json.lowercased().contains("stock") && !json.lowercased().contains("pric"))
}

@Test func newFieldsAreRedacted() throws {
    let s = "SECRET"
    let part = SupplierPart(provider: .digikey, manufacturer: "M", manufacturerPartNumber: "P", description: "", rawLifecycle: "Active", manufacturerID: "id-\(s)",
                            series: "S \(s)", seriesID: "9\(s)", baseNumber: "B\(s)", category: "C > \(s)", photoURL: "https://x.invalid/\(s).jpg",
                            variations: [SupplierVariation(packageType: "CT \(s)", digiKeyNumber: "\(s)-ND")], parameterIDs: ["K \(s)": SupplierParameterID(parameterID: 1, valueID: "v\(s)")])
    let out = part.redacting([s])
    let json = String(decoding: try JSONEncoder().encode(out), as: UTF8.self)
    #expect(!"\(out)".contains(s) && !json.contains(s) && "\(out)".contains("<redacted>"))
    #expect(out.variations == [SupplierVariation(packageType: "CT <redacted>", digiKeyNumber: "<redacted>-ND")])
    #expect(out.parameterIDs == ["K <redacted>": SupplierParameterID(parameterID: 1, valueID: "v<redacted>")])
    #expect(out.category == "C > <redacted>" && out.photoURL == "https://x.invalid/<redacted>.jpg" && out.series == "S <redacted>" && out.seriesID == "9<redacted>")
    // An untouched status text keeps a lifecycle set beside it (DigiKey's Discontinued override); a scrubbed one is read again.
    var overridden = part; overridden.lifecycle = .obsolete
    #expect(overridden.redacting([s]).lifecycle == .obsolete && overridden.redacting(["Active"]).lifecycle == .unknown)
}

/// The protocol's default `seriesPage` (a client without a series filter, the test stubs): the keyword search sifted by manufacturer tokens, first page only.
private final class KeywordOnlyClient: SupplierClient {
    let provider = SupplierProvider.mouser
    let asked = Mutex<[String]>([])
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] {
        asked.withLock { $0.append(keyword) }
        return ["Littelfuse Inc.", "LITTELFUSE, INC", "Littelfuse", "Vishay"].map { SupplierPart(provider: .mouser, manufacturer: $0, manufacturerPartNumber: "\(keyword)1", description: "") }
    }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? { nil }
    func part(supplierPartNumber: String) async throws -> SupplierPart? { nil }
}

@Test func defaultSeriesPageSearchesTheKeywordAndSiftsByManufacturer() async throws {
    let client = KeywordOnlyClient()
    let seed = SupplierPart(provider: .mouser, manufacturer: "Littelfuse Inc.", manufacturerPartNumber: "SMAJ5.0A", description: "")
    let page = try await client.seriesPage(of: seed, offset: 0, limit: 50, packageFilter: nil)
    #expect(page.parts.map(\.manufacturer) == ["Littelfuse Inc.", "LITTELFUSE, INC"] && page.total == nil && !page.seriesFiltered)
    #expect(try await client.seriesPage(of: seed, offset: 50, limit: 50, packageFilter: nil).parts.isEmpty)
    var named = seed; named.series = "SMAJ (DO-214AC)"
    _ = try await client.seriesPage(of: named, offset: 0, limit: 50, packageFilter: nil)
    var digits = seed; digits.manufacturerPartNumber = "1N4148W-7-F"
    _ = try await client.seriesPage(of: digits, offset: 0, limit: 50, packageFilter: nil)
    #expect(client.asked.withLock { $0 } == ["SMAJ", "SMAJ (DO-214AC)", "1N4148W-7-F"])
    #expect(SupplierPart.sameManufacturer("Texas Instruments", "texas-instruments") && !SupplierPart.sameManufacturer("Littelfuse", "Littelfuse Inc.") && !SupplierPart.sameManufacturer("", ""))
}

/// The supplier part number is asked first (one request when found); a missing or empty number falls back to the MPN, for both providers.
@Test func supplierPartNumberLookupFallsBackToMPN() async throws {
    let token = #"{"access_token":"T","expires_in":599}"#
    let details = #"{"Product":{"ManufacturerProductNumber":"LM358DR","Manufacturer":{"Name":"TI"},"ProductVariations":[{"DigiKeyProductNumber":"296-1-ND","PackageType":{"Name":"Cut Tape (CT)"}},{"DigiKeyProductNumber":"296-2-ND","PackageType":{"Name":"Tape & Reel (TR)"}}]}}"#
    let keyword = #"{"ExactMatches":[{"ManufacturerProductNumber":"LM358DR","ProductVariations":[{"DigiKeyProductNumber":"296-1-ND"}]}]}"#
    let digi = StubSupplierTransport([(200, token), (200, details), (404, "{}"), (200, keyword), (200, keyword)])
    let digiKey = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: digi)
    // A Tape and Reel number stays itself (not the Cut Tape default).
    #expect(try await digiKey.part(supplierPartNumber: " 296-2-nd ", manufacturerPartNumber: "LM358DR")?.supplierPartNumber == "296-2-ND")
    #expect(digi.sent.map { $0.url!.path } == ["/v1/oauth2/token", "/products/v4/search/296-2-nd/productdetails"])
    #expect(try await digiKey.part(supplierPartNumber: "GONE-ND", manufacturerPartNumber: "LM358DR")?.supplierPartNumber == "296-1-ND")
    #expect(try await digiKey.part(supplierPartNumber: "", manufacturerPartNumber: "LM358DR")?.manufacturerPartNumber == "LM358DR")
    #expect(digi.sent.dropFirst(2).map { $0.url!.path } == ["/products/v4/search/GONE-ND/productdetails", "/products/v4/search/keyword", "/products/v4/search/keyword"])

    let parts = #"{"Errors":[],"SearchResults":{"Parts":[{"ManufacturerPartNumber":"LM358DR","MouserPartNumber":"595-B"}]}}"#
    let none = #"{"Errors":[],"SearchResults":{"Parts":[]}}"#
    let mouser = StubSupplierTransport([(200, parts), (200, none), (200, parts), (200, parts)])
    let client = MouserClient(apiKey: "K", transport: mouser, pacer: .none)
    #expect(try await client.part(supplierPartNumber: "595-b", manufacturerPartNumber: "LM358DR")?.supplierPartNumber == "595-B")
    #expect(mouser.sent.count == 1)
    #expect(try await client.part(supplierPartNumber: "595-X", manufacturerPartNumber: "lm358dr")?.supplierPartNumber == "595-B")
    #expect(try await client.part(supplierPartNumber: "  ", manufacturerPartNumber: "LM358DR") != nil)
    let asked = try mouser.sent.map { try #require(JSONSerialization.jsonObject(with: $0.httpBody ?? Data()) as? [String: [String: String]])["SearchByPartRequest"]?["mouserPartNumber"] }
    #expect(asked == ["595-b", "595-X", "lm358dr", "LM358DR"])
}
