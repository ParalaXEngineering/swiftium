import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

@testable import AltiumFormats

/// ECO E2 (eco-sync plan): net, class, parameter and source link edits behind `savesEcoChanges`. Each ON path writes, reopens
/// with our reader and keeps every stream it does not edit byte for byte; OFF refuses with `ecoChangeRefusal`.
@Suite struct EcoSaveTests {
    static func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    static func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    static let classes = ["|KIND=0|NAME=All Nets|SUPERCLASS=TRUE|SELECTED=FALSE", "|KIND=0|NAME=PWR|UNIQUEID=PWRCLASS|SUPERCLASS=FALSE|M0=VCC|SELECTED=FALSE",
                          "|KIND=1|NAME=Parts|UNIQUEID=PARTSCLS|SUPERCLASS=FALSE|M0=U1|SELECTED=FALSE"]
    static let parameters = ["|PRIMITIVEID=|ID=Component#0|COUNT=2", "|NAME=Value|VALUE=10k", "|NAME=Tol|VALUE=1%"]

    /// One `PrimitiveGuids` entry: type id, ordinal, 16 identity bytes `seed`.
    static func guid(_ kind: Int, _ ordinal: Int, _ seed: UInt8) -> [UInt8] { le(kind) + le(ordinal) + [UInt8](repeating: seed, count: 16) }
    /// The nets' entries (0x0208, one per Nets6 record, as bunny_brain) and the polygon's (0x040A).
    static let guids = [guid(0x0208, 0, 0xA0), guid(0x0208, 1, 0xA1), guid(0x040A, 0, 0xB0)]

    /// `PcbPrimitiveFixture` (nets GND, VCC with a UNIQUEID each; polygon 0 on VCC here, its RESTORENET `restore`) with Nets6, Classes6
    /// and PrimitiveParameters and their Headers (PrimitiveParameters counts groups: one). `plane` names VCC as an internal plane's
    /// net (Board6), `guids` adds PrimitiveGuids (`guids`), `fromTo` a FromTos6 record naming VCC.
    static func data(rules: [String] = [], plane: Bool = false, restore: String = "VCC", guids: Bool = false, fromTo: Bool = false, groups: [String] = parameters, classes: [String] = classes) -> Data {
        var extra: [(path: String, bytes: [UInt8])] = [("Nets6/Header", le(2)), ("Polygons6/Header", le(1)), ("Classes6/Data", classes.flatMap(props)), ("Classes6/Header", le(classes.count)),
                                                       ("PrimitiveParameters/Data", groups.flatMap(props)), ("PrimitiveParameters/Header", le(groups.filter { $0.contains("|COUNT=") }.count))]
        if guids { extra += [("PrimitiveGuids/Data", Self.guids.flatMap { $0 }), ("PrimitiveGuids/Header", le(Self.guids.count))] }
        if fromTo { extra += [("FromTos6/Data", props("|NET=VCC|FROMPAD=U1-1|TOPAD=U2-1")), ("FromTos6/Header", le(1))] }
        return PcbPrimitiveFixture.board(nets: ["GND|UNIQUEID=AAAAAAAA", "VCC|UNIQUEID=BBBBBBBB"],
                                         pairs: "|LAYERPAIR0LOW=TOP|LAYERPAIR0HIGH=BOTTOM|LAYERPAIR1LOW=TOP|LAYERPAIR1HIGH=MID1" + (plane ? "|PLANE2NETNAME=VCC" : ""),
                                         streams: extra, clean: true, polygons: ["|LAYER=TOP|NAME=P|NET=1|RESTORENET=\(restore)"], headers: true, rules: rules)
    }
    static func open(_ gate: Bool, rules: [String] = [], plane: Bool = false, restore: String = "VCC", guids: Bool = false, fromTo: Bool = false) async throws -> PcbDocument {
        try await PcbDocument.$savesEcoChanges.withValue(gate) { try await PcbDocument(data: data(rules: rules, plane: plane, restore: restore, guids: guids, fromTo: fromTo)) }
    }

