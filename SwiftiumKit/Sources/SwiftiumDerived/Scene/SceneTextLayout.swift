import CoreText
import CryptoKit
import Foundation
import SwiftiumModel
import Synchronization

// CGPath is immutable; never share its mutable builder across threads.
private final class TextHitPath: @unchecked Sendable {
    let path: CGPath
    init(_ path: CGPath) { self.path = path }
}
private let textHitBounds = Mutex(ByteLRU<SceneText, SceneBounds>(limit: 1 << 20))
private let textHitEmpty = Mutex(ByteLRU<SceneText, Bool>(limit: 1 << 20))
private let textHitPaths = Mutex(ByteLRU<SceneText, TextHitPath>(limit: 8 << 20))

// CGFont is immutable and holds only document-local data; no Core Text registration.
internal enum EmbeddedFrameFace {
    case arial, arialBold, dejavuBold, mooretronics, myriadBold, bunny, bunnyArialBold

    init?(sha256: String) {
        // Exact face bytes of the native frame; saved names cannot qualify a face.
        switch sha256 {
        case "525979822591a3447cfc49d943d6f7683508e25543407871c0ed8fed05fd2bd9", // installed Arial control
             "c9b76220a5be42ead4733611e417cd65c5fd8aeaa33eb56576ac378a37d130a1", // FOAK
             "baa251526d6862712a58e613ef451d8a2b60482142ec6aab1d47fb8e23e21a7c": self = .arial // FURU text 10, native GTO window 0%
        case "d72db21f9242aedd6b917d8549ad5921766b24d5f8d0becfda2ff4c620b3c2e0", // installed Arial Bold control
             "766f06ac8761f82f25d032a220e89438f6064591af9915061f20b949efdedf69": self = .arialBold // FOAK
        case "80c72aa53a047544b16b5edc6e25e08c42e136c55802435a712bc6af638d9eed": self = .dejavuBold // FCW308
        case "32831d4abf9b7436458aca6e7258d8804ed6a1f32f438eaa00d77b147f33266e": self = .mooretronics // FOAK
        case "ede2a5dcff2822ef16620cfcee512927bcd91891d00a163996c7a518e8ee1160": self = .myriadBold // FBUNNY
        case "235cf527d4caa4f4c2565539fe1c7a0a6702b4e37bab49228afbfcfccf5463b7": self = .bunny // FBUNNY
        case "3680a1bbffab914f36b27d5fd97b193de5bccfab882c41b41b5f8f99457b4820": self = .bunnyArialBold // FBUNNY Delta only
        default: return nil
        }
    }
}
private final class EmbeddedGraphicsFont: @unchecked Sendable {
    let font: CGFont
    let frameFace: EmbeddedFrameFace?
    init(_ font: CGFont, data: Data) {
        self.font = font
        frameFace = EmbeddedFrameFace(sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }
}
private let embeddedGraphicsFonts = Mutex(ByteLRU<PCBEmbeddedFont, EmbeddedGraphicsFont>(limit: 16 << 20))

private func graphicsFont(_ face: PCBEmbeddedFont) -> EmbeddedGraphicsFont? {
    if let cached = embeddedGraphicsFonts.withLock({ $0[face] }) { return cached }
    guard let provider = CGDataProvider(data: face.data as CFData), let font = CGFont(provider) else { return nil }
    let decoded = EmbeddedGraphicsFont(font, data: face.data)
    _ = embeddedGraphicsFonts.withLock { $0.insert(decoded, for: face, bytes: face.data.count) }
    return decoded
}

private func windowsCell(_ font: CTFont) -> Double? {
    guard let data = CTFontCopyTable(font, CTFontTableTag(0x4f532f32), []) as Data?, data.count >= 78 else { return nil }
    let units = CTFontGetUnitsPerEm(font)
    let total = data.withUnsafeBytes { raw in
        Int(raw.loadUnaligned(fromByteOffset: 74, as: UInt16.self).bigEndian) + Int(raw.loadUnaligned(fromByteOffset: 76, as: UInt16.self).bigEndian)
    }
    guard units > 0, total > 0 else { return nil }
    return CTFontGetSize(font) * Double(total) / Double(units)
}

/// Interactive limits surround native path creation/flattening, which cannot be interrupted within one glyph.
internal final class TextOutlineBudget {
    var glyphs, points, work: Int
    var exhausted = false
    init(glyphs: Int, points: Int, work: Int) { self.glyphs = glyphs; self.points = points; self.work = work }
    func takeGlyphs(_ count: Int) -> Bool {
        guard !Task.isCancelled, count <= glyphs else { exhausted = true; return false }
        glyphs -= count; return true
    }
    func takePoint() -> Bool {
        guard !Task.isCancelled, points > 0 else { exhausted = true; return false }
        points -= 1; return true
    }
    func grouping(points: Int, contours: Int) -> Bool {
        guard !Task.isCancelled, contours == 0 || points <= work / contours else { exhausted = true; return false }
        work -= points * contours; return true
    }
    func permits(_ path: CGPath, threshold: Double) -> Bool {
        var current = CGPoint.zero, start = CGPoint.zero
        path.applyWithBlock { element in
            guard !self.exhausted, !Task.isCancelled else { self.exhausted = true; return }
            let e = element.pointee
            var length = 0.0, previous = current
            let count: Int
            switch e.type {
            case .moveToPoint: start = e.points[0]; current = start; count = 0
            case .addLineToPoint: current = e.points[0]; count = 0
            case .addQuadCurveToPoint: count = 2
            case .addCurveToPoint: count = 3
            case .closeSubpath: current = start; count = 0
            @unknown default: self.exhausted = true; return
            }
            for i in 0..<count {
                let point = e.points[i]; length += hypot(point.x - previous.x, point.y - previous.y); previous = point
            }
            if count > 0 { current = previous }
            let cost = max(1, ceil(length / threshold) + 1)
            guard cost.isFinite, cost <= Double(self.work) else { self.exhausted = true; return }
            self.work -= Int(cost)
        }
        return !exhausted
    }
}

public extension SceneText {
    func coreTextFont(pixelHeight: Double) -> CTFont {
        // PCB stroke text is drawn from StrokeFont glyphs by the scene builder; screen-only labels without a font use Helvetica.
        let name = (justification != nil || kind == 1) && !self.font.isEmpty ? self.font : "Helvetica"
        var font = embeddedFont.flatMap(graphicsFont).map { CTFontCreateWithGraphicsFont($0.font, max(1, pixelHeight), nil, nil) }
            ?? CTFontCreateWithName(name as CFString, max(1, pixelHeight), nil)
        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.boldTrait) }
        if italic { traits.insert(.italicTrait) }
        if embeddedFont == nil, !traits.isEmpty, let styled = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits) { font = styled }
        // Schematic SIZE and PCB TrueType height are the text cell height (Altium 26.1.1 Arial ink); Core Text sizes fonts by their em.
        if justification != nil || cellHeight {
            // Altium uses OS/2 usWinAscent + usWinDescent (Myriad CFF: 1239, Core Text: 1000).
            let cell = embeddedFont != nil && cellHeight ? (windowsCell(font) ?? CTFontGetAscent(font)+CTFontGetDescent(font)) : CTFontGetAscent(font)+CTFontGetDescent(font)
            if cell > 0 { font = CTFontCreateCopyWithAttributes(font,CTFontGetSize(font)*max(1,pixelHeight)/cell,nil,nil) }
        }
        return font
    }

    func coreTextLine(pixelHeight: Double) -> CTLine {
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): coreTextFont(pixelHeight:pixelHeight),
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            NSAttributedString.Key(kCTUnderlineStyleAttributeName as String): underline ? 1 : 0]
        if !kerning { attributes[NSAttributedString.Key(kCTKernAttributeName as String)] = 0.0 }
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    /// Where Core Text draws the line's origin from the anchor for this justification (text-local, before rotation and mirroring).
    func anchorOffset(_ line: CTLine) -> CGPoint {
        guard let justification else { return .zero }
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let column = max(0, min(8, justification)) % 3, row = max(0, min(8, justification)) / 3
        return CGPoint(x: -width * Double(column) / 2, y: row == 0 ? descent : (row == 1 ? (descent - ascent) / 2 : -ascent))
    }

    /// PCB frame layout observed in Altium 26.1.1: word wrap, discard trailing newlines,
    /// justify each line's ink, and stack its bounds with a 20% cap-height gap. Stroke boxes include pen margins.
    /// `exact` requires both a fitting block and the native envelope; `refusal` explains failures.
    func framedLines(width: Double, height boxHeight: Double, justification: Int, margin: Double = 0, strokeFont: UInt16? = nil) -> (texts: [SceneText], exact: Bool, refusal: String?) {
        let width = width - 2 * margin, boxHeight = boxHeight - 2 * margin
        var base = self
        let arial = ["Arial", "Arial Bold"].contains { self.font.caseInsensitiveCompare($0) == .orderedSame }
        let frameFace = embeddedFont.flatMap(graphicsFont)?.frameFace
        let qualifiedArial = arial && (embeddedFont == nil || frameFace == .arial && !bold || frameFace == .arialBold && bold)
        if kind == 1, arial || frameFace == .myriadBold { base.kerning = false }
        let font = coreTextFont(pixelHeight: height), valid = (1...9).contains(justification)
        let j = valid ? justification - 1 : 2
        let a = rotation * .pi / 180, mirror = mirrored ? -1.0 : 1.0
        func place(_ string: String, _ x: Double, _ y: Double) -> SceneText {
            let x = (x + margin) * mirror, y = y + margin
            var line = base; line.text = string
            line.anchor = .init(x: anchor.x + x * cos(a) - y * sin(a), y: anchor.y + x * sin(a) + y * cos(a))
            return line
        }
        var source = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        while source.last?.isEmpty == true { source.removeLast() }
        let angle = rotation.truncatingRemainder(dividingBy: 360)
        let embeddedFrame = !italic && !underline && angle == 0 && !mirrored &&
            ((frameFace == .dejavuBold && self.font.caseInsensitiveCompare("DejaVu Serif Condensed") == .orderedSame && bold && justification == 5 && ["A", "B"].contains(text)) ||
             (frameFace == .mooretronics && self.font.caseInsensitiveCompare("Mooretronics") == .orderedSame && !bold && (justification == 6 && text == "W" || justification == 5 && text == "e")) ||
             (frameFace == .myriadBold && self.font.caseInsensitiveCompare("Myriad Pro") == .orderedSame && bold && justification == 2 && ["2023-05-31", "PCB-10027"].contains(text)) ||
             (frameFace == .bunnyArialBold && arial && bold && justification == 2 && text == "Δ" &&
                abs(width / self.height - 1_317_212.0 / 2_050_000) < 1e-9 &&
                abs(boxHeight / self.height - 1_429_650.0 / 2_050_000) < 1e-9 &&
                abs(margin / self.height - 100_000.0 / 2_050_000) < 1e-9) ||
             (frameFace == .bunny && self.font.caseInsensitiveCompare("Bunny") == .orderedSame && !bold && justification == 3 && text == "b"))
        // FOAK 613 deliberately overflows vertically; qualify its saved frame ratios, not arbitrary e frames.
        let mooreE = embeddedFrame && frameFace == .mooretronics && text == "e"
        let mooreEFrame = mooreE && margin == 0 &&
            abs(width / self.height - 1_666_896.0 / 2_362_205) < 1e-9 &&
            abs(boxHeight / self.height - 1_843_641.0 / 2_362_205) < 1e-9
        func result(_ lines: [SceneText], _ reason: String? = nil) -> (texts: [SceneText], exact: Bool, refusal: String?) {
            var refusal = reason
            if !valid { refusal = "has unsupported justification \(justification); native frame layout requires a 1-9 value" }
            else if kind == 1 {
                if (!qualifiedArial && !embeddedFrame) || italic || underline {
                    refusal = "uses unqualified TrueType face \(self.font) (italic=\(italic), underline=\(underline)); embedded face data must match a known SHA-256; supported frames: Arial / Arial Bold, or embedded zero-degree unmirrored DejaVu Serif Condensed Bold A/B at justification 5 / Mooretronics W at justification 6 or e at justification 5 / Myriad Pro Bold 2023-05-31 or PCB-10027 at justification 2 / Bunny b at justification 3"
                } else if text.contains("\t") {
                    refusal = "contains tabs; native TrueType frame tab placement is unqualified"
                } else if source.contains(where: { $0.allSatisfy(\.isWhitespace) }) {
                    refusal = "contains interior blank rows; native TrueType frame row spacing is unqualified"
                } else if text.contains(where: { $0.isNewline && $0 != "\r" && $0 != "\n" && $0 != "\r\n" }) {
                    refusal = "contains a line separator other than CR/LF; native TrueType frame layout is unqualified"
                } else if !(angle == 0 && ((!mirrored && [2, 3, 5, 6].contains(justification)) ||
                            (mirrored && (justification == 3 && lines.count == 1 || justification == 5 && bold && lines.count == 2))) ||
                            angle == 90 && !mirrored && justification == 3 && lines.count == 1) {
                    refusal = "has unqualified TrueType rotation/mirror/justification/row count (\(rotation) degrees, mirrored=\(mirrored), justification=\(justification), rows=\(lines.count)); supported: 0 degrees unmirrored at 2/3/5/6, single-row 0 degrees mirrored at 3, two-row 0 degrees mirrored Arial Bold at 5, single-row 90 degrees unmirrored at 3"
                } else if mooreE && !mooreEFrame {
                    refusal = "has unqualified Mooretronics e frame dimensions; only FOAK 613 ratios are supported"
                } else if refusal == nil, frameFace == .myriadBold,
                          !(abs(width / self.height - 59.0 / 14) < 1e-9 && abs(boxHeight / self.height - 4.0 / 7) < 1e-9 && abs(margin / self.height - 1.0 / 7) < 1e-9) {
                    refusal = "has unqualified Myriad frame dimensions; supported outer width/height/margin to text height are 4.5, 6/7, 1/7"
                }
            }
            return (lines, refusal == nil, refusal)
        }
        let gap = 0.2 * (kind == 1 ? CTFontGetCapHeight(font) : height + 2 * strokeWidth)
        // Absorb native font version / stroke quantisation differences (FLIME 980: 1.6 um over seven rows); Altium sizes
        // automatic stroke frames to the text (FCW308 98, FLIME 2780), so a row may meet its frame exactly.
        let slack = height / 100
        func bounds(_ string: String) -> SceneBounds {
            if kind == 1 {
                var line = base; line.text = string
                let ink = line.frameInkBox()
                return ink.height > 0 ? ink : .init(minX: 0, minY: 0, maxX: 0, maxY: CTFontGetCapHeight(font))
            }
            // Native stroke boxes, FLIME 978/980/1595/1613: glyph centreline extent from the stroke font, one height tall,
            // `g p y` descenders a third below; one pen width on each side.
            var line = base; line.text = string
            let descent = string.contains { "gpy".contains($0) } ? height / 3 : 0
            return .init(minX: -strokeWidth, minY: -descent - strokeWidth,
                         maxX: line.strokeLayout().inkRight + strokeWidth, maxY: height + strokeWidth)
        }
        var strings: [String] = []
        for paragraph in source {
            var line = ""
            // Keep whitespace inside a line; whitespace at a wrap boundary is discarded.
            let words = paragraph.split(omittingEmptySubsequences: false, whereSeparator: { $0 == " " })
            let lastWord = words.lastIndex { !$0.isEmpty } ?? 0
            for (index, word) in words.enumerated() {
                let candidate = index == 0 ? String(word) : line + " " + word
                // Native stroke wrapping (FLIME 4/8/21/62/978/980): a paragraph's last word must fit by ink; an earlier word also
                // reserves its trailing advance plus a third of the height (978 breaks before `mechanical` by 0.045 mm).
                var probe = base; probe.text = candidate
                let wrapWidth = kind == 1 || index == lastWord ? bounds(candidate).width : probe.strokeLayout().advance + height / 3 + 2 * strokeWidth
                if !line.isEmpty, !word.isEmpty, wrapWidth > width + (kind == 0 ? slack : 0) {
                    while line.last == " " { line.removeLast() }
                    strings.append(line); line = String(word)
                } else { line = candidate }
            }
            while line.last == " " { line.removeLast() }
            strings.append(line)
        }
        let boxes = strings.map(bounds)
        let block = boxes.reduce(0) { $0 + $1.height } + Double(max(0, boxes.count - 1)) * gap
        var top = [boxHeight, (boxHeight + block) / 2, block][j % 3]
        var placedOverflow = false
        let lines = strings.indices.map { i in
            let box = boxes[i]
            // FBUNNY's Myriad frames align the font bounding box, retaining each first glyph's bearing.
            let left = frameFace == .myriadBold ? -CTFontGetBoundingBox(font).minX : -box.minX
            let x = [0, (width - box.width) / 2, width - box.width][j / 3] + left
            let y = top - box.maxY + (embeddedFont != nil && !arial ? max(0, box.minY) : 0)
            if x + box.minX < -slack || x + box.maxX > width + slack || y + box.minY < -slack || y + box.maxY > boxHeight + slack { placedOverflow = true }
            let line = place(strings[i], x, y)
            top -= box.height + gap
            return line
        }
        // `'` only within the FFAST 16/219 centred-row case below.
        let centredRow = source.count == 1 && strings.count == 1 && justification == 5 && block <= boxHeight + slack
        let measuredStroke = StrokeFont.defaultMeasured + (centredRow ? "'" : "")
        // Stroke text that fits unwrapped needs no overflow handling.
        if kind == 0, strings.count != source.count || block > boxHeight + slack || boxes.contains(where: { $0.width > width + slack }) {
            guard strokeFont == 1 else {
                return result(lines, "uses unqualified stroke font ID \(strokeFont.map(String.init) ?? "unspecified") for overflow wrapping/placement; only Default (1) is measured")
            }
            guard angle == 0, !mirrored, [2, 3, 5].contains(justification) else {
                return result(lines, "has unqualified stroke overflow rotation/mirror/justification; measured Default layout is 0 degrees unmirrored at 2/3/5")
            }
            guard text.allSatisfy({ $0 == "\r" || $0 == "\n" || $0 == "\r\n" || measuredStroke.contains($0) }),
                  !source.contains(where: { $0.allSatisfy(\.isWhitespace) }) else {
                return result(lines, "contains unmeasured stroke overflow characters or blank rows; native wrapping/placement is unqualified")
            }
            // (FFAST 16/219): one unwrapped Default row, 0 degrees unmirrored, centre-justified and wider than its frame,
            // plots centred (native ink centre 0.11 mm right of ours).
            if centredRow { return result(lines) }
        } else if kind > 1 { return result(lines, "uses unsupported font kind \(kind)") }
        if boxes.contains(where: { $0.width > width + slack }) { return result(lines, "overflows its frame width after wrapping; indivisible word layout is unqualified") }
        if block > boxHeight + slack { return result(lines, "overflows its frame height after wrapping; native vertical overflow is unqualified") }
        if placedOverflow && !mooreEFrame { return result(lines, "placed ink overflows its inset frame; native overflow is unqualified") }
        return result(lines)
    }

    /// The line's ink box, text-local (before rotation and mirroring) from the anchor.
    func inkBox() -> SceneBounds {
        if kind == 0, strokeFont != nil { return strokeInkBox() }
        let ink = CTLineGetImageBounds(coreTextLine(pixelHeight: height), nil)
        return ink.isNull || ink.isEmpty ? .init(minX: 0, minY: 0, maxX: 0, maxY: 0) : .init(minX: ink.minX, minY: ink.minY, maxX: ink.maxX, maxY: ink.maxY)
    }

    /// GDI ABC placement: retain the header bearing A, but use the rendered path width W.
    internal func frameInkBox() -> SceneBounds {
        let line = coreTextLine(pixelHeight: height), header = CTLineGetImageBounds(line, nil)
        var pathBounds = CGRect.null
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            guard let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] else { continue }
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count), positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs); CTRunGetPositions(run, CFRange(), &positions)
            for i in 0..<count {
                if let path = CTFontCreatePathForGlyph(font as! CTFont, glyphs[i], nil) {
                    let box = path.flattened(threshold: max(1, height / 2000)).boundingBoxOfPath
                    if !box.isNull { pathBounds = pathBounds.union(box.offsetBy(dx: positions[i].x, dy: positions[i].y)) }
                }
            }
        }
        guard !header.isNull, !pathBounds.isNull, !pathBounds.isEmpty else { return inkBox() }
        return .init(minX: header.minX, minY: pathBounds.minY, maxX: header.minX + pathBounds.width, maxY: pathBounds.maxY)
    }

    static func canRender(_ face: PCBEmbeddedFont) -> Bool { graphicsFont(face) != nil }

    func hasEmbeddedCellMetrics() -> Bool { windowsCell(coreTextFont(pixelHeight: height)) != nil }

    /// A missing embedded glyph must not silently cascade to an installed face in fabrication.
    func usesOnlyEmbeddedFace() -> Bool {
        guard let face = embeddedFont.flatMap(graphicsFont) else { return false }
        return (CTLineGetGlyphRuns(coreTextLine(pixelHeight: height)) as? [CTRun] ?? []).allSatisfy { run in
            guard let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] else { return false }
            return CFEqual(CTFontCopyGraphicsFont(font as! CTFont, nil), face.font)
        }
    }

    /// Whether Core Text resolves `name` to an installed family of that name rather than a fallback.
    static func isInstalled(font name: String) -> Bool {
        let font = CTFontCreateWithName(name as CFString, 12, nil)
        return [CTFontCopyFamilyName(font), CTFontCopyFullName(font), CTFontCopyPostScriptName(font)].contains { ($0 as String).caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Inverted PCB text (@110): the text-local `box` (before rotation and mirroring about `anchor`) filled, minus the
    /// glyphs of `lines`; nil when a glyph has no vector outline or the boolean fails.
    func knockout(box: SceneBounds, lines: [SceneText]) -> [[[ScenePoint]]]? {
        guard let ink = knockoutArtwork(box:box,lines:lines) else { return nil }
        return PolygonBoolean.run(.difference,[ink.rectangle],ink.glyphs.flatMap(PolygonBoolean.wound))
    }

    internal func knockoutArtwork(box: SceneBounds, lines: [SceneText]) -> PCBTextKnockout? {
        let a = rotation * .pi / 180, mirror = mirrored ? -1.0 : 1.0
        let rect = [(box.minX, box.minY), (box.maxX, box.minY), (box.maxX, box.maxY), (box.minX, box.maxY)].map { x, y in
            ScenePoint(x: anchor.x + x * mirror * cos(a) - y * sin(a), y: anchor.y + x * mirror * sin(a) + y * cos(a))
        }
        let glyphs = lines.map { line -> (polygons: [[[ScenePoint]]], complete: Bool) in
            guard line.kind == 0, line.strokeFont != nil else { return line.outlineGlyphs(offset: .zero, flatness: 2000) }
            let ink = line.strokeInkPolygons()
            return (ink ?? [], ink != nil)
        }
        guard glyphs.allSatisfy(\.complete) else { return nil }
        return PCBTextKnockout(rectangle: rect, glyphs: glyphs.flatMap(\.polygons))
    }

    /// This TrueType line moved along its baseline so its ink starts at the anchor, as Altium 26.1.1 plots unframed text.
    func inkLeftAligned() -> SceneText {
        let ink = CTLineGetImageBounds(coreTextLine(pixelHeight: height), nil)
        guard kind == 1, !ink.isNull, !ink.isEmpty else { return self }
        let a = rotation * .pi / 180, x = -ink.minX * (mirrored ? -1 : 1)
        var t = self; t.anchor = .init(x: anchor.x + x * cos(a), y: anchor.y + x * sin(a)); return t
    }

    /// Glyph outlines in ticks, grouped as `[outer] + holes` by containment depth, laid out like the 2D renderers draw the
    /// line at the text's height: `offset` is the justification shift; curves are flattened to `height / flatness`.
    func outlinePolygons(offset: CGPoint = .zero, flatness: Double = 200) -> [[[ScenePoint]]] {
        outlineGlyphs(offset: offset, flatness: flatness).polygons
    }

    /// `outlinePolygons`, and whether every inked glyph had an outline (an emoji or bitmap glyph has none).
    internal func outlineGlyphs(offset: CGPoint, flatness: Double, bitmapBounds: Bool = false, budget: TextOutlineBudget? = nil) -> (polygons: [[[ScenePoint]]], complete: Bool) {
        let text = self, line = text.coreTextLine(pixelHeight: text.height)
        var complete = true
        let a = text.rotation * .pi / 180, mirror = text.mirrored ? -1.0 : 1.0
        var contours: [[ScenePoint]] = []
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0, let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] else { continue }
            guard budget?.takeGlyphs(count) ?? true else { return ([], false) }
            var glyphs = [CGGlyph](repeating: 0, count: count), positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs); CTRunGetPositions(run, CFRange(), &positions)
            for i in 0..<count {
                if budget != nil, Task.isCancelled { return ([], false) }
                guard let original = CTFontCreatePathForGlyph(font as! CTFont, glyphs[i], nil) else {
                    var glyph = glyphs[i], ink = CGRect.null
                    CTFontGetBoundingRectsForGlyphs(font as! CTFont, .default, &glyph, &ink, 1)
                    if !ink.isEmpty {
                        complete = false
                        if bitmapBounds {
                            // ponytail: bitmap/emoji glyphs without vector outlines use ink bounds; add alpha hits if per-pixel selection is needed.
                            contours.append([(ink.minX, ink.minY), (ink.maxX, ink.minY), (ink.maxX, ink.maxY), (ink.minX, ink.maxY)].map { x, y in
                                let x = (x + positions[i].x + offset.x) * mirror, y = y + positions[i].y + offset.y
                                return .init(x: text.anchor.x + x * cos(a) - y * sin(a), y: text.anchor.y + x * sin(a) + y * cos(a))
                            })
                        }
                    }
                    continue
                }
                let threshold = max(1, text.height / flatness)
                guard budget?.permits(original, threshold: threshold) ?? true else { return ([], false) }
                let path = original.flattened(threshold: threshold)
                var current: [ScenePoint] = []
                path.applyWithBlock { element in
                    let e = element.pointee
                    switch e.type {
                    case .moveToPoint, .addLineToPoint:
                        guard budget?.takePoint() ?? true else { return }
                        if e.type == .moveToPoint, current.count >= 3 { contours.append(current) }
                        if e.type == .moveToPoint { current = [] }
                        let x = (Double(e.points[0].x) + positions[i].x + offset.x) * mirror, y = Double(e.points[0].y) + positions[i].y + offset.y
                        current.append(.init(x: text.anchor.x + x * cos(a) - y * sin(a), y: text.anchor.y + x * sin(a) + y * cos(a)))
                    case .closeSubpath:
                        if current.count >= 3 { contours.append(current) }
                        current = []
                    default: break
                    }
                }
                if budget?.exhausted == true { return ([], false) }
                if current.count >= 3 { contours.append(current) }
            }
        }
        guard budget?.grouping(points: contours.reduce(0) { $0 + $1.count }, contours: contours.count) ?? true else { return ([], false) }
        let order = contours.indices.sorted { abs(SceneTriangulation.area(contours[$0])) > abs(SceneTriangulation.area(contours[$1])) }
        var polygons: [[[ScenePoint]]] = [], owner: [Int: Int] = [:]
        for (k, i) in order.enumerated() {
            if budget != nil, Task.isCancelled { return ([], false) }
            let containing = order[..<k].filter { SceneTriangulation.contains(contours[i][0], in: contours[$0]) }
            if containing.count % 2 == 1, let parent = containing.last, let polygon = owner[parent] { polygons[polygon].append(contours[i]) }
            else { owner[i] = polygons.count; polygons.append([contours[i]]) }
        }
        let decoration = underlinePolygon(offset: offset)
        if !decoration.isEmpty { polygons.append([decoration]) }
        return (polygons, complete)
    }

    /// Shared underline ink for the vector path and the GPU's glyph-only raster atlas.
    func underlinePolygon(offset: CGPoint? = nil) -> [ScenePoint] {
        guard underline, !text.isEmpty else { return [] }
        let line = coreTextLine(pixelHeight: height), font = coreTextFont(pixelHeight: height)
        let offset = offset ?? anchorOffset(line), y = CTFontGetUnderlinePosition(font), half = CTFontGetUnderlineThickness(font)/2
        var left = offset.x, right = offset.x+CTLineGetTypographicBounds(line,nil,nil,nil)
        var bottom = offset.y+y-half, top = offset.y+y+half
        if let clip = clipBounds {
            left = max(left,clip.minX); right = min(right,clip.maxX)
            bottom = max(bottom,clip.minY); top = min(top,clip.maxY)
        }
        guard right > left, top > bottom else { return [] }
        let a = rotation * .pi/180, mirror = mirrored ? -1.0 : 1.0
        return [(left,bottom),(right,bottom),(right,top),(left,top)].map { x, y in
            let x = x*mirror
            return .init(x:anchor.x+x*cos(a)-y*sin(a),y:anchor.y+x*sin(a)+y*cos(a))
        }
    }

    /// Vector text for zoomed-in GPU drawing: the glyphs triangulated, and their outline rings (world ticks), justified and
    /// clipped like the 2D renderers, curves flattened to 1/2000 of the height. Nil when an inked glyph has no outline (an emoji):
    /// such text keeps the raster path whole.
    func outlineMesh() -> (mesh: SceneMesh, rings: [[ScenePoint]])? {
        let glyphs = outlineGlyphs(offset: anchorOffset(coreTextLine(pixelHeight: height)), flatness: 2000)
        guard glyphs.complete else { return nil }
        let polygons = clipped(glyphs.polygons)
        var failed = 0
        return (SceneTriangulation.fill(polygons, failed: &failed), polygons.flatMap { $0 })
    }

    /// Same geometry rules as `outlineMesh`, with bounded inputs, traversal and triangulation for interactive preparation.
    func limitedOutlineMesh(glyphs: Int, points: Int, work: Int) -> (mesh: SceneMesh, rings: [[ScenePoint]])? {
        guard glyphs > 0, glyphs <= 4096, points > 0, points <= 65_536, work > 0,
              height > 0, height.isFinite, text.utf16.prefix(glyphs * 4 + 1).count <= glyphs * 4,
              font.utf16.prefix(257).count <= 256, !Task.isCancelled else { return nil }
        let budget = TextOutlineBudget(glyphs: glyphs, points: points, work: min(work, 262_144))
        let outlined = outlineGlyphs(offset: anchorOffset(coreTextLine(pixelHeight: height)), flatness: 2000, budget: budget)
        guard outlined.complete, !budget.exhausted, !Task.isCancelled else { return nil }
        let sourcePoints = outlined.polygons.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } }
        if clipBounds != nil { guard sourcePoints == 0 || sourcePoints <= work / sourcePoints else { return nil } }
        let polygons = clipped(outlined.polygons)
        guard polygons.reduce(0, { $0 + $1.reduce(0) { $0 + $1.count } }) <= points * 2, !Task.isCancelled else { return nil }
        var failed = 0
        let mesh = SceneTriangulation.fill(polygons, failed: &failed, workLimit: work)
        guard failed == 0, !Task.isCancelled else { return nil }
        return (mesh, polygons.flatMap { $0 })
    }

    /// Broad ink bounds require layout, but never flatten glyphs or build selection paths.
    func hitBounds() -> SceneBounds {
        if let cached = textHitBounds.withLock({ $0[self] }) { return cached }
        let line = coreTextLine(pixelHeight: height), offset = anchorOffset(line)
        let ink = CTLineGetImageBounds(line, nil)
        var result = SceneBounds.empty
        if !ink.isNull && !ink.isEmpty {
            let a = rotation * .pi / 180, mirror = mirrored ? -1.0 : 1.0
            for p in [CGPoint(x: ink.minX, y: ink.minY), CGPoint(x: ink.maxX, y: ink.minY), CGPoint(x: ink.maxX, y: ink.maxY), CGPoint(x: ink.minX, y: ink.maxY)] {
                let x = (p.x + offset.x) * mirror, y = p.y + offset.y
                result.include(.init(x: anchor.x + x * cos(a) - y * sin(a), y: anchor.y + x * sin(a) + y * cos(a)))
            }
        }
        for point in underlinePolygon() { result.include(point) }
        _ = textHitBounds.withLock { $0.insert(result, for: self, bytes: text.utf8.count + font.utf8.count + (embeddedFont?.data.count ?? 0) + 256) }
        return result
    }

    #if DEBUG
    /// Targeted cache observations for rectangle-selection regressions.
    internal var hasCachedHitPath: Bool { textHitPaths.withLock { $0[self] != nil } }
    internal func evictHitPath() { _ = textHitPaths.withLock { $0.removeValue(forKey: self) } }
    #endif

    /// Keep clipped emptiness even when the larger path cache evicts the outline.
    internal func hasHitInk() -> Bool {
        if let empty = textHitEmpty.withLock({ $0[self] }) { return !empty }
        return !hitPath().isEmpty
    }

    /// The laid-out, clipped ink per disconnected piece (outer ring first, then its counters), world space, chords within
    /// `tolerance` ticks (`outlineGlyphs` takes the text height over the chord length as its `flatness`).
    internal func glyphPolygons(tolerance: Double) -> [[[ScenePoint]]] {
        clipped(outlineGlyphs(offset: anchorOffset(coreTextLine(pixelHeight: height)), flatness: max(1, height / tolerance), bitmapBounds: true).polygons)
    }

    /// Cached ink geometry follows the renderer's font, justification, rotation, mirroring and clip.
    internal func hitPath() -> CGPath {
        if let cached = textHitPaths.withLock({ $0[self] }) { return cached.path }
        let polygons = clipped(outlineGlyphs(offset: anchorOffset(coreTextLine(pixelHeight: height)), flatness: 2000, bitmapBounds: true).polygons)
        let path = CGMutablePath()
        for ring in polygons.flatMap({ $0 }) where !ring.isEmpty {
            path.addLines(between: ring.map { CGPoint(x: $0.x, y: $0.y) }); path.closeSubpath()
        }
        let result = path.copy()!
        _ = textHitEmpty.withLock { $0.insert(result.isEmpty, for: self, bytes: text.utf8.count + font.utf8.count + (embeddedFont?.data.count ?? 0) + 256) }
        let bytes = polygons.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } } * MemoryLayout<ScenePoint>.stride + text.utf8.count + font.utf8.count + (embeddedFont?.data.count ?? 0) + 256
        _ = textHitPaths.withLock { $0.insert(TextHitPath(result), for: self, bytes: bytes) }
        return result
    }

    private func clipped(_ input: [[[ScenePoint]]]) -> [[[ScenePoint]]] {
        var polygons = input
        if let clip = clipBounds {
            let a = rotation * .pi / 180, mirror = mirrored ? -1.0 : 1.0
            let quad = [(clip.minX, clip.minY), (clip.maxX, clip.minY), (clip.maxX, clip.maxY), (clip.minX, clip.maxY)].map { x, y in
                ScenePoint(x: anchor.x + x * mirror * cos(a) - y * sin(a), y: anchor.y + x * mirror * sin(a) + y * cos(a))
            }
            polygons = PolygonBoolean.run(.intersection, polygons.flatMap(PolygonBoolean.wound), PolygonBoolean.wound([quad])) ?? polygons
        }
        return polygons
    }
}
