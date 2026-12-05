import Foundation
import SwiftiumModel

func printImpedanceProfiles(_ stack: PcbLayerStack) {
    func number(_ value: Double?) -> String { value.map { String($0) } ?? "—" }
    func length(_ value: Int64?) -> String { value.map { "\(Double($0) / 10000) mil" } ?? "—" }
    func layer(_ value: PcbLayer?) -> String {
        value.map { id in stack.layers.first { $0.layerID == id.rawValue }?.name ?? String(id.rawValue) } ?? "—"
    }
    for profile in stack.impedanceProfiles {
        print("impedance profile \(profile.displayName ?? profile.name ?? "—")\t\(profile.id ?? "—")\ttarget \(number(profile.targetOhms)) ohm\ttolerance \(number(profile.tolerancePercent)) %\tdifferential \(profile.isDifferential.map(String.init) ?? "—")\tcoplanar \(profile.isCoplanar.map(String.init) ?? "—")")
        for s in profile.solutions {
            print("  solution \(s.id)\t\(layer(s.layer))\trefs \(layer(s.topReference)) / \(layer(s.bottomReference))\tenabled \(s.enabled.map(String.init) ?? "—")\twidth \(length(s.widthTicks)) [\(length(s.minWidthTicks)), \(length(s.maxWidthTicks))]\tgap \(length(s.gapTicks)) [\(length(s.minGapTicks)), \(length(s.maxGapTicks))]\timpedance \(number(s.impedance)) ohm\terror \(number(s.errorPercent)) %\tpropagation speed (raw) \(s.propagationSpeed ?? "—")\t\(s.structureName ?? "—")\tZ \(number(s.z))\tZdiff \(number(s.zDiff))\tZodd \(number(s.zOdd))\tZeven \(number(s.zEven)) ohm\tdelay \(number(s.delayPsPerInch)) ps/in")
        }
    }
}
