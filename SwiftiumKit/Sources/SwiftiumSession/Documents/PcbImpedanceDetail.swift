import Foundation
import SwiftiumDerived
import SwiftiumModel

/// One profile row (a profile on one copper layer) as the Impedances page details it: the reference copper, the dielectric
/// heights to it, and Swiftium's closed-form estimate (`PcbImpedanceEstimate`'s mapping) with a pair's odd-mode impedance,
/// the delay and the width sensitivity. Estimates only, never Altium's saved solve (`TraceSolution.impedance`).
public struct PcbImpedanceDetail: Sendable, Hashable {
    public var layer: UInt32
    /// Stack rows (`Layer.id`) of the reference copper above and below: the stored references, else the nearest copper.
    public var referenceAbove: Int?, referenceBelow: Int?
    /// mm of dielectric between the trace's copper row and the reference above / below; nil without one or a missing height.
    public var h1: Double?, h2: Double?
    /// `microstrip`, `embedded microstrip`, `stripline`, `asymmetric stripline`, `differential microstrip`, `differential stripline`.
    public var structure: String?
    /// Z0, or Zdiff for a pair, ohms.
    public var impedance: Double?
    public var effectivePermittivity: Double?
    public var method: String?
    /// A pair's odd-mode impedance: Zdiff / 2.
    public var oddMode: Double?
    /// From εeff (`ImpedanceEstimate.delayPsPerMm`).
    public var delayPsPerMm: Double?
    /// Ohms for a ±0.01 mm width change (`ImpedanceStructure.sensitivity`).
    public var sensitivity: Double?
    /// Why there is no estimate.
    public var refusal: String?

    public init(layer: UInt32) { self.layer = layer }

    /// The row of profile `index` on copper `layer` (V7 id) in `stack`.
    public static func detail(_ stack: PcbLayerStack, profile index: Int, layer: UInt32) -> Self {
        var d = Self(layer: layer)
        let profile = stack.impedanceProfiles[index], rows = stack.layers
        guard let solution = profile.solutions.first(where: { $0.layer?.rawValue == layer }) else { d.refusal = "The profile has no row on this layer."; return d }
        if let i = rows.firstIndex(where: { $0.layerID == layer && $0.kind.isCopper }) {
            let (top, bottom) = PcbImpedanceEstimate.references(solution, at: i, in: rows)
            func height(_ j: Int?) -> Double? {
                guard let j else { return nil }
                let between = rows[(min(i, j) + 1)..<max(i, j)]
                guard between.allSatisfy({ $0.thicknessTicks != nil }) else { return nil }
                return Double(between.reduce(0) { $0 + ($1.thicknessTicks ?? 0) }) * 2.54e-6
            }
            d.referenceAbove = top.map { rows[$0].id }; d.referenceBelow = bottom.map { rows[$0].id }
            d.h1 = height(top); d.h2 = height(bottom)
        }
        do {
            let differential = profile.isDifferential == true
            let (structure, name, uncoated) = try PcbImpedanceEstimate.structure(solution, differential: differential, in: stack)
            let estimate = try structure.impedance()
            d.structure = name; d.impedance = estimate.impedance; d.effectivePermittivity = estimate.effectivePermittivity
            d.method = estimate.method + (uncoated ? " (solder mask ignored)" : "")
            d.oddMode = differential ? estimate.impedance / 2 : nil
            d.delayPsPerMm = estimate.delayPsPerMm
            d.sensitivity = structure.sensitivity()
        } catch let error as PcbImpedanceEstimate.Unmapped { d.refusal = error.reason }
        catch ImpedanceError.outOfRange(let why) { d.refusal = "Outside the closed form's validity: \(why)" }
        catch { d.refusal = String(describing: error) }
        return d
    }

    /// A value against the profile's target and tolerance.
    public enum Pass: String, Sendable, Codable, Hashable { case pass, fail, unknown }

    /// Swiftium's estimate within tolerance when |Z − target| ≤ target · tolerance / 100; unknown without an estimate, target or
    /// tolerance.
    public static func pass(_ z: Double?, target: Double?, tolerance: Double?) -> Pass {
        guard let z, let target, let tolerance, target > 0, tolerance >= 0 else { return .unknown }
        return abs(z - target) <= target * tolerance / 100 ? .pass : .fail
    }

