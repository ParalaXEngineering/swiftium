import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// The Impedances page for one profile (PE7, the owner's StackupIso board `impedance`): a row per copper layer, the selected
/// row's strip and its cut-away overlay. Z values are Swiftium's closed-form estimates (`PcbImpedanceDetail`); Altium's saved
/// solve is shown beside them as `altium`, never mixed in.
public struct ImpedanceTable {
    public typealias Pass = PcbImpedanceDetail.Pass
    public struct Row: Equatable, Identifiable {
        /// The copper row's `Layer.id`.
        public var id: PcbLayerStack.Layer.ID
        public var layerID: UInt32?
        public var name: String
        /// Spans the value columns: a plane, no row in this profile, a row not enabled.
        public var note: String?
        public var structure = ImpedanceFacts.none, references = ImpedanceFacts.none
        public var w = ImpedanceFacts.none, s = ImpedanceFacts.none
        /// Swiftium's estimate, ohms, and its pass mark against the target and tolerance.
        public var estimate = ImpedanceFacts.none, pass = Pass.unknown
        /// Altium's saved solve, ohms.
        public var altium = ImpedanceFacts.none
        public var detail: PcbImpedanceDetail?
        public var solution: PcbLayerStack.TraceSolution?
        public var routable: Bool { note == nil }
    }

    public let stack: PcbLayerStack
    public let index: Int
    public let profile: PcbLayerStack.ImpedanceProfile
    public let rows: [Row]
    private let facts: ImpedanceFacts

    public var differential: Bool { profile.isDifferential == true }

    public init(stack: PcbLayerStack, profile index: Int, locale: Locale = .current) {
        let profile = stack.impedanceProfiles[index], facts = ImpedanceFacts(stack: stack, rules: [], locale: locale), layers = StackupLayerFacts(stack: stack)
        let copper = stack.layers.filter(\.kind.isCopper)
        self.stack = stack; self.index = index; self.profile = profile; self.facts = facts
        func short(_ id: PcbLayerStack.Layer.ID?) -> String? { id.flatMap { id in copper.firstIndex { $0.id == id } }.map { "L\($0 + 1)" } }
        rows = copper.map { layer in
            var row = Row(id: layer.id, layerID: layer.layerID, name: layers.label(layer))
            let solution = layer.layerID.flatMap { id in profile.solutions.first { $0.layer?.rawValue == id } }
            if layer.kind == .plane { row.note = "plane · not routable"; return row }
            guard let solution, let id = layer.layerID else { row.note = "no row in this profile"; return row }
            if solution.enabled == false { row.note = "not enabled"; return row }
            let detail = PcbImpedanceDetail.detail(stack, profile: index, layer: id)
            row.solution = solution; row.detail = detail
            row.structure = Self.structureName(detail)
            let references = [short(detail.referenceAbove), short(detail.referenceBelow)].compactMap { $0 }
            row.references = references.isEmpty ? ImpedanceFacts.none : references.joined(separator: " / ")
            row.w = facts.mm(solution.widthTicks)
            row.s = profile.isDifferential == true ? facts.mm(solution.gapTicks) : ImpedanceFacts.none
            row.estimate = detail.impedance.map { facts.number($0, 1...1) } ?? ImpedanceFacts.none
            row.pass = PcbImpedanceDetail.pass(detail.impedance, target: profile.targetOhms, tolerance: profile.tolerancePercent)
            row.altium = solution.impedance.map { facts.number($0, 1...1) } ?? ImpedanceFacts.none
            return row
        }
    }

    /// The estimator's cross-section as the table names it; a pair is the same structure as one line.
    public static func structureName(_ detail: PcbImpedanceDetail) -> String {
        switch detail.structure {
        case "microstrip"?, "differential microstrip"?: "Microstrip"
        case "embedded microstrip"?: "Embedded microstrip"
        case "stripline"?: "Stripline"
        case "asymmetric stripline"?: "Asymmetric stripline"
        case "differential stripline"?:
            detail.h1 != nil && detail.h2 != nil && abs(detail.h1! - detail.h2!) < 1e-6 ? "Stripline" : "Asymmetric stripline"
        default: ImpedanceFacts.none
        }
    }

