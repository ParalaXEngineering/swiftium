import SwiftUI
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorLibrary

/// The preview well, the header's hero: the edited objects as the canvas draws them (its live edit overlay), rendered at the
/// well's size, fitted with an 8 % margin and centred on the sheet's paper or the PCB background; nothing drawn, the background
/// only. The modal shows the dimension diagram instead when the viewer's `draftPreview(for:)` is nil.
struct PropertyScenePreview: View {
    let objects: [PCBSceneObject]
    /// The sheet's (schematic), nil for the PCB palette's background.
    let paper: SceneColor?
    let opacity: Double
    let label: String
    /// The well's height and corner radius (Place Part's footprint tile is 120 by 12).
    var height = Self.height, radius: CGFloat = 8
    @Environment(\.displayScale) private var scale
    /// The last render, shown until the next one is ready (no blank frame); `size` is the well's, in points.
    @State private var rendered: CGImage?
    @State private var size = CGSize.zero
    /// Everything the image depends on: a change renders again, off the main actor.
    private struct Request: Equatable, Sendable {
        var objects: [PCBSceneObject], paper: SceneColor?, opacity: Double, width: Int, height: Int, scale: Double, palette: PCBPalette
    }
    static let height: CGFloat = 220
    /// Ticks per point at real size (72 pt per inch, 10,000 ticks per mil). Schematic objects zoom at most 4x (a junction or a
    /// power port is not blown up); PCB ones 40x, so a single pad or via fills the well.
    nonisolated static func minimumTicksPerPoint(schematic: Bool) -> Double { 10_000.0 * 1000 / 72 / (schematic ? 4 : 40) }

    nonisolated static func bounds(_ objects: [PCBSceneObject]) -> SceneBounds? { PropertyPreview.bounds(objects) }
    nonisolated static func style(paper: SceneColor?, opacity: Double, palette: PCBPalette = DisplaySettings.palette) -> PCBRenderStyle {
        var style = PCBRenderStyle(palette: palette); style.opacity = opacity
        if let paper { style.background = paper.rgba }
        return style
    }
    /// `width` and `height` in pixels, `scale` pixels per point.
    nonisolated static func image(_ objects: [PCBSceneObject], paper: SceneColor?, opacity: Double, width: Int, height: Int, scale: Double,
                                  palette: PCBPalette = DisplaySettings.palette) -> CGImage? {
        guard let bounds = bounds(objects), width > 0, height > 0 else { return nil }
        var view = PCBViewState(center: bounds.center)
        view.ticksPerPixel = max(bounds.width / (Double(width) * 0.84), bounds.height / (Double(height) * 0.84), minimumTicksPerPoint(schematic: paper != nil) / scale)
        let layers = objects.reduce(into: [SceneLayer]()) { if !$0.contains($1.layer) { $0.append($1.layer) } }
        let scene = PCBScene(objects: objects, semanticLayers: layers, bounds: bounds, document: DocumentID())
        return try? CoreGraphicsPCBRenderer.image(scene: scene, view: view, width: width, height: height, style: style(paper: paper, opacity: opacity, palette: palette))
    }
    var body: some View {
        let palette = DisplaySettings.palette, background = Self.style(paper: paper, opacity: opacity, palette: palette).background
        let request = Request(objects: objects, paper: paper, opacity: opacity, width: Int(size.width * scale), height: Int(size.height * scale), scale: scale, palette: palette)
        Canvas { graphics, size in
            if let rendered { graphics.draw(Image(decorative: rendered, scale: scale), in: CGRect(origin: .zero, size: size)) }
        }
        .frame(maxWidth: .infinity).frame(height: height)
        .onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
        // A Core Graphics render takes ~16 ms for a 184-pad footprint: never on the main actor. A superseded one is dropped.
        .task(id: request) {
            let image = await Task.detached(priority: .userInitiated) {
                Self.image(request.objects, paper: request.paper, opacity: request.opacity, width: request.width, height: request.height, scale: request.scale, palette: request.palette)
            }.value
            if !Task.isCancelled { rendered = image }
        }
        .background(Color(red: Double(background.x), green: Double(background.y), blue: Double(background.z)))
        .clipShape(RoundedRectangle(cornerRadius: radius)).overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(.black.opacity(0.1)))
        .accessibilityElement(children: .ignore).accessibilityLabel(label)
        .accessibilityIdentifier("property-dimension-guide")
    }
}

