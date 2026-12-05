import CoreGraphics
import CoreText
import Foundation
import SwiftiumDerived

public enum CoreGraphicsPCBRenderer {
    /// One vector page per sheet, at physical size (10,000,000 ticks/inch). No screen minimum widths or overlays.
    public static func pdf(pages: [SchematicOutputPage], monochrome: Bool = false) throws -> Data {
        guard !pages.isEmpty else { throw PCBRenderError("No schematic pages to export.") }
        let pointsPerTick = 72.0 / 10_000_000
        for page in pages {
            // ponytail: PDF's default user space is limited to 200 inches; larger sheets need explicit UserUnit support.
            guard page.width > 0, page.height > 0,
                  Double(page.width) * pointsPerTick <= 14_400, Double(page.height) * pointsPerTick <= 14_400,
                  page.scene.objects.allSatisfy({ $0.layer == .schematic }) else { throw PCBRenderError("Invalid schematic PDF page.") }
        }
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw PCBRenderError("Cannot create PDF context.")
        }
        for page in pages {
            try Task.checkCancellation()
            let width = Double(page.width) * pointsPerTick, height = Double(page.height) * pointsPerTick
            var box = CGRect(x: 0, y: 0, width: width, height: height)
            let mediaBox = withUnsafeBytes(of: &box) { Data($0) }
            context.beginPDFPage([kCGPDFContextMediaBox: mediaBox] as CFDictionary)
            context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(box)
            let view = PCBViewState(center: .init(x: Double(page.width) / 2, y: Double(page.height) / 2), ticksPerPixel: 1 / pointsPerTick)
            try paintSchematic(page.scene, on: context, view: view, width: width, height: height, minimumWidth: 0, monochrome: monochrome)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    /// B1832: what schematic Copy gives other apps (Word, Pages, Mail): `scene`'s objects (the selection's) drawn as `pdf(pages:)`
    /// draws a sheet (white page, colours, fonts, line widths, 1:1) on a page of their bounds plus `margin` ticks each side, and
    /// the same as a PNG at `dpi`, its longest side at most `maxPixels`. Throws on no objects or a page past 14,400 points.
    public static func schematicClip(_ scene: PCBScene, margin: Double = 1_000_000, dpi: Double = 300, maxPixels: Double = 4096) throws -> (pdf: Data, png: Data) {
        var bounds = SceneBounds.empty
        for object in scene.objects where object.layer == .schematic { for p in object.geometry.boundsCorners { bounds.include(p) } }
        guard !bounds.isEmpty else { throw PCBRenderError("Nothing to copy.") }
        let ticksWide = bounds.width + 2 * margin, ticksHigh = bounds.height + 2 * margin, pointsPerTick = 72.0 / 10_000_000
        let width = ticksWide * pointsPerTick, height = ticksHigh * pointsPerTick
        guard width <= 14_400, height <= 14_400 else { throw PCBRenderError("The selection is larger than a 200 inch PDF page.") }
        let pdf = try pdfDocument(width: width, height: height, background: .init(1, 1, 1, 1)) {
            try paintSchematic(scene, on: $0, view: .init(center: bounds.center, ticksPerPixel: 1 / pointsPerTick), width: width, height: height, minimumWidth: 0)
        }
        // ponytail: one bitmap of up to maxPixels squared (64 MB at 4096); tile if a larger fallback image is ever wanted.
        let pixelsPerTick = min(dpi / 10_000_000, maxPixels / max(ticksWide, ticksHigh))
        let w = max(1, Int((ticksWide * pixelsPerTick).rounded())), h = max(1, Int((ticksHigh * pixelsPerTick).rounded()))
        let output = try bitmapContext(width: w, height: h)
        output.setFillColor(CGColor(gray: 1, alpha: 1)); output.fill(CGRect(x: 0, y: 0, width: w, height: h))
        try paintSchematic(scene, on: output, view: .init(center: bounds.center, ticksPerPixel: 1 / pixelsPerTick), width: Double(w), height: Double(h), minimumWidth: 0)
        guard let image = output.makeImage() else { throw PCBRenderError("Cannot create render image.") }
        return (pdf, try pngData(image))
    }
    /// B1891: what board Copy gives other apps: `scene` (the copied objects) drawn as `vector` draws it on `vectorPage`'s 1:1 page
    /// of their bounds (`view`'s side and layers, `style`'s palette), and the same through `image` as a PNG at `dpi`, its longest
    /// side at most `maxPixels`. Throws on no objects or a page past 14,400 points.
    public static func pcbClip(_ scene: PCBScene, view: PCBViewState, style: PCBRenderStyle, dpi: Double = 300, maxPixels: Double = 4096) throws -> (pdf: Data, png: Data) {
        var bounds = SceneBounds.empty
        for object in scene.objects { for p in object.geometry.boundsCorners { bounds.include(p) } }
        let page = try vectorPage(fitting: bounds, view: view)
        let pdf = try vector(.pdf, scene: scene, view: page.view, width: page.width, height: page.height, style: style)
        let pixelsPerPoint = min(dpi / 72, maxPixels / max(page.width, page.height))
        let w = max(1, Int((page.width * pixelsPerPoint).rounded())), h = max(1, Int((page.height * pixelsPerPoint).rounded()))
        var pixels = page.view; pixels.ticksPerPixel /= pixelsPerPoint
        return (pdf, try pngData(image(scene: scene, view: pixels, width: w, height: h, style: style)))
    }

    public static func image(scene: PCBScene, view: PCBViewState, width: Int, height: Int,
                             style: PCBRenderStyle = .init()) throws -> CGImage {
        try validateRenderSize(width, height, view)
        let output = try bitmapContext(width: width, height: height)
        let b = style.background
        output.setFillColor(red:CGFloat(b.x),green:CGFloat(b.y),blue:CGFloat(b.z),alpha:CGFloat(b.w))
        output.fill(CGRect(x: 0, y: 0, width: width, height: height))
        try paint(scene: scene, view: view, width: width, height: height, style: style, on: output)
        guard let image = output.makeImage() else { throw PCBRenderError("Cannot create render image.") }
        return image
    }
    /// One vector page of a PCB scene, painted as `image` paints it (realistic composition, flipped bottom, drill holes) with
    /// `width` x `height` points (`view.ticksPerPixel` = ticks per point; `vectorPage` makes the 1:1 page) and no minimum line
    /// width. Each colour group is one PDF transparency group or SVG `<g opacity>`, so overlapping objects of a layer do not
    /// double its alpha; nothing is rasterized except scene images. Schematics use `pdf(pages:)`.
    public static func vector(_ format: PCBVectorFormat, scene: PCBScene, view: PCBViewState, width: Double, height: Double,
                              style: PCBRenderStyle) throws -> Data {
        guard !scene.layers.contains(.schematic) else { throw PCBRenderError("Vector PCB export takes PCB scenes; schematics use export-pdf.") }
        guard width.isFinite, height.isFinite, width > 0, height > 0, width <= 14_400, height <= 14_400, view.ticksPerPixel.isFinite,
              view.ticksPerPixel > 0, view.center.x.isFinite, view.center.y.isFinite else {
            throw PCBRenderError("Vector page must be 0...14,400 points with a finite camera.")
        }
        var style = style; style.minimumLineWidth = 0
        let (scene, steps) = paintSteps(scene: scene, view: view, style: style)
        if format == .svg {
            var svg = SVGWriter(width: width, height: height, background: style.background)
            try svgSteps(steps, scene: scene, board: style.board ?? [], view: view, width: width, height: height, into: &svg)
            return svg.data
        }
        return try pdfDocument(width: width, height: height, background: style.background) {
            try pdfSteps(steps, scene: scene, board: style.board ?? [], view: view, width: width, height: height, on: $0)
        }
    }
    /// `vector`'s PDF page content: each step in the view transform, a colour group as one transparency group.
    static func pdfSteps(_ steps: [PaintStep], scene: PCBScene, board: [[ScenePoint]], view: PCBViewState, width: Double, height: Double,
                         on context: CGContext) throws {
        func color(_ c: SIMD4<Float>, alpha: Float) -> CGColor { CGColor(srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: CGFloat(alpha)) }
        for step in steps {
            try Task.checkCancellation()
            context.saveGState()
            context.translateBy(x: width / 2, y: height / 2)
            context.scaleBy(x: (view.flipped ? -1 : 1) / view.ticksPerPixel, y: 1 / view.ticksPerPixel)
            context.translateBy(x: -view.center.x, y: -view.center.y)
            switch step {
            case let .board(c):
                context.setFillColor(color(c, alpha: c.w)); context.addPath(boardPath(board)); context.drawPath(using: .eoFill)
            case let .group(c, indices):
                // The group composites once at its alpha (the raster mask's union); objects inside paint opaque.
                if c.w < 1 { context.setAlpha(CGFloat(c.w)); context.beginTransparencyLayer(auxiliaryInfo: nil) }
                context.setFillColor(color(c, alpha: 1)); context.setStrokeColor(color(c, alpha: 1))
                context.setLineCap(.round); context.setLineJoin(.round)
                for index in indices { try drawSceneObject(scene.objects[index], on: context, view: view, tint: c) }
                if c.w < 1 { context.endTransparencyLayer() }
            }
            context.restoreGState()
        }
    }
    /// The 1:1 page `vector` takes for `bounds` (72 points per inch, 10,000,000 ticks per inch) with a 5 mm margin; `view`'s side
    /// (`flipped`) and layer settings kept, so the CLI and the app make the same page. Throws past PDF's 14,400 point page limit.
    public static func vectorPage(fitting bounds: SceneBounds, view: PCBViewState) throws -> (view: PCBViewState, width: Double, height: Double) {
        guard !bounds.isEmpty, [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY].allSatisfy(\.isFinite) else { throw PCBRenderError("Nothing to export: empty bounds.") }
        let ticksPerPoint = 10_000_000.0 / 72, margin = 5 / 25.4 * 10_000_000
        var view = view; view.center = bounds.center; view.ticksPerPixel = ticksPerPoint
        let width = (bounds.width + 2 * margin) / ticksPerPoint, height = (bounds.height + 2 * margin) / ticksPerPoint
        guard width <= 14_400, height <= 14_400 else {
            throw PCBRenderError("A 1:1 page of \(Int(width.rounded(.up))) x \(Int(height.rounded(.up))) points exceeds the 14,400 point (200 inch) PDF page limit.")
        }
        return (view, width, height)
    }
    /// What `paint` lays down, in order: a board fill (`style.board`'s rings, even-odd) or one layer's colour group (indices into
    /// the returned scene, its drill holes appended), each with its straight RGBA colour.
    enum PaintStep { case board(SIMD4<Float>), group(SIMD4<Float>, [Int]) }
    static func paintSteps(scene: PCBScene, view: PCBViewState, style: PCBRenderStyle) -> (scene: PCBScene, steps: [PaintStep]) {
        let scene = view.showDrillHoles && !style.monochrome ? scene.withDrillHoles() : scene
        let pcbLayers = paintOrder(scene.layers.filter { $0.pcb.map { view.shows($0) || view.showsMultiLayer(on: $0) } ?? false }, layer: { $0 }, in: view)
        let grouped = pcbLayers.count > 1 ? Dictionary(grouping:scene.objects.indices,by: { scene.objects[$0].layer }) : [:]
        var steps: [PaintStep] = []
        func paintLayers(_ list: [SceneLayer]) { for layer in list {
            var all = pcbLayers.count > 1 ? grouped[layer] ?? [] : scene.objects.indices.filter { scene.objects[$0].layer == layer }
            // Single layer mode and the Multi-Layer eye can show only the Multi-Layer pads and vias of a layer, or only the rest.
            if let pcb = layer.pcb, view.shows(pcb) != view.showsMultiLayer(on: pcb) { all = all.filter { view.shows(scene.objects[$0]) }; if all.isEmpty { continue } }
            // An unpoured polygon's tint fill (DF-1250) is painted first: the layer's style colour at `tintAlpha`.
            if let pcb = layer.pcb, case let tint = all.filter({ scene.objects[$0].blendMode == .tint }), !tint.isEmpty {
                var c = style.color(for: pcb, in: view); c.w *= PCBSceneObject.tintAlpha
                steps.append(.group(c, tint)); all = all.filter { scene.objects[$0].blendMode != .tint }
            }
            var groups = style.objectColors ? colorGroups(all, in: scene) : [(color: all.first.flatMap { scene.objects[$0].color }, indices: all)]
            if !style.objectColors, case let through = all.filter({ paintsMultiLayer(scene.objects[$0]) }), !through.isEmpty {
                let plain = all.filter { !paintsMultiLayer(scene.objects[$0]) }, m = style.color(for: PCBViewState.multiLayer, in: view)
                groups = [(plain.first.flatMap { scene.objects[$0].color }, plain),
                          (scene.objects[through[0]].color ?? SceneColor(red: m.x, green: m.y, blue: m.z, alpha: m.w), through)].filter { !$0.indices.isEmpty }
            }
            for (color, indices) in groups {
                steps.append(.group(color?.rgba ?? layer.pcb.map { style.color(for: $0, in: view) } ?? SIMD4<Float>(0,0,0,1), indices))
            }
        } }
        if style.composesBoard {
            let order = realisticOrder(pcbLayers, layer: { $0 }, in: view)
            steps.append(.board(PCBPalette.substrate)); paintLayers(order.copper); steps.append(.board(PCBPalette.maskTint)); paintLayers(order.surface)
        } else {
            if style.fillsBoard, let fill = style.boardFill { steps.append(.board(fill)) }
            paintLayers(pcbLayers)
        }
        return (scene, steps)
    }
    private static func paint(scene: PCBScene, view: PCBViewState, width: Int, height: Int, style: PCBRenderStyle, on output: CGContext) throws {
        let minimumWidth = style.minimumLineWidth * view.ticksPerPixel
        let (scene, steps) = paintSteps(scene: scene, view: view, style: style)
        if scene.layers.contains(.schematic) { try paintSchematic(scene, on: output, view: view, width: Double(width), height: Double(height), minimumWidth: minimumWidth) }
        for step in steps {
            switch step {
            case let .board(c):
                // The rings even-odd, in the view transform `paintSchematic` uses (the layer masks' after their flip).
                output.saveGState()
                output.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
                output.scaleBy(x: (view.flipped ? -1 : 1) / view.ticksPerPixel, y: 1 / view.ticksPerPixel)
                output.translateBy(x: -view.center.x, y: -view.center.y)
                output.setFillColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: CGFloat(c.w))
                output.addPath(boardPath(style.board ?? [])); output.drawPath(using: .eoFill)
                output.restoreGState()
            case let .group(c, indices):
                let mask = try bitmapContext(width: width, height: height)
                mask.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
                mask.scaleBy(x: (view.flipped ? -1 : 1) / view.ticksPerPixel, y: -1 / view.ticksPerPixel)
                mask.translateBy(x: -view.center.x, y: -view.center.y)
                mask.setFillColor(CGColor(gray: 1, alpha: 1))
                mask.setStrokeColor(CGColor(gray: 1, alpha: 1))
                mask.setLineCap(.round)
                mask.setLineJoin(.round)
                for index in indices {
                    try drawSceneObject(scene.objects[index],on:mask,view:view,minimumWidth:minimumWidth)
                }
                guard let image = mask.makeImage() else { throw PCBRenderError("Cannot create layer mask.") }
                output.saveGState()
                // CGImage masks use image coordinates; undo their vertical inversion in the bitmap.
                output.translateBy(x: 0, y: CGFloat(height)); output.scaleBy(x: 1, y: -1)
                output.clip(to: CGRect(x: 0, y: 0, width: width, height: height), mask: image)
                output.setFillColor(red:CGFloat(c.x),green:CGFloat(c.y),blue:CGFloat(c.z),alpha:CGFloat(c.w))
                output.fill(CGRect(x: 0, y: 0, width: width, height: height))
                output.restoreGState()
            }
        }
    }
    /// The scene faded toward `dim` (straight RGBA; nil leaves it), then `overlay` (net highlight and colours) on top unfaded,
    /// each PCB layer in its painter order with its objects' colours; overlay lines are at least `overlayMinimumLineWidth` pixels.
    /// `selection` is painted last; `selectionScenes`, when supplied, paints ordered groups directly in the output context.
    public static func image(scene: PCBScene, view: PCBViewState, width: Int, height: Int, style: PCBRenderStyle = .init(),
                             dim: SIMD4<Float>?, overlay: PCBScene?, overlayMinimumLineWidth: Double = 0, selection: PCBScene? = nil,
                             selectionScenes: [PCBScene]? = nil) throws -> CGImage {
        let base = try image(scene: scene, view: view, width: width, height: height, style: style)
        guard dim != nil || overlay != nil || selection != nil || selectionScenes?.isEmpty == false else { return base }
        let output = try bitmapContext(width: width, height: height), all = CGRect(x: 0, y: 0, width: width, height: height)
        output.draw(base, in: all)
        if let dim { output.setFillColor(red: CGFloat(dim.x), green: CGFloat(dim.y), blue: CGFloat(dim.z), alpha: CGFloat(dim.w)); output.fill(all) }
        if let overlay, overlay.layers.contains(.schematic) {
            // Painted straight onto the dimmed sheet, so Darken halos blend with what lies under them.
            try paintSchematic(overlay, on: output, view: view, width: Double(width), height: Double(height), minimumWidth: overlayMinimumLineWidth * view.ticksPerPixel)
        } else if let overlay {
            var clear = style; clear.background = .zero; clear.board = nil; clear.objectColors = true; clear.minimumLineWidth = overlayMinimumLineWidth
            output.draw(try image(scene: overlay, view: view, width: width, height: height, style: clear), in: all)
        }
        if let selectionScenes {
            var clear = style; clear.background = .zero; clear.board = nil; clear.objectColors = true; clear.minimumLineWidth = 0
            for scene in selectionScenes {
                try Task.checkCancellation()
                try paint(scene: scene, view: view, width: width, height: height, style: clear, on: output)
            }
        } else if let selection {
            var clear = style; clear.background = .zero; clear.board = nil; clear.objectColors = true; clear.minimumLineWidth = 0
            output.draw(try image(scene: selection, view: view, width: width, height: height, style: clear), in: all)
        }
        guard let image = output.makeImage() else { throw PCBRenderError("Cannot create render image.") }
        return image
    }
    public static func png(scene: PCBScene, view: PCBViewState, width: Int, height: Int,
                           style: PCBRenderStyle = .init()) throws -> Data {
        try pngData(image(scene: scene, view: view, width: width, height: height, style: style))
    }
}
private func addPad(_ path: CGMutablePath, center: ScenePoint, size: ScenePoint, rotation: Double, shape: UInt8, cornerRadius: Double) throws {
    guard let pad = SceneHit.padPath(center: center, size: size, rotation: rotation, shape: shape, cornerRadius: cornerRadius) else {
        throw PCBRenderError("Unsupported display angle outside finite +/-360000 degrees.")
    }
    path.addPath(pad)
}

