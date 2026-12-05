import Foundation
import Testing
import SwiftiumEditor

@Test func supplierIconMapsKnownSuppliersIgnoringCaseSpacesAndHyphens() {
    #expect(SupplierIcon.asset(for: "DigiKey") == "sw.supplier.digikey")
    #expect(SupplierIcon.asset(for: "digi-key") == "sw.supplier.digikey")
    #expect(SupplierIcon.asset(for: "Digi Key") == "sw.supplier.digikey")
    #expect(SupplierIcon.asset(for: "MOUSER") == "sw.supplier.mouser")
    #expect(SupplierIcon.asset(for: "Farnell") == "sw.supplier.newark")
    #expect(SupplierIcon.asset(for: "lcsc") == "sw.supplier.lcsc")
    #expect(SupplierIcon.asset(for: "Arrow") == "sw.supplier.arrow")
    #expect(SupplierIcon.asset(for: "Arrow Electronics") == "sw.supplier.arrow")
    #expect(SupplierIcon.asset(for: "Chip1Stop") == "sw.supplier.arrow")
    #expect(SupplierIcon.asset(for: "TTI") == "sw.supplier.tti")
    #expect(SupplierIcon.asset(for: "TTI Inc") == "sw.supplier.tti")
    #expect(SupplierIcon.asset(for: "Avnet") == "sw.supplier.avnet")
    #expect(SupplierIcon.asset(for: "Avnet Abacus") == "sw.supplier.avnet")
    #expect(SupplierIcon.asset(for: "RS Components") == "sw.supplier.rs")
    #expect(SupplierIcon.asset(for: "RS") == "sw.supplier.rs")
    #expect(SupplierIcon.asset(for: "RS Online") == "sw.supplier.rs")
    #expect(SupplierIcon.asset(for: "Allied Electronics") == "sw.supplier.rs")
    #expect(SupplierIcon.asset(for: "Newark") == "sw.supplier.newark")
    #expect(SupplierIcon.asset(for: "Future Electronics") == "sw.supplier.future")
    #expect(SupplierIcon.asset(for: "TME") == "sw.supplier.tme")
    #expect(SupplierIcon.asset(for: "Rutronik") == "sw.supplier.rutronik")
    #expect(SupplierIcon.asset(for: "Rochester Electronics") == "sw.supplier.rochester")
    #expect(SupplierIcon.asset(for: "Conrad") == "sw.supplier.conrad")
    #expect(SupplierIcon.asset(for: "Sager") == "sw.supplier.sager")
    #expect(SupplierIcon.asset(for: "Heilind") == "sw.supplier.heilind")
    #expect(SupplierIcon.asset(for: "Texas Instruments") == "sw.supplier.ti")
    #expect(SupplierIcon.asset(for: "TI") == "sw.supplier.ti")
    #expect(SupplierIcon.asset(for: "ti.com") == "sw.supplier.ti")
    #expect(SupplierIcon.asset(for: "Octopart") == nil)
    #expect(SupplierIcon.asset(for: "") == nil)
}

@Test func supplierProductURLSearchesThePartNumberAtKnownSuppliers() {
    #expect(SupplierIcon.productURL(supplier: "Digi-Key", part: " 296-1234-1-ND ")?.absoluteString == "https://www.digikey.com/en/products/result?keywords=296-1234-1-ND")
    #expect(SupplierIcon.productURL(supplier: "Mouser", part: "595-A+B/C")?.absoluteString == "https://www.mouser.com/c/?q=595-A%2BB%2FC")
    #expect(SupplierIcon.productURL(supplier: "Arrow", part: "X1") == nil)
    #expect(SupplierIcon.productURL(supplier: "DigiKey", part: "") == nil)
}
