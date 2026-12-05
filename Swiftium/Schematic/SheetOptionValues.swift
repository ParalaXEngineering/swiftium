import Foundation
import SwiftiumModel
import SwiftiumSession

/// The sheet record's options as Sheet Properties edits them (QM-U5b, format 12 §5.2.2-5.2.4): lengths as the shown text (unchanged
/// text keeps the exact stored value), zone counts as text ("—" when absent), colours as #RRGGBB, styles and the unit as their
/// native ordinals.
struct SheetOptionValues: Equatable {
    static let titleBlockStyles = ["Standard", "ANSI"], zoneStyles = ["Default", "ASME"]
    static let units = ["mil", "mm", "inch", "cm", "DXP Defaults", "m", "Auto-Imperial", "Auto-Metric"]
    var useCustom = false, width = "", height = "", margin = "", xZones = "", yZones = ""
    var borderOn = false, titleBlockOn = false, titleBlockStyle = 0, referenceZonesOn = true, referenceZoneStyle = 0, showTemplateGraphics = false
    var sheetColor = "", borderColor = "", displayUnit = 0
    /// Whether the record stores a custom width and height; without them, the page shown is the custom size custom mode starts from.
    private(set) var storesCustomSize = false

    init(sheet: Schematic, unit: LengthUnit) {
        guard let root = sheet.drawingOrder.first, let node = sheet.nodes[root] else { return }
        let p = node.properties
        func flag(_ key: String) -> Bool { ["T", "TRUE"].contains(p[key]?.trimmingCharacters(in: .whitespaces).uppercased() ?? "") }
        func integer(_ key: String) -> Int? { p[key].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
        func ticks(_ key: String) -> Int64? {
            guard let whole = integer(key) else { return nil }
            let (value, overflow) = Int64(whole).multipliedReportingOverflow(by: 100_000)
            let (result, carry) = value.addingReportingOverflow(Int64(integer(key + "_FRAC") ?? 0))
            return overflow || carry ? nil : result
        }
        func length(_ ticks: Int64?) -> String { ticks.map { PropertyFormat.length($0, unit) } ?? "" }
        let custom = (ticks("CUSTOMX"), ticks("CUSTOMY"))
        storesCustomSize = (custom.0 ?? 0) > 0 && (custom.1 ?? 0) > 0
        if case let .sheet(w, h, _) = node.content {
            width = length(storesCustomSize ? custom.0 : w); height = length(storesCustomSize ? custom.1 : h)
        }
        useCustom = flag("USECUSTOMSHEET"); margin = length(ticks("CUSTOMMARGINWIDTH"))
        xZones = integer("CUSTOMXZONES").map(String.init) ?? ""; yZones = integer("CUSTOMYZONES").map(String.init) ?? ""
        // BORDERON absent: off, as the sheet frame draws it (format 12 notes the sources disagree); REFERENCEZONESON is inverted.
        borderOn = flag("BORDERON"); titleBlockOn = flag("TITLEBLOCKON"); titleBlockStyle = integer("DOCUMENTBORDERSTYLE") ?? 0
        referenceZonesOn = !flag("REFERENCEZONESON"); referenceZoneStyle = integer("REFERENCEZONESTYLE") ?? 0
        showTemplateGraphics = flag("SHOWTEMPLATEGRAPHICS"); displayUnit = integer("DISPLAY_UNIT") ?? 0
        // An absent colour shows "—" (the record decodes it as 0, black); any colour chosen then is a change.
        sheetColor = p["AREACOLOR"] == nil ? "" : Self.hex(node.areaColor); borderColor = p["COLOR"] == nil ? "" : Self.hex(node.color)
    }
    /// A native COLORREF (0x00BBGGRR) as #RRGGBB, and back.
    static func hex(_ bgr: UInt32) -> String { String(format: "#%02X%02X%02X", bgr & 0xFF, bgr >> 8 & 0xFF, bgr >> 16 & 0xFF) }
    static func native(_ hex: String) -> UInt32? {
        let digits = hex.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard digits.count == 6, let rgb = UInt32(digits, radix: 16) else { return nil }
        return rgb >> 16 | rgb & 0xFF00 | (rgb & 0xFF) << 16
    }
}
