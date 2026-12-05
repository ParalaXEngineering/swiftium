import Foundation
import Synchronization
import Testing
@testable import SwiftiumSession

private let token = #"{"access_token":"TOKEN-1","expires_in":599,"token_type":"Bearer"}"#
private let keywordBody = #"""
{"Products":[{"ManufacturerProductNumber":"LM358DRX","Manufacturer":{"Id":1,"Name":"Texas Instruments"},
  "Description":{"ProductDescription":"IC OPAMP","DetailedDescription":"General Purpose Amplifier"},
  "DatasheetUrl":"https://example.invalid/ds.pdf","ProductUrl":"https://example.invalid/p","ProductStatus":{"Id":0,"Status":"Active"},
  "ProductVariations":[{"DigiKeyProductNumber":"296-1-ND"}]}],
 "ExactMatches":[{"ManufacturerProductNumber":"LM358DR","Manufacturer":{"Name":"Texas Instruments"},"Description":{"ProductDescription":"IC OPAMP GP"},
  "ProductStatus":{"Status":"Obsolete"},"ProductVariations":[{"DigiKeyProductNumber":"296-2-ND"}]}],
 "ProductsCount":2}
"""#

@Test func digiKeyFetchesTokenThenSearchesWithDocumentedRequest() async throws {
    let stub = StubSupplierTransport([(200, token), (200, keywordBody)])
    let client = DigiKeyClient(clientID: "ID+1&x", clientSecret: "S=ECRET", transport: stub)
    let parts = try await client.search(keyword: "LM358", limit: 500)
    #expect(parts.map(\.manufacturerPartNumber) == ["LM358DR", "LM358DRX"])
    #expect(parts.last == SupplierPart(provider: .digikey, manufacturer: "Texas Instruments", manufacturerPartNumber: "LM358DRX", description: "IC OPAMP",
                                        datasheetURL: "https://example.invalid/ds.pdf", rawLifecycle: "Active", supplierPartNumber: "296-1-ND", productURL: "https://example.invalid/p",
                                        manufacturerID: "1", variations: [SupplierVariation(packageType: nil, digiKeyNumber: "296-1-ND")]))
    let (auth, search) = (stub.sent[0], stub.sent[1])
    #expect(auth.url?.absoluteString == "https://api.digikey.com/v1/oauth2/token" && auth.httpMethod == "POST")
    #expect(auth.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
    #expect(String(decoding: auth.httpBody ?? Data(), as: UTF8.self) == "client_id=ID%2B1%26x&client_secret=S%3DECRET&grant_type=client_credentials")
    #expect(search.url?.absoluteString == "https://api.digikey.com/products/v4/search/keyword" && search.httpMethod == "POST")
    #expect(search.value(forHTTPHeaderField: "X-DIGIKEY-Client-Id") == "ID+1&x")
    #expect(search.value(forHTTPHeaderField: "Authorization") == "Bearer TOKEN-1")
    let body = try JSONSerialization.jsonObject(with: search.httpBody ?? Data()) as? [String: Any]
    #expect(body?["Keywords"] as? String == "LM358" && body?["Limit"] as? Int == 50 && body?["Offset"] as? Int == 0)
}

@Test func digiKeyPartPrefersExactMatchAndReturnsNilWhenNone() async throws {
    let stub = StubSupplierTransport([(200, token), (200, keywordBody), (200, #"{"Products":[],"ExactMatches":[]}"#)])
    let client = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: stub)
    let part = try await client.part(manufacturerPartNumber: "lm358dr")
    #expect(part?.manufacturerPartNumber == "LM358DR" && part?.lifecycle == .obsolete && part?.rawLifecycle == "Obsolete" && part?.datasheetURL == nil)
    #expect(try await client.part(manufacturerPartNumber: "NOPE") == nil)
    #expect(stub.sent.count == 3, "the token is cached across calls")
}

@Test func digiKeyRefetchesTokenOnExpiryAndOn401() async throws {
    let clock = Mutex(Date(timeIntervalSince1970: 0))
    let stub = StubSupplierTransport([(200, token), (200, "{}"), (200, token), (200, "{}"), (401, "expired"), (200, token), (200, "{}")])
    let client = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: stub, now: { clock.withLock { $0 } })
    _ = try await client.search(keyword: "a", limit: 1)
    clock.withLock { $0 += 600 }
    _ = try await client.search(keyword: "a", limit: 1)
    _ = try await client.search(keyword: "a", limit: 1)
    let paths = stub.sent.map { $0.url!.path }
    #expect(paths == ["/v1/oauth2/token", "/products/v4/search/keyword", "/v1/oauth2/token", "/products/v4/search/keyword",
                      "/products/v4/search/keyword", "/v1/oauth2/token", "/products/v4/search/keyword"])
}

@Test func digiKeyProductDetailsEscapesThePathAndMaps404ToNil() async throws {
    let stub = StubSupplierTransport([(200, token), (200, #"{"Product":{"ManufacturerProductNumber":"A/B#1","Manufacturer":{"Name":"M"}}}"#), (404, "not found")])
    let client = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: stub)
    #expect(try await client.productDetails(productNumber: "A/B#1")?.manufacturer == "M")
    #expect(stub.sent[1].url?.absoluteString == "https://api.digikey.com/products/v4/search/A%2FB%231/productdetails" && stub.sent[1].httpMethod == "GET")
    #expect(try await client.productDetails(productNumber: "missing") == nil)
}

@Test func digiKeyErrorsNeverCarryCredentialsOrToken() async throws {
    let stub = StubSupplierTransport([(400, "bad client_id=MYID secret=MYSECRET")])
    let client = DigiKeyClient(clientID: "MYID", clientSecret: "MYSECRET", transport: stub)
    do { _ = try await client.search(keyword: "x", limit: 1); Issue.record("must throw") } catch {
        let text = "\(error) \(String(reflecting: error))"
        #expect(!text.contains("MYID") && !text.contains("MYSECRET"))
    }
    let tokenLeak = StubSupplierTransport([(200, token), (500, "token TOKEN-1 rejected")])
    do { _ = try await DigiKeyClient(clientID: "i", clientSecret: "s", transport: tokenLeak).search(keyword: "x", limit: 1); Issue.record("must throw") } catch {
        #expect(!"\(error)".contains("TOKEN-1"))
    }
}

@Test func digiKeyClientDescriptionAndMirrorHideSecretsAfterTokenFetch() async throws {
    let client = DigiKeyClient(clientID: "MYID", clientSecret: "MYSECRET", transport: StubSupplierTransport([(200, token), (200, "{}")]))
    _ = try await client.search(keyword: "x", limit: 1)
    var dumped = ""
    dump(client, to: &dumped)
    let text = "\(client) \(String(reflecting: client)) \(dumped) \(Mirror(reflecting: client).children.map { "\($0.value)" })"
    #expect(!text.contains("MYID") && !text.contains("MYSECRET") && !text.contains("TOKEN-1"))
}

@Test func digiKeySearchCombinesExactMatchesFirstDeduplicatesAndLimitsAfter() async throws {
    let body = #"""
    {"Products":[{"ManufacturerProductNumber":"B","Manufacturer":{"Name":"M"},"ProductVariations":[{"DigiKeyProductNumber":"2-ND"}]},
                 {"ManufacturerProductNumber":"A","Manufacturer":{"Name":"M"},"ProductVariations":[{"DigiKeyProductNumber":"1-ND"}]},
                 {"ManufacturerProductNumber":"C","Manufacturer":{"Name":"M"}}],
     "ExactMatches":[{"ManufacturerProductNumber":"A","Manufacturer":{"Name":"M"},"ProductVariations":[{"DigiKeyProductNumber":"1-ND"}]}]}
    """#
    let client = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: StubSupplierTransport([(200, token), (200, body)]))
    #expect(try await client.search(keyword: "A", limit: 3).map(\.manufacturerPartNumber) == ["A", "B", "C"])
    let limited = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: StubSupplierTransport([(200, token), (200, body)]))
    #expect(try await limited.search(keyword: "A", limit: 2).map(\.manufacturerPartNumber) == ["A", "B"])
}

@Test func digiKeyRedactsEchoedSecretsInParts() async throws {
    let body = #"""
    {"Products":[{"ManufacturerProductNumber":"P","Manufacturer":{"Name":"ID-9"},"Description":{"ProductDescription":"S-ECRET TOKEN-1"},"ProductUrl":"https://x.invalid/?c=S-ECRET",
      "Series":{"Id":1,"Name":"S-ECRET"},"BaseProductNumber":{"Name":"ID-9"},"PhotoUrl":"https://x.invalid/TOKEN-1.jpg","Category":{"Name":"C ID-9"},
      "ProductVariations":[{"DigiKeyProductNumber":"S-ECRET-ND","PackageType":{"Name":"TOKEN-1"}}],"Parameters":[{"ParameterId":1,"ParameterText":"K ID-9","ValueId":"S-ECRET","ValueText":"v"}]}]}
    """#
    let client = DigiKeyClient(clientID: "ID-9", clientSecret: "S-ECRET", transport: StubSupplierTransport([(200, token), (200, body)]))
    let parts = try await client.search(keyword: "P", limit: 5)
    let text = "\(parts)" + String(decoding: try JSONEncoder().encode(parts), as: UTF8.self)
    #expect(!text.contains("ID-9") && !text.contains("S-ECRET") && !text.contains("TOKEN-1") && text.contains("<redacted>"))
}

/// Hand-written v4 Product shape from the OpenAPI file: `Series {Id, Name}`, `BaseProductNumber` = `BaseProduct {Id, Name}`, `CategoryNode` tree,
/// `ParameterValue` ids (`ParameterId` integer, `ValueId` string), `Manufacturer.Id`, `PhotoUrl`, variations.
@Test func digiKeyProductReadsSeriesCategoryBaseNumberAndVariations() async throws {
    let body = #"""
    {"Products":[{"ManufacturerProductNumber":"GRM188R71C104KA01D","Manufacturer":{"Id":490,"Name":"Murata Electronics"},
      "Description":{"ProductDescription":"CAP CER 0.1UF 16V X7R 0603"},"PhotoUrl":"//mm.digikey.com/p.jpg","BaseProductNumber":{"Id":12,"Name":"GRM188R71C104KA01"},
      "Series":{"Id":77,"Name":"GRM"},
      "Category":{"CategoryId":3,"ParentId":0,"Name":"Capacitors","ProductCount":9,"ChildCategories":[{"CategoryId":60,"ParentId":3,"Name":"Ceramic Capacitors","ChildCategories":[]}]},
      "ProductVariations":[{"DigiKeyProductNumber":"490-1532-1-ND","PackageType":{"Id":2,"Name":"Cut Tape (CT)"}},
                           {"DigiKeyProductNumber":"490-1532-2-ND","PackageType":{"Id":1,"Name":"Tape & Reel (TR)"}},{"PackageType":{"Id":3,"Name":"Digi-Reel"}}],
      "Parameters":[{"ParameterId":16,"ParameterText":"Package / Case","ParameterType":"String","ValueId":"5","ValueText":"0603 (1608 Metric)"},
        {"ParameterId":2049,"ParameterText":"Capacitance","ValueId":"u0.1","ValueText":"0.1 uF"},{"ParameterText":"No Ids","ValueText":"x"},
        {"ParameterId":"bad","ParameterText":"Odd Id","ValueId":7,"ValueText":"y"}]},
     {"ManufacturerProductNumber":"B","Manufacturer":{"Name":"M"},"Series":{"Id":0,"Name":"-"},"Category":"oops"}]}
    """#
    let parts = try await DigiKeyClient(clientID: "id", clientSecret: "secret", transport: StubSupplierTransport([(200, token), (200, body)])).search(keyword: "x", limit: 5)
    let murata = try #require(parts.first)
    #expect(murata.manufacturerID == "490" && murata.series == "GRM" && murata.seriesID == "77" && murata.baseNumber == "GRM188R71C104KA01")
    #expect(murata.category == "Capacitors > Ceramic Capacitors" && murata.photoURL == "https://mm.digikey.com/p.jpg")
    #expect(murata.variations == [SupplierVariation(packageType: "Cut Tape (CT)", digiKeyNumber: "490-1532-1-ND"), SupplierVariation(packageType: "Tape & Reel (TR)", digiKeyNumber: "490-1532-2-ND")])
    #expect(murata.parameterIDs == ["Package / Case": SupplierParameterID(parameterID: 16, valueID: "5"), "Capacitance": SupplierParameterID(parameterID: 2049, valueID: "u0.1")])
    #expect(murata.parameters == ["Package / Case": "0603 (1608 Metric)", "Capacitance": "0.1 uF", "No Ids": "x", "Odd Id": "y"])
    #expect(try JSONDecoder().decode(SupplierPart.self, from: JSONEncoder().encode(murata)) == murata)
    let other = try #require(parts.last)
    #expect(parts.count == 2 && other.series == nil && other.seriesID == nil && other.category == nil && other.manufacturerID == nil && other.variations.isEmpty)
}

@Test func digiKeyDiscontinuedOverridesActiveStatus() async throws {
    let body = #"""
    {"Products":[{"ManufacturerProductNumber":"A","ProductStatus":{"Id":0,"Status":"Active"},"Discontinued":true,"EndOfLife":true},
                 {"ManufacturerProductNumber":"B","ProductStatus":{"Status":"Active"},"Discontinued":false,"EndOfLife":true},
                 {"ManufacturerProductNumber":"C","ProductStatus":{"Status":"Obsolete"},"EndOfLife":true},
                 {"ManufacturerProductNumber":"D","ProductStatus":{"Status":"Active"},"Discontinued":false,"EndOfLife":false},
                 {"ManufacturerProductNumber":"E","ProductStatus":{"Status":"Active"}}]}
    """#
    let parts = try await DigiKeyClient(clientID: "id", clientSecret: "secret", transport: StubSupplierTransport([(200, token), (200, body)])).search(keyword: "x", limit: 5)
    #expect(parts.map(\.lifecycle) == [.obsolete, .lastTimeBuy, .obsolete, .active, .active])
    #expect(parts.map(\.rawLifecycle) == ["Active", "Active", "Obsolete", "Active", "Active"])
    // The override survives the client's redaction (above) and a save.
    #expect(try JSONDecoder().decode(SupplierPart.self, from: JSONEncoder().encode(parts[0])).lifecycle == .obsolete)
}

/// A KeywordSearch answer with facets (`FilterOptions.Manufacturers` as `BaseFilterV4`); the stub ignores the filters it is sent.
private let seriesPageBody = #"""
{"Products":[{"ManufacturerProductNumber":"SMAJ5.0A","Manufacturer":{"Id":18,"Name":"Littelfuse Inc."},"Series":{"Id":9,"Name":"SMAJ"},"ProductVariations":[{"DigiKeyProductNumber":"SMAJ5.0ALFCT-ND"}]},
             {"ManufacturerProductNumber":"SMAJ6.0A","Manufacturer":{"Id":18,"Name":"Littelfuse Inc."},"Series":{"Id":9,"Name":"SMAJ"}},
             {"ManufacturerProductNumber":"SMAJ5.0A-E3/61","Manufacturer":{"Id":31,"Name":"Vishay General Semiconductor"},"Series":{"Id":9,"Name":"SMAJ"}},
             {"ManufacturerProductNumber":"PESD5V0S1BA","Manufacturer":{"Id":1727,"Name":"Nexperia USA Inc."}}],
 "ProductsCount":57,
 "FilterOptions":{"Manufacturers":[{"Id":18,"Value":"Littelfuse Inc.","ProductCount":40},{"Id":31,"Value":"Vishay General Semiconductor","ProductCount":17}],
                  "Series":[{"Id":9,"Value":"SMAJ","ProductCount":57}]}}