    /// Altium's saved solve within tolerance by the file's own error value (|IMPEDANCE_ERR| ≤ tolerance); unknown for a disabled
    /// or missing solution or when either value is not saved.
    public static func savedPass(_ s: PcbLayerStack.TraceSolution?, _ p: PcbLayerStack.ImpedanceProfile) -> Pass {
        guard let s, s.enabled != false, let error = s.errorPercent, let tolerance = p.tolerancePercent else { return .unknown }
        return abs(error) <= tolerance ? .pass : .fail
    }

    /// Rules the profile drives: `IMPEDANCEPROFILEDRIVEN=TRUE` with its `IMPEDANCEPROFILEID` (braces and case ignored, as
    /// `Board.rules` resolves names). A rule keeping the ID with the flag false or absent is not driven.
    public static func rules(drivenBy p: PcbLayerStack.ImpedanceProfile, in rules: [PcbRules.Rule]) -> [PcbRules.Rule] {
        guard let id = p.id.map(key) else { return [] }
        return rules.filter { $0.impedanceProfileDriven == true && $0.impedanceProfileID.map(key) == id }
    }

    /// A profile GUID as rules and selections compare it: braces, spaces and case ignored.
    public static func key(_ id: String) -> String { id.trimmingCharacters(in: CharacterSet(charactersIn: "{} ")).lowercased() }

    public enum Dimension: Sendable { case width, gap }
    public struct Refusal: Error, Sendable {
        public let reason: String
        public init(reason: String) { self.reason = reason }
    }

    /// Add Profile's default references for the signal layer `layer` (V7 id): the nearest copper above and below, an outer
    /// layer's inward side only (Swiftium solves no inner microstrip).
    public static func defaultReferences(_ stack: PcbLayerStack, layer: UInt32) -> (top: UInt32?, bottom: UInt32?) {
        let rows = stack.layers
        guard let i = rows.firstIndex(where: { $0.layerID == layer && $0.kind.isCopper }) else { return (nil, nil) }
        let top = rows[..<i].last { $0.kind.isCopper }?.layerID, bottom = rows[(i + 1)...].first { $0.kind.isCopper }?.layerID
        return (top, bottom)
    }

    /// Add Profile as one edit: each line's width solved by Swiftium's estimate at `target` (`solved`, from 5 mil;
    /// a pair at `gap` ticks), on a copy of the stack with the new profile only. A line Swiftium cannot estimate is left out
    /// (a reference that skips a copper layer, an inner layer with one reference); none left: refused with the first reason.
    public static func newProfile(_ stack: PcbLayerStack, differential: Bool, target: Double, tolerance: Double = 10, gap: Int64?,
                                  lines: [(layer: UInt32, top: UInt32?, bottom: UInt32?)]) throws -> PcbConstraintEdit {
        guard target > 0, target == target.rounded() else { throw Refusal(reason: "The target needs a whole number of ohms (profiles are named by it, such as S50).") }
        if differential, (gap ?? 0) <= 0 { throw Refusal(reason: "A differential profile needs a positive pair gap.") }
        guard !lines.isEmpty else { throw Refusal(reason: "Choose at least one signal layer.") }
        func ref(_ id: UInt32) throws -> PcbConstraintEdit.LayerRef {
            guard let ref = stack.layers.first(where: { $0.layerID == id }).flatMap(PcbConstraintEdit.LayerRef.init) else {
                throw Refusal(reason: "A layer of the new profile has no saved identity to edit.")
            }
            return ref
        }
        let v9 = stack.source?.hasPrefix("V9") == true
        var copy = stack, profile = PcbLayerStack.ImpedanceProfile(id: "new")
        profile.targetOhms = target; profile.tolerancePercent = tolerance; profile.isDifferential = differential
        profile.solutions = lines.enumerated().map { j, line in
            var s = PcbLayerStack.TraceSolution(id: j)
            s.layer = PcbLayer(line.layer); s.topReference = line.top.map(PcbLayer.init); s.bottomReference = line.bottom.map(PcbLayer.init)
            s.widthTicks = 50_000; s.gapTicks = differential ? gap : nil; s.useSolderMask = false
            // A board writes an outer line with the mask thickness and no USESOLDERMASK (NewImpedanceProfile.solution) but XML
            // UseSolderMask False: read back it is solved uncoated, as Altium's Update does; here too it is solved uncoated (nil is not true); the mask thickness is kept for the writer.
            // A `.stackup` writes USESOLDERMASK=False. ponytail: the board is told by its V9 stack rows.
            if v9, line.top == nil || line.bottom == nil, let i = stack.layers.firstIndex(where: { $0.layerID == line.layer }) {
                let outward = line.top == nil ? Array(stack.layers[..<i].reversed()) : Array(stack.layers[(i + 1)...])
                if let mask = outward.first, mask.kind == .solderMask, let coat = mask.thicknessTicks {
                    s.useSolderMask = nil; s.maskThicknessOnTracesTicks = coat; s.maskThicknessBetweenTracesTicks = coat
                }
            }
            return s
        }
        copy.impedanceProfiles = [profile]
        let mil = { (ticks: Int64) in "\(Decimal(ticks) / 10_000)mil" }
        // A line Swiftium cannot estimate is left out of the profile; refused only when none is left (with the first reason).
        var first: (any Error)?
        let made: [PcbConstraintEdit.NewProfileLine] = lines.compactMap { line in
            do {
                let width = try solved(copy, profile: 0, layer: line.layer, .width)
                return .init(layer: try ref(line.layer), top: try line.top.map(ref), bottom: try line.bottom.map(ref), width: mil(width), gap: differential ? gap.map(mil) : nil)
            } catch { first = first ?? error; return nil }
        }
        if made.isEmpty, let first { throw first }
        return .addImpedanceProfile(differential: differential, target: "\(Int(target))", tolerance: "\(Decimal(tolerance))", lines: made)
    }