/// Schematic objects in painter order with their colours and blend modes, straight onto `context` (pixels or PDF points, y up).
private func paintSchematic(_ scene:PCBScene,on output:CGContext,view:PCBViewState,width:Double,height:Double,minimumWidth:Double,monochrome:Bool = false) throws {
    output.saveGState()
    output.translateBy(x:CGFloat(width)/2,y:CGFloat(height)/2)
    output.scaleBy(x:(view.flipped ? -1:1)/view.ticksPerPixel,y:1/view.ticksPerPixel)
    output.translateBy(x:-view.center.x,y:-view.center.y)
    output.setLineCap(.round); output.setLineJoin(.round)
    for object in scene.objects where object.layer == .schematic {
        output.setBlendMode(object.blendMode == .darken ? .darken : .normal)
        var c = object.color?.rgba ?? SIMD4<Float>(0,0,0,1)
        if monochrome {
            let gray = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
            c = .init(gray, gray, gray, c.w)
        }
        output.setFillColor(red:CGFloat(c.x),green:CGFloat(c.y),blue:CGFloat(c.z),alpha:CGFloat(c.w))
        output.setStrokeColor(red:CGFloat(c.x),green:CGFloat(c.y),blue:CGFloat(c.z),alpha:CGFloat(c.w))
        // Images retain their source pixels; luminosity over the monochrome page removes their chroma too.
        if monochrome, case .image = object.geometry { output.setBlendMode(.luminosity) }
        try drawSceneObject(object,on:output,view:view,minimumWidth:minimumWidth)
    }
    output.restoreGState()
}