/// Dimension sketches share the form's names and formatting; they never change source geometry.
struct PropertyDimensionDiagram: View {
    let object: LibraryObject
    let context: LibraryPropertyContext
    var body: some View {
        let guide = PropertyDimensionGuide(object, context)
        // The PCB boards' well is the board's dark green-black; the symbol ones a warm white.
        let pcb: Bool = { if case .node = object.primitive { false } else { true } }()
        Group {
            Canvas { graphics, size in
                // Draw in the original guide coordinate space, scaled uniformly into the compact preview well.
                let scale = min(size.width / 440, size.height / 205)
                graphics.translateBy(x: (size.width - 440 * scale) / 2, y: 0)
                graphics.scaleBy(x: scale, y: scale)
                let box = CGRect(x: 100, y: 45, width: 220, height: 100)
                let center = CGPoint(x: box.midX, y: box.midY)
                // 11 pt on screen whatever the well's scale, in the label colour of the modal.
                let font = Font.system(size: 11 / max(scale, 0.01))
                func label(_ key: String, _ point: CGPoint, anchor: UnitPoint = .center) {
                    if let value = guide.values[key] {
                        graphics.draw(Text(key + ": " + value).font(font).foregroundStyle(Inspector.label), at: point, anchor: anchor)
                    }
                }
                func line(_ a: CGPoint, _ b: CGPoint) {
                    var path = Path(); path.move(to: a); path.addLine(to: b)
                    graphics.stroke(path, with: .color(.secondary), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                }
                func horizontal(_ key: String) {
                    let y = box.maxY + 22
                    line(CGPoint(x: box.minX, y: y - 5), CGPoint(x: box.minX, y: y + 5))
                    line(CGPoint(x: box.maxX, y: y - 5), CGPoint(x: box.maxX, y: y + 5))
                    line(CGPoint(x: box.minX, y: y), CGPoint(x: box.maxX, y: y))
                    label(key, CGPoint(x: box.midX, y: y + 6), anchor: .top)
                }
                // The name over the value, right-aligned clear of the guide line.
                func vertical(_ key: String) {
                    line(CGPoint(x: box.minX - 12, y: box.minY), CGPoint(x: box.minX - 12, y: box.maxY))
                    if let value = guide.values[key] {
                        graphics.draw(Text(key).font(font).foregroundStyle(Inspector.label), at: CGPoint(x: box.minX - 20, y: box.midY - 1), anchor: .bottomTrailing)
                        graphics.draw(Text(value).font(font).foregroundStyle(Inspector.label), at: CGPoint(x: box.minX - 20, y: box.midY + 1), anchor: .topTrailing)
                    }
                }
                var path = Path()
                switch guide.kind {
                case "Track", "Line":
                    path.move(to: CGPoint(x: box.minX, y: box.midY)); path.addLine(to: CGPoint(x: box.maxX, y: box.midY))
                    graphics.stroke(path, with: .color(.accentColor), lineWidth: 10)
                    horizontal("Length"); vertical(guide.values["Width"] == nil ? "Line width" : "Width")
                case "Arc", "Elliptical Arc", "Pie":
                    let radius: CGFloat = 48
                    path.addArc(center: center, radius: radius, startAngle: .degrees(-guide.start), endAngle: .degrees(-guide.end), clockwise: true)
                    graphics.stroke(path, with: .color(.accentColor), lineWidth: 5)
                    for angle in [guide.start, guide.end] {
                        let radians = angle * .pi / 180
                        line(center, CGPoint(x: center.x + radius * cos(radians), y: center.y - radius * sin(radians)))
                    }
                    label(guide.values["Radius"] == nil ? "Radius X" : "Radius", CGPoint(x: center.x + 50, y: center.y))
                    label("Start angle", CGPoint(x: box.midX, y: box.maxY + 18)); label("End angle", CGPoint(x: box.midX, y: box.minY - 18))
                    label(guide.values["Width"] == nil ? "Line width" : "Width", CGPoint(x: box.maxX + 30, y: box.maxY))
                case "Text", "Parameter", "Designator", "Net Label", "Net label":
                    let point = CGPoint(x: box.minX + CGFloat(guide.justification % 3) * box.width / 2, y: box.maxY - CGFloat(guide.justification / 3) * box.height / 2)
                    var rotated = graphics
                    rotated.translateBy(x: point.x, y: point.y); rotated.rotate(by: .degrees(-guide.angle))
                    rotated.draw(Text(String((guide.values["Text"] ?? "Abc").prefix(20))).font(.system(size: 28)).foregroundStyle(.tint), at: .zero, anchor: UnitPoint(x: CGFloat(guide.justification % 3) / 2, y: 1 - CGFloat(guide.justification / 3) / 2))
                    line(CGPoint(x: point.x - 8, y: point.y), CGPoint(x: point.x + 8, y: point.y))
                    line(CGPoint(x: point.x, y: point.y - 8), CGPoint(x: point.x, y: point.y + 8))
                    label("Justification", CGPoint(x: box.midX, y: box.maxY + 25))
                    label(guide.values["Rotation"] == nil ? "Orientation" : "Rotation", CGPoint(x: box.midX, y: box.minY - 20))
                case "Part":
                    graphics.draw(Text(guide.values["Library reference"].flatMap { $0.isEmpty ? nil : $0 } ?? "Part").font(.system(size: 24)).foregroundStyle(.primary), at: center)
                case "Polygon", "Polyline", "Bezier", "Region", "Wire", "Bus", "Signal Harness", "Signal harness":
                    if case let .node(node) = object.primitive, case let .path(points, closed) = node.content, !points.isEmpty {
                        let xs = points.map { Double($0.x) }, ys = points.map { Double($0.y) }
                        let minX = xs.min() ?? 0, minY = ys.min() ?? 0
                        let width = max(1, (xs.max() ?? 0) - minX), height = max(1, (ys.max() ?? 0) - minY)
                        let fit = min(box.width / width, box.height / height)
                        path.addLines(points.map { CGPoint(x: box.midX + (Double($0.x) - minX - width / 2) * fit, y: box.midY - (Double($0.y) - minY - height / 2) * fit) })
                        if closed { path.closeSubpath() }
                        graphics.stroke(path, with: .color(.accentColor), lineWidth: 3)
                    } else { graphics.draw(Text(guide.kind).font(.caption), at: center) }
                default:
                    if guide.kind == "Ellipse" || guide.kind == "Via" || guide.kind == "Pad" && guide.shape == 1 {
                        path.addEllipse(in: box)
                    } else if guide.kind == "Pad" && guide.shape == 3 {
                        let inset: CGFloat = 18
                        let points = [CGPoint(x: box.minX + inset,y: box.minY),CGPoint(x: box.maxX - inset,y: box.minY),CGPoint(x: box.maxX,y: box.minY + inset),CGPoint(x: box.maxX,y: box.maxY - inset),CGPoint(x: box.maxX - inset,y: box.maxY),CGPoint(x: box.minX + inset,y: box.maxY),CGPoint(x: box.minX,y: box.maxY - inset),CGPoint(x: box.minX,y: box.minY + inset)]
                        path.addLines(points); path.closeSubpath()
                    } else {
                        path.addRoundedRect(in: box, cornerSize: CGSize(width: guide.rounded ? 18 : 0, height: guide.rounded ? 18 : 0))
                    }
                    graphics.stroke(path, with: .color(.accentColor), lineWidth: 3)
                    // The Image board's placeholder picture inside its frame.
                    if guide.kind == "Image" { var photo = graphics.resolve(Image(systemName: "photo")); photo.shading = .color(.secondary); graphics.draw(photo, in: box.insetBy(dx: 80, dy: 25)) }
                    if guide.hole {
                        graphics.stroke(Path(ellipseIn: CGRect(x: center.x - 18, y: center.y - 18, width: 36, height: 36)), with: .color(.primary), lineWidth: 2)
                        line(center, CGPoint(x: box.maxX + 20, y: box.minY)); label("Hole size", CGPoint(x: box.maxX + 30, y: box.minY - 12))
                    }
                    horizontal(guide.kind == "Via" ? "Diameter" : guide.kind == "Pad" ? "Size X" : "Width")
                    if guide.kind != "Via" { vertical(guide.kind == "Pad" ? "Size Y" : "Height") }
                    if guide.rounded {
                        line(CGPoint(x: box.maxX - 18, y: box.minY + 18), CGPoint(x: box.maxX + 20, y: box.minY - 12))
                        label(guide.kind == "Pad" ? "Corner radius" : "Corner X radius", CGPoint(x: box.maxX + 25, y: box.minY - 22))
                    }
                    if guide.kind == "Pad" { label("Shape", CGPoint(x: box.midX, y: box.minY - 22)) }
                }
            }.frame(height: 100)
                // The boards' preview well: 100 pt, radius 8, a dotted 10 pt grid on a warm white.
                .background {
                    Canvas { graphics, size in
                        graphics.fill(Path(CGRect(origin: .zero, size: size)), with: .color(pcb ? Color(red: 0.075, green: 0.09, blue: 0.082) : Color(red: 0.988, green: 0.988, blue: 0.98)))
                        for x in stride(from: 5.0, to: size.width, by: 10) {
                            for y in stride(from: 5.0, to: size.height, by: 10) {
                                graphics.fill(Path(ellipseIn: CGRect(x: x - 0.6, y: y - 0.6, width: 1.2, height: 1.2)), with: .color(pcb ? .white.opacity(0.12) : .black.opacity(0.12)))
                            }
                        }
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.black.opacity(pcb ? 0.25 : 0.1)))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(guide.kind + ". " + LibraryProperties.dimensionGuide(object).compactMap { key in guide.values[key].map { key + ": " + $0 } }.joined(separator: ", "))
                .environment(\.colorScheme, pcb ? .dark : .light)
                .accessibilityIdentifier("property-dimension-guide")
        }
    }
}
