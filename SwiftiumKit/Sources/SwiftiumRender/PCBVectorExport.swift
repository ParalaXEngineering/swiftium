import CoreGraphics
import CoreText
import Foundation
import SwiftiumDerived

/// Vector page formats of `CoreGraphicsPCBRenderer.vector` (2D) and `CoreGraphicsPCB3DRenderer.vector` (orthographic 3D).
public enum PCBVectorFormat: String, Sendable, CaseIterable { case pdf, svg }

/// SVG text in points (y down; user unit = 1 pt, so the page prints at its physical size), numbers with at most 3 decimals,
/// sRGB colours.
struct SVGWriter {
    private(set) var text: String
    init(width: Double, height: Double, background: SIMD4<Float>) {
        let w = Self.number(width), h = Self.number(height)
        text = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(w)pt\" height=\"\(h)pt\" viewBox=\"0 0 \(w) \(h)\">\n"
        text += "<rect width=\"\(w)\" height=\"\(h)\" fill=\"\(Self.color(background))\"\(Self.opacity("fill-opacity", background.w))/>\n"
    }
    var data: Data { Data((text + "</svg>\n").utf8) }
    mutating func append(_ s: String) { text += s }
    static func number(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        var s = String(format: "%.3f", value)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" ? "0" : s
    }
    static func color(_ c: SIMD4<Float>) -> String {
        "#" + [c.x, c.y, c.z].map { let v = Int((max(0, min(1, $0)) * 255).rounded()); return (v < 16 ? "0" : "") + String(v, radix: 16) }.joined()
    }
    /// ` name="a"` below full alpha, else nothing.
    static func opacity(_ name: String, _ alpha: Float) -> String { alpha < 1 ? " \(name)=\"\(number(Double(max(0, alpha))))\"" : "" }
    /// Path data of `path` mapped by `t`.
    static func pathData(_ path: CGPath, _ t: CGAffineTransform) -> String {
        var d = ""
        func add(_ command: String, _ points: UnsafeMutablePointer<CGPoint>, _ count: Int) {
            d += command
            for i in 0..<count { let p = points[i].applying(t); d += (i == 0 ? "" : " ") + number(p.x) + " " + number(p.y) }
        }
        path.applyWithBlock { element in
            let e = element.pointee
            switch e.type {
            case .moveToPoint: add("M", e.points, 1)
            case .addLineToPoint: add("L", e.points, 1)
            case .addQuadCurveToPoint: add("Q", e.points, 2)
            case .addCurveToPoint: add("C", e.points, 3)
            case .closeSubpath: d += "Z"
            @unknown default: break
            }
        }
        return d
    }
}