    public var title: String { facts.name(profile) }
    /// "Differential pair · one geometry per layer".
    public var kind: String { (differential ? "Differential pair" : "Single-ended") + " · one geometry per layer" }
    public var target: String { facts.target(profile) }
    public var note: String {
        (differential ? "Each routable layer has its own W and S, solved for the same target." : "Each routable layer has its own W, solved for the same target.")
            + " Z est. is Swiftium's estimate (closed-form) from the stack as it is now, not the saved solve (the Saved column)."
    }

    public func row(_ id: PcbLayerStack.Layer.ID?) -> Row? { rows.first { $0.id == id } }
    /// The first routable row: where the page starts.
    public var first: Row? { rows.first(where: \.routable) }

    /// The routable row after `id`, wrapping; nil when there is no other.
    public func next(after id: PcbLayerStack.Layer.ID?) -> PcbLayerStack.Layer.ID? {
        let routable = rows.filter(\.routable).map(\.id)
        guard routable.count > 1 || (routable.count == 1 && routable[0] != id) else { return nil }
        guard let i = routable.firstIndex(where: { $0 == id }) else { return routable.first }
        return routable[(i + 1) % routable.count]
    }

    /// "USB 90 Ω diff. · L3".
    public func heading(_ row: Row) -> String { "\(title) · \(row.name.components(separatedBy: " · ").first ?? row.name)" }
    /// "Asymmetric stripline · ref. L2 / L5".
    public func subtitle(_ row: Row) -> String { "\(row.structure) · ref. \(row.references)" }

    /// The cut-away overlay of a routable row with a saved width (not to scale but in 1:1).
    public func overlay(_ row: Row) -> StackupCutawayGeometry.Overlay? {
        guard row.routable, let width = row.solution?.widthTicks, width > 0 else { return nil }
        func mm(_ v: Double?) -> String? { v.map { facts.number($0, 2...2) } }
        let gap = differential ? row.solution?.gapTicks.flatMap { $0 > 0 ? Double($0) * 2.54e-6 : nil } : nil
        return .init(layer: row.id, width: Double(width) * 2.54e-6, gap: gap, referenceAbove: row.detail?.referenceAbove,
                     referenceBelow: row.detail?.referenceBelow, w: row.w, s: gap == nil ? nil : row.s, h1: mm(row.detail?.h1), h2: mm(row.detail?.h2))
    }

    /// The strip's facts for a routable row. `pairs`/`tracks`: the board's counts, nil while counting.
    public func items(_ row: Row, pairs: PcbStackFacts.PairRouting?, tracks: [UInt32: Int]?) -> [StackupLayerFacts.Item] {
        typealias Item = StackupLayerFacts.Item
        let none = ImpedanceFacts.none, d = row.detail
        let mark = [Pass.pass: " ✓", .fail: " ✗", .unknown: ""][row.pass] ?? ""
        let short = row.name.components(separatedBy: " · ").first ?? row.name
        var items = [Item(name: "Width W", value: row.w == none ? none : row.w + " mm")]
        if differential { items.append(Item(name: "Gap S", value: row.s == none ? none : row.s + " mm")) }
        items.append(Item(name: differential ? "Z diff · Swiftium estimate (closed-form)" : "Z · Swiftium estimate (closed-form)", value: facts.ohms(d?.impedance) + mark))
        if differential {
            items.append(Item(name: "Z odd · εr eff", value: "\(facts.ohms(d?.oddMode)) · \(d?.effectivePermittivity.map { facts.number($0, 2...2) } ?? none)"))
        } else {
            items.append(Item(name: "εr eff", value: d?.effectivePermittivity.map { facts.number($0, 2...2) } ?? none))
        }
        // Altium's last solve as saved (Swiftium saves never recompute it), beside the estimate.
        let saved = row.solution
        // Its calculated impedance, the saved single-line Z0 (either kind; a V8 row may save only that), a pair's odd Z, the delay.
        let altium = [saved?.impedance.map { facts.ohms($0) }, saved?.z.map { "Z0 " + facts.ohms($0) },
                      differential ? saved?.zOdd.map { "odd " + facts.ohms($0) } : nil,
                      saved?.delayPsPerInch.map { facts.number($0 / 25.4, 1...1) + " ps/mm" }].compactMap { $0 }
        items.append(Item(name: "Saved", value: altium.isEmpty ? none : altium.joined(separator: " · ")))
        if facts.structure(saved) != none { items.append(Item(name: "Saved structure", value: facts.structure(saved))) }
        items.append(Item(name: "h1 / h2", value: "\(d?.h1.map { facts.number($0, 2...2) } ?? none) / \(d?.h2.map { facts.number($0, 2...2) } ?? none) mm"))
        items.append(Item(name: "Delay", value: d?.delayPsPerMm.map { facts.number($0, 1...1) + " ps/mm" } ?? none))
        items.append(Item(name: "Sensitivity", value: d?.sensitivity.map { "±0.01 mm ≈ ±" + facts.number($0, 1...1) + " Ω" } ?? none))
        if differential {
            items.append(Item(name: "Routed pairs on \(short)", value: Self.pairs(pairs, layer: row.layerID)))
        } else {
            items.append(Item(name: "Routed tracks on \(short)", value: row.layerID.map { id in tracks.map { String($0[id] ?? 0) } ?? "…" } ?? none))
        }
        return items
    }

