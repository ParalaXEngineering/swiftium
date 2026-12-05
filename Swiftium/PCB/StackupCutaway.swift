import Foundation
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import SwiftUI

extension Path {
    init(polygon points: [CGPoint]) { self.init(StackupCutawayGeometry.polygon(points)) }
}

/// The Layers page's cut-away of the stack (owner board StackupIso, couches): a stepped isometric view, a flat section or a 1:1
/// section, with labelled copper; a tap on a slab or label selects its row, shared with the table.
struct StackupCutaway: View {
    let stack: PcbLayerStack
    @Binding var selection: PcbLayerStack.Layer.ID?
    @Binding var mode: StackupCutawayGeometry.Mode
    let unit: LengthUnit
    /// The Impedances page's selected profile row.
    var overlay: StackupCutawayGeometry.Overlay?
    /// The Drills page's selected via type.
    var via: StackupCutawayGeometry.ViaOverlay?

    var body: some View {
        let facts = StackupLayerFacts(stack: stack)
        VStack(spacing: 0) {
            // The 3D / Section / 1:1 choice is the window toolbar's (`EditorShell.tabViews`).
            canvas(facts)
        }
        .background(LinearGradient(colors: [Inspector.dynamic(0xFAFBFC, 0x232326), Inspector.dynamic(0xEEF1F4, 0x1A1A1C)], startPoint: .top, endPoint: .bottom))
        .clipped()
    }

    private func canvas(_ facts: StackupLayerFacts) -> some View {
        GeometryReader { size in
            let geometry = StackupCutawayGeometry(layers: stack.layers, mode: mode, size: size.size, selected: selection, overlay: overlay, via: via)
            let labels = Dictionary(stack.layers.map { ($0.id, facts.label($0) + (geometry.references.contains($0.id) ? " · ref." : "")) }) { first, _ in first }
            Canvas { context, _ in Self.draw(geometry, labels: labels, selected: selection, in: &context) }
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { point in if let id = geometry.layer(at: point) { selection = id } }
                .accessibilityLabel("Stack cut-away, \(mode == .iso ? "3D" : mode == .section ? "section" : "true scale")")
                .accessibilityChildren {
                    ZStack(alignment: .topLeading) {
                        ForEach(Array(zip(stack.layers, geometry.slabs).enumerated()), id: \.offset) { i, pair in
                            let (layer, slab) = pair, frame = slab.frame
                            Rectangle().frame(width: max(frame.width, 1), height: max(frame.height, 1)).offset(x: frame.minX, y: frame.minY)
                                .accessibilityElement()
                                .accessibilityLabel("\(facts.label(layer)), \(layer.kind.rawValue), \(layer.thicknessTicks.map { PropertyFormat.length($0, unit) } ?? "no thickness")")
                                .accessibilityAddTraits(layer.id == selection ? [.isButton, .isSelected] : .isButton)
                                .accessibilityAction { selection = layer.id }
                                .accessibilityIdentifier("stack-cutaway-layer-\(i)")
                        }
                    }
                    .frame(width: size.size.width, height: size.size.height, alignment: .topLeading)
                }
            if geometry.thinCopper > 0 {
                Text("At true scale \(geometry.thinCopper) copper layer\(geometry.thinCopper == 1 ? " is" : "s are") under 1 pt; pick them by label or in the table.")
                    .font(.system(size: 11)).foregroundStyle(Inspector.label).padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .accessibilityIdentifier("stack-cutaway-thin")
            }
        }
    }

