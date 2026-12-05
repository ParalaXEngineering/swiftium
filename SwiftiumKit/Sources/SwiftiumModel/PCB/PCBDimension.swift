/// Saved dimension geometry, shared by viewing and manufacturing.
public struct PCBDimension: Equatable, Sendable {
    public struct Point: Equatable, Sendable {
        public let x, y: Double
        public init(x: Double, y: Double) { self.x = x; self.y = y }
    }
    public struct Line: Equatable, Sendable {
        public let start, end: Point
        public let width: Double
        public init(start: Point, end: Point, width: Double) { self.start = start; self.end = end; self.width = width }
    }
    public let layer: PcbLayer
    public let lines: [Line]
    public let text: String
    public let textPosition: Point
    public let textHeight, textWidth, textAngle: Double
    public let mirrored: Bool
    public let textGap: Double
    /// The `Dimensions6` record slot (`Board.dimensionRecords`) this geometry was decoded from.
    public let slot: UInt32
    public init(layer: PcbLayer, lines: [Line], text: String, textPosition: Point, textHeight: Double, textWidth: Double, textAngle: Double, mirrored: Bool, textGap: Double = 0, slot: UInt32 = 0) {
        self.layer = layer; self.lines = lines; self.text = text; self.textPosition = textPosition
        self.textHeight = textHeight; self.textWidth = textWidth; self.textAngle = textAngle; self.mirrored = mirrored
        self.textGap = textGap; self.slot = slot
    }
}

/// A dimension by its `Dimensions6` record slot: `Dimension(3)`.
public typealias DimensionID = ID<PCBDimensionRecord.Dimension>

/// One `Dimensions6` record as saved, whether Swiftium decodes its geometry or not: the record's bytes as stored
/// (`bytes`), the `uint16` prefix and the properties in file order (a parsed view whose ranges point into `bytes`, so a writer
/// replaces one value's bytes and leaves every other byte as stored), and the typed values of the keys the spec confirms (`values`).
public struct PCBDimensionRecord: Equatable, Sendable {
    /// The kind of `DimensionID` (its description names it).
    public enum Dimension {}
    public struct Property: Equatable, Sendable {
        /// As stored (case kept, surrounding spaces trimmed).
        public var key: String
        /// Raw bytes (Windows-1252 text; a trailing CR is not part of it).
        public var value: [UInt8]
        /// The key and value bytes within `PCBDimensionRecord.bytes` (empty for a property made by an edit, not read).
        public var keyRange, valueRange: Range<Int>
        public init(key: String, value: [UInt8], keyRange: Range<Int> = 0..<0, valueRange: Range<Int> = 0..<0) {
            self.key = key; self.value = value; self.keyRange = keyRange; self.valueRange = valueRange
        }
    }
    /// Exact coordinates in ticks (1/10000 mil).
    public struct Point: Equatable, Sendable {
        public var x, y: Int64
        public init(x: Int64, y: Int64) { self.x = x; self.y = y }
    }
    /// One `TEXT<i>X/Y/ANGLE/MIRROR` placement.
    public struct TextPlacement: Equatable, Sendable {
        /// The `<i>` of the keys (gaps in the record's indices are kept).
        public var index: Int = 1
        public var position: Point?
        public var angle: Double?
        public var mirrored: Bool?
        public init(index: Int = 1, position: Point? = nil, angle: Double? = nil, mirrored: Bool? = nil) { self.index = index; self.position = position; self.angle = angle; self.mirrored = mirrored }
    }
    /// The values of the Confirmed keys, nil when absent or unreadable; lengths in ticks, angles in degrees.
    public struct Values: Equatable, Sendable {
        /// `DIMENSIONKIND`: 1 linear, 2 angular, 3 radial, 4 leader, 5 datum, 6 baseline, 7 centre, 8 unknown, 9 linear
        /// diameter, 10 radial diameter.
        public var kind: Int?
        /// `DIMENSIONLAYER_V7`, `DIMENSIONLAYER`, `LAYER_V7`, `LAYER`: the first present.
        public var layer: PcbLayer?
        /// `REFERENCE<i>POINTX/Y` for `i` below `REFERENCES_COUNT`.
        public var references: [Point?] = []
        /// `OBJECTID` (13), `ANGLESTEP`, `FONTNAME`, `REFERENCES_COUNT`.
        public var objectID: Int?
        public var angleStep: Double?
        public var fontName: String?
        public var referencesCount: Int?
        /// `TEXT<i>X/Y/ANGLE/MIRROR` from `i` 1 while any of the four keys is present.
        public var texts: [TextPlacement] = []
        /// The first placement (`TEXT1...`).
        public var text: Point? { texts.first?.position }
        public var textAngle: Double? { texts.first?.angle }
        public var textMirrored: Bool? { texts.first?.mirrored }
        /// `HEIGHT` (extension height) and `ANGLE` (dimension angle).
        public var height: Int64?
        public var angle: Double?
        public var lineWidth, arrowSize, arrowLineWidth, arrowLength: Int64?
        public var extensionOffset, extensionLineWidth, extensionPickGap: Int64?
        public var textHeight, textWidth, textLineWidth, textGap: Int64?
        /// `ARROWPOSITION` (`Inside`, `Outside`), `TEXTPOSITION`, `TEXTDIMENSIONUNIT` (`Mils`, `Millimeters`, `Inches`, `Centimeters`).
        public var arrowPosition, textPosition, unit: String?
        public var precision: Int?
        /// `TEXTPREFIX` / `TEXTSUFFIX`, their `UNIV` charlist when present and readable.
        public var prefix, suffix: String?
        /// `FONT`, `USETTFONTS`, `BOLD`, `ITALIC`.
        public var font: String?
        public var trueType, bold, italic: Bool?
        /// Likely keys, for display only: `DIMENSIONLOCKED`, `TEXTFORMAT`, `STYLE`.
        public var locked: Bool?
        public var textFormat, style: String?
        public init() {}
    }
    public let slot: UInt32
    /// The record's leading `uint16` (equal to `DIMENSIONKIND` in every sample).
    public var prefix: UInt16
    /// The record exactly as stored: prefix, length, property text and terminator (empty for a record not read from a file).
    public var bytes: [UInt8]
    public var properties: [Property]
    public var values: Values
    public init(slot: UInt32, prefix: UInt16, bytes: [UInt8] = [], properties: [Property], values: Values) {
        self.slot = slot; self.prefix = prefix; self.bytes = bytes; self.properties = properties; self.values = values
    }

    /// "Linear Dimension", ... by `DIMENSIONKIND`.
    public var kindName: String {
        switch values.kind {
        case 1: "Linear Dimension"
        case 2: "Angular Dimension"
        case 3: "Radial Dimension"
        case 4: "Leader Dimension"
        case 5: "Datum Dimension"
        case 6: "Baseline Dimension"
        case 7: "Center Dimension"
        case 9: "Linear Diameter Dimension"
        case 10: "Radial Diameter Dimension"
        default: "Dimension"
        }
    }
}