    /// Saves `d` (commit check first, D7), verifies it, reopens it and returns the reopened document; every stream outside
    /// `edited` equals the opened file's.
    static func saved(_ d: PcbDocument, edited: Set<String>) async throws -> PcbDocument {
        #expect(try d.checkWritable())
        var exclusions: [(path: String, range: Range<Int>)] = []
        let out = try d.preservingOutput(exclusions: &exclusions)
        try d.verifyPreservedStreams(out.data, reread: out.reread)
        try await d.verifySaved(out.data)
        let before = try streams(d.source.container.data), after = try streams(out.data)
        #expect(Set(before.keys) == Set(after.keys))
        for (path, bytes) in before where !edited.contains(path) { #expect(after[path] == bytes, "\(path) changed") }
        return try await PcbDocument(data: out.data)
    }

    static func streams(_ data: Data) throws -> [String: Data] {
        let file = try CompoundFile(data: data)
        return Dictionary(file.streams.map { ($0.path, Data(file.bytes(of: $0))) }, uniquingKeysWith: { a, _ in a })
    }

    /// Stream `path` of `d`'s file cut at `|` and NUL (property tokens).
    static func tokens(_ d: PcbDocument, _ path: String) throws -> [String] {
        String(decoding: try #require(try streams(d.source.container.data)[path]), as: UTF8.self).split(whereSeparator: { $0 == "|" || $0 == "\0" }).map(String.init)
    }

    /// The `PrimitiveGuids` entries of `d`'s file of type `kind`, as (ordinal, identity) in stream order.
    static func guidEntries(_ d: PcbDocument, kind: UInt32) throws -> [(ordinal: Int, identity: Data)] {
        let data = try #require(try streams(d.source.container.data)["PrimitiveGuids/Data"])
        return stride(from: 0, to: data.count, by: 24).compactMap { at in
            let e = Data(data[data.startIndex + at..<data.startIndex + at + 24])
            let k = e.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }, o = e.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
            return k == kind ? (Int(o), Data(e.dropFirst(8))) : nil
        }
    }

    /// `classes` with every net class member and pair net named `old` (any case) named `new`.
    static func renamed(_ classes: PcbClasses, _ old: String, to new: String) -> PcbClasses {
        var c = classes
        func name(_ n: String) -> String { n.lowercased() == old.lowercased() ? new : n }
        for i in c.netClasses.indices { c.netClasses[i].members = c.netClasses[i].members.map(name) }
        for i in c.differentialPairs.indices { c.differentialPairs[i].positiveNet = name(c.differentialPairs[i].positiveNet); c.differentialPairs[i].negativeNet = name(c.differentialPairs[i].negativeNet) }
        return c
    }

    static func refused(_ d: PcbDocument, _ reason: String) {
        var exclusions: [(path: String, range: Range<Int>)] = []
        do { _ = try d.preservingOutput(exclusions: &exclusions); Issue.record("saved") } catch { #expect(error as? PcbWriteError == .unsupported(reason), "\(error)") }
        #expect(throws: PcbWriteError.self) { try d.checkWritable() }
    }

    @Test func renameToALongerNameSaves() async throws {
        var d = try await Self.open(true)
        try d.board.nets.update(NetID(d.board.document, 1)!, to: Net(name: "VCC_3V3_LONGER"))
        // The class naming VCC must follow (the delta's `classes`), else the save refuses.
        Self.refused(d, "A class or differential pair still names net VCC")
        d.board.classes = Self.renamed(d.board.classes, "VCC", to: "VCC_3V3_LONGER")
        let r = try await Self.saved(d, edited: ["Nets6/Data", "Classes6/Data", "Polygons6/Data"])
        #expect(r.board.nets.ids.map { r.board.nets[$0]!.name } == ["GND", "VCC_3V3_LONGER"])
        #expect(r.board.classes.netClasses[1].members == ["VCC_3V3_LONGER"])
        // DF-1433: the polygon's RESTORENET follows the rename.
        #expect(try Self.tokens(r, "Polygons6/Data").contains("RESTORENET=VCC_3V3_LONGER"))
        var off = try await Self.open(false)
        try off.board.nets.update(NetID(off.board.document, 1)!, to: Net(name: "VCC_3V3_LONGER"))
        Self.refused(off, PcbDocument.ecoChangeRefusal)
    }

    /// A same-length rename saves with the gate off, but not while a class still names the old name.
    @Test func sameLengthRenameWithTheGateOffChecksReferences() async throws {
        var off = try await Self.open(false)
        try off.board.nets.update(NetID(off.board.document, 1)!, to: Net(name: "VDD"))
        Self.refused(off, "A class or differential pair still names net VCC")
    }

    @Test func renameNamedInARuleScopeRefuses() async throws {
        var d = try await Self.open(true, rules: ["|RULEKIND=Width|NAME=W|SCOPE1EXPRESSION=InNet('VCC')|SCOPE2EXPRESSION=All|ENABLED=TRUE|PRIORITY=1|UNIQUEID=WIDTHRUL"])
        try d.board.nets.update(NetID(d.board.document, 1)!, to: Net(name: "VDD"))
        Self.refused(d, "The design rule W names net VCC: renaming or removing it is not saved yet")
    }

    /// Board6 `PLANE<n>NETNAME` names a net by name: renaming or removing it refuses, the class rewrite notwithstanding.
    @Test func renameOfAPlaneNetRefuses() async throws {
        var d = try await Self.open(true, plane: true)
        try d.board.nets.update(NetID(d.board.document, 1)!, to: Net(name: "VDD"))
        d.board.classes = Self.renamed(d.board.classes, "VCC", to: "VDD")
        Self.refused(d, "Net VCC names an internal plane: renaming or removing it is not saved yet")
        var off = try await Self.open(false, plane: true)
        try off.board.nets.update(NetID(off.board.document, 1)!, to: Net(name: "VDD"))
        off.board.classes = Self.renamed(off.board.classes, "VCC", to: "VDD")
        Self.refused(off, PcbDocument.ecoChangeRefusal)
    }

    @Test func appendedNetSavesWithARowOnIt() async throws {
        var d = try await Self.open(true)
        let net = d.board.nets.append(Net(name: "NEW1"), source: .generated)
        let fill = FillID(d.board.document, 0)!
        var row = try #require(d.board.fills[fill])
        row.header.net = net
        try d.board.fills.update(fill, to: row)
        let r = try await Self.saved(d, edited: ["Nets6/Data", "Nets6/Header", "Fills6/Data"])
        #expect(r.board.nets.ids.map { r.board.nets[$0]!.name } == ["GND", "VCC", "NEW1"])
        #expect(r.board.fills[FillID(r.board.document, 0)!]?.header.net?.slot == 2)
    }

    /// An appended net past a dead slot (an ECO evaluate attempt took slot 2 from the document counter) saves at ordinal 2, and
    /// the row on it follows: by name after the reopen.
    @Test func appendedNetPastADeadSlotSavesAtTheNextOrdinal() async throws {
        var d = try await Self.open(true)
        try d.board.nets.remove(d.board.nets.append(Net(name: "TRIED"), source: .generated))
        let net = d.board.nets.append(Net(name: "NEW1"), source: .generated)
        try #require(net.slot == 3)
        let fill = FillID(d.board.document, 0)!
        var row = try #require(d.board.fills[fill])
        row.header.net = net
        try d.board.fills.update(fill, to: row)
        let r = try await Self.saved(d, edited: ["Nets6/Data", "Nets6/Header", "Fills6/Data"])
        #expect(r.board.nets.ids.map { r.board.nets[$0]!.name } == ["GND", "VCC", "NEW1"])
        let saved = try #require(r.board.fills[FillID(r.board.document, 0)!]?.header.net)
        #expect(saved.slot == 2 && r.board.nets[saved]?.name == "NEW1")
    }

    /// An appended net does not share its sibling's UNIQUEID.
    @Test func appendedNetsGetOwnUniqueIDs() async throws {
        var d = try await Self.open(true)
        _ = d.board.nets.append(Net(name: "NEW1"), source: .generated)
        _ = d.board.nets.append(Net(name: "NEW2"), source: .generated)
        var exclusions: [(path: String, range: Range<Int>)] = []
        let out = try d.preservingOutput(exclusions: &exclusions)
        let text = String(decoding: try #require(try Self.streams(out.data)["Nets6/Data"]), as: UTF8.self)
        let ids = text.components(separatedBy: "UNIQUEID=").dropFirst().map { String($0.prefix(8)) }
        #expect(ids.count == 4 && Set(ids).count == 4, "\(ids)")
    }

    /// EC3: net 0 removed, its copper no-net; VCC (net 1) becomes ordinal 0 in every record header and the polygon's NET.
    @Test func removedNetRenumbersLaterNets() async throws {
        var d = try await Self.open(true)
        let doc = d.board.document
        func clear<S: PrimitiveStorage>(_ table: inout Table<S>) throws {
            for id in Array(table.ids) where table[id]!.header.net?.slot == 0 { var row = table[id]!; row.header.net = nil; try table.update(id, to: row) }
        }
        try clear(&d.board.tracks); try clear(&d.board.pads); try clear(&d.board.vias)
        try d.board.nets.remove(NetID(doc, 0)!)
        let r = try await Self.saved(d, edited: ["Nets6/Data", "Nets6/Header", "Tracks6/Data", "Pads6/Data", "Vias6/Data", "Arcs6/Data", "Fills6/Data", "Polygons6/Data"])
        let b = r.board
        #expect(b.nets.ids.map { b.nets[$0]!.name } == ["VCC"])
        #expect(b.arcs[ArcID(b.document, 0)!]?.header.net?.slot == 0)
        #expect(b.fills[FillID(b.document, 0)!]?.header.net?.slot == 0)
        #expect(b.polygons[PolygonID(b.document, 0)!]?.net?.slot == 0)
        #expect(b.tracks[TrackID(b.document, 0)!]?.header.net == nil)
        var off = try await Self.open(false)
        try off.board.nets.remove(NetID(off.board.document, 0)!)
        Self.refused(off, PcbDocument.ecoChangeRefusal)
    }

    /// DF-1433: PrimitiveGuids 0x0208 is one entry per net. Removing GND drops its entry and VCC's moves to ordinal 0 (its own
    /// identity); the polygon's RESTORENET naming the removed GND is emptied (the polygon stays on VCC, renumbered to 0).
    @Test func removedNetRenumbersItsGuidAndEmptiesRestoreNet() async throws {
        var d = try await Self.open(true, restore: "GND", guids: true)
        let doc = d.board.document
        func clear<S: PrimitiveStorage>(_ table: inout Table<S>) throws {
            for id in Array(table.ids) where table[id]!.header.net?.slot == 0 { var row = table[id]!; row.header.net = nil; try table.update(id, to: row) }
        }
        try clear(&d.board.tracks); try clear(&d.board.pads); try clear(&d.board.vias)
        try d.board.nets.remove(NetID(doc, 0)!)
        let r = try await Self.saved(d, edited: ["Nets6/Data", "Nets6/Header", "Tracks6/Data", "Pads6/Data", "Vias6/Data", "Arcs6/Data", "Fills6/Data", "Polygons6/Data",
                                                 "PrimitiveGuids/Data", "PrimitiveGuids/Header"])
        let entries = try Self.guidEntries(r, kind: 0x0208)
        #expect(entries.map(\.ordinal) == [0] && entries.map(\.identity) == [Data(repeating: 0xA1, count: 16)])
        #expect(try Self.guidEntries(r, kind: 0x040A).map(\.ordinal) == [0])
        #expect(try Self.streams(r.source.container.data)["PrimitiveGuids/Header"] == Data(Self.le(2)))
        let tokens = try Self.tokens(r, "Polygons6/Data")
        #expect(tokens.contains("NET=0") && tokens.contains("RESTORENET="), "\(tokens)")
    }

    /// DF-1433: an appended net gets one 0x0208 entry at the next ordinal with a new identity; the others keep their bytes.
    @Test func appendedNetAddsItsGuid() async throws {
        var d = try await Self.open(true, guids: true)
        _ = d.board.nets.append(Net(name: "NEW1"), source: .generated)
        let r = try await Self.saved(d, edited: ["Nets6/Data", "Nets6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header"])
        let entries = try Self.guidEntries(r, kind: 0x0208)
        try #require(entries.map(\.ordinal) == [0, 1, 2])
        #expect(!Self.guids.map { Data($0.dropFirst(8)) }.contains(entries[2].identity))
        let saved = try #require(try Self.streams(r.source.container.data)["PrimitiveGuids/Data"])
        #expect(saved.prefix(72) == Data(Self.guids.flatMap { $0 }))
        #expect(try Self.streams(r.source.container.data)["PrimitiveGuids/Header"] == Data(Self.le(4)))
    }

    /// A FromTos6 `NET` names a net by name: a rename refuses (the class rewrite notwithstanding).
    @Test func renameOfAFromToNetRefuses() async throws {
        var d = try await Self.open(true, fromTo: true)
        try d.board.nets.update(NetID(d.board.document, 1)!, to: Net(name: "VDD"))
        d.board.classes = Self.renamed(d.board.classes, "VCC", to: "VDD")
        Self.refused(d, "Net VCC names a record of FromTos6/Data: renaming or removing it is not saved yet")
    }

    /// B1441: the last component class of the board is auto-generated (Altium's "Outside Board Components", KIND 3):
    /// the appended class clones the last user class instead and carries neither AUTOGENERATEDCLASS nor AUTOGENERATEDCLASSKIND.
    @Test func appendedClassIsNotCloneOfAnAutoGeneratedOne() async throws {
        let auto = "|KIND=1|NAME=Outside Board Components|UNIQUEID=AUTOCLS|SUPERCLASS=FALSE|AUTOGENERATEDCLASS=TRUE|SELECTED=FALSE|AUTOGENERATEDCLASSKIND=3"
        let data = Self.data(classes: Self.classes + [auto])
        var d = try await PcbDocument.$savesEcoChanges.withValue(true) { try await PcbDocument(data: data) }
        d.board.classes.componentClasses.append(.init(name: "ECO_PARTCLASS", members: ["U1"], uniqueID: PcbClasses.uniqueID(forNewClass: "ECO_PARTCLASS", kind: "1")))
        let r = try await Self.saved(d, edited: ["Classes6/Data", "Classes6/Header"])
        let added = try #require(r.board.classes.componentClasses.last)
        #expect(added.name == "ECO_PARTCLASS" && !added.builtIn && added.members == ["U1"])
        let tokens = try Self.tokens(r, "Classes6/Data")   // only the opened auto-generated class keeps them
        #expect(tokens.filter { $0 == "AUTOGENERATEDCLASS=TRUE" }.count == 1 && tokens.filter { $0.hasPrefix("AUTOGENERATEDCLASSKIND") }.count == 1)
    }

    @Test func classMembersAndAppendedClassSave() async throws {
        var d = try await Self.open(true)
        var classes = d.board.classes
        #expect(classes.netClasses.map(\.name) == ["All Nets", "PWR"])
        classes.netClasses[1].members = ["VCC", "GND"]
        classes.netClasses.append(.init(name: "SIG", members: ["GND"], uniqueID: PcbClasses.uniqueID(forNewClass: "SIG", kind: "0")))
        classes.componentClasses[0].members = []
        d.board.classes = classes
        let r = try await Self.saved(d, edited: ["Classes6/Data", "Classes6/Header"])
        #expect(r.board.classes.netClasses.map(\.members) == [[], ["VCC", "GND"], ["GND"]])
        #expect(r.board.classes.netClasses[2].name == "SIG")
        #expect(r.board.classes.componentClasses[0].members.isEmpty)
        var off = try await Self.open(false)
        off.board.classes = classes
        Self.refused(off, PcbDocument.ecoChangeRefusal)
    }

    /// A net class and a component class of one name get different ids; an existing id is avoided.
    @Test func newClassIDsDifferByKindAndAvoidExisting() {
        let net = PcbClasses.uniqueID(forNewClass: "SIG", kind: "0"), part = PcbClasses.uniqueID(forNewClass: "SIG", kind: "1")
        #expect(net != part && net.count == 8)
        #expect(PcbClasses.uniqueID(forNewClass: "SIG", kind: "0", avoiding: [net]) != net)
    }

    /// DF-1435: `namesNetObjects` (the byte scan in place of the `(ID|KIND)=Net(?![A-Za-z])` regex) finds what the regex found.
    @Test func netObjectScanMatchesTheRegex() {
        for (text, hit) in [("|ID=Net|", true), ("|KIND=Net", true), ("|PRIMITIVEID=Net3", true), ("ID=Net\u{e9}", true), ("|ID=Nets|", false),
                            ("|ID=NetClass", false), ("|ND=Net|", false), ("=Net", false), ("|ID=net|", false), ("|NAME=Net|", false), ("", false)] {
            #expect(PcbDocument.namesNetObjects(Data(text.utf8)) == hit, "\(text)")
        }
        let slice = Data("xx|KIND=Net|".utf8).dropFirst(2)
        #expect(PcbDocument.namesNetObjects(slice))
    }

    /// PrimitiveParameters/Header counts groups, not records: the edited stream keeps Header 1 (the fixture's).
    @Test func componentParametersSave() async throws {
        var d = try await Self.open(true)
        #expect(d.board.componentParameters[0] == ["Value": "10k", "Tol": "1%"])
        d.board.componentParameters[0] = ["Value": "4.7k", "Mfr": "ACME"]
        let r = try await Self.saved(d, edited: ["PrimitiveParameters/Data"])
        #expect(r.board.componentParameters[0] == ["Value": "4.7k", "Mfr": "ACME"])
        // A component with no parameter group refuses.
        d.board.componentParameters[1] = ["Value": "1"]
        var exclusions: [(path: String, range: Range<Int>)] = []
        #expect(throws: PcbWriteError.self) { _ = try d.preservingOutput(exclusions: &exclusions) }
        #expect(throws: PcbWriteError.self) { try d.ecoCheck() }
        var off = try await Self.open(false)
        off.board.componentParameters[0] = ["Value": "4.7k"]
        Self.refused(off, PcbDocument.ecoChangeRefusal)
    }

    /// DF-1434 (ti's layout): a System variant group (the vault link) before the default group. A value edited and a parameter
    /// removed in the group storing it, an added one in the default group; the System group's bytes stay. A NAME stored in both
    /// groups refuses (pre-screen and save).
    @Test func componentParametersSaveWithASystemGroup() async throws {
        let groups = ["|PRIMITIVEID=|ID=Component#0|VARIANTGUID=System|APPURTENANCE=System|COUNT=1", "|NAME=Component.ItemGUID|VALUE=ED1D",
                      "|PRIMITIVEID=|ID=Component#0|COUNT=2", "|NAME=Value|VALUE=10k", "|NAME=Tol|VALUE=1%"]
        var d = try await PcbDocument.$savesEcoChanges.withValue(true) { try await PcbDocument(data: Self.data(groups: groups)) }
        #expect(d.board.componentParameters[0] == ["Component.ItemGUID": "ED1D", "Value": "10k", "Tol": "1%"])
        #expect(d.parameterGroupRefusals[0] == nil)
        d.board.componentParameters[0] = ["Component.ItemGUID": "ED1D", "Value": "4.7k", "Mfr": "ACME"]
        try d.ecoCheck()
        let r = try await Self.saved(d, edited: ["PrimitiveParameters/Data"])
        #expect(r.board.componentParameters[0] == ["Component.ItemGUID": "ED1D", "Value": "4.7k", "Mfr": "ACME"])
        let cut = try #require(r.source.stream("PrimitiveParameters/Data"))
        let names = try PcbDocument.wholeRecords(cut).map { PcbDocument.properties($0)["NAME"] ?? "COUNT=" + (PcbDocument.properties($0)["COUNT"] ?? "") }
        #expect(names == ["COUNT=1", "Component.ItemGUID", "COUNT=2", "Value", "Mfr"], "\(names)")
        var twice = try await PcbDocument.$savesEcoChanges.withValue(true) {
            try await PcbDocument(data: Self.data(groups: Array(groups.dropLast(2)) + ["|NAME=Component.ItemGUID|VALUE=X", "|NAME=Value|VALUE=10k"]))
        }
        #expect(twice.parameterGroupRefusals[0] == PcbDocument.duplicateParameter("Component.ItemGUID"))
        twice.board.componentParameters[0]?["Value"] = "1k"
        Self.refused(twice, PcbDocument.duplicateParameter("Component.ItemGUID"))
        // The evaluate check (`ecoCheck`) refuses it from the pre-screen's map, without rewriting PrimitiveParameters.
        #expect(throws: PcbWriteError.self) { try twice.ecoCheck() }
    }

    @Test func relinkToALongerSourceUniqueIDSaves() async throws {
        var d = try await Self.open(true)
        let id = ComponentID(d.board.document, 0)!
        var c = try #require(d.board.components[id])
        c.sourceUniqueID = "\\ABCDEFGH\\IJKLMNOP"
        try d.board.components.update(id, to: c)
        let r = try await Self.saved(d, edited: ["Components6/Data"])
        #expect(r.board.components[ComponentID(r.board.document, 0)!]?.sourceUniqueID == "\\ABCDEFGH\\IJKLMNOP")
        var off = try await Self.open(false)
        try off.board.components.update(ComponentID(off.board.document, 0)!, to: c)
        Self.refused(off, PcbDocument.ecoChangeRefusal)
    }

    /// One corpus copy (read from SWIFTIUM_CORPUS, never written): a net renamed longer and one added; the reopen lists both.
    @Test func corpusRenameAndAddNet() async throws {
        guard ProcessInfo.processInfo.environment["SWIFTIUM_CORPUS"] != nil else { try Test.cancel("SWIFTIUM_CORPUS is not set") }
        let url = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PCBdoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("bunny_brain_D.PCBdoc is not in the corpus") }
        let data = try Data(contentsOf: url)
        var d = try await PcbDocument.$savesEcoChanges.withValue(true) { try await PcbDocument(data: data) }
        // The first net nothing names by name (a rule scope, plane, from-to or union naming it refuses).
        let scopes = d.board.rules.rules.map { ($0.scope1 + " " + $0.scope2 + " " + $0.raw.map(\.value).joined(separator: " ")).lowercased() }
        let first = try #require((0..<UInt32(d.board.nets.slotCount)).compactMap { NetID(d.board.document, $0) }.first { id in
            let n = d.board.nets[id]!.name.lowercased()
            return !scopes.contains { $0.contains(n) } && !d.netsNamedByName.keys.contains(n)
        })
        let name = try #require(d.board.nets[first]).name
        try d.board.nets.update(first, to: Net(name: name + "_RENAMED"))
        d.board.classes = Self.renamed(d.board.classes, name, to: name + "_RENAMED")
        _ = d.board.nets.append(Net(name: "ECO_NEW"), source: .generated)
        #expect(try d.checkWritable())
        var exclusions: [(path: String, range: Range<Int>)] = []
        let out = try d.preservingOutput(exclusions: &exclusions)
        try d.verifyPreservedStreams(out.data, reread: out.reread)
        try await d.verifySaved(out.data)
        let reopened = try await PcbDocument(data: out.data), r = reopened.board
        let names = r.nets.ids.map { r.nets[$0]!.name }
        #expect(names[Int(first.slot)] == name + "_RENAMED" && names.last == "ECO_NEW" && names.count == d.board.nets.count)
        // DF-1433: bunny_brain stores one 0x0208 entry per net (94); the appended net gets the 95th.
        let entries = try Self.guidEntries(reopened, kind: 0x0208)
        #expect(entries.count == r.nets.count && entries.map(\.ordinal) == Array(0..<r.nets.count))
    }

