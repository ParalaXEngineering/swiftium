import CoreGraphics
import Foundation
import SwiftiumSession

/// Splits the field's existing text without parsing or rounding coordinates. Invalid drafts stay editable as text. The text
/// keeps point decimals (the schema's "x, y; x, y unit"): a cell typed with the locale's decimal comma is stored with a point.
public struct InspectorPointText {
    public var contours: [[String]]
    private static let posix = Locale(identifier: "en_US_POSIX")
    public init?(_ text: String) {
        contours = text.components(separatedBy: "\n").map { $0.components(separatedBy: ";") }
        guard contours.allSatisfy({ $0.allSatisfy { $0.components(separatedBy: ",").count == 2 } }) else { return nil }
    }
    public var text: String { contours.map { $0.joined(separator: ";") }.joined(separator: "\n") }
    public func coordinate(_ contour: Int, _ row: Int, _ axis: Int) -> String {
        let value = contours[contour][row].components(separatedBy: ",")[axis].trimmingCharacters(in: .whitespaces)
        return row == contours[contour].count - 1 && axis == 1 ? stripUnit(value).0 : value
    }
    public mutating func set(_ value: String, contour: Int, row: Int, axis: Int, unit: LengthUnit = .mil, locale: Locale = Locale(identifier: "en_US_POSIX")) {
        // A value with the locale's decimal separator loses its grouping ("1.234,5" in German); point decimals stay as typed.
        var value = value
        if let decimal = locale.decimalSeparator, decimal != ".", value.contains(decimal) {
            if let grouping = locale.groupingSeparator, !grouping.isEmpty { value = value.replacingOccurrences(of: grouping, with: "") }
            value = value.replacingOccurrences(of: decimal, with: ".")
        }
        var xy = contours[contour][row].components(separatedBy: ",")
        let original = xy[axis]
        let suffix = stripUnit(original.trimmingCharacters(in: .whitespaces)).1
        let leading = String(original.prefix(while: { $0.isWhitespace }))
        let explicitUnit = LengthUnit.allCases.contains { value.lowercased().hasSuffix($0.rawValue) }
        let finalCoordinate = row == contours[contour].count - 1 && axis == 1
        // The last suffix belongs to the whole contour; a coordinate's explicit unit precedes it.
        let retained = finalCoordinate ? (suffix.isEmpty && explicitUnit ? " " + unit.rawValue : suffix) : ""
        xy[axis] = leading + value + retained
        contours[contour][row] = xy.joined(separator: ",")
    }
    /// `count` points after `row` (default the last), each one `step` ticks right of the one before, from that row's point
    /// (a coordinate that does not parse yet counts as 0). The contour-wide unit stays on the final point.
    public mutating func insert(after row: Int? = nil, contour: Int, count: Int = 1, step: Int64, unit: LengthUnit) {
        let last = contours[contour].count - 1, anchor = min(max(row ?? last, 0), last)
        let (body, suffix) = stripUnit(contours[contour][last])
        contours[contour][last] = body
        let shown = LengthUnit.allCases.first { suffix.lowercased().hasSuffix($0.rawValue) } ?? unit
        let xy = contours[contour][anchor].components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let x = Double(PropertyFormat.parseLength(xy[0], shown, locale: Self.posix) ?? 0)
        let y = PropertyFormat.parseLength(xy[1], shown, locale: Self.posix) == nil ? "0" : xy[1]
        // The fewest decimals that read back to the exact tick (at most enough to be under half a tick off).
        let most = Int(log10(shown.ticks).rounded(.up)) + 1
        func exact(_ ticks: Double) -> String {
            let texts = (0...most).lazy.map { PropertyFormat.number(ticks / shown.ticks, digits: $0, locale: Self.posix) }
            return texts.first { PropertyFormat.parseLength($0, shown, locale: Self.posix).map(Double.init) == ticks } ?? PropertyFormat.number(ticks / shown.ticks, digits: most, locale: Self.posix)
        }
        let added = (1...max(1, count)).map { k in " " + exact(x + Double(k) * Double(max(1, step))) + ", " + y }
        contours[contour].insert(contentsOf: added, at: anchor + 1)
        contours[contour][contours[contour].count - 1] += suffix.isEmpty ? " " + unit.rawValue : suffix
    }
    /// `count` points from `row` (fewer rows after it: the last `count`), keeping more than `count`.
    public mutating func remove(contour: Int, row: Int, count: Int = 1) {
        let n = contours[contour].count
        guard n > count else { return }
        let first = min(max(row, 0), n - count)
        let suffix = first + count == n ? stripUnit(contours[contour][n - 1]).1 : ""
        contours[contour].removeSubrange(first..<(first + count))
        if !suffix.isEmpty { contours[contour][contours[contour].count - 1] += suffix }
    }
    private func stripUnit(_ text: String) -> (String, String) {
        guard let unit = LengthUnit.allCases.first(where: { text.lowercased().hasSuffix($0.rawValue) }) else { return (text, "") }
        let body = String(text.dropLast(unit.rawValue.count))
        let spacing = String(body.reversed().prefix(while: { $0.isWhitespace }).reversed())
        return (String(body.dropLast(spacing.count)), spacing + unit.rawValue)
    }
}

/// The `InspectorDial` handle geometry.
public enum InspectorDialGeometry {
    public static let size: CGFloat = 58
    public static func point(_ degrees: Double, _ c: CGPoint, _ r: CGFloat) -> CGPoint {
        CGPoint(x: c.x + r * cos(degrees * .pi / 180), y: c.y - r * sin(degrees * .pi / 180))
    }
    /// The angle of `p` about the dial's centre in `step` degrees, in [0, 360).
    public static func angle(at p: CGPoint, step: Double) -> Double {
        let c = size / 2, degrees = atan2(Double(c - p.y), Double(p.x - c)) * 180 / .pi
        let snapped = ((degrees < 0 ? degrees + 360 : degrees) / step).rounded() * step
        return snapped >= 360 ? 0 : snapped
    }
    public static func text(_ degrees: Double, _ locale: Locale) -> String { PropertyFormat.number(degrees, digits: 3, locale: locale) }
}
