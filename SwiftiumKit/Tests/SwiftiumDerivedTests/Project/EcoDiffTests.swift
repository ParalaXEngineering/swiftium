import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumDerived

/// ECO compare (eco-sync-plan E1, "Matching and the net rules" 1-9): parts R1-R4 with pins 1-3, a board with one component per
/// part (pads 1-3), schematic nets written by hand over the compiled parts, board pad nets as given. One fixture per rule.
@Suite struct EcoDiffTests {
    static let top = PcbLayer(0x0100_0001), multi = PcbLayer(0x0103_000F)
    static let parts = ["R1", "R2", "R3", "R4"]
    /// In sync: A and B on R1-R3, C on R4.
    static let nets = ["A": ["R1.1", "R2.1", "R3.1"], "B": ["R1.2", "R2.2", "R3.2"], "C": ["R4.1", "R4.2"]]
    static let pads = ["R1.1": "A", "R2.1": "A", "R3.1": "A", "R1.2": "B", "R2.2": "B", "R3.2": "B", "R4.1": "C", "R4.2": "C"]

    static func net(_ board: inout Board, _ name: String) -> NetID {
        board.nets.ids.first { board.nets[$0]?.name == name } ?? board.nets.append(Net(name: name))
    }
    @discardableResult static func pad(_ board: inout Board, _ component: ComponentID?, _ designator: String, _ net: String?, flags: UInt16 = 0x000C) -> PadID {
        let shape = PadShape(shape: 1, sizeX: 50, sizeY: 50), id = net.map { Self.net(&board, $0) }
        return board.pads.append(Pad(header: PrimitiveHeader(layer: multi, flags: flags, net: id, component: component), designator: designator, x: 0, y: 0,
                                     top: shape, middle: shape, bottom: shape, holeSize: 20, rotation: 0, plated: true, stackMode: 0))
    }
    @discardableResult static func component(_ board: inout Board, _ designator: String, source: String, locked: Bool = false) -> ComponentID {
        board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: designator, pattern: "0402", uniqueID: "PCB" + designator,
                                      sourceUniqueID: source, locked: locked))
    }

    /// The compare's lines as `kind subject before>after ! reason`.
    static func compare(_ schematic: [String: [String]] = nets, _ padNets: [String: String] = pads, parts: [String] = parts, footprints: Set<String>? = nil,
                        classes: [String: [String]] = [:], boardClasses: [String: [String]] = [:],
                        board edit: (inout Board) -> Void = { _ in }, project change: (inout CompiledProject) -> Void = { _ in }) throws -> [String] {
        try diff(schematic, padNets, parts: parts, footprints: footprints, classes: classes, boardClasses: boardClasses, board: edit, project: change).changes.map {
            "\($0.kind.rawValue) \($0.subject) \($0.before)>\($0.after)" + ($0.reason.map { " ! " + $0 } ?? "")
        }
    }
    static func diff(_ schematic: [String: [String]] = nets, _ padNets: [String: String] = pads, parts: [String] = parts, footprints: Set<String>? = nil,
                     classes: [String: [String]] = [:], boardClasses: [String: [String]] = [:],
                     board edit: (inout Board) -> Void = { _ in }, project change: (inout CompiledProject) -> Void = { _ in }) throws -> EcoDiff {
        var sheet = TestSheet()
        for (k, p) in parts.enumerated() { sheet.part(p, "ID" + p, pins: (1...3).map { (String($0), 1000 * (k + 1), 100 * $0) }) }
        var board = Board()
        _ = board.layers.append(.init(layer: top, name: "L1", stackPosition: 0))
        for d in Self.parts {
            let c = component(&board, d, source: "\\ID" + d)
            for p in 1...3 { pad(&board, c, String(p), padNets["\(d).\(p)"]) }
        }
        edit(&board)
        var project = CompiledProject(sheets: [("A.SchDoc", try sheet.connectivity())], options: .init(), pcb: PCBSide(board: board, netClasses: boardClasses))
        project.netClasses = classes
        project.nets = schematic.map { name, pins in
            CompiledProject.Net(name: name, nameSource: "netLabel", members: pins.map { key in
                let (d, pin) = (String(key.split(separator: ".")[0]), String(key.split(separator: ".")[1]))
                let k = project.components.firstIndex { $0.reference == d }!
                return CompiledProject.Member(component: k, designator: d, pin: pin, pinName: "", id: project.components[k].id)
            }, namers: [], pcbNets: [])
        }.sorted { $0.name < $1.name }
        change(&project)
        return EcoDiff.compare(project, board: board, footprints: footprints)
    }
    static func index(_ project: CompiledProject, _ reference: String) -> Int { project.components.firstIndex { $0.reference == reference }! }

    @Test func inSyncIsEmpty() throws {
        #expect(try Self.compare() == [])
    }

    @Test func partAddedNeedsItsFootprint() throws {
        let edit: (inout CompiledProject) -> Void = { $0.components[Self.index($0, "R5")].placedFootprint = "0603" }
        // Footprints unknown: applicable here, the apply looks it up (E3 P3).
        #expect(try Self.compare(parts: Self.parts + ["R5"], project: edit) == ["componentAdded R5 >0603"])
        #expect(try Self.compare(parts: Self.parts + ["R5"], footprints: ["0402"], project: edit)
                == ["componentAdded R5 >0603 ! Footprint 0603 not found in the project PCB libraries or the catalog"])
        // A part without a footprint is BOM-only.
        #expect(try Self.compare(parts: Self.parts + ["R5"]) == [])
    }

    @Test func removedComponentHasASourceLinkPcbOnlyHasNone() throws {
        let lines = try Self.compare(board: { board in
            let r9 = Self.component(&board, "R9", source: "\\IDR9", locked: true)
            Self.pad(&board, r9, "1", nil)
            Self.component(&board, "R8", source: "\\IDR8")
            Self.component(&board, "FID1", source: "")
        })
        #expect(lines == ["componentRemoved R8 0402>", "componentRemoved R9 0402> ! Component is locked", "pcbOnlyComponent FID1 0402>"])
    }

    @Test func designatorCommentAndParameters() throws {
        let lines = try Self.compare(board: { board in
            let r1 = board.components.ids.first { board.components[$0]?.designator == "R1" }!
            var c = board.components[r1]!; c.designator = "R10"; try! board.components.update(r1, to: c)
            board.componentParameters[r1.slot] = ["Tolerance": "5%", "Power": "0.1W"]
        }, project: { project in
            let r1 = Self.index(project, "R1")
            project.components[r1].placedComment = "10k"
            project.components[r1].placedParameters = ["TOLERANCE": "1%"]
        })
        #expect(lines == ["designator R10 R10>R1", "comment R10 >10k", "parameter R10 Power 0.1W>", "parameter R10 TOLERANCE 5%>1%"])
    }

    @Test func fallbackMatchIsARelinkAndKeepsPads() throws {
        let stale: (inout Board) -> Void = { board in
            let r2 = board.components.ids.first { board.components[$0]?.designator == "R2" }!
            var c = board.components[r2]!; c.sourceUniqueID = "\\STALE"; try! board.components.update(r2, to: c)
        }
        #expect(try Self.compare(board: stale) == ["relink R2 \\STALE>\\IDR2"])
        // Two PCB components fall back to the same part: ambiguous.
        // Both keep their pads' nets: no pin line, not even for the second one.
        let lines = try Self.compare(board: { board in stale(&board); Self.pad(&board, Self.component(&board, "R2", source: "\\OTHER"), "1", "A") })
        #expect(lines == ["relink R2 \\OTHER>\\IDR2 ! Ambiguous match: R2 names several parts", "relink R2 \\STALE>\\IDR2 ! Ambiguous match: R2 names several parts"])
    }

    @Test func footprintChangeIsApplicable() throws {
        let lines = try Self.compare(project: { $0.components[Self.index($0, "R1")].placedFootprint = "0603" })
        #expect(lines == ["footprintChanged R1 0402>0603"])
    }

    /// E3 P3: an added part's pins count in pins(S) (automatic D: R4.3 and R5.2, two pins, so it is added); `parts` gives the target
    /// net of each pin of the added part and of the changed one (R5.3 and R1.3 on no net: absent), and the added part's link,
    /// comment and transferred parameters.
    @Test func addedAndChangedPartsExposeTheirPinNets() throws {
        let schematic = Self.nets.merging(["A": ["R1.1", "R2.1", "R3.1", "R5.1"], "D": ["R4.3", "R5.2"]]) { $1 }
        let diff = try Self.diff(schematic, parts: Self.parts + ["R5"], project: { project in
            let r5 = Self.index(project, "R5")
            project.components[r5].placedFootprint = "0603"; project.components[r5].placedComment = "10k"
            project.components[r5].placedParameters = ["Tolerance": "1%", "Comment": "10k", "Value": "*", "Note": "a=b"]
            project.components[Self.index(project, "R1")].placedFootprint = "0603"
            project.nets[project.nets.firstIndex { $0.name == "D" }!].nameSource = "automatic"
        })
        let lines = diff.changes.map { "\($0.kind.rawValue) \($0.subject) \($0.before)>\($0.after)" }
        #expect(lines == ["componentAdded R5 >0603", "footprintChanged R1 0402>0603", "netAdded D >D", "pinNet R4.3 >D"])
        #expect(diff.parts["R5"]?.nets == ["1": "A", "2": "D"] && diff.changedParts["R1"]?.nets == ["1": "A", "2": "B"] && diff.parts["R1"] == nil)
        #expect(diff.parts["R5"]?.uniqueIDPath == "\\IDR5" && diff.parts["R5"]?.comment == "10k" && diff.parts["R5"]?.parameters == ["Tolerance": "1%", "Value": "", "Note": "a{}b"])
    }

    /// A re-annotated part (PCB R5, schematic R6) with a footprint change and a new part R5: the same subject "R5", each with its own pin nets.
    @Test func addedAndChangedPartsWithOneSubjectKeepTheirOwnNets() throws {
        let schematic = Self.nets.merging(["A": ["R1.1", "R2.1", "R3.1", "R5.1"], "B": ["R1.2", "R2.2", "R3.2", "R6.1"]]) { $1 }
        let diff = try Self.diff(schematic, parts: Self.parts + ["R5", "R6"], board: { board in
            let c = Self.component(&board, "R5", source: "\\IDR6")
            for p in 1...3 { Self.pad(&board, c, String(p), nil) }
        }, project: { project in
            project.components[Self.index(project, "R5")].placedFootprint = "0603"
            project.components[Self.index(project, "R6")].placedFootprint = "0603"
        })
        #expect(diff.parts["R5"]?.nets == ["1": "A"] && diff.changedParts["R5"]?.nets == ["1": "B"])
    }

    /// An added part (R5) and a changed one (R1, board 0402) carry their own footprint link to the catalog lookup: the current
    /// model's `MODELDATAFILE0` as stored, the catalog row (table, design item ID) and the catalog keys naming the DbLib.
    @Test func placementPartsCarryTheirFootprintLink() throws {
        var sheet = TestSheet()
        for (k, p) in ["R1", "R5"].enumerated() {
            let owner = sheet.records.count
            sheet.part(p, "ID" + p, pins: [("1", 1000 * (k + 1), 100)], "|SOURCELIBRARYNAME=Parts.DbLib|DATABASETABLENAME=Res|DESIGNITEMID=RC-\(p)")
            let list = sheet.add("|RECORD=44|OWNERINDEX=\(owner)")
            sheet.add("|RECORD=45|OWNERINDEX=\(list)|MODELTYPE=PCBLIB|MODELNAME=0603|MODELDATAFILE0=D:\\Lib\\\(p).PcbLib|ISCURRENT=T")
        }
        var board = Board()
        _ = board.layers.append(.init(layer: Self.top, name: "L1", stackPosition: 0))
        Self.component(&board, "R1", source: "\\IDR1")
        let project = CompiledProject(sheets: [("A.SchDoc", try sheet.connectivity())], options: .init(), pcb: PCBSide(board: board))
        let diff = EcoDiff.compare(project, board: board)
        #expect(diff.changes.filter { $0.kind == .componentAdded || $0.kind == .footprintChanged }.map { "\($0.kind.rawValue) \($0.subject)" } == ["componentAdded R5", "footprintChanged R1"])
        for (p, part) in [("R5", diff.parts["R5"]), ("R1", diff.changedParts["R1"])] {
            #expect(part?.footprintPath == "D:\\Lib\\\(p).PcbLib" && part?.row == PartProjectKey(table: "Res", designItemID: "RC-\(p)"))
            #expect(part?.catalogKeys.contains("PARTS.DBLIB/RES\\RC-\(p)") == true)
        }
    }

    /// Rule 3: S keeps N and N differs from name(S).
    @Test func renameKeepsCopper() throws {
        var nets = Self.nets; nets["SIG"] = nets.removeValue(forKey: "A")
        #expect(try Self.compare(nets) == ["netRenamed A A>SIG"])
    }

    /// Rule 3: swaps are legal, final names only.
    @Test func swapRenamesBoth() throws {
        let nets = ["A": Self.nets["B"]!, "B": Self.nets["A"]!, "C": Self.nets["C"]!]
        #expect(try Self.compare(nets) == ["netRenamed A A>B", "netRenamed B B>A"])
    }

    /// Rule 3: the new name is used by a PCB net rule 7 keeps.
    @Test func renameOntoAKeptNameIsAProblem() throws {
        var nets = Self.nets; nets["D"] = nets.removeValue(forKey: "C")
        let lines = try Self.compare(nets, board: { Self.pad(&$0, nil, "", "D") })
        #expect(lines == ["netRenamed C C>D ! PCB net D stays (free pads or PCB-only components use it)", "pcbOnlyNet D D>"])
    }

    /// Rules 1 and 4: several S on one N; the heavier keeps it, the other is added and its pads move.
    @Test func splitKeeperByWeight() throws {
        let nets = ["A": ["R1.1", "R2.1"], "E": ["R3.1", "R4.1", "R4.3"], "B": Self.nets["B"]!]
        var pads = Self.pads; pads["R4.1"] = "A"; pads["R4.3"] = "A"; pads["R4.2"] = nil
        #expect(try Self.compare(nets, pads) == ["netAdded A >A", "netRenamed A A>E", "pinNet R1.1 E>A", "pinNet R2.1 E>A"])
    }

    /// Rule 1 ties: equal weight, `N = name(S)` first, then natural order of name(S).
    @Test func splitTieRules() throws {
        var pads = Self.pads; pads["R4.1"] = "A"; pads["R4.2"] = nil
        let byName = ["E": ["R1.1", "R2.1"], "A": ["R3.1", "R4.1"], "B": Self.nets["B"]!]
        #expect(try Self.compare(byName, pads) == ["netAdded E >E", "pinNet R1.1 A>E", "pinNet R2.1 A>E"])
        let natural = ["Y": ["R1.1", "R2.1"], "X": ["R3.1", "R4.1"], "B": Self.nets["B"]!]
        #expect(try Self.compare(natural, pads) == ["netAdded Y >Y", "netRenamed A A>X", "pinNet R1.1 X>Y", "pinNet R2.1 X>Y"])
        // Equal weight on two PCB nets for one S: the natural order of N keeps A, B is removed.
        #expect(try Self.compare(["Z": ["R1.1", "R2.1"]], ["R1.1": "A", "R2.1": "B"]) == ["netRenamed A A>Z", "netRemoved B B>", "pinNet R2.1 B>Z"])
    }

    /// Rule 4: S1 outweighs S2 on A and keeps it; S2 falls back to its next net C and renames it.
    @Test func lighterNetKeepsItsNextNet() throws {
        var pads = Self.pads; pads["R4.1"] = "A"; pads["R4.2"] = "A"; pads["R4.3"] = "C"
        let nets = ["A": Self.nets["A"]!, "S2": ["R4.1", "R4.2", "R4.3"], "B": Self.nets["B"]!]
        #expect(try Self.compare(nets, pads) == ["netRenamed C C>S2", "pinNet R4.1 A>S2", "pinNet R4.2 A>S2"])
    }

    /// Rule 5: S on several PCB nets keeps one; its other pads change net; a PCB net left without keeper is removed.
    @Test func mergeRemovesTheOtherNet() throws {
        let nets = ["A": Self.nets["A"]! + ["R4.1", "R4.2"], "B": Self.nets["B"]!]
        #expect(try Self.compare(nets) == ["netRemoved C C>", "pinNet R4.1 C>A", "pinNet R4.2 C>A"])
    }

    static func automatic(_ names: String...) -> (inout CompiledProject) -> Void {
        { p in for k in p.nets.indices where names.contains(p.nets[k].name) { p.nets[k].nameSource = "automatic" } }
    }

    /// Rule 6 (DF-1431): an unnamed net with one linked pin keeps no PCB net; its pad goes to no net.
    @Test func unnamedSinglePinNetLeavesItsPadWithNoNet() throws {
        let nets = ["A": ["R1.1", "R2.1"], "N3": ["R3.1"], "B": Self.nets["B"]!, "C": Self.nets["C"]!]
        #expect(try Self.compare(nets, project: Self.automatic("N3")) == ["pinNet R3.1 A>"])
        // Alone on its PCB net: the net is removed, and the removal implies the pad's (no pinNet line).
        #expect(try Self.compare(["N1": ["R1.1"]], ["R1.1": "A"], project: Self.automatic("N1")) == ["netRemoved A A>"])
    }

    /// Rule 6: an unnamed single-pin net whose exact name the board already has keeps that net (never added).
    @Test func unnamedSinglePinNetKeepsABoardNetOfItsName() throws {
        var pads = Self.pads; pads["R3.1"] = "N3"
        #expect(try Self.compare(["A": ["R1.1", "R2.1"], "N3": ["R3.1"], "B": Self.nets["B"]!, "C": Self.nets["C"]!], pads, project: Self.automatic("N3")) == [])
    }

    /// Rule 8 (owner EC7): a pad with no pin in the schematic gets no net; the line is applicable (no reason).
    @Test func padWithNoPinClearsItsNet() throws {
        #expect(try Self.compare(board: { board in
            let r1 = board.components.ids.first { board.components[$0]?.designator == "R1" }!
            Self.pad(&board, r1, "9", "A")
        }) == ["pinNet R1.9 A>"])
    }

    /// An empty schematic comment makes no comment line.
    @Test func emptySchematicCommentIsNoLine() throws {
        #expect(try Self.compare(board: { board in
            let r1 = board.components.ids.first { board.components[$0]?.designator == "R1" }!
            board.componentParameters[r1.slot] = ["Comment": "0402"]
        }) == [])
    }

    /// t21-ecoextra (Altium's change order): an empty or `*` schematic value transfers as an empty one, so it is added to a
    /// board lacking the parameter and equals a board's empty value; a board parameter the part lacks is dropped (`drops`).
    @Test func emptyAndStarValuesTransferAsEmpty() throws {
        func lines(_ board: [String: String], _ part: [String: String]) throws -> [String] {
            try Self.compare(board: { b in
                let r1 = b.components.ids.first { b.components[$0]?.designator == "R1" }!
                b.componentParameters[r1.slot] = board
            }, project: { $0.components[Self.index($0, "R1")].placedParameters = part })
        }
        #expect(try lines(["Tolerance": "1%"], ["TOLERANCE": "1%", "Value": "*"]) == ["parameter R1 Value >"])
        #expect(try lines(["Tolerance": "1%"], ["TOLERANCE": "1%", "Value": ""]) == ["parameter R1 Value >"])
        #expect(try lines(["Tolerance": "1%", "Value": ""], ["TOLERANCE": "1%", "Value": "*"]) == [])
        #expect(try lines(["Tolerance": "1%", "Note": ""], ["TOLERANCE": "1%"]) == ["parameter R1 Note >"])
        let diff = try Self.diff(board: { b in
            let r1 = b.components.ids.first { b.components[$0]?.designator == "R1" }!
            b.componentParameters[r1.slot] = ["Note": ""]
        }, project: { $0.components[Self.index($0, "R1")].placedParameters = ["Value": ""] })
        #expect(diff.changes.map { "\($0.subject) \($0.drops)" }.sorted() == ["R1 Note true", "R1 Value false"])
    }

    /// Rule 6 (DF-1431): a net with one linked pin and a user name is kept, or added when the board has no net for it.
    @Test func namedSinglePinNetIsKeptOrAdded() throws {
        let nets = ["A": ["R1.1", "R2.1"], "N3": ["R3.1"], "B": Self.nets["B"]!, "C": Self.nets["C"]!]
        #expect(try Self.compare(nets) == ["netAdded N3 >N3", "pinNet R3.1 A>N3"])
        #expect(try Self.compare(["A": ["R1.1"]], ["R1.1": "A"]) == [])
        #expect(try Self.compare(["A": ["R1.1"]], [:]) == ["netAdded A >A", "pinNet R1.1 >A"])
    }

    /// Rule 6: two or more linked pins and no PCB net: added; a name rule 7 keeps is a problem.
    @Test func netAdded() throws {
        var pads = Self.pads; pads["R4.1"] = nil; pads["R4.2"] = nil
        #expect(try Self.compare(Self.nets, pads) == ["netAdded C >C", "pinNet R4.1 >C", "pinNet R4.2 >C"])
        let fiducial: (inout Board) -> Void = { board in
            let fid = Self.component(&board, "FID1", source: ""); Self.pad(&board, fid, "1", "C")
        }
        // B1898: S keeps the board net of its name that a PCB-only pad keeps (no pad of S pairs it): its pins connect to it.
        #expect(try Self.compare(Self.nets, pads, board: fiducial) == ["pinNet R4.1 >C", "pinNet R4.2 >C", "pcbOnlyComponent FID1 0402>"])
    }

    /// B1898: a schematic net whose pins are all on added parts keeps the board net of its name (Altium matches nets by name),
    /// instead of a Net added the apply refuses ("already on the board") beside a Net removed of that name.
    @Test func unpairedNetKeepsTheBoardNetOfItsName() throws {
        let nets = ["A": Self.nets["A"]!, "B": Self.nets["B"]!, "C": ["R5.1", "R5.2"]]
        let diff = try Self.diff(nets, parts: Self.parts + ["R5"], project: { $0.components[Self.index($0, "R5")].placedFootprint = "0603" })
        #expect(diff.changes.map { "\($0.kind.rawValue) \($0.subject) \($0.before)>\($0.after)" } == ["componentAdded R5 >0603", "pinNet R4.1 C>", "pinNet R4.2 C>"])
        #expect(diff.parts["R5"]?.nets == ["1": "C", "2": "C"])
    }

    /// Rules 5 and 7: an unkept PCB net is removed, unless a free pad or a PCB-only component keeps it (then its linked pads
    /// still go to no net).
    @Test func netRemovedUnlessAFreePadKeepsIt() throws {
        let nets = ["A": Self.nets["A"]!, "B": Self.nets["B"]!]
        #expect(try Self.compare(nets) == ["netRemoved C C>"])
        // R4's pins sit alone on unnamed nets, so their pads go to no net.
        var lone = nets; lone["N41"] = ["R4.1"]; lone["N42"] = ["R4.2"]
        #expect(try Self.compare(lone, board: { Self.pad(&$0, nil, "", "C") }, project: Self.automatic("N41", "N42"))
                == ["pinNet R4.1 C>", "pinNet R4.2 C>", "pcbOnlyNet C C>"])
        // A removed component's pads do not keep a net.
        let removed: (inout Board) -> Void = { board in let r9 = Self.component(&board, "R9", source: "\\IDR9"); Self.pad(&board, r9, "1", "C") }
        #expect(try Self.compare(nets, board: removed) == ["componentRemoved R9 0402>", "netRemoved C C>"])
        // B1920: a class member is removed too (the apply drops it from the class, as Altium).
        #expect(try Self.compare(nets, boardClasses: ["Power": ["C"]]) == ["netRemoved C C>"])
    }

    /// Rule 8: a pin moved to another net; a locked pad and a pin with no pad are problem lines.
    @Test func pinMoved() throws {
        let nets = ["A": ["R1.1", "R2.1"], "B": Self.nets["B"]! + ["R3.1"], "C": Self.nets["C"]!]
        #expect(try Self.compare(nets) == ["pinNet R3.1 A>B"])
        let locked: (inout Board) -> Void = { board in
            let r3 = board.pads.ids.first { board.pads[$0]?.header.component?.slot == 2 && board.pads[$0]?.designator == "1" }!
            var p = board.pads[r3]!; p.header.flags = 0x0008; try! board.pads.update(r3, to: p)
        }
        #expect(try Self.compare(nets, board: locked) == ["pinNet R3.1 A>B ! Pad is locked"])
        let missing = ["A": Self.nets["A"]! + ["R4.9"], "B": Self.nets["B"]!, "C": Self.nets["C"]!]
        #expect(try Self.compare(missing) == ["pinNet R4.9 >A ! Pad not in footprint"])
    }

    /// Rule 9: a fallback match reads its pads by the PCB component's geometry key.
    @Test func relinkedComponentPadsAreRead() throws {
        let lines = try Self.compare(board: { board in
            let r4 = board.components.ids.first { board.components[$0]?.designator == "R4" }!
            var c = board.components[r4]!; c.sourceUniqueID = ""; c.uniqueID = ""; try! board.components.update(r4, to: c)
        })
        #expect(lines == ["relink R4 >\\IDR4"])
    }

    @Test func netClassAddedOrChanged() throws {
        #expect(try Self.compare(classes: ["Power": ["A", "B"]]) == ["netClass Power >A, B"])
        #expect(try Self.compare(classes: ["Power": ["A", "B"]], boardClasses: ["Power": ["A"]]) == ["netClass Power A>A, B"])
        // Members only the board class has are kept.
        #expect(try Self.compare(classes: ["Power": ["A"]], boardClasses: ["Power": ["A", "B"]]) == [])
        // B1927: a member whose net is not on the board (Z) is left out, the rest applies; nothing else to add: no line.
        #expect(try Self.compare(classes: ["Power": ["A", "Z"]]) == ["netClass Power >A"])
        #expect(try Self.compare(classes: ["Power": ["A", "Z"]], boardClasses: ["Power": ["A"]]) == [])
        // B1920: a removed net is no longer a board member.
        #expect(try Self.compare(["A": Self.nets["A"]!, "B": Self.nets["B"]!], classes: ["Power": ["A", "B"]], boardClasses: ["Power": ["A", "C"]])
                == ["netRemoved C C>", "netClass Power A>A, B"])
    }
}
