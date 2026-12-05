import Foundation

/// A controlled-impedance cross-section for a closed-form estimate, in mm. `er` is the dielectric's relative permittivity,
/// `thickness` the copper's (0: an infinitely thin trace). Pairs are edge-coupled, `gap` edge to edge.
public enum ImpedanceStructure: Hashable, Sendable {
    /// A trace over a plane, `height` dielectric below it, air above.
    case microstrip(width: Double, height: Double, thickness: Double, er: Double)
    /// A microstrip under a conformal coat (the solder mask) `cover` thick over the trace and the dielectric beside it, of
    /// permittivity `coverEr` (nil: `er`).
    case embeddedMicrostrip(width: Double, height: Double, thickness: Double, cover: Double, er: Double, coverEr: Double? = nil)
    /// A centred trace between planes `planeSpacing` apart.
    case stripline(width: Double, planeSpacing: Double, thickness: Double, er: Double)
    /// A trace `h1` above one plane and `h2` below the other (dielectric from each plane to the trace's near face).
    case asymmetricStripline(width: Double, h1: Double, h2: Double, thickness: Double, er: Double)
    /// An edge-coupled microstrip pair, coated as `embeddedMicrostrip` when `cover` > 0.
    case differentialMicrostrip(width: Double, gap: Double, height: Double, thickness: Double, er: Double, cover: Double = 0, coverEr: Double? = nil)
    /// Planes `h1 + thickness + h2` apart; equal heights give the symmetric pair.
    case differentialStripline(width: Double, gap: Double, h1: Double, h2: Double, thickness: Double, er: Double)
}

public struct ImpedanceEstimate: Hashable, Sendable {
    /// Ohms: Z0, or Zdiff for a pair.
    public var impedance: Double
    /// The single line's effective permittivity (a stripline's is `er`).
    public var effectivePermittivity: Double
    /// The closed form, to label the estimate.
    public var method: String
}

public extension ImpedanceEstimate {
    /// The line's propagation delay in ps/mm from its effective permittivity, as for a TEM line: t = √εeff / c with
    /// c = 299.792458 mm/ns, so 1000 · √εeff / 299.792458 ps/mm (εeff 4 gives 6.671 ps/mm).
    var delayPsPerMm: Double { Self.delay(effectivePermittivity: effectivePermittivity) }
    static func delay(effectivePermittivity e: Double) -> Double { e.squareRoot() * 1000 / 299.792458 }
}

public enum ImpedanceError: Error, Hashable, Sendable {
    /// Outside the closed form's validity: what failed.
    case outOfRange(String)
    /// The target impedance is not between the range ends' impedances.
    case notBracketed(target: Double, range: ClosedRange<Double>)
}

private let eta0 = 376.7303

public extension ImpedanceStructure {
    /// The closed-form estimate; refuses a cross-section outside its formula's validity.
    func impedance() throws -> ImpedanceEstimate {
        switch self {
        case let .microstrip(w, h, t, er):
            let (z, e) = try Self.hammerstadJensen(w: w, h: h, t: t, er: er)
            return .init(impedance: z, effectivePermittivity: e, method: "Hammerstad–Jensen")
        case let .embeddedMicrostrip(w, h, t, cover, er, coverEr):
            let (z, e) = try Self.coated(w: w, h: h, t: t, er: er, cover: cover, coverEr: coverEr ?? er)
            return .init(impedance: z, effectivePermittivity: e, method: "Hammerstad–Jensen, coat fit to saved solves")
        case let .stripline(w, b, t, er):
            return .init(impedance: try Self.wheeler(w: w, b: b, t: t, er: er), effectivePermittivity: er, method: "Wheeler (Wadell)")
        case let .asymmetricStripline(w, h1, h2, t, er):
            return .init(impedance: try Self.asymmetric(w: w, h1: h1, h2: h2, t: t, er: er), effectivePermittivity: er, method: "Wheeler (Wadell)")
        case let .differentialMicrostrip(w, s, h, t, er, cover, coverEr):
            try Self.require(s > 0, "gap must be positive")
            let (z, e) = try Self.coated(w: w, h: h, t: t, er: er, cover: cover, coverEr: coverEr ?? er)
            // Coupling fit to Altium 26.1.1's solver: the IPC-2141A form 1 − A·e^(−B·s/h) with a width
            // term, and the coat in the gap raising the odd mode's capacitance.
            let coupling = (1 - 0.353 * exp(-0.414 * s / h - 0.339 * w / h)) * (1 - 0.73 * cover / (s + cover))
            let method = cover > 0 ? "Hammerstad–Jensen, coupling and coat fit to saved solves" : "Hammerstad–Jensen, coupling fit to saved solves"
            return .init(impedance: 2 * z * coupling, effectivePermittivity: e, method: method)
        case let .differentialStripline(w, s, h1, h2, t, er):
            try Self.require(s > 0, "gap must be positive")
            let z = try Self.asymmetric(w: w, h1: h1, h2: h2, t: t, er: er)
            let zd = 2 * z * (1 - 0.347 * exp(-2.9 * s / (h1 + h2 + t)))
            return .init(impedance: zd, effectivePermittivity: er, method: "IPC-2141A coupling on Wheeler (Wadell)")
        }
    }

