import Foundation
import CoreGraphics
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorPCB

@Suite struct StackupCutawayGeometryTests {
    private func layer(_ stack: PcbLayerStack, _ name: String) throws -> Layer { try #require(stack.layers.first { $0.name == name }) }

    @Test func geometryKeepsOrderStepsBackAndKeepsCopperVisible() {
        let stack = sixLayers(), size = CGSize(width: 560, height: 520)
        let iso = StackupCutawayGeometry(layers: stack.layers, mode: .iso, size: size, selected: nil)
        #expect(iso.slabs.map(\.id) == stack.layers.map(\.id))
        // Each row steps forward: its top face's right corner lies right of and below the one above.
        for (upper, lower) in zip(iso.slabs, iso.slabs.dropFirst()) { #expect(lower.anchor.x > upper.anchor.x && lower.anchor.y > upper.anchor.y) }
        #expect(iso.slabs.allSatisfy { $0.faces.count == 3 })
        #expect(iso.slabs.filter(\.kind.isCopper).allSatisfy { abs($0.height - StackupCutawayGeometry.copperMinimum) < 1e-9 })
        // Dielectrics keep their thickness order above the minimum: the 7628 prepreg is the tallest.
        #expect(iso.slabs.max { $0.height < $1.height }?.id == 5)
        #expect(iso.slabs[3].height > iso.slabs[1].height)
        #expect(iso.slabs.filter { $0.kind == .signal }.allSatisfy { !$0.traces.isEmpty })
        #expect(iso.slabs.filter { $0.kind == .plane }.allSatisfy { $0.traces.isEmpty })
        // Everything fits the view, labels included.
        for slab in iso.slabs { #expect(CGRect(origin: .zero, size: size).contains(slab.frame)) }
        #expect(iso.labels.allSatisfy { $0.pill.x + StackupCutawayGeometry.labelColumn - StackupCutawayGeometry.leader <= size.width })
        // Six copper rows, all labelled when there is room; no label for an unselected dielectric.
        #expect(iso.labels.map(\.id) == stack.layers.filter(\.kind.isCopper).map(\.id))
        let section = StackupCutawayGeometry(layers: stack.layers, mode: .section, size: size, selected: 5)
        #expect(section.slabs.map(\.id) == stack.layers.map(\.id))
        #expect(zip(section.slabs, section.slabs.dropFirst()).allSatisfy { abs($0.0.frame.maxY - $0.1.frame.minY) < 1e-9 })
        #expect(section.labels.contains { $0.id == 5 })
        #expect(section.thinCopper == 0)
    }

    @Test func everySignalRowShowsTwoStripesInItsVisibleStrip() {
        for stack in [sixLayers(), manyLayerStack()] {
            let iso = StackupCutawayGeometry(layers: stack.layers, mode: .iso, size: CGSize(width: 560, height: 520), selected: nil)
            for (i, slab) in iso.slabs.enumerated() where slab.kind == .signal {
                // Two stripes, each a top and a front face; a top stripe's back edge starts right of the row above's top-face corner.
                #expect(slab.traces.count == 4)
                let edge = i > 0 ? iso.slabs[i - 1].anchor.x : -.infinity
                #expect(stride(from: 0, to: 4, by: 2).allSatisfy { slab.traces[$0][0].x >= edge - 1e-6 })
                #expect(slab.traces.allSatisfy { Self.inside($0, slab.frame) })
            }
        }
    }
    private static func inside(_ polygon: [CGPoint], _ frame: CGRect) -> Bool { polygon.allSatisfy { frame.insetBy(dx: -1e-6, dy: -1e-6).contains($0) } }

    @Test func trueScaleIsProportionalAndFlagsThinCopper() {
        let stack = sixLayers()
        let scale = StackupCutawayGeometry(layers: stack.layers, mode: .scale, size: CGSize(width: 560, height: 520), selected: nil)
        let total = scale.slabs.reduce(0) { $0 + $1.height }
        for (slab, layer) in zip(scale.slabs, stack.layers) {
            #expect(abs(slab.height / total - CGFloat(layer.thicknessTicks ?? 0) / CGFloat(stack.totalThicknessTicks)) < 1e-9)
        }
        #expect(scale.thinCopper == 0)
        let many = manyLayerStack()
        let small = StackupCutawayGeometry(layers: many.layers, mode: .scale, size: CGSize(width: 400, height: 160), selected: nil)
        #expect(small.thinCopper == 32)
        // 3D keeps copper at a point or more, even where the rows outnumber the view's points.
        let iso = StackupCutawayGeometry(layers: many.layers, mode: .iso, size: CGSize(width: 400, height: 160), selected: nil)
        #expect(iso.slabs.filter(\.kind.isCopper).allSatisfy { $0.height >= 1 })
        #expect(iso.thinCopper == 0)
    }

    @Test func labelsThinOnManyLayersKeepingTheSelectedAndOuterCopper() {
        let stack = manyLayerStack(), size = CGSize(width: 560, height: 520)
        let selected = stack.layers.first { $0.name == "In13" }!.id
        for mode in StackupCutawayGeometry.Mode.allCases {
            let g = StackupCutawayGeometry(layers: stack.layers, mode: mode, size: size, selected: selected)
            #expect(g.slabs.count == 65)
            #expect(g.labels.count < 32 && g.labels.count > 4, "\(mode): \(g.labels.count)")
            let ids = g.labels.map(\.id)
            #expect(ids.contains(selected) && ids.contains(stack.layers[1].id) && ids.contains(stack.layers[63].id))
            #expect(zip(g.labels, g.labels.dropFirst()).allSatisfy { $0.1.anchor.y - $0.0.anchor.y >= StackupCutawayGeometry.labelSpacing - 1e-9 })
        }
        // A selected dielectric is labelled too.
        let dielectric = StackupCutawayGeometry(layers: stack.layers, mode: .iso, size: size, selected: stack.layers[30].id)
        #expect(dielectric.labels.contains { $0.id == stack.layers[30].id })
    }

    @Test func tapsFindTheSlabOrItsLabel() {
        let stack = sixLayers(), size = CGSize(width: 560, height: 520)
        for mode in StackupCutawayGeometry.Mode.allCases {
            let g = StackupCutawayGeometry(layers: stack.layers, mode: mode, size: size, selected: nil)
            // The middle of each slab's front face (section: its rectangle) when it is thick enough to aim at.
            for slab in g.slabs where slab.height >= 3 {
                let face = slab.faces[mode == .iso ? 1 : 0], centre = CGPoint(x: face.map(\.x).reduce(0, +) / 4, y: face.map(\.y).reduce(0, +) / 4)
                #expect(g.layer(at: centre) == slab.id, "\(mode) \(slab.id)")
            }
            for label in g.labels { #expect(g.layer(at: CGPoint(x: label.pill.x + 10, y: label.pill.y)) == label.id) }
            #expect(g.layer(at: CGPoint(x: 1, y: 1)) == nil)
        }
    }

    /// The hit shapes are CGPaths with the non-zero winding rule (as SwiftUI's `Path.contains`): each 3D face holds its centre
    /// and not the points just past its bounds; a self-crossing outline keeps its doubly wound centre, which even-odd would drop.
    @Test func hitShapesHoldTheirInsideAndNotTheirOutside() {
        let g = StackupCutawayGeometry(layers: sixLayers().layers, mode: .iso, size: CGSize(width: 800, height: 600), selected: nil)
        for face in g.slabs.flatMap(\.faces) {
            let path = StackupCutawayGeometry.polygon(face), box = path.boundingBox
            let centre = CGPoint(x: face.map(\.x).reduce(0, +) / CGFloat(face.count), y: face.map(\.y).reduce(0, +) / CGFloat(face.count))
            #expect(path.contains(centre))
            #expect(!path.contains(CGPoint(x: box.maxX + 1, y: box.midY)) && !path.contains(CGPoint(x: box.minX - 1, y: box.minY - 1)))
        }
        let star = StackupCutawayGeometry.polygon([CGPoint(x: 50, y: 0), CGPoint(x: 79, y: 90), CGPoint(x: 2, y: 35), CGPoint(x: 98, y: 35), CGPoint(x: 21, y: 90)])
        #expect(star.contains(CGPoint(x: 50, y: 50)) && !star.contains(CGPoint(x: 50, y: 50), using: .evenOdd))
        #expect(!star.contains(CGPoint(x: 5, y: 5)))
    }
}

@Suite struct StackupOverlayTests {
    /// The design's L3 · In1 pair (W 0.11, S 0.15) between GND and PWR.
    private func overlay(gap: Double? = 0.15) -> StackupCutawayGeometry.Overlay {
        .init(layer: 4, width: 0.11, gap: gap, referenceAbove: 2, referenceBelow: 8, w: "0.11", s: gap == nil ? nil : "0.15", h1: "0.30", h2: "0.72")
    }

    @Test func pairOnItsSlabWithPillsDimensionsAndReferences() {
        let stack = sixLayers(), size = CGSize(width: 620, height: 520)
        let iso = StackupCutawayGeometry(layers: stack.layers, mode: .iso, size: size, selected: 4, overlay: overlay())
        // Two traces, each a top stripe and a front cut, on In1's slab, whose own decoration gives way.
        #expect(iso.overlayTraces.count == 4 && iso.slabs[4].traces.isEmpty && !iso.slabs[0].traces.isEmpty)
        let slab = iso.slabs[4].frame.insetBy(dx: -0.5, dy: -0.5)
        #expect(iso.overlayTraces.joined().allSatisfy { slab.contains($0) })
        #expect(iso.pills.map(\.text) == ["0.11", "0.15", "0.30", "0.72"])
        #expect(iso.dimensions.count == 2 && iso.references == [2, 8])
        #expect(Set(iso.labels.map(\.id)).isSuperset(of: [2, 4, 8]))
        // h1 runs from In1's top to GND's bottom, h2 from In1's bottom to PWR's top, on the stack's front-left edge.
        #expect(iso.dimensions[0][0].x == iso.dimensions[0][1].x && iso.dimensions[0][1].y < iso.dimensions[0][0].y && iso.dimensions[1][1].y > iso.dimensions[1][0].y)
        // Everything stays in the view, the h pills too.
        for pill in iso.pills { #expect(pill.centre.x > 10 && pill.centre.x < size.width && pill.centre.y > 0 && pill.centre.y < size.height) }
        let single = StackupCutawayGeometry(layers: stack.layers, mode: .iso, size: size, selected: 4, overlay: overlay(gap: nil))
        #expect(single.overlayTraces.count == 2 && single.pills.map(\.text) == ["0.11", "0.30", "0.72"])
        let none = StackupCutawayGeometry(layers: stack.layers, mode: .iso, size: size, selected: 4)
        #expect(none.overlayTraces.isEmpty && none.pills.isEmpty && none.dimensions.isEmpty && none.references.isEmpty)
    }

    @Test func sectionDrawsThePairAndOneToOneKeepsItsScale() {
        let stack = sixLayers(), size = CGSize(width: 620, height: 520)
        let section = StackupCutawayGeometry(layers: stack.layers, mode: .section, size: size, selected: 4, overlay: overlay())
        #expect(section.overlayTraces.count == 2)
        let slab = section.slabs[4].frame
        #expect(section.overlayTraces.joined().allSatisfy { slab.insetBy(dx: -0.01, dy: -0.01).contains($0) })
        // Not to scale: the pair spans 30 % of the section; W : S as saved.
        func width(_ t: [CGPoint]) -> CGFloat { t.map(\.x).max()! - t.map(\.x).min()! }
        let w = width(section.overlayTraces[0]), gap = section.overlayTraces[1].map(\.x).min()! - section.overlayTraces[0].map(\.x).max()!
        #expect(abs(w / gap - 0.11 / 0.15) < 1e-9)
        #expect(abs((2 * w + gap) - slab.width * 0.3) < 1e-6)
        // 1:1: the same points per mm as the thicknesses.
        let scale = StackupCutawayGeometry(layers: stack.layers, mode: .scale, size: size, selected: 4, overlay: overlay())
        let perMm = scale.slabs.reduce(0) { $0 + $1.height } / (CGFloat(stack.totalThicknessTicks) * 2.54e-6)
        #expect(abs(width(scale.overlayTraces[0]) - 0.11 * perMm) < 1e-6)
    }

    /// 1:1 keeps one scale: a 0.8 mm board whose 0.55 mm pair would not fit across at the height's scale shrinks as a whole,
    /// W, S and every thickness at the same points per mm.
    @Test func oneToOneShrinksTheWholeSectionToFitThePair() {
        func ticks(_ mm: Double) -> Int64 { Int64((mm / 2.54e-6).rounded()) }
        let layers = [row(0, "Top", .signal, ticks(0.035), id: 0x0100_0001), row(1, "Core", .core, ticks(0.73), "FR-4"), row(2, "Bottom", .plane, ticks(0.035), id: 0x0100_FFFF)]
        let o = StackupCutawayGeometry.Overlay(layer: 0, width: 0.2, gap: 0.15, referenceAbove: nil, referenceBelow: 2, w: "0.20", s: "0.15", h1: nil, h2: "0.73")
        let g = StackupCutawayGeometry(layers: layers, mode: .scale, size: CGSize(width: 380, height: 520), selected: 0, overlay: o)
        let perMm = g.slabs[1].height / 0.73
        func span(_ t: [CGPoint]) -> CGFloat { t.map(\.x).max()! - t.map(\.x).min()! }
        #expect(abs(span(g.overlayTraces[0]) - 0.2 * perMm) < 1e-3 && abs(span(g.overlayTraces[1]) - 0.2 * perMm) < 1e-3)
        #expect(abs((g.overlayTraces[1].map(\.x).min()! - g.overlayTraces[0].map(\.x).max()!) - 0.15 * perMm) < 1e-3)
        #expect(abs(g.slabs[0].height - 0.035 * perMm) < 1e-2)
        // The pair fits the section (90 % of its width).
        let section = g.slabs[0].frame
        #expect(g.overlayTraces.joined().allSatisfy { $0.x >= section.minX && $0.x <= section.maxX })
    }

    /// Selected and reference labels are always kept: on a 1.6 mm board at 1:1 in a short view Top and GND are a few points
    /// apart, and GND's pill moves down with its leader instead of disappearing.
    @Test func keptLabelsMoveApartInsteadOfDropping() {
        func ticks(_ mm: Double) -> Int64 { Int64((mm / 2.54e-6).rounded()) }
        let layers = [row(0, "Top", .signal, ticks(0.035), id: 0x0100_0001), row(1, "PP", .prepreg, ticks(0.1), "2116"),
                      row(2, "GND", .plane, ticks(0.035), id: 0x0101_0001), row(3, "Core", .core, ticks(1.395), "FR-4"),
                      row(4, "Bottom", .signal, ticks(0.035), id: 0x0100_FFFF)]
        let o = StackupCutawayGeometry.Overlay(layer: 0, width: 0.2, gap: nil, referenceAbove: nil, referenceBelow: 2, w: "0.20", s: nil, h1: nil, h2: "0.10")
        let g = StackupCutawayGeometry(layers: layers, mode: .scale, size: CGSize(width: 400, height: 200), selected: 0, overlay: o)
        let top = g.labels.first { $0.id == 0 }, gnd = g.labels.first { $0.id == 2 }
        #expect(top != nil && gnd != nil)
        if let top, let gnd {
            #expect(gnd.anchor.y - top.anchor.y < StackupCutawayGeometry.labelSpacing)
            #expect(gnd.pill.y - top.pill.y >= StackupCutawayGeometry.labelSpacing - 1e-9 && gnd.pill.y > gnd.anchor.y)
            #expect(g.layer(at: CGPoint(x: gnd.pill.x + 10, y: gnd.pill.y)) == 2)
        }
        #expect(zip(g.labels, g.labels.dropFirst()).allSatisfy { $0.1.pill.y - $0.0.pill.y >= StackupCutawayGeometry.labelSpacing - 1e-9 })
    }

    /// Kept labels pushed past the bottom move up together: thin inner layers at the bottom of a 400 x 200 1:1 view.
    @Test func keptLabelsStayInsideTheView() {
        func ticks(_ mm: Double) -> Int64 { Int64((mm / 2.54e-6).rounded()) }
        let kinds: [PcbLayerStack.Kind] = [.signal, .core, .plane, .prepreg, .signal, .prepreg, .signal]
        let layers = zip([0.035, 1.36, 0.035, 0.05, 0.035, 0.05, 0.035], kinds).enumerated().map { i, r in
            row(i, "R\(i)", r.1, ticks(r.0), id: r.1.isCopper ? 0x0100_0001 + UInt32(i) : nil)
        }
        let o = StackupCutawayGeometry.Overlay(layer: 4, width: 0.1, gap: nil, referenceAbove: 2, referenceBelow: 6, w: "0.10", s: nil, h1: "0.05", h2: "0.05")
        let size = CGSize(width: 400, height: 200)
        let g = StackupCutawayGeometry(layers: layers, mode: .scale, size: size, selected: 4, overlay: o)
        #expect(Set(g.labels.map(\.id)).isSuperset(of: [2, 4, 6]))
        let half = StackupCutawayGeometry.pillHeight / 2
        #expect(g.labels.allSatisfy { $0.pill.y >= half - 1e-9 && $0.pill.y <= size.height - half + 1e-9 }, "\(g.labels.map(\.pill.y))")
        #expect(zip(g.labels, g.labels.dropFirst()).allSatisfy { $0.1.pill.y - $0.0.pill.y >= StackupCutawayGeometry.labelSpacing - 1e-9 })
    }
}
