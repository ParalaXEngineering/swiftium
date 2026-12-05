import Foundation

/// The PCB stroke fonts (text @25: 1 Default, 2 Sans Serif, 3 Serif): centreline polylines per character code (ASCII
/// 32...126 and a few Latin-1 signs), in text-height units from the glyph's baseline origin, cap height 1. The glyphs are
/// the Hershey fonts in the resource `StrokeFonts.json`, written by `tools/gen_stroke_fonts.py` (provenance in
/// Swiftium/Resources/ThirdPartyNotices.txt); the advances below are Altium's, so layout matches Altium's.
enum StrokeFont {
    typealias Glyph = [[ScenePoint]]
    static let names = [1: "STROKE_FONT_DEFAULT", 2: "STROKE_FONT_SANS_SERIF", 3: "STROKE_FONT_SERIF"]
    /// Code drawn for characters without a glyph.
    static let fallback: UInt32 = 0x3F

    /// A glyph and its ink width: the largest x of its points (0 without points), in text heights.
    typealias Entry = (glyph: Glyph, width: Double)
    /// Glyphs by font ID 1...3, each indexed by character code (nil without a glyph). A static let loads once, lazily and thread-safely.
    /// The generator drops zero-length strokes, so every stroke plots.
    private static let tables: [Int: [Entry?]] = {
        guard let url = Bundle.module.url(forResource: "StrokeFonts", withExtension: "json"), let data = try? Data(contentsOf: url),
              let json = try? JSONDecoder().decode([String: [String: [[[Double]]]]].self, from: data) else { return [:] }
        return names.compactMapValues { name in
            json[name].map { font in
                (0..<256).map { code in
                    font[String(code)].map { lines in
                        let glyph = lines.map { $0.map { ScenePoint(x: $0[0], y: $0[1]) } }
                        return (glyph, glyph.joined().map(\.x).max() ?? 0)
                    }
                }
            }
        }
    }()

    /// Whether all three glyph tables loaded; without them stroke text must not be drawn or exported.
    static var isLoaded: Bool { tables.count == names.count }

    /// Whether `font` is one of the three known stroke fonts with its glyph table loaded.
    static func isKnown(_ font: UInt16?) -> Bool { font.map { tables[Int($0)] != nil } ?? false }

    /// The glyph of `code` in `font` and its width; unknown fonts use Default, codes without a glyph the `?` glyph.
    static func glyph(_ code: UInt32, font: UInt16?) -> (glyph: Glyph, width: Double, substituted: Bool) {
        let table = font.flatMap { tables[Int($0)] } ?? tables[1] ?? []
        if code < 256, Int(code) < table.count, let entry = table[Int(code)] { return (entry.glyph, entry.width, false) }
        let entry = Int(fallback) < table.count ? table[Int(fallback)] : nil
        return (entry?.glyph ?? [], entry?.width ?? 0, true)
    }

    /// Pen advance after `code` (32...255) in text heights; each glyph's ink starts at the pen. Per-glyph whole units measured from
    /// Altium 26.1.1 Gerbers of a board holding every glyph of the three fonts:
    /// Default and unknown IDs 0.9997/6 height, Sans Serif 0.05237, Serif 0.042847.
    static func advance(_ code: UInt32, font: UInt16?) -> Double {
        let (unit, units) = font == 2 ? (0.05237, sansSerifUnits) : font == 3 ? (0.042847, serifUnits) : (0.9997 / 6, defaultUnits)
        return (32...255).contains(code) ? Double(units[Int(code) - 32]) * unit : 0
    }

    /// Default characters natively qualified in framed overflow wrapping (FLIME/FOAK/FURU/FAZURE/FEDP/FCW308); layout refuses others.
    static let defaultMeasured = "()1.:Iflit# ,-+/0123456789ABCDEFGHJKLMNOPRSTUVWXY_abcdeghjkmnoprsuvwxyz"

