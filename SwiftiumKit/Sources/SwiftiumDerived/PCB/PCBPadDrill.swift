import SwiftiumModel

/// Shared drill policy for holed pads (B65): 3D and NC drill output drill every pad hole through the whole
/// stack, plated by the pad's flag, except mechanical-layer pads.
enum PCBPadDrill {
    /// TI's holed mechanical pads are absent from native NC drill output. Single-layer copper and other non-mechanical pads
    /// drill like Multi-Layer ones, as the scene draws their hole.
    static func isMechanical(_ layer: PcbLayer) -> Bool { (0x01020000...0x0102FFFF).contains(layer.rawValue) }

    /// A via's copper span as ordered stack positions, or nil (drilled through the whole stack, as the 3D view draws it)
    /// when an end layer is absent from the decoded stack.
    static func viaSpan(_ via: Via, position: (PcbLayer) -> Int?) -> ClosedRange<Int>? {
        guard let a = position(via.startLayer), let b = position(via.endLayer) else { return nil }
        return min(a, b)...max(a, b)
    }
}
