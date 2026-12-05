import Foundation
import SwiftiumModel

/// The schematic display theme (Settings > Display), applied to the scene build input only: the model, the undo history and
/// saved files keep the stored colours, and new objects keep Altium's defaults.
public enum SchematicTheme: String, CaseIterable, Sendable {
    /// Every colour as stored.
    case altium
    /// Apple-native tones on warm off-white paper, for colours left at Altium's default.
    case swiftium

    public var title: String { self == .altium ? "Altium" : "Swiftium" }

    public struct Key: Hashable, Sendable {
        public var record: Int, property: String
        public init(_ record: Int, _ property: String) { self.record = record; self.property = property }
    }

    /// Altium's default colour (`color-bgr`) per record kind and property: the most frequent value over the SchDoc and SchLib
    /// corpus (`swiftium schematic-colors`). Written here as RGB.
    public static let altiumDefaults: [Key: UInt32] = {
        var table: [Key: UInt32] = [:]
        func set(_ record: Int, _ color: UInt32?, area: UInt32? = nil, text: UInt32? = nil) {
            if let color { table[.init(record, "COLOR")] = bgr(color) }
            if let area { table[.init(record, "AREACOLOR")] = bgr(area) }
            if let text { table[.init(record, "TEXTCOLOR")] = bgr(text) }
        }
        set(1, 0x800000, area: 0xFFFFB0)                       // component (override colours)
        set(2, 0x000000)                                       // pin
        set(3, 0xFF0000)                                       // IEEE symbol
        set(4, 0x000080)                                       // text string
        set(5, 0xFF0000)                                       // bezier
        set(6, 0x0000FF)                                       // polyline
        set(7, 0x0000FF, area: 0x0000FF)                       // polygon
        set(8, 0x0000FF, area: 0x0000FF)                       // ellipse (fill: file majority, see the doc)
        set(9, 0x800000, area: 0x800000)                       // pie
        set(10, 0x0000FF, area: 0x0000FF)                      // round rectangle
        set(11, 0x0000FF)                                      // elliptical arc
        set(12, 0x0000FF)                                      // arc (file majority, see the doc)
        set(13, 0x0000FF)                                      // line
        set(14, 0x800000, area: 0xFFFFB0)                      // rectangle
        set(15, 0x800000, area: 0x80FF80)                      // sheet symbol
        set(16, 0x800000, area: 0xFFFF80, text: 0x800000)      // sheet entry
        set(17, 0x800000)                                      // power port
        set(18, 0x800000, area: 0xFFFF80, text: 0x800000)      // port
        set(22, 0xFF0000)                                      // no ERC
        set(25, 0x800000)                                      // net label
        set(26, 0x000080)                                      // bus
        set(27, 0x000080)                                      // wire
        set(28, 0x000000, area: 0xFFFFFF, text: 0x000000)      // text frame
        set(29, 0x800000)                                      // junction
        set(30, 0x000000)                                      // image border
        set(31, 0x000000, area: 0xFFFCF8)                      // sheet border and paper
        set(32, 0x000080); set(33, 0x000080); set(34, 0x000080) // sheet name, sheet file name, designator
        set(37, 0x000080)                                      // bus entry
        set(41, 0x000080)                                      // parameter
        set(43, 0xFF0000)                                      // directive
        set(209, 0x000000, area: 0xFFFF96, text: 0x000000)     // note
        set(215, 0x8F9EC9, area: 0xEDF2FB)                     // harness connector
        set(216, 0x003A70, area: 0xFFFF80, text: 0x003A70)     // harness entry
        set(217, 0x000080)                                     // harness type
        set(218, 0xADBCE7)                                     // signal harness
        set(225, 0xFF0000, area: 0xFFFFFF)                     // blanket
        return table
    }()

    /// Swiftium's tone for each Altium default value (BGR to BGR); a default with no tone here (harness colours) stays.
    static let swiftiumTones: [UInt32: UInt32] = {
        let rgb: [(UInt32, UInt32)] = [
            (0x000000, 0x1D1D1F), (0x800000, 0xA8402F), (0xFF0000, 0xFF3B30), (0x000080, 0x24478F), (0x0000FF, 0x0A64D8),
            (0xFFFFB0, 0xFFF5CF), (0x80FF80, 0xD3F2DA), (0xFFFF80, 0xFFEFA6), (0xFFFF96, 0xFFF1B8), (0xFFFFFF, 0xFDFBF6),
            (0xFFFCF8, 0xFAF7F0),
        ]
        return Dictionary(uniqueKeysWithValues: rgb.map { (bgr($0.0), bgr($0.1)) })
    }()

