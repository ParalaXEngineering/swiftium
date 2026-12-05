import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

@Suite struct ProjectParameterTests {
    @Test func addRenameRemovePreservesOpaqueSectionsAndEncoding() throws {
        for newline in ["\r\n", "\n", "\r"] {
            for bom in [false, true] {
                let encoding: String.Encoding = bom ? .utf8 : .windowsCP1252
                let opaque = "[Future]X".replacingOccurrences(of: "X", with: newline) + "; café" + newline + "Unknown=a=b" + newline
                let text = "[Design]\(newline)Version=1.0\(newline)[Parameter1]\(newline)Name=Old\(newline)Value=é\(newline)Extra=keep\(newline)\(opaque)[Parameter2]\(newline)Name=Other\(newline)Value= \(newline)"
                let bytes = (bom ? Data([239,187,191]) : Data()) + (try #require(text.data(using: encoding)))
                let original = try ProjectDocument(data: bytes)
                #expect(try original.replacingParameters(original.parameterRows).originalData == bytes)
                var rows = original.parameterRows
                rows[0].name = "Renamed"; rows[0].value = "café=one|two"
                rows.append(.init(name: "Added", value: ""))
                let edited = try original.replacingParameters(rows)
                #expect(edited.originalData.range(of: try #require(opaque.data(using: encoding))) != nil)
                #expect(edited.originalData.range(of: try #require("Extra=keep".data(using: encoding))) != nil)
                #expect(edited.parameters["RENAMED"] == "café=one|two")
                #expect(edited.parameters["OTHER"] == " ")
                #expect(edited.sections.filter { $0.name.hasPrefix("Parameter") }.map(\.name) == ["Parameter1", "Parameter2", "Parameter3"])
                let removed = try edited.replacingParameters(Array(edited.parameterRows.dropFirst()))
                #expect(removed.parameterRows.map(\.name) == ["Other", "Added"])
                #expect(try ProjectDocument(data: removed.originalData).parameters == removed.parameters)
                #expect(removed.originalData.starts(with: [239,187,191]) == bom)
                let empty = try removed.replacingParameters([])
                #expect(empty.parameters.isEmpty)
                #expect(empty.originalData.range(of: try #require(opaque.data(using: encoding))) != nil)
            }
        }
    }

    @Test func malformedNamesSectionsAndUnrepresentableValuesRefuse() throws {
        let base = try ProjectDocument(data: Data("[Design]\nVersion=1.0\n".utf8))
        for rows: [ProjectParameter] in [[.init(name: "")], [.init(name: " x")], [.init(name: "x\nName=y")], [.init(name: "x", value: "a\n[Design]")], [.init(name: "x"), .init(name: "X")], [.init(name: "x", value: "λ")], [.init(name: "x", section: "Parameter1")]] {
            #expect(throws: (any Error).self) { try base.replacingParameters(rows) }
        }
        for text in ["[Parameter1]\nName=x\n", "[Parameter1]\nName=x\nName=y\nValue=z\n", "[Parameter1]\nName=x\nValue=z\n[Parameter1]\nName=y\nValue=z\n"] {
            let document = try ProjectDocument(data: Data(("[Design]\n" + text).utf8))
            #expect(throws: (any Error).self) { try document.replacingParameters([.init(name: "new")]) }
        }
    }

    @Test func emittedParameterBlockMatchesNativeBytes() throws {
        let file = Corpus.root.appending(path: "fixtures/design/pluots_altium/prjpcb/simple-proj.prjpcb")
        guard FileManager.default.fileExists(atPath: file.path) else { try Test.cancel("Native parameter block corpus missing") }
        let native = try ProjectDocument(contentsOf: file), row = try #require(native.parameterRows.first)
        let expected = Data("[Parameter1]\r\nName=\(row.name)\r\nValue=\(row.value)\r\n\r\n".utf8)
        #expect(native.originalData.range(of: expected) != nil)
        let generated = try ProjectDocument.newProject().replacingParameters([.init(name: row.name, value: row.value)])
        #expect(generated.originalData.suffix(expected.count) == expected)
        #expect(try ProjectDocument(data: generated.originalData).parameters == [row.name.uppercased(): row.value])
    }

    @Test func nativeCorpusParameterSchemaAndUnchangedBytes() throws {
        var checked = 0
        for root in [Corpus.root, Corpus.refs, Corpus.libraries] {
            for file in Corpus.files(under: root.resolvingSymlinksInPath()) where file.pathExtension.lowercased() == "prjpcb" {
                let bytes = try Data(contentsOf: file), document = try ProjectDocument(data: bytes)
                #expect(try document.replacingParameters(document.parameterRows).preservingData() == bytes)
                for section in document.sections where document.parameterRows.contains(where: { $0.section == section.name }) {
                    #expect(section.entries.map(\.key) == ["Name", "Value"])
                }
                if !document.parameterRows.isEmpty {
                    var rows = document.parameterRows
                    rows[0].value = "A1 native round trip"
                    let edited = try document.replacingParameters(rows)
                    #expect(try ProjectDocument(data: edited.originalData).parameterRows.first?.value == "A1 native round trip")
                    checked += 1
                }
                #expect(try Data(contentsOf: file) == bytes)
            }
        }
        if checked == 0 { try Test.cancel("Native PrjPcb parameter corpus missing") }
    }
}
