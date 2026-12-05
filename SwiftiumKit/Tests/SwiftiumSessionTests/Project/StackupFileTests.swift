import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct StackupFileTests {
    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func startersWriteThenRead() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let starters = try StackupFile.starterProfiles()
        #expect(starters.map(\.name) == ["2-layer", "4-layer", "6-layer"])
        // Generated values are reproducible: the same bytes on every call.
        #expect(try StackupFile.starterProfiles().map(\.file.text.data) == starters.map(\.file.text.data))
        for ((name, file), copper) in zip(starters, [2, 4, 6]) {
            let url = dir.appending(path: "\(name).stackup")
            try await StackupFile.write(file, to: url)
            let read = try StackupFile.read(url), stack = read.stack
            #expect(read.text.data == file.text.data)
            #expect(stack.copperLayerCount == copper && stack.issues.isEmpty)
            // Copper and dielectrics about 1.6 mm (masks on top), in 1/10000 mil.
            let board = stack.layers.filter { $0.kind != .solderMask }.reduce(Int64(0)) { $0 + ($1.thicknessTicks ?? 0) }
            #expect(abs(Double(board) * 2.54e-6 - 1.6) < 0.01, "\(name)")
            #expect(read.text.spans == [.init(name: "Thru 1:\(copper)", kind: "Thru", first: "Top Layer", last: "Bottom Layer")])
            #expect(stack.layers.filter { !$0.kind.isCopper && $0.kind != .overlay }.allSatisfy { $0.dielectricConstant != nil && $0.material != nil })
            await #expect(throws: (any Error).self) { try await StackupFile.write(file, to: url) }
        }
        let profiles = try StackupFile.read(dir.appending(path: "4-layer.stackup")).stack.impedanceProfiles
        #expect(profiles.map(\.name) == ["S50", "D90"] && profiles.map(\.targetOhms) == [50, 90] && profiles.map(\.isDifferential) == [false, true])
        #expect(profiles.allSatisfy { $0.solutions.count == 2 && $0.solutions.allSatisfy { ($0.widthTicks ?? 0) > 0 && $0.layer != nil } })
        #expect(profiles[1].solutions[0].gapTicks != nil && profiles[0].solutions[0].bottomReference == PcbLayer(0x0100_0002))
    }

    /// The 4-layer starter's lines are Altium 26.1.1's update of them: keys, order
    /// and values as Altium wrote them, after all the profiles, with our fixed ids. A different build-up keeps the geometry only.
    @Test func fourLayerStarterCarriesAltiumsSolvedLines() throws {
        let starters = try StackupFile.starterProfiles(), four = try #require(starters.first { $0.name == "4-layer" }).file
        func id(_ n: Int) -> String { String(format: "{00000004-5354-4B50-8000-%012X}", n) }
        func line(_ j: Int, layer: Int, profile: Int, ref: String, width: String, gap: String?, error: String, type: String, results: String) -> String {
            let t = "|TRACEIMPEDANCE_V8_\(j)"
            return "\(t)LAYERID=\(id(layer))\(t)SUBSTACKID=\(id(15))\(t)PROFILEID=\(id(profile))\(t)DIFFERENTIAL=\(gap == nil ? "False" : "True")"
                + "\(t)\(ref)\(t)WIDTH=\(width)" + (gap.map { "\(t)GAP=\($0)" } ?? "") + "\(t)CALCMODE=1\(t)IMPEDANCEERROR=\(error)\(t)TLTYPENAME=\(type)"
                + "\(t)HASPLATING=False\(t)USESOLDERMASK=False\(t)COATEDHEIGHT1=0.3937mil\(t)COATEDHEIGHT2=0.3937mil"
                + results.split(separator: " ").map { "\(t)_ELECTRICPARAMS_\($0)" }.joined()
        }
        let s50 = "Z=49.99422880346814ohm TP=5.96577527411698ns/m L=298.262284365338nH/m C=119.325698685185pF/m"
        let d90 = "Zdif=89.99854147504713ohm Zo=44.99927073752357ohm Ze=60.948279615882115ohm TP=5.5497190066414ns/m L=499.467682962479nH/m C=61.6644110374892pF/m"
        let expected = [
            line(0, layer: 3, profile: 12, ref: "BOTREFID=\(id(5))", width: "0.3616969921875mm", gap: nil, error: "0.011542393063720624%", type: "Coated Microstrip", results: s50),
            line(1, layer: 9, profile: 12, ref: "TOPREFID=\(id(7))", width: "0.3616969921875mm", gap: nil, error: "0.011542393063720624%", type: "Coated Microstrip", results: s50),
            line(2, layer: 3, profile: 13, ref: "BOTREFID=\(id(5))", width: "0.319352290039062mm", gap: "7.874mil", error: "0.0016205832809627434%",
                 type: "Edge-Coupled Coated Microstrip", results: d90),
            line(3, layer: 9, profile: 13, ref: "TOPREFID=\(id(7))", width: "0.319352290039062mm", gap: "7.874mil", error: "0.0016205832809627434%",
                 type: "Edge-Coupled Coated Microstrip", results: d90),
        ].joined()
        let entries = four.text.entries, first = try #require(entries.firstIndex { $0.key.hasPrefix("TRACEIMPEDANCE_V8_") })
        #expect(entries[first...].map { "|\($0.key)=\($0.value ?? "")" }.joined() == expected)
        #expect(!entries[first...].contains { !$0.key.hasPrefix("TRACEIMPEDANCE_V8_") } && entries[first - 1].key == "IMPEDANCEPROFILE_V8_1TOLERANCE")
        // Read back: Altium's results, its width rounded to 1/10000 mil, the mask as coating.
        let solutions = four.stack.impedanceProfiles.flatMap(\.solutions)
        #expect(solutions.map(\.widthTicks) == [142_400, 142_400, 125_729, 125_729] && solutions.allSatisfy { $0.maskThicknessOnTracesTicks == 3937 })
        #expect(solutions.map(\.z) == [49.99422880346814, 49.99422880346814, nil, nil] && solutions.map(\.zDiff) == [nil, nil, 89.99854147504713, 89.99854147504713])
        #expect(solutions.map(\.errorPercent) == [0.011542393063720624, 0.011542393063720624, 0.0016205832809627434, 0.0016205832809627434])
        // 2- and 6-layer starters have no profiles; a build-up other than the solved one keeps the closed-form geometry.
        #expect(starters.filter { $0.name != "4-layer" }.allSatisfy { !$0.file.text.entries.contains { $0.key.contains("IMPEDANCE") } })
        var dielectrics = StackupFile.solvedBuildUp.dielectrics
        dielectrics[1][0].mm = 1.09
        let other = try StackupFile.starter(seed: 4, copper: StackupFile.solvedBuildUp.copper, dielectrics: dielectrics, impedance: true).text.entries
        let lines = other.filter { $0.key.hasPrefix("TRACEIMPEDANCE_V8_") }
        #expect(lines.count == 38 && !lines.contains { line in ["IMPEDANCEERROR", "_ELECTRICPARAMS_", "HASPLATING", "COATEDHEIGHT"].contains { line.key.contains($0) } })
        #expect(lines.filter { $0.key.hasSuffix("TLTYPENAME") }.map(\.value) == ["Surface Microstrip", "Surface Microstrip", "Edge-Coupled Surface Microstrip", "Edge-Coupled Surface Microstrip"])
    }

    @Test func extractsTheStackOfAGeneratedBoard() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let board = dir.appending(path: "Board.PcbDoc"), out = dir.appending(path: "Board.stackup")
        try StackFixture().data.write(to: board)
        let file = try await StackupFile.extract(fromPcbDoc: board)
        try await StackupFile.write(file, to: out)
        let source = try await PcbDocument(contentsOf: board).board.layerStack, read = try StackupFile.read(out).stack
        let physical = source.layers.filter { $0.kind != .paste }
        #expect(read.layers.map(\.name) == physical.map(\.name))
        #expect(read.layers.map(\.thicknessTicks) == physical.map(\.thicknessTicks))
        #expect(read.layers.map(\.guid) == physical.map(\.guid) && read.layers.map(\.layerID) == physical.map(\.layerID))
        #expect(read.layers.map(\.material) == physical.map(\.material) && read.layers.map(\.dielectricConstant) == physical.map(\.dielectricConstant))
    }

    @Test(arguments: [("|V9_SUBSTACK0_TYPE=1", "|V9_SUBSTACK0_TYPE=1|V9_SUBSTACK1_ID={00000384-0000-4000-8000-000000000384}"),
                      ("|LAYERPAIR0LOW=TOP|", "|LAYERPAIR0LOW=MID1|"),
                      ("|V9_STACK_LAYER4_DIELHEIGHT=5mil", "|V9_STACK_LAYER4_DIELHEIGHT=thick"),
                      (StackFixture.packed(StackFixture().stackXML), StackFixture.packed(StackFixture().stackXML.replacingOccurrences(of: "\"ThruVia\"", with: "\"BlindVia\"")))])
    func refusesLossyExtraction(_ from: String, _ to: String) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = StackFixture(), board = dir.appending(path: "Board.PcbDoc"), text = fixture.boardText
        #expect(text.contains(from))
        try fixture.data(text.replacingOccurrences(of: from, with: to)).write(to: board)
        await #expect(throws: LibraryError.self) { try await StackupFile.extract(fromPcbDoc: board) }
    }

    @Test func replacesOnlyTheFileReadWhileUnchanged() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "a.stackup"), other = dir.appending(path: "b.stackup")
        try await StackupFile.write(try StackupFile.starterProfiles()[0].file, to: url)
        try await StackupFile.write(try StackupFile.starterProfiles()[1].file, to: other)
        var read = try StackupFile.read(url)
        read.text.entries.append(.init(key: "FUTUREKEY", value: "1"))
        await #expect(throws: (any Error).self) { try await StackupFile.write(read, to: other) }
        try await StackupFile.write(read, to: url)
        #expect(try StackupFile.read(url).text == read.text)
        // The file changed after it was read: refused.
        await #expect(throws: (any Error).self) { try await StackupFile.write(read, to: url) }
    }

    /// The template Stackups page's edits: one write per committed field; re-read, each edit is there and every other entry is
    /// byte-identical (same keys, order and values), the edited values in their saved units.
    @Test func editRoundTripChangesOnlyTheEditedValues() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "4-layer.stackup")
        try await StackupFile.write(try #require(StackupFile.starterProfiles().first { $0.name == "4-layer" }).file, to: url)
        let before = try StackupFile.read(url), stack = before.stack
        let core = try #require(stack.layers.first { $0.kind == .core }), gnd = try #require(stack.layers.first { $0.name == "GND" })
        let top = try #require(stack.layers.first { $0.name == "Top Layer" })
        #expect(core.lossTangent == 0.02)
        let c = try #require(PcbConstraintEdit.LayerRef(core)), t = try #require(PcbConstraintEdit.LayerRef(top))
        let s50 = try #require(PcbConstraintEdit.ProfileRef(stack.impedanceProfiles[0])), d90 = try #require(PcbConstraintEdit.ProfileRef(stack.impedanceProfiles[1]))
        for edit: PcbConstraintEdit in [.layerThickness(c, "45mil"), .layerDielectricConstant(c, "4.6"), .layerLossTangent(c, "0.015"),
                                        .layerMaterial(c, "FR-4 High Tg"), .layerName(try #require(.init(gnd)), "GND1"), .profileTolerance(s50, "8"),
                                        .profileTarget(s50, "55"), .traceWidth(.init(index: 0, id: s50.id, name: "S55"), layer: t, "5mil"), .traceGap(d90, layer: t, "8mil")] {
            try await StackupFile.edit(url, [edit])
        }
        let after = try StackupFile.read(url), edited = after.stack
        let layer = try #require(edited.layers.first { $0.guid == core.guid })
        #expect(layer.thicknessTicks == 450_000 && layer.dielectricConstant == 4.6 && layer.lossTangent == 0.015 && layer.material == "FR-4 High Tg")
        #expect(edited.layers.first { $0.guid == gnd.guid }?.name == "GND1")
        let profile = edited.impedanceProfiles[0]
        #expect(profile.name == "S55" && profile.targetOhms == 55 && profile.tolerancePercent == 8 && profile.solutions[0].widthTicks == 50_000)
        #expect(edited.impedanceProfiles[1].solutions[0].gapTicks == 80_000)

        // The target, width and gap edits drop the solver results of S50's lines and D90's Top line (geometryEditsDropTheStaleSolverResults).
        let kept = before.text.entries.filter { e in !(Self.isResult(e) && ["0", "1", "2"].contains { e.key.hasPrefix("TRACEIMPEDANCE_V8_\($0)") }) }
        #expect(after.text.entries.map(\.key) == kept.map(\.key) && after.text.hasBOM == before.text.hasBOM && after.text.endsWithBar == before.text.endsWithBar)
        let changed = Set(zip(kept, after.text.entries).filter { $0.value != $1.value }.map(\.0.key))
        let substack = try #require(before.text.properties["LAYERSUBSTACK_V8_0ID"])
        let r = "LAYER_V8_\(core.row)", g = "LAYER_V8_\(gnd.row)"
        #expect(changed == Set([r + "DIELHEIGHT", r + "$LSM$Thickness", r + "DIELCONST", r + "$LSM$DielectricConstant", r + "$LSM$LossTangent",
                                r + "DIELMATERIAL", r + "$LSM$Material", g + "NAME", g + "_\(substack)NAME", "IMPEDANCEPROFILE_V8_0IMPEDANCE",
                                "IMPEDANCEPROFILE_V8_0NAME", "IMPEDANCEPROFILE_V8_0TOLERANCE", "TRACEIMPEDANCE_V8_0WIDTH", "TRACEIMPEDANCE_V8_2GAP"]))
    }

    /// Add Layer and Delete Layer on a file: one write each, read back; a 4-layer starter made 6-layer builds a 6-layer board.
    @Test func addAndRemoveLayersWriteTheFile() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "4-layer.stackup")
        try await StackupFile.write(try #require(StackupFile.starterProfiles().first { $0.name == "4-layer" }).file, to: url)
        // Adding a layer drops every line's solver results; removing it gives the starter back without them.
        var unsolved = try StackupText(data: Data(contentsOf: url))
        unsolved.entries.removeAll(where: Self.isResult)
        let original = unsolved.data
        func ref(_ name: String) throws -> PcbConstraintEdit.LayerRef {
            let layer = try #require(StackupFile.read(url).stack.layers.first { $0.name == name })
            return try #require(PcbConstraintEdit.LayerRef(layer))
        }
        let gnd = try ref("GND")
        #expect(try await StackupFile.edit(url, [.addLayer(of: gnd, below: true, plane: false, name: "Inner 1")]))
        let added = try ref("Inner 1")
        #expect(try await StackupFile.edit(url, [.addLayer(of: added, below: true, plane: true, name: nil)]))
        let file = try StackupFile.read(url), stack = file.stack
        #expect(stack.layers.filter(\.kind.isCopper).map(\.name) == ["Top Layer", "GND", "Inner 1", "Internal Plane 1", "PWR", "Bottom Layer"])
        #expect(file.text.spans.map(\.name) == ["Thru 1:6"] && stack.impedanceProfiles.count == 2)
        let board = try await PcbDocument(data: BoardGenerator.data(.init(width: 50, height: 40, stackup: file, templatesLayer: false))).board.layerStack
        #expect(board.copperLayerCount == 6 && board.layers.filter(\.kind.isCopper).map(\.name) == stack.layers.filter(\.kind.isCopper).map(\.name))

        #expect(try await StackupFile.edit(url, [.removeLayer(try ref("Internal Plane 1"))]))
        #expect(try await StackupFile.edit(url, [.removeLayer(added)]))
        #expect(try Data(contentsOf: url) == original)
        // GND is the outer profiles' reference layer: refused, nothing written.
        await #expect(throws: (any Error).self) { try await StackupFile.edit(url, [.removeLayer(gnd)]) }
        #expect(try Data(contentsOf: url) == original)
    }

    /// A refused edit writes nothing, even after an accepted one in the same commit.
    @Test func refusedEditWritesNothing() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "2-layer.stackup")
        try await StackupFile.write(try #require(StackupFile.starterProfiles().first).file, to: url)
        let bytes = try Data(contentsOf: url), stack = try StackupFile.read(url).stack
        let core = try #require(stack.layers.first { $0.kind == .core }), top = try #require(PcbConstraintEdit.LayerRef(stack.layers.first { $0.kind == .signal }!))
        let c = try #require(PcbConstraintEdit.LayerRef(core))
        for edits: [PcbConstraintEdit] in [[.layerThickness(c, "40mil"), .removeLayer(top)], [.layerName(.init(guid: c.guid, layerID: c.layerID, name: "Old"), "New")],
                                           [.layerDielectricConstant(c, "0.5")], [.copperWeight(top, "2oz")]] {
            await #expect(throws: (any Error).self) { try await StackupFile.edit(url, edits) }
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    /// A line's saved solver results.
    static func isResult(_ e: StackupText.Entry) -> Bool { e.key.hasSuffix("IMPEDANCEERROR") || e.key.contains("_ELECTRICPARAMS_") }

    /// The 4-layer starter (lines 0/1: S50 on Top/Bottom, 2/3: D90 on Top/Bottom): an edit drops the solver results of exactly
    /// the lines whose solve inputs it changes; the other lines' results and every other entry stay as saved.
    @Test func geometryEditsDropTheStaleSolverResults() throws {
        let starter = try #require(StackupFile.starterProfiles().first { $0.name == "4-layer" }).file.text, stack = starter.stack
        func line(_ e: StackupText.Entry) -> Int? { Self.isResult(e) ? Int(e.key.dropFirst("TRACEIMPEDANCE_V8_".count).prefix { $0.isNumber }) : nil }
        #expect(Set(starter.entries.compactMap(line)) == [0, 1, 2, 3])
        func layer(_ name: String, in text: StackupText = starter) throws -> PcbConstraintEdit.LayerRef {
            let found = try #require(text.stack.layers.first { $0.name == name })
            return try #require(PcbConstraintEdit.LayerRef(found))
        }
        let s50 = try #require(PcbConstraintEdit.ProfileRef(stack.impedanceProfiles[0])), d90 = try #require(PcbConstraintEdit.ProfileRef(stack.impedanceProfiles[1]))
        let top = try layer("Top Layer"), d1 = try layer("Dielectric 1"), gnd = try layer("GND")
        func check(_ edit: PcbConstraintEdit, on text: StackupText = starter, drops lines: Set<Int>, sourceLocation: SourceLocation = #_sourceLocation) throws {
            var edited = text, plain = text
            try edited.apply(edit)
            plain.entries.removeAll(where: Self.isResult)
            try plain.apply(edit)
            #expect(edited.entries.filter(Self.isResult) == text.entries.filter { Self.isResult($0) && !lines.contains(line($0)!) }, sourceLocation: sourceLocation)
            #expect(edited.entries.filter { !Self.isResult($0) }.map(\.key) == plain.entries.map(\.key), sourceLocation: sourceLocation)
            if case .addLayer = edit {} else { #expect(edited.entries.filter { !Self.isResult($0) } == plain.entries, sourceLocation: sourceLocation) }
        }
        // Rows between Top and its reference GND, and the mask coating Top: Top's lines.
        try check(.layerThickness(d1, "9mil"), drops: [0, 2])
        try check(.layerDielectricConstant(d1, "4.2"), drops: [0, 2])
        try check(.layerLossTangent(d1, "0.01"), drops: [0, 2])
        try check(.layerType(d1, .core), drops: [0, 2])
        try check(.layerThickness(top, "2mil"), drops: [0, 2])
        try check(.layerThickness(gnd, "1mil"), drops: [0, 2])
        try check(.layerDielectricConstant(try layer("Top Solder"), "3.8"), drops: [0, 2])
        try check(.layerThickness(try layer("Dielectric 3"), "9mil"), drops: [1, 3])
        try check(.layerThickness(try layer("Dielectric 2"), "40mil"), drops: [])
        // A width or gap: that line; a target: the profile's lines; a layer added or removed: every line.
        try check(.traceWidth(s50, layer: top, "10mil"), drops: [0])
        try check(.traceGap(d90, layer: try layer("Bottom Layer"), "8mil"), drops: [3])
        try check(.profileTarget(s50, "55"), drops: [0, 1])
        try check(.addLayer(of: gnd, below: true, plane: false, name: "Inner 1"), drops: [0, 1, 2, 3])
        var grown = starter
        try grown.apply(.addLayer(of: gnd, below: true, plane: false, name: "Inner 1"))
        grown.entries += starter.entries.filter(Self.isResult)
        try check(.removeLayer(try layer("Inner 1", in: grown)), on: grown, drops: [0, 1, 2, 3])
        // Names, materials, tolerances and an edit to the saved value solve nothing.
        try check(.layerName(d1, "Prepreg 1"), drops: [])
        try check(.layerMaterial(d1, "FR-4 High Tg"), drops: [])
        try check(.profileTolerance(s50, "8"), drops: [])
        let row = try #require(stack.layers.first { $0.name == "Dielectric 1" }).row
        let saved = try #require(starter.properties["LAYER_V8_\(row)DIELHEIGHT"])
        var same = starter
        try same.apply(.layerThickness(d1, saved))
        #expect(same.data == starter.data)
    }
}
