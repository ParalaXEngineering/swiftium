#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class BomDocCLIMarker {}
@Suite struct BomDocCLITests {
    @Test func bomSetSplicesTheTwoKeysAndRefusesTheRest() throws {
        let folder = Corpus.package.appending(path: ".build/bomdoc-set-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.BomDoc")
        func text(_ currency: String, _ quantity: String) -> Data {
            ("|RECORD=BOM|VERSION=2|DATE=01.01.2024|CURRENCY=\(currency)|PRODUCTIONQUANTITY=\(quantity)\n|RECORD=Catalog|DBLINKFILEPATH=\n"
                + "|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R1|DESCRIPTION=two\nlines|NOTE=|LINENUMBER=2|CUSTOMPARAMETERS=\n"
                + "|RECORD=PartChoiceGroups|GROUPBYFIELDCOUNT=0\n").data(using: .windowsCP1252)!
        }
        try text("USD", "1").write(to: file)
        let command = ["bom", "set", file.path]
        let result = try run(command + ["--currency", "EUR", "--production-quantity", "10", "--json"])
        #expect(result.status == 0, "\(result.out)")
        #expect(try Data(contentsOf: file) == text("EUR", "10"))
        let saved = try Data(contentsOf: file)
        for flags in [["--custom-parameters", "x"], ["--currency", "eur"], ["--production-quantity", "0"], ["--note", "0=x"],
                      ["--line-number", "0=1"], ["--currency"], []] {
            #expect(try run(command + flags).status != 0, "\(flags)")
            #expect(try Data(contentsOf: file) == saved)
        }
        let missing = folder.appending(path: "New.BomDoc")
        #expect(try run(["bom", "set", missing.path, "--currency", "EUR"]).status != 0)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test func bomSetAddsPinsAndRemovesAManualSolutionOnALine() throws {
        let folder = Corpus.package.appending(path: ".build/bomdoc-set-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.BomDoc")
        let original = Data(("|RECORD=BOM|VERSION=6|CURRENCY=USD|PRODUCTIONQUANTITY=1\r\n|RECORD=Catalog|DBLINKFILEPATH=\r\n"
            + "|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R1|LINENUMBER=2|CUSTOMPARAMETERS=\r\n|RECORD=PartChoiceGroups|GROUPBYFIELDCOUNT=0\r\n").utf8)
        try original.write(to: file)
        let command = ["bom", "set", file.path, "--line", "2"]
        let added = try run(command + ["--add-manual-solution", "manufacturer=Acme,mpn=X-1,supplier=Shop,sku=S-1,price=0.5", "--default-solution", "0", "--json"])
        #expect(added.status == 0, "\(added.out)")
        let item = ActiveBom(data: try Data(contentsOf: file)).items[0]
        #expect(item.isManual(0) && item.defaultChoice == 0 && item.choice("SUPPLIERPARTNO") == "S-1" && item.choice("BESTUNITPRICE") == "0.5")
        let saved = try Data(contentsOf: file)
        for flags in [["--remove-solution", "0"], ["--line", "9", "--remove-solution", "0"], ["--line", "R1", "--remove-solution", "0"],
                      ["--line", "2", "--custom", "A=1"], ["--line", "2", "--add-manual-solution", "mpn=X"], ["--line", "2", "--add-manual-solution", "manufacturer=A,mpn=X,price=1.5x"],["--line", "2", "--default-solution", "x"]] {
            #expect(try run(["bom", "set", file.path] + flags).status != 0, "\(flags)")
            #expect(try Data(contentsOf: file) == saved)
        }
        #expect(try run(command + ["--remove-solution", "0"]).status == 0)
        #expect(try Data(contentsOf: file) == original)
    }
    private func run(_ args: [String]) throws -> TestProcess.Result {
        try TestProcess.run(Bundle(for: BomDocCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"), args, mergeStandardError: true)
    }
}
#endif
