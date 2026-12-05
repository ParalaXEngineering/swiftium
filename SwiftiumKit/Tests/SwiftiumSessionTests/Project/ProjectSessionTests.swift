import AltiumFormats
import Foundation
@testable import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import Synchronization
import SwiftiumTestSupport
import Testing

@Test func projectSessionResolvesSharesSheetsAndBuildsContext() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let folder = root.appending(path: "p")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    try Data((header + "|RECORD=15\n|RECORD=33|OWNERINDEX=1|TEXT=B.SchDoc\n|RECORD=25|TEXT=CLK\n").utf8).write(to: folder.appending(path: "A.SchDoc"))
    try Data((header + "|RECORD=1|UNIQUEID=AAAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n|RECORD=17|TEXT=GND\n").utf8).write(to: folder.appending(path: "B.SchDoc"))
    try Data("""
        [Design]
        [Document1]
        DocumentPath=A.SchDoc
        [Document2]
        DocumentPath=b.schdoc
        [Document3]
        DocumentPath=..\\Gone.PcbDoc
        [Parameter1]
        Name=Revision
        Value=C
        [ProjectVariant1]
        Description=Lite
        VariationCount=1
        Variation1=Designator=R1|UniqueId=\\aaaaaaaa|Kind=1
        """.utf8).write(to: folder.appending(path: "P.PrjPcb"))

    // A folder opens its first project; the root climbs above the `..` reference.
    let project = try await ProjectSession.open(folder)
    #expect(project.url.lastPathComponent == "P.PrjPcb" && project.accessRoot.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path)
    #expect(project.references.map(\.status) == [.found, .found, .missing] && project.readable)
    #expect(project.variants.map(\.name) == ["Lite"] && project.variants.first?.notFitted == ["\\AAAAAAAA"])

    let hierarchy = try await project.hierarchy()
    #expect(hierarchy.map(\.name) == ["A.SchDoc"] && hierarchy.first?.children.map(\.name) == ["B.SchDoc"])
    // Nets and fitting come from the compiled project, which evaluates every variant.
    let compiled = try await project.compiled()
    #expect(compiled.netList.named.map(\.name) == ["CLK"] && compiled.netList.power.map(\.name) == ["GND"])
    #expect(VariantMatrix(variants: project.projectVariants, compiled: compiled).components.map(\.fitting) == [[.notFitted]])
    // The hierarchy parsed each sheet into the session a tab later reads: one shared session per document.
    let sheet = try #require(project.sheets.last).path
    #expect(try await project.schematic(at: sheet) === project.schematic(at: sheet))

    let base = try await project.schematicContext(variant: nil)
    #expect(base.parameters == ["REVISION": "C"] && base.variant == nil)
    #expect(try await project.schematicContext(variant: "lite").variant?.notFittedUniqueIDs == ["AAAAAAAA"])
    await #expect(throws: (any Error).self) { try await project.schematicContext(variant: "Missing") }
}

/// A hierarchical variation applies to its symbol's child file only, not to another sheet reusing the component's local ID. Hierarchical
/// scope: only then do unique-ID paths hold sheet symbols (OpenRex, flat with symbols: `\PART`), as the compile fits parts.
@Test func hierarchicalVariationsApplyOnlyToTheirSheetFile() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    try Data((header + "|RECORD=15|UNIQUEID=SSSSSSSS\n|RECORD=33|OWNERINDEX=1|TEXT=Child.SchDoc\n").utf8).write(to: folder.appending(path: "Top.SchDoc"))
    for name in ["Child", "Other"] {
        try Data((header + "|RECORD=1|UNIQUEID=CCCCCCCC\n|RECORD=1|UNIQUEID=DDDDDDDD\n").utf8).write(to: folder.appending(path: "\(name).SchDoc"))
    }
    try Data("""
        [Design]
        HierarchyMode=2
        [Document1]
        DocumentPath=Top.SchDoc
        [Document2]
        DocumentPath=Child.SchDoc
        [Document3]
        DocumentPath=Other.SchDoc
        [ProjectVariant1]
        Description=V
        VariationCount=2
        Variation1=Designator=C1|UniqueId=\\SSSSSSSS\\CCCCCCCC|Kind=1
        Variation2=Designator=D1|UniqueId=\\XXXXXXXX\\DDDDDDDD|Kind=2
        """.utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let child = try await project.schematicContext(variant: "V", sheet: folder.appending(path: "Child.SchDoc").path).variant
    let other = try await project.schematicContext(variant: "V", sheet: folder.appending(path: "Other.SchDoc").path).variant
    #expect(child?.notFittedUniqueIDs == ["CCCCCCCC"] && other?.notFittedUniqueIDs == [])
    // A symbol no sheet defines scopes nothing.
    #expect(child?.alternateUniqueIDs == [] && other?.alternateUniqueIDs == [])
}

/// Two parent sheets reuse one sheet-symbol unique ID: a variation applies only to the child its complete path reaches.
@Test func hierarchicalVariationsFollowTheWholeSymbolPath() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    func symbol(_ uid: String, _ child: String, owner: Int) -> String { "|RECORD=15|UNIQUEID=\(uid)\n|RECORD=33|OWNERINDEX=\(owner)|TEXT=\(child)\n" }
    let files = ["Root": symbol("PPPPPPP1", "A.SchDoc", owner: 1) + symbol("PPPPPPP2", "B.SchDoc", owner: 3),
                 "A": symbol("SSSSSSSS", "Child1.SchDoc", owner: 1), "B": symbol("SSSSSSSS", "Child2.SchDoc", owner: 1),
                 "Child1": "|RECORD=1|UNIQUEID=CCCCCCCC\n", "Child2": "|RECORD=1|UNIQUEID=CCCCCCCC\n"]
    for (name, body) in files { try Data((header + body).utf8).write(to: folder.appending(path: "\(name).SchDoc")) }
    let documents = ["Root", "A", "B", "Child1", "Child2"].enumerated().map { "[Document\($0 + 1)]\nDocumentPath=\($1).SchDoc\n" }.joined()
    try Data(("[Design]\nHierarchyMode=2\n" + documents + "[ProjectVariant1]\nDescription=V\nVariationCount=1\nVariation1=Designator=C1|UniqueId=\\PPPPPPP1\\SSSSSSSS\\CCCCCCCC|Kind=1\n").utf8)
        .write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    func notFitted(_ sheet: String) async throws -> Set<String>? {
        try await project.schematicContext(variant: "V", sheet: folder.appending(path: sheet).path).variant?.notFittedUniqueIDs
    }
    let one = try await notFitted("Child1.SchDoc"), two = try await notFitted("Child2.SchDoc")
    #expect(one == ["CCCCCCCC"] && two == [])
}

private struct TouchSheet: Command { func apply(to document: SchematicDocument) -> SchematicDocument { touched(document) } }

@Test func compiledProjectRebuildsOnlyTheChangedSheet() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n"
    for (name, designator) in [("A", "R1"), ("B", "R2")] {
        try binarySchematic(header + "|RECORD=1|UNIQUEID=\(name)AAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=\(designator)\n"
                  + "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n|RECORD=17|TEXT=VCC|LOCATION.X=10|LOCATION.Y=0\n")
            .write(to: folder.appending(path: "\(name).SchDoc"))
    }
    try Data("[Design]\nHierarchyMode=3\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder)

    let first = try await project.compiled()
    #expect(first.options.scope == .global && first.timing.rebuiltSheets == 2)
    #expect(first.net(ofPin: "R1.1")?.name == "VCC" && first.net(ofPin: "R1.1")?.members.map(\.key) == ["R1.1", "R2.1"])
    #expect(try await project.compiled().timing.cachedSheets == 2)

    let sheet = try await project.schematic(at: try #require(project.sheets.last).path)
    try await sheet.apply(Transaction("touch", base: await sheet.current.token, commands: [TouchSheet()]))
    let second = try await project.compiled()
    #expect(second.timing.rebuiltSheets == 1 && second.timing.cachedSheets == 1)
    #expect(second.net(ofPin: "R2.1")?.members.count == 2)
}

/// Edits a sheet to show other ASCII SchDoc text (`schematicEdit`).
private struct ReplaceSheet: Command {
    let text: String
    func apply(to document: SchematicDocument) throws(CommandError) -> SchematicDocument {
        do { return try schematicEdit(document, showing: text) } catch { throw .refused(reason: "\(error)") }
    }
}

/// A transaction on one sheet flows by itself: the project publishes the new version, then the recompiled project (only that
/// sheet's connectivity rebuilt), and the sheet's scene is built from the new version.
@Test func anEditIsPublishedRecompiledAndRedrawn() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n"
    func sheet(_ name: String, _ designator: String, power: String) -> String {
        header + "|RECORD=1|UNIQUEID=\(name)AAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=\(designator)\n"
            + "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n|RECORD=17|TEXT=\(power)|LOCATION.X=10|LOCATION.Y=0\n"
    }
    for (name, designator) in [("A", "R1"), ("B", "R2")] { try binarySchematic(sheet(name, designator, power: "VCC")).write(to: folder.appending(path: "\(name).SchDoc")) }
    try Data("[Design]\nHierarchyMode=3\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder)
    var publications = await project.publications().makeAsyncIterator()
    await project.select(variant: nil)
    guard case let .compiled(first, _, _)? = await publications.next() else { Issue.record("no compiled project"); return }
    #expect(first.compiled.net(ofPin: "R2.1")?.name == "VCC")
    let path = try #require(project.sheets.last).path
    let before = try await project.sheetScene(at: path, variant: nil)

    let session = try await project.schematic(at: path)
    let edit = try await session.apply(Transaction("rename", base: await session.current.token, commands: [ReplaceSheet(text: sheet("B", "R2", power: "VDD"))]))
    guard case let .version(changed, token)? = await publications.next() else { Issue.record("no version"); return }
    #expect(changed == path && token == edit.version)
    guard case let .compiled(second, _, _)? = await publications.next() else { Issue.record("no recompile"); return }
    #expect(second.compiled.net(ofPin: "R2.1")?.name == "VDD" && second.compiled.timing.rebuiltSheets == 1 && second.compiled.timing.cachedSheets == 1)
    // The publication names its inputs: the edited sheet's new version, the other sheet's unchanged one, and a new identity.
    #expect(second.sheets.map(\.path) == project.sheets.map(\.path) && second.sheets[1].version == edit.version && second.sheets[0] == first.sheets[0])
    #expect(second.id != first.id && !second.isCurrent(first.id) && second.pcb == nil && second.variant == nil)
    let after = try await project.sheetScene(at: path, variant: nil)
    func texts(_ scene: PCBScene) -> Set<String> { Set(scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }) }
    #expect(after.key != before.key && texts(after.scene).contains("VDD") && !texts(after.scene).contains("VCC"))
}

