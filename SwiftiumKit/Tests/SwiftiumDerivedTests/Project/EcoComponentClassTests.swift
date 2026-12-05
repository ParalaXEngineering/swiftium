import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumDerived

/// DF-1430: component classes the compile generates (PrjPcb `ClassGenCCAutoEnabled` per sheet, `CompClassManualEnabled` for a
/// part's `ClassName`) and the ECO compare's `componentClass` lines against the board's classes.
@Suite struct EcoComponentClassTests {
    /// Top.SchDoc: J1, J2 (`ClassName=Power`), symbols U_A and U_B both placing C.SchDoc (R1: channels R1A, R1B).
    static func compiled(sheets: Set<String>?, manual: Bool? = nil) throws -> CompiledProject {
        var top = TestSheet(), child = TestSheet()
        top.part("J1", "TOPPART1", pins: [("1", 20, 600)])
        let j2 = top.add("|RECORD=1|UNIQUEID=TOPPART2")
        top.add("|RECORD=34|OWNERINDEX=\(j2)|TEXT=J2")
        top.add("|RECORD=41|OWNERINDEX=\(j2)|NAME=ClassName|TEXT=Power")
        for (uid, name, x) in [("SYMBOLAA", "U_A", 100), ("SYMBOLBB", "U_B", 300)] {
            let s = top.add("|RECORD=15|UNIQUEID=\(uid)|LOCATION.X=\(x)|LOCATION.Y=500|XSIZE=100|YSIZE=100")
            top.add("|RECORD=32|OWNERINDEX=\(s)|TEXT=\(name)")
            top.add("|RECORD=33|OWNERINDEX=\(s)|TEXT=C.SchDoc")
        }
        child.part("R1", "PARTPART", pins: [("1", 100, 100)])
        var options = CompiledProject.Options()
        options.channelDesignatorFormat = "$Component$ChannelAlpha"
        options.componentClassSheets = sheets; options.componentClassParameters = manual
        return CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("C.SchDoc", try child.connectivity())], options: options)
    }

    @Test func sheetClassesFollowTheOptions() throws {
        // The top sheet by file name, each channel copy by its symbol, its own parts only.
        #expect(try Self.compiled(sheets: ["top.schdoc", "c.schdoc"]).componentClasses == ["Top": ["J1", "J2"], "U_A": ["R1A"], "U_B": ["R1B"]])
        #expect(try Self.compiled(sheets: ["c.schdoc"]).componentClasses == ["U_A": ["R1A"], "U_B": ["R1B"]])
        // Option off: none, the ClassName parameter only with the manual option.
        #expect(try Self.compiled(sheets: nil).componentClasses == [:])
        #expect(try Self.compiled(sheets: nil, manual: true).componentClasses == ["Power": ["J2"]])
    }

    /// B1925: units B and C on A.SchDoc, unit A on B.SchDoc: the part is in B's class only (Altium: LimeSDR IC1/IC8/IC13, ti U28).
    @Test func multiSheetPartIsInItsLowestUnitsSheetClass() throws {
        var a = TestSheet(), b = TestSheet()
        a.part("R1", "RRRRRRRR", pins: [])
        a.part("U1", "U1UNITBB", pins: [], "|PARTCOUNT=4|CURRENTPARTID=2")
        a.part("U1", "U1UNITCC", pins: [], "|PARTCOUNT=4|CURRENTPARTID=3")
        b.part("U1", "U1UNITAA", pins: [], "|PARTCOUNT=4|CURRENTPARTID=1")
        var options = CompiledProject.Options()
        options.componentClassSheets = ["a.schdoc", "b.schdoc"]
        let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: options)
        #expect(project.componentClasses == ["A": ["R1"], "B": ["U1"]])
    }

    static func compare(_ classes: [String: [String]], board: [PcbClasses.Class]) throws -> [String] {
        try EcoDiffTests.compare(board: { $0.classes.componentClasses = board }, project: { $0.componentClasses = classes })
    }

    @Test func classAddedChangedAndMembersRemoved() throws {
        let sheet = PcbClasses.Class(name: "A", members: ["R1", "R2"])
        #expect(try Self.compare(["A": ["R1", "R2"]], board: []) == ["componentClass A >R1, R2"])
        #expect(try Self.compare(["A": ["R1", "R2"]], board: [sheet]) == [])
        #expect(try Self.compare(["a": ["R1", "R2", "R3"]], board: [sheet]) == ["componentClass a R1, R2>R1, R2, R3"])
        // A generated class loses the members the compile does not give (Altium's ECO); R9, on no board component, is a member
        // as Altium saves one.
        #expect(try Self.compare(["A": ["R1", "R9"]], board: [sheet]) == ["componentClass A R1, R2>R1, R9"])
        #expect(try Self.compare(["A": ["R1"]], board: [sheet]) == ["componentClass A R1, R2>R1"])
        // A member naming no board component and no part stays and is not compared.
        #expect(try Self.compare(["A": ["R1", "R2"]], board: [.init(name: "A", members: ["R1", "ZZ", "R2"])]) == [])
        #expect(try Self.compare(["A": ["R1", "R3"]], board: [.init(name: "A", members: ["R1", "ZZ", "R2"])]) == ["componentClass A R1, R2, ZZ>R1, R3, ZZ"])
        // Board-only user classes and built-in ones are never touched.
        let user = PcbClasses.Class(name: "Mine", members: ["R4"]), builtIn = PcbClasses.Class(name: "B", members: [], builtIn: true)
        #expect(try Self.compare(["A": ["R1", "R2"], "B": ["R1"]], board: [sheet, user, builtIn]) == [])
        // Option off: the compile generates nothing, so a board class the sheet would give stays as it is.
        #expect(try EcoDiffTests.compare(board: { $0.classes.componentClasses = [.init(name: "A", members: ["R4"])] }) == [])
    }
}
