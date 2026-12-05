import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SwiftiumDerived
import SwiftiumModel
import UniformTypeIdentifiers

public enum PCBRenderBackend: String, Codable, Sendable { case metal, coreGraphics }
public struct PCBRenderError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}
public struct PCBRenderStyle: Sendable {
    public var opacity: Double = 0.75
    public var monochrome = false
    /// Layer colours; `background` starts as its background.
    public var palette: PCBPalette
    public var background: SIMD4<Float>
    /// Net highlight overlays: a PCB layer paints each object colour separately, instead of all in its first object's colour.
    public var objectColors = false
    /// Tracks and arcs drawn at least this many pixels wide (net highlights stay visible when zoomed out); 0 keeps true widths.
    public var minimumLineWidth = 0.0
    /// The board's area (outer ring, then cutout rings, ticks; `PCB3DScene.boardRings`): the realistic palette composes the
    /// near side over it (`composesBoard`). Overlay and selection styles drop it.
    public var board: [[ScenePoint]]?
    /// Canvas only (exports leave it nil): the Altium palettes fill the board's area in this tone over a grey `background`, so the outline reads.
    public var boardFill: SIMD4<Float>?
    var fillsBoard: Bool { !composesBoard && boardFill != nil && board != nil && !monochrome }
    var composesBoard: Bool { palette == .realistic && board != nil && !monochrome }
    public init(palette: PCBPalette = .altium) { self.palette = palette; background = palette.background }
    public func color(for layer: PcbLayer) -> SIMD4<Float> {
        if monochrome { return .init(1,1,1,Float(opacity)) }
        return palette.color(for: layer, opacity: opacity)
    }
    /// The layer's colour in `view`: single layer mode greys the other layers (their own grey level, dimmed) or draws them in
    /// one grey.
    public func color(for layer: PcbLayer, in view: PCBViewState) -> SIMD4<Float> {
        var c = color(for: layer)
        // Drill holes are openings: opaque, and never greyed.
        if isDrill(layer) { c.w = 1; return c }
        guard view.singleLayer == .greyOthers || view.singleLayer == .monochromeOthers, !view.isCurrent(layer) else { return c }
        let grey = view.singleLayer == .monochromeOthers ? 0.35 : (c.x * 0.299 + c.y * 0.587 + c.z * 0.114) * 0.6
        return .init(grey, grey, grey, c.w)
    }
}
/// Painter order in `view`: the passes of its current layer move above the others, and drill holes above all (Altium), each
/// group keeping its order.
func paintOrder<T>(_ items: [T], layer: (T) -> SceneLayer?, in view: PCBViewState) -> [T] {
    guard let current = view.currentLayer else { return items }
    func rank(_ item: T) -> Int { layer(item)?.pcb.map { isDrill($0) ? 2 : $0 == current ? 1 : 0 } ?? 0 }
    return (0...2).flatMap { r in items.filter { rank($0) == r } }
}
/// Realistic composition (`PCBRenderStyle.composesBoard`), near side the top or, flipped, the bottom: `copper` (its copper
/// layer, then Multi-Layer) paints over the substrate, the mask tint over it, then `surface` (its solder mask openings, overlay
/// and the drill holes). Every other layer lies under the opaque substrate and is left out.
/// ponytail: openings paint gold over their whole shape, so a mask expansion around a pad shows gold, not bare substrate; exact
/// opening-minus-copper needs a boolean or a stencil.
func realisticOrder<T>(_ items: [T], layer: (T) -> SceneLayer?, in view: PCBViewState) -> (copper: [T], surface: [T]) {
    let near: [UInt32] = view.flipped ? [0x0100_FFFF, 0x0103_000B, 0x0103_0007] : [0x0100_0001, 0x0103_000A, 0x0103_0006]
    func pick(_ layers: [PcbLayer]) -> [T] { layers.flatMap { l in items.filter { layer($0)?.pcb == l } } }
    return (pick([PcbLayer(near[0]), PCBViewState.multiLayer]), pick([PcbLayer(near[1]), PcbLayer(near[2]), PCBViewState.padHoles, PCBViewState.viaHoles]))
}
func isDrill(_ layer: PcbLayer) -> Bool { layer == PCBViewState.padHoles || layer == PCBViewState.viaHoles }
/// Altium draws a through-hole pad or via (a Multi-Layer one, on each copper layer it spans) in the Multi-Layer colour; SMD pads
/// keep their layer's (editor-ux F4).
func paintsMultiLayer(_ object: PCBSceneObject) -> Bool { object.multiLayer && object.layer.pcb.map { !isDrill($0) } == true }
extension PCBScene {
    /// The scene with its drill holes as objects on the Pad Holes and Via Holes layers (after the others), one per hole of a pad or
    /// via (the copies of a Multi-Layer one share it), in their shapes: the renderers paint them in those layers' colours over
    /// the cut-out copper (editor-ux F4), and those of pads without copper (`drillOnly`). A Multi-Layer one's hole keeps that
    /// membership, so it shows with the Multi-Layer pads.
    func withDrillHoles() -> PCBScene { appending(drillHoles: drillHoleObjects()) }
    /// The drill hole objects `withDrillHoles` appends.
    func drillHoleObjects() -> [PCBSceneObject] {
        var seen = Set<SceneIdentity>(), holes: [PCBSceneObject] = []
        // Through the buffers: an element read from an array copies the whole object in Debug.
        for list in [objects, drillOnly] { list.withUnsafeBufferPointer { objects in
            var i = -1 // `while`: Debug iterates a range through generic witnesses
            while i + 1 < objects.count {
                i += 1
                guard !objects[i].holes.isEmpty, seen.insert(objects[i].identity).inserted else { continue }
                holes += drillHoles(of: objects[i])
            }
        } }
        return holes
    }
    /// The scene with `holes` (its `drillHoleObjects`) after its objects and their layers after its own.
    func appending(drillHoles holes: [PCBSceneObject]) -> PCBScene {
        guard !holes.isEmpty else { return self }
        var out = self
        out.objects += holes
        out.layers += [PCBViewState.padHoles, PCBViewState.viaHoles].map(SceneLayer.pcb).filter { l in !layers.contains(l) && holes.contains { $0.layer == l } }
        return out
    }
}
/// The drill hole objects of a pad or via, as `drillHoleObjects` makes them.
func drillHoles(of object: PCBSceneObject) -> [PCBSceneObject] {
    let layer = object.identity.kind == .vias ? PCBViewState.viaHoles : PCBViewState.padHoles
    return object.holes.map { h in
        var hole = PCBSceneObject(identity: object.identity, layer: .pcb(layer), geometry: .pad(center: h.center, size: h.size, rotation: h.rotation,
                                  shape: h.shape == 1 ? 2 : (h.shape == 2 ? 10 : 1), cornerRadius: 0))
        hole.multiLayer = object.multiLayer
        return hole
    }
}
/// A PCB layer's objects by colour, in first-appearance order (net highlight overlays: different nets do not overlap on a layer).
func colorGroups(_ indices: [Int], in scene: PCBScene) -> [(color: SceneColor?, indices: [Int])] {
    var groups: [(color: SceneColor?, indices: [Int])] = [], position: [SceneColor?: Int] = [:]
    for i in indices {
        let c = scene.objects[i].color
        if let k = position[c] { groups[k].indices.append(i) } else { position[c] = groups.count; groups.append((c, [i])) }
    }
    return groups
}
public struct PCBFrameTiming: Codable, Sendable {
    public let cpuEncodeMilliseconds: Double
    public let gpuMilliseconds: Double?
}
public struct PCBRenderBenchmark: Codable, Sendable {
    public let backend: PCBRenderBackend
    public let device: String
    public let width: Int
    public let height: Int
    public let frames: Int
    public let cpuMedianMilliseconds: Double
    public let cpuP99Milliseconds: Double
    public let gpuMedianMilliseconds: Double?
    public let gpuP99Milliseconds: Double?
    /// Metal: building the renderer (geometry buffers, glyph atlas; pipelines already compiled), which the app does on a
    /// background task when a tab is first shown.
    public var rendererMilliseconds: Double?
    public let limitations: [String]
    static func quantile(_ values: [Double], _ q: Double) -> Double {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(ceil(Double(sorted.count) * q)) - 1)]
    }
}
func validateRenderSize(_ width: Int, _ height: Int, _ view: PCBViewState) throws {
    guard width > 0, height > 0, width <= 8192, height <= 8192,
          view.ticksPerPixel.isFinite, view.ticksPerPixel > 0, Float(view.ticksPerPixel).isFinite, Float(view.ticksPerPixel) > 0,
          view.center.x.isFinite, view.center.y.isFinite else {
        throw PCBRenderError("Render size must be 1...8192 pixels and camera coordinates and scale must be finite.")
    }
}
func pngData(_ image: CGImage) throws -> Data {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
        throw PCBRenderError("Cannot create PNG encoder.")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw PCBRenderError("PNG encoding failed.") }
    return data as Data
}
func bitmapContext(width: Int, height: Int) throws -> CGContext {
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw PCBRenderError("Cannot allocate render image.")
    }
    return context
}
func textLine(_ text: SceneText, pixelHeight: Double) -> CTLine {
    text.coreTextLine(pixelHeight: pixelHeight)
}