    /// The trace width or pair gap (ticks) of `profile`'s solution on `layer` whose estimate is nearest the profile's target:
    /// the value doubles or halves from the saved one until the target is bracketed (impedance falls as the width grows and
    /// rises as the gap grows), then bisects to a tick, each step estimated on a copy of the stack.
    public static func solved(_ stack: PcbLayerStack, profile index: Int, layer: UInt32, _ dimension: Dimension) throws -> Int64 {
        var stack = stack, profile = stack.impedanceProfiles[index]
        let name = dimension == .width ? "width" : "gap", key: WritableKeyPath<PcbLayerStack.TraceSolution, Int64?> = dimension == .width ? \.widthTicks : \.gapTicks
        guard let target = profile.targetOhms, target > 0 else { throw Refusal(reason: "The profile has no target impedance.") }
        if dimension == .gap, profile.isDifferential != true { throw Refusal(reason: "Only a differential profile has a pair gap.") }
        guard let solution = profile.solutions.first(where: { $0.layer?.rawValue == layer }), let start = solution[keyPath: key], start > 0 else {
            throw Refusal(reason: dimension == .width ? "The profile has no saved trace width on this layer." : "The profile has no saved pair gap on this layer.")
        }
        profile.solutions = [solution]
        func z(_ value: Int64) -> Double? {
            profile.solutions[0][keyPath: key] = value; stack.impedanceProfiles = [profile]
            return PcbImpedanceEstimate.estimates(stack, opened: nil).first?.impedance
        }
        guard let first = z(start) else {
            profile.solutions[0][keyPath: key] = start; stack.impedanceProfiles = [profile]
            throw Refusal(reason: PcbImpedanceEstimate.estimates(stack, opened: nil).first?.refusal ?? "Swiftium cannot estimate this profile.")
        }
        // The value must grow (the impedance is on the wrong side of the target) or shrink.
        let rising = dimension == .gap
        func grow(_ z: Double) -> Bool { rising ? z < target : z > target }
        func shrink(_ z: Double) -> Bool { rising ? z > target : z < target }
        var small = start, large = start
        if grow(first) {
            while let value = z(large), grow(value) { guard large < start << 10 else { break }; small = large; large *= 2 }
        } else {
            while let value = z(small), shrink(value) { guard small > 1 else { break }; large = small; small /= 2 }
        }
        guard let atSmall = z(small), let atLarge = z(large), !shrink(atSmall), !grow(atLarge) else {
            throw Refusal(reason: "No \(name) within the closed form's validity gives \(PropertyFormat.number(target, digits: 2)) Ω.")
        }
        while large - small > 1 {
            let mid = (small + large) / 2
            if grow(z(mid) ?? target) { small = mid } else { large = mid }
        }
        return abs((z(small) ?? .infinity) - target) <= abs((z(large) ?? .infinity) - target) ? small : large
    }
}