/// The board rings (outer, then cutouts) as one path for an even-odd fill.
func boardPath(_ rings: [[ScenePoint]]) -> CGPath {
    let path = CGMutablePath()
    for ring in rings where !ring.isEmpty { path.addLines(between: ring.map { CGPoint(x: $0.x, y: $0.y) }); path.closeSubpath() }
    return path
}
/// A track, arc, pad or polygon in world units as `drawSceneObject` paints it: tracks and arcs stroke `stroke` wide (round caps
/// and joins); a pad fills its `path` minus `holes` (empty unless drill holes show) even-odd within the pad; a polygon fills even-odd.
/// Nil for text and images. `minimumWidth` (world units) widens thinner tracks and arcs.
func sceneOutline(_ object: PCBSceneObject, view: PCBViewState, minimumWidth: Double = 0) throws -> (path: CGPath, holes: CGPath?, stroke: Double?)? {
    let path = CGMutablePath()
    // A pixel-sized object's widths, radii and pad sizes are pixels of `view`, drawn in world units.
    let unit = object.pixelSized ? view.ticksPerPixel : 1
    switch object.geometry {
    case let .track(start, end, width):
        path.move(to: CGPoint(x: start.x, y: start.y)); path.addLine(to: CGPoint(x: end.x, y: end.y))
        return (path, nil, max(width * unit, minimumWidth))
    case let .arc(center, radius, start, end, width):
        let angles = try renderArc(start,end)
        path.addArc(center: CGPoint(x: center.x, y: center.y), radius: radius * unit, startAngle: angles.start, endAngle: angles.end, clockwise: false)
        return (path, nil, max(width * unit, minimumWidth))
    case let .pad(center, size, rotation, shape, cornerRadius):
        try addPad(path, center: center, size: .init(x: size.x * unit, y: size.y * unit), rotation: rotation, shape: shape, cornerRadius: cornerRadius * unit)
        let holes = CGMutablePath()
        for hole in object.holes where view.showDrillHoles { try addPad(holes, center: hole.center, size: .init(x: hole.size.x * unit, y: hole.size.y * unit), rotation: hole.rotation,
                                                                         shape: hole.shape == 1 ? 2 : (hole.shape == 2 ? 10 : 1), cornerRadius: 0) }
        return (path, holes, nil)
    case let .polygon(contours, _):
        for contour in contours where !contour.isEmpty {
            path.move(to: CGPoint(x: contour[0].x, y: contour[0].y))
            for p in contour.dropFirst() { path.addLine(to: CGPoint(x: p.x, y: p.y)) }
            path.closeSubpath()
        }
        return (path, nil, nil)
    case .image, .text: return nil
    }
}
/// A scene image's pixels as a CGImage (sRGB, premultiplied). `tint`: the layer group colour's RGB instead of the pixels' own,
/// with their alpha (what a PCB layer's mask takes from an image, so the vector forms match the raster).
func sceneBitmap(_ image: SceneImage, tint: SIMD4<Float>? = nil) throws -> CGImage {
    guard [image.center.x,image.center.y,image.size.x,image.size.y].allSatisfy(\.isFinite),
          image.size.x > 0,image.size.y > 0 else { throw PCBRenderError("Invalid scene image geometry") }
    var rgba = image.pixels.rgba
    if let tint {
        let rgb = [tint.x, tint.y, tint.z].map { Double(max(0, min(1, $0))) }
        rgba = Data((0..<rgba.count / 4).flatMap { i -> [UInt8] in
            let a = rgba[rgba.startIndex + i * 4 + 3]
            return rgb.map { UInt8((Double(a) * $0).rounded()) } + [a]
        })
    }
    guard let provider = CGDataProvider(data:rgba as CFData),
          let bitmap = CGImage(width:image.pixels.width,height:image.pixels.height,bitsPerComponent:8,bitsPerPixel:32,
                               bytesPerRow:image.pixels.width*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,
                               bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue).union(.byteOrder32Big),
                               provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent) else {
        throw PCBRenderError("Cannot create scene image")
    }
    return bitmap
}

