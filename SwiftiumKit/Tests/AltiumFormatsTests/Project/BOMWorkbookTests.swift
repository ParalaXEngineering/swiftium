@testable import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

@Suite struct BOMWorkbookTests {
    @Test func workbookEscapesValuesAndPreservesFormulaLikeText() throws {
        let data = try BOMWorkbook.write(columns: ["Quantity", "Description"], rows: [["2", "=SUM(A1) & <é> 𝛀"]], fields: [:])
        let archive = try WorkbookArchive(data)
        let sheet = try #require(archive.parts["xl/worksheets/sheet1.xml"])
        let text = String(decoding: sheet, as: UTF8.self)
        #expect(text.contains("=SUM(A1) &amp; &lt;é&gt; 𝛀"))
        #expect(text.contains("t=\"inlineStr\"")); #expect(!text.contains("<f>"))
        #expect(archive.parts["xl/styles.xml"] != nil)
        #expect(try BOMWorkbook.preview(data) == [["Quantity", "Description"], ["2", "=SUM(A1) & <é> 𝛀"]])
        if let path = ProcessInfo.processInfo.environment["SWIFTIUM_BOM_VALIDATION"] { try data.write(to: URL(filePath: path)) }
    }
    @Test func readsDeflatedTemplateFromIndependentZIPWriter() throws {
        let encoded = "UEsDBBQAAAAIALu4WV3HHBc8CgAAAAgAAAATAAAAW0NvbnRlbnRfVHlwZXNdLnhtbLMJqSxILda3AwBQSwMEFAAAAAgAu7hZXc6emBMNAAAACwAAAA8AAAB4bC93b3JrYm9vay54bWyzKc8vyk7Kz8/WtwMAUEsDBBQAAAAIALu4WV08c1rTXgAAAHoAAAAYAAAAeGwvd29ya3NoZWV0cy9zaGVldDEueG1ssynPL8ouzkhNLbGzAVMuiSWJdjZF+eUKRbZKhkp2NskghqOhkkKJrVJmXk5mXmpwSRFQPLPYzqbEzjk/pzQ3zzawNDGvJLOk0kYfaI4+SEo/GYiBxgBJJHP1EdYBAFBLAQIUAxQAAAAIALu4WV3HHBc8CgAAAAgAAAATAAAAAAAAAAAAAACAAQAAAABbQ29udGVudF9UeXBlc10ueG1sUEsBAhQDFAAAAAgAu7hZXc6emBMNAAAACwAAAA8AAAAAAAAAAAAAAIABOwAAAHhsL3dvcmtib29rLnhtbFBLAQIUAxQAAAAIALu4WV08c1rTXgAAAHoAAAAYAAAAAAAAAAAAAACAAXUAAAB4bC93b3Jrc2hlZXRzL3NoZWV0MS54bWxQSwUGAAAAAAMAAwDEAAAACQEAAAAA"
        let template = try #require(Data(base64Encoded: encoded))
        let output = try WorkbookArchive(BOMWorkbook.write(columns: ["Quantity"], rows: [["7"]], fields: [:], template: template))
        #expect(String(decoding: output.parts["xl/worksheets/sheet1.xml"]!, as: UTF8.self).contains(">7</v>"))
    }
    private func template(_ sheet: String, shared: String? = nil, parts: [String: String] = [:]) throws -> Data {
        var archive = try WorkbookArchive(BOMWorkbook.write(columns: ["Quantity"], rows: [], fields: [:]))
        archive.parts["xl/worksheets/sheet1.xml"] = Data(sheet.utf8)
        for (path, text) in parts { archive.parts[path] = Data(text.utf8) }
        archive.parts["xl/worksheets/sheet2.xml"] = Data("<worksheet><sheetData/></worksheet>".utf8)
        if let shared { archive.parts["xl/sharedStrings.xml"] = Data(shared.utf8) }
        return try archive.data()
    }
    @Test func templateUsesFieldsSharedStringsAliasesAndBodyStyles() throws {
        let source = try template("""
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><cols><col min="1" max="2" width="24"/></cols><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>Field=ProjectName</t></is></c></row><row r="3"><c r="A3" t="s" s="1"><v>0</v></c><c r="B3" t="inlineStr"><is><t>Column=Quantity</t></is></c></row><row r="4" ht="22"><c r="A4" s="0"/></row></sheetData></worksheet>
        """, shared: "<sst><si><t>Column=Designator</t></si></sst>")
        // Unrelated worksheet must be valid XML, but its original bytes survive untouched.
        var archive = try WorkbookArchive(source)
        archive.parts["xl/worksheets/sheet2.xml"] = Data("<worksheet><sheetData/></worksheet>".utf8)
        let output = try WorkbookArchive(BOMWorkbook.write(columns: ["Quantity", "Designators"], rows: [["2", "R1, R2"], ["1", "U1"]], fields: ["ProjectName": "Power & Control"], template: archive.data()))
        let text = String(decoding: output.parts["xl/worksheets/sheet1.xml"]!, as: UTF8.self)
        #expect(text.contains("Power &amp; Control")); #expect(text.contains("R1, R2")); #expect(text.contains("r=\"A4\" s=\"0\""))
        #expect(text.contains("ht=\"22\" r=\"5\"")); #expect(!text.contains("Column="))
        #expect(output.parts["xl/styles.xml"] == archive.parts["xl/styles.xml"])
        #expect(output.parts["xl/worksheets/sheet2.xml"] == archive.parts["xl/worksheets/sheet2.xml"])
    }
    @Test func previewRetainsBlankColumns() throws {
        let input = try template("<worksheet><sheetData><row r=\"1\"><c r=\"B1\" t=\"inlineStr\"><is><t>Column=Quantity</t></is></c></row></sheetData></worksheet>")
        let output = try BOMWorkbook.write(columns: ["Quantity"], rows: [["5"]], fields: [:], template: input)
        #expect(try BOMWorkbook.preview(output) == [["", "Quantity"], ["", "5"]])
    }
    @Test func refusesComplexOrInvalidTemplatesAndCorruption() throws {
        let base = "<worksheet><sheetData><row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>Column=Quantity</t></is></c></row><row r=\"2\"><c r=\"A2\"/></row></sheetData>%@</worksheet>"
        for extra in ["<mergeCells count=\"1\"><mergeCell ref=\"A2:B2\"/></mergeCells>", "<conditionalFormatting sqref=\"A1:A5\"><cfRule type=\"expression\" priority=\"1\"><formula>TRUE</formula></cfRule></conditionalFormatting>",
                      "<tableParts count=\"1\"><tablePart r:id=\"rId1\"/></tableParts>"] {
            #expect(throws: (any Error).self) { try BOMWorkbook.write(columns: ["Quantity"], rows: [["1"]], fields: [:], template: template(base.replacingOccurrences(of: "%@", with: extra))) }
        }
        #expect(throws: (any Error).self) { try WorkbookArchive(Data(repeating: 0, count: 30)) }
        var data = try BOMWorkbook.write(columns: ["Quantity"], rows: [], fields: [:])
        data[50] ^= 0x40
        #expect(throws: (any Error).self) { try WorkbookArchive(data) }
        #expect(throws: (any Error).self) { try BOMWorkbook.write(columns: ["Quantity"], rows: [["1", "2"]], fields: [:]) }
    }

