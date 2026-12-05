import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumSession

/// Show in Library's resolver over generated libraries: a SchLib symbol (and, for the PCB, its footprint in a PcbLib), an IntLib
/// row, a DbLib row, and each refusal (library missing, symbol gone, no source recorded).
@Test func showInLibraryResolvesEachSourceKindAndSaysWhatIsMissing() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try LibraryFixture.schematic(unknown: false).write(to: folder.appending(path: "L.SchLib"))
    try LibraryFixture.pcb().write(to: folder.appending(path: "F.PcbLib"))
    // Not read by the resolver: an IntLib or DbLib row is checked by the opened tab.
    try Data().write(to: folder.appending(path: "I.IntLib")); try Data().write(to: folder.appending(path: "D.DbLib"))
    let parts: [(String, String)] = [("U1", "|SOURCELIBRARYNAME=l.schlib|LIBREFERENCE=Symbol"), ("U2", "|SOURCELIBRARYNAME=I.IntLib|LIBREFERENCE=Sym|DESIGNITEMID=Comp"),
                                     ("U3", "|SOURCELIBRARYNAME=D.DbLib|LIBREFERENCE=CAP|DATABASETABLENAME=Parts|DESIGNITEMID=CAP-1"),
                                     ("U4", "|SOURCELIBRARYNAME=Missing.SchLib|LIBREFERENCE=R"), ("U5", "|SOURCELIBRARYNAME=L.SchLib|LIBREFERENCE=Gone"), ("U6", "|LIBREFERENCE=R")]
    var records = ["|RECORD=31"]
    for (designator, keys) in parts {
        let owner = records.count
        records += ["|RECORD=1|UNIQUEID=\(designator)AAAAAA" + keys, "|RECORD=34|OWNERINDEX=\(owner)|TEXT=\(designator)"]
        if designator == "U1" { records += ["|RECORD=44|OWNERINDEX=\(owner)", "|RECORD=45|OWNERINDEX=\(owner + 2)|MODELNAME=Footprint|MODELTYPE=PCBLIB|ISCURRENT=T"] }
    }
    try schematicFixture(records).write(to: folder.appending(path: "S.SchDoc"))
    let documents = ["S.SchDoc", "L.SchLib", "F.PcbLib", "I.IntLib", "D.DbLib"].enumerated().map { "[Document\($0 + 1)]\nDocumentPath=\($1)\n" }.joined()
    try Data(("[Design]\n" + documents).utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore()), sheet = folder.appending(path: "S.SchDoc").path
    let schematic = await (try project.sheetEditor(at: sheet)).current.document.schematic
    func id(_ designator: String) throws -> SchematicNodeID { try #require(SchematicObjects(schematic).components.first { $0.designator == designator }?.id) }
    func file(_ source: LibrarySource) -> String { source.url.lastPathComponent }

    let symbol = try await project.librarySource(sheet: sheet, part: id("U1"))
    #expect(file(symbol) == "L.SchLib" && symbol.table == nil && symbol.name == "Symbol" && symbol.installed == nil)
    let footprint = try await project.librarySource(sheet: sheet, part: id("U1"), footprint: true)
    #expect(file(footprint) == "F.PcbLib" && footprint.table == nil && footprint.name == "Footprint")
    let integrated = try await project.librarySource(sheet: sheet, part: id("U2"))
    #expect(file(integrated) == "I.IntLib" && integrated.table == "Components" && integrated.name == "Comp")
    // A DbLib row holds the footprint too: the PCB's Show in Library opens the same row.
    for pcb in [false, true] {
        let row = try await project.librarySource(sheet: sheet, part: id("U3"), footprint: pcb)
        #expect(file(row) == "D.DbLib" && row.table == "Parts" && row.name == "CAP-1")
    }
    for (designator, reason) in [("U4", "U4: Missing.SchLib is not in the project or Settings > Libraries."), ("U5", "U5: symbol Gone is not in L.SchLib."),
                                 ("U6", "U6: no source library is recorded.")] {
        await #expect(throws: CommandError.refused(reason: reason)) { try await project.librarySource(sheet: sheet, part: id(designator)) }
    }
}

