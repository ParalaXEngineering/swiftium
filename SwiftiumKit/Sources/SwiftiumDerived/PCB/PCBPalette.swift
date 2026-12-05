import SwiftiumModel

/// The 2D PCB display colours (Settings > Display): layer colours by V7 layer id, background, selection, highlight and dim.
/// View state only: Altium does not store 2D layer colours in a PcbDoc. The 3D stackup keeps its
/// physical colours.
public enum PCBPalette: String, CaseIterable, Sendable {
    /// Altium's default 2D layer colours on black.
    case altium
    /// The same hues, softer and less saturated, on dark grey.
    case altiumSoft
    /// Board materials (`PCBMaterialColor`) on neutral dark grey: copper, gold mask openings, white overlay, opaque. With a
    /// board shape (`PCBRenderStyle.board`) the renderers compose the near side over the substrate under a mask tint.
    case realistic

    public var title: String { switch self { case .altium: "Altium"; case .altiumSoft: "Altium Soft"; case .realistic: "Realistic" } }

    /// Altium's default colour of a layer as 0xRRGGBB.
    public static func altiumRGB(_ layer: PcbLayer) -> UInt32 {
        let n = Int(layer.rawValue & 0xFFFF)
        switch layer.rawValue >> 16 {
        case 0x0100 where n == 1: return 0xFF0000
        case 0x0100 where n == 0xFFFF: return 0x0000FF
        // Mid-Layer 1 (ordinal 2) onwards; Mid-Layer 2+ cycle is a Guess (section 8).
        case 0x0100: return [0xBC8E00, 0x70DBFA, 0x00CC66, 0x9966FF, 0x00FFFF, 0x800080, 0xFF00FF, 0x808000][(max(n, 2) - 2) % 8]
        case 0x0101: return [0x008000, 0x800000, 0x800080, 0x008080][(max(n, 1) - 1) % 4]
        case 0x0102: return n == 16 ? 0x000000 : [0xFF00FF, 0x800080, 0x008000, 0x808000][(max(n, 1) - 1) % 4]
        case 0x0103:
            let fixed: [Int: UInt32] = [6: 0xFFFF00, 7: 0x808000, 8: 0x808080, 9: 0x800000, 10: 0x800080, 11: 0xFF00FF, 12: 0x800000,
                                        13: 0xFF00FF, 14: 0xFF002A, 15: 0xC0C0C0, 22: 0x009190, 23: 0x816200]
            return fixed[n] ?? 0xC0C0C0
        default: return 0xC0C0C0
        }
    }

    /// The layer's colour, 0...1 RGB.
    public func color(for layer: PcbLayer) -> SIMD3<Float> {
        if self == .realistic, let c = Self.realisticRGB(layer) { return c }
        let v = Self.altiumRGB(layer)
        let c = SIMD3<Float>(Float(v >> 16 & 0xFF), Float(v >> 8 & 0xFF), Float(v & 0xFF)) / 255
        guard self != .altium else { return c }
        // Toward its own grey (less saturated), then lifted off the dark grey background.
        let grey = (c.x * 0.299 + c.y * 0.587 + c.z * 0.114)
        return (c * 0.55 + grey * 0.45) * 0.75 + 0.2
    }

    /// Realistic: copper and Multi-Layer in copper, Top/Bottom Solder (the scene's mask openings) in ENIG gold, overlays white,
    /// drill holes as the background; nil for the other layers (Altium Soft's).
    static func realisticRGB(_ layer: PcbLayer) -> SIMD3<Float>? {
        func rgb(_ c: SceneColor) -> SIMD3<Float> { .init(c.red, c.green, c.blue) }
        switch layer.rawValue {
        case 0x0100_0000...0x0100_FFFF, PCBViewState.multiLayer.rawValue: return rgb(PCBMaterialColor.copper)
        case 0x0103_000A, 0x0103_000B: return .init(0.90, 0.74, 0.30)
        case 0x0103_0006, 0x0103_0007: return rgb(PCBMaterialColor.overlay)
        case PCBViewState.padHoles.rawValue, PCBViewState.viaHoles.rawValue: let b = PCBPalette.realistic.background; return .init(b.x, b.y, b.z)
        default: return nil
        }
    }
    /// The layer's own alpha: nil takes the display opacity (Altium palettes), 1 for every realistic layer (opaque materials).
    public func alpha(for layer: PcbLayer) -> Float? { self == .realistic ? 1 : nil }

    /// The layer's colour with its `alpha`, else `opacity`, as alpha.
    public func color(for layer: PcbLayer, opacity: Double) -> SIMD4<Float> {
        let c = color(for: layer)
        return .init(c.x, c.y, c.z, alpha(for: layer) ?? Float(opacity))
    }
    /// Realistic composition: the bare board (core material, opaque) and the solder mask tint over it (the 3D mask's alpha).
    public static let substrate = PCBMaterialColor.core.rgba
    public static let maskTint = SIMD4<Float>(PCBMaterialColor.solderMask.red, PCBMaterialColor.solderMask.green, PCBMaterialColor.solderMask.blue, PCBMaterialColor.maskAlpha)

    public var background: SIMD4<Float> {
        switch self { case .altium: .init(0, 0, 0, 1); case .altiumSoft: .init(0.15, 0.155, 0.165, 1); case .realistic: .init(0.12, 0.12, 0.12, 1) }
    }
    /// The canvas outside the board or sheet: a 75 % grey in every palette (the board then fills with `background`, so the outline reads).
    public static let canvasGrey = SIMD4<Float>(0.75, 0.75, 0.75, 1)
    /// Selected shapes are tinted with this (Altium's Selections colour, white), the component frame drawn in it.
    public var selection: SIMD3<Float> { self == .altium ? .init(1, 1, 1) : .init(0.9, 0.91, 0.93) }
    /// Net Probe tiles lift the net's layer colour toward this (Altium's Highlight colour, white).
    public var highlight: SIMD3<Float> { self == .altium ? .init(1, 1, 1) : .init(0.95, 0.95, 0.96) }
    /// Everything but a highlighted net or selected component fades toward this (straight RGBA over the board).
    public var dim: SIMD4<Float> { let b = background; return .init(b.x, b.y, b.z, self == .altium ? 0.75 : 0.7) }
}