func renderRotation(_ degrees: Double) throws -> Double {
    guard let value = SceneAngle.rotation(degrees) else { throw PCBRenderError("Unsupported display angle outside finite +/-360000 degrees.") }
    return value * .pi / 180
}
func renderArc(_ start: Double, _ end: Double) throws -> (start: Double, end: Double) {
    guard let value = SceneAngle.arc(start:start,end:end) else { throw PCBRenderError("Unsupported arc angles outside finite +/-360000 degrees.") }
    return (value.start * .pi / 180, value.end * .pi / 180)
}

func validateMetalPrecision(_ bounds: SceneBounds, _ view: PCBViewState) throws {
    if bounds.isEmpty { return }
    let extent = max(max(abs(bounds.minX-view.center.x),abs(bounds.maxX-view.center.x)),max(abs(bounds.minY-view.center.y),abs(bounds.maxY-view.center.y))) / view.ticksPerPixel
    let magnitude = max(max(max(abs(bounds.minX),abs(bounds.maxX)),max(abs(bounds.minY),abs(bounds.maxY))),max(abs(view.center.x),abs(view.center.y))) / view.ticksPerPixel
    // shortcut: one retained chunk with high/low float positions; split local-origin chunks for a wider precision envelope.
    guard extent <= 1_000_000, magnitude <= 0x1p43 else {
        throw PCBRenderError("Metal prototype coordinate/zoom precision envelope exceeded; zoom out or use Core Graphics.")
    }
}