/// The remaining resolver branches: a part whose source is a PcbLib, a library only installed in Settings > Libraries (a SchLib,
/// and a Local SQLite whose row is keyed by table and design item ID), and the refusals of a footprint gone, no design item ID
/// and no database table.
@Test func showInLibraryResolvesPcbLibInstalledAndSqliteSourcesAndRefuses() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), installed = folder.appending(path: "installed")
    try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try LibraryFixture.schematic(unknown: false).write(to: installed.appending(path: "I.SchLib"))
    try LibraryFixture.pcb().write(to: folder.appending(path: "F.PcbLib"))
    let catalog = try CatalogFixture.make(directory: installed)
    let parts: [(String, String)] = [("U1", "|SOURCELIBRARYNAME=F.PcbLib|LIBREFERENCE=Symbol"), ("U2", "|SOURCELIBRARYNAME=i.schlib|LIBREFERENCE=Symbol"),
                                     ("U3", "|SOURCELIBRARYNAME=catalog.sqlite|LIBREFERENCE=CAP|DATABASETABLENAME=Parts|DESIGNITEMID=DUP"),
                                     ("U4", "|SOURCELIBRARYNAME=catalog.sqlite|LIBREFERENCE=CAP|DATABASETABLENAME=Parts"),
                                     ("U5", "|SOURCELIBRARYNAME=catalog.sqlite|LIBREFERENCE=CAP|DESIGNITEMID=DUP"),
                                     ("U6", "|SOURCELIBRARYNAME=I.SchLib|LIBREFERENCE=Gone")]
    var records = ["|RECORD=31"]
    for (designator, keys) in parts {
        let owner = records.count
        records += ["|RECORD=1|UNIQUEID=\(designator)AAAAAA" + keys, "|RECORD=34|OWNERINDEX=\(owner)|TEXT=\(designator)"]
        // U1's footprint is in the PcbLib; U6's is nowhere.
        if designator == "U1" || designator == "U6" {
            records += ["|RECORD=44|OWNERINDEX=\(owner)", "|RECORD=45|OWNERINDEX=\(owner + 2)|MODELNAME=\(designator == "U1" ? "Footprint" : "Gone")|MODELTYPE=PCBLIB|ISCURRENT=T"]
        }
    }
    try schematicFixture(records).write(to: folder.appending(path: "S.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=S.SchDoc\n[Document2]\nDocumentPath=F.PcbLib\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let store = DocumentStore(), schlib = RegisteredLibrary(id: UUID(), kind: .schlib, enabled: true, locations: [.source: installed.appending(path: "I.SchLib").path])
    let sqlite = RegisteredLibrary(id: UUID(), kind: .sqlite, enabled: true, locations: [.source: catalog.path, .libraryRoot: installed.path])
    await store.setInstalledCatalogs([ResolvedLibraryLocations(library: schlib, urls: [.source: installed.appending(path: "I.SchLib")], unavailable: []),
                                      ResolvedLibraryLocations(library: sqlite, urls: [.source: catalog, .libraryRoot: installed], unavailable: [])])
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: store), sheet = folder.appending(path: "S.SchDoc").path
    let schematic = await (try project.sheetEditor(at: sheet)).current.document.schematic
    func id(_ designator: String) throws -> SchematicNodeID { try #require(SchematicObjects(schematic).components.first { $0.designator == designator }?.id) }

    let footprint = try await project.librarySource(sheet: sheet, part: id("U1"))
    #expect(footprint.url.lastPathComponent == "F.PcbLib" && footprint.table == nil && footprint.name == "Footprint" && footprint.installed == nil)
    let symbol = try await project.librarySource(sheet: sheet, part: id("U2"))
    #expect(symbol.url.lastPathComponent == "I.SchLib" && symbol.installed == schlib.id && symbol.name == "Symbol")
    let row = try await project.librarySource(sheet: sheet, part: id("U3"))
    #expect(row.url == catalog && row.installed == sqlite.id && row.table == "Parts" && row.name == "DUP")
    for (designator, reason) in [("U4", "U4: no design item ID is recorded for catalog.sqlite."), ("U5", "U5: no database table is recorded for catalog.sqlite."),
                                 ("U6", "U6: symbol Gone is not in I.SchLib.")] {
        await #expect(throws: CommandError.refused(reason: reason)) { try await project.librarySource(sheet: sheet, part: id(designator)) }
    }
    await #expect(throws: CommandError.refused(reason: "U6: footprint Gone is not in the project's or the installed PcbLibs.")) {
        try await project.librarySource(sheet: sheet, part: id("U6"), footprint: true)
    }
}
