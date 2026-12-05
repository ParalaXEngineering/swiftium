import AltiumFormats
import Foundation
import SwiftiumModel
@testable import SwiftiumSession
@testable import SwiftiumSQL
import Testing

/// A synthetic DbLib: a fake credential line, an unknown section, a CP1252 byte, and tables/mappings for every D1 edit.
enum DbLibEditFixture {
    static let text = """
        ; Synthetic DbLib
        [OutputDatabaseLinkFile]
        Version=1.1
        [DatabaseLinks]
        ConnectionString=Provider=SQLOLEDB;Password=x;Data Source=fixture.invalid;User ID=fixture-user
        AddMode=3
        RemoveMode=1
        UpdateMode=2
        [Table1]
        SchemaName=
        TableName=Parts
        Enabled=True
        UserWhere=0
        [Table2]
        TableName=Extras
        UserWhere=0
        [FieldMap1]
        Options=FieldName=Parts.MPN|TableNameOnly=Parts|FieldNameOnly=MPN|FieldType=0|ParameterName=MPN|AddMode=0|RemoveMode=0|UpdateMode=0
        [FieldMap2]
        Options=FieldName=Parts.Value|TableNameOnly=Parts|FieldNameOnly=Value|FieldType=1|ParameterName=Value|VisibleOnAdd=True|AddMode=0
        [FieldMap3]
        Options=FieldName=Parts.Symbol|TableNameOnly=Parts|FieldNameOnly=Symbol|FieldType=1|ParameterName=[Library Ref]
        [FieldMap4]
        Options=FieldName=Parts.Note|TableNameOnly=Parts|FieldNameOnly=Note|FieldType=1|ParameterName=Note
        [FieldMap5]
        Options=FieldName=Extras.Code|TableNameOnly=Extras|FieldNameOnly=Code|FieldType=0|ParameterName=Code
        [Vendor Notes]
        Comment=Caf\u{e9} kept as one CP1252 byte

        """
    /// The fixture in one byte layout: line ends, BOM (UTF-8) or CP1252, final newline.
    static func data(_ text: String = text, crlf: Bool = false, bom: Bool = false, finalNewline: Bool = true) -> Data {
        var body = finalNewline ? text : String(text.dropLast())
        if crlf { body = body.replacingOccurrences(of: "\n", with: "\r\n") }
        // A BOM means UTF-8 (the reader decodes it strictly), so the non-ASCII byte is then a two-byte sequence.
        return bom ? Data([0xef, 0xbb, 0xbf]) + Data(body.utf8) : body.data(using: .windowsCP1252)!
    }
    static let layouts: [(crlf: Bool, bom: Bool, finalNewline: Bool)] = [(false, false, true), (true, false, true), (true, true, false), (false, true, true), (false, false, false)]
    static func file(_ data: Data) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dblib-edit-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "Parts.DbLib"); try data.write(to: url); return url
    }
}