/// DF-454: the clock is not a scene input: an edit in a later minute than the shown scene is patched (not built in full) and
/// draws again the text reading `=CurrentTime`; a request in a new minute without an edit does the same; a request in the same
/// minute builds nothing.
@Test func aNewMinuteDoesNotTurnAnEditIntoAFullBuild() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func sheet(_ power: String) -> String {
        "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n|RECORD=1|UNIQUEID=AAAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n"
            + "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n|RECORD=17|TEXT=\(power)|LOCATION.X=10|LOCATION.Y=0\n"
            + "|RECORD=4|LOCATION.X=50|LOCATION.Y=50|TEXT==CurrentTime\n"
    }
    try binarySchematic(sheet("VCC")).write(to: folder.appending(path: "A.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder)
    let path = try #require(project.sheets.first).path
    let minutes = (0...2).map { Date(timeIntervalSinceReferenceDate: 799_999_980 + Double($0) * 60) }
    func time(_ n: Int) -> String { minutes[n].formatted(date: .omitted, time: .shortened) }
    func texts(_ scene: ProjectSession.SheetScene) -> Set<String> { Set(scene.scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }) }
    await project.setClockSource { [d = minutes[0]] in d }
    let shown = try await project.sheetScene(at: path, variant: nil)
    #expect(texts(shown).contains(time(0)))
    let document = shown.schematic.document
    #if DEBUG
    WorkCount.track(document); defer { WorkCount.untrack(document) }
    #endif
    #expect(try await project.sheetScene(at: path, variant: nil).key == shown.key)
    // The edit comes in the next minute.
    await project.setClockSource { [d = minutes[1]] in d }
    let session = try await project.schematic(at: path)
    try await session.apply(Transaction("rename", base: await session.current.token, commands: [ReplaceSheet(text: sheet("VDD"))]))
    let edited = try await project.sheetScene(at: path, variant: nil)
    #expect(texts(edited).contains("VDD") && texts(edited).contains(time(1)) && !texts(edited).contains(time(0)) && edited.key != shown.key)
    // A new minute without an edit draws the clock text again.
    await project.setClockSource { [d = minutes[2]] in d }
    let later = try await project.sheetScene(at: path, variant: nil)
    #expect(texts(later).contains(time(2)) && !texts(later).contains(time(1)) && texts(later).contains("VDD") && later.key != edited.key)
    #expect(try await project.sheetScene(at: path, variant: nil).key == later.key)
    #if DEBUG
    #expect(WorkCount.count(.scene, document) == 0 && WorkCount.count(.scenePatch, document) == 2)
    #endif
}

/// A clock read through a project parameter (`=Stamp` = `=CurrentTime`) has no record naming the clock: a new minute builds in
/// full, and a sheet whose last clock text is gone stops changing its key at the minute (DF-454).
@Test func aClockReadThroughAParameterBuildsInFullAtANewMinute() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func sheet(_ stamp: String) -> String {
        "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n|RECORD=1|UNIQUEID=AAAAAAAA\n|RECORD=4|LOCATION.X=50|LOCATION.Y=50|TEXT=\(stamp)\n"
    }
    try binarySchematic(sheet("=Stamp")).write(to: folder.appending(path: "A.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Parameter1]\nName=Stamp\nValue==CurrentTime\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder)
    let path = try #require(project.sheets.first).path
    let minutes = (0...2).map { Date(timeIntervalSinceReferenceDate: 799_999_980 + Double($0) * 60) }
    func time(_ n: Int) -> String { minutes[n].formatted(date: .omitted, time: .shortened) }
    func texts(_ scene: ProjectSession.SheetScene) -> Set<String> { Set(scene.scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }) }
    await project.setClockSource { [d = minutes[0]] in d }
    let shown = try await project.sheetScene(at: path, variant: nil)
    let document = shown.schematic.document
    #if DEBUG
    WorkCount.track(document); defer { WorkCount.untrack(document) }
    #endif
    await project.setClockSource { [d = minutes[1]] in d }
    let session = try await project.schematic(at: path)
    try await session.apply(Transaction("move", base: await session.current.token, commands: [ReplaceSheet(text: sheet("=Stamp") + "|RECORD=4|LOCATION.X=60|LOCATION.Y=60|TEXT=x\n")]))
    let edited = try await project.sheetScene(at: path, variant: nil)
    #expect(texts(shown).contains(time(0)) && texts(edited).contains(time(1)) && !texts(edited).contains(time(0)))
    #if DEBUG
    #expect(WorkCount.count(.scene, document) == 1 && WorkCount.count(.scenePatch, document) == 0)
    #endif
    // The last clock text is gone: the next minute leaves the key as it is.
    try await session.apply(Transaction("delete", base: await session.current.token, commands: [ReplaceSheet(text: sheet("x"))]))
    _ = try await project.sheetScene(at: path, variant: nil)
    await project.setClockSource { [d = minutes[2]] in d }
    let rebuilt = try await project.sheetScene(at: path, variant: nil)
    await project.setClockSource { [d = minutes[2].addingTimeInterval(60)] in d }
    #expect(try await project.sheetScene(at: path, variant: nil).key == rebuilt.key)
}

/// A direct `=CurrentTime` text and an indirect `=Stamp` (= `=CurrentTime`) on one sheet: a new minute builds in full, so
/// neither shows the old minute (DF-454).
@Test func directAndIndirectClockTextsBothShowTheNewMinute() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func sheet(_ extra: String) -> String {
        "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n|RECORD=1|UNIQUEID=AAAAAAAA\n"
            + "|RECORD=4|LOCATION.X=50|LOCATION.Y=50|TEXT==CurrentTime\n|RECORD=4|LOCATION.X=70|LOCATION.Y=50|TEXT==Stamp\n" + extra
    }
    try binarySchematic(sheet("")).write(to: folder.appending(path: "A.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Parameter1]\nName=Stamp\nValue==CurrentTime\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder)
    let path = try #require(project.sheets.first).path
    let minutes = (0...1).map { Date(timeIntervalSinceReferenceDate: 799_999_980 + Double($0) * 60) }
    func time(_ n: Int) -> String { minutes[n].formatted(date: .omitted, time: .shortened) }
    func texts(_ scene: ProjectSession.SheetScene) -> [String] { scene.scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } } }
    await project.setClockSource { [d = minutes[0]] in d }
    let shown = try await project.sheetScene(at: path, variant: nil)
    #expect(texts(shown).filter { $0 == time(0) }.count == 2)
    let document = shown.schematic.document
    #if DEBUG
    WorkCount.track(document); defer { WorkCount.untrack(document) }
    #endif
    await project.setClockSource { [d = minutes[1]] in d }
    let session = try await project.schematic(at: path)
    try await session.apply(Transaction("move", base: await session.current.token, commands: [ReplaceSheet(text: sheet("|RECORD=4|LOCATION.X=90|LOCATION.Y=90|TEXT=x\n"))]))
    let edited = try await project.sheetScene(at: path, variant: nil)
    #expect(texts(edited).filter { $0 == time(1) }.count == 2 && !texts(edited).contains(time(0)))
    #if DEBUG
    #expect(WorkCount.count(.scene, document) == 1 && WorkCount.count(.scenePatch, document) == 0)
    #endif
}