    /// Draws the slabs (bottom first, so upper rows cover what they hide), the selected slab's outline and the labels.
    nonisolated static func draw(_ g: StackupCutawayGeometry, labels: [PcbLayerStack.Layer.ID: String], selected: PcbLayerStack.Layer.ID?, in context: inout GraphicsContext) {
        let edge = Color.black.opacity(0.18)
        for slab in g.slabs.reversed() {
            for (f, face) in slab.faces.enumerated() {
                let path = Path(polygon: face)
                context.fill(path, with: .color(shade(slab.kind == .signal ? 0x86C9A2 : material(slab.kind), f)))
                context.stroke(path, with: .color(edge), lineWidth: 0.6)
            }
            for (t, trace) in slab.traces.enumerated() { context.fill(Path(polygon: trace), with: .color(shade(copperFaces[g.mode == .iso ? t % 2 : 0], 0))) }
            if slab.id == selected {
                for face in slab.faces { context.stroke(Path(polygon: face), with: .color(Inspector.accent), style: StrokeStyle(lineWidth: 2, lineJoin: .round)) }
            }
        }
        // The overlay: the profile's trace(s), dimension lines to the references, then the value pills.
        for trace in g.overlayTraces {
            context.fill(Path(polygon: trace), with: .color(shade(0xF4BE72, 0)))
            context.stroke(Path(polygon: trace), with: .color(Inspector.accent), lineWidth: 1)
        }
        // A via type: the drilled barrel (dark, plated edges), then its pads.
        if let barrel = g.barrel {
            context.fill(Path(polygon: barrel), with: .color(Color(red: 0.24, green: 0.24, blue: 0.26)))
            context.stroke(Path(polygon: barrel), with: .color(shade(0xE2A25A, 1)), lineWidth: 1.5)
        }
        for pad in g.viaPads {
            context.fill(Path(polygon: pad), with: .color(shade(0xF4BE72, 0)))
            context.stroke(Path(polygon: pad), with: .color(Inspector.accent), lineWidth: 1)
        }
        for line in g.dimensions {
            var path = Path(); path.addLines(line)
            for end in line { path.move(to: CGPoint(x: end.x - 4, y: end.y)); path.addLine(to: CGPoint(x: end.x + 4, y: end.y)) }
            context.stroke(path, with: .color(Inspector.accent), lineWidth: 1)
        }
        for pill in g.pills {
            let text = context.resolve(Text(pill.text).font(.system(size: 9, weight: .semibold, design: .monospaced)).foregroundStyle(Color.white))
            let size = text.measure(in: CGSize(width: 200, height: 30)), r = CGRect(x: pill.centre.x - size.width / 2 - 5, y: pill.centre.y - 7, width: size.width + 10, height: 14)
            context.fill(Path(roundedRect: r, cornerRadius: 7), with: .color(Inspector.accent))
            context.draw(text, at: pill.centre)
        }
        for label in g.labels {
            let on = label.id == selected, reference = g.references.contains(label.id)
            var leader = Path(); leader.move(to: label.anchor); leader.addLine(to: label.pill)
            context.stroke(leader, with: .color(Inspector.label.opacity(0.7)), style: StrokeStyle(lineWidth: 0.8, dash: [2, 2]))
            let text = context.resolve(Text(labels[label.id] ?? "").font(.system(size: 10, weight: .semibold)).foregroundStyle(on || reference ? Color.white : Inspector.text))
            let width = min(text.measure(in: CGSize(width: 400, height: 40)).width + 14, StackupCutawayGeometry.labelColumn - StackupCutawayGeometry.leader)
            let pill = Path(roundedRect: CGRect(x: label.pill.x, y: label.pill.y - StackupCutawayGeometry.pillHeight / 2, width: width, height: StackupCutawayGeometry.pillHeight), cornerRadius: 6)
            context.fill(pill, with: .color(on ? Inspector.accent : reference ? referenceFill : Inspector.field))
            context.stroke(pill, with: .color(Inspector.fieldBorder), lineWidth: 0.6)
            context.draw(text, in: CGRect(x: label.pill.x + 7, y: label.pill.y - 7, width: width - 14, height: 14))
        }
    }

    /// Copper stripes: top and front face (a 3D stripe is a top then a front face).
    nonisolated static let copperFaces: [UInt32] = [0xE9AC5F, 0xD08D43]

    /// A reference copper label's fill (teal, as on the board).
    nonisolated static let referenceFill = Inspector.dynamic(0x1E8A8A, 0x2FA7A7)

    /// The board's material colours (top face): copper, prepreg light green, core darker, other dielectrics grey-green, mask,
    /// overlay and paste. Physical colours, the same in dark mode.
    nonisolated static func material(_ kind: PcbLayerStack.Kind) -> UInt32 {
        switch kind {
        case .signal, .plane: 0xE2A25A
        case .prepreg: 0x86C9A2
        case .core: 0x5DAE80
        case .dielectric, .other: 0xA9C2B1
        case .solderMask: 0x2F7A4A
        case .overlay: 0xEDEDE8
        case .paste: 0xB5B8BD
        }
    }

    /// A face of a slab in `rgb`: the top as is, the front and side darker.
    nonisolated static func shade(_ rgb: UInt32, _ face: Int) -> Color {
        let k = [1, 0.86, 0.74][min(face, 2)]
        return Color(red: Double(rgb >> 16 & 0xFF) / 255 * k, green: Double(rgb >> 8 & 0xFF) / 255 * k, blue: Double(rgb & 0xFF) / 255 * k)
    }
}