    static func bgr(_ rgb: UInt32) -> UInt32 { (rgb & 0xFF) << 16 | (rgb & 0xFF00) | (rgb >> 16 & 0xFF) }

    /// The paper of a symbol (a SchLib item has no sheet record) and what a net highlight fades toward.
    public var paper: SceneColor {
        self == .altium ? .init(red: 1, green: 1, blue: 1) : .init(red: 0xFA / 255, green: 0xF7 / 255, blue: 0xF0 / 255)
    }
    /// Schematic mask highlight (canvas and Net Probe tiles): the rest faded toward the `paper` by this much (straight alpha over it).
    public static let highlightDim: Float = 0.72

    /// What this theme draws for a record kind's default colour (Settings previews).
    public func defaultColor(_ record: SchematicRecord, _ property: String = "COLOR") -> SceneColor {
        let stored = Self.altiumDefaults[.init(record.rawValue, property)] ?? 0
        let v = self == .swiftium ? Self.swiftiumTones[stored] ?? stored : stored
        return .init(red: Float(v & 0xFF) / 255, green: Float(v >> 8 & 0xFF) / 255, blue: Float(v >> 16 & 0xFF) / 255)
    }

    /// `sheet` with each colour that equals Altium's default for its record kind and property replaced by the theme's tone;
    /// every other value is a user choice and stays. The Altium theme returns `sheet` itself. Only the records drawn (the
    /// drawing order: an editor's preview cuts it to what it draws, editor-ux I1).
    public func applied(to sheet: Schematic) -> Schematic {
        guard self == .swiftium else { return sheet }
        var out = sheet
        for id in sheet.drawingOrder {
            guard let before = sheet.nodes[id] else { continue }
            let node = applied(to: before)
            if node != before { try? out.nodes.update(id, to: node) }
        }
        return out
    }

    /// The same tones for a single drawn record, without copying and mutating a document table.
    public func applied(to stored: SchematicNode) -> SchematicNode {
        guard self == .swiftium else { return stored }
        var node = stored
        func tone(_ property: String, _ value: UInt32) -> UInt32? {
            Self.altiumDefaults[.init(node.recordKind, property)] == value ? Self.swiftiumTones[value] : nil
        }
        if let v = tone("COLOR", node.color) { node.color = v; if node.properties["COLOR"] != nil { node.properties["COLOR"] = String(v) } }
        // A sheet without AREACOLOR is white (not the default paper).
        let area = node.recordKind == 31 && node.properties["AREACOLOR"] == nil ? 0xFFFFFF : node.areaColor
        if let v = tone("AREACOLOR", area) { node.areaColor = v; if node.properties["AREACOLOR"] != nil { node.properties["AREACOLOR"] = String(v) } }
        // Text frames and notes draw a missing TEXTCOLOR black; ports and entries fall back to COLOR (already toned).
        let text = node.properties["TEXTCOLOR"].flatMap { UInt32($0) } ?? ([28, 209].contains(node.recordKind) ? 0 : nil)
        if let text, let v = tone("TEXTCOLOR", text) { node.properties["TEXTCOLOR"] = String(v) }
        return node
    }

}

