import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumModel

/// Net Probe tiles: one sheet or copper layer framed on a net, the rest dimmed and the net drawn on top (Altium's mask
/// highlight), with the Core Graphics renderer from the shared scene. Thread-safe; call off the main actor.
public enum NetProbeRenderer {
    /// The net stays visible when zoomed out: its lines are at least this many pixels wide (tiles render at 2x).
    public static let lineWidth = 3.0
    /// Likewise its pads and vias on PCB tiles: at least this many pixels across.
    public static let padSize = 5.0

    /// `bounds` grown by `padding` of its size on each side, at least `minimumSpan` units wide and tall, fitted into the size.
    public static func view(_ bounds: BoundingBox, width: Int, height: Int, padding: Double = 0.12, minimumSpan: Double = 3_000_000) -> PCBViewState {
        guard !bounds.isEmpty else { return PCBViewState() }
        let w = max(minimumSpan, Double(bounds.maxX - bounds.minX) * (1 + 2 * padding))
        let h = max(minimumSpan, Double(bounds.maxY - bounds.minY) * (1 + 2 * padding))
        return PCBViewState(center: .init(x: (Double(bounds.minX) + Double(bounds.maxX)) / 2, y: (Double(bounds.minY) + Double(bounds.maxY)) / 2),
                            ticksPerPixel: max(1, max(w / Double(max(1, width)), h / Double(max(1, height)))))
    }

    /// The tile image. `layer` limits a PCB tile to that copper layer; `highlight` holds the net's scene identities; `planes`
    /// (a plane layer's split-plane outlines of the net) are filled as the net's copper, the other nets' pads and vias on them
    /// cut out as clearances (negative plane artwork, which the scene does not draw). `palette` colours PCB tiles; sheet
    /// tiles fade toward `paper` (the schematic theme's). `componentArtwork` includes selected objects on every layer.
    public static func image(scene: PCBScene, highlight: Set<SceneIdentity>, layer: PcbLayer?, view: PCBViewState,
                             width: Int, height: Int, componentArtwork: Bool = false, planes: [[ScenePoint]] = [], palette: PCBPalette = .altium,
                             paper: SceneColor = .init(red: 1, green: 1, blue: 1)) throws -> CGImage {
        // Only objects meeting the tile (and on its layer) are drawn.
        let halfW = view.ticksPerPixel * Double(width) / 2, halfH = view.ticksPerPixel * Double(height) / 2
        let rect = SceneBounds(minX: view.center.x - halfW, minY: view.center.y - halfH, maxX: view.center.x + halfW, maxY: view.center.y + halfH)
        var base: [PCBSceneObject] = [], top: [PCBSceneObject] = []
        for object in scene.objects where layer == nil || object.layer.pcb == layer || (componentArtwork && highlight.contains(object.identity)) {
            var b = SceneBounds.empty
            for p in object.geometry.boundsCorners { b.include(p) }
            guard b.minX <= rect.maxX, b.maxX >= rect.minX, b.minY <= rect.maxY, b.maxY >= rect.minY else { continue }
            base.append(object)
            if highlight.contains(object.identity) { top.append(object) }
        }
        let schematic = layer == nil
        let document = scene.document
        func subscene(_ objects: [PCBSceneObject]) -> PCBScene {
            PCBScene(objects: objects, semanticLayers: schematic ? [.schematic] : Array(Set(objects.map(\.layer))), bounds: rect, document: document)
        }
        var style = PCBRenderStyle(palette: palette)
        // A sheet tile is paper beyond the sheet's edge too, not the PCB background faded to grey.
        if schematic { style.background = .init(paper.red, paper.green, paper.blue, 1) }
        let dim = SceneColor(red: palette.dim.x, green: palette.dim.y, blue: palette.dim.z)
        if let layer {
            // PCB: the net in its layer colour lifted toward the palette's highlight (white), opaque, over the dimmed layer; blue
            // layers (dark on the dim board) lifted further; through-hole pads and vias from the Multi-Layer colour, as the board
            // draws them. Pads and vias at least `padSize` pixels across, so a zoomed-out board still shows them.
            func lifted(_ layer: PcbLayer) -> SceneColor {
                let c = style.color(for: layer), h = palette.highlight, lift: Float = c.z > max(c.x, c.y) ? 0.8 : 0.55
                return SceneColor(red: c.x + (h.x - c.x) * lift, green: c.y + (h.y - c.y) * lift, blue: c.z + (h.z - c.z) * lift)
            }
            let net = lifted(layer), through = lifted(PCBViewState.multiLayer)
            let least = padSize * view.ticksPerPixel
            for i in top.indices {
                top[i].color = paintsMultiLayer(top[i]) ? through : (componentArtwork ? lifted(top[i].layer.pcb ?? layer) : net)
                if case let .pad(center, size, rotation, shape, corner) = top[i].geometry, [.pads, .vias].contains(top[i].identity.pcb?.kind) {
                    top[i].geometry = .pad(center: center, size: .init(x: max(size.x, least), y: max(size.y, least)), rotation: rotation, shape: shape, cornerRadius: corner)
                }
            }
            if !planes.isEmpty {
                // The plane in the net's colour with the net's lands; then, in the dim colour, the other nets' lands as solid
                // clearance apertures. Drill holes paint over the plane in their own colours (editor-ux F4).
                let fill = planes.map { PCBSceneObject(identity: .pcb(PrimitiveRef(.regions, .max)), layer: .pcb(layer),
                                                       geometry: .polygon(contours: [$0], mesh: SceneMesh(vertices: [], indices: [])), color: net) }
                let clearances = base.filter { !highlight.contains($0.identity) && [.pads, .vias].contains($0.identity.pcb?.kind) }.map { o in
                    var c = o; c.color = dim; c.holes = []; return c
                }
                top = fill + top + clearances
            }
        }
        let under = try CoreGraphicsPCBRenderer.image(scene: subscene(base), view: view, width: width, height: height, style: style)
        style.background = .init(0, 0, 0, 0); style.opacity = 1; style.minimumLineWidth = lineWidth; style.objectColors = true
        let over = try CoreGraphicsPCBRenderer.image(scene: subscene(top), view: view, width: width, height: height, style: style)
        let output = try bitmapContext(width: width, height: height)
        let all = CGRect(x: 0, y: 0, width: width, height: height)
        output.draw(under, in: all)
        output.setFillColor(schematic ? CGColor(red: CGFloat(paper.red), green: CGFloat(paper.green), blue: CGFloat(paper.blue), alpha: CGFloat(SchematicTheme.highlightDim))
                            : CGColor(red: CGFloat(dim.red), green: CGFloat(dim.green), blue: CGFloat(dim.blue), alpha: 0.8))
        output.fill(all)
        output.draw(over, in: all)
        guard let image = output.makeImage() else { throw PCBRenderError("Cannot create probe tile.") }
        return image
    }

