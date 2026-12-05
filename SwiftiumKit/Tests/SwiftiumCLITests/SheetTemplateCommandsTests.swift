#if os(macOS)
import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class SheetTemplateCLIMarker {}
@Suite struct SheetTemplateCommandsTests {
    @Test func generateReplaceApplyAndRefusals() throws {
        let folder = Corpus.package.appending(path: ".build/sheet-template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: SheetTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let template = folder.appending(path: "T.SchDot"), sheet = folder.appending(path: "Top.SchDoc")
        let made = try run(["sheet-template", "generate", template.path, "--company", "ACME", "--size", "A3", "--portrait", "--fields", "title,sheet", "--font", "system", "--json"])
        #expect(made == (0, "{\"created\":\"\(template.path)\"}\n"))
        var reopened = try SchematicDocument(contentsOf: template).schematic
        func labels() -> [String] { reopened.drawingOrder.compactMap { reopened.nodes[$0] }.filter { $0.record == .label }.compactMap { $0.properties["TEXT"] } }
        let root = reopened.nodes[reopened.drawingOrder[0]]!
        #expect(root.properties["SHEETSTYLE"] == "1" && root.properties["WORKSPACEORIENTATION"] == "1")
        #expect(labels().contains("=Title") && labels().contains("ACME") && !labels().contains("=Author"))
        // An existing destination is refused (exit 1, bytes kept) until --replace.
        let bytes = try Data(contentsOf: template)
        #expect(try run(["sheet-template", "generate", template.path, "--company", "Other"]).status == 1)
        #expect(try Data(contentsOf: template) == bytes)
        #expect(try run(["sheet-template", "generate", template.path, "--company", "Other", "--replace"]).status == 0)
        reopened = try SchematicDocument(contentsOf: template).schematic
        #expect(labels().contains("Other") && labels().contains("=Author"))
        #expect(try run(["sheet-new", sheet.path, "--template", template.path]).status == 0)
        let created = try SchematicDocument(contentsOf: sheet).schematic
        #expect(created.nodes[created.drawingOrder[0]]?.properties["TEMPLATEFILENAME"] == "T.SchDot")
        #expect(created.drawingOrder.filter { created.nodes[$0]?.record == .template }.count == 1)
        // Unknown values: fields and sizes exit 1, a bad font or flag 64, a missing action 64.
        #expect(try run(["sheet-template", "generate", folder.appending(path: "X.SchDot").path, "--fields", "nope"]).status == 1)
        #expect(try run(["sheet-template", "generate", folder.appending(path: "X.SchDot").path, "--size", "A9"]).status == 1)
        #expect(try run(["sheet-template", "generate", folder.appending(path: "X.SchDot").path, "--font", "comic"]).status == 64)
        #expect(try run(["sheet-template", "generate", folder.appending(path: "X.SchDot").path, "--bogus"]).status == 64)
        #expect(try run(["sheet-template", template.path]).status == 64)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "X.SchDot").path))
    }
}
#endif
