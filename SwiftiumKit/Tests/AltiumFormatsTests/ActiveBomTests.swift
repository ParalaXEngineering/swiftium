import SwiftiumModel
import Foundation
import Testing
@testable import AltiumFormats

@Test func activeBomDecodesItemsParametersChoicesAndKeepsSettingsRaw() {
    let bom = ActiveBom(text: #"""
    garbage
    |RECORD=BOM|VERSION=2|CURRENCY=USD
    |RECORD=VisibleOrderOptions2|CONSOLIDATEDVIEW=Line #=-1!Quantity@A=-1!Price@A=-1!Quantity@B=-1
    |RECORD=PartChoice|MANUFACTURER=Orphan
    |RECORD=CatalogItem|UNIQUEID=Lib.SchLib\R1K|DESIGNITEMID=R1K|USERCOMMENTS=1k|ODD=x|COMPONENTPARAMETERS="Description=Res, 1%","Say=""hi""",Footprint=R0402|CUSTOMPARAMETERS=
    |RECORD=PartChoice|MANUFACTURER=Yageo|MANUFACTURERPARTNO=RC0402|DATASHEETS=https://x/r.pdf
    """#)
    #expect(bom.header.map(\.key) == ["VERSION", "CURRENCY"] && bom.variants == ["A", "B"])
    #expect(bom.items.count == 1 && bom.issues.count == 2)
    let item = bom.items[0]
    #expect(item.uniqueID == "Lib.SchLib\\R1K" && item.comment == "1k" && item.raw.map(\.key) == ["ODD"])
    #expect(item.parameter("description") == "Res, 1%" && item.parameter("Say") == "\"hi\"" && item.parameter("Footprint") == "R0402")
    #expect(item.choice("MANUFACTURER") == "Yageo" && item.partChoices.count == 1)
    #expect(bom.settings.first?.key == "VisibleOrderOptions2.CONSOLIDATEDVIEW")
}

@Test(arguments: ["\n", "\r\n"], [String.Encoding.utf8, .windowsCP1252])
func activeBomKeepsMultilineValuesAndFollowingFields(newline: String, encoding: String.Encoding) throws {
    let text = "bad initial line\(newline)|RECORD=BOM|VERSION=2\(newline)|RECORD=CatalogItem|UNIQUEID=R|DESCRIPTION=First café line\(newline)Second line|NOTE=Keep me|UNKNOWN=After continuation\(newline)|RECORD=PartChoice|MANUFACTURER=Maker\(newline)"
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".BomDoc")
    defer { try? FileManager.default.removeItem(at: file) }
    let bytes = try #require(text.data(using: encoding)); try bytes.write(to: file)
    let bom = try ActiveBom(contentsOf: file), item = try #require(bom.items.first)
    #expect(item.description == "First café line\nSecond line" && item.note == "Keep me")
    #expect(item.raw.contains { $0.key == "UNKNOWN" && $0.value == "After continuation" })
    #expect(item.choice("MANUFACTURER") == "Maker")
    #expect(bom.issues == ["Line 1 has no RECORD."])
    #expect(try Data(contentsOf: file) == bytes)
}