extension SchematicNode {
    /// A new record of `record` with Altium's default values whatever the display theme (it never reaches the file), before its
    /// points are set: the symbol and sheet tools' template. Closed shapes are filled, as in Altium. Corpus majorities (altium-
    /// format 10, 11): 200 mil round rectangle corners; text frames wrapped, clipped, left aligned with the stored
    /// `TEXTMARGIN_FRAC=5`, no border or fill; a bar power port pointing up (`VCC`); a left-right port 500 mil long; a thin
    /// cross no-ERC marker; a filled, bordered note. `offSheet`: a power port record as an off-sheet connector.
    public static func altiumDefault(_ record: SchematicRecord, offSheet: Bool = false) -> SchematicNode {
        let content: SchematicContent
        switch record {
        case .pin: content = .pin(length:2_000_000,conglomerate:0x18,name:"Pin",designator:"1")
        case .polygon,.blanket: content = .path([],closed:true)
        case .polyline,.bezier,.line,.wire,.bus,.busEntry,.signalHarness: content = .path([],closed:false)
        case .rectangle,.roundRectangle,.textFrame,.note,.sheetSymbol,.harnessConnector: content = .rectangle(.init())
        case .arc,.pie,.ellipticalArc: content = .arc(radiusX:1,radiusY:1,start:0,end:90)
        case .image: content = .image(corner: .init())
        case .ellipse: content = .ellipse(radiusX:1,radiusY:1)
        case .parameter: content = .text("Value")
        case .netLabel: content = .text("NetLabel1")
        case .junction: content = .junction(size:0)
        case .powerPort: content = .power(name:offSheet ? "OffSheet" : "VCC",style:offSheet ? 0 : 2)
        case .port: content = .port(name:"Port",width:5_000_000,height:1_000_000,style:3)
        case .noERC,.sheetEntry,.harnessEntry: content = .unsupported
        case .parameterSet: content = .container
        default: content = .text("Text")
        }
        var node = SchematicNode(recordKind:record.rawValue,content:content)
        let defaults = SchematicTheme.altiumDefaults
        node.color = defaults[.init(record.rawValue,"COLOR")] ?? 0; node.areaColor = defaults[.init(record.rawValue,"AREACOLOR")] ?? 0
        node.solid = [.rectangle,.roundRectangle,.polygon,.ellipse,.pie,.note,.sheetSymbol].contains(record)
        switch record {
        case .roundRectangle: node[coordinate:"CORNERXRADIUS"] = 2_000_000; node[coordinate:"CORNERYRADIUS"] = 2_000_000
        case .textFrame: node.properties = ["TEXT":"Text","WORDWRAP":"T","CLIPTORECT":"T","ALIGNMENT":"1","TEXTMARGIN_FRAC":"5"]
        case .note: node.properties = ["TEXT":"Note","SHOWBORDER":"T","WORDWRAP":"T","CLIPTORECT":"T","ALIGNMENT":"1","TEXTMARGIN":"5"]
        case .parameter: node.properties["NAME"] = "Parameter"
        case .powerPort:
            node.properties["SHOWNETNAME"] = "T"; node.orientation = offSheet ? 2 : 1
            if offSheet { node.properties["ISCROSSSHEETCONNECTOR"] = "T" }
        case .port: node.properties = ["TEXTCOLOR":String(defaults[.init(18,"TEXTCOLOR")] ?? 0)]
        case .noERC: node.properties = ["SYMBOL":"Thin Cross","ISACTIVE":"T","SUPPRESSALL":"T"]; node.orientation = 1
        // Sheet symbols, entries, harnesses, directives and blankets as the corpus stores them.
        case .sheetSymbol: node.lineWidth = 0; node.properties = ["SYMBOLTYPE":"Normal"]
        case .sheetEntry,.harnessEntry:
            node.properties = ["TEXTCOLOR":String(defaults[.init(record.rawValue,"TEXTCOLOR")] ?? 0),"TEXTFONTID":"1","TEXTSTYLE":"Full","NAME":"Entry"]
            if record == .sheetEntry { node.properties["ARROWKIND"] = "Block & Triangle" }
        case .harnessConnector: node.properties = ["HARNESSCONNECTORSIDE":"1"]
        case .signalHarness: node.lineWidth = 2
        case .parameterSet: node.properties = ["NAME":"Parameter Set"]
        case .blanket: node.lineStyle = 1; node.properties = ["LINESTYLEEXT":"1"]
        case .designator: node.properties = ["NAME":"Designator","READONLYSTATE":"1"]
        default: break
        }
        return node
    }