/// References taken from one compile resolve in a recompile that reorders the nets: two same-named sheet-local nets keep
/// their keys (name and first pin, no index), so highlight and probe still find the same net; the cached compile keeps its
/// identity, the recompile gets a new one.
@Test func referencesFromAnOlderCompileResolveAfterTheNetsAreReordered() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    // Parts with pin 1 on a local net label; OWNERINDEX counts records after the sheet record.
    func sheet(_ parts: [(designator: String, uid: String, label: String)]) -> String {
        "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n" + parts.enumerated().map { i, p in
            "|RECORD=1|UNIQUEID=\(p.uid)\n|RECORD=34|OWNERINDEX=\(i * 4 + 1)|TEXT=\(p.designator)\n"
                + "|RECORD=2|OWNERINDEX=\(i * 4 + 1)|LOCATION.X=0|LOCATION.Y=\(i * 100)|PINLENGTH=10|DESIGNATOR=1\n|RECORD=25|TEXT=\(p.label)|LOCATION.X=10|LOCATION.Y=\(i * 100)\n"
        }.joined()
    }
    try binarySchematic(sheet([("R1", "AAAAAAAA", "D0")])).write(to: folder.appending(path: "A.SchDoc"))
    try binarySchematic(sheet([("R2", "BBBBBBBB", "D0")])).write(to: folder.appending(path: "B.SchDoc"))
    try Data("[Design]\nHierarchyMode=2\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let first = try await project.snapshot()
    #expect(first.sheets.map(\.version) == [VersionToken(1), VersionToken(1)] && first.pcb == nil && !first.project.isEmpty)
    #expect(try await project.snapshot().id == first.id)
    let k = try #require(first.compiled.nets.firstIndex { $0.members.map(\.key) == ["R2.1"] }), key = first.compiled.netKey(k)
    // The key names B's pin by instance path (top level: empty), sheet, document incarnation and node slot.
    let pin = try #require(first.compiled.nets[k].members.first?.id)
    #expect(key == "D0\u{1F}|B.SchDoc|\(pin.document.rawValue).\(pin.slot)" && first.compiled.netList.named.map(\.key).contains(key))

    // A's new net A0 sorts before both D0 nets: every index moves.
    let session = try await project.schematic(at: try #require(project.sheets.first).path)
    try await session.apply(Transaction("add", base: await session.current.token,
                                        commands: [ReplaceSheet(text: sheet([("R3", "CCCCCCCC", "A0"), ("R1", "AAAAAAAA", "D0")]))]))
    let second = try await project.snapshot()
    #expect(second.id != first.id && !second.isCurrent(first.id) && second.isCurrent(second.id))
    #expect(second.sheets[0].document == first.sheets[0].document && second.sheets[0].version != first.sheets[0].version && second.sheets[1] == first.sheets[1])
    let moved = try #require(second.compiled.nets.firstIndex { $0.members.map(\.key) == ["R2.1"] })
    #expect(moved != k && second.compiled.nets[k].members.map(\.key) != ["R2.1"])
    #expect(second.compiled.netName(key) == key && second.compiled.probe(net: key)?.key == key && second.compiled.probe(net: key)?.pins == 1)
    #expect(second.compiled.objects(ofNet: key, onSheet: "B.SchDoc") == first.compiled.objects(ofNet: key, onSheet: "B.SchDoc"))
    #expect(second.compiled.objects(ofNet: key, onSheet: "A.SchDoc").isEmpty)
}

/// A compile that finishes after a newer edit's compile was published is dropped: published nets never go back.
@Test(.timeLimit(.minutes(5))) func anOlderCompileFinishingLastIsNotPublished() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func sheet(power: String) -> String {
        "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n|RECORD=1|UNIQUEID=AAAAAAAA\n"
            + "|RECORD=34|OWNERINDEX=1|TEXT=R1\n|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n"
            + "|RECORD=17|TEXT=\(power)|LOCATION.X=10|LOCATION.Y=0\n"
    }
    try binarySchematic(sheet(power: "VCC")).write(to: folder.appending(path: "A.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder)
    let seen = Mutex<[String]>([]), calls = Mutex(0), released = Mutex(false)
    let stream = await project.publications()
    let reader = Task.detached {
        for await publication in stream {
            if case let .compiled(snapshot, _, _) = publication { seen.withLock { $0.append(snapshot.compiled.net(ofPin: "R1.1")?.name ?? "") } }
        }
    }
    defer { reader.cancel() }
    // The first compile (VCC) is held just before publishing.
    await project.onPublishing {
        guard calls.withLock({ $0 += 1; return $0 == 1 }) else { return }
        while !released.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
    }
    let first = Task { await project.select(variant: nil) }
    while calls.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
    // An edit meanwhile: its compile (VDD) publishes first.
    let session = try await project.schematic(at: try #require(project.sheets.first).path)
    try await session.apply(Transaction("rename", base: await session.current.token, commands: [ReplaceSheet(text: sheet(power: "VDD"))]))
    while seen.withLock({ $0 }).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    #expect(seen.withLock { $0 } == ["VDD"])
    // The held older compile now finishes last and is dropped.
    released.withLock { $0 = true }
    await first.value
    try await Task.sleep(for: .milliseconds(100))
    #expect(seen.withLock { $0 } == ["VDD"])
}

/// DF-150: concurrent first compile requests join the one build (`derived` keys it by variant and inputs; one snapshot
/// identity answers all), and a request that read its inputs before an edit gets the edited result, not the old build.
@Test(.timeLimit(.minutes(5))) func concurrentFirstCompilesShareOneBuildAndAnEditIsNotAnsweredByTheOldOne() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func sheet(power: String) -> String {
        "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n|RECORD=1|UNIQUEID=AAAAAAAA\n"
            + "|RECORD=34|OWNERINDEX=1|TEXT=R1\n|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n"
            + "|RECORD=17|TEXT=\(power)|LOCATION.X=10|LOCATION.Y=0\n"
    }
    try binarySchematic(sheet(power: "VCC")).write(to: folder.appending(path: "A.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder)
    // The first request is held at the compile checkpoint until the other seven have arrived there, so the build is shared.
    let arrived = Mutex(0), held = Mutex(true)
    defer { held.withLock { $0 = false } }
    await project.onCheckpoint { point in
        guard point == "compile", arrived.withLock({ $0 += 1; return $0 == 1 }) else { return }
        while held.withLock({ $0 }), !Task.isCancelled, arrived.withLock({ $0 }) < 8 { try? await Task.sleep(for: .milliseconds(5)) }
    }
    let ids = try await withThrowingTaskGroup(of: UInt64.self) { group in
        for _ in 0..<8 { group.addTask { try await project.snapshot().id.rawValue } }
        return try await group.reduce(into: Set<UInt64>()) { $0.insert($1) }
    }
    #expect(arrived.withLock { $0 } == 8)
    #expect(ids.count == 1)
    // A request held after it read its inputs, an edit meanwhile: a request after the edit gets the edited sheet.
    let session = try await project.schematic(at: try #require(project.sheets.first).path)
    let reached = Mutex(false)
    held.withLock { $0 = true }
    await project.onCheckpoint { point in
        guard point == "compile", reached.withLock({ let was = $0; $0 = true; return !was }) else { return }
        while held.withLock({ $0 }), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
    }
    let request = Task { try await project.snapshot() }
    while !reached.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
    try await session.apply(Transaction("rename", base: await session.current.token, commands: [ReplaceSheet(text: sheet(power: "VDD"))]))
    let after = try await project.snapshot()
    #expect(after.compiled.net(ofPin: "R1.1")?.name == "VDD")
    held.withLock { $0 = false }
    #expect(try await request.value.compiled.net(ofPin: "R1.1")?.name == "VDD")
}

/// A sheet placed twice is drawn per copy: each copy shows its own physical designator and its own variant fitting; the
/// file shows the logical designator. Cross-select and the variant context answer per copy.
@Test func channelCopiesDrawTheirOwnDesignators() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    func symbol(_ uid: String, _ name: String, owner: Int) -> String {
        "|RECORD=15|UNIQUEID=\(uid)\n|RECORD=32|OWNERINDEX=\(owner)|TEXT=\(name)\n|RECORD=33|OWNERINDEX=\(owner)|TEXT=Ch.SchDoc\n"
    }
    try Data((header + symbol("SSSSSSS1", "CH1", owner: 1) + symbol("SSSSSSS2", "CH2", owner: 4)).utf8).write(to: folder.appending(path: "Top.SchDoc"))
    try Data((header + "|RECORD=1|UNIQUEID=RRRRRRRR\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n").utf8).write(to: folder.appending(path: "Ch.SchDoc"))
    try Data(("[Design]\n[Document1]\nDocumentPath=Top.SchDoc\n[Document2]\nDocumentPath=Ch.SchDoc\n"
              + "[ProjectVariant1]\nDescription=V\nVariationCount=1\nVariation1=Designator=R1|UniqueId=\\SSSSSSS2\\RRRRRRRR|Kind=1\n").utf8)
        .write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let compiled = try await project.compiled()
    let copies = compiled.instances.filter { $0.channel != nil }
    #expect(copies.map(\.path) == ["\\SSSSSSS1", "\\SSSSSSS2"])
    let path = try #require(project.sheets.first { $0.lastPathComponent == "Ch.SchDoc" }).path
    func designators(_ copy: String?) async throws -> [String] {
        try await project.sheetScene(at: path, variant: nil, copy: copy).scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }
    }
    #expect(try await designators(nil) == ["R1"])
    #expect(try await designators("\\SSSSSSS1") == ["R1_CH1"])
    #expect(try await designators("\\SSSSSSS2") == ["R1_CH2"])
    let output = try await project.schematicOutput(sheet: path, copy: "\\SSSSSSS2")
    #expect(output.count == 1 && output[0].scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } } == ["R1_CH2"])
    // Only the second copy's part is Not Fitted in V.
    #expect(try await project.schematicContext(variant: "V", sheet: path, copy: "\\SSSSSSS1").variant?.notFittedUniqueIDs == [])
    #expect(try await project.schematicContext(variant: "V", sheet: path, copy: "\\SSSSSSS2").variant?.notFittedUniqueIDs == ["RRRRRRRR"])
    let part = try #require(compiled.components.first { $0.reference == "R1_CH2" })
    #expect(compiled.pcbComponent(ofPart: part.id, sheet: "Ch.SchDoc", instance: compiled.instance(copy: "\\SSSSSSS2", sheet: "Ch.SchDoc"))?.designator == "R1_CH2")
    #expect(compiled.pcbComponent(ofPart: part.id, sheet: "Ch.SchDoc")?.designator == "R1_CH1")
}

/// ASCII PcbDocs and libraries open in shared document sessions too; the ASCII board's scene is derived per version.
@Test func asciiBoardsAndLibrariesHaveDocumentSessions() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n".utf8)
        .write(to: folder.appending(path: "B.PcbDoc"))
    func block(_ text: String) -> [UInt8] { let b = Array(text.utf8) + [0]; return (0..<4).map { UInt8(truncatingIfNeeded: b.count >> (8 * $0)) } + b }
    try Data(TestCFB([("FileHeader", block("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=Foo")),
                      ("Foo/Data", block("|RECORD=1|LIBREFERENCE=Foo|PARTCOUNT=2"))]).bytes).write(to: folder.appending(path: "L.SchLib"))
    try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder)
    let board = folder.appending(path: "B.PcbDoc").path, library = folder.appending(path: "L.SchLib").path
    #expect(!ProjectSession.isCompoundFile(board))
    // The compile never opens the ASCII main board as binary: a tab opening it as ASCII meanwhile would share that failed load.
    let compiled = try await project.compiled()
    #expect(compiled.pcb == nil && compiled.issues.contains { $0.contains("ASCII boards are not linked") })
    let scene = try await project.pcbScene(at: board)
    #expect(scene.scene.objects.isEmpty == false && scene.scene.issues.contains { $0.message.hasPrefix("ASCII read-only preview") })
    #expect(try await project.asciiPcb(at: board) === project.asciiPcb(at: board))
    #expect(try await project.schematicLibrary(at: library).current.document.items.count == 1)
    #expect(try await project.schematicLibrary(at: library) === project.schematicLibrary(at: library))
    await #expect(throws: (any Error).self) { try await project.pcb(at: board) }
    // A lone document is a one-file project whose only reference is the file; a library item draws as `render --item`.
    let lone = try await ProjectSession.open(document: URL(filePath: library))
    #expect(lone.url.path == library && lone.references.map(\.candidates) == [[library]] && lone.references.first?.status == .found)
    #expect(try await lone.libraryItems(at: library).map(\.name) == ["Foo"])
    _ = try await lone.libraryScene(at: library, item: "Foo")
    await #expect(throws: (any Error).self) { try await ProjectSession.open(document: folder.appending(path: "P.PrjPcb")) }
}

/// Editor-ux G2, I5: a board's pad in Rule mode with no rule takes the mask defaults the app sends, drawn and inspected; new
/// defaults build the scene and the picker again.
@Test func boardPadsTakeTheMaskDefaults() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Pad|LAYER=TOP|X=0mil|Y=0mil|XSIZE=50mil|YSIZE=50mil|SHAPE=ROUND|HOLESIZE=0mil|NAME=1|\n".utf8)
        .write(to: folder.appending(path: "B.PcbDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder), board = folder.appending(path: "B.PcbDoc").path
    func opening() async throws -> Double? {
        try await project.pcbScene(at: board).scene.objects.first { $0.layer == PcbLayer(0x0103_000A) }.map { SceneHit.bounds($0.geometry).width }
    }
    func expansion() async throws -> String {
        let model = try await project.pcbPicker(at: board).value.board
        return PropertyFormat.ruleExpansion(paste: false, header: Array(model.pads.ids).first.flatMap { model.pads[$0] }!.header, board: model, .mil, locale: Locale(identifier: "en_US"))
    }
    var (width, text) = (try await opening(), try await expansion())
    #expect(width == 580_000 && text == "4 mil (Default)")
    await project.useMaskDefaults(solder: 100_000, paste: 0)
    (width, text) = (try await opening(), try await expansion())
    #expect(width == 700_000 && text == "10 mil (Default)")
}

/// Blocks the calling build until the test opens `gate`.
private func pause(_ gate: Gate) { gate.started.signal(); gate.open.wait() }

/// A request with other inputs can replace a build while a caller waits on it: the caller is told which inputs its value was
/// built from (here the older ones), so it can build again instead of accepting a stale value.
@Test(.blocksAThread) func aReplacedBuildAnswersWithItsOwnInputs() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("[Design]\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder)
    let gate = Gate()
    let newer = Task { try await project.derived(DerivedKey<Int>("k"), ["v2"]) { pause(gate); return 2 } }
    await gate.waitUntilPaused()
    let older = try await project.derived(DerivedKey<Int>("k"), ["v1"]) { 1 }
    gate.open.signal()
    let answer = try await newer.value
    #expect(older.inputs == ["v1"] && older.value == 1)
    #expect(answer.inputs == ["v1"] && answer.value == 1)
    // The same inputs share the current build.
    #expect(try await project.derived(DerivedKey<Int>("k"), ["v1"]) { 3 }.value == 1)
}

/// A file tab's variant fitting depends on the parent sheet's symbols: editing the parent redraws the child.
@Test func aParentEditRedrawsTheChildsVariantFitting() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    func top(_ uid: String) -> String { header + "|RECORD=15|UNIQUEID=\(uid)\n|RECORD=33|OWNERINDEX=1|TEXT=Child.SchDoc\n" }
    try binarySchematic(top("SSSSSSSS")).write(to: folder.appending(path: "Top.SchDoc"))
    try Data((header + "|RECORD=1|UNIQUEID=CCCCCCCC\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n").utf8).write(to: folder.appending(path: "Child.SchDoc"))
    try Data(("[Design]\nHierarchyMode=2\n[Document1]\nDocumentPath=Top.SchDoc\n[Document2]\nDocumentPath=Child.SchDoc\n[ProjectVariant1]\nDescription=V\n"
              + "VariationCount=1\nVariation1=Designator=R1|UniqueId=\\SSSSSSSS\\CCCCCCCC|Kind=1\n").utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let child = try #require(project.sheets.last).path, parent = try #require(project.sheets.first).path
    let fitted = try await project.sheetScene(at: child, variant: "V")
    let session = try await project.schematic(at: parent)
    try await session.apply(Transaction("resymbol", base: await session.current.token, commands: [ReplaceSheet(text: top("TTTTTTTT"))]))
    let after = try await project.sheetScene(at: child, variant: "V")
    // The child's own version did not change; its scene is built again because R1 is no longer Not Fitted there.
    #expect(fitted.key.contains("CCCCCCCC") && !after.key.contains("CCCCCCCC"))
}

/// Cancelling the caller cancels the detached work; superseded connectivity and PCB scene builds stop early.
@Test func cancellationReachesDetachedWorkAndSceneBuilds() async throws {
    let sawCancel = Mutex(false)
    let caller = Task { try await cancellableDetached { while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }; sawCancel.withLock { $0 = true } } }
    try await Task.sleep(for: .milliseconds(50))
    caller.cancel()
    _ = await caller.result
    #expect(sawCancel.withLock { $0 })
    // Connectivity: cancelled once its node pass has run (the part is read), the build skips its joining phases.
    let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n|RECORD=1|UNIQUEID=AAAAAAAA\n"
        + "|RECORD=34|OWNERINDEX=1|TEXT=R1\n|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n"
        + "|RECORD=17|TEXT=VCC|LOCATION.X=10|LOCATION.Y=0\n"
    let sheet = try SchematicDocument(data: Data(text.utf8)).schematic
    func joined(_ c: SheetConnectivity) -> Bool { c.groups.contains { !$0.pins.isEmpty && !$0.namers.isEmpty } }
    let stopped = Task.detached {
        SheetConnectivity(sheet, stopsWhenCancelled: true) { withUnsafeCurrentTask { $0?.cancel() } }
    }
    let partial = await stopped.value, whole = SheetConnectivity(sheet, stopsWhenCancelled: true)
    #expect(partial.components.count == 1 && !joined(partial) && joined(whole))
    let board = Board.synthetic(.init(primitives: 2_500, pourPoints: 3_200), seed: 42)
    let cancelled = Task.detached { withUnsafeCurrentTask { $0?.cancel() }; return PCBScene(board, stopsWhenCancelled: true).objects.count }
    #expect(await cancelled.value == 0 && PCBScene(board, stopsWhenCancelled: true).objects.count > 0)
}

private let goomba = Corpus.root.appending(path: "goomba-sb0041b")

/// Oracle: goomba's compiled nets equal its PCB pad nets and Altium's own Wire List export (partitions and names, automatic
/// names included). Skipped without the private `resources/boards` corpus.
@Test(.enabled(if: FileManager.default.fileExists(atPath: goomba.path)))
func goombaCompilesToAltiumsNetlist() async throws {
    let compiled = try await ProjectSession.open(goomba.appending(path: "design/SB0040B.PrjPCB")).compiled()
    let pcb = try #require(compiled.check)
    #expect(pcb.partitionsMatch && pcb.matched == 36 && pcb.sameName == 36)
    let text = try String(contentsOf: goomba.appending(path: "fab/NETLIST/SB0040B.NET"), encoding: .isoLatin1)
    let reference = NetlistCheck(schematic: NetlistCheck.schematic(compiled), other: NetlistCheck.wireList(text))
    #expect(reference.partitionsMatch && reference.matched == 36 && reference.sameName == 36)
    #expect(reference.schematicOnlyComponents.isEmpty && reference.otherOnlyComponents.isEmpty)
    // Net Probe: GND is on the one sheet and routed on the outer copper layers (vias and through pads add no tile).
    let probe = try #require(compiled.probe(net: "GND"))
    #expect(probe.tiles.map(\.title) == ["TOP_LEVEL.SCHDOC", "Top Layer", "Bottom Layer"] && probe.tiles.allSatisfy { !$0.bounds.isEmpty })
}

/// OpenRex Production: its Not Fitted parts hide their PCB components' 193 bodies in 3D; Base hides none.
@Test func openRexProductionHidesNotFittedBodies() async throws {
    let url = Corpus.refs.appending(path: "imx6rex_openrex_v1i1/source/OpenRex_V1I1.PrjPcb")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Optional OpenRex V1I1 absent under SWIFTIUM_REFS") }
    let project = try await ProjectSession.open(url)
    let board = try await project.pcb(at: try #require(project.mainPCB).path).current.document.board
    #expect(try await project.compiled(variant: "Production").notFittedBodies(on: board).count == 193)
    #expect(try await project.compiled().notFittedBodies(on: board).isEmpty)
}

/// Two sheets on VCC (A: R1, B: R2), hierarchy mode global.
private func writeTwoSheets() throws -> (folder: URL, sheet: (String, String, String) -> String) {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n"
    func sheet(_ name: String, _ designator: String, _ power: String) -> String {
        header + "|RECORD=1|UNIQUEID=\(name)AAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=\(designator)\n"
            + "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n|RECORD=17|TEXT=\(power)|LOCATION.X=10|LOCATION.Y=0\n"
    }
    for (name, designator) in [("A", "R1"), ("B", "R2")] { try binarySchematic(sheet(name, designator, "VCC")).write(to: folder.appending(path: "\(name).SchDoc")) }
    try Data("[Design]\nHierarchyMode=3\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    return (folder, sheet)
}

private final class WeakSession: @unchecked Sendable { weak var value: DocumentSession<SchematicDocument>? }

/// A sheet no tab shows is evicted with its scene once idle (or at once under memory pressure) and freed; the compile keeps
/// working from its kept connectivity without opening it; asking for it again reads it again and draws the same scene. A
/// document a tab shows, a session used within the grace period and an edited session stay. The clock is pinned and moved
/// 90 s before the reopen, so the equal key proves minute independence (B286: a stalled run crossed a minute boundary).
@Test func unreferencedSessionsAreEvictedAndRebuiltOnReopen() async throws {
    let (folder, sheet) = try writeTwoSheets()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let a = try #require(project.sheets.first).path, b = try #require(project.sheets.last).path
    let compiled = try await project.compiled()
    let start = Date(timeIntervalSinceReferenceDate: 799_999_980)
    await project.setClockSource { start }
    let before = try await project.sheetScene(at: a, variant: nil)
    let weak = WeakSession()
    weak.value = try await project.schematic(at: a)
    // Used just now: still within the grace period, even if the test runner stalls.
    await project.evict(keeping: [], idleFor: .seconds(3600))
    var open = (await project.isOpen(a), await project.isOpen(b))
    #expect(open == (true, true) && weak.value != nil)

    // B is shown by a tab; A goes and nothing else holds it.
    await project.evict(keeping: [b], idleFor: .zero)
    open = (await project.isOpen(a), await project.isOpen(b))
    let scenes = await project.sceneBytes
    #expect(open == (false, true) && scenes == 0 && weak.value == nil, "open \(open), scenes \(scenes), session alive \(weak.value != nil)")
    // The compile reads A's kept connectivity: same nets, cached, A still closed.
    let again = try await project.compiled()
    #expect(again.netList.power.map(\.name) == compiled.netList.power.map(\.name) && again.net(ofPin: "R1.1")?.members.count == 2)
    open.0 = await project.isOpen(a)
    #expect(again.timing.cachedSheets == 2 && !open.0)
    // Asked for again: read again, the same scene, whatever the minute (B286).
    await project.setClockSource { start.addingTimeInterval(90) }
    let reopened = try await project.sheetScene(at: a, variant: nil)
    open.0 = await project.isOpen(a)
    #expect(open.0 && reopened.key == before.key && reopened.scene.objects.count == before.scene.objects.count, "A open \(open.0), key \(reopened.key == before.key)")

    // An edited session is never evicted (its versions and undo history live only there).
    let session = try await project.schematic(at: b)
    try await session.apply(Transaction("rename", base: await session.current.token, commands: [ReplaceSheet(text: sheet("B", "R2", "VDD"))]))
    await project.evict(keeping: [], idleFor: .zero)
    open = (await project.isOpen(a), await project.isOpen(b))
    #expect(open == (false, true))
    #expect(try await project.compiled().net(ofPin: "R2.1")?.name == "VDD")
}

/// An edit drops the superseded version's scene at once (nobody asks for it again), and finished sheet scenes stay within
/// the scene budget, least recently used first.
@Test func supersededScenesAreDroppedAndScenesStayInTheirBudget() async throws {
    let (folder, sheet) = try writeTwoSheets()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let a = try #require(project.sheets.first).path, b = try #require(project.sheets.last).path
    let old = try await project.sheetScene(at: b, variant: nil)
    var bytes = await project.sceneBytes
    #expect(bytes == old.scene.estimatedBytes)
    var publications = await project.publications().makeAsyncIterator()
    let session = try await project.schematic(at: b)
    try await session.apply(Transaction("rename", base: await session.current.token, commands: [ReplaceSheet(text: sheet("B", "R2", "VDD"))]))
    guard case .version? = await publications.next() else { Issue.record("no version"); return }
    bytes = await project.sceneBytes
    #expect(bytes == 0)
    let new = try await project.sheetScene(at: b, variant: nil)
    bytes = await project.sceneBytes
    #expect(new.key != old.key && bytes == new.scene.estimatedBytes)

    // Room for one scene only: the older one goes.
    await project.limitScenes(to: new.scene.estimatedBytes + 100)
    let first = try await project.sheetScene(at: a, variant: nil)
    _ = try await project.sheetScene(at: b, variant: nil)
    bytes = await project.sceneBytes
    #expect(bytes <= new.scene.estimatedBytes + 100)
    // A scene asked for again after it went is built again (another build, the same key).
    let rebuilt = try await project.sheetScene(at: a, variant: nil)
    bytes = await project.sceneBytes
    #expect(rebuilt.key == first.key && bytes <= new.scene.estimatedBytes + 100)
}

/// A canvas probe on a channel copy resolves that copy's net (channel B: B's net, not A's); on the sheet's file tab, which
/// shows every copy, the object's net in each copy, merged.
@Test func probingAnObjectResolvesItsChannelCopy() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=5\n|RECORD=31\n"
    func symbol(_ uid: String, _ name: String, owner: Int) -> String {
        "|RECORD=15|UNIQUEID=\(uid)\n|RECORD=32|OWNERINDEX=\(owner)|TEXT=\(name)\n|RECORD=33|OWNERINDEX=\(owner)|TEXT=Ch.SchDoc\n"
    }
    try Data((header + symbol("SSSSSSS1", "CH1", owner: 1) + symbol("SSSSSSS2", "CH2", owner: 4)).utf8).write(to: folder.appending(path: "Top.SchDoc"))
    try Data((header + "|RECORD=1|UNIQUEID=RRRRRRRR\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n"
              + "|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=50|Y2=0\n|RECORD=25|TEXT=L|LOCATION.X=30|LOCATION.Y=0\n").utf8).write(to: folder.appending(path: "Ch.SchDoc"))
    try Data("[Design]\nHierarchyMode=2\n[Document1]\nDocumentPath=Top.SchDoc\n[Document2]\nDocumentPath=Ch.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let compiled = try await project.compiled()
    let sheet = try await project.schematic(at: try #require(project.sheets.last).path).current.document.schematic
    let label = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.record == .netLabel })
    let a = try #require(compiled.instance(copy: "\\SSSSSSS1", sheet: "Ch.SchDoc")), b = try #require(compiled.instance(copy: "\\SSSSSSS2", sheet: "Ch.SchDoc"))
    let keyA = try #require(compiled.netKey(at: label, sheet: "Ch.SchDoc", instance: a)), keyB = try #require(compiled.netKey(at: label, sheet: "Ch.SchDoc", instance: b))
    #expect(keyA != keyB)
    let probeB = try #require(compiled.probe(object: label, sheet: "Ch.SchDoc", instance: b))
    #expect(probeB.key == keyB && probeB.memberKeys.isEmpty && probeB.tiles.map(\.instance) == [b])
    let file = try #require(compiled.probe(object: label, sheet: "Ch.SchDoc"))
    #expect(Set(file.memberKeys) == [keyA, keyB] && Set(file.tiles.compactMap(\.instance)) == [a, b])
}

/// A project's Kind=2 variation and parameter variations, decoded from the PrjPcb: the compiled part, the Variants matrix
/// (alternate fitting, varied values per variant), the BOM counting the alternate on its own item in that variant, the
/// sheet drawing the varied value (the alternate green) and the selection bar showing the variant's values.
@Test func parameterVariationsAndAlternatePartsReachEveryView() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    func part(_ owner: Int, _ reference: String, _ uid: String) -> String {
        "|RECORD=1|UNIQUEID=\(uid)|SOURCELIBRARYNAME=Lib.SchLib|DESIGNITEMID=CAP|LIBREFERENCE=CAP|LOCATION.X=100|LOCATION.Y=\(owner * 100)\n"
            + "|RECORD=34|OWNERINDEX=\(owner)|TEXT=\(reference)|LOCATION.X=100|LOCATION.Y=\(owner * 100)\n"
            + "|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT==Capacitance|LOCATION.X=100|LOCATION.Y=\(owner * 100 + 20)\n"
            + "|RECORD=41|OWNERINDEX=\(owner)|NAME=Capacitance|TEXT=100uF|ISHIDDEN=T\n"
    }
    try Data((header + part(1, "C1", "CCCCCCC1") + part(5, "C2", "CCCCCCC2")).utf8).write(to: folder.appending(path: "A.SchDoc"))
    try Data("""
        [Design]
        [Document1]
        DocumentPath=A.SchDoc
        [ProjectVariant1]
        Description=Big
        VariationCount=1
        Variation1=Designator=C1|UniqueId=\\CCCCCCC1|Kind=2|AlternatePart==Capacitance|AltLibLink_SymbolReference= |AltLibLink_DesignItemID=EEH-ZC1H121P|AltLibLink_SourceLibraryName=Custom.SchLib|AltLibLink_Footprint=CAP_ELEC_SIZE_G|AltLibLink_IsSameFootprint=False
        ParamVariation1=ParameterName=Capacitance|VariantValue=120uF
        ParamDesignator1=C1
        ParamVariation2=ParameterName=Capacitance|VariantValue=47uF
        ParamDesignator2=C2
        ParamVariationCount=2
        """.utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let variant = try project.document.variant(named: "Big")
    #expect(variant.alternates["\\CCCCCCC1"]?.designItemID == "EEH-ZC1H121P" && variant.alternates["\\CCCCCCC1"]?.sameFootprint == false)
    #expect(variant.parameterVariations == ["C1": ["Capacitance": "120uF"], "C2": ["Capacitance": "47uF"]] && variant.issues.isEmpty)

    let big = try await project.compiled(variant: "Big")
    #expect(big.components.map(\.comment) == ["120uF", "47uF"] && big.components[0].footprint == "CAP_ELEC_SIZE_G" && big.components[1].alternate == nil)
    let matrix = VariantMatrix(variants: project.projectVariants, compiled: try await project.compiled())
    #expect(VariantMatrix(variants: project.projectVariants, compiled: big) == matrix)
    #expect(matrix.components[0].parameters["Capacitance"] == "100uF")
    #expect(matrix.components.map(\.fitting) == [[.alternate], [.fitted]] && matrix.components.map(\.alternates) == [["EEH-ZC1H121P"], nil])
    #expect(matrix.components.map(\.parameterVariations) == [[["Capacitance": "120uF"]], [["Capacitance": "47uF"]]] && matrix.components.allSatisfy(\.differs))
    #expect(matrix.variants[0].fitted == 2 && matrix.info(matrix.components[0]).parameters.map(\.value) == ["Fitted", "Alternate · EEH-ZC1H121P", "120uF"])
    let bom = BomTable(bom: ActiveBom(text: "|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=Lib.SchLib\\CAP|DESIGNITEMID=CAP\n"
                                      + "|RECORD=CatalogItem|UNIQUEID=Custom.SchLib\\EEH-ZC1H121P|DESIGNITEMID=EEH-ZC1H121P\n"), parts: matrix)
    #expect(bom.lines.map(\.designators) == [["C1", "C2"], []] && bom.lines.map(\.variantQuantities) == [[1], [1]])
    let alternateLine = try #require(bom.lines.last)
    for compiled in [try await project.compiled(), big] {
        let targets = bom.designSelection([alternateLine.id], in: compiled)
        #expect(targets.sheets.map(\.file) == ["A.SchDoc"])
        #expect(targets.sheets.first?.parts == [big.components[0].id])
        #expect(targets.components.map(\.designator) == ["C1"])
        #expect(bom.designSelection([alternateLine.id], in: compiled, firstOnly: true) == targets)
    }

    // The sheet draws the variant's values (Comment `=Capacitance` reads the varied 120uF) and the alternate part green.
    let path = try #require(project.sheets.first).path
    let scene = try await project.sheetScene(at: path, variant: "Big").scene
    let texts = scene.objects.compactMap { o -> (String, SceneColor?)? in if case let .text(t) = o.geometry { (t.text, o.color) } else { nil } }
    #expect(texts.contains { $0.0 == "120uF" && $0.1 == SceneColor(red: 0, green: 0.6, blue: 0) } && texts.contains { $0.0 == "47uF" } && !texts.contains { $0.0 == "100uF" })
    let sheet = try await project.schematic(at: path).current.document.schematic
    let info = try #require(ObjectInfo.schematic(big.components[0].id, in: sheet, sheetName: "A.SchDoc", compiled: big, file: "A.SchDoc"))
    #expect(info.subtitle == "120uF" && info.parameters.first { $0.name == "Capacitance" }?.value == "120uF")
    #expect(info.properties.prefix(3).map(\.value) == ["EEH-ZC1H121P", "CAP_ELEC_SIZE_G", "1"])
}

/// A harness type no connector defines comes from the project's `.Harness` files, the `Locked;` flag read apart from the type
/// name: a port of that type joins each entry as `Port.Entry` (and pairs with the same port on another sheet), the navigator
/// lists the harness. A locked definition stays as written when another file defines the type differently, and the
/// conflict is an issue. The files are compile inputs (fingerprints in the snapshot): rewriting the same bytes keeps the
/// compile, other bytes compile again.
@Test func harnessDefinitionFilesResolveHarnessTypes() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    for name in ["A", "B"] {
        try Data((header + "|RECORD=218|LOCATIONCOUNT=2|X1=500|Y1=500|X2=600|Y2=500\n|RECORD=18|NAME=SPI|HARNESSTYPE=SPI_BUS|LOCATION.X=450|LOCATION.Y=500|WIDTH=50\n").utf8)
            .write(to: folder.appending(path: "\(name).SchDoc"))
    }
    let harness = folder.appending(path: "A.Harness")
    try Data("Locked;SPI_BUS=MOSI,MISO,SCK\nI2C=SDA,SCL\n".utf8).write(to: harness)
    try Data("SPI_BUS=MOSI,CS\n".utf8).write(to: folder.appending(path: "B.Harness"))
    // Ports name their nets here (no pins on these sheets).
    try Data(("[Design]\nAllowPortNetNames=1\n" + ["A.SchDoc", "B.SchDoc", "A.Harness", "B.Harness"].enumerated()
        .map { "[Document\($0 + 1)]\nDocumentPath=\($1)\n" }.joined()).utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let definitions = await project.harnessDefinitions()
    #expect(definitions.types == ["SPI_BUS": .init(entries: ["MOSI", "MISO", "SCK"], locked: true), "I2C": .init(entries: ["SDA", "SCL"])])
    #expect(definitions.issues == ["Harness type SPI_BUS: A.Harness and B.Harness define it differently; A.Harness's locked definition is used"])
    let first = try await project.snapshot()
    let compiled = first.compiled
    #expect(compiled.netList.harnesses == ["SPI_BUS"] && compiled.groups["SPI_BUS"]?.map { compiled.nets[$0].name } == ["SPI.MISO", "SPI.MOSI", "SPI.SCK"])
    #expect(compiled.nets.first { $0.name == "SPI.MOSI" }?.namers.map(\.sheet) == ["A.SchDoc", "B.SchDoc"] && compiled.issues == definitions.issues)
    #expect(first.harnesses.count == 2 && first.harnesses[0].contains("/A.Harness:"))
    // The same bytes written again (a new date): the same compile. Other bytes: another.
    try Data("Locked;SPI_BUS=MOSI,MISO,SCK\nI2C=SDA,SCL\n".utf8).write(to: harness)
    let same = try await project.snapshot()
    try Data("Locked;SPI_BUS=MOSI,MISO\n".utf8).write(to: harness)
    let second = try await project.snapshot()
    #expect(same.id == first.id && second.id != first.id && second.harnesses != first.harnesses && second.compiled.groups["SPI_BUS"]?.count == 2)
}

/// An alternate part's own comment, with no parameter variation: the compile, the Wire List, the sheet (green) and the
/// selection bar all show it. The Variants matrix and BOM are the same whichever variant was compiled: rows keep the placed
/// part's catalog item, so variant B's ordinary fitted part never counts on variant A's alternate item.
@Test func alternateCommentsReachTheSheetAndMatricesIgnoreTheSelectedVariant() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    try Data((header + "|RECORD=1|UNIQUEID=RRRRRRR1|SOURCELIBRARYNAME=Lib.SchLib|DESIGNITEMID=RES|LIBREFERENCE=RES|LOCATION.X=100|LOCATION.Y=100\n"
              + "|RECORD=34|OWNERINDEX=1|TEXT=R1|LOCATION.X=100|LOCATION.Y=100\n"
              + "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k|LOCATION.X=100|LOCATION.Y=120\n").utf8).write(to: folder.appending(path: "A.SchDoc"))
    try Data("""
        [Design]
        [Document1]
        DocumentPath=A.SchDoc
        [ProjectVariant1]
        Description=A
        VariationCount=1
        Variation1=Designator=R1|UniqueId=\\RRRRRRR1|Kind=2|AlternatePart=22k|AltLibLink_DesignItemID=RES22K|AltLibLink_SourceLibraryName=Lib.SchLib|AltLibLink_IsSameFootprint=True
        [ProjectVariant2]
        Description=B
        VariationCount=0
        """.utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let a = try await project.compiled(variant: "A")
    #expect(a.components[0].comment == "22k" && WireList(a).components.map(\.comment) == ["22k"])
    let path = try #require(project.sheets.first).path
    let texts = try await project.sheetScene(at: path, variant: "A").scene.objects.compactMap { o -> (String, SceneColor?)? in
        if case let .text(t) = o.geometry { (t.text, o.color) } else { nil }
    }
    #expect(texts.contains { $0.0 == "22k" && $0.1 == SceneColor(red: 0, green: 0.6, blue: 0) } && !texts.contains { $0.0 == "10k" })
    let sheet = try await project.schematic(at: path).current.document.schematic
    let info = try #require(ObjectInfo.schematic(a.components[0].id, in: sheet, sheetName: "A.SchDoc", compiled: a, file: "A.SchDoc"))
    #expect(info.subtitle == "22k" && info.parameters.first { $0.name == "Comment" }?.value == "22k")

    let base = VariantMatrix(variants: project.projectVariants, compiled: try await project.compiled())
    let selected = VariantMatrix(variants: project.projectVariants, compiled: a)
    #expect(selected == base && selected.components[0].catalogKeys == ["LIB.SCHLIB\\RES"] && selected.components[0].comment == "10k")
    let items = "|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=Lib.SchLib\\RES|DESIGNITEMID=RES\n|RECORD=CatalogItem|UNIQUEID=Lib.SchLib\\RES22K|DESIGNITEMID=RES22K\n"
    let bom = BomTable(bom: ActiveBom(text: items), parts: selected)
    #expect(bom.lines.map(\.designators) == [["R1"], []] && bom.lines.map(\.variantQuantities) == [[0, 1], [1, 0]])
}

/// Navigation reads the compile's graph: a sheet-symbol edit reaches the navigator's tree with the next compile.
@Test func theNavigatorFollowsSheetSymbolEdits() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    func top(_ children: [String]) -> String {
        header + children.enumerated().map { "|RECORD=15|UNIQUEID=SSSSSSS\($0.offset)\n|RECORD=33|OWNERINDEX=\($0.offset * 2 + 1)|TEXT=\($0.element)\n" }.joined()
    }
    try binarySchematic(top(["A.SchDoc"])).write(to: folder.appending(path: "Top.SchDoc"))
    for name in ["A", "B"] { try Data(header.utf8).write(to: folder.appending(path: "\(name).SchDoc")) }
    try Data("[Design]\n[Document1]\nDocumentPath=Top.SchDoc\n[Document2]\nDocumentPath=A.SchDoc\n[Document3]\nDocumentPath=B.SchDoc\n".utf8)
        .write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    #expect(try await project.hierarchy().map(\.name) == ["Top.SchDoc", "B.SchDoc"])
    let session = try await project.schematic(at: try #require(project.sheets.first).path)
    try await session.apply(Transaction("symbol", base: await session.current.token, commands: [ReplaceSheet(text: top(["A.SchDoc", "B.SchDoc"]))]))
    let tree = try await project.hierarchy()
    #expect(tree.map(\.name) == ["Top.SchDoc"] && tree[0].children.map(\.name) == ["A.SchDoc", "B.SchDoc"])
}

/// A sheet evicted, changed on disk (a record inserted before the anchor, so its slot names another object) and opened
/// again is a new incarnation: an old key resolves to nothing rather than to whatever net holds that slot now.
@Test func keysOfAChangedFileDoNotMoveToAnotherNet() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func sheet(_ parts: [(designator: String, uid: String, label: String)]) -> String {
        "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n" + parts.enumerated().map { i, p in
            "|RECORD=1|UNIQUEID=\(p.uid)\n|RECORD=34|OWNERINDEX=\(i * 4 + 1)|TEXT=\(p.designator)\n"
                + "|RECORD=2|OWNERINDEX=\(i * 4 + 1)|LOCATION.X=0|LOCATION.Y=\(i * 100)|PINLENGTH=10|DESIGNATOR=1\n|RECORD=25|TEXT=\(p.label)|LOCATION.X=10|LOCATION.Y=\(i * 100)\n"
        }.joined()
    }
    let file = folder.appending(path: "A.SchDoc")
    try binarySchematic(sheet([("R1", "AAAAAAA1", "SIG")])).write(to: file)
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let first = try await project.compiled()
    let key = try #require(first.nets.first { $0.name == "SIG" }.map { _ in first.netKey(0) })
    await project.evict(keeping: [])
    // R0 inserted first: R1's pin now sits at another slot, and the old slot is R0's pin on net OTHER.
    try binarySchematic(sheet([("R0", "AAAAAAA0", "OTHER"), ("R1", "AAAAAAA1", "SIG")])).write(to: file)
    _ = try await project.schematic(at: try #require(project.sheets.first).path)
    let second = try await project.compiled()
    #expect(second.nets.map(\.name).sorted() == ["OTHER", "SIG"] && second.netName(key) == nil && second.objects(ofNet: key, onSheet: "A.SchDoc").isEmpty)
}

/// Every net key of the corpus projects resolves back to itself (pins, harness and bus members, channel copies, Repeat copies).
@Test func everyCorpusNetKeyRoundTrips() async throws {
    let count = try await checkCorpusNetKeys(environment: ProcessInfo.processInfo.environment)
    if count == 0 { try Test.cancel("No corpus projects available under \(Corpus.root.path) and \(Corpus.refs.path)") }
}

private func checkCorpusNetKeys(environment: [String: String]) async throws -> Int {
    let root = Corpus.root(environment: environment), refs = Corpus.refs(environment: environment)
    let projects = ["refs/imx6rex_openrex_v1i1/source/OpenRex_V1I1.PrjPcb", "boards/urukul/design/PCB/Urukul.PrjPCB",
                    "boards/oak-dm3370-rae/design/PCB/DM3370.PrjPcb", "boards/goomba-sb0041b/design/SB0040B.PrjPCB"]
    var exercised = 0
    for path in projects {
        let isReference = path.hasPrefix("refs/")
        let relative = path.dropFirst(isReference ? "refs/".count : "boards/".count)
        let url = (isReference ? refs : root).appending(path: String(relative))
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("Missing corpus project: \(url.path)"); continue
        }
        exercised += 1
        let compiled = try await ProjectSession.open(url).compiled()
        let keys = compiled.nets.indices.map(compiled.netKey)
        let wrong = keys.filter { compiled.netName($0) != $0 }
        #expect(!keys.isEmpty, "\(url.lastPathComponent): no net keys exercised")
        #expect(wrong.isEmpty && Set(keys).count == keys.count, "\(url.lastPathComponent): \(wrong.count) of \(keys.count) keys do not round-trip")
    }
    print("Exercised \(exercised) of \(projects.count) corpus projects")
    return exercised
}

@Test(arguments: [true, false])
func configuredCorpusProjectsRunAndEmptyCoverageCancels(populated: Bool) async throws {
    let folder = Corpus.package.appending(path: ".build/l5-corpus-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = folder.appending(path: "external-corpus"), refs = folder.appending(path: "external-refs")
    if populated {
        for file in [root.appending(path: "urukul/design/PCB/Urukul.PrjPCB"),
                     refs.appending(path: "imx6rex_openrex_v1i1/source/OpenRex_V1I1.PrjPcb")] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: file)
            try binarySchematic("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=25|TEXT=SIG\n")
                .write(to: file.deletingLastPathComponent().appending(path: "A.SchDoc"))
        }
    }
    let count = try await checkCorpusNetKeys(environment: ["SWIFTIUM_CORPUS": root.path, "SWIFTIUM_REFS": refs.path])
    #expect(count == (populated ? 2 : 0), "Configured roots must exercise both projects; empty roots must exercise zero")
}