extension CoreGraphicsPCBRenderer {
    /// A one-page PDF of `width` x `height` points: `background`, then `draw` in PDF space (y up).
    static func pdfDocument(width: Double, height: Double, background b: SIMD4<Float>, draw: (CGContext) throws -> Void) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw PCBRenderError("Cannot create PDF context.")
        }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(srgbRed: CGFloat(b.x), green: CGFloat(b.y), blue: CGFloat(b.z), alpha: CGFloat(b.w))); context.fill(box)
        try draw(context)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
    /// `vector`'s SVG body: the steps' groups as `<g opacity fill>` (the PDF's transparency groups), in the same view transform.
    static func svgSteps(_ steps: [PaintStep], scene: PCBScene, board: [[ScenePoint]], view: PCBViewState, width: Double, height: Double,
                         into svg: inout SVGWriter) throws {
        let sx = (view.flipped ? -1.0 : 1) / view.ticksPerPixel, sy = -1 / view.ticksPerPixel
        let world = CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: width / 2 - sx * view.center.x, ty: height / 2 - sy * view.center.y)
        for step in steps {
            try Task.checkCancellation()
            switch step {
            case let .board(c):
                svg.append("<g\(SVGWriter.opacity("opacity", c.w)) fill=\"\(SVGWriter.color(c))\"><path fill-rule=\"evenodd\" d=\"\(SVGWriter.pathData(boardPath(board), world))\"/></g>\n")
            case let .group(c, indices):
                let hex = SVGWriter.color(c)
                svg.append("<g\(SVGWriter.opacity("opacity", c.w)) fill=\"\(hex)\" stroke-linecap=\"round\" stroke-linejoin=\"round\">\n")
                for index in indices {
                    let object = scene.objects[index]
                    if let (path, holes, stroke) = try sceneOutline(object, view: view) {
                        if let stroke {
                            svg.append("<path fill=\"none\" stroke=\"\(hex)\" stroke-width=\"\(SVGWriter.number(stroke / view.ticksPerPixel))\" d=\"\(SVGWriter.pathData(path, world))\"/>\n")
                        } else {
                            // The pad minus its holes is the raster's pad clip of the even-odd pad and holes.
                            let shape = holes.map { $0.isEmpty ? path : path.subtracting($0, using: .evenOdd) } ?? path
                            svg.append("<path fill-rule=\"evenodd\" d=\"\(SVGWriter.pathData(shape, world))\"/>\n")
                        }
                    } else if case let .text(text) = object.geometry {
                        let outline = try textOutline(text)
                        if !outline.isEmpty { svg.append("<path d=\"\(SVGWriter.pathData(outline, world))\"/>\n") }
                    } else if case let .image(image) = object.geometry {
                        // The mask tint: the group colour with the image's alpha. The unit square, top row first, onto the image rectangle as `drawSceneObject` places it.
                        let png = try pngData(sceneBitmap(image, tint: c)).base64EncodedString()
                        let t = CGAffineTransform(a: image.size.x, b: 0, c: 0, d: -image.size.y, tx: -image.size.x / 2, ty: image.size.y / 2)
                            .concatenating(CGAffineTransform(scaleX: image.mirrored ? -1 : 1, y: 1))
                            .concatenating(CGAffineTransform(rotationAngle: try renderRotation(image.rotation)))
                            .concatenating(CGAffineTransform(translationX: image.center.x, y: image.center.y)).concatenating(world)
                        let matrix = [t.a, t.b, t.c, t.d, t.tx, t.ty].map { "\(Double($0))" }.joined(separator: " ")
                        svg.append("<image\(SVGWriter.opacity("opacity", object.color?.alpha ?? 1)) width=\"1\" height=\"1\" preserveAspectRatio=\"none\" transform=\"matrix(\(matrix))\" href=\"data:image/png;base64,\(png)\"/>\n")
                    }
                }
                svg.append("</g>\n")
            }
        }
    }
}

/// A scene text's glyph outlines in world units, as `drawSceneObject` lays it out (`textLine`, `textAnchorOffset`, rotation,
/// mirroring, clip bounds); underline is not drawn.
func textOutline(_ text: SceneText) throws -> CGPath {
    let line = textLine(text, pixelHeight: text.height), origin = textAnchorOffset(text, line), glyphs = CGMutablePath()
    for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
        let attributes = CTRunGetAttributes(run) as NSDictionary
        guard let value = attributes[kCTFontAttributeName as String] else { continue }
        let font = value as! CTFont
        let count = CTRunGetGlyphCount(run)
        var ids = [CGGlyph](repeating: 0, count: count), positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRange(), &ids); CTRunGetPositions(run, CFRange(), &positions)
        for (glyph, p) in zip(ids, positions) {
            var at = CGAffineTransform(translationX: origin.x + p.x, y: origin.y + p.y)
            if let outline = CTFontCreatePathForGlyph(font, glyph, &at) { glyphs.addPath(outline) }
        }
    }
    var shape: CGPath = glyphs
    if let clip = text.clipBounds { shape = glyphs.intersection(CGPath(rect: CGRect(x: clip.minX, y: clip.minY, width: clip.width, height: clip.height), transform: nil)) }
    var place = CGAffineTransform(translationX: text.anchor.x, y: text.anchor.y).rotated(by: try renderRotation(text.rotation))
        .scaledBy(x: text.mirrored ? -1 : 1, y: 1)
    return shape.copy(using: &place) ?? shape
}
