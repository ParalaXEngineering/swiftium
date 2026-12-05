// Synthetic boards for the speed and rendering gates (dev plan P2.7, Rendering 12 criterion 1).
// Every row is generated (no source bytes); the same scale and seed give the same rows.
import Foundation

/// Size of a synthetic board: live primitives over every primitive table, and plain outline
/// points of its pours (the contours of the region table, holes included).
public struct SyntheticScale: Hashable, Sendable {
    public var primitives: Int
    public var pourPoints: Int

    /// `pourPoints` is split evenly over `Board.syntheticLayers`: a multiple of 50, at least 64
    /// per layer. `primitives` must leave room for the fixed shares (`Board.synthetic`).
    public init(primitives: Int, pourPoints: Int) {
        precondition(pourPoints % 50 == 0 && pourPoints / 50 >= 64, "pour points: a multiple of 50, at least 3,200")
        self.primitives = primitives
        self.pourPoints = pourPoints
    }

    public static let k100 = SyntheticScale(primitives: 100_000, pourPoints: 2_000_000)
    public static let m1 = SyntheticScale(primitives: 1_000_000, pourPoints: 20_000_000)
}

extension Board {
    /// The 50 layers every synthetic board pours and routes on: Top, Mid 1-30, Bottom, the top
    /// and bottom overlay, paste and solder layers, Mechanical 1-12.
    public static let syntheticLayers: [(layer: PcbLayer, name: String)] =
        [(PcbLayer(0x0100_0001), "Top Layer")]
        + (1...30).map { (PcbLayer(0x0100_0001 + UInt32($0)), "Mid-Layer \($0)") }
        + [(PcbLayer(0x0100_FFFF), "Bottom Layer")]
        + zip(6...11, ["Top Overlay", "Bottom Overlay", "Top Paste", "Bottom Paste", "Top Solder", "Bottom Solder"])
            .map { (PcbLayer(0x0103_0000 + UInt32($0)), $1) }
        + (1...12).map { (PcbLayer(0x0102_0000 + UInt32($0)), "Mechanical \($0)") }

    /// Vias and through-hole objects: Multi-Layer.
    public static let syntheticMultiLayer = PcbLayer(0x0103_000F)
    /// The board is `0...syntheticWidth` x `0...syntheticHeight` ticks (4000 x 3000 mil) at
    /// every scale, so the bigger scale is denser.
    public static let syntheticWidth: Int64 = 40_000_000, syntheticHeight: Int64 = 30_000_000
    /// Pours stay this far inside the board edge.
    public static let syntheticPullback: Int64 = 100_000

    /// A board of `scale`: on each of the 50 `syntheticLayers` one solid pour (a region with
    /// its polygon, net GND) covering the board up to the pullback, with a 16-point clearance
    /// hole around every via (points at 1/1024 tick, so most are fractional); vias on a
    /// jittered grid; tracks as random 8-segment routes at 45-degree angles (4-20 mil wide,
    /// they overlap each other and the pours); arcs; SMD pads on Top and Bottom; fills; texts
    /// on the overlays. Shares of `scale.primitives`: 2% pads, 5% arcs, 0.5% fills, 0.5% texts,
    /// one via per hole, 50 regions, tracks the rest. 256 nets; no components.
    public static func synthetic(_ scale: SyntheticScale, seed: UInt64 = 1, document: DocumentID = DocumentID())
        -> Board
    {
        var board = Board(document: document)
        var rng = SplitMix64(state: seed)
        let mil: Int64 = 10_000
        let (w, h, pull) = (syntheticWidth, syntheticHeight, syntheticPullback)
        func random(_ range: ClosedRange<Int64>) -> Int64 { Int64.random(in: range, using: &rng) }

        // Pour points per layer = outline + 16 per hole, the outline taking 64 to 79 points.
        let perLayer = scale.pourPoints / syntheticLayers.count
        let outlinePoints = 64 + (perLayer - 64) % 16
        let holeCount = (perLayer - outlinePoints) / 16
        let (pads, arcs, fills, texts) = (scale.primitives / 50, scale.primitives / 20, scale.primitives / 200, scale.primitives / 200)
        let tracks = scale.primitives - syntheticLayers.count - holeCount - pads - arcs - fills - texts
        precondition(tracks >= 0, "too few primitives for \(holeCount) vias")

        let nets = (0..<256).map { board.nets.append(Net(name: $0 == 0 ? "GND" : "N\($0)")) }
        for (position, (layer, name)) in syntheticLayers.enumerated() {
            board.layers.append(BoardLayer(
                layer: layer, name: name, stackPosition: position < 32 ? position : nil,
                mechanicalEnabled: layer.rawValue >> 16 == 0x0102))
        }
        board.layers.append(BoardLayer(layer: syntheticMultiLayer, name: "Multi-Layer"))
        func header(_ layer: PcbLayer) -> PrimitiveHeader {
            PrimitiveHeader(layer: layer, net: nets[Int(random(0...255))])
        }

        // Holes and vias on a jittered grid: neighbours stay 0.7 cell apart, holes 0.6 wide.
        let (x0, y0, x1, y1) = (pull, pull, w - pull, h - pull)
        let columns = max(1, Int((Double(holeCount) * Double(x1 - x0) / Double(y1 - y0)).squareRoot().rounded(.up)))
        let rows = (holeCount + columns - 1) / max(1, columns)
        let cell = min((x1 - x0) / Int64(columns), (y1 - y0) / Int64(max(1, rows)))
        let radius = Double(cell) * 0.3, jitter = cell * 15 / 100
        let centres = (0..<holeCount).map { i in
            (x0 + (x1 - x0) * Int64(2 * (i % columns) + 1) / Int64(2 * columns) + random(-jitter...jitter),
             y0 + (y1 - y0) * Int64(2 * (i / columns) + 1) / Int64(2 * rows) + random(-jitter...jitter))
        }
        // Hole vertex offsets in 2^-64 tick units, rounded to 1/1024 tick.
        let offsets = (0..<16).map { k in
            let angle = Double(k) * .pi / 8
            return (Int128((radius * cos(angle) * 1024).rounded()) << 54, Int128((radius * sin(angle) * 1024).rounded()) << 54)
        }
        let corners = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]
        for (layer, name) in syntheticLayers {
            let polygon = board.polygons.append(Polygon(
                layer: layer, net: nets[0], name: "Pour \(name)", isSplitPlane: false, hatchStyle: "Solid",
                trackWidth: 10 * mil, shelved: false,
                outline: board.shapeOutlines.append(corners.map { ShapeVertex(x: $0.0, y: $0.1) })))
            var outline: [ContourPoint] = []
            outline.reserveCapacity(outlinePoints)
            for side in 0..<4 {
                let (a, b) = (corners[side], corners[(side + 1) % 4])
                let n = outlinePoints / 4 + (side < outlinePoints % 4 ? 1 : 0)
                for i in 0..<Int64(n) {
                    outline.append(ContourPoint(x: a.0 + (b.0 - a.0) * i / Int64(n), y: a.1 + (b.1 - a.1) * i / Int64(n)))
                }
            }
            let first = board.contours.append(outline)
            for (cx, cy) in centres {
                let (fx, fy) = (FractionalCoord(cx), FractionalCoord(cy))
                _ = board.contours.append(offsets.lazy.map { dx, dy in
                    var (x, y) = (fx, fy)
                    x.fixed += dx
                    y.fixed += dy
                    return ContourPoint(x: x, y: y)
                })
            }
            board.regions.append(Region(
                header: PrimitiveHeader(layer: layer, net: nets[0], polygon: polygon), kind: 0,
                contours: first..<first + 1 + UInt32(holeCount)))
        }
        let diameter = Int64(radius)
        for (x, y) in centres {
            board.vias.append(Via(
                header: header(syntheticMultiLayer), x: x, y: y, diameter: diameter, holeSize: diameter / 2,
                startLayer: syntheticLayers[0].layer, endLayer: syntheticLayers[31].layer))
        }