    /// Why Solve Width cannot run on `row` (nil: it can): a read-only stack, the estimate's refusal, no target, no saved identity.
    public func solveRefusal(_ row: Row, readOnly: Bool) -> String? {
        if readOnly { return "The layer stack is read-only." }
        if let refusal = row.detail?.refusal { return refusal }
        if profile.targetOhms == nil { return "The profile has no target impedance." }
        if PcbConstraintEdit.ProfileRef(profile) == nil || stack.layers.first(where: { $0.id == row.id }).flatMap(PcbConstraintEdit.LayerRef.init) == nil {
            return "This profile or layer has no saved identity to edit."
        }
        return nil
    }
    /// Solve Gap's: Solve Width's, and only a pair has a gap.
    public func gapRefusal(_ row: Row, readOnly: Bool) -> String? { differential ? solveRefusal(row, readOnly: readOnly) : "Only a differential profile has a pair gap." }

    /// The selection bar for a row: heading, structure and references, the estimate's method (and "Changed in this session"),
    /// the row's facts, then the profile's (`ImpedanceFacts.info`: its rule count, target, layers and references, driven
    /// constraints).
    public func info(_ row: Row, pairs: PcbStackFacts.PairRouting?, tracks: [UInt32: Int]?, changed: Bool, profile: ObjectInfo) -> ObjectInfo {
        var info = ObjectInfo(kind: "Impedance profile", title: heading(row), subtitle: subtitle(row))
        info.notes = ["Swiftium estimate (closed-form)" + (row.detail?.method.map { " · " + $0 } ?? "")] + (changed ? ["Changed in this session"] : [])
            + [profile.subtitle].compactMap { $0 }
        info.properties = items(row, pairs: pairs, tracks: tracks).map { .init($0.name, $0.value) } + profile.properties
        return info
    }

    /// "1 · USB_D"; "partial" (never 0) when a saved pair names a net the board lacks or the pair data reported decode issues,
    /// even with no pair decoded; "No saved pairs" only for complete data without pairs.
    public static func pairs(_ routing: PcbStackFacts.PairRouting?, layer: UInt32?) -> String {
        guard let routing else { return "…" }
        guard routing.pairs > 0 || routing.partial else { return "No saved pairs" }
        let names = layer.flatMap { routing.routed[$0] } ?? []
        let shown = names.prefix(2).joined(separator: ", ") + (names.count > 2 ? ", …" : "")
        if routing.partial { return names.isEmpty ? "partial" : "\(names.count)+ · \(shown) · partial" }
        return names.isEmpty ? "0" : "\(names.count) · \(shown)"
    }
}
