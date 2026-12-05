import AltiumFormats
import Foundation
import Testing
import SwiftiumModel
import SwiftiumTestSupport

@Suite struct ProjectWritingTests {
    @Test func newProjectReopensAndUsesNativeOrder() throws {
        let project = try ProjectDocument.newProject(), bytes = project.preservingData()
        #expect(try ProjectDocument(data: bytes).preservingData() == bytes)
        #expect(project.sections.map(\.name) == ["Design", "Preferences", "Configuration1"])
        #expect(!String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        let added = try project.addingDocument(path: "Sheet.SchDoc", uniqueID: "ABCDEFGH")
        #expect(added.sections.map(\.name) == ["Design", "Preferences", "Document1", "Configuration1"])
        #expect(added.sections[2].value("DocumentUniqueId") == "ABCDEFGH")
        #expect(try added.removingDocument(section: "Document1").preservingData() == bytes)
    }
    @Test func unknownBytesAndEncodingSurviveMembershipChanges() throws {
        for encoding in [String.Encoding.utf8, .windowsCP1252] {
            let text = "[Design]\r\nVersion=1.0\n; café\r\n[Document2]\r\nDocumentPath=One.SchLib\r\nUnknown=keep\n[Document7]\nDocumentPath=Two.PcbLib\r\nOpaque=é\r\n[Mystery]\r\nraw line without equals"
            let prefix = encoding == .utf8 ? Data([239, 187, 191]) : Data()
            let bytes = prefix + (try #require(text.data(using: encoding))), project = try ProjectDocument(data: bytes)
            #expect(project.preservingData() == bytes)
            let added = try project.addingDocument(path: "Three.OutJob")
            #expect(added.sections.filter { $0.name.hasPrefix("Document") }.map(\.name) == ["Document1", "Document2", "Document3"])
            let removed = try project.removingDocument(section: "Document2")
            let output = try #require(String(data: removed.preservingData().dropFirst(prefix.count), encoding: encoding))
            #expect(output == "[Design]\r\nVersion=1.0\n; café\r\n[Document1]\nDocumentPath=Two.PcbLib\r\nOpaque=é\r\n[Mystery]\r\nraw line without equals")
            #expect(try ProjectDocument(data: removed.preservingData()).preservingData() == removed.preservingData())
        }
    }
    @Test func membershipTypesAndValidation() throws {
        var project = try ProjectDocument.newProject()
        for ext in ["SchDoc", "PcbDoc", "SchLib", "PcbLib", "IntLib", "Harness", "OutJob", "BomDoc", "PCBDwf", "Cam", "Annotation", "SimCfg", "lib"] {
            project = try project.addingDocument(path: "File." + ext)
        }
        #expect(project.sections.filter { $0.name.hasPrefix("Document") }.count == 13)
        #expect(throws: (any Error).self) { try project.addingDocument(path: "file.schdoc") }
        #expect(throws: (any Error).self) { try project.addingDocument(path: "bad\nInjected=1") }
        #expect(throws: (any Error).self) { try ProjectDocument(data: Data("[Design]\n[Document1]\n[Document01]\n".utf8)).addingDocument(path: "a.SchLib") }
    }
    @Test func generatedProfileMatchesNativeCorpusSchema() throws {
        let reference = Corpus.root.appendingPathComponent("fixtures/design/pluots_altium/prjpcb/simple-proj.prjpcb")
        guard FileManager.default.fileExists(atPath: reference.path) else { try Test.cancel("Native project schema corpus missing") }
        let native = try ProjectDocument(contentsOf: reference)
        let generated = try ProjectDocument.newProject().addingDocument(path: "Generated.SchDoc")
        for section in generated.sections {
            let source = try #require(native.sections.first { $0.name == section.name })
            var position = source.entries.startIndex
            for entry in section.entries {
                let index = try #require(source.entries[position...].firstIndex { $0.key == entry.key })
                if !["DocumentPath", "DocumentUniqueId"].contains(entry.key) { #expect(source.entries[index].value == entry.value) }
                position = index + 1
            }
        }
    }
    @Test func everyCorpusProjectIsByteIdentical() throws {
        var count = 0
        for folder in [Corpus.root, Corpus.refs, Corpus.libraries] {
            for file in Corpus.files(under: folder.resolvingSymlinksInPath()) where file.pathExtension.lowercased() == "prjpcb" {
                let bytes = try Data(contentsOf: file)
                #expect(try ProjectDocument(data: bytes).preservingData() == bytes)
                count += 1
            }
        }
        if count == 0 { try Test.cancel("No local PrjPcb corpus available") }
    }
}


extension ProjectWritingTests {
    @Test func addedSheetsReceiveSuccessiveAnnotationOrders() throws {
        var project = try ProjectDocument.newProject()
        for i in 1...3 { project = try project.addingDocument(path: "Sheet\(i).SchDoc") }
        let reopened = try ProjectDocument(data: project.preservingData())
        #expect(reopened.sections.filter { $0.name.hasPrefix("Document") }.map { $0.value("AnnotateOrder") } == ["1", "2", "3"])
    }
}

extension ProjectWritingTests {
    @Test func draftsmanIdentityReadsRawAndChunkedXMLAndRefusesMalformedLengths() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Drawing.PCBDwf")
        let xml = Data("<Document><DocumentId>ABCDEFGH</DocumentId></Document>".utf8)
        let packed = Data([0xf0, UInt8(xml.count - 15)]) + xml // LZ4 final literal sequence.
        for bytes in [xml, Data([0, UInt8(xml.count)]) + xml, Data([1, UInt8(xml.count), UInt8(packed.count)]) + packed] {
            try bytes.write(to: file)
            #expect(try ProjectDocument.documentUniqueID(contentsOf: file) == "ABCDEFGH")
            #expect(try Data(contentsOf: file) == bytes)
        }
        for bytes in [Data([1, UInt8(xml.count - 1), UInt8(packed.count)]) + packed, Data([0, 0x81, 0x80, 0x40]), Data([1, 50, 100]), Data([1, 50, 1, 0]), Data(repeating: 0xff, count: 10), Data("<Document><DocumentId>BAD</DocumentId></Document>".utf8)] {
            try bytes.write(to: file)
            #expect(throws: (any Error).self) { try ProjectDocument.documentUniqueID(contentsOf: file) }
        }
    }
}

extension ProjectWritingTests {
    @Test func nonASCIIPathsUseOriginalBOMEncoding() throws {
        for bom in [false, true] {
            let prefix = bom ? Data([239, 187, 191]) : Data()
            let bytes = prefix + Data("[Design]\r\nVersion=1.0\r\n".utf8)
            let project = try ProjectDocument(data: bytes).addingDocument(path: "Schéma.SchDoc")
            let output = project.preservingData(), encoding: String.Encoding = bom ? .utf8 : .windowsCP1252
            #expect(output.starts(with: [239, 187, 191]) == bom)
            #expect(output.range(of: try #require("Schéma.SchDoc".data(using: encoding))) != nil)
            #expect(try ProjectDocument(data: output).sections.first { $0.name == "Document1" }?.value("DocumentPath") == "Schéma.SchDoc")
            #expect(try project.removingDocument(section: "Document1").preservingData() == bytes)
            if !bom { #expect(throws: (any Error).self) { try project.addingDocument(path: "日本.SchDoc") } }
        }
        #expect(try ProjectDocument.newProject().preservingData().starts(with: [239, 187, 191]))
    }
}

extension ProjectWritingTests {
    @Test func ambiguousNoBOMPathPreservesCP1252Filename() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let filename = "Âµ.SchDoc", file = folder.appendingPathComponent(filename)
        try Data().write(to: file)
        let bytes = Data("[Design]\r\n[Document1]\r\nDocumentPath=".utf8) + Data([0xC2, 0xB5]) + Data(".SchDoc\r\n".utf8)
        let added = try ProjectDocument(data: Data("[Design]\r\n".utf8)).addingDocument(path: filename)
        #expect(added.preservingData().range(of: Data("DocumentPath=".utf8) + Data([0xC2, 0xB5]) + Data(".SchDoc".utf8)) != nil)
        #expect(try ProjectDocument(data: added.preservingData()).resolveDocuments(relativeTo: folder).first?.candidates.map { URL(filePath: $0).lastPathComponent } == [filename])
        let project = try ProjectDocument(data: bytes)
        #expect(project.sections[1].value("DocumentPath") == filename)
        let edited = try project.addingDocument(path: "Second.SchDoc")
        let reopened = try ProjectDocument(data: edited.preservingData())
        #expect(!edited.preservingData().starts(with: [239, 187, 191]))
        #expect(reopened.resolveDocuments(relativeTo: folder).first?.candidates.map { URL(filePath: $0).lastPathComponent } == [filename])
        #expect(try reopened.removingDocument(section: "Document2").preservingData() == bytes)
        let utf8 = try ProjectDocument(data: Data([239, 187, 191]) + bytes)
        #expect(utf8.sections[1].value("DocumentPath") == "µ.SchDoc")
        #expect(throws: (any Error).self) { try ProjectDocument(data: Data([239, 187, 191]) + Data("[Design]\nInvalid=".utf8) + Data([0xE9])) }
    }
}