    /// Native advance units by code - 32 (rows of 32 codes). The composed Latin-1 letters (tools/gen_stroke_fonts.py) take their base letter's advance.
    private static let defaultUnits: [UInt8] = [
        6, 2, 8, 6, 6, 7, 6, 4, 5, 5, 6, 6, 6, 6, 5, 6, 6, 5, 6, 6, 6, 6, 6, 6, 6, 6, 5, 5, 6, 6, 5, 6,
        6, 6, 6, 6, 6, 6, 6, 6, 6, 5, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 5, 6, 5, 6, 6,
        6, 6, 6, 6, 6, 6, 5, 6, 6, 5, 6, 6, 5, 6, 6, 6, 6, 6, 6, 6, 5, 6, 6, 6, 6, 6, 6, 6, 3, 6, 6, 6,
        6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 5, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 7, 6, 6,
        6, 4, 6, 6, 6, 6, 6, 6, 6, 6, 6, 7, 7, 2, 6, 6, 9, 8, 9, 1, 4, 4, 6, 6, 4, 6, 6, 6, 6, 6, 4, 0,
        6, 6, 6, 6, 6, 6, 2, 6, 6, 6, 6, 6, 5, 5, 5, 5, 4, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 4, 4,
        6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 5, 5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6,
    ]
    private static let sansSerifUnits: [UInt8] = [
        15, 6, 12, 18, 17, 21, 22, 6, 10, 11, 13, 22, 6, 22, 6, 14, 17, 14, 17, 17, 17, 17, 16, 17, 17, 17, 6, 6, 20, 22, 20, 15,
        24, 19, 17, 19, 17, 15, 14, 18, 18, 4, 14, 17, 13, 20, 18, 19, 17, 19, 17, 17, 15, 18, 17, 22, 17, 17, 17, 7, 14, 8, 19, 17,
        6, 16, 15, 15, 16, 15, 10, 16, 15, 7, 9, 13, 4, 26, 15, 16, 15, 16, 9, 14, 10, 15, 14, 19, 14, 15, 14, 10, 4, 9, 14, 16,
        15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 7, 15, 17, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 19, 15, 15,
        16, 7, 16, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15,
        19, 19, 19, 19, 19, 19, 15, 19, 15, 15, 15, 15, 4, 4, 4, 4, 15, 18, 19, 19, 19, 19, 19, 15, 19, 18, 18, 18, 18, 17, 15, 15,
        16, 16, 16, 16, 16, 16, 15, 15, 15, 15, 15, 15, 7, 7, 7, 7, 15, 15, 16, 16, 16, 16, 16, 15, 16, 15, 15, 15, 15, 15, 15, 15,
    ]
    private static let serifUnits: [UInt8] = [
        21, 7, 14, 20, 19, 23, 24, 7, 12, 12, 15, 23, 7, 23, 7, 25, 19, 14, 19, 19, 21, 19, 19, 19, 19, 19, 7, 7, 21, 23, 21, 17,
        26, 23, 22, 20, 22, 21, 21, 23, 25, 12, 16, 24, 20, 26, 24, 21, 22, 21, 23, 19, 20, 25, 23, 27, 23, 24, 19, 12, 27, 12, 21, 23,
        7, 20, 21, 18, 21, 18, 14, 19, 23, 12, 11, 22, 12, 34, 23, 19, 21, 21, 18, 16, 16, 23, 21, 27, 21, 21, 17, 10, 5, 17, 17, 17,
        17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17,
        17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17,
        23, 23, 23, 23, 23, 23, 17, 20, 21, 21, 21, 21, 12, 12, 12, 12, 17, 24, 21, 21, 21, 21, 21, 17, 21, 25, 25, 25, 25, 24, 17, 17,
        20, 20, 20, 20, 20, 20, 17, 18, 18, 18, 18, 18, 12, 12, 12, 12, 17, 23, 19, 19, 19, 19, 19, 22, 19, 23, 23, 23, 23, 21, 17, 21,
    ]
}

extension SceneText {
    /// Stroke text laid out in text-local ticks from the anchor (before rotation and mirroring): centreline polylines, the pen
    /// position after the last glyph, the last glyph's right extent, and whether any character used the fallback glyph.
    func strokeLayout() -> (polylines: [[ScenePoint]], advance: Double, inkRight: Double, substituted: Bool) {
        var polylines: [[ScenePoint]] = [], x = 0.0, right = 0.0, substituted = false
        // Line breaks only separate framed rows (`framedLines`); elsewhere they plot nothing.
        for scalar in text.unicodeScalars where scalar != "\r" && scalar != "\n" {
            let (glyph, width, missing) = StrokeFont.glyph(scalar.value, font: strokeFont)
            substituted = substituted || missing
            for line in glyph { polylines.append(line.map { ScenePoint(x: x + $0.x * height, y: $0.y * height) }) }
            right = x + width * height
            x += StrokeFont.advance(missing ? StrokeFont.fallback : scalar.value, font: strokeFont) * height
        }
        return (polylines, x, right, substituted)
    }

    /// `strokeLayout().substituted` without laying out: whether a character (line breaks aside) has no glyph.
    func strokeSubstituted() -> Bool {
        text.unicodeScalars.contains { $0 != "\r" && $0 != "\n" && StrokeFont.glyph($0.value, font: strokeFont).substituted }
    }

    /// Stroke centrelines in world ticks: rotated about and moved to the anchor, mirrored first when the text is mirrored.
    func strokePolylines() -> [[ScenePoint]] {
        let a = rotation * .pi / 180, mirror = mirrored ? -1.0 : 1.0, c = cos(a), s = sin(a)
        return strokeLayout().polylines.map { line in
            line.map { p in
                let x = p.x * mirror
                return ScenePoint(x: anchor.x + x * c - p.y * s, y: anchor.y + x * s + p.y * c)
            }
        }
    }

    /// Text-local centreline bounds widened by half the pen: the plotted stroke ink.
    func strokeInkBox() -> SceneBounds {
        var box = SceneBounds.empty
        for p in strokeLayout().polylines.joined() { box.include(p) }
        guard !box.isEmpty else { return .init(minX: 0, minY: 0, maxX: 0, maxY: 0) }
        let r = strokeWidth / 2
        return .init(minX: box.minX - r, minY: box.minY - r, maxX: box.maxX + r, maxY: box.maxY + r)
    }

    /// The plotted stroke ink as `[outer] + holes` polygons in world ticks (round-capped pen segments, unioned).
    func strokeInkPolygons() -> [[[ScenePoint]]]? {
        let rings = strokePolylines().flatMap { line in
            line.count == 1 ? [PCB3DStackBuilder.trackRing(line[0], line[0], strokeWidth)]
                            : zip(line, line.dropFirst()).map { PCB3DStackBuilder.trackRing($0, $1, strokeWidth) }
        }
        return rings.isEmpty ? [] : PolygonBoolean.run(.union, rings.map { PolygonBoolean.wound([$0])[0] })
    }
}
