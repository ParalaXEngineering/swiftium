import Foundation
import Testing
@testable import SwiftiumSession

// Invented responses in the documented shapes: DigiKey v4 `Classifications`, Mouser `ROHSStatus` and `ProductCompliance`.
private let token = #"{"access_token":"TOKEN-1","expires_in":599}"#
private let digiKeyDetails = #"""
{"Product":{"ManufacturerProductNumber":"TXB0106RGYR","Manufacturer":{"Name":"Texas Instruments"},"Description":{"ProductDescription":"IC TRNSLTR"},
 "ProductVariations":[{"DigiKeyProductNumber":"296-1-ND"}],"Parameters":[{"ParameterText":"Channels","ValueText":"6"}],
 "Classifications":{"ReachStatus":"REACH Unaffected","RohsStatus":"ROHS3 Compliant","MoistureSensitivityLevel":"2  (1 Year)","ExportControlClassNumber":"EAR99","HtsusCode":"8542.39.0001"}}}
"""#
private let mouserParts = #"""
{"Errors":[],"SearchResults":{"Parts":[
 {"Manufacturer":"Texas Instruments","ManufacturerPartNumber":"TXB0106RGYR","MouserPartNumber":"595-TXB0106RGYR","ROHSStatus":"RoHS Compliant By Exemption",
  "ProductAttributes":[{"AttributeName":"Packaging","AttributeValue":"Reel"}],
  "ProductCompliance":[{"ComplianceName":"ECCN","ComplianceValue":"EAR99"},{"ComplianceName":"USHTS","ComplianceValue":"8542390090"},{"ComplianceName":"REACH - SVHC","ComplianceValue":"reach-unaffected"}]},
 {"Manufacturer":"X","ManufacturerPartNumber":"B","ROHSStatus":"","ProductCompliance":"broken"}]}}
"""#

@Test func digiKeyReadsRoHSAndREACHFromClassifications() async throws {
    let client = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: StubSupplierTransport([(200, token), (200, digiKeyDetails)]))
    let part = try #require(try await client.productDetails(productNumber: "296-1-ND"))
    #expect(part.rohs == "RoHS Compliant" && part.reach == "REACH Unaffected")
    #expect(part.parameters == ["Channels": "6", "Moisture Sensitivity Level (MSL)": "2  (1 Year)", "ECCN": "EAR99", "HTSUS": "8542.39.0001"])
    // A malformed Classifications block is dropped, never fails the part.
    let broken = #"{"Product":{"ManufacturerProductNumber":"A","Classifications":"oops"}}"#
    let other = DigiKeyClient(clientID: "id", clientSecret: "secret", transport: StubSupplierTransport([(200, token), (200, broken)]))
    let plain = try #require(try await other.productDetails(productNumber: "A"))
    #expect(plain.rohs == nil && plain.reach == nil && plain.parameters.isEmpty)
}

@Test func mouserReadsRoHSStatusAndComplianceList() async throws {
    let parts = try await MouserClient(apiKey: "K", transport: StubSupplierTransport([(200, mouserParts)]), pacer: .none).search(keyword: "TXB0106", limit: 5)
    #expect(parts.count == 2)
    #expect(parts[0].rohs == "RoHS Compliant by Exemption" && parts[0].reach == "REACH Unaffected")
    #expect(parts[0].parameters == ["Packaging": "Reel", "ECCN": "EAR99", "USHTS": "8542390090"])
    #expect(parts[1].rohs == nil && parts[1].reach == nil && parts[1].parameters.isEmpty)
}

@Test func complianceStatusesNormalizeToOneForm() {
    for (text, form) in [("ROHS3 Compliant", "RoHS Compliant"), ("RoHS Compliant", "RoHS Compliant"), ("rohs compliant", "RoHS Compliant"), ("RoHS", "RoHS Compliant"),
                         ("RoHS Compliant By Exemption", "RoHS Compliant by Exemption"), ("RoHS non-compliant", "Not RoHS Compliant"), ("Non-RoHS", "Not RoHS Compliant"),
                         ("Not RoHS Compliant", "Not RoHS Compliant"), ("Not applicable", "Not Applicable"), ("Pb-free, other", "Pb-free, other")] {
        #expect(SupplierPart.normalizedRoHS(text) == form, "\(text)")
    }
    for (text, form) in [("REACH Unaffected", "REACH Unaffected"), ("reach unaffected", "REACH Unaffected"), ("Unaffected", "REACH Unaffected"),
                         ("REACH Affected", "REACH Affected"), ("Not Applicable", "Not Applicable"), ("Contains SVHC", "Contains SVHC")] {
        #expect(SupplierPart.normalizedREACH(text) == form, "\(text)")
    }
    for text in [nil, "", "  ", "Vendor undefined", "Unknown"] { #expect(SupplierPart.normalizedRoHS(text) == nil && SupplierPart.normalizedREACH(text) == nil) }
}

@Test func complianceSurvivesSavedDataAndRedaction() throws {
    let part = SupplierPart(provider: .digikey, manufacturer: "M", manufacturerPartNumber: "P", description: "", rohs: "ROHS3 Compliant", reach: "REACH Unaffected")
    #expect(try JSONDecoder().decode(SupplierPart.self, from: JSONEncoder().encode(part)) == part)
    let old = #"{"provider":"mouser","manufacturer":"M","manufacturerPartNumber":"P","description":"","lifecycle":"Unknown"}"#
    #expect(try JSONDecoder().decode(SupplierPart.self, from: Data(old.utf8)).rohs == nil)
    #expect(SupplierPart(provider: .mouser, manufacturer: "", manufacturerPartNumber: "", description: "", rohs: "SECRET").redacting(["SECRET"]).rohs == "<redacted>")
}
