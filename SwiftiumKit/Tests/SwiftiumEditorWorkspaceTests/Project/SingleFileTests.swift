import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

/// File > Open of a lone SchDoc, ASCII and binary PcbDoc, SchLib and PcbLib: each becomes a free document (a one-file project) with its tab,
/// loaded through the project session (a SchDoc is compiled and published like a project's); opening it again reuses it.
@MainActor @Test func aLoneDocumentOpensAsAOneFileProject() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func le(_ value: Int, _ size: Int = 4) -> [UInt8] { (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    func name(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + [UInt8(text.utf8.count)] + Array(text.utf8) }
    let records = ["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=R1"]
    try Data(("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n" + records.joined(separator: "\n") + "\n").utf8)
        .write(to: folder.appending(path: "A.SchDoc"))
    try Data("|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n".utf8)
        .write(to: folder.appending(path: "B.PcbDoc"))
    let track = [UInt8(1), 0x0C, 0] + [UInt8](repeating: 0xFF, count: 10) + [100, 200, 300, 400, 50].flatMap { le($0) }
    try Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top")), ("Tracks6/Data", [4] + le(track.count) + track)]).bytes)
        .write(to: folder.appending(path: "C.PcbDoc"))
    try Data(TestCFB([("FileHeader", props("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=Foo")),
                      ("Foo/Data", props("|RECORD=1|LIBREFERENCE=Foo|PARTCOUNT=2") + props("|RECORD=13|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=10|CORNER.Y=10"))]).bytes)
        .write(to: folder.appending(path: "L.SchLib"))
    let prefix = [UInt8(1)] + le(0, 2) + le(65535, 2) + le(65535, 2) + le(65535, 2) + le(-1)
    let libTrack = [UInt8(4)] + le(33) + prefix + [10, 20, 30, 40, 50].flatMap { le($0) }
    try Data(TestCFB([("FileHeader", le(27) + [27] + Array("PCB 6.0 Binary Library File".utf8)),
                      ("Library/Data", props("|KIND=Protel_Advanced_PCB_Library|LAYER1NAME=Top|LAYER1ID=1") + le(1) + name("FP")),
                      ("SectionKeys", le(1) + name("FP") + name("FP")), ("FP/Data", name("FP") + libTrack), ("FP/Header", le(1)), ("FP/Parameters", props("|PATTERN=FP"))]).bytes)
        .write(to: folder.appending(path: "F.PcbLib"))
    func until(_ done: () -> Bool) async -> Bool { for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }; return done() }

    let model = BoardViewModel()
    for (file, kind) in [("A.SchDoc", DocumentTab.Kind.schematic), ("B.PcbDoc", .pcb), ("C.PcbDoc", .pcb), ("L.SchLib", .library), ("F.PcbLib", .library)] {
        await model.openDocument(folder.appending(path: file))
        let project = try #require(model.projects.last)
        let tab = try #require(model.selectedTab)
        #expect(project.isDocument && project.name == file && tab.kind == kind && tab.project == project.url && model.error == nil)
        switch kind {
        case .schematic:
            #expect(await until { model.viewers[tab]?.scene != nil && model.projects.last?.compiled != nil })
        case .pcb:
            #expect(await until { model.pcbViewers[tab]?.model != nil }, "\(file): \(model.pcbViewers[tab]?.error ?? "")")
        default:
            let viewer = try #require(model.libraryViewers[tab])
            #expect(await until { viewer.scene != nil || viewer.error != nil })
            #expect(viewer.items.count == 1 && viewer.selectedItem == viewer.items.first?.id && viewer.scene?.objects.isEmpty == false, "\(file): \(viewer.error ?? "")")
        }
    }
    #expect(model.projects.count == 5)
    // Opening a free document again selects its tab; closing its tab removes it from Free Documents.
    await model.openDocument(folder.appending(path: "A.SchDoc"))
    #expect(model.projects.count == 5 && model.selectedTab?.name == "A.SchDoc")
    await model.closeTab(try #require(model.selectedTab))?.value
    #expect(model.projects.count == 4 && !model.projects.contains { $0.name == "A.SchDoc" })
    await model.openDocument(folder.appending(path: "A.SchDoc"))
    #expect(model.projects.count == 5 && model.selectedTab?.name == "A.SchDoc")
}

/// A folder granted for one free document stays open for a project opened inside it later: closing the document only
/// drops its lease; access stops with the last owner. A sibling folder with a common name prefix is not covered.
@Test func aFolderLeaseOutlivesTheDocumentThatGrantedIt() {
    let scopes = SecurityScopes(), folder = URL(filePath: "/tmp/F"), document = DocumentStore.Owner.make()
    let project = DocumentStore.Owner.make(), other = DocumentStore.Owner.make()
    scopes.hold(folder, for: document)
    scopes.share(covering: "/tmp/F", for: project); scopes.share(covering: "/tmp/FF", for: other)
    #expect(scopes.owners(of: folder) == [document, project])
    scopes.release(document)
    #expect(scopes.owners(of: folder) == [project])
    scopes.release(project)
    #expect(scopes.owners(of: folder).isEmpty)
}

/// Coverage compares resolved paths (`/tmp` is `/private/tmp`, a symlink alias is its target), and a project also leases
/// a grant that covers only a document it references (a nested folder); a sibling with a common name prefix is not covered.
@MainActor @Test func aProjectLeasesGrantsCoveringItsDocumentsWhateverTheSpelling() async throws {
    let scopes = SecurityScopes(), document = DocumentStore.Owner.make(), project = DocumentStore.Owner.make()
    scopes.hold(URL(filePath: "/private/tmp"), for: document)
    scopes.share(covering: "/tmp", for: project)
    #expect(scopes.owners(of: URL(filePath: "/private/tmp")) == [document, project])

    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let sub = folder.appending(path: "Sub"), sibling = folder.appending(path: "Su"), alias = folder.appending(path: "Alias")
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: sub)
    try Data(oneTrackBoard()).write(to: sub.appending(path: "B.PcbDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=Sub\\B.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let model = BoardViewModel(scopes: SecurityScopes()), free = DocumentStore.Owner.make()
    model.projectScopes.hold(alias, for: free); model.projectScopes.hold(sibling, for: free)
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let opened = try #require(model.projects.last?.session.owner)
    #expect(model.projectScopes.owners(of: alias) == [free, opened] && model.projectScopes.owners(of: sibling) == [free])
}

/// Grants are app-wide: a project open in two windows leases the folder grant of the window that picked it in both, so
/// closing that window keeps access for the other; it stops when the last owner releases it.
@MainActor @Test func aGrantStaysWhileAnyWindowLeasesIt() async throws {
    let (folder, _) = try pcbProject(oneTrackBoard())
    defer { try? FileManager.default.removeItem(at: folder) }
    let scopes = SecurityScopes(), picked = DocumentStore.Owner.make()
    scopes.hold(folder, for: picked)
    let a = BoardViewModel(scopes: scopes), b = BoardViewModel(scopes: scopes)
    await a.openProject(folder.appending(path: "P.PrjPcb"))
    await b.openProject(folder.appending(path: "P.PrjPcb"))
    let ownerA = try #require(a.projects.first?.session.owner), ownerB = try #require(b.projects.first?.session.owner)
    #expect(scopes.owners(of: folder) == [picked, ownerA, ownerB])
    scopes.release(picked)
    await a.closeAll()
    #expect(scopes.owners(of: folder) == [ownerB])
    await b.closeAll()
    #expect(scopes.owners(of: folder).isEmpty)
}

/// A grant held later is leased to every owner already reading under it (any window): closing the owner that granted it
/// keeps access for the others.
@Test func aNewGrantIsLeasedToEveryOwnerItCovers() {
    let scopes = SecurityScopes(), folder = URL(filePath: "/tmp/G"), viewer = DocumentStore.Owner.make(), granter = DocumentStore.Owner.make()
    let elsewhere = DocumentStore.Owner.make()
    scopes.share(covering: "/tmp/G/S.SchDoc", for: viewer)        // B views a sheet inside the folder (its own file grant)
    scopes.share(covering: "/tmp/GG/T.SchDoc", for: elsewhere)    // a sibling with a common prefix is not covered
    scopes.hold(folder, for: granter)                              // A grants the folder later
    #expect(scopes.owners(of: folder) == [granter, viewer])
    scopes.release(granter)
    #expect(scopes.owners(of: folder) == [viewer])
    scopes.release(viewer)
    #expect(scopes.owners(of: folder).isEmpty)
}

/// A picked URL is in the registry before anything is read for it (a concurrent open sees it leased), and once the open
/// succeeds the session's own lease replaces the pending one.
@MainActor @Test func aPickedGrantIsLeasedBeforeTheProjectIsRead() async throws {
    let (folder, _) = try pcbProject(oneTrackBoard())
    defer { try? FileManager.default.removeItem(at: folder) }
    let scopes = SecurityScopes(), model = BoardViewModel(scopes: scopes), picked = folder.appending(path: "P.PrjPcb")
    model.startAccess = { _ in true }
    var leasedBeforeRead: Set<DocumentStore.Owner> = []
    model.beforeOpening = { url in leasedBeforeRead = scopes.owners(of: url) }
    await model.openProject(picked)
    let owner = try #require(model.projects.first?.session.owner)
    #expect(leasedBeforeRead.count == 1 && !leasedBeforeRead.contains(owner))
    #expect(scopes.owners(of: picked) == [owner])
    await model.closeAll()
    #expect(scopes.owners(of: picked).isEmpty)
}