@Suite struct DbLibEditingTests {
    @Test func dbLibEditsSpliceExactlyTheEditedValues() throws {
        let cases: [(DbLibEdit, [(String, String)])] = [
            (.renameParameter(mapping: "FieldMap4", to: "Remark"), [("ParameterName=Note", "ParameterName=Remark")]),
            (.renameParameter(mapping: "fieldmap5", to: "MPN"), [("ParameterName=Code", "ParameterName=MPN")]),
            (.setVisibleOnAdd(mapping: "fieldmap2", false), [("VisibleOnAdd=True", "VisibleOnAdd=False")]),
            (.setVisibleOnAdd(mapping: "fieldmap4", true), [("ParameterName=Note", "ParameterName=Note|VisibleOnAdd=True")]),
            (.setTableEnabled(table: "table1", false), [("Enabled=True", "Enabled=False")]),
            (.setTableEnabled(table: "TABLE2", false), [("TableName=Extras\n", "TableName=Extras\nEnabled=False\n")]),
            (.setKeyField(table: "table1", mapping: "fieldmap4"), [("MPN|FieldType=0", "MPN|FieldType=1"), ("Note|FieldType=1", "Note|FieldType=0")]),
        ]
        for layout in DbLibEditFixture.layouts {
            let source = DbLibText(originalData: DbLibEditFixture.data(crlf: layout.crlf, bom: layout.bom, finalNewline: layout.finalNewline))
            for (edit, replacements) in cases {
                var expected = DbLibEditFixture.text
                for (old, new) in replacements {
                    #expect(expected.components(separatedBy: old).count == 2, "fixture substring \(old) must be unique")
                    expected = expected.replacingOccurrences(of: old, with: new)
                }
                let result = try DbLibCommand.verified(edit, to: source)
                #expect(result.text.originalData == DbLibEditFixture.data(expected, crlf: layout.crlf, bom: layout.bom, finalNewline: layout.finalNewline), "\(edit) \(layout)")
                #expect(result.changes.count == replacements.count)
                let definition = try DbLibReader.read(data: result.text.originalData)
                for change in result.changes { #expect((definition.tables + definition.mappings).first { $0.name == change.section }?.value(change.key) == change.new) }
                if case .setKeyField = edit {
                    #expect(definition.mappings.filter { $0.value("tablenameonly") == "Parts" && $0.value("fieldtype") == "0" }.map(\.name) == ["fieldmap4"])
                }
            }
        }
    }

    /// Remap, add and remove leave every other byte as read, in every layout, and reopen as exactly that mapping.
    @Test func dbLibFieldMapEditsArePreservingAndReopen() throws {
        let map2 = "[FieldMap2]\nOptions=FieldName=Parts.Value|TableNameOnly=Parts|FieldNameOnly=Value|FieldType=1|ParameterName=Value|VisibleOnAdd=True|AddMode=0\n"
        let added = "[FieldMap6]\nOptions=FieldName=Extras.Rating|TableNameOnly=Extras|FieldNameOnly=Rating|FieldType=1|ParameterName=Voltage|AddMode=0|RemoveMode=0|UpdateMode=0\n"
        let cases: [(DbLibEdit, (String) -> String)] = [
            (.remapField(mapping: "fieldmap4", column: "Remark"), { $0.replacingOccurrences(of: "FieldName=Parts.Note|TableNameOnly=Parts|FieldNameOnly=Note", with: "FieldName=Parts.Remark|TableNameOnly=Parts|FieldNameOnly=Remark") }),
            // A reserved mapping keeps its name and may read another column; so may the key.
            (.remapField(mapping: "fieldmap3", column: "Sym"), { $0.replacingOccurrences(of: "FieldName=Parts.Symbol|TableNameOnly=Parts|FieldNameOnly=Symbol", with: "FieldName=Parts.Sym|TableNameOnly=Parts|FieldNameOnly=Sym") }),
            (.remapField(mapping: "fieldmap1", column: "PartNo"), { $0.replacingOccurrences(of: "FieldName=Parts.MPN|TableNameOnly=Parts|FieldNameOnly=MPN", with: "FieldName=Parts.PartNo|TableNameOnly=Parts|FieldNameOnly=PartNo") }),
            (.addFieldMap(table: "table2", column: "Rating", parameter: "Voltage"), { $0.replacingOccurrences(of: "[Vendor Notes]", with: added + "[Vendor Notes]") }),
            (.removeFieldMap(mapping: "fieldmap2"), { $0.replacingOccurrences(of: map2, with: "").replacingOccurrences(of: "[FieldMap3]", with: "[FieldMap2]").replacingOccurrences(of: "[FieldMap4]", with: "[FieldMap3]").replacingOccurrences(of: "[FieldMap5]", with: "[FieldMap4]") }),
            (.removeFieldMap(mapping: "fieldmap4"), { $0.replacingOccurrences(of: "[FieldMap4]\nOptions=FieldName=Parts.Note|TableNameOnly=Parts|FieldNameOnly=Note|FieldType=1|ParameterName=Note\n", with: "").replacingOccurrences(of: "[FieldMap5]", with: "[FieldMap4]") }),
        ]
        for layout in DbLibEditFixture.layouts {
            let source = DbLibText(originalData: DbLibEditFixture.data(crlf: layout.crlf, bom: layout.bom, finalNewline: layout.finalNewline))
            for (edit, expected) in cases {
                let result = try DbLibCommand.verified(edit, to: source)
                let text = expected(DbLibEditFixture.text)
                #expect(text != DbLibEditFixture.text)
                #expect(result.text.originalData == DbLibEditFixture.data(text, crlf: layout.crlf, bom: layout.bom, finalNewline: layout.finalNewline), "\(edit) \(layout)")
            }
        }
        let source = DbLibText(originalData: DbLibEditFixture.data())
        let remapped = try DbLibReader.read(data: try DbLibCommand.verified(.remapField(mapping: "fieldmap4", column: "Remark"), to: source).text.originalData)
        #expect(remapped.mappings[3].value("fieldname") == "Parts.Remark" && remapped.mappings[3].value("fieldnameonly") == "Remark" && remapped.mappings[3].value("parametername") == "Note")
        let extended = try DbLibReader.read(data: try DbLibCommand.verified(.addFieldMap(table: "table1", column: "Sym", parameter: "[Footprint Ref 2]"), to: source).text.originalData)
        #expect(extended.mappings.count == 6 && extended.mappings[5].name == "fieldmap6" && extended.mappings[5].value("parametername") == "[Footprint Ref 2]" && extended.mappings[5].value("fieldtype") == "1")
        let shortened = try DbLibReader.read(data: try DbLibCommand.verified(.removeFieldMap(mapping: "fieldmap2"), to: source).text.originalData)
        #expect(shortened.mappings.map(\.name) == ["fieldmap1", "fieldmap2", "fieldmap3", "fieldmap4"] && shortened.mappings[1].value("parametername") == "[Library Ref]")
        // The section at the end of a file without a final line end: the file stays without one, the bytes before stay.
        let bare = DbLibEditFixture.text.replacingOccurrences(of: "[Vendor Notes]\nComment=Caf\u{e9} kept as one CP1252 byte\n", with: "")
        #expect(bare.hasSuffix("ParameterName=Code\n"))
        for crlf in [false, true] {
            let last = DbLibText(originalData: DbLibEditFixture.data(bare, crlf: crlf, finalNewline: false))
            let appended = try DbLibCommand.verified(.addFieldMap(table: "table2", column: "Rating", parameter: "Voltage"), to: last).text.originalData
            #expect(appended == DbLibEditFixture.data(bare + added, crlf: crlf, finalNewline: false))
            let removed = try DbLibCommand.verified(.removeFieldMap(mapping: "fieldmap4"), to: DbLibText(originalData: DbLibEditFixture.data(bare.replacingOccurrences(of: "[FieldMap5]\nOptions=FieldName=Extras.Code|TableNameOnly=Extras|FieldNameOnly=Code|FieldType=0|ParameterName=Code\n", with: ""), crlf: crlf)))
            #expect(!String(decoding: removed.text.originalData, as: UTF8.self).contains("Parts.Note") && removed.text.originalData.last == 0x0a)
        }
    }

    @Test func dbLibFieldMapEditsRefuseWhatWouldBreakTheMapping() throws {
        let source = DbLibText(originalData: DbLibEditFixture.data())
        let refused: [(DbLibEdit, String)] = [
            (.remapField(mapping: "fieldmap9", column: "X"), "no [fieldmap9]"), (.remapField(mapping: "fieldmap4", column: "Note"), "already reads"),
            (.remapField(mapping: "fieldmap4", column: "value"), "already reads field"), (.remapField(mapping: "fieldmap4", column: "A|B"), "printable ASCII"),
            (.remapField(mapping: "fieldmap4", column: "Caf\u{e9}"), "printable ASCII"), (.remapField(mapping: "fieldmap4", column: ""), "empty"),
            (.addFieldMap(table: "fieldmap1", column: "X", parameter: "X"), "no [fieldmap1]"), (.addFieldMap(table: "table1", column: "MPN", parameter: "X"), "already reads field"),
            (.addFieldMap(table: "table1", column: "X", parameter: "note"), "already uses parameter"), (.addFieldMap(table: "table1", column: "X", parameter: "[Library Ref]"), "already uses parameter"),
            (.addFieldMap(table: "table1", column: "X", parameter: "[Made Up]"), "reserved"), (.addFieldMap(table: "table1", column: "X", parameter: "[Footprint Ref x]"), "reserved"),
            (.removeFieldMap(mapping: "fieldmap1"), "key field"), (.removeFieldMap(mapping: "table1"), "no [table1]"),
            // What stays reserved: a bracketed parameter keeps its name and never becomes the key.
            (.renameParameter(mapping: "fieldmap3", to: "Symbol"), "reserved"), (.renameParameter(mapping: "fieldmap4", to: "[Library Ref]"), "reserved"), (.setKeyField(table: "table1", mapping: "fieldmap3"), "reserved"),
        ]
        for (edit, reason) in refused {
            #expect(throws: DbLibWriteError.self, "\(edit)") { try DbLibCommand.verified(edit, to: source) }
            do { _ = try source.applying(edit) } catch { #expect(error.description.contains(reason), "\(edit): \(error)") }
        }
        let unnumbered = DbLibText(originalData: DbLibEditFixture.data(DbLibEditFixture.text.replacingOccurrences(of: "[FieldMap5]", with: "[FieldMapX]")))
        #expect(throws: DbLibWriteError.self) { try unnumbered.applying(.addFieldMap(table: "table1", column: "X", parameter: "X")) }
    }

    @Test func dbLibEditsRefuseUnsupportedOrAmbiguousTargets() throws {
        let source = DbLibText(originalData: DbLibEditFixture.data())
        let refused: [DbLibEdit] = [
            .renameParameter(mapping: "fieldmap9", to: "X"), .renameParameter(mapping: "table1", to: "X"), .setTableEnabled(table: "fieldmap1", false),
            .renameParameter(mapping: "fieldmap4", to: "value"), .renameParameter(mapping: "fieldmap3", to: "Symbol"),
            .renameParameter(mapping: "fieldmap4", to: "Note"), .setVisibleOnAdd(mapping: "fieldmap2", true), .setVisibleOnAdd(mapping: "fieldmap4", false),
            .setTableEnabled(table: "table1", true), .setTableEnabled(table: "table2", true),
            .setKeyField(table: "table1", mapping: "fieldmap1"), .setKeyField(table: "table1", mapping: "fieldmap3"), .setKeyField(table: "table1", mapping: "fieldmap5"),
        ] + ["", "a|b", "a=b", "[Library Ref]", "a]", "tab\there", "two\nlines", "cr\r", " lead", "trail ", "Gr\u{fc}n"].map { .renameParameter(mapping: "fieldmap4", to: $0) }
        for edit in refused {
            do { _ = try DbLibCommand.verified(edit, to: source); Issue.record("accepted \(edit)") }
            catch {
                #expect(error is DbLibWriteError, "\(edit)")
                let reason = String(describing: error)
                #expect(!reason.contains("Password") && !reason.contains("fixture-user") && !reason.contains("Options="))
            }
        }
        // Duplicated sections or keys are ambiguous; a mapping without FieldType cannot become the key; a last line without a line end.
        let variants: [(String, String, DbLibEdit)] = [
            ("[Vendor Notes]", "[fieldmap4]\nOptions=FieldName=Parts.X|TableNameOnly=Parts|FieldType=1|ParameterName=X\n[Vendor Notes]", .renameParameter(mapping: "fieldmap1", to: "Y")),
            ("ParameterName=Note", "ParameterName=Note|parametername=Other", .renameParameter(mapping: "fieldmap4", to: "Y")),
            ("Enabled=True", "Enabled=True\nenabled=True", .setTableEnabled(table: "table1", false)),
            ("Note|FieldType=1|", "Note|", .setKeyField(table: "table1", mapping: "fieldmap4")),
            ("Comment=Caf\u{e9} kept as one CP1252 byte\n", "Comment=Caf\u{e9} kept as one CP1252 byte\n[Table3]\nTableName=Last", .setTableEnabled(table: "table3", false)),
        ]
        for (old, new, edit) in variants {
            let text = DbLibEditFixture.text.replacingOccurrences(of: old, with: new)
            #expect(text != DbLibEditFixture.text)
            _ = try DbLibReader.read(data: DbLibEditFixture.data(text))
            #expect(throws: DbLibWriteError.self, "\(edit)") { try DbLibCommand.verified(edit, to: DbLibText(originalData: DbLibEditFixture.data(text))) }
        }
    }

    /// B1906: the connection sheet's edit rewrites only the values of the keys the reader uses (a missing Initial Catalog is appended),
    /// in every byte layout; the password stays unless given, a given one is quoted as the reader takes it back; nothing prints it.
    @Test func dbLibConnectionEditSplicesOnlyTheConnectionValues() throws {
        let line = "ConnectionString=Provider=SQLOLEDB;Password=x;Data Source=fixture.invalid;User ID=fixture-user"
        for layout in DbLibEditFixture.layouts {
            let document = DbLibText(originalData: DbLibEditFixture.data(crlf: layout.crlf, bom: layout.bom, finalNewline: layout.finalNewline))
            #expect(try document.connectionFields() == .init(server: "fixture.invalid", database: "", user: "fixture-user"))
            func edited(_ replacement: String) -> Data {
                DbLibEditFixture.data(DbLibEditFixture.text.replacingOccurrences(of: line, with: replacement), crlf: layout.crlf, bom: layout.bom, finalNewline: layout.finalNewline)
            }
            let port = try DbLibCommand.verified(.setConnection(.init(server: "db.invalid", port: 1434, database: "parts", user: "fixture-user")), to: document)
            #expect(port.text.originalData == edited("ConnectionString=Provider=SQLOLEDB;Password=x;Data Source=db.invalid,1434;User ID=fixture-user;Initial Catalog=parts"))
            #expect(port.changes.map { [$0.section, $0.key, $0.old, $0.new] } == [["databaselinks", "connectionstring", "(hidden)", "(hidden)"]])
            #expect(try port.text.connectionFields() == .init(server: "db.invalid", port: 1434, database: "parts", user: "fixture-user"))
            #expect(try DbLibReader.read(data: port.text.originalData) == DbLibReader.read(data: document.originalData))
            let secret = DbLibConnectionFields(server: "fixture.invalid", database: "parts", user: "reader", password: "p;w\"d")
            let login = try DbLibCommand.verified(.setConnection(secret), to: document)
            #expect(login.text.originalData == edited("ConnectionString=Provider=SQLOLEDB;Password=\"p;w\"\"d\";Data Source=fixture.invalid;User ID=reader;Initial Catalog=parts"))
            let connection = try DatabaseLibrary.connection(in: login.text.originalData)
            #expect(connection.login.password == "p;w\"d" && connection.login.user == "reader" && connection.endpoint.port == 1433)
            #expect(!String(describing: DbLibEdit.setConnection(secret)).contains("p;w") && !String(reflecting: secret).contains("p;w"))
        }
        let document = try DbLibCommand.verified(.setConnection(.init(server: "fixture.invalid", database: "parts", user: "fixture-user")), to: DbLibText(originalData: DbLibEditFixture.data())).text
        let fields = try document.connectionFields()
        for (bad, reason) in [(fields, "unchanged"), (DbLibConnectionFields(server: "h\\SQLEXPRESS", port: 1434, database: "d", user: "u"), "named instance"),
                              (.init(server: "h,1", database: "d", user: "u"), "port has its own field"), (.init(server: "h", port: 0, database: "d", user: "u"), "1 to 65535"),
                              (.init(server: "h", database: "d", user: "u", password: "caf\u{e9}"), "printable ASCII"), (.init(server: " ", database: "d", user: "u"), "server is empty")] {
            do { _ = try document.applying(.setConnection(bad)); Issue.record("accepted \(reason)") } catch { #expect(String(describing: error).contains(reason)) }
        }
        let repeated = DbLibText(originalData: Data(DbLibEditFixture.text.replacingOccurrences(of: "User ID=fixture-user", with: "User ID=a;User ID=b").utf8))
        #expect(throws: DbLibWriteError.refused("the connection string repeats user id")) { try repeated.connectionFields() }
    }

    @Test func dbLibSessionRoundTripsUndoRedoSaveAndConflict() async throws {
        for layout in DbLibEditFixture.layouts {
            let original = DbLibEditFixture.data(crlf: layout.crlf, bom: layout.bom, finalNewline: layout.finalNewline)
            let url = try DbLibEditFixture.file(original)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let store = DocumentStore()
            let editor = try await store.dbLibEditor(at: url)
            #expect(try await store.dbLibEditor(at: url) === editor)
            let copy = url.deletingLastPathComponent().appending(path: "Copy.DbLib")
            try await editor.save(to: copy)
            #expect(try Data(contentsOf: copy) == original)
            try await editor.save()
            #expect(try Data(contentsOf: url) == original)
            _ = try await editor.apply([.init(.renameParameter(mapping: "fieldmap4", to: "Remark")), .init(.setKeyField(table: "table1", mapping: "fieldmap4"))], base: await editor.current.token)
            let edited = await editor.current.document.originalData
            let dirty = await editor.state().dirty
            #expect(edited != original && dirty)
            _ = try await editor.undo()
            let undone = await editor.state()
            #expect(undone.document.originalData == original && !undone.dirty)
            _ = try await editor.redo()
            #expect(await editor.current.document.originalData == edited)
            await #expect(throws: CommandError.self) { try await editor.apply([.init(.renameParameter(mapping: "fieldmap3", to: "X"))], base: await editor.current.token) }
            try await editor.save()
            let saved = await editor.state()
            #expect(try Data(contentsOf: url) == edited && !saved.dirty)
            let reopened = try DbLibReader.read(url)
            #expect(reopened.mappings.first { $0.name == "fieldmap4" }?.value("parametername") == "Remark")
            #expect(try await editor.definition() == reopened)
            _ = try await editor.apply([.init(.setTableEnabled(table: "table2", false))], base: await editor.current.token)
            try original.write(to: url)
            await #expect(throws: CommandError.self) { try await editor.save() }
            #expect(try Data(contentsOf: url) == original)
            _ = try await editor.discard()
            let token = try await editor.reserveClose()
            try await editor.completeClose(token)
            let fresh = try await store.dbLibEditor(at: url), freshState = await fresh.state()
            #expect(fresh !== editor && !freshState.dirty && freshState.document.originalData == original)
            _ = try await fresh.apply([.init(.setTableEnabled(table: "table2", false))], base: freshState.version)
            #expect(try await store.dbLibEditor(at: url) === fresh)
        }
    }
}

/// L6b review: holders of the shared DbLib editor (tabs, every window) are counted in the store. A close reserves the editor
/// only for its last holders, a concurrent close of the other holder refuses until it ends, an open waits for a pending close
/// (never joining an editor it ends), and a holder that goes away leaves unsaved edits for the next open.
@Test func dbLibStoreReservesSharedEditorForItsLastHoldersOnly() async throws {
    let original = DbLibEditFixture.data()
    let url = try DbLibEditFixture.file(original)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = DocumentStore(), a = DocumentStore.Owner.make(), b = DocumentStore.Owner.make()
    let editor = try await store.dbLibEditor(at: url, for: a)
    #expect(try await store.dbLibEditor(at: url, for: b) === editor)
    _ = try await editor.apply([.init(.setTableEnabled(table: "table2", false))], base: await editor.current.token)
    let first = try await store.reserveDbLibClose(owners: [a])
    #expect(first.items.isEmpty)
    await #expect(throws: CommandError.self) { try await store.reserveDbLibClose(owners: [b]) }
    try await store.commitDbLibClose(first)
    let last = try await store.reserveDbLibClose(owners: [b])
    let closeDirty = await editor.closeDirty
    #expect(last.items.count == 1 && last.items.first?.editor === editor && closeDirty)
    let d = DocumentStore.Owner.make()
    let opening = Task { try await store.dbLibEditor(at: url, for: d) }
    try await Task.sleep(for: .milliseconds(50))
    _ = try await editor.discardClose(try #require(last.items.first).token)
    try await store.commitDbLibClose(last)
    let fresh = try await opening.value, freshState = await fresh.state()
    #expect(fresh !== editor && !freshState.dirty)
    #expect(try Data(contentsOf: url) == original)
    // Its holder goes away with an unsaved edit: the edit stays (quit warns) for the next open; a clean editor is dropped.
    _ = try await fresh.apply([.init(.setTableEnabled(table: "table1", false))], base: freshState.version)
    await store.releaseDbLibEditors(for: d)
    #expect(await store.hasOrphanedEditingWork())
    let e = DocumentStore.Owner.make()
    #expect(try await store.dbLibEditor(at: url, for: e) === fresh)
    _ = try await fresh.undo()
    await store.releaseDbLibEditors(for: e)
    #expect(!(await store.hasOrphanedEditingWork()))
    #expect(try await store.dbLibEditor(at: url, for: DocumentStore.Owner.make()) !== fresh)
}
