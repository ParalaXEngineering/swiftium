import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

/// Editor-ux F5: the snap grid presets of each unit, values in that unit in the user's order, kept in the app's preferences. The
/// G popup, the Snap Grid menu and the status area list those of the tab's unit; the grid editor (⌘G) edits them.
@MainActor @Observable public final class GridPresets {
    public static let shared = GridPresets()
    /// mm: the mil steps' exact equivalents (1, 5, 10, 20, 50, 100 mil), then round metric steps.
    public static let standard: [LengthUnit: [Double]] = [.mil: [1,5,10,20,25,50,100],.mm: [0.0254,0.127,0.254,0.508,1.27,2.54,0.05,0.1,0.25,0.5,1]]
    /// The largest step, 10 inches, keeps placement arithmetic in range.
    public nonisolated static let limit = 100_000_000.0
    @ObservationIgnored private let store: UserDefaults
    private var values: [LengthUnit: [Double]]
    public init(store: UserDefaults = EditorSettings.store) {
        self.store = store
        values = Dictionary(uniqueKeysWithValues:LengthUnit.allCases.map { ($0,store.array(forKey:Self.key($0)) as? [Double] ?? Self.standard[$0] ?? []) })
    }
    public static func key(_ unit: LengthUnit) -> String { "gridPresets."+unit.rawValue }
    public subscript(unit: LengthUnit) -> [Double] { values[unit] ?? [] }
    /// Adds `value` (in `unit`) or, with `index`, replaces that preset; false for a step out of range or already listed.
    @discardableResult public func set(_ value: Double,_ unit: LengthUnit,at index: Int? = nil) -> Bool {
        var list = self[unit]
        guard value > 0,Self.ticks(value,unit) <= Self.limit,index.map(list.indices.contains) ?? true,
              !list.indices.contains(where: { list[$0] == value && $0 != index }) else { return false }
        if let index { list[index] = value } else { list.append(value) }
        save(list,unit); return true
    }
    /// A typed preset in `unit` ("2.5" or "2.5 mil"), as `set(_:_:at:)`.
    @discardableResult public func set(_ text: String,_ unit: LengthUnit,at index: Int? = nil) -> Bool {
        PropertyFormat.parse(text,suffix:unit.rawValue).map { set($0,unit,at:index) } ?? false
    }
    public func remove(at index: Int,_ unit: LengthUnit) {
        var list = self[unit]
        guard list.indices.contains(index) else { return }
        list.remove(at:index); save(list,unit)
    }
    private func save(_ list: [Double],_ unit: LengthUnit) { values[unit] = list; store.set(list,forKey:Self.key(unit)) }
    /// A step in 1/10000 mil, to a thousandth so that 1.27 mm and 50 mil are the same step.
    public nonisolated static func ticks(_ value: Double,_ unit: LengthUnit) -> Double { (value*unit.ticks*1000).rounded()/1000 }
    /// A typed step in `unit`, or in the unit it names ("0.3mm"), in 1/10000 mil; nil unless positive and within `limit`.
    public nonisolated static func ticks(_ text: String,_ unit: LengthUnit) -> Double? {
        var t = text.trimmingCharacters(in:.whitespaces).lowercased(),unit = unit
        if let named = LengthUnit.allCases.first(where: { t.hasSuffix($0.rawValue) }) { unit = named; t.removeLast(named.rawValue.count) }
        guard let value = PropertyFormat.parse(t),value > 0 else { return nil }
        let ticks = Self.ticks(value,unit)
        return ticks <= limit ? ticks : nil
    }
}
