import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// DF-1432: a renamed or removed net the writer refuses by a reference it does not rewrite gets the writer's reason before the
/// first check (`EcoApply.prescreen`), in the evaluate (no writer check) and the writer-checked plan alike; the other lines apply.
@Suite(.serialized) struct EcoApplyNetReferenceTests {
    /// The plan of `lines` on `data` (gate on), evaluate's and the writer-checked one, then evaluate's applied through the session:
    /// returns both plans' lines and the net names of the board after the apply.
    static func run(_ data: Data, _ lines: [EcoChange]) async throws -> (evaluated: [EcoChange], checked: [EcoChange], nets: Set<String>) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "eco-net-ref-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "B.PcbDoc")
        try data.write(to: file)
        return try await PcbDocument.$savesEcoChanges.withValue(true) {
            let project = try await ProjectSession.open(document: file, store: DocumentStore())
            let editor = try await project.pcbEditor(at: file.path)
            let current = await editor.current
            let (evaluated, delta) = EcoApply.plan(EcoDiff(changes: lines), current.document, writerCheck: false)
            let checked = EcoApply.plan(EcoDiff(changes: lines), current.document).lines
            let result = try await project.ecoApply(EcoPlan(lines: evaluated, delta: delta, pcb: file.path, version: current.token))
            #expect(result.version != current.token && !delta.isEmpty, "\(delta)")
            let b = await editor.current.document.board
            await project.close()
            return (evaluated, checked, Set(b.nets.ids.map { b.nets[$0]!.name }))
        }
    }

    static func board(rules: [String], streams: [(path: String, bytes: [UInt8])] = []) -> Data {
        PcbPrimitiveFixture.board(nets: ["GND", "VCC", "X", "X1", "Y"], streams: [("Nets6/Header", [5, 0, 0, 0])] + streams, clean: true, headers: true, rules: rules)
    }

    static let rules = ["|RULEKIND=Width|NAME=W|SCOPE1EXPRESSION=InNet('X')|SCOPE2EXPRESSION=All|ENABLED=TRUE|PRIORITY=1|UNIQUEID=WIDTHRUL",
                        "|RULEKIND=Width|NAME=D|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=InNet(\"y\")|ENABLED=TRUE|PRIORITY=2|UNIQUEID=WIDTHRU2"]

    /// A rule scope naming net X (`InNet('X')`) refuses its rename and its removal, and one naming Y in double quotes and another
    /// case its rename; X1 (X is a prefix of it) renames and removes. Scopes are refused, not rewritten (plan default).
    @Test func ruleScopeNetRenameAndRemovalGetTheRuleReason() async throws {
        let w = "The design rule W names net X: renaming or removing it is not saved yet"
        let renamed = try await Self.run(Self.board(rules: Self.rules), [EcoChange(.netRenamed, "X", before: "X", after: "X_NEW"), EcoChange(.netRenamed, "X1", before: "X1", after: "X2"),
                                                                         EcoChange(.netRenamed, "Y", before: "Y", after: "Y_NEW")])
        for plan in [renamed.evaluated, renamed.checked] {
            #expect(plan.map(\.reason) == [w, nil, "The design rule D names net Y: renaming or removing it is not saved yet"], "\(plan.map(\.reason))")
        }
        #expect(renamed.nets == ["GND", "VCC", "X", "X2", "Y"])
        let removed = try await Self.run(Self.board(rules: Self.rules), [EcoChange(.netRemoved, "X", before: "X"), EcoChange(.netRemoved, "X1", before: "X1")])
        for plan in [removed.evaluated, removed.checked] { #expect(plan.map(\.reason) == [w, nil], "\(plan.map(\.reason))") }
        #expect(removed.nets == ["GND", "VCC", "X", "Y"])
    }

    /// A `Connections6` line naming net X: its removal carries the writer's net renumber sentence in evaluate too (it used to pass
    /// evaluate and be re-planned at apply, `EcoReplanned`); removing X1 (no line) applies.
    @Test func connectionLineOfARemovedNetGetsTheWriterReason() async throws {
        let connection = PcbPrimitiveFixture.connection(net: 2, from: (0, 0), to: (3_000_000, 0))
        let result = try await Self.run(Self.board(rules: [], streams: [("Connections6/Data", connection)]),
                                        [EcoChange(.netRemoved, "X", before: "X"), EcoChange(.netRemoved, "X1", before: "X1")])
        let why = "Removing a net is not saved yet: Connections6/Data record 0 names net 2, which is removed"
        for plan in [result.evaluated, result.checked] { #expect(plan.map(\.reason) == [why, nil], "\(plan.map(\.reason))") }
        #expect(result.nets == ["GND", "VCC", "X", "Y"])
    }

    /// Urukul's board has a rule scoped `InNet('GND')` (both scopes): a GND rename or removal gets that rule's reason.
    @Test func urukulGroundRuleRefusesItsRename() async throws {
        let url = Corpus.root.appending(path: "urukul/design/PCB/Urukul.PcbDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Urukul board unavailable (SWIFTIUM_CORPUS)") }
        let document = try await PcbDocument.$savesEcoChanges.withValue(true) { try await PcbDocument(data: try Data(contentsOf: url)) }
        let lines = EcoApply.plan(EcoDiff(changes: [EcoChange(.netRenamed, "GND", before: "GND", after: "GND_ECO"), EcoChange(.netRemoved, "GND", before: "GND")]),
                                  document, writerCheck: false).lines
        for line in lines {
            #expect(line.reason?.hasPrefix("The design rule ") == true && line.reason?.hasSuffix(" names net GND: renaming or removing it is not saved yet") == true, "\(line.reason ?? "applied")")
        }
    }
}
