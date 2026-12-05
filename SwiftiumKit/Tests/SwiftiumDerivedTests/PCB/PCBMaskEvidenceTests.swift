import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumDerived

extension PCBMaskTests {
    @Test func straightMaskTwinsAllowRepeatedClosingVerticesButCheckEveryEdge() {
        for reversed in [false, true] {
            for damaged in [false, true] {
                var board = Board()
                let header = PrimitiveHeader(layer: PcbLayer(0x0100FFFF))
                let corners: [ShapeVertex] = [.init(x: 0, y: 0), .init(x: 1000, y: 0), .init(x: 1000, y: 600), .init(x: 0, y: 600)]
                var ring = corners.map { ContourPoint(x: FractionalCoord($0.x), y: FractionalCoord($0.y)) }
                if reversed { ring.reverse() }
                ring.append(ring[0])
                let contours = board.contours.append(outline: ring)
                _ = board.regions.append(.init(header: header, kind: 0, contours: contours))
                var twin = corners + [corners[0], corners[0]]
                if damaged { twin[2].x += 3 }
                let outline = board.shapeOutlines.append(twin)
                _ = board.shapeBasedRegions.append(.init(header: header, kind: 0, outline: outline, holes: 0..<0))
                board.primitiveMasks = ["Region": [0: .init(solder: .manual(0))]]
                #expect(PCBSceneBuilder.maskRegionPairMatches(board, slot: 0) == !damaged)
                let scene = PCBScene(board)
                // A damaged twin is not the source: the opening follows the Regions6 contour.
                #expect(scene.objects.contains { $0.layer.rawValue == 0x0103000B })
                #expect(!scene.issues.contains { $0.message.contains("opening") })
            }
        }
    }
}

extension GerberTests {
    @Test func tiTablelessPasteEvidenceKeepsExplicitArtwork() async throws {
        let url = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Optional TI native-output copy absent") }
        let document = try await PcbDocument(contentsOf: url)
        let board = document.board
        let ids = board.pads.ids.filter { board.pads[$0]?.mask?.customActive(paste: true) == true }
        #expect(ids.count == 239)
        #expect(ids.filter { board.pads[$0]?.header.layer.rawValue == 0x01000001 }.count == 116)
        #expect(board.customMaskShapes.isEmpty)
        let slots = Set(ids.map(\.slot))
        let scene = PCBScene(board, artwork: true)
        #expect(!scene.issues.contains { $0.message.contains("Custom paste sentinel") })
        let paste = scene.objects.filter { [0x01030008, 0x01030009].contains($0.layer.rawValue) }
        #expect(!paste.contains { $0.identity.kind == .pads && slots.contains($0.identity.pcb?.slot ?? .max) })
        for (slot, layer) in [(UInt32(29), UInt32(0x01030008)), (66, 0x01030009)] {
            #expect(paste.contains { $0.identity.kind == .fills && $0.identity.pcb?.slot == slot && $0.layer.rawValue == layer })
        }
        _ = try PCBFabrication(board: board, outline: document.preview3DParameters().outline, origin: .init(x: 0, y: 0), name: "TI")
    }

