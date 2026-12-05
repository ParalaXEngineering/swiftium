import Foundation
import Testing
import SwiftiumModel
@testable import SwiftiumDerived

struct StrokeFontTests {
    @Test func glyphLookupLayoutAndFallback() throws {
        // All three fonts load; Default `A` is Hershey Roman Simplex: 16/21 height wide, from the baseline to the cap height.
        for font in UInt16(1)...3 { #expect(StrokeFont.isKnown(font) && !StrokeFont.glyph(65, font: font).glyph.isEmpty) }
        #expect(!StrokeFont.isKnown(0) && !StrokeFont.isKnown(nil))
        let a = StrokeFont.glyph(65, font: 1), aYs = a.glyph.joined().map(\.y)
        #expect(!a.substituted && abs(a.width - 16.0 / 21) < 1e-3 && abs((aYs.min() ?? 1) - 0) < 1e-6 && abs((aYs.max() ?? 0) - 1) < 1e-6)
        // The Latin-1 signs Hershey has are drawn; codes without a glyph draw the `?` glyph; unknown font IDs draw Default.
        for code: UInt32 in [0xB0, 0xB1, 0xB5, 0xE9, 0xC7, 0xD8] { #expect(!StrokeFont.glyph(code, font: 3).substituted) }
        let missing = StrokeFont.glyph(0x4E2D, font: 1), question = StrokeFont.glyph(0x3F, font: 1)
        #expect(missing.substituted && missing.glyph == question.glyph && StrokeFont.glyph(0xDF, font: 1).substituted && !StrokeFont.glyph(0xE9, font: 1).substituted)
        #expect(StrokeFont.glyph(65, font: 7).glyph == a.glyph)

        // Native Default advances: ordinary glyphs 0.9997 height, narrow `1` and `.` 5/6 of it; the ink ends at the last glyph's extent.
        var text = SceneText(anchor: .init(x: 0, y: 0), height: 6000, strokeWidth: 600, rotation: 0, mirrored: false, kind: 0, font: "", text: "R1.")
        text.strokeFont = 1
        let layout = text.strokeLayout()
        #expect(abs(layout.advance - 6000 * 0.9997 * 16 / 6) < 1)
        #expect(abs(layout.inkRight - 6000 * (0.9997 * 11 / 6 + 2.0 / 21)) < 1)
        #expect(!layout.substituted)

        // The scene plots it as round-pen tracks of the stroke width, rotated with the text, and flags substitutions.
        var board = Board()
        _ = board.texts.append(PcbText(header: .init(layer: PcbLayer(0x01030006)), x: 100_000, y: 0, height: 6000, strokeWidth: 600,
                                       rotation: 90, mirrored: false, kind: 0, font: "", text: "R1.", strokeFont: 1))
        _ = board.texts.append(PcbText(header: .init(layer: PcbLayer(0x01030006)), x: 0, y: 0, height: 6000, strokeWidth: 600,
                                       rotation: 0, mirrored: false, kind: 0, font: "", text: "中", strokeFont: 9))
        let scene = PCBScene(board)
        let tracks = scene.objects.filter { $0.identity.pcb == .init(.texts, 0) }.compactMap { object -> (ScenePoint, ScenePoint, Double)? in
            if case let .track(p, q, w) = object.geometry { return (p, q, w) }; return nil
        }
        #expect(!tracks.isEmpty && tracks.count == scene.objects.filter { $0.identity.pcb == .init(.texts, 0) }.count)
        #expect(tracks.allSatisfy { $0.2 == 600 })
        let ys = tracks.flatMap { [$0.0.y, $0.1.y] }, xs = tracks.flatMap { [$0.0.x, $0.1.x] }
        #expect(abs((ys.max() ?? 0) - layout.inkRight) < 2 && abs(ys.min() ?? 1) < 1e-6)
        #expect(abs((xs.min() ?? 0) - (100_000 - 6000)) < 2)
        let messages = scene.issues.filter { $0.object == .pcb(.init(.texts, 1)) }.map(\.message)
        #expect(messages.contains { $0.hasPrefix("Font substitution:") && $0.contains("unknown stroke font ID 9") })
        #expect(messages.contains { $0.hasPrefix("Font substitution:") && $0.contains("drawn as ?") })
        #expect(StrokeFont.isLoaded)
    }

    @Test func advancesMatchTheNativeStrokeCaptureBoard() {
        // Altium 26.1.1 Gerbers of the STROKE board, in text heights; unknown font IDs advance like Default.
        let native: [(UInt16?, Character, Double)] = [
            (1, "!", 0.3332), (1, "R", 0.9997), (1, "\"", 1.3329), (1, "|", 0.4999), (1, "\u{BF}", 0), (nil, "!", 0.3332),
            (2, "!", 0.31422), (2, "W", 1.15214), (2, " ", 0.78555), (3, "!", 0.29992), (3, "m", 1.45681), (3, " ", 0.89980),
        ]
        for (font, char, advance) in native {
            #expect(abs(StrokeFont.advance(char.unicodeScalars.first!.value, font: font) - advance) < 0.0005, "\(String(describing: font)) \(char)")
        }
    }

    @Test func everyStrokeHasLength() {
        // Zero-length strokes would plot as flashes; the generator drops them.
        for font in UInt16(1)...3 {
            for code in UInt32(32)...255 { #expect(StrokeFont.glyph(code, font: font).glyph.allSatisfy { Set($0).count > 1 }, "\(font) \(code)") }
        }
    }

    @Test func unframedInvertedStrokeTextPlotsOrdinaryStrokes() {
        // (Altium 26.1.1 GBO): a mirrored Default bottom-overlay text with a fixed inverted rectangle plots plain strokes.
        var board = Board()
        _ = board.texts.append(PcbText(header: .init(layer: PcbLayer(0x01030007)), x: 0, y: 0, height: 600_000, strokeWidth: 60_000,
                                       rotation: 0, mirrored: true, kind: 0, font: "", text: "AMQ MIRINV",
                                       inverted: .init(margin: 200_000, width: 5_600_000, height: 1_000_000), strokeFont: 1))
        let scene = PCBScene(board)
        #expect(scene.textKnockouts.isEmpty)
        #expect(!scene.objects.isEmpty && scene.objects.allSatisfy { if case .track = $0.geometry { true } else { false } })
    }

    @Test func centredOverflowRowAcceptsOnlyTheEvidencedFFASTCase() {
        // FFAST 16: one Default row at 0 degrees, centre-justified, wider than its frame.
        var row = SceneText(anchor: .init(x: 0, y: 0), height: 0.8 / 0.00000254, strokeWidth: 0.2 / 0.00000254, rotation: 0, mirrored: false,
                            kind: 0, font: "", text: "Isolator-rev.'.PCB_Revision'")
        row.strokeFont = 1
        func exact(_ text: SceneText) -> Bool { text.framedLines(width: 11.06322654 / 0.00000254, height: 1.19974106 / 0.00000254, justification: 5, margin: -0.2999994 / 0.00000254, strokeFont: text.strokeFont).exact }
        #expect(exact(row))
        var serif = row; serif.strokeFont = 3; #expect(!exact(serif))
        var rotated = row; rotated.rotation = 90; #expect(!exact(rotated))
        var mirrored = row; mirrored.mirrored = true; #expect(!exact(mirrored))
        var unmeasured = row; unmeasured.text = "Isolator-rev.Q.PCB_Revision%"; #expect(!exact(unmeasured))
    }
}

/// Whether the scene plots `expected` for one of the board's texts: a TrueType line with that string, or stroke text whose
/// round-pen tracks are exactly `expected` laid out at the text's anchor (unframed).
func plotsText(_ scene: PCBScene, _ board: Board, _ expected: String) -> Bool {
    if scene.objects.contains(where: { if case let .text(line) = $0.geometry { line.text == expected } else { false } }) { return true }
    return (0..<board.texts.slotCount).contains { s in
        guard board.texts.isLive(s) else { return false }
        let r = board.texts.columns.row(at: s, document: board.document)
        guard r.kind == 0 else { return false }
        var text = SceneText(anchor: .init(x: Double(r.x), y: Double(r.y)), height: Double(r.height), strokeWidth: Double(r.strokeWidth),
                             rotation: r.rotation, mirrored: r.mirrored, kind: 0, font: "", text: expected)
        text.strokeFont = r.strokeFont ?? 0
        let want = text.strokePolylines().flatMap { line in line.count == 1 ? [(line[0], line[0])] : Array(zip(line, line.dropFirst())) }
        let got = scene.objects.compactMap { object -> (ScenePoint, ScenePoint)? in
            guard object.identity.pcb == PrimitiveRef(.texts, UInt32(s)), case let .track(a, b, _) = object.geometry else { return nil }
            return (a, b)
        }
        func same(_ p: ScenePoint, _ q: ScenePoint) -> Bool { abs(p.x - q.x) < 1e-3 && abs(p.y - q.y) < 1e-3 }
        return !want.isEmpty && want.count == got.count && zip(want, got).allSatisfy { same($0.0, $1.0) && same($0.1, $1.1) }
    }
}