    /// The trace width (mm, within `range`) giving `target` ohms, by bisection: impedance falls as width grows. Both range
    /// ends must be valid widths for the structure, and the target between their impedances.
    func solveWidth(target: Double, in range: ClosedRange<Double>) throws -> Double {
        let zLow = try withWidth(range.lowerBound).impedance().impedance, zHigh = try withWidth(range.upperBound).impedance().impedance
        // Comparisons, not a `zHigh...zLow` range: that traps when the ends are reversed or NaN.
        guard zHigh <= target, target <= zLow else { throw ImpedanceError.notBracketed(target: target, range: range) }
        var lo = range.lowerBound, hi = range.upperBound
        while hi - lo > 1e-9 {
            let mid = (lo + hi) / 2
            if try withWidth(mid).impedance().impedance > target { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }

    /// The trace width, mm.
    var width: Double {
        switch self {
        case let .microstrip(w, _, _, _), let .embeddedMicrostrip(w, _, _, _, _, _), let .stripline(w, _, _, _), let .asymmetricStripline(w, _, _, _, _),
             let .differentialMicrostrip(w, _, _, _, _, _, _), let .differentialStripline(w, _, _, _, _, _): w
        }
    }

    /// How much the impedance moves for a width change of ±`delta` mm, by central difference of the same closed form:
    /// |Z(w − δ) − Z(w + δ)| / 2 in ohms; nil when either width is outside the formula's validity.
    func sensitivity(widthDelta delta: Double = 0.01) -> Double? {
        guard let narrow = try? withWidth(width - delta).impedance().impedance, let wide = try? withWidth(width + delta).impedance().impedance else { return nil }
        return abs(narrow - wide) / 2
    }

    func withWidth(_ w: Double) -> Self {
        switch self {
        case let .microstrip(_, h, t, er): .microstrip(width: w, height: h, thickness: t, er: er)
        case let .embeddedMicrostrip(_, h, t, c, er, ce): .embeddedMicrostrip(width: w, height: h, thickness: t, cover: c, er: er, coverEr: ce)
        case let .stripline(_, b, t, er): .stripline(width: w, planeSpacing: b, thickness: t, er: er)
        case let .asymmetricStripline(_, h1, h2, t, er): .asymmetricStripline(width: w, h1: h1, h2: h2, thickness: t, er: er)
        case let .differentialMicrostrip(_, s, h, t, er, c, ce): .differentialMicrostrip(width: w, gap: s, height: h, thickness: t, er: er, cover: c, coverEr: ce)
        case let .differentialStripline(_, s, h1, h2, t, er): .differentialStripline(width: w, gap: s, h1: h1, h2: h2, thickness: t, er: er)
        }
    }
}

private extension ImpedanceStructure {
    static func require(_ ok: Bool, _ why: String) throws { if !ok { throw ImpedanceError.outOfRange(why) } }

    static func check(w: Double, h: Double, t: Double, er: Double) throws {
        try require([w, h, t, er].allSatisfy(\.isFinite), "dimensions must be finite")
        try require(w > 0 && h > 0, "width and height must be positive")
        try require(t >= 0, "thickness must not be negative")
        try require(er >= 1, "εr must be at least 1")
    }

    /// Hammerstad and Jensen (1980) with their thickness correction: Z0 and εeff. The thick strip's impedance is the thin
    /// strip's at the permittivity-dependent widened ratio u + Δur, over √εeff(u + Δur); the εeff it returns is that one
    /// scaled by (Z01(u + Δu1) / Z01(u + Δur))², a separate quantity that does not enter Z0.
    static func hammerstadJensen(w: Double, h: Double, t: Double, er: Double) throws -> (Double, Double) {
        try check(w: w, h: h, t: t, er: er)
        let u = w / h
        try require((0.01...100).contains(u), "w/h must be 0.01…100")
        func z01(_ u: Double) -> Double {
            let f = 6 + (2 * .pi - 6) * exp(-pow(30.666 / u, 0.7528))
            return eta0 / (2 * .pi) * log(f / u + (1 + 4 / (u * u)).squareRoot())
        }
        func ee(_ u: Double) -> Double {
            let u4 = pow(u, 4)
            let a = 1 + log((u4 + pow(u / 52, 2)) / (u4 + 0.432)) / 49 + log(1 + pow(u / 18.1, 3)) / 18.7
            let b = 0.564 * pow((er - 0.9) / (er + 3), 0.053)
            return (er + 1) / 2 + (er - 1) / 2 * pow(1 + 10 / u, -a * b)
        }
        guard t > 0 else { let e = ee(u); return (z01(u) / e.squareRoot(), e) }
        let T = t / h, coth = 1 / tanh((6.517 * u).squareRoot())
        let du1 = T / .pi * log(1 + 4 * M_E / (T * coth * coth))
        let dur = 0.5 * (1 + 1 / cosh((er - 1).squareRoot())) * du1
        let widened = ee(u + dur)
        return (z01(u + dur) / widened.squareRoot(), widened * pow(z01(u + du1) / z01(u + dur), 2))
    }

    /// Hammerstad–Jensen under a conformal coat `cover` thick of Dk `coverEr`: the coat takes the air's share of the field,
    /// (εr − εeff)/(εr − 1), by 1 − e^(−1.02·c/h); the coat changes the capacitance only, so Z scales by √(εeff/εeff,coated).
    /// The constant (and the pair's coupling) is fit to Altium 26.1.1's solver on its saved lines: within 2 % of each, ImpedanceTests `coatedMicrostripMatchesAltium`.
    static func coated(w: Double, h: Double, t: Double, er: Double, cover: Double, coverEr: Double) throws -> (Double, Double) {
        try require(cover >= 0 && cover.isFinite, "cover must not be negative")
        let (z, e) = try hammerstadJensen(w: w, h: h, t: t, er: er)
        guard cover > 0 else { return (z, e) }
        try require(coverEr >= 1 && coverEr.isFinite, "the coat's εr must be at least 1")
        let air = er > 1 ? (er - e) / (er - 1) : 1, coatedE = e + air * (coverEr - 1) * (1 - exp(-1.02 * cover / h))
        return (z * (e / coatedE).squareRoot(), coatedE)
    }

    /// Wheeler's symmetric stripline with its thickness correction, as Wadell gives it.
    static func wheeler(w: Double, b: Double, t: Double, er: Double) throws -> Double {
        try check(w: w, h: b, t: t, er: er)
        try require(t < b, "thickness must be below the plane spacing")
        try require(w / (b - t) >= 0.1, "w/(b − t) must be at least 0.1")
        var dw = 0.0
        if t > 0 {
            let x = t / b, m = 2 / (1 + 2.0 / 3 * x / (1 - x))
            dw = (b - t) * x / (.pi * (1 - x)) * (1 - 0.5 * log(pow(x / (2 - x), 2) + pow(0.0796 * x / (w / b + 1.1 * x), m)))
        }
        let A = 4 * (b - t) / (.pi * (w + dw))
        return 30 / er.squareRoot() * log(1 + A * (2 * A + (4 * A * A + 6.27).squareRoot()))
    }

    /// The parallel combination of the symmetric striplines with each plane mirrored.
    static func asymmetric(w: Double, h1: Double, h2: Double, t: Double, er: Double) throws -> Double {
        let z1 = try wheeler(w: w, b: 2 * h1 + t, t: t, er: er), z2 = try wheeler(w: w, b: 2 * h2 + t, t: t, er: er)
        return 2 * z1 * z2 / (z1 + z2)
    }
}