/// Harness files are told apart by full path: two folders' `Types.Harness`, both locked with other entries, are a reported
/// conflict (the first kept), not one merged definition. A rewrite keeping the size and date is still read (no metadata
/// shortcut): other bytes compile again.
@Test func harnessFilesAreKeyedByPathAndAlwaysFingerprinted() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    for sub in ["a", "b"] { try FileManager.default.createDirectory(at: folder.appending(path: sub), withIntermediateDirectories: true) }
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    try Data((header + "|RECORD=218|LOCATIONCOUNT=2|X1=500|Y1=500|X2=600|Y2=500\n|RECORD=18|NAME=P|HARNESSTYPE=SPI|LOCATION.X=450|LOCATION.Y=500|WIDTH=50\n").utf8)
        .write(to: folder.appending(path: "A.SchDoc"))
    let a = folder.appending(path: "a/Types.Harness"), b = folder.appending(path: "b/Types.Harness")
    try Data("Locked;SPI=MOSI\n".utf8).write(to: a)
    try Data("Locked;SPI=MISO\n".utf8).write(to: b)
    try Data("[Design]\nAllowPortNetNames=1\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=a\\Types.Harness\n[Document3]\nDocumentPath=b\\Types.Harness\n".utf8)
        .write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let definitions = await project.harnessDefinitions()
    #expect(definitions.types == ["SPI": .init(entries: ["MOSI"], locked: true)] && definitions.files.count == 2)
    #expect(definitions.issues == ["Harness type SPI: Types.Harness and Types.Harness define it differently; Types.Harness's locked definition is used"])
    let first = try await project.snapshot()
    #expect(first.compiled.groups["SPI"]?.map { first.compiled.nets[$0].name } == ["P.MOSI"])
    // Same size, date set back: the new bytes are read.
    let date = try #require(try FileManager.default.attributesOfItem(atPath: a.path)[.modificationDate] as? Date)
    try Data("Locked;SPI=MOSX\n".utf8).write(to: a)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: a.path)
    let second = try await project.snapshot()
    #expect(second.id != first.id && second.compiled.groups["SPI"]?.map { second.compiled.nets[$0].name } == ["P.MOSX"])
}

