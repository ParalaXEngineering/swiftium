import Testing
import SwiftiumSession
@testable import SwiftiumEditorLibrary

@Suite struct SupplierCandidatesTests {
    private func part(_ mpn: String, _ parameters: [String: String]) -> SupplierPart {
        var part = SupplierPart(provider: .digikey, manufacturer: "M", manufacturerPartNumber: mpn, description: "")
        part.parameters = parameters
        return part
    }

    /// A shorter name never stands for a longer one: the match stops at a digit boundary.
    @Test func packageAndMpnMatchAtDigitBoundaries() {
        let sot = part("LM358", ["Package / Case": "SOT-23-5", "Packaging": "Tape"])
        #expect(SupplierCandidates.packageText(sot) == "SOT-23-5")
        #expect(SupplierCandidates.matches(sot, footprints: ["SOT23-5_L2.9"]))
        #expect(!SupplierCandidates.matches(part("X", ["Package": "SOT-23"]), footprints: ["SOT-23-5"]))
        #expect(SupplierCandidates.related(part("LM3580", [:]), mpn: "LM358") == false)
        #expect(SupplierCandidates.settled([sot, part("LM358", [:])], mpn: "LM358", footprints: ["SOT23-5"])?.parameters == sot.parameters)
    }
}
