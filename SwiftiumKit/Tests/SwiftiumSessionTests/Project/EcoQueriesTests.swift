import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// ECO compare on corpus boards (eco-sync-plan E1): an in-sync board gives an empty diff; every line of the others is written
/// down here with its explanation.
@Suite struct EcoQueriesTests {
    static func diff(_ path: String) async throws -> (EcoDiff, ProjectSession) {
        let url = Corpus.root.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("\(path) unavailable (SWIFTIUM_CORPUS)") }
        let project = try await ProjectSession.open(url, store: DocumentStore())
        return (try await project.ecoDiff(), project)
    }
    static func subjects(_ diff: EcoDiff) -> [EcoChange.Kind: [String]] { Dictionary(grouping: diff.changes, by: \.kind).mapValues { $0.map(\.subject) } }

    @Test func openRexIsInSync() async throws {
        let (diff, project) = try await Self.diff("openrex-v1i1/design/OpenRex_V1I1.PrjPcb")
        // Its board carries no component parameters (not transferred) and its net classes hold extra PCB-side members: no line.
        #expect(diff.changes == [])
        await project.close()
    }

    @Test func urukulRenamesOnly() async throws {
        let (diff, project) = try await Self.diff("urukul/design/PCB/Urukul.PrjPCB")
        let lines = diff.changes.map { "\($0.kind.rawValue) \($0.before)>\($0.after)" + ($0.reason.map { " ! " + $0 } ?? "") }
        #expect(lines == [
            // The A clock of the four DDS channels: the sheets name them with top-level net labels DDS_CLKA0_N..DDS_CLKA3_N (as
            // the B clocks, DDS_CLKB0_N.., which the board has under those names); the board still has DDS_CLKA_N..DDS_CLKD_N.
            // A stale board (names from an older schematic), not a compile naming choice: the B group, same namer structure,
            // matches.
            "netRenamed DDS_CLKA_N>DDS_CLKA0_N", "netRenamed DDS_CLKA_P>DDS_CLKA0_P", "netRenamed DDS_CLKB_N>DDS_CLKA1_N", "netRenamed DDS_CLKB_P>DDS_CLKA1_P",
            "netRenamed DDS_CLKC_N>DDS_CLKA2_N", "netRenamed DDS_CLKC_P>DDS_CLKA2_P", "netRenamed DDS_CLKD_N>DDS_CLKA3_N", "netRenamed DDS_CLKD_P>DDS_CLKA3_P",
            // No netRemoved: the board's ten single-pad nets (Profile_P1, SYNC_CLKB, SYNC_OUTB_N, ...) are schematic nets with one
            // pin named by a net label, kept by rule 6 (DF-1431).
        ])
        await project.close()
    }

    /// DF-1430: projects whose sheets generate component classes compare with no componentClass line against the board Altium
    /// saved (Urukul: `urukulRenamesOnly`), and goomba, whose only sheet generates none, too.
    @Test func generatedComponentClassesMatchAltium() async throws {
        for path in ["goomba-sb0041b/design/SB0040B.PrjPCB", "azure-mt3620-exmstlp/design/Altium P-MT3620EXMSTLP-2-0/P-MT3620EXMSTLP-2-0.PrjPcb",
                     "oak-dm3370-rae/design/PCB/DM3370.PrjPcb", "fixtures/design/thesourcerer8_altium2kicad/via2.PrjPcb",
                     "cw308t-stm32f/design/altium_src/CW308T_STM32F415.PrjPcb", "urukul/design/PCB/Urukul.PrjPCB"]
            where FileManager.default.fileExists(atPath: Corpus.root.appending(path: path).path) {
            let (diff, project) = try await Self.diff(path)
            let classes = try await project.compiled().componentClasses
            #expect(classes.isEmpty == path.hasPrefix("goomba"), "\(path): \(classes.keys.sorted())")
            #expect(diff.changes.filter { $0.kind == .componentClass }.map { "\($0.subject) \($0.before)>\($0.after)" } == [], "\(path)")
            await project.close()
        }
    }

    /// B1925: IC1, IC8 and IC13 (units on several sheets) sit only in their unit A's sheet class on Altium's board; B1927: FPGA_JTAG
    /// lacks only NetJ11_7 among the board's nets (a single-pin net Altium makes no net for): no line. Left: the stale board's LED3-6 and I2C_BRDG's VCC3P3.
    @Test func limesdrClassesMatchAltium() async throws {
        let path = "limesdr-usb-1v4/design/LimeSDR-USB_1v4.PrjPcb"
        guard FileManager.default.fileExists(atPath: Corpus.root.appending(path: path).path) else { return }
        let (diff, project) = try await Self.diff(path)
        #expect(diff.changes.filter { $0.kind == .componentClass || $0.kind == .netClass }.map { "\($0.subject) \($0.before)>\($0.after)" + ($0.reason ?? "") }
            .filter { !$0.hasPrefix("15_BoardPowerSupply ") } == [
                "I2C_BRDG BRDG_INT, BRDG_SPI_DUMMY_SS, BRDG_SPI_FPGA_SS, BRDG_SPI_MISO, BRDG_SPI_MOSI, BRDG_SPI_SCLK>BRDG_INT, BRDG_SPI_DUMMY_SS, BRDG_SPI_FPGA_SS, BRDG_SPI_MISO, BRDG_SPI_MOSI, BRDG_SPI_SCLK, VCC3P3"])
        await project.close()
    }

    @Test func tiExplainedLinesAndTiming() async throws {
        let (diff, project) = try await Self.diff("ti-tmds62levm/design/PROC181E1-1_SCH_With_Design_Updates..Notes_V1.0.PrjPcb")
        let fiducialParameters = ["ClassName", "CompType", "Manufacturer", "MountType", "PackageReference", "PartNumber", "PCB Footprint"]
        #expect(Self.subjects(diff) == [
            // Parts not on the board: labels, accessories and mounting holes (footprint `NA`), the BGA socket ACC1, schematic
            // fiducials FID1-FID4 and logos. Each waits for E3 (placing footprints).
            .componentAdded: ["ACC1", "ACC2", "ACC3", "ACC4", "ACC5", "ACC10", "ACC11", "ACC12", "ACC13", "ACC14", "FID1", "FID2", "FID3", "FID4",
                              "LBL1", "LBL2", "LOGO1", "LOGO2", "LOGO3", "LOGO4", "MH3", "MH5"],
            // Footprints swapped on the board (0201 for 0402 passives, other switch, FET, QFP and TSSOP patterns) and never
            // back-annotated: E3.
            .footprintChanged: ["C113", "C231", "C233", "C280", "C285", "C302", "C411", "Q5", "R38", "R148", "R232", "R460", "SW1", "SW2", "SW3", "U5", "U30", "U102"],
            // Fallback matches: Y3 and FID5 carry another SOURCEUNIQUEID, FID6 none (matched by its designator).
            .relink: ["FID5", "FID6", "Y3"],
            // FID5 and FID6 are another library part on the board (comment Fiducial, its own parameters) than the schematic's
            // FID_40X80.
            .comment: ["FID5", "FID6"],
            .parameter: fiducialParameters.map { "FID5 " + $0 }.sorted(by: CompiledProject.natural) + fiducialParameters.map { "FID6 " + $0 }.sorted(by: CompiledProject.natural),
            // Board fiducials with an empty source link (rule 7).
            .pcbOnlyComponent: (7...18).map { "FID\($0)" },
            // DF-1430: the board's sheet classes are named two sheets behind the files (class 10 holds 12.SchDoc's parts ... 55
            // 57.SchDoc's: sheets renumbered after the board's last update): classes 12-55 get their sheet's parts, 56 and 57 are new;
            // board classes 10 and 11 are no longer generated and stay.
            .componentClass: (12...57).map(String.init),
        ])
        // E3 P3: the placement lines are problems only for a footprint the project's libraries lack (EcoApply looks the others up).
        // The compare gets no footprint name set here, so no line is a problem (it was 40 before P3).
        #expect(diff.problems.isEmpty && diff.counts[.componentAdded] == 22 && diff.counts[.footprintChanged] == 18)
        // eco-diff.background: the diff alone on the session's cached compile and board side.
        #if DEBUG
        let board = try #require(project.mainPCB?.path)
        let document = try await project.pcb(at: board).current.document.board.document
        for id in [project.compileDocument, document] { WorkCount.track(id) }
        let clock = ContinuousClock(), start = clock.now
        let again = try await project.ecoDiff()
        let elapsed = start.duration(to: clock.now)
        #expect(again == diff)
        PerfBaseline.check("eco-diff.background", .background, elapsed,
                           PerfBaseline.work(project.compileDocument).merging(PerfBaseline.work(document, prefix: "board.")) { $0 + $1 })
        // Target 300 ms is a perf-report flag, not an in-test limit (timing never blocks; work counts gate).
        #endif
        await project.close()
    }
}