/// A compile that fails is published as a failure (the app marks the last good compile stale and says why) rather than
/// silently publishing nothing; once the sheet reads again the next compile is published.
@Test func aFailedCompileIsPublishedAsAFailure() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    try Data((header + "|RECORD=1|UNIQUEID=AAAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n").utf8).write(to: folder.appending(path: "A.SchDoc"))
    try Data("not a schematic".utf8).write(to: folder.appending(path: "B.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    var publications = await project.publications().makeAsyncIterator()
    await project.select(variant: nil)
    guard case let .compileFailed(error, variant)? = await publications.next() else { Issue.record("no failure published"); return }
    #expect(variant == nil && !"\(error)".isEmpty)
    try Data((header + "|RECORD=1|UNIQUEID=BBBBBBBB\n|RECORD=34|OWNERINDEX=1|TEXT=R2\n").utf8).write(to: folder.appending(path: "B.SchDoc"))
    await project.select(variant: nil)
    // The sheet read anew is published as a version of it (other bytes), then compiled.
    var next = await publications.next()
    if case .version? = next { next = await publications.next() }
    guard case let .compiled(snapshot, _, _)? = next else { Issue.record("no compile published"); return }
    #expect(snapshot.compiled.components.count == 2)
}

@Test func openingASymlinkedFolderFindsItsProject() async throws {
    let temp = FileManager.default.temporaryDirectory
    let real = temp.appending(path: UUID().uuidString), link = temp.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    defer { try? FileManager.default.removeItem(at: link); try? FileManager.default.removeItem(at: real) }
    try Data("[Design]\n".utf8).write(to: real.appending(path: "P.PrjPcb"))
    let session = try await ProjectSession.open(link)
    #expect(session.url.lastPathComponent == "P.PrjPcb")
}

/// DF-92: the compile footprint check reads the enabled installed PcbLibs' names beside the project's; an unchanged installed
/// file keeps the snapshot, a changed one recompiles, an unreadable one is an issue.
@Test func compileFootprintCheckReadsInstalledPcbLibraries() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
        "|RECORD=44|OWNERINDEX=1", "|RECORD=45|OWNERINDEX=3|MODELTYPE=PCBLIB|MODELNAME=Footprint|ISCURRENT=T",
        "|RECORD=1|UNIQUEID=BBBBBBBB", "|RECORD=34|OWNERINDEX=5|TEXT=U2",
        "|RECORD=44|OWNERINDEX=5", "|RECORD=45|OWNERINDEX=7|MODELTYPE=PCBLIB|MODELNAME=Nowhere|ISCURRENT=T"]).write(to: folder.appending(path: "A.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let installed = folder.appending(path: "I.PcbLib")
    try LibraryFixture.pcb().write(to: installed)
    let store = DocumentStore()
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: store)
    func missing(_ snapshot: CompiledSnapshot) -> [String] { snapshot.compiled.violations.map(\.message).filter { $0.contains("footprint") } }
    #expect(missing(try await project.snapshot()).isEmpty)
    await store.setInstalledPcbLibraries([installed])
    let first = try await project.snapshot()
    #expect(missing(first) == ["Part U2 footprint Nowhere is missing from project and installed PCB libraries"])
    #expect(try await project.snapshot().id == first.id)
    let library = try await LibraryEditingSession.open(data: LibraryFixture.pcb(), url: installed, backingURL: installed)
    let version = await library.current
    _ = try await library.apply([.rename(version.document.order[0], "Nowhere")], base: version.token)
    try await library.save()
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: installed.path)
    let changed = try await project.snapshot()
    #expect(changed.id != first.id)
    #expect(missing(changed) == ["Part U1 footprint Footprint is missing from project and installed PCB libraries"])
    await store.setInstalledPcbLibraries([folder.appending(path: "Gone.PcbLib")])
    let gone = try await project.snapshot()
    #expect(gone.compiled.issues.contains { $0.hasPrefix("Installed PCB library Gone.PcbLib not checked:") })
    #expect(missing(gone).count == 2)
    // An unavailable entry alone is an issue and the check still runs (the list is not treated as empty).
    await store.setInstalledPcbLibraries([], unavailable: ["/nowhere/Lost.PcbLib"])
    let lost = try await project.snapshot()
    #expect(lost.compiled.issues.contains { $0.hasPrefix("Installed PCB library /nowhere/Lost.PcbLib not checked:") })
    #expect(missing(lost).count == 2)
    // A republication between compiles gives the new result at once.
    await store.setInstalledPcbLibraries([installed])
    let again = try await project.snapshot()
    #expect(again.id != lost.id && !again.compiled.issues.contains { $0.hasPrefix("Installed PCB library") })
    #expect(missing(again) == ["Part U1 footprint Footprint is missing from project and installed PCB libraries"])
    await project.close()
}

