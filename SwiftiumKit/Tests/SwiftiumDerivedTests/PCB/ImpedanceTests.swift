import Foundation
import Testing
@testable import SwiftiumDerived

// Reference values recomputed independently from the published closed forms (mm, ohms).
private func z(_ s: ImpedanceStructure) throws -> Double { try s.impedance().impedance }
private func near(_ a: Double, _ b: Double, _ tol: Double = 0.05) -> Bool { abs(a - b) <= tol }

@Test func microstripMatchesHammerstadJensen() throws {
    let e = try ImpedanceStructure.microstrip(width: 0.3, height: 0.17, thickness: 0.035, er: 4.3).impedance()
    // Z0 = Z01(u + Δur) / √εeff(u + Δur); the returned εeff is the thickness-corrected one (B42: 51.45 Ω before the fix).
    #expect(near(e.impedance, 50.16) && near(e.effectivePermittivity, 3.105, 0.001) && e.method == "Hammerstad–Jensen")
    #expect(near(try z(.microstrip(width: 0.3, height: 0.17, thickness: 0, er: 4.3)), 53.01))
    #expect(near(try z(.microstrip(width: 2, height: 1, thickness: 0, er: 1)), 89.03))
    // B1801: 39.06 Ω (IPC-2141A embedded) before.
    #expect(near(try z(.embeddedMicrostrip(width: 0.3, height: 0.17, thickness: 0.035, cover: 0.1, er: 4.3)), 46.30))
}

/// Altium 26.1.1's own solves (ElectricParameters Z, or 2·Zo for a pair) of saved lines, mm:.PcbDoc S50 and
/// -updated.stackup D90 (both USESOLDERMASK=False, so uncoated), and the corpus boards DM3370.PcbDoc, Urukul.PcbDoc and
/// Fastino_Ground_Isolator.PcbDoc (UseSolderMask=True, coat = CoatedHeight1 of the mask's Dk). B1801: the IPC-2141A forms were
/// 19 % (embedded) and 11 % (pairs) off; the coated fit is within 2 % of each.
@Test func coatedMicrostripMatchesAltium() throws {
    let lines: [(ImpedanceStructure, altium: Double)] = [
        (.microstrip(width: 0.361696, height: 0.2, thickness: 0.035, er: 4.4), 49.994),  // S50
        (.differentialMicrostrip(width: 0.3193523, gap: 0.2, height: 0.2, thickness: 0.035, er: 4.4), 89.999),  // D90
        (.embeddedMicrostrip(width: 0.298, height: 0.18, thickness: 0.058, cover: 0.034, er: 4.2, coverEr: 3.5), 49.481),  // Urukul L1
        (.embeddedMicrostrip(width: 0.35, height: 0.168, thickness: 0.035, cover: 0.01, er: 3.48, coverEr: 3.5), 49.640),  // Fastino
        (.differentialMicrostrip(width: 0.152, gap: 0.16, height: 0.18, thickness: 0.058, er: 4.2, cover: 0.034, coverEr: 3.5), 97.845),  // Urukul L1
        (.differentialMicrostrip(width: 0.185, gap: 0.15, height: 0.168, thickness: 0.035, er: 3.48, cover: 0.01, coverEr: 3.5), 106.890),  // Fastino
        (.differentialMicrostrip(width: 0.101, gap: 0.127, height: 0.1, thickness: 0.035, er: 4.05, cover: 0.015, coverEr: 3.8), 101.431),  // DM3370 D100
        (.differentialMicrostrip(width: 0.14, gap: 0.127, height: 0.1, thickness: 0.035, er: 4.05, cover: 0.015, coverEr: 3.8), 89.668),  // DM3370 D90
    ]
    for (line, altium) in lines { #expect(abs(try z(line) / altium - 1) < 0.02, "\(line)") }
}

@Test func striplineMatchesWheeler() throws {
    #expect(near(try z(.stripline(width: 0.15, planeSpacing: 0.5, thickness: 0.035, er: 4.3)), 52.88))
    #expect(near(try z(.stripline(width: 0.15, planeSpacing: 0.5, thickness: 0, er: 4.3)), 62.38))
    #expect(near(try z(.asymmetricStripline(width: 0.15, h1: 0.2, h2: 0.3, thickness: 0.035, er: 4.3)), 53.79))
    let symmetric = try z(.stripline(width: 0.15, planeSpacing: 0.435, thickness: 0.035, er: 4.3))
    #expect(near(try z(.asymmetricStripline(width: 0.15, h1: 0.2, h2: 0.2, thickness: 0.035, er: 4.3)), symmetric, 1e-9))
}

@Test func differentialPairsMatchIPC2141A() throws {
    #expect(near(try z(.differentialMicrostrip(width: 0.2, gap: 0.2, height: 0.1, thickness: 0.035, er: 4.3)), 84.20))  // B1801: 84.93, B42: 87.83 before
    #expect(near(try z(.differentialStripline(width: 0.1, gap: 0.15, h1: 0.191, h2: 0.191, thickness: 0.018, er: 4)), 109.20))
}

@Test func solveWidthRoundTrips() throws {
    for s in [ImpedanceStructure.microstrip(width: 0, height: 0.17, thickness: 0.035, er: 4.3),
              .stripline(width: 0, planeSpacing: 0.5, thickness: 0.035, er: 4.3),
              .differentialMicrostrip(width: 0, gap: 0.2, height: 0.1, thickness: 0.035, er: 4.3)] {
        let w = try s.solveWidth(target: 50, in: 0.06...2)
        #expect(near(try z(s.withWidth(w)), 50, 1e-6))
    }
    #expect(near(try ImpedanceStructure.microstrip(width: 0, height: 0.17, thickness: 0.035, er: 4.3).solveWidth(target: 50.16, in: 0.05...1), 0.3, 0.001))
}

@Test func outOfRangeIsRefused() {
    #expect(throws: ImpedanceError.self) { try z(.microstrip(width: 0.001, height: 1, thickness: 0, er: 4)) }  // u < 0.01
    #expect(throws: ImpedanceError.self) { try z(.microstrip(width: 0.3, height: 0.17, thickness: 0, er: 0.5)) }
    #expect(throws: ImpedanceError.self) { try z(.microstrip(width: -1, height: 0.17, thickness: 0, er: 4)) }
    #expect(throws: ImpedanceError.self) { try z(.stripline(width: 0.01, planeSpacing: 0.5, thickness: 0, er: 4)) }  // w/(b − t) < 0.1
    #expect(throws: ImpedanceError.self) { try z(.stripline(width: 0.15, planeSpacing: 0.03, thickness: 0.035, er: 4)) }  // t ≥ b
    #expect(throws: ImpedanceError.notBracketed(target: 200, range: 0.1...1)) {
        try ImpedanceStructure.microstrip(width: 0, height: 0.17, thickness: 0.035, er: 4.3).solveWidth(target: 200, in: 0.1...1)
    }
    #expect(throws: ImpedanceError.self) {
        try ImpedanceStructure.microstrip(width: 0, height: 0.17, thickness: 0.035, er: 4.3).solveWidth(target: .nan, in: 0.1...1)
    }
}

