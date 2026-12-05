import Foundation
import SwiftiumModel
import Testing
@testable import AltiumFormats

@Test(arguments: [
    ("+001.23456MIL", Int64(12346), Int64(22346), "+002.23456MIL"),
    (" -001.23456mil", Int64(-12346), Int64(-22346), " -002.23456mil"),
    (".00004mil", Int64(0), Int64(10000), "1.00004mil"),
    ("0001.0000", Int64(10000), Int64(20000), "0002.0000"),
])
func coordinateFormattingRetainsOnlyRealSubTickRemainder(_ token: String, _ old: Int64, _ edited: Int64, _ expected: String) throws {
    let lexeme = try #require(PropertyLexeme(token, coordinate: true))
    #expect(lexeme.coordinate(old, originalTicks: old) == token)
    #expect(lexeme.coordinate(edited, originalTicks: old) == expected)
    #expect(PropertyLexeme("1.3mil", coordinate: true)?.coordinate(10000, originalTicks: 10000) == nil)
}

@Test(arguments: [
    (" +0090.0000 ", 90.0, 45.0, " +0045.0000 "),
    ("9.0000E+01", 90.0, 45.0, "4.5000E+01"),
    ("-0.000", -0.0, -1.0, "-1.000"),
])
func floatingFormattingComesFromTypedBinary64(_ token: String, _ old: Double, _ edited: Double, _ expected: String) throws {
    let lexeme = try #require(PropertyLexeme(token))
    #expect(lexeme.double(old) == token)
    #expect(lexeme.double(edited) == expected)
}

@Test func charlistEncodingKeepsOnlyItsDigitWidths() throws {
    var encoder = RecordEncoder(bytes: Data("|UNICODE=EXISTS|UNICODE__NAME=00065,066|NAME=AB".utf8), payload: 0)
    try encoder.stringProperty("NAME", value: "CD")
    #expect(encoder.bytes == Data("|UNICODE=EXISTS|UNICODE__NAME=00067,068|NAME=AB".utf8))
}

@Test func layerTokenSemanticWordComesFromTheTypedLayer() {
    #expect(PcbLayer(legacy: 1).token(preferred: "BOTTOM") == "TOP")
    #expect(PcbLayer(legacy: 75).token(preferred: "connect") == "CONNECT")
    #expect(PcbLayer(0x0102_0011).token(preferred: "MECHANICAL00018") == "MECHANICAL00017")
}