#if DEBUG
/// A tracking store's project counts one compile per merge build on its `compileDocument`, none for a cached snapshot, and a
/// reopened session keeps the ID.
@Test func aProjectCompileCountsOnceAndACachedSnapshotNone() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    try binarySchematic(header + "|RECORD=1|UNIQUEID=AAAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n").write(to: folder.appending(path: "A.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let store = DocumentStore()
    await store.trackWork()
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: store)
    _ = try await project.snapshot()
    #expect(WorkCount.count(.compile, project.compileDocument) == 1)
    _ = try await project.snapshot()
    #expect(WorkCount.count(.compile, project.compileDocument) == 1)
    let sheet = try await project.schematic(at: try #require(project.sheets.first).path)
    try await sheet.apply(Transaction("touch", base: await sheet.current.token, commands: [TouchSheet()]))
    _ = try await project.snapshot()
    #expect(WorkCount.count(.compile, project.compileDocument) == 2)
    #expect(try await project.reopened().compileDocument == project.compileDocument)
    await project.close()
    await store.untrackWork()
}
#endif

/// B1012: a binary request for an ASCII PcbDoc is refused before it creates the shared load the ASCII tab would join.
@Test func asciiPcbOpensAfterABinaryRequestForTheSameFile() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let board = folder.appending(path: "M.PcbDoc")
    try Data("|RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|\n".utf8).write(to: board)
    try Data("[Design]\n[Document1]\nDocumentPath=M.PcbDoc\n".utf8).write(to: folder.appending(path: "M.PrjPcb"))
    let project = try await ProjectSession.open(folder)
    // Both requests at once, as the navigator and the tab make them: the second joins the first's shared load.
    async let binary = Result { try await project.pcb(at: board.path) }
    async let ascii = Result { try await project.asciiPcb(at: board.path) }
    let (binaryResult, asciiResult) = await (binary, ascii)
    // Refused up front (no shared load), not failed by the binary reader.
    #expect({ if case .failure(let error) = binaryResult { error is ProjectSession.NotABinaryBoard } else { false } }())
    _ = try asciiResult.get()
    await project.close()
}
