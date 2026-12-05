import Foundation

/// Checked display angles; the model retains the original saved values.
public enum SceneAngle {
    public static func rotation(_ degrees: Double) -> Double? {
        guard degrees.isFinite, abs(degrees) <= 360_000 else { return nil }
        let value = degrees.truncatingRemainder(dividingBy: 360)
        return value < 0 ? value + 360 : value
    }
    public static func arc(start: Double, end: Double) -> (start: Double, end: Double)? {
        guard let first = rotation(start), rotation(end) != nil else { return nil }
        let delta = end - start
        var sweep = abs(delta) >= 360 ? 360 : delta.truncatingRemainder(dividingBy: 360)
        if sweep < 0 { sweep += 360 }
        return (first, first + sweep)
    }
}
