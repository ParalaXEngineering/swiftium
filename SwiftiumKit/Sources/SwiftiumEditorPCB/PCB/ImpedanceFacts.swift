import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// What the Impedances view shows of the file, as text from the stored values only: Altium's saved results, the stack's layers
/// and the rules' profile links; "—" wherever the file has no number. Swiftium's estimate is the editor's (`PcbConstraintsModel`).
public struct ImpedanceFacts {
    public typealias Profile = PcbLayerStack.ImpedanceProfile
    public typealias Solution = PcbLayerStack.TraceSolution
    public typealias Fit = PcbImpedanceDetail.Pass
    public struct Card: Equatable {
        public var name: String, value: String, detail: String, fit: Fit
        public init(name: String, value: String, detail: String, fit: Fit) { self.name = name; self.value = value; self.detail = detail; self.fit = fit }
    }
    public static let none = "—"

    public let stack: PcbLayerStack
    public let rules: [PcbRules.Rule]
    /// The number format of the shown values (tests pass en_US).
    public let locale: Locale
    private let copper: [PcbLayerStack.Layer]

    public init(stack: PcbLayerStack, rules: [PcbRules.Rule], locale: Locale = .current) {
        self.stack = stack; self.rules = rules; self.locale = locale
        copper = stack.layers.filter(\.kind.isCopper)
    }

    public func name(_ p: Profile) -> String { PcbStackFacts.profileName(p) }

    /// The profile the page shows: the chosen position clamped into the stack, else the first; nil on a board without profiles
    /// (the page then says so).
    public func shownProfile(_ chosen: Int?) -> Int? {
        stack.impedanceProfiles.isEmpty ? nil : min(max(chosen ?? 0, 0), stack.impedanceProfiles.count - 1)
    }

    /// The solution the profile leads with: the first enabled one with a saved result.
    public func primary(_ p: Profile) -> Solution? {
        p.solutions.first { $0.enabled != false && $0.impedance != nil } ?? p.solutions.first { $0.enabled != false }
    }

    /// Within tolerance by the file's own error value (`PcbImpedanceDetail.savedPass`).
    public func fit(_ s: Solution?, _ p: Profile) -> Fit { PcbImpedanceDetail.savedPass(s, p) }

    public func card(_ p: Profile) -> Card {
        let s = primary(p)
        let layers = enabled(p).compactMap { short($0.layer) }.joined(separator: ", ")
        let detail = [layers.isEmpty ? nil : layers, "W \(mm(s?.widthTicks))", p.isDifferential == true ? "S \(mm(s?.gapTicks))" : nil]
        return Card(name: name(p), value: ohms(s?.impedance), detail: detail.compactMap { $0 }.joined(separator: " · "), fit: fit(s, p))
    }

    /// `TLTypeName` from the stack XML, e.g. "Edge-Coupled Coated Microstrip".
    public func structure(_ s: Solution?) -> String { s?.structureName.flatMap { $0.isEmpty ? nil : $0 } ?? Self.none }

    public func target(_ p: Profile) -> String {
        "target " + (p.targetOhms.map { "\(number($0, 0...2)) Ω" } ?? Self.none) + (p.tolerancePercent.map { " ±\(number($0, 0...2)) %" } ?? "")
    }

    /// Rules the profile drives (`PcbImpedanceDetail.rules(drivenBy:in:)`).
    public func rules(using p: Profile) -> [PcbRules.Rule] { PcbImpedanceDetail.rules(drivenBy: p, in: rules) }

    /// A board's selected profile: its GUID, or a stack position where it has none (or until the stack loads).
    public enum Pick: Hashable, Sendable {
        case id(String), index(Int)
        public init(_ profiles: [Profile], at index: Int) { self = profiles[index].id.map { .id(PcbImpedanceDetail.key($0)) } ?? .index(index) }
        /// Its position in a (re)loaded stack; nil when that profile is gone.
        public func index(in profiles: [Profile]) -> Int? {
            switch self {
            case .id(let id): profiles.firstIndex { $0.id.map(PcbImpedanceDetail.key) == id }
            case .index(let i): profiles.indices.contains(i) ? i : nil
            }
        }
    }

    /// The selection bar for the selected profile.
    public func info(_ p: Profile) -> ObjectInfo {
        let used = rules(using: p)
        var info = ObjectInfo(kind: "Impedance profile", title: name(p), subtitle: "Profile · used by \(used.count) rule\(used.count == 1 ? "" : "s")")
        let target = p.targetOhms.map { "\(number($0, 0...2)) Ω" } ?? Self.none
        let links = enabled(p).map { s in
            let references = [s.topReference, s.bottomReference].compactMap { short($0) }
            return "\(short(s.layer) ?? Self.none) → \(references.isEmpty ? Self.none : references.joined(separator: "/"))"
        }
        info.properties = [
            .init("Target · Tolerance", "\(target) · \(p.tolerancePercent.map { "±\(number($0, 0...2)) %" } ?? Self.none)"),
            .init("Layers · Reference", links.isEmpty ? Self.none : links.joined(separator: " · ")),
            .init("Driven Constraints", used.isEmpty ? "None" : used.map { $0.name.isEmpty ? $0.kind : $0.name }.joined(separator: ", ")),
            .init("Note", "Values saved in the file"),
        ]
        return info
    }

    // MARK: Formatting

    public func ohms(_ value: Double?) -> String { value.map { number($0, 1...1) + " Ω" } ?? Self.none }
    public func mm(_ ticks: Int64?) -> String { ticks.map { number(Double($0) * 2.54e-6, 2...3) } ?? Self.none }
    func number(_ value: Double, _ digits: ClosedRange<Int>) -> String {
        value.formatted(.number.precision(.fractionLength(digits)).grouping(.never).locale(locale))
    }

    private func enabled(_ p: Profile) -> [Solution] { p.solutions.filter { $0.enabled != false } }
    /// "L2" by copper position.
    private func short(_ layer: PcbLayer?) -> String? {
        layer.flatMap { l in copper.firstIndex { $0.layerID == l.rawValue } }.map { "L\($0 + 1)" }
    }
}
