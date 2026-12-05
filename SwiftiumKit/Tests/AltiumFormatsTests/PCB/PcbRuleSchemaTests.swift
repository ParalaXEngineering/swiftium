import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

/// `PcbRuleSchema` (generated) and the schema-driven Rules6 field writes.
@Suite struct PcbRuleSchemaTests {
    /// A per-layer table shows the board's copper layers in stack order; other layers' keys stay in the record, unshown.
    @Test func perLayerKeysFollowTheBoardStack() {
        let keys = ["BOTTOMLAYER_MINWIDTH", "MIDLAYER30_MINWIDTH", "TOPLAYER_MINWIDTH", "MIDLAYER2_MINWIDTH", "MID LAYER 2_V5", "PAD.RELIEFENTRIES"]
        let saved = keys.map { PcbRules.NativeField(key: $0, value: "1mil", type: .length) }
        let stack = [PcbLayer(0x0100_0001), PcbLayer(0x0101_0001), PcbLayer(0x0100_0003), PcbLayer(0x0100_FFFF)]
        #expect(PcbRuleSchema.shown(saved, copper: stack).map(\.key)
                == ["TOPLAYER_MINWIDTH", "MIDLAYER2_MINWIDTH", "MID LAYER 2_V5", "BOTTOMLAYER_MINWIDTH", "PAD.RELIEFENTRIES"])
        #expect(PcbRuleSchema.copperLayer(ofKey: "MIDLAYER31_MINWIDTH") == nil && PcbRuleSchema.copperLayer(ofKey: "GAP") == nil)
    }

    @Test func opaqueEntryIsNotInherited() {
        let matrix = PcbClearanceMatrix("ClearanceObj_Track-ClearanceObj_Via:007;ClearanceObj_Arc-ClearanceObj_Hole:5")
        #expect(matrix.cell("Track", "Via") == nil && matrix.hasOpaqueEntry("Via", "Track") && matrix.hasOpaqueEntry("Track", "Via"))
        #expect(!matrix.hasOpaqueEntry("Arc", "Hole") && !matrix.hasOpaqueEntry("Arc", "Via"))
    }

    @Test func opaqueEntryBesideValidCellAndUnknownWord() {
        let matrix = PcbClearanceMatrix("ClearanceObj_Track-ClearanceObj_Via:5;ClearanceObj_Via-ClearanceObj_Track:007;ClearanceObj_Mystery-ClearanceObj_Track:007")
        #expect(matrix.cell("Track", "Via")?.ticks == 5 && matrix.hasOpaqueEntry("Track", "Via"))
        #expect(matrix.words(kind: "Clearance") == PcbClearanceMatrix.primitiveWords + ["Mystery"] && matrix.hasOpaqueEntry("Track", "Mystery"))
        #expect(matrix.cells.count == 1 && matrix.editableCells.isEmpty)
        #expect(PcbClearanceMatrix("ClearanceObj_Track-ClearanceObj_Via:5;ClearanceObj_Arc-ClearanceObj_Hole:6").editableCells.count == 2)
    }

    @Test func sparseMatrixListsEveryDocumentedType() {
        let text = "ClearanceObj_Track-ClearanceObj_Via:0;ClearanceObj_Mystery-ClearanceObj_Track:5;bad"
        let matrix = PcbClearanceMatrix(text)
        #expect(matrix.words(kind: "Clearance") == PcbClearanceMatrix.primitiveWords + ["Mystery"])
        #expect(matrix.words(kind: "BoardOutlineClearance") == PcbClearanceMatrix.primitiveWords + PcbClearanceMatrix.boundaryWords + ["Mystery"])
        #expect(PcbClearanceMatrix("").words(kind: "Clearance") == PcbClearanceMatrix.primitiveWords)
        // Zero is a saved cell; an absent pair is nil (inherited); either order finds a saved cell.
        #expect(matrix.cell("Via", "Track")?.ticks == 0 && matrix.cell("Arc", "Hole") == nil)
        var edited = matrix
        #expect(edited.set("Track", "Via", ticks: 9) && !edited.set("Arc", "Hole", ticks: 9))
        #expect(edited.text == "ClearanceObj_Track-ClearanceObj_Via:9;ClearanceObj_Mystery-ClearanceObj_Track:5;bad")
    }

    private typealias Ref = PcbConstraintEdit.RuleRef

    private static func record(_ kind: String, _ name: String, _ extra: String) -> [UInt8] {
        let text = "|SELECTION=FALSE|LAYER=TOP|LOCKED=FALSE|RULEKIND=\(kind)|NETSCOPE=AnyNet|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All"
            + "|NAME=\(name)|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=\(name.uppercased().prefix(8))" + extra
        let n = text.utf8.count + 1
        return [0, 0] + (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } + Array(text.utf8) + [0]
    }
    private static let guid = "{6ADCF1FD-A945-4D4B-B8AB-4FFA1CFE55DA}"
    private static let records: [[UInt8]] = [
        record("Clearance", "Clearance", "|GAP=10mil|GENERICCLEARANCE=10mil|OBJECTCLEARANCES=ClearanceObj_Track-ClearanceObj_Via:80000;ClearanceObj_Arc-ClearanceObj_SplitBarrior:0;odd"),
        record("Clearance", "Split", "|GAP=10mil|GENERICCLEARANCE=12mil"),
        record("RoutingVias", "Vias", "|VIASTYLE=Through Hole|MINWIDTH=20mil|WIDTH=25mil|MAXWIDTH=30mil|MINHOLEWIDTH=10mil|HOLEWIDTH=12mil|MAXHOLEWIDTH=14mil"),
        record("DiffPairsRouting", "Pairs", "|MINLIMIT=5mil|MOSTFREQGAP=6mil|MAXLIMIT=7mil|TOPLAYER_MINWIDTH=4mil|MIDLAYER1_MINWIDTH=4.5mil"
               + "|TOPLAYER_\(guid)_MINWIDTH=15mil|TOPLAYER_PREFWIDTH=5mil|TOPLAYER_MINGAP=5.5mil"),
        record("Width", "Layers", "|MINLIMIT=5mil|PREFEREDWIDTH=8mil|MAXLIMIT=10mil|TOPLAYER_MINWIDTH=4mil|MIDLAYER1_MINWIDTH=6mil"),
        record("Width", "Plain", "|MINLIMIT=5mil|PREFEREDWIDTH=8mil|MAXLIMIT=10mil"),
        record("SMDNeckDown", "Neck", "|PERCENT=50.000"),
        record("SMDNeckDown", "Odd", "|PERCENT=-5.000"),
        record("HoleSize", "Holes", "|ABSOLUTEVALUES=TRUE|MINLIMIT=1mil|MAXLIMIT=100mil|MINPERCENT=20.000|MAXPERCENT=80.000"),
        record("Width", "Driven", "|MINLIMIT=5mil|PREFEREDWIDTH=6mil|MAXLIMIT=7mil|TOPLAYER_PREFWIDTH=6mil|IMPEDANCEPROFILEDRIVEN=TRUE|IMPEDANCEPROFILEID={A}"),
        record("FabricationTestpoint", "Fab", "|ALLOWSIDETOP=TRUE|SIDE=3|USEGRID=TRUE"),
        record("RoomDefinition", "Room", "|CONFINEMENTSTYLE=ConfineIn|KIND0=0|VX0=0mil|VY0=0mil"),
        record("PolygonConnect", "Poly", "|CONNECTSTYLE=Relief|RELIEFENTRIES=4|POLYGONRELIEFANGLE=90 Angle"),
        record("RoutingPriority", "Priority", "|ROUTINGPRIORITY=0"),
        record("Height", "Height", "|MINHEIGHT=0mil|PREFHEIGHT=500mil|MAXHEIGHT=1000mil"),
        record("MatchedLengths", "Matched", "|TOLERANCE=10mil|USEDELAYUNITS=TRUE|DELAYTOLERANCE=1.000000"),
        record("Clearance", "Reversed", "|GENERICCLEARANCE=10mil|GAP=10mil"),
    ]
    private static let original = Data(TestCFB([
        ("Board6/Data", [1, 0, 0, 0, 0]),
        ("Rules6/Header", [UInt8(records.count), 0, 0, 0]),
        ("Rules6/Data", records.flatMap { $0 }),
    ]).bytes)

    private func document() async throws -> PcbDocument { try await PcbDocument(data: Self.original) }
    private func ref(_ d: PcbDocument, _ name: String) throws -> Ref { Ref(try #require(d.board.rules.rules.first { $0.name == name })) }
    private func value(_ d: PcbDocument, _ name: String, _ key: String) -> String? {
        d.board.rules.rules.first { $0.name == name }?.native.first { $0.key == key }?.value
    }
    private func refusal(_ d: PcbDocument, _ edits: [PcbConstraintEdit]) -> PcbConstraintEditError? {
        do { _ = try d.applying(edits); return nil } catch { return error as? PcbConstraintEditError }
    }
    private func value(_ d: PcbDocument, _ name: String, _ key: String, _ text: String) throws -> PcbConstraintEdit {
        .ruleValue(rule: try ref(d, name), key: key, value: text)
    }

    /// The counts the schema generator prints, which match coverage table.
    @Test func catalogMatchesTheSpecCoverage() {
        let kinds = PcbRuleSchema.kinds, rows = kinds.flatMap(\.fields)
        #expect(kinds.count == 70 && kinds.count(where: \.storageOnly) == 3)
        #expect(rows.count == 233 && PcbRuleSchema.common.count == 7)
        #expect([PcbRuleSchema.Confidence.confirmed, .likely, .unmapped].map { c in rows.count { $0.confidence == c } } == [123, 34, 76])
        #expect(rows.count(where: \.editable) == 119 && kinds.flatMap(\.groups).count == 15)
        #expect(rows.allSatisfy { !$0.editable || ($0.confidence != .unmapped && !$0.keys.isEmpty) })
        #expect(PcbRuleSchema.kind("clearance")?.kind == "Clearance" && PcbRuleSchema.kind("Testpoint")?.kind == "FabricationTestpoint")
        #expect(PcbRuleSchema.kind("SilkscreenOverComponentPads")?.kind == "SilkToSolderMaskClearance" && PcbRuleSchema.kind("Nope") == nil)
        let vias = PcbRuleSchema.kind("RoutingVias")!
        #expect(vias.groups == [["MINWIDTH", "WIDTH", "MAXWIDTH"], ["MINHOLEWIDTH", "HOLEWIDTH", "MAXHOLEWIDTH"]])
        #expect(PcbRuleSchema.kind("Clearance")!.fields[0].choices.map(\.label) == ["Different Nets Only", "Any Net", "Same Differential Pair"])
        for (pattern, key, match) in [("<CU>_MINWIDTH", "midlayer12_MINWIDTH", true), ("<CU>_MINWIDTH", "TOPLAYER_\(Self.guid)_MINWIDTH", false),
                                      ("<CU>_{guid}_MINWIDTH", "BOTTOMLAYER_\(Self.guid)_MINWIDTH", true), ("<CU>_MINWIDTH", "MIDLAYER_MINWIDTH", false),
                                      ("MID LAYER <n>_V5", "MID LAYER 30_V5", true), ("KIND<n>", "KIND", false), ("VIATEMPLATENAME#<n>", "VIATEMPLATENAME#2", true)] {
            #expect(PcbRuleSchema.matches(pattern, key) == match, "\(pattern) \(key)")
        }
    }

    /// B33: groups Z-Axis Clearance under Electrical, Wire Bonding under Routing and Back Drilling under High Speed;
    /// the reader's category follows the same catalog grouping the modal shows.
    @Test func categoriesFollowTheSpecTree() {
        for (kind, category) in [("BackDrilling", PcbRules.Category.highSpeed), ("ZAxisClearance", .electrical), ("WireBonding", .routing), ("Wirebond", .routing)] {
            #expect(PcbRules.Category(kind: kind) == category, "\(kind)")
            #expect(PcbRuleSchema.kind(kind)?.category == category, "\(kind)")
        }
        for schema in PcbRuleSchema.kinds { #expect(PcbRules.Category(kind: schema.kind) == schema.category, "\(schema.kind)") }
    }

    /// B34: the decoder labels each documented native field with its decoded row, whatever the saved order.
    @Test func decoderLabelsNativeFieldsWithTheirDecodedRows() async throws {
        let d = try await document()
        for name in ["Clearance", "Reversed"] {
            let rule = try #require(d.board.rules.rules.first { $0.name == name })
            let labels = Dictionary(uniqueKeysWithValues: rule.native.map { ($0.key, $0.label) })
            #expect(labels["GAP"] == "Gap" && labels["GENERICCLEARANCE"] == "Generic", "\(name)")
            #expect(Set(rule.constraints.map(\.key)).isSuperset(of: ["Gap", "Generic"]), "\(name)")
        }
        let width = try #require(d.board.rules.rules.first { $0.name == "Plain" })
        #expect(width.native.first { $0.key == "PREFEREDWIDTH" }?.label == "Preferred")
        #expect(width.native.first { $0.key == "NAME" }?.label == nil)
    }

    @Test func fieldsPairWithSavedValuesAndReadOnlyFieldsAreRefused() async throws {
        let d = try await document()
        let pairs = try #require(d.board.rules.rules.first { $0.name == "Pairs" })
        let values = PcbRuleSchema.kind(pairs.kind)!.values(pairs)
        #expect(values.first { $0.field.label == "Min Width" }?.saved.map(\.key) == ["TOPLAYER_MINWIDTH", "MIDLAYER1_MINWIDTH"])
        #expect(values.first { $0.field.label == "Max Width" }?.saved.isEmpty == true)
        for edit in [try value(d, "Fab", "ALLOWSIDETOP", "FALSE"), try value(d, "Fab", "SIDE", "1"), try value(d, "Vias", "VIASTYLE", "Through Hole"),
                     try value(d, "Matched", "DELAYTOLERANCE", "2"), try value(d, "Room", "VX0", "1mil"), try value(d, "Room", "LOCKED", "TRUE"),
                     // A profile-driven rule's preferred values are computed; a family with no saved key adds nothing.
                     try value(d, "Driven", "TOPLAYER_PREFWIDTH", "6.5mil"), try value(d, "Pairs", "<CU>_MAXWIDTH", "5mil")] {
            guard case .refused = refusal(d, [edit]) else { Issue.record("\(edit) accepted"); continue }
        }
        for edit in [try value(d, "Poly", "RELIEFENTRIES", "3"), try value(d, "Priority", "ROUTINGPRIORITY", "101"), try value(d, "Poly", "CONNECTSTYLE", "Spokes")] {
            guard case .invalidValue = refusal(d, [edit]) else { Issue.record("\(edit) accepted"); continue }
        }
        // Room side is a documented choice; heights are signed.
        let e = try d.applying([value(d, "Room", "LAYER", "bottom"), value(d, "Height", "MINHEIGHT", "-10mil"), value(d, "Poly", "RELIEFENTRIES", "2")])
        #expect(value(e, "Room", "LAYER") == "BOTTOM" && value(e, "Height", "MINHEIGHT") == "-10mil" && value(e, "Poly", "RELIEFENTRIES") == "2")
    }

    @Test func twinsAndKeyFamiliesWriteEverySavedKey() async throws {
        let d = try await document()
        let gap = try d.applying([value(d, "Clearance", "GAP", "8mil")])
        #expect(value(gap, "Clearance", "GAP") == "8mil" && value(gap, "Clearance", "GENERICCLEARANCE") == "8mil")
        guard case .refused = refusal(d, [try value(d, "Split", "GAP", "8mil")]) else { Issue.record("disagreeing twins edited"); return }
        let widths = try d.applying([value(d, "Pairs", "<CU>_MINWIDTH", "3mil")])
        #expect(value(widths, "Pairs", "TOPLAYER_MINWIDTH") == "3mil" && value(widths, "Pairs", "MIDLAYER1_MINWIDTH") == "3mil")
        #expect(value(widths, "Pairs", "TOPLAYER_\(Self.guid)_MINWIDTH") == "15mil" && value(widths, "Pairs", "BOTTOMLAYER_MINWIDTH") == nil)
        // A layer's minimum stays at or below its preferred value.
        guard case .invalidValue = refusal(d, [try value(d, "Pairs", "<CU>_MINWIDTH", "5.5mil")]) else { Issue.record("family above preferred accepted"); return }
        let back = try widths.applying([value(widths, "Pairs", "TOPLAYER_MINWIDTH", "4mil"), value(widths, "Pairs", "MIDLAYER1_MINWIDTH", "4.5mil")])
        #expect(back.constraintStreams.isEmpty)
    }

    /// A global width or gap edit is refused while the rule saves per-layer values of it (they differ in the corpus); the
    /// family edit sets every layer, and a rule without layer values keeps the global edit.
    @Test func globalEditsWithLayerValuesAndSubstackKeys() async throws {
        let d = try await document()
        for edit in [try value(d, "Layers", "MINLIMIT", "4.5mil"), try value(d, "Pairs", "MINLIMIT", "5.2mil")] {
            guard case .refused(let reason) = refusal(d, [edit]), reason.contains("per-layer values") else { Issue.record("\(edit) accepted"); continue }
        }
        let plain = try d.applying([value(d, "Plain", "MINLIMIT", "6mil"), value(d, "Layers", "PREFEREDWIDTH", "9mil")])
        #expect(value(plain, "Plain", "MINLIMIT") == "6mil" && value(plain, "Layers", "PREFEREDWIDTH") == "9mil")
        let all = try d.applying([value(d, "Layers", "<CU>_MINWIDTH", "4.5mil")])
        #expect(value(all, "Layers", "TOPLAYER_MINWIDTH") == "4.5mil" && value(all, "Layers", "MIDLAYER1_MINWIDTH") == "4.5mil" && value(all, "Layers", "MINLIMIT") == "5mil")
        // A saved substack key is a concrete key; `{guid}` in any case names the family.
        let key = "TOPLAYER_\(Self.guid)_MINWIDTH"
        let one = try d.applying([value(d, "Pairs", key, "14mil")])
        #expect(value(one, "Pairs", key) == "14mil" && value(one, "Pairs", "TOPLAYER_MINWIDTH") == "4mil")
        let family = try one.applying([value(one, "Pairs", "<cu>_{GUID}_minwidth", "13mil")])
        #expect(value(family, "Pairs", key) == "13mil" && value(family, "Pairs", "TOPLAYER_MINWIDTH") == "4mil")
        #expect(try family.applying([value(family, "Pairs", key.lowercased(), "15mil")]).constraintStreams.isEmpty)
    }

    @Test func documentedLowerBounds() async throws {
        let d = try await document()
        for edit in [try value(d, "Neck", "PERCENT", "-10"), try value(d, "Holes", "MINPERCENT", "-10"), try value(d, "Plain", "MINLIMIT", "0mil"),
                     try value(d, "Holes", "MINLIMIT", "-1mil"), try value(d, "Vias", "MINHOLEWIDTH", "-1mil"),
                     // "Nonnegative; N/A when matrix varies": the later clause does not drop the bound.
                     try value(d, "Clearance", "GAP", "-2mil")] {
            guard case .invalidValue = refusal(d, [edit]) else { Issue.record("\(edit) accepted"); continue }
        }
        // Inclusive zero, a positive minimum, and a saved out-of-range value written back unchanged are accepted.
        #expect(refusal(d, [try value(d, "Neck", "PERCENT", "0"), try value(d, "Plain", "MINLIMIT", "0.0001mil"), try value(d, "Odd", "PERCENT", "-5")]) == nil)
    }

    @Test func rangeGroupsAndWholeBatchRefusal() async throws {
        let d = try await document()
        for (key, text) in [("MINWIDTH", "26mil"), ("MAXWIDTH", "24mil"), ("HOLEWIDTH", "15mil"), ("MAXHOLEWIDTH", "11mil"),
                            // The hole must fit the land of the same rank.
                            ("MINWIDTH", "9mil"), ("MAXHOLEWIDTH", "31mil")] {
            guard case .invalidValue(key: key, _, _) = refusal(d, [try value(d, "Vias", key, text)]) else { Issue.record("\(key)=\(text) accepted"); continue }
        }
        #expect(refusal(d, [try value(d, "Vias", "HOLEWIDTH", "13mil")]) == nil)
        guard case .invalidValue = refusal(d, [try value(d, "Height", "PREFHEIGHT", "1001mil")]) else { Issue.record("height order broken"); return }
        // Any refusal refuses the whole batch with the first error; the document is unchanged.
        let bad = try value(d, "Vias", "MINWIDTH", "26mil"), worse = try value(d, "Fab", "ALLOWSIDETOP", "FALSE")
        let first = refusal(d, [bad]), fine = try value(d, "Height", "MAXHEIGHT", "900mil")
        #expect(first != nil && refusal(d, [fine, bad, worse]) == first)
        #expect(refusal(d, [fine, worse]) == refusal(d, [worse]) && refusal(d, [fine]) == nil)
        #expect(d.constraintStreams.isEmpty && value(d, "Height", "MAXHEIGHT") == "1000mil")
    }

    @Test func clearanceMatrixCellEdits() async throws {
        let text = "ClearanceObj_Track-ClearanceObj_Via:80000;ClearanceObj_Arc-ClearanceObj_SplitBarrior:0;odd"
        var matrix = PcbClearanceMatrix(text)
        #expect(matrix.text == text && matrix.entries.count == 3 && PcbClearanceMatrix("").entries.isEmpty)
        #expect(matrix.cells == [.init("Track", "Via", ticks: 80000), .init("Arc", "SplitBarrior", ticks: 0)])
        #expect(PcbClearanceMatrix.cell("ClearanceObj_Track-ClearanceObj_Via:+5") == nil && !matrix.set("Via", "Track", ticks: 1))
        let d = try await document(), clearance = try ref(d, "Clearance")
        let e = try d.applying([.ruleClearance(rule: clearance, first: "Arc", second: "SplitBarrior", value: "7.874mil"),
                                .ruleClearance(rule: clearance, first: "Track", second: "Via", value: "90000")])
        #expect(value(e, "Clearance", "OBJECTCLEARANCES") == "ClearanceObj_Track-ClearanceObj_Via:90000;ClearanceObj_Arc-ClearanceObj_SplitBarrior:78740;odd")
        let back = try e.applying([.ruleClearance(rule: clearance, first: "Arc", second: "SplitBarrior", value: "0"),
                                   .ruleClearance(rule: clearance, first: "Track", second: "Via", value: "8mil")])
        #expect(back.constraintStreams.isEmpty)
        for edit: PcbConstraintEdit in [.ruleClearance(rule: clearance, first: "Via", second: "Track", value: "1mil"),
                                        .ruleClearance(rule: try ref(d, "Split"), first: "Track", second: "Via", value: "1mil"),
                                        .ruleClearance(rule: try ref(d, "Vias"), first: "Track", second: "Via", value: "1mil")] {
            guard case .refused = refusal(d, [edit]) else { Issue.record("\(edit) accepted"); continue }
        }
        guard case .invalidValue = refusal(d, [.ruleClearance(rule: clearance, first: "Track", second: "Via", value: "-1mil")]) else { Issue.record("negative cell accepted"); return }
    }

    /// Every corpus rule kind has a schema; every saved key of an editable choice field (once per kind and board) takes each
    /// documented value and then its own, back to the source bytes; every saved OBJECTCLEARANCES prints byte-exactly and takes one cell edit.
    @Test func corpusChoicesAndClearanceMatrices() async throws {
        let files = Corpus.files().filter { $0.pathExtension.lowercased() == "pcbdoc" }
        var boards = 0, choiceEdits = 0, matrices = 0, cells = 0, cellEdits = 0
        for url in files {
            guard let data = try? Data(contentsOf: url, options: .alwaysMapped), (try? CompoundFile(data: data)) != nil,
                  let d = try? await PcbDocument(data: data), d.source.stream("Rules6/Data") != nil, !d.board.rules.rules.isEmpty else { continue }
            boards += 1
            var editedCell = false, tried: Set<String> = []
            for rule in d.board.rules.rules {
                #expect(PcbRuleSchema.kind(rule.kind) != nil, "\(url.lastPathComponent): \(rule.kind)")
                // Each kind's key once per board: FanoutControl alone has 335 records.
                for field in rule.native where tried.insert(rule.kind + " " + field.key.uppercased()).inserted {
                    guard let choices = try? RulesEditor.writable(rule.kind, field.key.uppercased()).choices, !choices.isEmpty else { continue }
                    for choice in choices {
                        let set = try d.applying([.ruleValue(rule: Ref(rule), key: field.key, value: choice.value)])
                        let after = try #require(set.board.rules.rules.first { $0.index == rule.index })
                        // Only that value changes, in place.
                        #expect(after.native.map(\.key) == rule.native.map(\.key))
                        #expect(zip(after.native, rule.native).filter { $0.0.value != $0.1.value }.allSatisfy { $0.0.key == field.key && $0.0.value == choice.value })
                        let back = try set.applying([.ruleValue(rule: Ref(after), key: field.key, value: field.value)])
                        #expect(back.constraintStreams.isEmpty, "\(url.lastPathComponent) \(rule.name) \(field.key)=\(choice.value)")
                        choiceEdits += 1
                    }
                }
                guard let saved = rule.native.first(where: { $0.key.uppercased() == "OBJECTCLEARANCES" }) else { continue }
                let matrix = PcbClearanceMatrix(saved.value)
                #expect(matrix.text == saved.value && matrix.cells.count == matrix.entries.count, "\(url.lastPathComponent) \(rule.name)")
                matrices += 1; cells += matrix.cells.count
                guard !editedCell, let cell = matrix.cells.first else { continue }
                editedCell = true
                let edited = try d.applying([.ruleClearance(rule: Ref(rule), first: cell.first, second: cell.second, value: String(cell.ticks + 1))])
                let text = try #require(edited.board.rules.rules.first { $0.index == rule.index }?.native.first { $0.key == saved.key }?.value)
                #expect(PcbClearanceMatrix(text).cells == [.init(cell.first, cell.second, ticks: cell.ticks + 1)] + matrix.cells.dropFirst())
                let back = try edited.applying([.ruleClearance(rule: Ref(rule), first: cell.first, second: cell.second, value: String(cell.ticks))])
                #expect(back.constraintStreams.isEmpty)
                cellEdits += 1
            }
        }
        guard boards > 0 else { try Test.cancel("no binary PcbDoc with Rules6 under \(Corpus.root.path)") }
        print("corpus rule schema: \(boards) boards, \(choiceEdits) choice edits, \(matrices) matrices (\(cells) cells), \(cellEdits) cell edits")
    }
}