"""#

private func sentBody(_ request: URLRequest) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
}

@Test func digiKeySeriesPageSendsSeriesAndManufacturerFilters() async throws {
    let stub = StubSupplierTransport([(200, token), (200, seriesPageBody)])
    let client = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: stub)
    let seed = SupplierPart(provider: .digikey, manufacturer: "Littelfuse Inc.", manufacturerPartNumber: "SMAJ5.0A", description: "", manufacturerID: "18", series: "SMAJ", seriesID: "9")
    let page = try await client.seriesPage(of: seed, offset: 50, limit: 500, packageFilter: SupplierParameterID(parameterID: 16, valueID: "5"))
    // Server-filtered: the page is not sifted again by name (the stub's Vishay and Nexperia rows stay), the count is the series'.
    #expect(page.total == 57 && page.seriesFiltered && page.parts.map(\.manufacturerPartNumber) == ["SMAJ5.0A", "SMAJ6.0A", "SMAJ5.0A-E3/61", "PESD5V0S1BA"])
    #expect(page.parts[0].supplierPartNumber == "SMAJ5.0ALFCT-ND" && page.parts[0].seriesID == "9")
    #expect(stub.sent.count == 2, "the seed's manufacturer id needs no facet lookup")
    let body = try sentBody(stub.sent[1])
    #expect(body["Keywords"] as? String == "SMAJ" && body["Limit"] as? Int == 50 && body["Offset"] as? Int == 50)
    let filters = try #require(body["FilterOptionsRequest"] as? [String: Any])
    #expect(filters["SeriesFilter"] as? [[String: String]] == [["Id": "9"]])
    #expect(filters["ManufacturerFilter"] as? [[String: String]] == [["Id": "18"]])
    let parametric = try #require((filters["ParameterFilterRequest"] as? [String: Any])?["ParameterFilters"] as? [[String: Any]])
    #expect(parametric.count == 1 && parametric[0]["ParameterId"] as? Int == 16 && parametric[0]["FilterValues"] as? [[String: String]] == [["Id": "5"]])
    #expect(Set(filters.keys) == ["SeriesFilter", "ManufacturerFilter", "ParameterFilterRequest"] && Set(body.keys) == ["Keywords", "Limit", "Offset", "FilterOptionsRequest"])
}

@Test func digiKeySeriesPageFallsBackToKeywordWithoutSeries() async throws {
    // No series id and no manufacturer id: the keyword is the MPN's letters, the facets give the manufacturer id and the page is asked again, filtered.
    let stub = StubSupplierTransport([(200, token), (200, seriesPageBody), (200, seriesPageBody)])
    let client = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: stub)
    let seed = SupplierPart(provider: .digikey, manufacturer: "LITTELFUSE, INC", manufacturerPartNumber: "SMAJ5.0A", description: "")
    let page = try await client.seriesPage(of: seed, offset: 0, limit: 50, packageFilter: nil)
    #expect(page.total == 57 && !page.seriesFiltered && page.parts.count == 4 && stub.sent.count == 3)
    let first = try sentBody(stub.sent[1]), second = try sentBody(stub.sent[2])
    #expect(first["Keywords"] as? String == "SMAJ" && first["Offset"] as? Int == 0 && first["Limit"] as? Int == 50)
    #expect((first["FilterOptionsRequest"] as? [String: Any])?.isEmpty == true)
    let filters = try #require(second["FilterOptionsRequest"] as? [String: Any])
    #expect(filters["ManufacturerFilter"] as? [[String: String]] == [["Id": "18"]] && filters["SeriesFilter"] == nil && filters["ParameterFilterRequest"] == nil)
    // A series name without an id is the keyword; a manufacturer in no facet sifts the page by name, one request, no total.
    let other = StubSupplierTransport([(200, token), (200, seriesPageBody)])
    let named = SupplierPart(provider: .digikey, manufacturer: "Nexperia USA Inc.", manufacturerPartNumber: "PESD5V0S1BA", description: "", series: "PESD5V0S1 (SOD-323)")
    let sifted = try await DigiKeyClient(clientID: "id", clientSecret: "secret", transport: other).seriesPage(of: named, offset: 0, limit: 50, packageFilter: nil)
    #expect(sifted.parts.map(\.manufacturerPartNumber) == ["PESD5V0S1BA"] && sifted.total == nil && !sifted.seriesFiltered && other.sent.count == 2)
    #expect(try sentBody(other.sent[1])["Keywords"] as? String == "PESD5V0S1 (SOD-323)")
}

private func echoBody(_ secrets: String, number: String) -> String {
    """
    {"Products":[{"ManufacturerProductNumber":"MPN \(secrets)","Manufacturer":{"Name":"M \(secrets)"},
      "Description":{"ProductDescription":"D \(secrets)"},"DatasheetUrl":"https://x.invalid/\(secrets)","ProductUrl":"https://x.invalid/p?\(secrets)",
      "ProductStatus":{"Status":"S \(secrets)"},"ProductVariations":[{"DigiKeyProductNumber":"\(number) \(secrets)"}]}]}
    """
}

@Test func digiKeyRedactsEveryTokenEverHeldFromPartsJSONAndErrors() async throws {
    let clock = Mutex(Date(timeIntervalSince1970: 0))
    func tok(_ n: Int) -> String { #"{"access_token":"TOKEN-\#(n)","expires_in":599}"# }
    let all = "TOKEN-1 TOKEN-2 TOKEN-3 CID-77 CSEC-88"
    let stub = StubSupplierTransport([(200, tok(1)), (401, "expired"), (200, tok(2)), (200, echoBody("TOKEN-1 TOKEN-2 CID-77 CSEC-88", number: "A")),
                                      (200, tok(3)), (200, echoBody(all, number: "B")),
                                      (401, "x"), (200, tok(4)), (500, "TOKEN-1 TOKEN-2 TOKEN-3 TOKEN-4")])
    let client = DigiKeyClient(clientID: "CID-77", clientSecret: "CSEC-88", transport: stub, now: { clock.withLock { $0 } })
    var parts = try await client.search(keyword: "x", limit: 5)  // 401 refetch: TOKEN-1 is no longer cached
    clock.withLock { $0 += 600 }
    parts += try await client.search(keyword: "y", limit: 5)  // expiry refetch
    #expect(parts.count == 2)
    let text = "\(parts)" + String(decoding: try JSONEncoder().encode(parts), as: UTF8.self)
    for secret in ["TOKEN-1", "TOKEN-2", "TOKEN-3", "CID-77", "CSEC-88"] { #expect(!text.contains(secret), "\(secret) leaked") }
    do { _ = try await client.search(keyword: "z", limit: 1); Issue.record("must throw") } catch {
        let t = "\(error) \(String(reflecting: error))"
        for secret in ["TOKEN-1", "TOKEN-2", "TOKEN-3", "TOKEN-4", "CID-77", "CSEC-88"] { #expect(!t.contains(secret)) }
    }
}

/// DigiKey v4 Parameters (ParameterText, ValueText): same rules as Mouser. Hand-written like the other bodies here (no recorded response carries parameters).
@Test func digiKeyDecodesParameters() async throws {
    let body = #"""
    {"Products":[{"ManufacturerProductNumber":"A","Parameters":[{"ParameterId":1,"ParameterText":"Tolerance","ValueText":"1%"},{"ParameterText":"Series","ValueText":"RC"},
       {"ParameterText":"Series","ValueText":"AF"},{"ParameterText":3,"ValueText":"x"},{"ValueText":"orphan"},"junk"]},
     {"ManufacturerProductNumber":"B"},{"ManufacturerProductNumber":"C","Parameters":{"a":1}}]}
    """#
    let parts = try await DigiKeyClient(clientID: "ID-9", clientSecret: "SECRET-9", transport: StubSupplierTransport([(200, token), (200, body)])).search(keyword: "x", limit: 3)
    let byMPN = Dictionary(uniqueKeysWithValues: parts.map { ($0.manufacturerPartNumber, $0.parameters) })
    #expect(byMPN["A"] == ["Tolerance": "1%", "Series": "RC, AF"] && byMPN["B"] == [:] && byMPN["C"] == [:] && parts.count == 3)
}

/// Real v4 KeywordSearch shape of an obsolete MAX3221 (hand-written): datasheet, lifecycle and every parameter must reach the part.
@Test func digiKeyKeepsDatasheetLifecycleAndParametersOfAnObsoleteChip() async throws {
    let product = #"""
    {"Description":{"ProductDescription":"IC TRANSCEIVER FULL 1/1 16TSSOP","DetailedDescription":"1/1 Transceiver Full RS232 16-TSSOP"},
     "Manufacturer":{"Id":700,"Name":"Texas Instruments"},"ManufacturerProductNumber":"MAX3221CPWR","UnitPrice":1.23,
     "ProductUrl":"https://www.digikey.com/en/products/detail/texas-instruments/MAX3221CPWR/379410",
     "DatasheetUrl":"//mm.digikey.com/Volume0/opasdata/d220001/medias/docus/1/MAX3221.pdf","PhotoUrl":"https://mm.digikey.com/p.jpg",
     "ProductVariations":[{"DigiKeyProductNumber":"296-MAX3221CPWRCT-ND","PackageType":{"Id":2,"Name":"Cut Tape (CT)"},
        "StandardPricing":[{"BreakQuantity":1,"UnitPrice":1.23,"TotalPrice":1.23}],"QuantityAvailableforPackageType":0,"MinimumOrderQuantity":1}],
     "QuantityAvailable":0,"ProductStatus":{"Id":1,"Status":"Obsolete"},"BackOrderNotAllowed":false,"Discontinued":true,"EndOfLife":true,
     "Parameters":[{"ParameterId":1998,"ParameterText":"Protocol","ParameterType":"String","ValueId":"1233","ValueText":"RS232"},
       {"ParameterId":69,"ParameterText":"Type","ParameterType":"String","ValueId":"3","ValueText":"Transceiver"},
       {"ParameterId":1999,"ParameterText":"Number of Drivers/Receivers","ParameterType":"String","ValueId":"0","ValueText":"1/1"},
       {"ParameterId":2049,"ParameterText":"Voltage - Supply","ParameterType":"String","ValueId":"0","ValueText":"3V ~ 5.5V"}],
     "Category":{"CategoryId":32,"ParentId":0,"Name":"Integrated Circuits (ICs)","ProductCount":1,"ChildCategories":[]},
     "Series":{"Id":3,"Name":"MAX3221"},"Classifications":{"ReachStatus":"REACH Unaffected","RohsStatus":"ROHS3 Compliant","MoistureSensitivityLevel":"1 (Unlimited)"}}
    """#
    let body = "{\"Products\":[\(product)],\"ExactMatches\":[\(product)],\"ProductsCount\":2}"
    let part = try await DigiKeyClient(clientID: "ID-9", clientSecret: "SECRET-9", transport: StubSupplierTransport([(200, token), (200, body)]))
        .part(manufacturerPartNumber: "MAX3221CPWR")
    #expect(part?.datasheetURL == "https://mm.digikey.com/Volume0/opasdata/d220001/medias/docus/1/MAX3221.pdf")
    #expect(part?.lifecycle == .obsolete && part?.rawLifecycle == "Obsolete")
    #expect(part?.supplierPartNumber == "296-MAX3221CPWRCT-ND")
    #expect(part?.parameters == ["Protocol": "RS232", "Type": "Transceiver", "Number of Drivers/Receivers": "1/1", "Voltage - Supply": "3V ~ 5.5V",
                                 "Moisture Sensitivity Level (MSL)": "1 (Unlimited)"])
    #expect(part?.rohs == "RoHS Compliant" && part?.reach == "REACH Unaffected")
}

@Test func digiKeySupplierPartNumberPrefersTheCutTapeVariation() async throws {
    let body = #"{"Products":[{"ManufacturerProductNumber":"X","ProductVariations":[{"DigiKeyProductNumber":"X-TR-ND","PackageType":{"Name":"Tape & Reel (TR)"}},{"DigiKeyProductNumber":"X-CT-ND","PackageType":{"Name":"Cut Tape (CT)"}}]},{"ManufacturerProductNumber":"Y","ProductVariations":[{"DigiKeyProductNumber":"Y-TR-ND","PackageType":{"Name":"Tape & Reel (TR)"}}]}]}"#
    let client = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: StubSupplierTransport([(200, token), (200, body)]))
    let parts = try await client.search(keyword: "x", limit: 5)
    #expect(parts.map(\.supplierPartNumber) == ["X-CT-ND", "Y-TR-ND"])
}
