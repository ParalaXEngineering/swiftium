import SwiftiumDerived
import SwiftiumModel

/// A rule violation marked on the PCB tab (Rule Editor > Show on Board, the live check, a drag's preview): a dashed ring around
/// `location` and, when `label` is set, a red pill beside it with the measured against required values. Drawn as guide objects
/// (constant size on screen), so the board's scene is not touched.
public struct ViolationMarker: Equatable, Sendable {
    public var location: ScenePoint
    public var label: String?
    /// The marked objects (`Violation.objects`): a new board version keeps a Show on Board marker while they are all unchanged.
    public var objects: [ObjectRef]
    /// The violation's key (rule position, layer, primitives); nil for a marker made without one.
    public var key: PcbRuleCheck.Violation.Key?
    /// The rule's `RULEKIND` (live markers): the bubbles' family colour, badge and short flag (drc-view U2); empty when unknown.
    public var kind: String
    public init(location: ScenePoint, label: String? = nil, objects: [ObjectRef] = [], key: PcbRuleCheck.Violation.Key? = nil, kind: String = "") {
        self.location = location; self.label = label; self.objects = objects; self.key = key; self.kind = kind
    }
    public init(_ violation: PcbRuleCheck.Violation, label: String? = nil, kind: String = "") {
        self.init(location: violation.location, label: label, objects: violation.objects, key: violation.key, kind: kind)
    }

    /// The live state's markers by key, in key order, without those whose primitives are pieces of a pour in `stale` (Q2: a
    /// pour that needs a repour keeps its violations in the state; its badge, DF-820, says why they are hidden). Pure.
    public static func live(_ violations: some Collection<PcbRuleCheck.Violation>, on board: Board, hiding stale: Set<PolygonID>) -> [ViolationMarker] {
        liveViolations(violations, on: board, hiding: stale).map { ViolationMarker($0) }
    }
    /// The violations `live` marks, in its order: the Rule Violations list (drc-view) is built from these, so its total is the
    /// status bar's count. Pure.
    public static func liveViolations(_ violations: some Collection<PcbRuleCheck.Violation>, on board: Board, hiding stale: Set<PolygonID>) -> [PcbRuleCheck.Violation] {
        let headers = board.primitiveTables.map(\.table.header)
        func onStalePour(_ ref: PrimitiveRef?) -> Bool {
            guard !stale.isEmpty, let ref, Int(ref.kind.rawValue) < headers.count else { return false }
            let h = headers[Int(ref.kind.rawValue)], s = Int(ref.slot)
            return s < h.polygon.count && h.polygon[s] != .max && PolygonID(board.document, h.polygon[s]).map(stale.contains) == true
        }
        // A polygon kind's key (UnpouredPolygon) names the polygon itself: hidden while it needs a repour.
        func stalePolygon(_ slot: UInt32?) -> Bool { slot.flatMap { PolygonID(board.document, $0) }.map(stale.contains) == true }
        return violations.filter { !onStalePour($0.key.a) && !onStalePour($0.key.b) && !stalePolygon($0.key.polygon) }
            .sorted { ($0.key.rule, $0.key.a, $0.key.b ?? $0.key.a, $0.key.polygon ?? 0, $0.key.net ?? 0) < ($1.key.rule, $1.key.a, $1.key.b ?? $1.key.a, $1.key.polygon ?? 0, $1.key.net ?? 0) }
    }

    /// drc-view: a rule kind's family (its colour in the Rule Violations list, the strip's badge and lane U2's bubbles).
    public enum Family: String, Sendable, CaseIterable {
        case copper, connection, fabrication, routing
        /// The mockup's FAM colours: #FF5A6E, #F5D547, #B48CFF, #FFA53D.
        public var color: SceneColor {
            switch self {
            case .copper: SceneColor(red: 1, green: 0.353, blue: 0.431)
            case .connection: SceneColor(red: 0.961, green: 0.835, blue: 0.278)
            case .fabrication: SceneColor(red: 0.706, green: 0.549, blue: 1)
            case .routing: SceneColor(red: 1, green: 0.647, blue: 0.239)
            }
        }
        static let copperKinds: Set = ["clearance", "shortcircuit", "creepage", "planeclearance", "powerplaneclearance", "zaxisclearance"]
        static let connectionKinds: Set = ["unroutednet", "netantennae", "polygonconnect", "unpouredpolygon", "unconnectedpin", "planeconnect"]
        static let routingKinds: Set = ["width", "routingvias", "routingviastyle", "layerpairs", "routinglayers", "length", "maxminlength", "matchedlengths",
                                        "diffpairsrouting", "differentialpairsrouting", "acuteangle", "routingcorners", "routingtopology"]
        /// A `RULEKIND`, ignoring case; every other kind (holes, mask, silk, outline, SMD, placement, an unknown one) is fabrication.
        public init(kind: String) {
            let k = kind.lowercased()
            self = Self.copperKinds.contains(k) ? .copper : Self.connectionKinds.contains(k) ? .connection : Self.routingKinds.contains(k) ? .routing : .fabrication
        }
    }
    /// The 1-3 letter badge of a rule kind: the mockup's (CL, SC, HH, NA, UR, W, SM), else the kind's capitals (at most 3), else
    /// its first two letters, "?" for an empty kind.
    public static func badge(kind: String) -> String {
        let named = ["clearance": "CL", "shortcircuit": "SC", "holetoholeclearance": "HH", "netantennae": "NA", "unroutednet": "UR", "width": "W",
                     "silktosoldermaskclearance": "SM"]
        if let b = named[kind.lowercased()] { return b }
        let capitals = String(kind.filter(\.isUppercase).prefix(3))
        return !capitals.isEmpty ? capitals : kind.isEmpty ? "?" : String(kind.prefix(2)).uppercased()
    }