    @Test func templateExpandsRowsAndMovesFooterFormulasMergesAndDrawings() throws {
        let inline = { (ref: String, text: String) in "<c r=\"\(ref)\" t=\"inlineStr\"><is><t>\(text)</t></is></c>" }
        let sheet = """
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><dimension ref="A1:M13"/><sheetData>\
        <row r="2">\(inline("C2", "Field=prj_project"))\(inline("E2", "Field=Unknown"))</row>\
        <row r="9" s="29" customFormat="1">\(inline("B9", "#"))\(inline("C9", "Column=Designator"))\(inline("K9", "Column=Quantity"))\(inline("M9", "Column=Supplier Stock 1"))</row>\
        <row r="10" ht="13.5"><c r="B10" s="34"><f t="shared" ref="B10:B10" si="0">ROW(B10) - ROW($B$9)</f><v>1</v></c><c r="C10" s="35"/><c r="L10" s="37"><f>K10*$L$13</f><v>0</v></c></row>\
        <row r="13">\(inline("B13", "Approved"))\(inline("K13", "Field=TotalQuantity"))<c r="L13"><v>1</v></c><c r="M13"><f>"L13 "&amp;L13&amp;Sheet2!L13</f></c></row>\
        </sheetData><mergeCells count="1"><mergeCell ref="B13:C13"/></mergeCells><drawing r:id="rId1"/></worksheet>
        """
        func anchor(_ from: Int, _ to: Int) -> String { "<xdr:twoCellAnchor><xdr:from><xdr:col>1</xdr:col><xdr:row>\(from)</xdr:row></xdr:from><xdr:to><xdr:col>2</xdr:col><xdr:row>\(to)</xdr:row></xdr:to></xdr:twoCellAnchor>" }
        let drawing = "<xdr:wsDr xmlns:xdr=\"http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing\">\(anchor(1, 3))\(anchor(12, 14))</xdr:wsDr>"
        let rels = "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing\" Target=\"../drawings/drawing1.xml\"/></Relationships>"
        let source = try template(sheet, parts: ["xl/drawings/drawing1.xml": drawing, "xl/worksheets/_rels/sheet1.xml.rels": rels])
        let output = try WorkbookArchive(BOMWorkbook.write(columns: ["Designators", "Quantity"], rows: [["R1", "2"], ["R2, R3", "3"], ["U1", "1"]], fields: ["PRJ_Project": "Demo"], template: source))
        let text = String(decoding: output.parts["xl/worksheets/sheet1.xml"]!, as: UTF8.self)
        for expected in ["<c r=\"B10\" s=\"34\"><f>ROW(B10) - ROW($B$9)</f></c>", "<f>ROW(B12) - ROW($B$9)</f>", "<c r=\"L11\" s=\"37\"><f>K11*$L$15</f></c>",
                         "R2, R3", "<c r=\"K12\"><v>1</v></c>", "<row ht=\"13.5\" r=\"12\">", "<c r=\"K15\"><v>6</v></c>", "<c r=\"L15\"><v>1</v></c>",
                         "<f>&quot;L13 &quot;&amp;L15&amp;Sheet2!L13</f>", "<mergeCell ref=\"B15:C15\">", "Demo", ">Supplier Stock 1<"] {
            #expect(text.contains(expected), "\(expected)")
        }
        #expect(!text.contains("Column=")); #expect(!text.contains("Field=")); #expect(!text.contains("dimension")); #expect(!text.contains("r=\"13\""))
        let anchors = String(decoding: output.parts["xl/drawings/drawing1.xml"]!, as: UTF8.self)
        #expect(anchors == drawing.replacingOccurrences(of: "<xdr:row>12</xdr:row>", with: "<xdr:row>14</xdr:row>").replacingOccurrences(of: "<xdr:row>14</xdr:row></xdr:to>", with: "<xdr:row>16</xdr:row></xdr:to>"))
        #expect(String(decoding: output.parts["xl/workbook.xml"]!, as: UTF8.self).contains("<calcPr fullCalcOnLoad=\"1\"/></workbook>"))
        #expect(try BOMWorkbook.preview(BOMWorkbook.write(columns: ["Designators", "Quantity"], rows: [], fields: [:], template: source))[2] == ["", "", "", "", "", "", "", "", "", "", "", "", ""])
    }
    @Test func sampleRowsKeepFirstMiddleLastStylesAndNumberLines() throws {
        let rows = (1...3).map { "<row r=\"\($0 + 1)\"><c r=\"A\($0 + 1)\" s=\"\($0)\"><v>\($0)</v></c><c r=\"B\($0 + 1)\" s=\"\($0)\" t=\"inlineStr\"><is><t>TO FILL</t></is></c><c r=\"C\($0 + 1)\" t=\"inlineStr\"><is><t>example</t></is></c></row>" }.joined()
        let source = try template("<worksheet><sheetData><row r=\"1\"><c r=\"C1\" t=\"inlineStr\"><is><t>Column=Quantity</t></is></c></row>\(rows)<row r=\"5\"><c r=\"A5\" t=\"inlineStr\"><is><t>end</t></is></c></row></sheetData></worksheet>")
        let output = try BOMWorkbook.write(columns: ["Quantity"], rows: [["4"], ["5"], ["6"], ["7"]], fields: [:], template: source)
        #expect(try BOMWorkbook.preview(output) == [["", "", "Quantity"], ["1", "TO FILL", "4"], ["2", "TO FILL", "5"], ["3", "TO FILL", "6"], ["4", "TO FILL", "7"], ["end"]])
        let text = String(decoding: try WorkbookArchive(output).parts["xl/worksheets/sheet1.xml"]!, as: UTF8.self)
        for style in ["r=\"B2\" s=\"1\"", "r=\"B3\" s=\"2\"", "r=\"B4\" s=\"2\"", "r=\"B5\" s=\"3\"", "r=\"A6\""] { #expect(text.contains(style), "\(style)") }
    }
    /// A footer filling the sample columns is not a sample; this sheet's qualified, whole-row/column and defined-name
    /// references follow the expansion, ranges ending in the samples stretch, and unknown names are reported.
    @Test func footerInSampleColumnsSurvivesAndSheetReferencesFollow() throws {
        let inline = { (ref: String, text: String) in "<c r=\"\(ref)\" t=\"inlineStr\"><is><t>\(text)</t></is></c>" }
        let samples = (2...4).map { "<row r=\"\($0)\"><c r=\"A\($0)\" s=\"1\"><v>\($0 - 1)</v></c>\(inline("C\($0)", "example"))</row>" }.joined()
        func source(breakAfter row: Int) throws -> Data {
            try template("""
            <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1">\(inline("A1", "#"))\(inline("B1", "Field=Missing"))\(inline("C1", "Column=Quantity"))\(inline("D1", "Column=Nope"))</row>\(samples)\
            <row r="5">\(inline("A5", "Total"))<c r="C5"><f>SUM(C2:C4)</f></c></row>\
            <row r="7"><c r="D7"><f>SUM(BOM!C2:C4)+'BOM'!C3+SUM(C:C)+ROWS(2:4)+SUM(C1:C3)+Other!C4+"C4"</f></c></row>\
            </sheetData><rowBreaks count="1" manualBreakCount="1"><brk id="\(row)" max="16383" man="1"/></rowBreaks></worksheet>
            """, parts: ["xl/workbook.xml": """
            <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="BOM" sheetId="1" r:id="rId1"/></sheets>\
            <definedNames><definedName name="_xlnm.Print_Area" localSheetId="0">BOM!$A$1:$D$7</definedName><definedName name="Lines">&apos;BOM&apos;!$C$2:$C$4</definedName><definedName name="Elsewhere">Other!$C$2:$C$4</definedName></definedNames></workbook>
            """])
        }
        var warnings: [String] = []
        let output = try WorkbookArchive(BOMWorkbook.write(columns: ["Quantity"], rows: [["4"], ["5"], ["6"], ["7"]], fields: [:], template: source(breakAfter: 5), warnings: &warnings))
        let text = String(decoding: output.parts["xl/worksheets/sheet1.xml"]!, as: UTF8.self)
        for expected in ["<c r=\"A5\" s=\"1\"><v>4</v></c>", "<row r=\"6\"><c r=\"A6\" t=\"inlineStr\"><is><t>Total</t></is></c><c r=\"C6\"><f>SUM(C2:C5)</f></c></row>",
                         "<c r=\"D8\"><f>SUM(BOM!C2:C5)+&apos;BOM&apos;!C3+SUM(C:C)+ROWS(2:5)+SUM(C1:C5)+Other!C4+&quot;C4&quot;</f></c>", "<brk id=\"6\" man=\"1\" max=\"16383\">"] {
            #expect(text.contains(expected), "\(expected)")
        }
        let book = String(decoding: output.parts["xl/workbook.xml"]!, as: UTF8.self)
        for expected in [">BOM!$A$1:$D$8<", ">&apos;BOM&apos;!$C$2:$C$5<", ">Other!$C$2:$C$4<"] { #expect(book.contains(expected), "\(expected)") }
        #expect(warnings == ["Excel template field Missing has no value; it stays empty", "Excel template column Nope is not a BOM column; it stays empty"])
        #expect(throws: (any Error).self) { try BOMWorkbook.write(columns: ["Quantity"], rows: [["4"]], fields: [:], template: source(breakAfter: 3)) }
    }
    @Test func fillsOwnerTemplates() throws {
        let folder = Corpus.libraries.appending(path: "ParalaX/Templates")
        guard FileManager.default.fileExists(atPath: folder.appending(path: "PCBWay_BOM.xlsx").path) else { try Test.cancel("Private BOM templates absent") }
        let columns = ["Designators", "Quantity", "Library Reference", "Manufacturer", "Manufacturer Part Number", "Description", "Footprint", "Fitted"]
        let rows = (1...5).map { ["R\($0)", "\($0)", "RES", "Yageo", "RC0603FR-07\($0)0KL", "Resistor \($0)0k", "0603", "Fitted"] }
        for name in ["ParalaX_BOM_PURCH", "ParalaX_BOM_VERIF", "ParalaX_BOM_ASSEMBLY", "PCBWay_BOM"] {
            let data = try BOMWorkbook.write(columns: columns, rows: rows, fields: ["PRJ_Project": "Demo", "ProjectFileName": "Demo.PrjPcb"], template: Data(contentsOf: folder.appending(path: name + ".xlsx")))
            if let directory = ProcessInfo.processInfo.environment["SWIFTIUM_BOM_TEMPLATE_OUTPUT"] { try data.write(to: URL(filePath: directory).appending(path: name + ".xlsx")) }
            let archive = try WorkbookArchive(data)
            for (path, part) in archive.parts where path.hasSuffix(".xml") || path.hasSuffix(".rels") { #expect(XMLParser(data: part).parse(), "\(name) \(path)") }
            let cells = try BOMWorkbook.preview(data, limit: 1000).flatMap { $0 }
            #expect(!cells.contains { $0.hasPrefix("Column=") || $0.hasPrefix("Field=") }, "\(name)")
            #expect(cells.contains("RC0603FR-0750KL") && cells.contains("Demo" + (name == "PCBWay_BOM" ? ".PrjPcb" : "")), "\(name)")
            let sheet = String(decoding: archive.parts["xl/worksheets/sheet1.xml"]!, as: UTF8.self)
            if name == "ParalaX_BOM_PURCH" {
                #expect(sheet.contains("<f>K14*$L$15</f>") && sheet.contains("<mergeCell ref=\"B15:C15\">") && sheet.contains("<c r=\"K15\" s=\"54\"><v>15</v></c>"))
            }
            if name == "PCBWay_BOM" { #expect(try BOMWorkbook.preview(data, limit: 12)[6..<11].map { $0.first } == ["1", "2", "3", "4", "5"]) }
        }
    }
}