    public static func png(_ image: CGImage) throws -> Data { try pngData(image) }

    /// A pick chooser thumbnail or Properties preview (`PcbViewer.thumbnails`, installed by the app at launch): `shapes` lit over
    /// their dimmed layer in `scene` (the current layer when they are on it, else the layer of the first shape), cropped to their
    /// bounds with a margin. Off the main actor.
    public static func thumbnail(_ shapes: [PCBSceneObject], in scene: PCBScene, current: PcbLayer?, palette: PCBPalette, flipped: Bool, pixels: Int, component: Bool = false) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let layers = shapes.compactMap(\.layer.pcb)
        guard let layer = current.flatMap({ layers.contains($0) ? $0 : nil }) ?? layers.first else { return nil }
        var b = SceneBounds.empty
        for p in shapes.flatMap(\.geometry.boundsCorners) { b.include(p) }
        guard !b.isEmpty, [b.minX, b.minY, b.maxX, b.maxY].allSatisfy({ $0.isFinite && abs($0) < 0x1p62 }) else { return nil }
        let box = BoundingBox(minX: Int64(b.minX.rounded(.down)), minY: Int64(b.minY.rounded(.down)), maxX: Int64(b.maxX.rounded(.up)), maxY: Int64(b.maxY.rounded(.up)))
        var view = Self.view(box, width: pixels, height: pixels, padding: 0.25, minimumSpan: 1_000_000)
        view.flipped = flipped
        return try? Self.image(scene: scene, highlight: Set(shapes.map(\.identity)), layer: layer, view: view, width: pixels, height: pixels,
                               componentArtwork: component, palette: palette)
    }
}