/// `minimumWidth` (world units) widens thinner tracks and arcs.
private func drawSceneObject(_ object:PCBSceneObject,on context:CGContext,view:PCBViewState,minimumWidth:Double = 0,tint:SIMD4<Float>? = nil) throws {
                context.saveGState()
                if let (path, holes, stroke) = try sceneOutline(object, view: view, minimumWidth: minimumWidth) {
                    context.addPath(path)
                    if let stroke { context.setLineWidth(stroke); context.strokePath() }
                    else if let holes {
                        // Clipped to the pad, so a hole larger than its pad cuts it without filling outside it.
                        context.clip()
                        let all = CGMutablePath(); all.addPath(path); all.addPath(holes)
                        context.addPath(all); context.drawPath(using: .eoFill)
                    } else { context.drawPath(using: .eoFill) }
                }
                switch object.geometry {
                case let .image(image):
                    let bitmap = try sceneBitmap(image,tint:tint)
                    context.translateBy(x:image.center.x,y:image.center.y)
                    context.rotate(by:try renderRotation(image.rotation))
                    context.scaleBy(x:image.mirrored ? -1 : 1,y:1)
                    context.setAlpha(CGFloat(object.color?.alpha ?? 1))
                    context.draw(bitmap,in:CGRect(x:-image.size.x/2,y:-image.size.y/2,width:image.size.x,height:image.size.y))
                case let .text(text):
                    context.translateBy(x: text.anchor.x, y: text.anchor.y)
                    context.rotate(by: try renderRotation(text.rotation))
                    context.scaleBy(x: text.mirrored ? -1 : 1, y: 1)
                    if let clip = text.clipBounds { context.clip(to:CGRect(x:clip.minX,y:clip.minY,width:clip.width,height:clip.height)) }
                    let line = textLine(text, pixelHeight: text.height)
                    context.textMatrix = .identity; context.textPosition = textAnchorOffset(text,line)
                    CTLineDraw(line, context)
                default: break
                }
                context.restoreGState()
}