/// Delay from εeff: 1000 · √εeff / 299.792458 ps/mm (air 3.336 ps/mm, εeff 4 twice that).
@Test func delayFollowsTheEffectivePermittivity() throws {
    #expect(near(ImpedanceEstimate.delay(effectivePermittivity: 1), 3.33564, 1e-5))
    #expect(near(ImpedanceEstimate.delay(effectivePermittivity: 4), 6.67128, 1e-5))
    let e = try ImpedanceStructure.microstrip(width: 0.3, height: 0.17, thickness: 0.035, er: 4.3).impedance()
    #expect(near(e.delayPsPerMm, e.effectivePermittivity.squareRoot() * 1000 / 299.792458, 1e-12))
}

/// Sensitivity is the central difference of the same closed form: checked against Wheeler's zero-thickness stripline written out.
@Test func sensitivityIsTheCentralDifference() throws {
    func wheeler(_ w: Double, b: Double, er: Double) -> Double {
        let a = 4 * b / (.pi * w)
        return 30 / er.squareRoot() * log(1 + a * (2 * a + (4 * a * a + 6.27).squareRoot()))
    }
    let s = ImpedanceStructure.stripline(width: 0.15, planeSpacing: 0.5, thickness: 0, er: 4.3)
    #expect(s.width == 0.15)
    let expected = abs(wheeler(0.14, b: 0.5, er: 4.3) - wheeler(0.16, b: 0.5, er: 4.3)) / 2
    let sensitivity = try #require(s.sensitivity())
    #expect(near(sensitivity, expected, 1e-9) && near(sensitivity, 1.867, 0.001))
    // A width step leaving the formula's validity (w/(b − t) < 0.1) has no sensitivity.
    #expect(ImpedanceStructure.stripline(width: 0.055, planeSpacing: 0.5, thickness: 0, er: 4.3).sensitivity() == nil)
}