        // Routes: from a random point, 8 segments of 20-500 mil at multiples of 45 degrees, each
        // axis reflected at the board edge; route r on layer r mod 50.
        let widths: [Int64] = [4, 5, 6, 8, 10, 12, 20]
        var (route, x, y, width) = (-1, Int64(0), Int64(0), Int64(0))
        for i in 0..<tracks {
            if i % 8 == 0 {
                (route, x, y, width) = (route + 1, random(0...w), random(0...h), widths[Int(random(0...6))] * mil)
            }
            let length = random(20...500) * mil, direction = random(0...7)
            let diagonal = direction % 2 == 1 ? length * 7071 / 10000 : length
            var dx = [length, diagonal, 0, -diagonal, -length, -diagonal, 0, diagonal][Int(direction)]
            var dy = [0, diagonal, length, diagonal, 0, -diagonal, -length, -diagonal][Int(direction)]
            if !(0...w).contains(x + dx) { dx = -dx }
            if !(0...h).contains(y + dy) { dy = -dy }
            board.tracks.append(Track(
                header: header(syntheticLayers[route % syntheticLayers.count].layer), startX: x, startY: y,
                endX: x + dx, endY: y + dy, width: width))
            (x, y) = (x + dx, y + dy)
        }

        for i in 0..<arcs {
            let start = Double(random(0...7) * 45)
            board.arcs.append(Arc(
                header: header(syntheticLayers[i % syntheticLayers.count].layer), centerX: random(0...w),
                centerY: random(0...h), radius: random(10...100) * mil, startAngle: start,
                endAngle: (start + Double(random(1...8) * 45)).truncatingRemainder(dividingBy: 360), width: 6 * mil))
        }
        let shape = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 40 * mil)
        for i in 0..<pads {
            board.pads.append(Pad(
                header: header(syntheticLayers[i % 2 == 0 ? 0 : 31].layer), designator: "\(i % 2 + 1)",
                x: random(0...w), y: random(0...h), top: shape, middle: shape, bottom: shape, holeSize: 0,
                rotation: Double(random(0...1) * 90), plated: true, stackMode: 0))
        }
        for i in 0..<fills {
            let (fx, fy) = (random(0...w), random(0...h))
            board.fills.append(Fill(
                header: header(syntheticLayers[i % syntheticLayers.count].layer), x1: fx, y1: fy,
                x2: fx + random(10...200) * mil, y2: fy + random(10...200) * mil, rotation: Double(random(0...1) * 45)))
        }
        for i in 0..<texts {
            board.texts.append(PcbText(
                header: PrimitiveHeader(layer: syntheticLayers[32 + i % 2].layer), x: random(0...w), y: random(0...h),
                height: 40 * mil, strokeWidth: 6 * mil, rotation: 0, mirrored: i % 2 == 1, kind: 0, font: "",
                text: "R\(i)"))
        }
        return board
    }
}

/// Seeded generator, so a scale and seed always give the same board.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
