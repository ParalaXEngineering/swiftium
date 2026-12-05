import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct NoERCPropertiesTests {
    private let context = LibraryPropertyContext(unit: .mil, locale: Locale(identifier: "en_US_POSIX"))
    private let record = "|RECORD=22|Symbol=Thin Cross|IsActive=T|SuppressAll=T|ErrorKindSetToSuppress=\"Nets with no driving source\"|ConnectionPairsToSuppress=SEU_UNC|COLOR=255"

    @Test(arguments: [("Symbol", "Triangle", "Symbol", "Triangle"), ("Active", "No", "IsActive", "F"),
                      ("Suppress", "Specific violations", "SuppressAll", "F"),
                      ("Suppressed violations", "Nets with only one pin", "ErrorKindSetToSuppress", "\"Nets with only one pin\""),
                      ("Connection pairs", "PNB_PNR", "ConnectionPairsToSuppress", "PNB_PNR"),
                      ("Suppressed violations", "", "ErrorKindSetToSuppress", ""), ("Connection pairs", "", "ConnectionPairsToSuppress", "")])
    func editSaveReopenAndUndo(field: String, value: String, key: String, expected: String) async throws {
        let folder = Corpus.package.appending(path: ".build/q1-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "S.SchDoc"), bytes = schematicFixture(["|RECORD=31", record])
        try bytes.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path), sheet = await editor.current.document.schematic
        let id = sheet.drawingOrder[1]
        let edits = try SheetInteraction.properties([id], in: sheet, fields: [field: value], context: context)
        _ = try await editor.apply(edits, base: await editor.current.token)
        #expect(await editor.state().dirty)
        _ = try await editor.undo(); #expect(await !editor.state().dirty)
        _ = try await editor.redo()
        let output = folder.appending(path: "Edited.SchDoc")
        try await editor.save(to: output)
        let reopened = try SchematicDocument(contentsOf: output), node = try #require(reopened.schematic.nodes[reopened.schematic.drawingOrder[1]])
        #expect(node.properties[key.uppercased()] == expected)
        let stream = try #require(reopened.streams.first { $0.path.lowercased() == "fileheader" })
        let text = String(decoding: stream.data, as: UTF8.self)
        #expect(text.contains("|\(key)=\(expected)"))
        #expect(text.components(separatedBy: "|\(key)=").count == 2)
        #expect(!text.contains("|\(key.uppercased())="))
        let original = try SchematicDocument(data: bytes), originalStream = try #require(original.streams.first { $0.path.lowercased() == "fileheader" })
        let originalText = String(decoding: originalStream.data[originalStream.records[2].dropFirst(4)], as: UTF8.self)
        let before = try #require(sheet.nodes[id]?.properties[key.uppercased()])
        let payload = String(decoding: stream.data[stream.records[2].dropFirst(4)], as: UTF8.self)
        // The shared preserving writer appends a changed property after untouched tokens.
        let kept = originalText.replacingOccurrences(of: "|\(key)=\(before)", with: "").trimmingCharacters(in: .controlCharacters)
        #expect(payload == kept + "|\(key)=\(expected)\0")
        // Save-as does not change the original source; undo must return to its exact clean bytes.
        _ = try await editor.undo()
        let undo = folder.appending(path: "Undo.SchDoc"); try await editor.save(to: undo)
        #expect(try Data(contentsOf: undo) == bytes)
        await project.close()
    }

    @Test func nativeCorpusUsesQuotedViolationNames() throws {
        let file = try Corpus.removed("odriverobotics_ODriveHardware/v3/Top.SchDoc")
        let native = try SchematicDocument(contentsOf: file)
        let token = "|ERRORKINDSETTOSUPPRESS=\"Nets with no driving source\""
        #expect(native.streams.contains { String(decoding: $0.data, as: UTF8.self).contains(token) })
        var object = LibraryObject(.node(.altiumDefault(.noERC)))
        try LibraryProperties.set("Suppressed violations", "Nets with no driving source", in: &object, context)
        guard case let .node(node) = object.primitive else { Issue.record("Expected node"); return }
        #expect(node.properties["ERRORKINDSETTOSUPPRESS"] == "\"Nets with no driving source\"")
    }

    /// Altium 26.1.1 Error Reporting rows: every listed name is one of them or a Swiftium-only check.
    private static let altium74 = Set("""
        Bus indices out of range|Bus range syntax errors|Illegal bus range values|Mismatched bus label ordering|Mismatched bus widths|Mismatched Bus/Wire object on Wire/Bus|Mixed generic and numeric bus labeling|\
        Component has been deleted|Component Implementations with invalid pin mappings|Component revision has inapplicable state|Component revision is Out of Date|Components containing duplicate sub-parts|Components with duplicate pins|Duplicate Part Designators|Extra pin found in component display mode|Generic Component|Mismatched hidden pin connections|Mismatched pin visibility|Missing Component Models|Missing pin found in component display mode|Sheet Symbol with duplicate entries|Sheet Symbols with duplicated indexes|Un-Designated parts requiring annotation|Unused sub-part in component|\
        Ambiguous Device Sheet Path Resolution|Circular Document Dependency|Missing child sheet for sheet symbol|Multiple Top-Level Documents|Port not linked to parent sheet symbol|Sheet Entry not linked to child sheet|Sheet Names Clash|\
        Conflicting Harness Definition|Harness Connector Type Syntax Error|Invalid Connection to a Harness Connector|Missing Harness Type on Harness|Multiple Harness Types on Harness|Unconnected Harness Entry|Unknown Harness Type|\
        Adding hidden net to sheet|Adding Items from hidden net to net|Bus Object on a Harness|Differential Pair Net Connection Polarity Inversed|Differential Pair Net Unconnected To Differerential Pair Pin|Differential Pair Unproperly Connected to Device|Duplicate Nets|External and Schematic Net Names are Unsynchronized|Floating net labels|Floating power objects|Global Power-Object scope changes|Harness Object on a Bus|Harness Object on a Wire|Missing Negative Net in Differential Pair|Missing Positive Net in Differential Pair|Net Parameters with no name|Net Parameters with no value|Nets containing floating input pins|Nets containing multiple similar objects|Nets with multiple names|Nets with no driving source|Nets with only one pin|Nets with possible connection problems|Port with no matching ports|Same Net used in Multiple Differential Pairs|Sheets containing duplicate ports|Unconnected objects in net|Unconnected wires|\
        Duplicated project files|Fail to add alternate item|Floating Directive Object|Incorrect link in project variant|Object not completely within sheet boundaries|Off-grid object|\
        Same parameter containing different types|Same parameter containing different values
        """.split(separator: "|").map(String.init))

    @Test func everyListedViolationIsAltiumRowOrMarkedSwiftiumOnly() {
        #expect(Self.altium74.count == 74)
        for option in NoERCProperties.violations {
            if option.group == NoERCProperties.swiftiumOnlyGroup { #expect(!Self.altium74.contains(option.value), "\(option.value)") } else { #expect(Self.altium74.contains(option.value), "\(option.value)") }
        }
        #expect(NoERCProperties.violations.filter { $0.group != NoERCProperties.swiftiumOnlyGroup }.count == 74)
        #expect(NoERCProperties.violations.suffix(NoERCProperties.swiftiumOnly.count).allSatisfy { $0.group == NoERCProperties.swiftiumOnlyGroup && $0.checkedBySwiftium })
        #expect(ProjectERCOptions.violations.allSatisfy { Self.altium74.contains($0.name) })
    }

    @Test func legacyNamesSelectAndClear() throws {
        let options = NoERCProperties.violations
        let stored = "\"Duplicate sheet symbol names\",\"floating no erc\""
        #expect(NoERCProperties.selected(stored, options) == "Sheet Names Clash,Floating Directive Object")
        #expect(NoERCProperties.selected("\"Global Power Object Scope Changes\"", options) == "Global Power-Object scope changes")
        // Unchanged selection keeps the stored bytes; clearing one drops its legacy alias; keeping one writes no second copy.
        #expect(try NoERCProperties.replacing(stored, with: "Sheet Names Clash,Floating Directive Object", options: options, quoted: true) == stored)
        #expect(try NoERCProperties.replacing(stored, with: "Sheet Names Clash", options: options, quoted: true) == "\"Duplicate sheet symbol names\"")
        #expect(try NoERCProperties.replacing(stored, with: "", options: options, quoted: true) == "")
        #expect(try NoERCProperties.replacing("\"Duplicate sheet symbol names\"", with: "Sheet Names Clash,Off-grid object", options: options, quoted: true) == "\"Duplicate sheet symbol names\",\"Off-grid object\"")
    }

    @Test func choicesMetadataMixedValuesAndUnknownPreservation() throws {
        let doc = try SchematicDocument(data: schematicFixture(["|RECORD=31", record.replacingOccurrences(of: "=SEU_UNC", with: "=SEU_UNC,FUTURE_PAIR")]))
        var node = doc.schematic.nodes[doc.schematic.drawingOrder[1]]!
        node.properties["ERRORKINDSETTOSUPPRESS"] = "\"NETS WITH NO DRIVING SOURCE\", \"Future rule\""
        var object = LibraryObject(.node(node))
        let rows = LibraryProperties.fields(object, context), violations = try #require(rows.first { $0.key == "Suppressed violations" })
        guard case let .multiChoice(names) = violations.kind else { Issue.record("Expected multiChoice"); return }
        #expect(Set(names.map { $0.lowercased() }).count == names.count)
        #expect(ProjectERCOptions.violations.allSatisfy { names.contains($0.name) })
        #expect(violations.options.first { $0.value == "Nets with only one pin" }?.checkedBySwiftium == true)
        #expect(violations.options.first { $0.value == "Nets with no driving source" }?.checkedBySwiftium == true)
        #expect(violations.options.first { $0.value == "Nets with possible connection problems" }?.checkedBySwiftium == false)
        #expect(violations.options.first { $0.value == "Unconnected objects in net" }?.checkedBySwiftium == true)
        #expect(violations.options.allSatisfy { !$0.group.isEmpty })
        #expect(rows.first { $0.key == "Connection pairs" }?.options.last?.caption == "Unspecified Sheet Entry – Unconnected")
        try LibraryProperties.set("Suppressed violations", "Nets with no driving source,Nets with only one pin", in: &object, context)
        try LibraryProperties.set("Connection pairs", "SEO_UNC", in: &object, context)
        guard case let .node(changed) = object.primitive else { Issue.record("Expected node"); return }
        #expect(changed.properties["ERRORKINDSETTOSUPPRESS"] == "\"NETS WITH NO DRIVING SOURCE\", \"Future rule\",\"Nets with only one pin\"")
        #expect(changed.properties["CONNECTIONPAIRSTOSUPPRESS"] == "FUTURE_PAIR,SEO_UNC")
        let other = try #require(LibraryProperties.fields(object, context).first { $0.key == "Other stored suppressions" })
        #expect(!other.editable && other.value == " \"Future rule\",FUTURE_PAIR")
        let mixed = LibraryProperties.fields([LibraryObject(.node(node)), object], context)
        #expect(mixed.first { $0.key == "Suppressed violations" }?.mixed == true)
        #expect(mixed.first { $0.key == "Suppressed violations" }?.editable == true)
        #expect(throws: CommandError.self) { try LibraryProperties.set("Connection pairs", "NEW_CODE", in: &object, context) }
    }

    @Test func unchangedDefaultsAndEmptySpecificListsKeepNativeKeys() throws {
        var object = LibraryObject(.node(.altiumDefault(.noERC))), original = object
        try LibraryProperties.set(["Symbol": "Thin Cross", "Active": "Yes", "Suppress": "All violations", "Suppressed violations": "", "Connection pairs": ""], in: &object, context)
        #expect(object == original)
        try LibraryProperties.set("Suppress", "Specific violations", in: &object, context)
        guard case let .node(node) = object.primitive else { Issue.record("Expected node"); return }
        #expect(node.properties["SUPPRESSALL"] == "F")
        #expect(node.properties["ERRORKINDSETTOSUPPRESS"] == nil && node.properties["CONNECTIONPAIRSTOSUPPRESS"] == nil)
        var stored = node
        stored.properties["ERRORKINDSETTOSUPPRESS"] = "\"Future rule,Nets with only one pin\",\"Nets with only one pin\""
        object = LibraryObject(.node(stored))
        try LibraryProperties.set("Suppressed violations", "", in: &object, context)
        guard case let .node(kept) = object.primitive else { Issue.record("Expected node"); return }
        #expect(kept.properties["ERRORKINDSETTOSUPPRESS"] == "\"Future rule,Nets with only one pin\"")
        original = object
        try LibraryProperties.set(["Suppressed violations": "", "Connection pairs": ""], in: &object, context)
        #expect(object == original)
    }
}