    /// A corpus board copy (never written in place), gate on; nil when SWIFTIUM_CORPUS or the file is missing (the test cancels).
    static func corpus(_ path: String) async throws -> PcbDocument {
        guard ProcessInfo.processInfo.environment["SWIFTIUM_CORPUS"] != nil else { try Test.cancel("SWIFTIUM_CORPUS is not set") }
        let url = Corpus.root.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("\(path) is not in the corpus") }
        let data = try Data(contentsOf: url)
        return try await PcbDocument.$savesEcoChanges.withValue(true) { try await PcbDocument(data: data) }
    }

    /// Saves `d` (commit check, verify, reopen check) and returns the reopened document.
    static func savedCopy(_ d: PcbDocument) async throws -> PcbDocument {
        #expect(try d.checkWritable())
        var exclusions: [(path: String, range: Range<Int>)] = []
        let out = try d.preservingOutput(exclusions: &exclusions)
        try d.verifyPreservedStreams(out.data, reread: out.reread)
        try await d.verifySaved(out.data)
        return try await PcbDocument(data: out.data)
    }

    /// DF-1433: a polygon net renamed on a corpus copy, the reopen's RESTORENET carries the new name. bunny_brain's polygon nets
    /// are all named by rule scopes (the rename refuses), so: the first polygon net of these boards whose RESTORENET names it and
    /// whose rename nothing refuses.
    @Test func corpusPolygonNetRename() async throws {
        let boards = ["cw308t-stm32f/design/altium_src/CW308T_STM32F415.PcbDoc", "azure-mt3620-exmstlp/design/Altium P-MT3620EXMSTLP-2-0/P-MT3620EXMSTLP-2-0.PcbDoc",
                      "wr-switch-scb/design/SCB_SAM9G45/uTCA_MCH_PCB3.pcbdoc", "einsy-rambo/design/Einsy_Rambo.PcbDoc"]
        var reasons: [String] = []
        for path in boards {
            let opened = try await Self.corpus(path)
            let stored = try Self.tokens(opened, "Polygons6/Data")
            for net in Set(opened.board.polygons.ids.compactMap { opened.board.polygons[$0]!.net }).sorted(by: { $0.slot < $1.slot }) {
                var d = opened
                let name = d.board.nets[net]!.name
                guard stored.contains("RESTORENET=\(name)") else { continue }
                try d.board.nets.update(net, to: Net(name: name + "_ECO"))
                d.board.classes = Self.renamed(d.board.classes, name, to: name + "_ECO")
                if let why = d.netReferenceRefusal() { reasons.append(why); continue }
                let tokens = try Self.tokens(try await Self.savedCopy(d), "Polygons6/Data")
                #expect(tokens.contains("RESTORENET=\(name)_ECO") && !tokens.contains("RESTORENET=\(name)"), "\(path) \(name)")
                print("corpusPolygonNetRename: \(path) net \(name)")
                return
            }
        }
        Issue.record("no corpus polygon net can be renamed: \(reasons)")
    }
}
