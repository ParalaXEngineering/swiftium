import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
@testable import SwiftiumDerived
import SwiftiumTestSupport
@testable import SwiftiumSession

@Suite struct ProbeSearchTests {
    private func fixture() throws -> (CompiledSnapshot, [String: Schematic], Board) {
        func sheet(_ records: [String]) throws -> Schematic { try SchematicDocument(data: schematicFixture(records)).schematic }
        let top = try sheet(["|RECORD=31", "|RECORD=15|UNIQUEID=REPEATSS", "|RECORD=32|OWNERINDEX=1|TEXT=Repeat(M, 1, 2)",
                             "|RECORD=33|OWNERINDEX=1|TEXT=M.SchDoc", "|RECORD=4|TEXT=Signal top|LOCATION.X=100|LOCATION.Y=100"])
        let channel = try sheet(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001", "|RECORD=34|OWNERINDEX=1|TEXT=R1|LOCATION.X=100|LOCATION.Y=100",
                                 "|RECORD=4|TEXT=Signal signal Signal_1 signaling µSignal|LOCATION.X=100|LOCATION.Y=100",
                                 "|RECORD=25|TEXT=Signal|LOCATION.X=100|LOCATION.Y=200"])
        var options = CompiledProject.Options(); options.scope = .hierarchical
        options.channelDesignatorFormat = "$ChannelIndex$Component"
        var board = Board()
        let layer = PcbLayer(0x01000001), bottom = PcbLayer(0x0100FFFF)
        board.layers.append(.init(layer: layer, name: "Top Layer", stackPosition: 0))
        board.layers.append(.init(layer: bottom, name: "Bottom Layer", stackPosition: 1))
        let c = board.components.append(.init(layer: layer, x: 0, y: 0, rotation: 0, designator: "R1", pattern: "SignalFootprint"))
        board.componentParameters[c.slot] = ["Comment": "Signal resistor"]
        let net = board.nets.append(.init(name: "Signal"))
        board.tracks.append(.init(header: .init(layer: layer, net: net, component: c), startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000))
        board.tracks.append(.init(header: .init(layer: bottom, net: net), startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000))
        let land = PadShape(shape: 1, sizeX: 100_000, sizeY: 100_000)
        board.pads.append(.init(header: .init(layer: PCBViewState.multiLayer, net: net, component: c), designator: "1", x: 0, y: 0,
                                top: land, middle: land, bottom: land, holeSize: 50_000, rotation: 0, plated: true, stackMode: 0))
        let docs = ["/Top.SchDoc": top, "/M.SchDoc": channel]
        let compiled = CompiledProject(sheets: [("Top.SchDoc", SheetConnectivity(top)), ("M.SchDoc", SheetConnectivity(channel))], options: options, pcb: PCBSide(board: board))
        let snapshot = CompiledSnapshot(id: .make(), sheets: ["/Top.SchDoc", "/M.SchDoc"].map { .init(path: $0, document: docs[$0]!.document, version: .init(0)) },
                                        pcb: .init(path: "/B.PcbDoc", document: board.document, version: .init(0)), project: "fixture", harnesses: [], variant: nil, compiled: compiled)
        return (snapshot, docs, board)
    }

    @Test func sheetCopiesLayerSideAndElsewhere() throws {
        let (snapshot, docs, board) = try fixture()
        let index = try ProbeSearch.Index(snapshot: snapshot, sheets: docs, board: board)
        let instances = snapshot.compiled.instances.indices.filter { snapshot.compiled.instances[$0].sheet == "M.SchDoc" }
        try #require(instances.count == 2)
        var tiles: [NetProbe.Tile] = instances.map { i in
            .init(kind: .sheet, id: "sheet:\(i)", title: "M", members: 0, bounds: .empty, instance: i, copy: snapshot.compiled.instances[i].path)
        }
        tiles += [.init(kind: .layer, id: "top", title: "Top", members: 0, bounds: .empty, layer: PcbLayer(0x01000001)),
                  .init(kind: .layer, id: "empty", title: "Empty", members: 0, bounds: .empty, layer: PcbLayer(0x01020001))]
        let found = try index.matches(.init(text: "Signal"), tiles: tiles, snapshot: snapshot.id)
        #expect(found.tiles.map(\.count) == [2, 2, 3, 0])
        #expect(found.total == 9 && found.perKind == ["text": 3, "netLabel": 2, "net": 3, "designator": 1])
        #expect(found.elsewhere.map(\.name) == ["Top.SchDoc", "Bottom Layer"])
        #expect(found.elsewhere.map(\.count) == [1, 1])
        for tile in found.tiles.prefix(2) {
            #expect(tile.matches.allSatisfy { $0.object.schematic?.document == docs["/M.SchDoc"]?.document && !$0.bounds.isEmpty })
        }
        // A wrong channel path never borrows another copy's hits.
        tiles[0].copy = "wrong"
        #expect(try index.matches(.init(text: "Signal"), tiles: tiles, snapshot: snapshot.id).tiles[0].count == 0)
        let side = NetProbe.Tile(kind: .layer, id: "side", title: "Top side", members: 0, bounds: .empty, side: PcbLayer(0x01000001))
        let sideResult = try index.matches(.init(text: "R1", kinds: [.designator]), tiles: [side], snapshot: snapshot.id)
        #expect(sideResult.tiles[0].count == 1)
        #expect(sideResult.tiles[0].matches.map(\.object) == [.pcb(PrimitiveRef(.tracks, 0))])
    }

    @Test func pcbComponentFieldsCountOnceWhilePrimitiveFieldsKeepEveryHit() throws {
        let (snapshot, docs, board) = try fixture()
        let index = try ProbeSearch.Index(snapshot: snapshot, sheets: docs, board: board)
        let tile = NetProbe.Tile(kind: .layer, id: "top", title: "Top", members: 0, bounds: .empty, layer: PcbLayer(0x01000001))
        for text in ["R1", "resistor", "SignalFootprint"] {
            let result = try index.matches(.init(text: text, kinds: [.designator]), tiles: [tile], snapshot: snapshot.id)
            #expect(result.tiles[0].count == 1)
            let match = try #require(result.tiles[0].matches.first)
            #expect(match.object == .pcb(.init(.tracks, 0)))
            #expect(match.bounds.minX <= -50_000 && match.bounds.maxX >= 1_050_000)
        }
        let nets = try index.matches(.init(text: "Signal", kinds: [.net]), tiles: [tile], snapshot: snapshot.id)
        #expect(nets.total == 3 && nets.tiles[0].count == 2)
        #expect(Set(nets.tiles[0].matches.map(\.object)) == [.pcb(.init(.tracks, 0)), .pcb(.init(.pads, 0))])
        #expect(try index.matches(.init(text: "R1.1", kinds: [.pad]), tiles: [tile], snapshot: snapshot.id).tiles[0].count == 1)
    }

    @Test func elsewhereKeepsChannelQualifiedSheetNames() throws {
        let (snapshot, docs, board) = try fixture()
        let index = try ProbeSearch.Index(snapshot: snapshot, sheets: docs, board: board)
        let result = try index.matches(.init(text: "Signal", kinds: [.netLabel]), tiles: [], snapshot: snapshot.id)
        #expect(result.elsewhere.map(\.name) == ["M.SchDoc (A)", "M.SchDoc (B)"])
        #expect(result.elsewhere.compactMap(\.copy) == ["\\1REPEATSS", "\\2REPEATSS"])
    }

    @Test func caseWordsKindsAndStaleSnapshot() throws {
        let (snapshot, docs, board) = try fixture()
        let index = try ProbeSearch.Index(snapshot: snapshot, sheets: docs, board: board)
        func find(_ query: ProbeSearch.Query) throws -> ProbeSearch.Result { try index.matches(query, tiles: [], snapshot: snapshot.id) }
        #expect(try find(.init(text: "signal", kinds: [.text])).total == 3)
        #expect(try find(.init(text: "signal", kinds: [.text], matchCase: true, wholeWord: true)).total == 2)
        #expect(try find(.init(text: "SIGNAL", kinds: [.text], matchCase: true)).total == 0)
        #expect(try find(.init(text: "Signal_1", kinds: [.text], wholeWord: true)).total == 2)
        #expect(try find(.init(text: "R1.1", kinds: [.pad], wholeWord: true)).total == 1)
        #expect(try find(.init(text: "R1", kinds: [.designator], wholeWord: true)).total == 3)
        #expect(try find(.init(text: "Signal", kinds: [.net], wholeWord: true)).total == 3)
        #expect(try find(.init(text: "resistor", kinds: [.designator])).total == 1)
        #expect(try find(.init(text: "SignalFootprint", kinds: [.designator])).total == 1)
        #expect(try find(.init(text: "")).total == 0)
        #expect(try find(.init(text: "Signal", kinds: [])).total == 0)
        #expect(throws: ProbeSearch.Error.staleSnapshot) { try index.matches(.init(text: "Signal"), tiles: [], snapshot: .make()) }
        #expect(throws: ProbeSearch.Error.changedInput("/B.PcbDoc")) { try ProbeSearch.Index(snapshot: snapshot, sheets: docs, board: Board()) }
    }

    @Test func ownedPCBCommentWithoutParametersIsSearchable() throws {
        let (snapshot, docs, original) = try fixture()
        var board = original
        let id = try #require(board.components.ids.first { _ in true })
        board.componentParameters = [:]
        board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006), component: id), x: 0, y: 0,
            height: 100_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: "10k", isComment: true))
        let index = try ProbeSearch.Index(snapshot: snapshot, sheets: docs, board: board)
        let result = try index.matches(.init(text: "10k", kinds: [.designator]), tiles: [], snapshot: snapshot.id)
        #expect(result.total == 1)
        #expect(result.elsewhere.flatMap(\.matches).contains { $0.object == .pcb(.init(.tracks, 0)) })
    }

    @Test(arguments: [false, true])
    func rawDotPrefixedPCBCommentsStaySearchable(owned: Bool) throws {
        let (snapshot, docs, original) = try fixture()
        var board = original
        let id = try #require(board.components.ids.first { _ in true })
        board.componentParameters[id.slot] = owned ? [:] : ["cOmMeNt": ".1uF"]
        if owned {
            board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006), component: id), x: 0, y: 0,
                height: 100_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: ".Comment", isComment: true))
            board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006), component: id), x: 0, y: 0,
                height: 100_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: ".1uF", isComment: true))
        }
        #expect(TextResolver().componentComments(in: board)[id.slot] == ".1uF") // B36/DF-10: `.1uF` is literal, as Altium displays it.
        let index = try ProbeSearch.Index(snapshot: snapshot, sheets: docs, board: board)
        let result = try index.matches(.init(text: ".1uF", kinds: [.designator], matchCase: true), tiles: [], snapshot: snapshot.id)
        #expect(result.total == 1)
        #expect(result.perKind == ["designator": result.total])
        #expect(result.elsewhere.flatMap(\.matches).contains { $0.object == .pcb(.init(.tracks, 0)) })
    }

    @Test func rawAndResolvedPCBCommentsShareObjectCounts() throws {
        let (snapshot, docs, original) = try fixture()
        var board = original
        let id = try #require(board.components.ids.first { _ in true })
        board.componentParameters[id.slot] = ["Comment": ".Value", "Value": "10k"]
        let index = try ProbeSearch.Index(snapshot: snapshot, sheets: docs, board: board)
        for text in [".Value", "10k"] {
            let result = try index.matches(.init(text: text, kinds: [.designator]), tiles: [], snapshot: snapshot.id)
            #expect(result.total == 1 && result.perKind == ["designator": 1])
        }
    }

    @Test func wideLabelBoundsContainLaidOutGlyphs() throws {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=4|TEXT=WWWW|LOCATION.X=100|LOCATION.Y=100"])).schematic
        let compiled = CompiledProject(sheets: [("A.SchDoc", SheetConnectivity(sheet))], options: .init())
        let snapshot = CompiledSnapshot(id: .make(), sheets: [.init(path: "/A.SchDoc", document: sheet.document, version: .init(0))],
            pcb: nil, project: "fixture", harnesses: [], variant: nil, compiled: compiled)
        let index = try ProbeSearch.Index(snapshot: snapshot, sheets: ["/A.SchDoc": sheet], board: nil)
        let match = try #require(index.matches(.init(text: "WWWW"), tiles: [], snapshot: snapshot.id).elsewhere.first?.matches.first)
        let scene = SchematicSceneBuilder.build(sheet, excludingSheet: true)
        let object = try #require(scene.objects.first { if case .text = $0.geometry { true } else { false } })
        guard case let .text(text) = object.geometry else { return }
        let points = text.outlinePolygons(offset: text.anchorOffset(text.coreTextLine(pixelHeight: text.height))).flatMap { $0 }.flatMap { $0 }
        #expect(!points.isEmpty)
        for point in points {
            #expect(Double(match.bounds.minX) <= point.x && Double(match.bounds.maxX) >= point.x
                && Double(match.bounds.minY) <= point.y && Double(match.bounds.maxY) >= point.y)
        }
    }

    @Test func liveSessionAgreesWithProjectFindAndRejectsEditedSnapshot() async throws {
        let folder = Corpus.package.appending(path: ".build/probe-search-tests/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb"), file = folder.appending(path: "A.SchDoc")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: url)
        try schematicFixture(["|RECORD=31", "|RECORD=4|TEXT=old"]).write(to: file)
        let session = try await ProjectSession.open(url, store: DocumentStore())
        do {
            let editor = try await session.sheetEditor(at: file.path)
            let current = await editor.current
            var node = SchematicNode.altiumDefault(.label); node.content = .text("Live signal Signal_1"); node.properties["TEXT"] = "Live signal Signal_1"
            _ = try await editor.apply([.add(node)], base: current.token)
            let snapshot = try await session.snapshot(), index = try await session.probeSearchIndex(for: snapshot)
            let cached = try await session.probeSearchIndex(for: snapshot)
            #expect(cached.snapshot == index.snapshot)
            for (text, matchCase, wholeWord) in [("signal", false, false), ("signal", true, true), ("Signal", true, true), ("Live", false, true)] {
                var options = ProjectFindOptions(text: text); options.matchCase = matchCase; options.wholeWord = wholeWord
                let expected = try await session.find(options)
                let result = try index.matches(.init(text: text, matchCase: matchCase, wholeWord: wholeWord), tiles: [], snapshot: snapshot.id)
                #expect(Set(result.elsewhere.flatMap(\.matches).compactMap(\.object.schematic)) == Set(expected.map(\.id)))
            }
            #expect(try SchematicDocument(contentsOf: file).schematic.drawingOrder.count == 2)
            _ = try await editor.undo()
            let next = try await session.snapshot()
            #expect(throws: ProbeSearch.Error.staleSnapshot) { try index.matches(.init(text: "Live"), tiles: [], snapshot: next.id) }
            await #expect(throws: (any Error).self) { try await session.probeSearchIndex(for: snapshot) }
            #expect(try await session.probeSearchIndex(for: next).matches(.init(text: "Live"), tiles: [], snapshot: next.id).total == 0)
            await session.close()
        } catch { await session.close(); throw error }
    }

    @Test func unicodeAndFirstMatchAgreeWithFindRanges() throws {
        let (snapshot, docs, board) = try fixture()
        let index = try ProbeSearch.Index(snapshot: snapshot, sheets: docs, board: board)
        for text in ["Signal", "signal", "Signal_", "µSignal", "µsignal", "R", "1", ".", "", "NO MATCH"] {
            for matchCase in [false, true] {
                for wholeWord in [false, true] {
                    var options = ProjectFindOptions(text: text); options.matchCase = matchCase; options.wholeWord = wholeWord
                    for entry in index.entries {
                        for value in entry.values {
                            #expect(options.ranges(in: value.text, firstOnly: true) == Array(options.ranges(in: value.text).prefix(1)))
                        }
                    }
                    let expected = index.entries.count { $0.values.contains { !options.ranges(in: $0.text).isEmpty } }
                    #expect(try index.matches(.init(text: text, matchCase: matchCase, wholeWord: wholeWord), tiles: [], snapshot: snapshot.id).total == expected)
                }
            }
        }
    }

    @Test func sameNamedSheetsKeepTheirOwnIDsAndLiteralUnicode() throws {
        let paths = ["/one/A.SchDoc", "/two/A.SchDoc"]
        let texts = ["café", "cafe\u{301}"]
        let sheets = texts.map { text in
            var sheet = Schematic(), node = SchematicNode.altiumDefault(.label)
            node.content = .text(text); node.properties["TEXT"] = text
            sheet.drawingOrder = [sheet.nodes.append(node)]
            return sheet
        }
        let compiled = CompiledProject(sheets: sheets.map { ("A.SchDoc", SheetConnectivity($0)) }, options: .init())
        let snapshot = CompiledSnapshot(id: .make(), sheets: zip(paths, sheets).map { .init(path: $0.0, document: $0.1.document, version: .init(0)) },
                                        pcb: nil, project: "fixture", harnesses: [], variant: nil, compiled: compiled)
        let index = try ProbeSearch.Index(snapshot: snapshot, sheets: Dictionary(uniqueKeysWithValues: zip(paths, sheets)), board: nil)
        let tiles = compiled.instances.indices.map { NetProbe.Tile(kind: .sheet, id: "sheet:\($0)", title: "A", members: 0, bounds: .empty, instance: $0) }
        #expect(index.entries.map(\.object) == sheets.map { .schematic($0.drawingOrder[0]) })
        for text in texts + ["CAFÉ", "CAFE\u{301}"] {
            for matchCase in [false, true] {
                var options = ProjectFindOptions(text: text); options.matchCase = matchCase
                let result = try index.matches(.init(text: text, matchCase: matchCase), tiles: tiles, snapshot: snapshot.id)
                #expect(result.tiles.map(\.count) == texts.map { options.ranges(in: $0).isEmpty ? 0 : 1 })
            }
        }
    }

    @Test func cancelledBuildRefusesPartialIndex() async throws {
        let (snapshot, docs, board) = try fixture()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try ProbeSearch.Index(snapshot: snapshot, sheets: docs, board: board)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func boundsContainRenderedChannelVariantAndProjectText() async throws {
        let folder = Corpus.package.appending(path: ".build/probe-search-tests/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try schematicFixture(["|RECORD=31", "|RECORD=15|UNIQUEID=REPEATSS",
            "|RECORD=32|OWNERINDEX=1|TEXT=Repeat(M, 1, 2)", "|RECORD=33|OWNERINDEX=1|TEXT=M.SchDoc"])
            .write(to: folder.appending(path: "Top.SchDoc"))
        let file = folder.appending(path: "M.SchDoc"), url = folder.appending(path: "P.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1|LOCATION.X=100|LOCATION.Y=100",
            "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=base|LOCATION.X=100|LOCATION.Y=200",
            "|RECORD=4|TEXT==Caption+' '+DocumentName+' '+ProjectName|LOCATION.X=100|LOCATION.Y=300"])
            .write(to: file)
        let comments = [String(repeating: "Long variant comment ", count: 10).trimmingCharacters(in: .whitespaces), "Short"]
        let caption = String(repeating: "Project caption ", count: 5).trimmingCharacters(in: .whitespaces)
        try Data(("[Design]\nHierarchyMode=2\nChannelDesignatorFormatString=$ChannelIndex$Component\n"
            + "[Document1]\nDocumentPath=Top.SchDoc\n[Document2]\nDocumentPath=M.SchDoc\n"
            + "[Parameter1]\nName=Caption\nValue=\(caption)\n[ProjectVariant1]\nDescription=Lite\nVariationCount=0\nParamVariationCount=2\n"
            + "ParamVariation1=ParameterName=Comment|VariantValue=\(comments[0])\nParamDesignator1=1R1\n"
            + "ParamVariation2=ParameterName=Comment|VariantValue=\(comments[1])\nParamDesignator2=2R1\n").utf8).write(to: url)
        let project = try await ProjectSession.open(url, store: DocumentStore())
        do {
            for variant in [nil, "Lite"] as [String?] {
                let snapshot = try await project.snapshot(variant: variant), compiled = snapshot.compiled
                let index = try await project.probeSearchIndex(for: snapshot)
                let instances = compiled.instances.indices.filter { compiled.instances[$0].sheet == "M.SchDoc" }
                try #require(instances.count == 2)
                let tiles = instances.map { NetProbe.Tile(kind: .sheet, id: "sheet:\($0)", title: "M", members: 0,
                    bounds: .empty, instance: $0, copy: compiled.instances[$0].path) }
                var commentBounds: [BoundingBox] = []
                for (copy, i) in instances.enumerated() {
                    let scene = try await project.sheetScene(at: file.path, variant: variant, copy: compiled.instances[i].path).scene
                    for (raw, displayed) in [("R1", "\(copy + 1)R1"), ("base", variant == nil ? "base" : comments[copy]),
                                             ("=Caption", "\(caption) M.SchDoc P.PrjPcb")] {
                        let object = try #require(scene.objects.first { if case let .text(text) = $0.geometry { text.text == displayed } else { false } })
                        let result = try index.matches(.init(text: raw), tiles: tiles, snapshot: snapshot.id)
                        let match = try #require(result.tiles[copy].matches.first { $0.object == object.identity })
                        guard case let .text(text) = object.geometry else { continue }
                        for point in text.outlinePolygons(offset: text.anchorOffset(text.coreTextLine(pixelHeight: text.height))).flatMap({ $0 }).flatMap({ $0 }) {
                            #expect(Double(match.bounds.minX) <= point.x && Double(match.bounds.maxX) >= point.x
                                    && Double(match.bounds.minY) <= point.y && Double(match.bounds.maxY) >= point.y)
                        }
                        if raw == "base" { commentBounds.append(match.bounds) }
                    }
                }
                if variant != nil { #expect(commentBounds[0].maxX > commentBounds[1].maxX * 2) }
            }
            await project.close()
        } catch { await project.close(); throw error }
    }

    @Test func openRexProbeSearchTiming() async throws {
        let file = Corpus.refs.appending(path: "imx6rex_openrex_v1i1/source/OpenRex_V1I1.PrjPcb")
        guard FileManager.default.fileExists(atPath: file.path) else { try Test.cancel("Optional OpenRex V1I1 absent under SWIFTIUM_REFS") }
        let project = try await ProjectSession.open(file)
        do {
            let snapshot = try await project.snapshot()
            let start = ContinuousClock.now
            let index = try await project.probeSearchIndex(for: snapshot)
            let build = CompiledProject.ms(since: start)
            let probe = snapshot.compiled.probe(net: "GND")
            let queryStart = ContinuousClock.now
            let result = try index.matches(.init(text: "GND"), tiles: probe?.tiles ?? [], snapshot: snapshot.id)
            print(String(format: "OpenRex ProbeSearch: build %.2f ms, query %.2f ms, %d entries, %d matches", build, CompiledProject.ms(since: queryStart), index.entries.count, result.total))
            #expect(result.total > 0)
            await project.close()
        } catch { await project.close(); throw error }
    }
}