    /// A new record drawn through `points` (the SchLib tools and `sheet-script place`, D2-D4): at the first point; a path
    /// through every point; a rectangle to the second corner; an arc or pie from its centre, a point giving its radius and
    /// start angle and one its end angle (with two points, the whole circle); an ellipse from its centre, a point giving its X
    /// radius and one its Y radius (an elliptical arc then its start and end angles). A sheet symbol or harness connector
    /// spans its two corners; a blanket is drawn through its vertices or, with two, the rectangle they span.
    public mutating func place(through points: [SchematicPoint]) throws(CommandError) {
        guard let a = points.first else { return }
        let b = points.count > 1 ? points[1] : a
        func angle(_ p: SchematicPoint) -> Double {
            let degrees = (atan2(Double(p.y)-Double(a.y),Double(p.x)-Double(a.x))*180 / .pi*1000).rounded()/1000
            return degrees < 0 ? degrees+360 : degrees+0
        }
        func length(_ value: Double) throws(CommandError) -> Int64 {
            guard value.rounded() < 1e15 else { throw .invalidArgument("Drawing extent overflow") }
            return max(1,Int64(value.rounded()))
        }
        /// X radius from the second point, Y radius from the third (the X radius until then).
        func radii() throws(CommandError) -> (x: Int64,y: Int64) {
            let x = try length(abs(Double(b.x)-Double(a.x)))
            return (x,points.count > 2 ? try length(abs(Double(points[2].y)-Double(a.y))) : x)
        }
        location = a
        switch content {
        case let .path(_,closed): content = .path(points,closed:closed)
        case .rectangle: content = .rectangle(b)
        case .image: content = .image(corner: b)
        case .arc where record == .ellipticalArc:
            let (x,y) = try radii(),start = points.count > 3 ? angle(points[3]) : 0
            content = .arc(radiusX:x,radiusY:y,start:start,end:points.count > 4 ? angle(points[4]) : start+360)
        case .arc:
            let r = try length(hypot(Double(b.x)-Double(a.x),Double(b.y)-Double(a.y))),start = angle(b)
            content = .arc(radiusX:r,radiusY:r,start:start,end:points.count > 2 ? angle(points[2]) : start+360)
        case .ellipse: let (x,y) = try radii(); content = .ellipse(radiusX:x,radiusY:y)
        // Altium's two clicks: the first anchors an end, the second sets the length along the port's axis (its left or top end
        // is stored); one point keeps the width.
        case let .port(name,_,height,style) where points.count > 1:
            let vertical = style >= 4
            location = vertical ? .init(x:a.x,y:max(a.y,b.y)) : .init(x:min(a.x,b.x),y:a.y)
            content = .port(name:name,width:try length(abs(vertical ? Double(b.y)-Double(a.y) : Double(b.x)-Double(a.x))),height:height,style:style)
        default: break
        }
        let (low,high) = (SchematicPoint(x:min(a.x,b.x),y:min(a.y,b.y)),SchematicPoint(x:max(a.x,b.x),y:max(a.y,b.y)))
        switch record {
        // Stored from the top-left corner; a harness leaves a connector on its right, at its middle in 100 mil steps (a 300 mil
        // connector at 200 mil, as in the corpus).
        case .sheetSymbol?,.harnessConnector?:
            location = .init(x:low.x,y:high.y); content = .rectangle(.init(x:high.x,y:low.y))
            if record == .harnessConnector { self[coordinate:"PRIMARYCONNECTIONPOSITION"] = ((high.y-low.y)/2+500_000)/1_000_000*1_000_000 }
        // Two corners give the rectangle; LOCATION and CORNER hold the bounds.
        case .blanket?:
            if points.count == 2 { content = .path([.init(x:low.x,y:high.y),high,.init(x:high.x,y:low.y),low],closed:true) }
            fitBlanketBounds()
        default: break
        }
    }

