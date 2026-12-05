import Foundation
import SwiftiumModel

/// Partial sheet setup in exact ticks and native enum values (format 12 §5.2). Nil keeps the stored value.
public struct SchematicSheetOptions: Codable, Sendable, Equatable {
    public var size: SchematicSheetSize?
    public var portrait, useCustomSheet: Bool?
    public var customWidth, customHeight: Int64?
    public var xZones, yZones: Int?
    public var marginWidth: Int64?
    public var borderOn, titleBlockOn: Bool?
    /// 0 = Standard, 1 = ANSI.
    public var titleBlockStyle: Int?
    /// Public visibility is positive; Altium stores REFERENCEZONESON inverted.
    public var referenceZonesOn: Bool?
    /// 0 = Default, 1 = ASME.
    public var referenceZoneStyle: Int?
    public var showTemplateGraphics: Bool?
    /// Native BGR colours.
    public var sheetColor, borderColor: UInt32?
    /// Native DISPLAY_UNIT, 0...7 (mil, mm, inch, cm, DXP, m, auto imperial, auto metric).
    public var displayUnit: Int?

    public init(size: SchematicSheetSize? = nil, portrait: Bool? = nil, useCustomSheet: Bool? = nil,
                customWidth: Int64? = nil, customHeight: Int64? = nil, xZones: Int? = nil, yZones: Int? = nil,
                marginWidth: Int64? = nil, borderOn: Bool? = nil, titleBlockOn: Bool? = nil, titleBlockStyle: Int? = nil,
                referenceZonesOn: Bool? = nil, referenceZoneStyle: Int? = nil, showTemplateGraphics: Bool? = nil,
                sheetColor: UInt32? = nil, borderColor: UInt32? = nil, displayUnit: Int? = nil) {
        self.size = size; self.portrait = portrait; self.useCustomSheet = useCustomSheet
        self.customWidth = customWidth; self.customHeight = customHeight; self.xZones = xZones; self.yZones = yZones
        self.marginWidth = marginWidth; self.borderOn = borderOn; self.titleBlockOn = titleBlockOn
        self.titleBlockStyle = titleBlockStyle; self.referenceZonesOn = referenceZonesOn; self.referenceZoneStyle = referenceZoneStyle
        self.showTemplateGraphics = showTemplateGraphics; self.sheetColor = sheetColor; self.borderColor = borderColor; self.displayUnit = displayUnit
    }
}

extension Schematic {
    mutating func setSheetOptions(_ options: SchematicSheetOptions) throws(CommandError) {
        guard let id = drawingOrder.first, var node = nodes[id], case let .sheet(_, _, fonts) = node.content else { throw .invalidArgument("Missing sheet") }
        for value in [options.customWidth, options.customHeight].compactMap({ $0 }) where value <= 0 { throw .invalidArgument("Custom sheet dimensions must be positive") }
        if let value = options.marginWidth, value < 0 { throw .invalidArgument("Sheet margin must be nonnegative") }
        // The frame builder supports at most 64 columns and 26 lettered rows.
        if let value = options.xZones, !(1...64).contains(value) { throw .invalidArgument("Horizontal zones must be 1...64") }
        if let value = options.yZones, !(1...26).contains(value) { throw .invalidArgument("Vertical zones must be 1...26") }
        for value in [options.titleBlockStyle, options.referenceZoneStyle].compactMap({ $0 }) where !(0...1).contains(value) { throw .invalidArgument("Unknown sheet decoration style") }
        if let value = options.displayUnit, !(0...7).contains(value) { throw .invalidArgument("Unknown sheet display unit") }
        func flag(_ key: String, _ value: Bool?) { if let value { node.properties[key] = value ? "T" : "F" } }
        func integer(_ key: String, _ value: Int?) { if let value { node.properties[key] = String(value) } }
        func coordinate(_ key: String, _ value: Int64?) {
            if let value { node.properties[key] = String(value / 100_000); node.properties[key + "_FRAC"] = value % 100_000 == 0 ? nil : String(value % 100_000) }
        }
        if let size = options.size { node.properties["SHEETSTYLE"] = String(size.style) }
        if let portrait = options.portrait { node.properties["WORKSPACEORIENTATION"] = portrait ? "1" : "0" }
        flag("USECUSTOMSHEET", options.useCustomSheet)
        coordinate("CUSTOMX", options.customWidth); coordinate("CUSTOMY", options.customHeight)
        integer("CUSTOMXZONES", options.xZones); integer("CUSTOMYZONES", options.yZones); coordinate("CUSTOMMARGINWIDTH", options.marginWidth)
        flag("BORDERON", options.borderOn); flag("TITLEBLOCKON", options.titleBlockOn); integer("DOCUMENTBORDERSTYLE", options.titleBlockStyle)
        flag("REFERENCEZONESON", options.referenceZonesOn.map { !$0 }); integer("REFERENCEZONESTYLE", options.referenceZoneStyle)
        flag("SHOWTEMPLATEGRAPHICS", options.showTemplateGraphics); integer("DISPLAY_UNIT", options.displayUnit)
        if let color = options.sheetColor { node.areaColor = color; node.properties["AREACOLOR"] = String(color) }
        if let color = options.borderColor { node.color = color; node.properties["COLOR"] = String(color) }
        func storedInteger(_ key: String) throws(CommandError) -> Int {
            guard let value = Int((node.properties[key] ?? "0").trimmingCharacters(in: .whitespaces)) else { throw .invalidArgument("Invalid sheet integer \(key)") }
            return value
        }
        func ticks(_ key: String) throws(CommandError) -> Int64 {
            let whole = Int64(try storedInteger(key)), fraction = Int64(try storedInteger(key + "_FRAC"))
            let (value, overflow) = whole.multipliedReportingOverflow(by: 100_000)
            let (result, carry) = value.addingReportingOverflow(fraction)
            guard !overflow, !carry else { throw .invalidArgument("Sheet coordinate overflow") }
            return result
        }
        let style = try storedInteger("SHEETSTYLE")
        let size = SchematicSheetSize.allCases.indices.contains(style) ? SchematicSheetSize.allCases[style] : .a4
        var (width, height) = size.dimensions
        let custom = ["T", "TRUE"].contains(node.properties["USECUSTOMSHEET"]?.uppercased() ?? "")
        if custom { width = try ticks("CUSTOMX"); height = try ticks("CUSTOMY") }
        else if try storedInteger("WORKSPACEORIENTATION") == 1 { swap(&width, &height) }
        guard width > 0, height > 0 else { throw .invalidArgument("Custom sheet dimensions must be positive") }
        if custom, options.useCustomSheet == true || options.customWidth != nil || options.customHeight != nil || options.marginWidth != nil {
            let margin = try ticks("CUSTOMMARGINWIDTH")
            guard margin >= 0, margin <= (min(width, height) - 1) / 2 else { throw .invalidArgument("Sheet margin must leave a positive drawing area") }
        }
        node.content = .sheet(width: width, height: height, fonts: fonts)
        try nodes.update(id, to: node)
    }
}
