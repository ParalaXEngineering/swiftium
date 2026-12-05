import Foundation
import SwiftiumModel

#if DEBUG
/// The -select '<kind>:<name>' launch argument for screenshots, or a list of them.
public enum DebugSelect {
    public static let kinds: [String: SchematicRecord] = ["part": .component, "sheet": .sheetSymbol, "power": .powerPort, "port": .port, "netlabel": .netLabel,
        "wire": .wire, "bus": .bus, "busentry": .busEntry, "harness": .harnessConnector, "harnessentry": .harnessEntry, "signalharness": .signalHarness,
        "designator": .designator, "parameter": .parameter, "pin": .pin, "sheetentry": .sheetEntry, "junction": .junction, "noerc": .noERC,
        "text": .label, "textframe": .textFrame, "note": .note, "rectangle": .rectangle, "roundrect": .roundRectangle, "arc": .arc, "ellipticalarc": .ellipticalArc,
        "ellipse": .ellipse, "pie": .pie, "line": .line, "polyline": .polyline, "polygon": .polygon, "bezier": .bezier, "image": .image, "parameterset": .parameterSet,
        "blanket": .blanket]
    public static var targets: [(kind: String, name: String)] {
        let values = EditorSettings.store.stringArray(forKey: "select") ?? EditorSettings.store.string(forKey: "select").map { [$0] } ?? []
        return values.compactMap { value in
            value.firstIndex(of: ":").map { (value[..<$0].lowercased(), String(value[value.index(after: $0)...])) }
        }
    }
    /// The first target (table tabs select one row).
    public static var target: (kind: String, name: String)? { targets.first }
}
#endif