    /// A sheet or harness entry on the edge of `box` (its sheet symbol or harness connector) nearest `p`: Altium's `SIDE` and
    /// distance from the top (left and right sides) or the left (top and bottom) in 100 mil steps and millionths (`_FRAC1`).
    public mutating func place(on box: SchematicNode, at p: SchematicPoint) throws(CommandError) {
        guard case let .rectangle(corner) = box.content, [.sheetSymbol,.harnessConnector].contains(box.record) else { throw .invalidArgument("An entry goes on a sheet symbol or harness connector") }
        let top = box.location, edges = [abs(p.x-top.x),abs(p.x-corner.x),abs(p.y-top.y),abs(p.y-corner.y)]
        let side = edges.indices.min { edges[$0] < edges[$1] }!
        let d = side < 2 ? min(max(top.y-p.y,0),top.y-corner.y) : min(max(p.x-top.x,0),corner.x-top.x)
        try place(on: box, side: SchematicSide(rawValue: side)!, distance: d)
    }
    /// Property edits keep the chosen side even at a corner shared by two edges.
    public mutating func place(on box: SchematicNode, side: SchematicSide, distance: Int64) throws(CommandError) {
        guard case let .rectangle(corner) = box.content, [.sheetSymbol,.harnessConnector].contains(box.record) else { throw .invalidArgument("An entry goes on a sheet symbol or harness connector") }
        let extent = side == .left || side == .right ? box.location.y.subtractingReportingOverflow(corner.y) : corner.x.subtractingReportingOverflow(box.location.x)
        guard !extent.overflow, extent.partialValue >= 0 else { throw .invalidArgument("Invalid entry box extent") }
        let d = min(max(distance, 0), extent.partialValue)
        properties["SIDE"] = side == .left ? nil : String(side.rawValue)
        properties["DISTANCEFROMTOP"] = d/1_000_000 == 0 ? nil : String(d/1_000_000)
        properties["DISTANCEFROMTOP_FRAC1"] = d%1_000_000 == 0 ? nil : String(d%1_000_000)
    }
}

extension Schematic {
    /// What Altium's Place command for `record` puts down through `points` (`SchematicNode.altiumDefault`, `place(through:)`),
    /// as a fragment for `SchematicEdit.insert`: the record named `text` (a net label's or text's text, a port's or power
    /// port's name, a sheet entry's or harness entry's name, a directive's label) with the records it comes with: a sheet
    /// symbol's designator (`text`) and file name (`file`) above its top-left corner, a harness connector's type (`text`) at
    /// its right, a directive's `parameters` (hidden, at its location; `ClassName` makes a net class, `DifferentialPair` a pair).
    public static func placing(_ record: SchematicRecord, through points: [SchematicPoint], text: String? = nil, file: String? = nil,
                               parameters: [(name: String, value: String)] = [], offSheet: Bool = false) throws(CommandError) -> Schematic {
        var node = SchematicNode.altiumDefault(record, offSheet: offSheet)
        if case .rectangle = node.content, points.count < 2 { throw .invalidArgument("\(record) needs two corners") }
        try node.place(through: points)
        var children: [SchematicNode] = []
        func child(_ kind: SchematicRecord, _ value: String, _ at: SchematicPoint, hidden: Bool = false, name: String? = nil) {
            var c = SchematicNode.altiumDefault(kind); c.content = .text(value); c.location = at; c.hidden = hidden
            if let name { c.properties["NAME"] = name }
            children.append(c)
        }
        switch (record, node.content) {
        case (.sheetSymbol, _): child(.sheetName, text ?? "Designator", .init(x: node.location.x, y: node.location.y + 1_000_000)); child(.sheetFileName, file ?? "File Name", node.location)
        case let (.harnessConnector, .rectangle(corner)): child(.harnessType, text ?? "Harness", .init(x: corner.x, y: (node.location.y + corner.y) / 2))
        case (.parameterSet, _):
            if let text { node.properties["NAME"] = text }
            for p in parameters { child(.parameter, p.value, node.location, hidden: true, name: p.name) }
        // An entry's point is its edge distance (`place(on:at:)`), not a location.
        case (.sheetEntry, _), (.harnessEntry, _): node.location = .init(); if let text { node.properties["NAME"] = text }
        case let (_, .text(value)): node.content = .text(text ?? value)
        case let (_, .power(name, style)): node.content = .power(name: text ?? name, style: style)
        case let (_, .port(name, width, height, style)): node.content = .port(name: text ?? name, width: width, height: height, style: style)
        case (.textFrame, _), (.note, _): if let text { node.properties["TEXT"] = text }
        default: break
        }
        var fragment = Schematic()
        let root = fragment.nodes.append(node)
        fragment.drawingOrder = [root]
        for var c in children { c.parent = root; fragment.drawingOrder.append(fragment.nodes.append(c)) }
        return fragment
    }
}