// Rebuilt at the current viewport, so pathological contours do not acquire a fixed zoom resolution.
func contourCoverageImage(_ polygons: [[[ScenePoint]]], view: PCBViewState, width: Int, height: Int, byteBudget: Int = 128 * 1024 * 1024) throws -> CGImage? {
    try validateRenderSize(width,height,view)
    let cornerA = view.worldPoint(at:.init(x:0,y:0),width:Double(width),height:Double(height))
    let cornerB = view.worldPoint(at:.init(x:Double(width),y:Double(height)),width:Double(width),height:Double(height))
    let visible = polygons.filter { contours in
        var bounds = SceneBounds.empty
        for ring in contours { for p in ring { bounds.include(p) } }
        return bounds.maxX >= min(cornerA.x,cornerB.x) && bounds.minX <= max(cornerA.x,cornerB.x) && bounds.maxY >= min(cornerA.y,cornerB.y) && bounds.minY <= max(cornerA.y,cornerB.y)
    }
    guard !visible.isEmpty else { return nil }
    guard width * height * 4 <= byteBudget else { throw PCBRenderError("Retained contour coverage exceeds the bounded 128 MiB frame texture budget; reduce viewport size or use Core Graphics.") }
    let context = try bitmapContext(width:width,height:height)
    context.translateBy(x:Double(width)/2,y:Double(height)/2)
    // CG bitmap rows invert its Y axis; positive world Y must land in the top texture rows.
    context.scaleBy(x:(view.flipped ? -1:1)/view.ticksPerPixel,y:1/view.ticksPerPixel)
    context.translateBy(x:-view.center.x,y:-view.center.y)
    context.setFillColor(CGColor(gray:1,alpha:1))
    for contours in visible {
        let path = CGMutablePath()
        for ring in contours where !ring.isEmpty {
            path.move(to:CGPoint(x:ring[0].x,y:ring[0].y))
            for p in ring.dropFirst() { path.addLine(to:CGPoint(x:p.x,y:p.y)) }
            path.closeSubpath()
        }
        context.addPath(path); context.drawPath(using:.eoFill)
    }
    guard let image=context.makeImage() else { throw PCBRenderError("Cannot rasterize retained contour coverage.") }
    return image

}

func textAnchorOffset(_ text:SceneText,_ line:CTLine) -> CGPoint { text.anchorOffset(line) }

/// Character cells in world coordinates, using the same layout as the renderer.
public func renderedTextCharacters(_ text: SceneText) -> [(String, CGRect)] {
    let line = textLine(text,pixelHeight:text.height), offset = textAnchorOffset(text,line)
    var ascent:CGFloat = 0, descent:CGFloat = 0
    _ = CTLineGetTypographicBounds(line,&ascent,&descent,nil)
    let transform = CGAffineTransform(translationX:text.anchor.x,y:text.anchor.y)
        .rotated(by:text.rotation * .pi/180).scaledBy(x:text.mirrored ? -1:1,y:1)
    var result:[(String,CGRect)] = [], index = 0
    for character in text.text {
        let value = String(character), length = value.utf16.count
        let x = CTLineGetOffsetForStringIndex(line,index,nil), end = CTLineGetOffsetForStringIndex(line,index+length,nil)
        var rect = CGRect(x:min(x,end)+offset.x,y:offset.y-descent,width:abs(end-x),height:ascent+descent)
        if let clip = text.clipBounds { rect = rect.intersection(CGRect(x:clip.minX,y:clip.minY,width:clip.width,height:clip.height)) }
        if rect.isNull || rect.isEmpty { index += length; continue }
        rect = rect.applying(transform)
        if !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { result.append((value,rect)) }
        index += length
    }
    return result
}
