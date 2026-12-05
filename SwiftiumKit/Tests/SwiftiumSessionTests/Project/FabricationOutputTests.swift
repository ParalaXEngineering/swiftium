import Foundation
import Testing
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport

@Suite struct FabricationOutputTests {
    @Test(arguments: ["BoardRegions/Data", "bOaRdReGiOnS/dAtA"])
    func boardRegionsHolesCutTheProfileAsIn3D(path: String) async throws {
        let folder = Corpus.package.appending(path: ".build/l1-fabrication/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "B.PcbDoc"), destination = folder.appending(path: "outputs")
        let fixture = try await PcbDocument(data: PCBViewerFixture.board())
        let region = try #require(fixture.source.streams.first { $0.path == "BoardRegions/Data" })
        let bytes = region.bytes.withUnsafeBytes { Array($0) }
        let board = Self.properties("|LAYER1NAME=Top|LAYER1NEXT=32|LAYER32NAME=Bottom|LAYER32NEXT=0|VX0=0mil|VY0=0mil|VX1=1000mil|VY1=0mil|VX2=1000mil|VY2=1000mil|VX3=0mil|VY3=1000mil")
        let original = Data(TestCFB([("Board6/Data", board), (path, bytes)]).bytes)
        try original.write(to: source)
        let reopened = try await PcbDocument(contentsOf: source)
        #expect(reopened.problems.isEmpty && reopened.board.regions.count == 0 && reopened.board.shapeBasedRegions.count == 0)
        #expect(reopened.preview3DParameters().cutouts.count == 1)
        let project = try await ProjectSession.open(document: source, store: DocumentStore())
        let output = try await project.fabricationOutput(at: source.path)
        try output.write(to: destination)
        // The BoardRegions hole (the fixture's slot, 600-800 x 200-400 mil) is a profile ring, as the 3D board shape cuts it.
        let profile = String(decoding: try #require(output.files.first { $0.name == "Board-Profile.gbr" }).data, as: UTF8.self)
        #expect(profile.contains("X15240000Y5080000D02*") && profile.contains("X20320000Y5080000D01*"))
        #expect(try Data(contentsOf: source) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["B.PcbDoc", "outputs"])
        await project.close()
    }

    /// G1 R3: an overrun in a stream fabrication never reads (a real board's PadViaLibraryCache) warns; one in a primitive stream blocks.
    @Test(arguments: ["PadViaLibraryCache/Data", "Nets6/Data"])
    func importProblemsBlockOnlyInStreamsFabricationReads(path: String) async throws {
        let folder = Corpus.package.appending(path: ".build/l1-fabrication/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "B.PcbDoc")
        let board = Self.properties("|LAYER1NAME=Top|LAYER1NEXT=32|LAYER32NAME=Bottom|LAYER32NEXT=0|VX0=0mil|VY0=0mil|VX1=1000mil|VY1=0mil|VX2=1000mil|VY2=1000mil|VX3=0mil|VY3=1000mil")
        try Data(TestCFB([("Board6/Data", board), (path, [0xFF, 0xFF, 0, 0, 1])]).bytes).write(to: source)
        let project = try await ProjectSession.open(document: source, store: DocumentStore())
        let stream = String(path.split(separator: "/")[0])
        try #require(try await project.pcb(at: source.path).current.document.problems.map(\.path) == [path])
        if stream == "Nets6" {
            await #expect { try await project.fabricationOutput(at: source.path) } throws: {
                String(describing: $0).contains("Resolve PCB import problems in Nets6 before fabrication export")
            }
        } else {
            let output = try await project.fabricationOutput(at: source.path)
            #expect(output.warnings.contains("Skipped unreadable PadViaLibraryCache records; fabrication does not use them"))
            #expect(output.files.contains { $0.name.hasSuffix(".gbr") })
        }
        await project.close()
    }

    @Test func sessionExportsBoardOriginAndRefusesExistingDestinations() async throws {
        let root = Corpus.package
        let folder = root.appending(path: ".build/c3-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "B.PcbDoc")
        let original = Data(TestCFB([("Board6/Data", Self.properties("|LAYER1NAME=Top|LAYER1NEXT=32|LAYER32NAME=Bottom|LAYER32NEXT=0|ORIGINX=100mil|ORIGINY=-100mil|KIND0=0|VX0=100mil|VY0=-100mil|KIND1=0|VX1=200mil|VY1=-100mil|KIND2=0|VX2=200mil|VY2=0mil|KIND3=0|VX3=100mil|VY3=0mil"))]).bytes)
        try original.write(to: source)
        let project = try await ProjectSession.open(document: source, store: DocumentStore())
        let output = try await project.fabricationOutput(at: source.path)
        let destination = folder.appending(path: "outputs")
        for step in [SafeWrite.Step.replace, .directorySync] {
            try SafeWrite.$checkpoint.withValue({ at, target in if target == destination && at == step { throw POSIXError(.EIO) } }) {
                #expect(throws: POSIXError(.EIO)) { try output.write(to: destination) }
            }
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["B.PcbDoc"])
        }
        try output.write(to: destination)
        for file in output.files { #expect(try Data(contentsOf: destination.appending(path: file.name)) == file.data) }
        let profile = try String(contentsOf: destination.appending(path: "Board-Profile.gbr"), encoding: .utf8)
        #expect(profile.contains("X0Y0D02*") && profile.contains("X2540000Y0D01*"))
        #expect(output.files.count == 10) // Two copper, six side layers, profile and job.
        #expect(throws: (any Error).self) { try output.write(to: destination) }
        let symlink = folder.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: destination)
        #expect(throws: (any Error).self) { try output.write(to: symlink) }
        #expect(throws: (any Error).self) { try output.write(to: source) }
        #expect(try Data(contentsOf: source) == original)
        let reopened = try await PcbDocument(contentsOf: source)
        #expect(reopened.problems.isEmpty && reopened.board.layers.count == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix(".swiftium-fabrication-") })
        await project.close()
    }

    @Test func malformedOriginOrOutlineNeverProducesAnOutputSet() async throws {
        for properties in ["|LAYER1NAME=Top|ORIGINX=bad", "|LAYER1NAME=Top|ORIGINX=0mil"] {
            let document = try await PcbDocument(data: Data(TestCFB([("Board6/Data", Self.properties(properties))]).bytes))
            #expect(throws: (any Error).self) {
                let origin = try document.fabricationOrigin()
                _ = try PCBFabrication(board: document.board, outline: document.preview3DParameters().outline,
                                       origin: .init(x: Double(origin.x), y: Double(origin.y)), name: "Board")
            }
        }
    }

    @Test(arguments: ["standard", "mixed"]) func sourceFeaturesMissingFromTheSceneAreRefused(casing: String) async throws {
        func path(_ value: String) -> String { casing == "mixed" ? value.enumerated().map { $0.offset.isMultiple(of: 2) ? String($0.element).lowercased() : String($0.element).uppercased() }.joined() : value }
        let invalidOutline = try await PcbDocument(data: Data(TestCFB([(path("Board6/Data"), Self.properties("|VX0=0mil|VY0=0mil|VX1=100mil|VY1=0mil|VX3=100mil|VY3=100mil"))]).bytes))
        #expect(throws: CommandError.self) { try invalidOutline.validateFabrication() }
        var via = [UInt8](repeating: 0, count: 75)
        via[74] = 2
        let complexVia = try await PcbDocument(data: Data(TestCFB([("Board6/Data", Self.properties("|VX0=0mil|VY0=0mil|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil")),(path("Vias6/Data"), [3, 75, 0, 0, 0] + via)]).bytes))
        // A per-layer via is drawn at its scalar diameter with the viewer's approximation issue, so preflight passes it.
        #expect(try complexVia.validateFabrication().isEmpty)
        for offset in [110, 230] {
            var payload = [UInt8](repeating: 0, count: 240)
            payload[offset] = 1
            let record = [UInt8(5), 240, 0, 0, 0] + payload + [1, 0, 0, 0, 0]
            let outline = Self.properties("|VX0=0mil|VY0=0mil|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil")
            let document = try await PcbDocument(data: Data(TestCFB([("Board6/Data", outline), (path("Texts6/Data"), record)]).bytes))
            #expect(try document.validateFabrication().isEmpty) // DF-181: inverted and framed text export what the scene draws
        }
        // A valid outline, so only the region decides; every cutout is accepted (the profile and 3D cut it, the region draws on its layer).
        let outline = Self.properties("|VX0=0mil|VY0=0mil|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil")
        for properties in ["|KIND=0|ISBOARDCUTOUT=TRUE", "|KIND=2|ISBOARDCUTOUT=TRUE|V7_LAYER=MULTILAYER", "|KIND=0|PADINDEX=1",
                           "|KIND=0|ISBOARDCUTOUT=TRUE|LAYER=KEEPOUT|KEEPOUT=TRUE|V7_LAYER=MULTILAYER"] {
            let record = [UInt8(11)] + Self.littleEndian(22+properties.utf8.count+1) + [UInt8](repeating: 0, count: 18)
                + Self.properties(properties)
            let document = try await PcbDocument(data: Data(TestCFB([("Board6/Data", outline), (path("Regions6/Data"), record)]).bytes))
            // A custom pad's region (PADINDEX) exports as the scene draws it.
            #expect(try document.validateFabrication().isEmpty)
        }
    }

    @Test(arguments: ["Inside", "Outside"]) func linearDimensionsShareMeasuredGeometryAndRejectInvalidValues(position: String) async throws {
        let properties = "|OBJECTID=13|DIMENSIONKIND=1|DIMENSIONLAYER=MECHANICAL6|REFERENCES_COUNT=2|TEXTFORMAT=10|TEXTPRECISION=2|ARROWPOSITION=\(position)|ANGLE=0|X1=0mil|Y1=100mil|REFERENCE0POINTX=0mil|REFERENCE0POINTY=0mil|REFERENCE1POINTX=1000mil|REFERENCE1POINTY=0mil|LINEWIDTH=10mil|EXTENSIONLINEWIDTH=10mil|EXTENSIONPICKGAP=10mil|EXTENSIONOFFSET=10mil|ARROWLENGTH=50mil|ARROWSIZE=20mil|ARROWLINEWIDTH=5mil|TEXTHEIGHT=60mil|TEXTLINEWIDTH=6mil|TEXTDIMENSIONUNIT=Millimeters|TEXT1X=400mil|TEXT1Y=110mil|TEXT1ANGLE=0|TEXT1MIRROR=FALSE"
        for change in ["", "|ANGLE=nan", "|DIMENSIONKIND=2", "|TEXTPRECISION=99", "|LINEWIDTH=-1mil", "|REFERENCE1POINTX=bad", "|BOLD=TRUE", "|TEXT1MIRROR=bad"] {
            // Replace the winning property rather than appending a duplicate key.
            var value = properties
            if !change.isEmpty {
                let pair = change.dropFirst().split(separator:"=",maxSplits:1).map(String.init)
                value = value.split(separator:"|").filter { !$0.hasPrefix(pair[0]+"=") }.map(String.init).joined(separator:"|") + change
            }
            let document = try await PcbDocument(data:Data(TestCFB([("Board6/Data", Self.properties("|VX0=0mil|VY0=0mil|VX1=1000mil|VY1=0mil|VX2=1000mil|VY2=1000mil|VX3=0mil|VY3=1000mil")), ("dImEnSiOnS6/dAtA",[1,0]+Self.properties(value))]).bytes))
            if change.isEmpty {
                #expect(try document.validateFabrication().isEmpty)
                let dimension = try #require(document.board.dimensions.first)
                #expect(dimension.text == "25.40")
                #expect(dimension.lines.count == 7)
                #expect(dimension.lines[0].start.x == 0 && dimension.lines[0].end.x == 10_000_000)
                #expect(dimension.lines[0].start.y == 1_000_000 && dimension.lines[0].end.y == 1_000_000)
                let arrows = Array(dimension.lines.suffix(4))
                let xs: [Double] = position == "Inside" ? [200_000, 200_000, 9_800_000, 9_800_000] : [-200_000, -200_000, 10_200_000, 10_200_000]
                for (index, arrow) in arrows.enumerated() {
                    #expect(arrow.end.x == xs[index])
                    #expect(abs(abs(arrow.end.y-1_000_000)-200_000/3.0) < 0.0001)
                    #expect(arrow.width == 50_000)
                }
                let scene = PCBScene(document.board)
                #expect(scene.objects.count == 8)
                #expect(scene.objects.allSatisfy { if case .dimension(0) = $0.identity { return true }; return false })
            } else {
                // Not drawn, with the viewer's issue: export like the viewer, never refused (R1).
                #expect(document.board.dimensions.isEmpty && !document.board.dimensionIssues.isEmpty)
                #expect(try document.validateFabrication().isEmpty)
            }
        }
    }

    /// B61/B56: UNIV charlist affixes (TI), zero-width arrow/extension lines (TI Mechanical 2) and the line break around on-line text (OpenRex GM6).
    @Test func linearDimensionAffixesZeroWidthLinesAndTextGap() async throws {
        let base = "|OBJECTID=13|DIMENSIONKIND=1|DIMENSIONLAYER=MECHANICAL2|REFERENCES_COUNT=2|TEXTFORMAT=10|TEXTPRECISION=2|ARROWPOSITION=Inside|ANGLE=0|X1=0mil|Y1=100mil|REFERENCE0POINTX=0mil|REFERENCE0POINTY=0mil|REFERENCE1POINTX=1000mil|REFERENCE1POINTY=0mil|LINEWIDTH=10mil|EXTENSIONLINEWIDTH=0mil|EXTENSIONPICKGAP=10mil|EXTENSIONOFFSET=10mil|ARROWLENGTH=100mil|ARROWSIZE=60mil|ARROWLINEWIDTH=0mil|TEXTHEIGHT=60mil|TEXTLINEWIDTH=6mil|TEXTGAP=10mil|TEXTDIMENSIONUNIT=Millimeters|TEXT1X=400mil|TEXT1Y=70mil|TEXT1ANGLE=0|TEXT1MIRROR=FALSE|TEXTSUFFIX=MM"
        func decode(_ extra: String) async throws -> PcbDocument {
            // The first spelling of a key wins, so replace rather than append.
            let keys = extra.split(separator:"|").map { $0.prefix { $0 != "=" } + "=" }
            let value = base.split(separator:"|").filter { pair in !keys.contains { pair.hasPrefix($0) } }.map { "|" + $0 }.joined() + extra
            return try await PcbDocument(data:Data(TestCFB([("Board6/Data", Self.properties("|VX0=0mil|VY0=0mil|VX1=1000mil|VY1=0mil|VX2=1000mil|VY2=1000mil|VX3=0mil|VY3=1000mil")), ("Dimensions6/Data",[1,0]+Self.properties(value))]).bytes))
        }
        let plain = try await decode("")
        #expect(try #require(plain.board.dimensions.first).text == "25.40MM")
        // B347: the line between the arrows takes ARROWLINEWIDTH (0 here), not LINEWIDTH (10 mil), so with zero-width extensions
        // nothing but the text is drawn, as TI GM2 plots all of it on the zero-size D25; the Mechanical 2 film holds the label only.
        #expect(plain.board.dimensions[0].lines.isEmpty)
        let origin = try plain.fabricationOrigin()
        let files = try PCBFabrication(board: plain.board, outline: plain.preview3DParameters().outline, origin: .init(x: Double(origin.x), y: Double(origin.y)), name: "Board").files
        let film = try #require(files.first { $0.name == "Board-Mechanical2.gbr" })
        #expect(!String(decoding: film.data, as: UTF8.self).contains("C,0.254"))
        let arrowed = try #require(try await decode("|ARROWLINEWIDTH=3mil").board.dimensions.first)
        // The main line breaks 16 mil (TEXTGAP + TEXTLINEWIDTH) around 7*60-20 mil of text; zero-width extensions are dropped.
        #expect(arrowed.lines.count == 6 && arrowed.lines.allSatisfy { $0.width == 30_000 })
        #expect(arrowed.lines.prefix(2).map(\.start.x) == [0, 8_160_000] && arrowed.lines.prefix(2).map(\.end.x) == [3_840_000, 10_000_000])
        let unicode = try #require(try await decode("|TEXTPREFIXUNIV=216|TEXTSUFFIXUNIV=77,77").board.dimensions.first)
        #expect(unicode.text == "\u{D8}25.40MM")
        let below = try #require(try await decode("|TEXT1Y=20mil|ARROWLINEWIDTH=3mil").board.dimensions.first)
        #expect(below.lines.count == 5 && below.lines[0].end.x == 10_000_000)
        for list in ["77,x", "55296"] {  // not a number; an unpaired surrogate
            let bad = try await decode("|TEXTSUFFIXUNIV=\(list)")
            #expect(bad.board.dimensions.isEmpty && !bad.board.dimensionIssues.isEmpty)
            #expect(try bad.validateFabrication().isEmpty)
        }
    }

    private static func littleEndian(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> (8*$0)) } }

    @Test(arguments: ["CustomShapes", "CornerRadiusChamfer", "Dimensions6"])
    func unrepresentedSourceTablesRefuseBeforePublication(storage: String) async throws {
        let root = Corpus.package
        let folder = root.appending(path: ".build/c3-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = Self.properties("|LAYER1NAME=Top|LAYER1NEXT=32|LAYER32NAME=Bottom|LAYER32NEXT=0|VX0=0mil|VY0=0mil|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil")
        let record = storage == "Dimensions6"
            ? [UInt8(1), 0] + Self.properties("|DIMENSIONKIND=1|OBJECTID=13|DIMENSIONLAYER=MECHANICAL16|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil")
            : Self.properties("|PRIMITIVEINDEX=0|PRIMITIVEOBJECTID=2|SCR0.LAYER=TOP|SCR0.CRPCTEX=25.5")
        for path in [storage + "/Data", storage.lowercased() + "/data"] {
            for bytes in [[], record] {
                let source = folder.appending(path: UUID().uuidString + ".PcbDoc")
                let destination = folder.appending(path: UUID().uuidString)
                let original = Data(TestCFB([("Board6/Data", board), (path, bytes), (storage + "/Header", Self.littleEndian(0))]).bytes)
                try original.write(to: source)
                let document = try await PcbDocument(contentsOf: source)
                #expect(document.problems.isEmpty)
                let project = try await ProjectSession.open(document: source, store: DocumentStore())
                do {
                    let output = try await project.fabricationOutput(at: source.path)
                    try output.write(to: destination)
                    // A dimension the viewer cannot draw exports with its issue as a warning (R1).
                    // Custom pad shape tables export what the scene draws for those pads (their saved land shape).
                    #expect(bytes.isEmpty || storage != "Dimensions6" || output.warnings.contains { document.board.dimensionIssues.contains($0) })
                    #expect(FileManager.default.fileExists(atPath: destination.path))
                } catch {
                    #expect(!bytes.isEmpty && error is CommandError && String(describing: error).contains(path), "\(error)")
                    #expect(!FileManager.default.fileExists(atPath: destination.path))
                }
                #expect(try Data(contentsOf: source) == original)
                #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix(".swiftium-fabrication-") })
                await project.close()
            }
        }
    }

    @Test(arguments: ["EmbeddedBoards6/Data", "eMbEdDeDbOaRdS6/dAtA"]) func embeddedBoardArraysExportWithoutTheArray(path: String) async throws {
        let root = Corpus.package
        let folder = root.appending(path: ".build/c3-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for flag in ["", "|ISVIEWPORT=FALSE", "|ISVIEWPORT=TRUE"] {
            let source = folder.appending(path: UUID().uuidString + ".PcbDoc")
            let destination = folder.appending(path: UUID().uuidString)
            let board = "|LAYER1NAME=Top|LAYER1NEXT=32|LAYER32NAME=Bottom|LAYER32NEXT=0|VX0=0mil|VY0=0mil|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil"
            try Data(TestCFB([("Board6/Data", Self.properties(board)), (path, Self.properties("|DOCUMENTPATH=child.PcbDoc|ROWCOUNT=2|COLCOUNT=2" + flag))]).bytes).write(to: source)
            let project = try await ProjectSession.open(document: source, store: DocumentStore())
            // The viewer draws no embedded board array, so the export leaves it out and names it.
            let result = try await project.fabricationOutput(at: source.path)
            try result.write(to: destination)
            #expect(result.warnings.contains("Embedded board array not drawn (1)") == (flag != "|ISVIEWPORT=TRUE"))
            await project.close()
        }
    }

    /// A board cutout region on a copper layer cuts the board and is never plotted as copper (viewer and export alike).
    @Test func boardCutoutRegionOnCopperIsNotArtwork() async throws {
        func scene(_ flag: String) async throws -> PCBScene {
            var payload = [UInt8](repeating: 0, count: 18); payload[0] = 1
            payload += Self.properties("|KIND=0|LAYER=TOP\(flag)") + Self.littleEndian(3)
            for (x, y) in [(2_000_000.0, 2_000_000.0), (4_000_000, 2_000_000), (4_000_000, 4_000_000)] {
                for v in [x, y] { payload += (0..<8).map { UInt8(truncatingIfNeeded: v.bitPattern >> (8*$0)) } }
            }
            let board = Self.properties("|LAYER1NAME=Top|LAYER1NEXT=32|LAYER32NAME=Bottom|LAYER32NEXT=0|VX0=0mil|VY0=0mil|VX1=1000mil|VY1=0mil|VX2=1000mil|VY2=1000mil|VX3=0mil|VY3=1000mil")
            let document = try await PcbDocument(data: Data(TestCFB([("Board6/Data", board), ("Regions6/Data", [11] + Self.littleEndian(payload.count) + payload)]).bytes))
            return PCBScene(document.board)
        }
        #expect(try await scene("").objects.contains { $0.identity.pcb?.kind == .regions })
        #expect(try await !scene("|ISBOARDCUTOUT=TRUE").objects.contains { $0.identity.pcb?.kind == .regions })
    }

    /// A saved Multi-Layer cutout (azure/oak form) reaches the profile through the session, from the same contour the 3D view uses.
    @Test func boardCutoutJoinsTheSessionProfile() async throws {
        let folder = Corpus.package.appending(path: ".build/l1-fabrication/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "B.PcbDoc")
        var payload = [UInt8](repeating: 0, count: 18); payload[0] = 56
        payload.replaceSubrange(3..<13, with: [UInt8](repeating: 255, count: 10))
        payload += Self.properties("|KIND=0|ISBOARDCUTOUT=TRUE|LAYER=KEEPOUT|KEEPOUT=TRUE|V7_LAYER=MULTILAYER") + Self.littleEndian(3)
        for (x, y) in [(2_000_000.0, 2_000_000.0), (4_000_000, 2_000_000), (4_000_000, 4_000_000)] {
            for v in [x, y] { payload += (0..<8).map { UInt8(truncatingIfNeeded: v.bitPattern >> (8*$0)) } }
        }
        let board = Self.properties("|LAYER1NAME=Top|LAYER1NEXT=32|LAYER32NAME=Bottom|LAYER32NEXT=0|LAYER74NAME=Multi-Layer|VX0=0mil|VY0=0mil|VX1=1000mil|VY1=0mil|VX2=1000mil|VY2=1000mil|VX3=0mil|VY3=1000mil")
        try Data(TestCFB([("Board6/Data", board), ("Regions6/Data", [11] + Self.littleEndian(payload.count) + payload)]).bytes).write(to: source)
        let project = try await ProjectSession.open(document: source, store: DocumentStore())
        let output = try await project.fabricationOutput(at: source.path)
        let profile = String(decoding: try #require(output.files.first { $0.name == "Board-Profile.gbr" }).data, as: UTF8.self)
        #expect(profile.contains("X5080000Y5080000D02*") && profile.contains("X10160000Y5080000D01*"))
        #expect(output.warnings.contains { $0.hasPrefix("Board cutouts") })
        await project.close()
        // The ShapeBasedRegions6 twin is drawn through a complete cyclic Regions6 contour, in either direction; one without it is named.
        let triangle = [(2_000_000, 2_000_000), (4_000_000, 2_000_000), (4_000_000, 4_000_000)]
        func shape(_ dx: Int, _ vertices: [(Int, Int)]) -> [UInt8] {
            var p = [UInt8](repeating: 0, count: 18); p[0] = 56
            p.replaceSubrange(3..<13, with: [UInt8](repeating: 255, count: 10))
            p += Self.properties("|KIND=0|ISBOARDCUTOUT=TRUE|LAYER=KEEPOUT|KEEPOUT=TRUE|V7_LAYER=MULTILAYER") + Self.littleEndian(vertices.count)
            for (x, y) in vertices + [vertices[0]] {
                p += [0] + Self.littleEndian(x + dx) + Self.littleEndian(y) + [UInt8](repeating: 0, count: 28)
            }
            return [11] + Self.littleEndian(p.count) + p
        }
        for (dx, vertices) in [(0, triangle), (1, [triangle[1], triangle[0], triangle[2]]), (1_000, triangle)] {
            let document = try await PcbDocument(data: Data(TestCFB([("Board6/Data", board), ("Regions6/Data", [11] + Self.littleEndian(payload.count) + payload),
                                                                    ("ShapeBasedRegions6/Data", shape(dx, vertices))]).bytes))
            #expect(document.problems.isEmpty)
            #expect(try document.validateFabrication() == (dx <= 1 ? [] : ["Board cutout not drawn: ShapeBasedRegions6(0) has no Regions6 contour"]))
        }
        var rectangle = Array(payload.dropLast(3*16 + 4)) + Self.littleEndian(4) + Array(payload.suffix(3*16))
        for v in [2_000_000.0, 4_000_000.0] { rectangle += (0..<8).map { UInt8(truncatingIfNeeded: v.bitPattern >> (8*$0)) } }
        for (plain, shaped, slot) in [(rectangle, shape(0, triangle), 0),
                                     (rectangle, shape(0, [triangle[0], triangle[2], triangle[1], (2_000_000, 4_000_000)]), 0),
                                     (payload, shape(0, triangle) + shape(0, triangle), 1)] {
            let document = try await PcbDocument(data: Data(TestCFB([("Board6/Data", board), ("Regions6/Data", [11] + Self.littleEndian(plain.count) + plain),
                                                                    ("ShapeBasedRegions6/Data", shaped)]).bytes))
            #expect(document.problems.isEmpty)
            // Two twins of one drawn contour are both drawn.
            #expect(try document.validateFabrication() == (slot == 1 ? [] : ["Board cutout not drawn: ShapeBasedRegions6(\(slot)) has no Regions6 contour"]))
        }
    }

    /// B4: one warning per pour with copper edited next to it, none on the board as opened. Corpus-gated.
    @Test(.timeLimit(.minutes(8))) func editedCopperNextToAPourWarnsOnce() async throws {
        guard let found = try await PcbRepourCorpus.find() else { try Test.cancel("no corpus board with a pour and a track in it") }
        let folder = Corpus.package.appending(path: ".build/pcb-repour-fab/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbRepourCorpus.copy(found.source, to: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        func warnings() async throws -> [String] { try await project.fabricationOutput(at: file.path).warnings.filter { $0.hasSuffix("exported as last poured") } }
        #expect(try await warnings().isEmpty, "the board as opened")
        let editor = try await project.pcbEditor(at: file.path)
        let state = await editor.state(), ref = try #require(ObjectRef("Track(\(found.track))", document: state.board.document))
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit([ref], ["Width": "37.25mil"], unit: .mil, locale: PcbRepourCorpus.posix))], base: state.version, label: "Width")
        let after = try await warnings(), names = await editor.repourNames()
        #expect(after.count == names.count && !after.isEmpty && after.allSatisfy { $0.hasPrefix("Pour ") && $0.contains(" needs a repour") })
        #expect(after.contains { $0.hasPrefix("Pour \(found.pourName) needs") })
        await project.close()
    }

    static func properties(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8) + [0]
        return (0..<4).map { UInt8(truncatingIfNeeded: bytes.count >> (8*$0)) } + bytes
    }
}
