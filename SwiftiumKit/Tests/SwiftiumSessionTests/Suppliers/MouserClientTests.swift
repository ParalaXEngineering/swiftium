import Foundation
import Synchronization
import Testing
@testable import SwiftiumSession

private let partsBody = #"""
{"Errors":[],"SearchResults":{"NumberOfResult":2,"Parts":[
 {"Manufacturer":"Texas Instruments","ManufacturerPartNumber":"LM358DRG4","Description":"Op Amps Dual","DataSheetUrl":"","ProductDetailUrl":"https://example.invalid/a","MouserPartNumber":"595-A","LifecycleStatus":null},
 {"Manufacturer":"Texas Instruments","ManufacturerPartNumber":"LM358DR","Description":"Op Amps Dual GP","DataSheetUrl":"https://example.invalid/ds.pdf","ProductDetailUrl":"https://example.invalid/b","MouserPartNumber":"595-B","LifecycleStatus":"Not Recommended for New Designs"}]}}
"""#

@Test func mouserKeywordSearchBuildsDocumentedRequest() async throws {
    let stub = StubSupplierTransport([(200, partsBody)])
    let parts = try await MouserClient(apiKey: "KEY-123", transport: stub, pacer: .none).search(keyword: "LM358", limit: 0)
    #expect(parts.count == 2 && parts[0].datasheetURL == nil && parts[0].lifecycle == .unknown && parts[0].rawLifecycle == nil)
    #expect(parts[1] == SupplierPart(provider: .mouser, manufacturer: "Texas Instruments", manufacturerPartNumber: "LM358DR", description: "Op Amps Dual GP",
                                     datasheetURL: "https://example.invalid/ds.pdf", rawLifecycle: "Not Recommended for New Designs",
                                     supplierPartNumber: "595-B", productURL: "https://example.invalid/b"))
    let r = try #require(stub.sent.first)
    #expect(r.url?.absoluteString == "https://api.mouser.com/api/v1/search/keyword?apiKey=KEY-123" && r.httpMethod == "POST")
    #expect(r.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let body = try JSONSerialization.jsonObject(with: r.httpBody ?? Data()) as? [String: [String: Any]]
    #expect(body?["SearchByKeywordRequest"]?["keyword"] as? String == "LM358" && body?["SearchByKeywordRequest"]?["records"] as? Int == 1
            && body?["SearchByKeywordRequest"]?["startingRecord"] as? Int == 0)
}

@Test func mouserPartSearchIsExactAndPicksTheMatchingMPN() async throws {
    let stub = StubSupplierTransport([(200, partsBody), (200, #"{"Errors":[],"SearchResults":{"NumberOfResult":0,"Parts":[]}}"#)])
    let client = MouserClient(apiKey: "KEY-123", transport: stub, pacer: .none)
    #expect(try await client.part(manufacturerPartNumber: "lm358dr")?.supplierPartNumber == "595-B")
    #expect(try await client.part(manufacturerPartNumber: "NONE") == nil)
    let r = stub.sent[0]
    #expect(r.url?.absoluteString == "https://api.mouser.com/api/v1/search/partnumber?apiKey=KEY-123")
    let body = try JSONSerialization.jsonObject(with: r.httpBody ?? Data()) as? [String: [String: String]]
    #expect(body?["SearchByPartRequest"] == ["mouserPartNumber": "lm358dr", "partSearchOptions": "Exact"])
    await #expect(throws: SupplierError.invalidRequest("part number must be one non-empty number")) { try await client.part(manufacturerPartNumber: "A|B") }
}

@Test func mouserErrorsNeverCarryTheKey() async throws {
    for reply in [(401, "invalid apiKey KEY-123 for https://api.mouser.com/api/v1/search/keyword?apiKey=KEY-123"),
                  (200, #"{"Errors":[{"Id":0,"Code":"Invalid","Message":"Invalid unique identifier KEY-123"}],"SearchResults":null}"#)] {
        do { _ = try await MouserClient(apiKey: "KEY-123", transport: StubSupplierTransport([reply]), pacer: .none).search(keyword: "x", limit: 1); Issue.record("must throw") } catch {
            let text = "\(error) \(String(reflecting: error)) \(error.localizedDescription)"
            #expect(!text.contains("KEY-123"), "\(reply.0)")
        }
    }
}

@Test func mouserClientDescriptionAndMirrorHideTheKey() {
    let client = MouserClient(apiKey: "KEY-123", transport: StubSupplierTransport([]), pacer: .none)
    var dumped = ""
    dump(client, to: &dumped)
    let text = "\(client) \(String(reflecting: client)) \(dumped) \(Mirror(reflecting: client).children.map { "\($0.value)" })"
    #expect(!text.contains("KEY-123"))
}

@Test func mouserRedactsAnEchoedKeyInParts() async throws {
    let body = #"{"Errors":[],"SearchResults":{"Parts":[{"Manufacturer":"M KEY-123","ManufacturerPartNumber":"P","Description":"d KEY-123","ProductDetailUrl":"https://x.invalid/?apiKey=KEY-123"}]}}"#
    let parts = try await MouserClient(apiKey: "KEY-123", transport: StubSupplierTransport([(200, body)]), pacer: .none).search(keyword: "x", limit: 1)
    #expect(!"\(parts)".contains("KEY-123") && parts[0].description == "d <redacted>")
}

@Test func mouserExactMPNContainingTheKeyStillMatchesAndIsRedacted() async throws {
    let body = #"{"Errors":[],"SearchResults":{"Parts":[{"Manufacturer":"M","ManufacturerPartNumber":"PN-KEY-123","Description":"d","MouserPartNumber":"KEY-123"}]}}"#
    let part = try await MouserClient(apiKey: "KEY-123", transport: StubSupplierTransport([(200, body)]), pacer: .none).part(manufacturerPartNumber: "pn-key-123")
    #expect(part?.manufacturerPartNumber == "PN-<redacted>" && part?.supplierPartNumber == "<redacted>")
}

/// Two clients sharing one pacer start their requests 2 s apart (the first at once); a fresh pacer does not wait.
@Test func mouserRequestsShareOnePacerAcrossClients() async throws {
    final class Clock: @unchecked Sendable { var offset = Duration.zero; let base = ContinuousClock.now }
    let clock = Clock(), slept = Mutex<[Duration]>([])
    let pacer = RequestPacer(interval: .seconds(2), now: { clock.base + clock.offset },
                             sleep: { d in slept.withLock { $0.append(d) }; clock.offset += d })
    let empty = #"{"Errors":[],"SearchResults":{"NumberOfResult":0,"Parts":[]}}"#
    for _ in 0..<3 {
        _ = try await MouserClient(apiKey: "K", transport: StubSupplierTransport([(200, empty)]), pacer: pacer).part(manufacturerPartNumber: "A")
    }
    #expect(slept.withLock { $0 } == [.seconds(2), .seconds(2)])
}

/// No series filter at Mouser: the keyword search of the series name paged by `startingRecord`, sifted by manufacturer tokens; no total, package filter ignored.
@Test func mouserSeriesPageFiltersManufacturer() async throws {
    let body = #"""
    {"Errors":[],"SearchResults":{"NumberOfResult":3,"Parts":[
     {"Manufacturer":"Littelfuse","ManufacturerPartNumber":"SMAJ5.0A","MouserPartNumber":"576-SMAJ5.0A"},
     {"Manufacturer":"Vishay Semiconductors","ManufacturerPartNumber":"SMAJ5.0A-E3/61","MouserPartNumber":"625-SMAJ5.0A-E3"},
     {"Manufacturer":"LITTELFUSE","ManufacturerPartNumber":"SMAJ6.0A","MouserPartNumber":"576-SMAJ6.0A"}]}}
    """#
    let stub = StubSupplierTransport([(200, body)])
    let seed = SupplierPart(provider: .mouser, manufacturer: "Littelfuse", manufacturerPartNumber: "SMAJ5.0A", description: "", series: "SMAJ")
    let page = try await MouserClient(apiKey: "KEY-123", transport: stub, pacer: .none)
        .seriesPage(of: seed, offset: 100, limit: 500, packageFilter: SupplierParameterID(parameterID: 16, valueID: "5"))
    #expect(page.parts.map(\.manufacturerPartNumber) == ["SMAJ5.0A", "SMAJ6.0A"] && page.total == nil && !page.seriesFiltered)
    let sent = try JSONSerialization.jsonObject(with: stub.sent[0].httpBody ?? Data()) as? [String: [String: Any]]
    #expect(sent?["SearchByKeywordRequest"]?["keyword"] as? String == "SMAJ" && sent?["SearchByKeywordRequest"]?["records"] as? Int == 50
            && sent?["SearchByKeywordRequest"]?["startingRecord"] as? Int == 100)
}

/// Mouser ProductAttributes (AttributeName, AttributeValue, AttributeCost): a repeated name joins in response order, a part with none or a
/// malformed entry still decodes. Hand-written like the other bodies here (no recorded response carries attributes).
@Test func mouserDecodesProductAttributes() async throws {
    let body = #"""
    {"Errors":[],"SearchResults":{"Parts":[
     {"ManufacturerPartNumber":"A","ProductAttributes":[{"AttributeName":"Tolerance","AttributeValue":"1%","AttributeCost":"0"},{"AttributeName":"Packaging","AttributeValue":"Reel"},
       {"AttributeName":"Packaging","AttributeValue":"Cut Tape"},{"AttributeName":7,"AttributeValue":"x"},{"AttributeValue":"orphan"},{"AttributeName":"Blank","AttributeValue":""},"junk"]},
     {"ManufacturerPartNumber":"B"},{"ManufacturerPartNumber":"C","ProductAttributes":"bad"}]}}
    """#
    let parts = try await MouserClient(apiKey: "K", transport: StubSupplierTransport([(200, body)]), pacer: .none).search(keyword: "x", limit: 3)
    #expect(parts[0].parameters == ["Tolerance": "1%", "Packaging": "Reel, Cut Tape"])
    #expect(parts[1].parameters.isEmpty && parts[2].parameters.isEmpty && parts.map(\.manufacturerPartNumber) == ["A", "B", "C"])
}