    /// Ratsnest lines (`PcbConnectivity.ratsnest`) as one-point pixel-sized guide lines, `scale` device pixels per point.
    static let ratsnestColor = SceneColor(red: 0.95, green: 0.95, blue: 0.4)
    public static func ratsnestObjects(_ lines: [PcbConnectivity.Line], document: DocumentID, scale: Double = 1) -> [PCBSceneObject] {
        let identity = SceneIdentity.schematic(.init(document, 0)!)
        return lines.map {
            var line = PCBSceneObject(identity: identity, layer: .schematic, geometry: .track(start: $0.from, end: $0.to, width: scale), color: ratsnestColor)
            line.pixelSized = true; return line
        }
    }

    /// Sizes in view points; colours from the DRC results artboard (ring #FF5A6E, pill #D7263D, white text).
    static let ringRadius = 14.0, dashes = 12, solidAbove = 200, pillHeight = 16.0, textHeight = 10.0
    static let ring = SceneColor(red: 1, green: 0.353, blue: 0.431), pill = SceneColor(red: 0.843, green: 0.149, blue: 0.239)

    /// `unit` is world ticks per view point, `scale` device pixels per point. Per marker: the ring dashes (pixel-sized, they
    /// hold at any zoom), then its pill and the text over it (placed beside the ring in points: a zoom sets them again).
    public static func objects(_ markers: [ViolationMarker], document: DocumentID, unit: Double, scale: Double = 1) -> [PCBSceneObject] {
        let identity = SceneIdentity.schematic(.init(document, 0)!)
        var out: [PCBSceneObject] = []
        // DF-1108 ponytail: above `solidAbove` markers each ring is one full-circle arc, not 12 dashes (12x fewer objects to encode
        // when thousands of live markers change); dashed again below it. Per-ring dash gaps are not worth 75,000 objects.
        let solid = markers.count > solidAbove
        out.reserveCapacity(markers.count * (solid ? 1 : dashes))
        for m in markers {
            let c = m.location
            if solid {
                var ringArc = PCBSceneObject(identity: identity, layer: .schematic, geometry: .arc(center: c, radius: ringRadius * scale, startAngle: 0, endAngle: 360, width: 2 * scale), color: ring)
                ringArc.pixelSized = true; out.append(ringArc)
            }
            for i in 0..<(solid ? 0 : dashes) {
                let a = Double(i) * 360 / Double(dashes)
                var dash = PCBSceneObject(identity: identity, layer: .schematic, geometry: .arc(center: c, radius: ringRadius * scale, startAngle: a, endAngle: a + 360 / Double(dashes) * 0.55, width: 2 * scale), color: ring)
                dash.pixelSized = true; out.append(dash)
            }
            guard let label = m.label else { continue }
            out += pillObjects(label, x: c.x + (ringRadius + 4) * unit, y: c.y + (ringRadius + 4) * unit, unit: unit, color: pill, identity: identity)
        }
        return out
    }

    /// The stale-pour badge (DF-820), amber: one "Needs repour" pill per pour, starting at the given outline corner.
    static let badge = SceneColor(red: 0.85, green: 0.55, blue: 0.1)
    public static func repourBadges(_ corners: [ScenePoint], document: DocumentID, unit: Double) -> [PCBSceneObject] {
        let identity = SceneIdentity.schematic(.init(document, 0)!)
        return corners.flatMap { pillObjects("Needs repour", x: $0.x, y: $0.y, unit: unit, color: badge, identity: identity) }
    }

    /// A pill with white `label` over it, its left end at (`x`, `y`).
    static func pillObjects(_ label: String, x: Double, y: Double, unit: Double, color: SceneColor, identity: SceneIdentity) -> [PCBSceneObject] {
        // ponytail: width from the character count; measured text widths if a font ever makes this look off.
        let width = (Double(label.count) * 6 + 12) * unit
        let text = SceneText(anchor: .init(x: x + width / 2, y: y), height: textHeight * unit, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: label, justification: 4)
        return [.init(identity: identity, layer: .schematic, geometry: .track(start: .init(x: x + pillHeight / 2 * unit, y: y), end: .init(x: x + width - pillHeight / 2 * unit, y: y), width: pillHeight * unit), color: color),
                .init(identity: identity, layer: .schematic, geometry: .text(text), color: SceneColor(red: 1, green: 1, blue: 1))]
    }
}