    @Test func nativeFrameNamesCannotQualifyRelabelledFontBytes() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        for (name, bold, value, justification) in [("Myriad Pro", true, "2023-05-31", 2), ("Myriad Pro", true, "PCB-10027", 2), ("Bunny", false, "b", 3)] {
            var line = SceneText(anchor: .init(x: 0, y: 0), height: 100_000, strokeWidth: 0, rotation: 0,
                mirrored: false, kind: 1, font: name, text: value, bold: bold, cellHeight: true)
            line.embeddedFont = .init(face: name, family: name, style: bold ? "Bold" : "Regular", bold: bold, italic: false, data: data)
            let result = line.framedLines(width: 1_000_000, height: 1_000_000, justification: justification)
            #expect(!result.exact)
            #expect(result.refusal?.contains("known SHA-256") == true)
        }
    }

    @Test func emptyResolvedOrdinaryFrameHasNoLayoutOrFontRefusal() throws {
        for value in ["", ".project_title", "=project_title+revision"] {
            var board = Board()
            _ = board.texts.append(.init(header: .init(layer: PcbLayer(0x01030007)), x: 0, y: 0,
                height: 100_000, strokeWidth: 0, rotation: 360, mirrored: true, kind: 1,
                font: "Missing embedded face", text: value,
                frame: .init(width: 500_000, height: 100_000, justification: 5)))
            let context = PCBTextContext(parameters: ["project_title": "", "revision": ""])
            let scene = PCBScene(board, text: context)
            #expect(!scene.objects.contains { $0.identity.kind == .texts })
            #expect(!scene.issues.contains { $0.object?.kind == .texts })
            _ = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Empty", text: context)
        }
    }

    @Test func missingSpecialStringsCannotDisappearAsKnownEmptyValues() throws {
        for source in [".project_title", "=project_title+revision", "Title\r\n.project_title", ".Alias", ".Loop", ".project_title  .revision", "=project_title+"] {
            var board = Board()
            _ = board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006)), x: 0, y: 0,
                height: 100_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1,
                font: "Arial", text: source))
            let context = PCBTextContext(parameters: ["revision": "", "Alias": ".project_title", "Loop": ".Loop"])
            let scene = PCBScene(board, text: context)
            #expect(scene.objects.contains { if case .text(let line) = $0.geometry { line.text == source.replacingOccurrences(of: "\r\n", with: "\n") } else { false } })
            if source == ".Loop" || source.hasSuffix("+") {
                #expect(scene.issues.contains { $0.message.contains("PcbText(0): malformed expression or cycle") })
                let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Missing", text: context)
                #expect(output.warnings.contains { $0.hasPrefix("Special string unresolved: PcbText(0): malformed expression or cycle") })
            } else {
                let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Missing", text: context)
                #expect(output.warnings.contains { $0.hasPrefix("Special string unresolved: PcbText(0)") })
            }
        }
        for source in [".project_title", "=project_title+revision", ".Alias"] {
            var board = Board()
            let id = board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006)), x: 0, y: 0,
                height: 100_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: source,
                frame: .init(width: 8_000_000, height: 1_000_000, justification: 3)))
            var files: [[Data]] = []
            for value in ["", "Native project title"] {
                let context = PCBTextContext(parameters: ["project_title": value, "revision": "", "Alias": ".project_title"])
                #expect(context.resolver.resolve(board.texts[id]!, in: board, requireKnownParameters: true) == value)
                let scene = PCBScene(board, text: context)
                let lines = scene.objects.compactMap { if case .text(let line) = $0.geometry { line.text } else { nil } }
                #expect(lines == (value.isEmpty ? [] : [value]))
                #expect(!scene.issues.contains { $0.object?.kind == .texts })
                files.append(try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Resolved", text: context).files.map(\.data))
            }
            #expect(files[0] != files[1])
        }
    }

    @Test func nativeBunnyAndMyriadFramesExportWithoutWarning() async throws {
        // Optional private corpus file R4 (FBUNNY): cancels with a reason when absent.
        let url = try Corpus.file(.r4)
        let source = try await PcbDocument(contentsOf: url)
        for slot in [0, 1, 4] {
            var board = Board()
            board.embeddedFonts = source.board.embeddedFonts
            let row = source.board.texts.columns.row(at: slot, document: source.board.document)
            let id = board.texts.append(row)
            let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Native")
            #expect(!output.warnings.contains { $0.hasPrefix("Embedded font rendering:") }) // an Altium difference, not a design warning
            if slot == 4 { continue }
            var line = SceneText(anchor: .init(x: 0, y: 0), height: Double(row.height), strokeWidth: 0,
                rotation: row.rotation, mirrored: row.mirrored, kind: 1, font: row.font, text: row.text,
                bold: row.bold, cellHeight: true)
            line.kerning = false
            line.embeddedFont = try #require(board.embeddedFonts.first { $0.matches(row.font) && $0.bold == row.bold })
            var narrowed = row
            narrowed.frame!.width = Int64(ceil(line.inkBox().width)) + 2 * narrowed.frame!.margin
            try board.texts.update(id, to: narrowed)
            #expect(!PCBScene(board).issues.contains { $0.message.contains("framed text") })
            #expect(try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Overflow").warnings.isEmpty)
            var widened = row
            widened.frame!.width *= 2
            try board.texts.update(id, to: widened)
            #expect(!PCBScene(board).issues.contains { $0.message.contains("framed text") })
            #expect(try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Unmeasured").warnings.isEmpty)
        }
    }

    @Test func nativeFOAKWStillExports() async throws {
        let url = try Corpus.file(.r3)
        let source = try await PcbDocument(contentsOf: url)
        var board = Board()
        board.embeddedFonts = source.board.embeddedFonts
        _ = board.texts.append(source.board.texts.columns.row(at: 612, document: source.board.document))
        let output = try PCBFabrication(board: board, outline: Self.outline, origin: .init(x: 0, y: 0), name: "Native")
        #expect(output.files.contains { $0.name == "Native-TopLegend.gbr" })
    }
}
