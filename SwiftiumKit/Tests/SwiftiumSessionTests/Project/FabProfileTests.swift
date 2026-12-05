import AltiumFormats
import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumSession

/// Fab profiles against the plan's tables (project-template-workflow 4.2-4.4), their build-ups and their rule file.
@Suite struct FabProfileTests {
    @Test func valuesMatchThePlanTables() throws {
        let ec = try FabProfile.named("eurocircuits-6C", layers: 4).rules
        #expect([ec.trackMin, ec.trackPreferred, ec.clearance, ec.viaDrill, ec.viaPad, ec.pthDrillMin, ec.npthDrillMin, ec.annularOuter, ec.annularInner,
                  ec.holeToCopper, ec.copperToEdge, ec.maskSliver, ec.silkWidth, ec.silkToMask, ec.maxThickness, ec.holeToHole]
                == [0.15, 0.2, 0.15, 0.25, 0.6, 0.25, 0.35, 0.125, 0.125, 0.2, 0.25, 0.075, 0.1, 0.1, 2.4, 0.25])
        let jlc2 = try FabProfile.named("jlcpcb-standard", layers: 2)
        #expect(jlc2.id == "standard-2L" && jlc2.viaName == "v60h30m0mx0")
        let r = jlc2.rules
        #expect([r.trackMin, r.trackPreferred, r.clearance, r.viaDrill, r.viaPad, r.pthDrillMin, r.annularOuter, r.holeToCopper, r.copperToEdge, r.maskSliver,
                 r.silkWidth, r.silkToMask] == [0.1, 0.2, 0.1, 0.3, 0.6, 0.15, 0.15, 0.2, 0.2, 0.1, 0.15, 0.15])
        #expect(r.annularInner == nil)
        // Nothing is assumed: the JLCPCB 2-layer track and space are sourced (0.10 / 0.10 mm).
        #expect(Set(jlc2.values.filter { $0.provenance == .assumed }.map(\.key)).isEmpty)
        #expect(FabProfile.all.filter { $0.id != "standard-2L" }.allSatisfy { $0.values.allSatisfy { $0.provenance == ($0.key == "pasteMaskExpansion" ? .altiumDefault : .sourced) } })
        #expect(Set(jlc2.values.filter { $0.provenance == .altiumDefault }.map(\.key)) == ["planeClearance", "pasteMaskExpansion"])
        #expect(FabProfile.all.filter { $0.fab == .eurocircuits }.allSatisfy { $0.stackups.allSatisfy { $0.provenance == .derived } })
        #expect(FabProfile.all.map(\.viaName) == ["v60h25m0mx0", "v50h15m0mx0", "v50h15m0mx0", "v45h10m0mx0", "v45h20m0mx0", "v60h30m0mx0"])
        #expect(try FabProfile.named("jlcpcb-standard", layers: 4).id == "standard")
        #expect(throws: CommandError.self) { try FabProfile.named("eurocircuits-9Z", layers: 4) }
        #expect(throws: CommandError.self) { try FabProfile.named("jlcpcb-standard-2L", layers: 4) }
        #expect(throws: CommandError.self) { try FabProfile.named("eurocircuits-6C", layers: 4).stackup(layers: 4, thickness: 1.2) }
    }

    @Test func offeredThicknessesAndBuildUps() throws {
        let ec = try FabProfile.named("eurocircuits-6C", layers: 4), jlc = try FabProfile.named("jlcpcb-standard", layers: 4)
        for layers in [2, 4, 6] {
            #expect(ec.thicknesses(layers: layers) == [1.55, 1.0, 2.4])
            // Derived from the standard pool: each total within 10 % of its label.
            for t in [1.0, 2.4] { #expect(abs(try ec.stackup(layers: layers, thickness: t).total / t - 1) <= 0.1, "\(layers)L \(t)") }
        }
        #expect(try ec.stackup(layers: 4).name == "Eurocircuits 4L 1.55" && ec.stackup(layers: 4, thickness: 2.4).name == "Eurocircuits 4L 2.4")
        // The default thickness (closest to 1.6 mm) first, then JLCPCB's ascending list.
        #expect(jlc.thicknesses(layers: 4) == [1.6, 0.4, 0.6, 0.8, 1.0, 1.2, 2.0] && jlc.thicknesses(layers: 6) == [1.6, 0.6, 0.8, 1.0, 1.2, 2.0])
        #expect(jlc.thicknesses(layers: 18) == [2.0, 2.5])
        let four = try jlc.stackups(layers: 4), sixes = try jlc.stackups(layers: 6)
        #expect(four.count == 34 && four.prefix(4).map(\.name) == ["JLC04161H-7628", "JLC04161H-3313", "JLC04161H-1080B", "JLC04161H-7628G"])
        #expect(sixes.count == 40 && sixes.prefix(4).map(\.name) == ["JLC06161H-3313", "JLC06161H-3313-2", "JLC06161H-7628D", "JLC06161H-1080A"])
        #expect(try jlc.stackup(layers: 4).name == "JLC04161H-7628" && jlc.stackup(layers: 4, buildUp: "jlc04161h-2116").name == "JLC04161H-2116")
        let s = try jlc.stackup(layers: 4, buildUp: "JLC04161H-2116")
        #expect(s.copper == [0.035, 0.0152, 0.0152, 0.035] && s.dielectrics.map { $0.map(\.mm) } == [[0.1164], [1.265], [0.1164]]
                && s.dielectrics.map { $0.map(\.dk) } == [[4.16], [4.6], [4.16]] && s.provenance == .sourced && s.copperWeight == "1/0.5 oz")
        // Several dielectrics per gap, top to bottom.
        let six = try jlc.stackup(layers: 6, buildUp: "JLC06161H-7628D")
        #expect(six.dielectrics.map { $0.map(\.mm) } == [[0.218, 0.2104], [0.2], [0.2028], [0.2], [0.2104, 0.218]] && six.copper.count == 6)
        #expect(try jlc.stackup(layers: 6, buildUp: "JLC06161H-1080A").dielectrics.map { $0.map(\.mm) } == [[0.0764], [0.6], [0.0994], [0.6], [0.0764]])
        #expect(jlc.stackupTag(try jlc.stackup(layers: 4)) == "4L-1.6" && jlc.stackupTag(s) == "4L-1.6-1h-2116")
        #expect(jlc.stackupTag(try jlc.stackup(layers: 4, buildUp: "JLC041611-7628")) == "4L-1.6-11-7628")
        #expect(jlc.stackupTag(try jlc.stackup(layers: 6, buildUp: "JLC06161H-3313-2")) == "6L-1.6-1h-3313-2")
        // Refusals list what is offered.
        #expect(throws: CommandError.invalidArgument("JLCPCB 4-layer thicknesses are 1.6 mm, 0.4 mm, 0.6 mm, 0.8 mm, 1 mm, 1.2 mm, 2 mm; 1.5 mm is not offered")) {
            try jlc.stackup(layers: 4, thickness: 1.5)
        }
        #expect(throws: CommandError.invalidArgument("Unknown build-up X; use JLC20201H-2313, JLC202011-1080")) { try jlc.stackup(layers: 20, thickness: 2.0, buildUp: "X") }
        #expect(throws: CommandError.invalidArgument("JLCPCB Standard has no 34-layer build-up; use 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30, 32 layers")) {
            try jlc.stackups(layers: 34)
        }
    }

    /// The configurator table (`JLCPCBStackups.swift`, generated from the 2026-11-18 workbook): counts, totals, names, tags, defaults.
    @Test func jlcpcbTableMatchesTheConfigurator() throws {
        let table = FabProfile.jlcpcbTable, jlc = try FabProfile.named("jlcpcb-standard", layers: 4)
        #expect(table.count == 465)
        #expect(Dictionary(grouping: table) { $0.stack.layers }.mapValues(\.count)
                == [4: 114, 6: 125, 8: 69, 10: 38, 12: 28, 14: 23, 16: 17, 18: 8, 20: 3, 22: 6, 24: 6, 26: 7, 28: 7, 30: 6, 32: 8])
        for (stack, pressed) in table {
            #expect(abs(stack.total - pressed) < 0.001, "\(stack.name)")
            #expect(stack.copper.count == stack.layers && stack.dielectrics.count == stack.layers - 1 && stack.dielectrics.allSatisfy { !$0.isEmpty }, "\(stack.name)")
        }
        #expect(FabProfile.layerCounts(.jlcpcb) == [2] + Array(stride(from: 4, through: 32, by: 2)) && FabProfile.layerCounts(.eurocircuits) == [2, 4, 6])
        // Default rule: the first build-up with every Dk known; only these pairs have none (their default is refused on write).
        let unknownDefaults: Set<String> = ["10L 1.0", "12L 1.2", "16L 1.6", "18L 2.0", "20L 2.0", "20L 2.5", "22L 2.5", "26L 2.5", "30L 3.0", "32L 3.0", "32L 3.2"]
        var foundUnknown: Set<String> = []
        for layers in FabProfile.layerCounts(.jlcpcb) where layers > 2 {
            for t in jlc.thicknesses(layers: layers) {
                let list = try jlc.stackups(layers: layers, thickness: t), tags = list.map(jlc.stackupTag)
                #expect(Set(list.map(\.name)).count == list.count && Set(tags).count == list.count, "\(layers)L \(t)")
                #expect(tags.allSatisfy { $0.allSatisfy { $0.isLetter || $0.isNumber || "-.".contains($0) } }, "\(tags)")
                let key = "\(layers)L \(t)", known = list[0].dielectrics.joined().allSatisfy { $0.dk != nil }
                if !known { foundUnknown.insert(key) } else { _ = try list[0].file(fab: .jlcpcb) }
                #expect(known == !unknownDefaults.contains(key), "\(key) default \(list[0].name)")
            }
        }
        #expect(foundUnknown == unknownDefaults)
        // Defaults: the 1/0.5 oz "No requirement" stackup, else the first 1/0.5 row, else the first copper group present.
        #expect(try jlc.stackup(layers: 4, thickness: 1.6).name == "JLC04161H-7628")
        let six = try jlc.stackup(layers: 6, thickness: 1.6), sixB = try jlc.stackup(layers: 6, buildUp: "JLC06161H-3313-2")
        #expect(six.name == "JLC06161H-3313" && abs(six.total - 1.546) < 0.0001 && abs(sixB.total - 1.5384) < 0.0001)
        #expect(try jlc.stackup(layers: 4, thickness: 0.6).name == "JLC04061H-3313")
        let thirty = try jlc.stackup(layers: 30, thickness: 3.0)
        #expect(thirty.name == "JLC303011-106" && thirty.copperWeight == "1/1 oz")
        // 2313 and 106 prepregs: no published Dk.
        let prepregs = table.flatMap { $0.stack.dielectrics.joined() }
        #expect(prepregs.contains { $0.material == "PP 2313" } && prepregs.filter { $0.material == "PP 2313" || $0.material == "PP 106" }.allSatisfy { $0.dk == nil })
        #expect(prepregs.filter { $0.material == "PP 7628" }.allSatisfy { $0.dk == 4.4 } && prepregs.filter { $0.kind == .core }.allSatisfy { $0.dk == 4.6 })
        // 10 layers: JLCPCB's inner layer names, every dielectric written with a running name and its Dk.
        #expect(try jlc.stackup(layers: 10).name == "JLC10161H-2116")
        let ten = try jlc.stackup(layers: 10, buildUp: "JLC10161H-1080B")
        try #require(ten.dielectrics.joined().allSatisfy { $0.dk != nil } && ten.dielectrics.map(\.count) == [1, 1, 2, 1, 3, 1, 2, 1, 1])
        let stack = try StackupText(data: ten.file(fab: .jlcpcb).text.data).stack
        #expect(stack.layers.filter(\.kind.isCopper).map(\.name) == ["Top Layer"] + (2...9).map { "Inner Layer L\($0)" } + ["Bottom Layer"])
        let dielectrics = stack.layers.filter { $0.kind == .prepreg || $0.kind == .core }
        #expect(dielectrics.map(\.name) == (1...ten.dielectrics.joined().count).map { "Dielectric \($0)" })
        #expect(dielectrics.map(\.dielectricConstant) == ten.dielectrics.joined().map(\.dk))
        // A .stackup row needs a Dk: a build-up with an unpublished one is refused, nothing invented.
        #expect(throws: CommandError.invalidArgument("JLCPCB publishes no Dk for PP 2313 in JLC10101H-2313; pick another build-up")) {
            try jlc.stackup(layers: 10, thickness: 1.0).file(fab: .jlcpcb)
        }
    }

    @Test func stackupsReachTheirTotalsAndWrite() throws {
        let ec4 = try FabProfile.named("eurocircuits-8D", layers: 4).stackup(layers: 4, thickness: 1.55)
        #expect(abs(ec4.total - 1.54) < 0.01 && ec4.name == "Eurocircuits 4L 1.55")
        let ec2 = try FabProfile.named("eurocircuits-6C", layers: 2).stackup(layers: 2)
        #expect(abs(ec2.total - 1.55) < 0.001)
        for profile in FabProfile.all {
            for stack in profile.stackups where stack.dielectrics.joined().allSatisfy({ $0.dk != nil }) {
                let file = try stack.file(fab: profile.fab)
                #expect(file.stack.copperLayerCount == stack.layers, "\(stack.name)")
                #expect(try StackupFile(text: StackupText(data: file.text.data)).text.data == file.text.data)
                #expect(abs(Double(file.stack.layers.compactMap { $0.kind == .overlay ? nil : $0.thicknessTicks }.reduce(0, +)) * 2.54e-6 - stack.total - 0.02) < 0.001)
            }
        }
        // The starters keep their own ids after the material-list builder was shared.
        #expect(try StackupFile.starterProfiles().map(\.file.text.data) == StackupFile.starterProfiles().map(\.file.text.data))
    }

    @Test func ruleFileRoundTripsAndImports() async throws {
        let rules = try RuleFile.fab(FabProfile.named("eurocircuits-6C", layers: 4))
        let reread = try RuleFile(data: rules.data)
        #expect(reread.data == rules.data && reread.rules.rules.count == 17)
        #expect(Set(reread.rules.rules.map(\.kind)) == Set(["Clearance", "Width", "RoutingVias", "HoleSize", "HoleToHoleClearance", "MinimumAnnularRing",
                                                           "BoardOutlineClearance", "MinimumSolderMaskSliver", "SilkToSolderMaskClearance", "SilkToSilkClearance"]
                                                          + PcbDocument.altiumStockRules.map(\.kind)))
        let board = try await PcbDocument(data: BoardGenerator.data(.init(width: 50, height: 40, templatesLayer: false)))
        let merge = try RuleMerge([.init(name: "fab", file: rules)])
        let edited = try board.applying([merge.importEdit(onto: board.board, replace: false)])
        let saved = try await PcbDocument(data: PcbConstraintArchive(document: edited.board.document).savedData(edited))
        func summary(_ kind: String) -> String { saved.board.rules.rules.first { $0.kind == kind }?.summary ?? "-" }
        // The fab rules replace the generated defaults of the same name: one rule per kind.
        #expect(saved.board.rules.rules.count == 17)
        #expect(summary("Clearance").hasPrefix("Gap 5.9055 mil (0.15 mm)"), "\(summary("Clearance"))")
        #expect(summary("Width").contains("Preferred 7.874 mil (0.2 mm)") && summary("Width").contains("Max 100 mil (2.54 mm)"), "\(summary("Width"))")
        #expect(summary("HoleToHoleClearance").hasPrefix("Gap 9.8425 mil (0.25 mm)") && summary("MinimumSolderMaskSliver").contains("(0.075 mm)"))
    }

    /// Round 2 item 5: every profile's file has Altium's seven stock kinds, the fab's value where it publishes one, else Altium's
    /// default with "default value" in the comment; each file reopens.
    @Test func ruleFilesCarryTheStockKinds() throws {
        let expected: [String: (plane: String, mask: String)] = ["eurocircuits-6C": ("7.874mil", "1.1811mil"), "eurocircuits-6D": ("7.874mil", "1.1811mil"),
                                                                 "eurocircuits-8D": ("7.874mil", "1.1811mil"), "eurocircuits-8E": ("7.874mil", "1.1811mil"),
                                                                 "jlcpcb-standard": ("11.811mil", "0mil"), "jlcpcb-standard-2L": ("20mil", "0mil")]
        for profile in FabProfile.all {
            let file = try RuleFile(data: RuleFile.fab(profile).data), want = try #require(expected[profile.tag])
            func rule(_ kind: String) throws -> PcbRules.Rule { try #require(file.rules.rules.first { $0.kind == kind }, "\(profile.tag) \(kind)") }
            func value(_ kind: String, _ key: String) throws -> String? { try rule(kind).native.first { $0.key == key }?.value }
            #expect(try value("PlaneClearance", "CLEARANCE") == want.plane && value("SolderMaskExpansion", "EXPANSION") == want.mask, "\(profile.tag)")
            #expect(try value("PasteMaskExpansion", "EXPANSION") == "0mil" && value("ShortCircuit", "ALLOWED") == "FALSE" && value("PlaneConnect", "PLANECONNECTSTYLE") == "Relief")
            #expect(try rule("RoutingLayers").native.filter { $0.key.hasSuffix("_V5") && $0.value == "TRUE" }.count == 32)
            let fromAltium = ["ShortCircuit", "UnRoutedNet", "RoutingLayers", "PlaneConnect", "PasteMaskExpansion"] + (profile.id == "standard-2L" ? ["PlaneClearance"] : [])
            for kind in PcbDocument.altiumStockRules.map(\.kind) {
                #expect(try rule(kind).comment == "\(profile.display) (Swiftium fab profile\(fromAltium.contains(kind) ? ", default value" : ""))", "\(profile.tag) \(kind)")
            }
        }
    }
}
