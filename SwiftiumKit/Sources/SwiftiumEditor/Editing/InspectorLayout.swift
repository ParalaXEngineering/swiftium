import SwiftiumModel
import SwiftiumSession

/// Editor-ux J5: the properties modal of each object kind as its design-canvas board:
/// sections of label-column rows over the schema keys (`LibraryProperties`). Every editable key has a row in a named section
/// (`InspectorLayoutRuleTests`); a key the board does not place goes into a trailing More section, so no field is lost, which is
/// meant only for read-only facts. A board row without a key in the object's schema is left out (rows wait for keys to come).
public struct InspectorRow: Equatable, Sendable {
    public var label: String
    public var keys: [String]
    /// Per key: a field's inside prefix (X, Y, W, H, Start), a flag's checkbox title, or `eye` / `!eye` for an icon toggle
    /// (on when the flag is Yes / No), `link` for the keep-aspect toggle, or `Yes|No` titles for a two-segment flag. Empty: X and Y
    /// for a pair of lengths, the key for a flag.
    public var captions: [String] = []
    public init(_ label: String, _ keys: String..., captions: [String] = []) { self.label = label; self.keys = keys; self.captions = captions }
    public func caption(_ i: Int) -> String? { captions.indices.contains(i) && !captions[i].isEmpty ? captions[i] : nil }
}

public struct InspectorBlock: Equatable, Sendable {
    public var title: String
    public var rows: [InspectorRow]
    public init(_ title: String, _ rows: InspectorRow...) { self.title = title; self.rows = rows }
    public init(title: String, rows: [InspectorRow]) { self.title = title; self.rows = rows }
}

public enum InspectorLayout {
    /// The board an object follows: PCB arcs and strings have their own (their kind names are the symbol ones).
    public static func board(_ object: LibraryObject) -> String {
        switch object.primitive {
        case .arc: "PCB Arc"
        case .text: "PCB String"
        default: LibraryProperties.kind(object)
        }
    }
    /// Facts shown in the identity line rather than as rows, when read-only.
    public static let summaryKeys = ["Segments", "Length", "Library reference", "Font type", "Sheet"]

    /// Kinds with a board in the canvas: their More section starts collapsed (the board is what shows).
    public static let designed: Set<String> = ["Wire", "Bus", "Blanket", "Bus Entry", "Power Port", "Net Label", "Part", "Pin", "Sheet Symbol", "Harness Connector", "Text", "Text Frame", "Note",
        "Rectangle", "Round Rectangle", "Arc", "Elliptical Arc", "Ellipse", "Pie", "Polygon", "Polyline", "Line", "Bezier", "Image",
        "Track", "Pad", "Via", "PCB Arc", "PCB String", "Fill", "Region"]
    /// QM-U3 (a4): the kinds the identity's toggle bar offers, by board (a PcbLib arc has its own). Full Circle is an Arc of 0 to
    /// 360 degrees (a full circle); Line only for a stored line or a two-vertex polyline.
    public static func family(_ board: String, _ object: LibraryObject) -> [String] {
        switch board {
        case "Rectangle", "Round Rectangle": return ["Rectangle", "Round Rectangle"]
        case "Arc", "Elliptical Arc", "Ellipse", "Pie": return ["Arc", "Full Circle", "Elliptical Arc", "Ellipse", "Pie"]
        case "Polyline", "Polygon", "Bezier", "Line":
            guard case let .node(n) = object.primitive, case let .path(points, _) = n.content else { return [] }
            return ["Polyline", "Polygon", "Bezier"] + (board == "Line" || board == "Polyline" && points.count == 2 ? ["Line"] : [])
        case "PCB Arc": return ["Arc", "Full Circle"]
        default: return []
        }
    }

    private static let position = InspectorRow("Position", "X", "Y"), rotation = InspectorRow("Rotation", "Orientation")
    /// A boxed shape's first corner and size, then its second corner (the same box, kept editable rather than in More).
    private static let corners = [InspectorRow("Position", "X1", "Y1"), InspectorRow("Size", "Width", "Height", captions: ["W", "H"]), InspectorRow("Corner 2", "X2", "Y2")]
    /// QM a5: a boxed shape's Border and Fill sections, an open shape's Line section.
    private static let border = InspectorBlock("Border", .init("Border", "Show border", "Color", captions: ["Show"]), .init("Width", "Line width"), .init("Style", "Line style"))
    private static let outline = [InspectorRow("Width", "Line width"), InspectorRow("Style", "Line style"), InspectorRow("Color", "Color")]
    private static let fill = InspectorBlock("Fill", .init("Fill", "Filled", "Fill color", captions: ["Solid"]), .init("", "Transparent", captions: ["Transparent (draw behind objects)"]))
    /// The PcbLib primitive flags (header Locked and Keepout).
    private static let pcbOptions = InspectorRow("Options", "Locked", "Keepout", captions: ["Locked", "Keepout"])
    /// A pin's name or designator text: custom position and font (the font and colour rows once custom).
    private static func pinText(_ label: String) -> InspectorBlock {
        .init(label + " Text", .init("Position", label + " custom position", captions: ["Custom"]), .init("Margin", label + " margin"), .init("Orientation", label + " orientation"),
              .init("Relative to", label + " relative to"), .init("Font", label + " custom font", label + " font", captions: ["Custom"]), .init("Color", label + " color"))
    }
    /// The SchLib symbol's part and display mode: on the boards of objects that can live in a symbol (sheet contexts offer them only
    /// for a placed multi-part Part: its shown part, `LibraryProperties.placedPart`).
    private static let parts = InspectorBlock("Symbol", InspectorRow("Part", "Part"), InspectorRow("Mode", "Display mode"))
    /// Keys the modal leaves out: an owner part below the symbol's parts (OWNERPARTID -1, which the schema names "Part -1").
    public static func hidden(_ p: LibraryProperty) -> Bool { p.key == "Part" && p.value.hasPrefix("Part -") }

    /// The board's sections, in order.
    public static func blocks(_ board: String) -> [InspectorBlock] {
        switch board {
        case "Wire", "Bus", "Signal Harness", "Blanket":
            return [.init("Properties", .init("Width", "Line width"), .init("Style", "Line style"), .init("Color", "Color"), .init(board == "Bus" ? "Bus name" : "Net", "Net"), .init("Harness", "Harness type")),
                    .init("Vertices", .init("", "Vertices")), parts]
        case "Bus Entry":
            return [.init("Location", .init("", "Vertices")), .init("Properties", .init("Width", "Line width"), .init("Color", "Color"), .init("Net", "Net"))]
        case "Power Port", "Off Sheet Connector":
            return [.init("Location", position, rotation),
                    .init("Properties", .init("Net name", "Name", "Show net name", captions: ["", "eye"]), .init("Style", "Style"), .init("Color", "Color"), .init("Net", "Net")),
                    .init("Font", .init("Family", "Font"))]
        case "Net Label":
            return [.init("Location", position, rotation), .init("Properties", .init("Net name", "Text"), .init("Color", "Color"), .init("Net", "Net")),
                    .init("Text", .init("Font", "Font"), .init("Anchor", "Justification", "Mirrored", captions: ["", "Mirror"]))]
        case "Port":
            return [.init("Location & Size", position, .init("Size", "Width", "Height", captions: ["W", "H"]), .init("", "Autosize", captions: ["Autosize"])),
                    .init("Properties", .init("Name", "Name"), .init("I/O type", "IO type"), .init("Style", "Style"), .init("Net", "Net"), .init("Harness", "Harness type")),
                    .init("Appearance", .init("Font", "Font"), .init("Border", "Border width"), .init("Colors", "Border color", "Fill color", "Text color", captions: ["Border", "Fill", "Text"]))]
        case "Text":
            return [.init("Location", position, rotation), .init("Content", .init("Text", "Text")),
                    .init("Text Style", .init("Font", "Font"), .init("Color", "Color"), .init("Anchor", "Justification", "Mirrored", captions: ["", "Mirror"])), parts]
        case "Parameter", "Designator":
            return [.init(board, .init("Name", "Name", "Show name", captions: ["", "eye"]), .init("Value", "Value", "Hidden", captions: ["", "!eye"]),
                          .init("Text", "Text", "Hidden", captions: ["", "!eye"]), position, rotation, .init("Font", "Font"), .init("Color", "Color"),
                          .init("Anchor", "Justification", "Mirrored", "Name locked", "Value locked", "Auto position", captions: ["", "Mirror", "Lock name", "Lock value", "Auto position"])), parts]
        case "Text Frame":
            return [.init(title: "Location & Size", rows: corners),
                    .init("Text", .init("", "Text"), .init("Alignment", "Alignment"), .init("Margin", "Text margin"), .init("Options", "Word wrap", "Clip to area", captions: ["Word wrap", "Clip to frame"])),
                    .init("Font", .init("Family", "Font"), .init("Color", "Text color")), border, fill, parts]
        case "Note":
            return [.init("Note", .init("Author", "Author"), .init("", "Text")),
                    .init(title: "Location & Size", rows: corners),
                    .init("Text", .init("Font", "Font"), .init("Color", "Text color"), .init("Alignment", "Alignment"), .init("Margin", "Text margin"),
                          .init("Options", "Word wrap", "Clip to area", captions: ["Word wrap", "Clip to note"])), border, fill]
        case "Rectangle", "Round Rectangle", "Harness Connector", "Sheet Symbol":
            if board == "Sheet Symbol" || board == "Harness Connector" {
                return [.init("Properties", .init("Designator", "Designator"), .init("File name", "File name"), .init("File name", "File"), .init("Harness type", "Harness type"), .init("Sheet", "Sheet")),
                        .init(title: "Location & Size", rows: corners), .init(title: "Border", rows: outline), fill]
            }
            return [.init(title: "Geometry", rows: corners + [.init("Corner radius", "Corner X radius", "Corner Y radius")]), .init(title: "Border", rows: outline), fill, parts]
        case "Arc", "Elliptical Arc", "Ellipse", "Pie":
            return [.init("Geometry", .init("Center", "X", "Y"), .init("Radius", "Radius"), .init("Radius", "Radius X", "Radius Y"), .init("Angles", "Start angle", "End angle", captions: ["Start", "End"])),
                    .init(title: "Line", rows: outline), fill, parts]
        case "Polygon", "Polyline", "Line":
            return [.init(title: "Line", rows: outline),
                    .init("Line Ends", .init("Start", "Start line shape"), .init("End", "End line shape"), .init("Shape size", "Line shape size")),
                    .init("Vertices", .init("", "Vertices")), fill, parts]
        case "Bezier":
            return [.init("Line", .init("Width", "Line width"), .init("Color", "Color")), .init("Points", .init("", "Vertices")), parts]
        case "Image":
            return [.init("Source", .init("File", "File name"), .init("Storage", "Embedded", captions: ["Embedded|Linked"])),
                    .init("Geometry", corners[0], .init("Size", "Width", "Height", "Keep aspect", captions: ["W", "H", "link"]), corners[2]), border, parts]
        case "Part":
            return [.init("Properties", .init("Designator", "Designator"), .init("Comment", "Comment"), .init("Type", "Type"), .init("Description", "Description")),
                    .init("Source", .init("Design Item", "Design item"), .init("Design Item", "Design item ID"), .init("Library", "Source library"), .init("Path", "Library path"), .init("Symbol", "Library reference")),
                    .init("Location", position, rotation, .init("Mirror", "Mirrored")),
                    .init("Models", .init("Footprint", "Footprint"), .init("Simulation", "Simulation"), .init("3D model", "3D model"), .init("Signal integrity", "Signal integrity")), parts]
        case "Pin":
            return [.init("Properties", .init("Designator", "Designator", "Show designator", captions: ["", "eye"]), .init("Name", "Name", "Show name", captions: ["", "eye"]),
                          .init("Electrical", "Electrical type"), .init("Description", "Description"), .init("Pin length", "Length", "Package length", captions: ["Pin", "Pkg"]),
                          .init("Delay", "Propagation delay"), .init("", "Hidden", captions: ["Hidden"])),
                    .init("Symbols", .init("Inside", "Inside"), .init("Inside edge", "Inside edge"), .init("Outside edge", "Outside edge"), .init("Outside", "Outside"), .init("Line width", "Symbol line width")),
                    .init("Location", position, rotation, .init("Color", "Color")), pinText("Name"), pinText("Designator"),
                    .init("Swapping", .init("Part swap ID", "Part swap ID"), .init("Pin swap ID", "Pin swap ID")), parts]
        case "Sheet Entry", "Harness Entry":
            return [.init("Properties", .init("Name", "Name"), .init("I/O type", "IO type"), .init("Harness", "Harness"), .init("Harness type", "Harness type")),
                    .init("Location", .init("Side", "Side"), .init("Distance", "Distance from top")),
                    .init("Appearance", .init("Style", "Style"), .init("Arrow", "Arrow kind"), .init("Text style", "Text style"), .init("Font", "Font"),
                          .init("Colors", "Color", "Fill color", "Text color", captions: ["Border", "Fill", "Text"]))]
        case "Junction":
            return [.init("Location", position, rotation), .init("Properties", .init("Color", "Color"), .init("Size", "Size"), .init("Locked", "Locked"))]
        case "No ERC":
            // Q1-ui: the lists and other stored suppressions show only for specific violations (`LibraryEditBar.shows`).
            return [.init("Properties", .init("Symbol", "Symbol"), .init("Color", "Color"), .init("Active", "Active")),
                    .init("Suppressed Violations", .init("Suppress", "Suppress"), .init("Violations", "Suppressed violations"), .init("Connection Matrix", "Connection pairs"),
                          .init("Other stored", "Other stored suppressions")),
                    .init("Location", position, rotation)]
        case "Parameter Set":
            return [.init("Properties", .init("Name", "Name"), .init("Net class", "Net class"), .init("Style", "Style"), .init("Color", "Color")), .init("Location", position, rotation)]
        case "Track":
            return [.init("Properties", .init("Net", "Net"), .init("Layer", "Layer"), pcbOptions), .init("Geometry", .init("Start", "Start X", "Start Y"), .init("End", "End X", "End Y")), .init("Width", .init("Width", "Width"))]
        case "PCB Arc":
            return [.init("Properties", .init("Net", "Net"), .init("Layer", "Layer"), pcbOptions),
                    .init("Geometry", .init("Center", "Center X", "Center Y"), .init("Radius", "Radius"), .init("Angles", "Start angle", "End angle", captions: ["Start", "End"])),
                    .init("Width", .init("Width", "Width"))]
        case "Fill":
            // A board fill (PCB Properties) is shown as centre, size and rotation, with its area.
            return [.init("Properties", .init("Net", "Net"), .init("Layer", "Layer"), pcbOptions),
                    .init("Geometry", .init("Corner 1", "X1", "Y1"), .init("Corner 2", "X2", "Y2"), .init("Center", "Center X", "Center Y"),
                          .init("Size", "Width", "Height", captions: ["W", "H"]), .init("Rotation", "Rotation"), .init("Area", "Area"))]
        case "Region":
            return [.init("Properties", .init("Layer", "Layer"), pcbOptions), .init("Outline", .init("", "Outline")), .init("Holes", .init("", "Holes"))]
        case "PCB Polygon":
            // The mockup's PCB Polygon sheet: Fill and Pour over are tile rows (`LibraryEditor.tiles`); each removal flag sits beside its value.
            return [.init("Properties", .init("Name", "Name"), .init("Net", "Net"), .init("Layer", "Layer"), .init("Pour order", "Pour order"), .init("", "Ignore violations", captions: ["Ignore violations"])),
                    .init("Fill", .init("Fill", "Fill"), .init("Track width", "Track width"), .init("Grid size", "Grid size")),
                    .init("Same-net objects", .init("Pour over", "Pour over")),
                    .init("Removals", .init("Dead copper", "Remove dead copper", captions: ["Remove"]), .init("Islands", "Remove islands", "Island area", captions: ["Smaller than"]),
                          .init("Necks", "Remove necks", "Neck width", captions: ["Narrower than"]))]
        case "PCB String":
            return [.init("Content", .init("Text", "Text"), .init("Layer", "Layer"), pcbOptions),
                    .init("Location", position, .init("Rotation", "Rotation", "Mirrored", captions: ["", "Mirror"])),
                    .init("Font", .init("Size", "Height", "Stroke width", captions: ["H", "W"])), .init("TrueType Options", .init("Family", "Font")),
                    .init("Text Box", .init("Text box", "Text box"), .init("Size", "Box width", "Box height", captions: ["W", "H"]),
                          .init("Justification", "Justification"), .init("Margin", "Border margin"))]
        case "Dimension":
            // The mockup's PcbDimension board; Kind is the gallery, Locked the header's toggle. "Offset" and "Beyond" are the extension
            // pick gap and offset. No Arrows style row: the record has no key for it.
            return [.init("Kind", .init("Kind", "Kind"), .init("", "Locked")),
                    .init("Placement", .init("Layer", "Layer"), .init("From", "From X", "From Y"), .init("To", "To X", "To Y"), .init("Rotation", "Rotation")),
                    .init("Value", .init("Measured", "Measured"), .init("Units", "Units"), .init("Format", "Format"), .init("Decimals", "Precision"), .init("Prefix", "Prefix"), .init("Suffix", "Suffix")),
                    .init("Text", .init("Font", "Font"), .init("Size", "Text height", "Text width", captions: ["H", "W"]), .init("Position", "Text position"), .init("Gap", "Text gap")),
                    .init("Lines & Arrows", .init("Line width", "Line width"), .init("Arrow position", "Arrow position"), .init("Arrow", "Arrow size", "Arrow length", captions: ["Size", "Length"]),
                          .init("Arrow line", "Arrow line width"), .init("Offset", "Extension pick gap"), .init("Beyond", "Extension offset"), .init("Extension line", "Extension line width"))]
        case "Pad":
            return [.init("Properties", .init("Net", "Net"), .init("Designator", "Designator"), .init("Layer", "Layer"), pcbOptions),
                    .init("Location", position, .init("Rotation", "Rotation")),
                    .init("Pad Stack", .init("", "Stack mode"), .init("Shape", "Shape"), .init("Size", "Size X", "Size Y"),
                          .init("Top", "Top shape"), .init("Top size", "Top size X", "Top size Y"), .init("Middle", "Middle shape"), .init("Middle size", "Middle size X", "Middle size Y"),
                          .init("Bottom", "Bottom shape"), .init("Bottom size", "Bottom size X", "Bottom size Y"), .init("Top layer", "Top layer"), .init("Bottom layer", "Bottom layer"),
                          .init("Corner", "Corner radius"), .init("Hole offset", "Offset X", "Offset Y")),
                    .init("Hole", .init("Shape", "Hole shape"), .init("Hole size", "Hole size"), .init("Slot", "Slot length", "Slot rotation", captions: ["L", "∠"]), .init("", "Plated", captions: ["Plated"])),
                    .init("Mask Expansion", .init("Paste", "Paste mask", "Paste expansion"), .init("Solder", "Solder mask", "Solder expansion"),
                          .init("", "Solder from hole edge", captions: ["From hole edge"]), .init("Tented", "Tented top", "Tented bottom", captions: ["Top", "Bottom"]),
                          .init("Test point", "Fabrication test point top", "Fabrication test point bottom", captions: ["Top", "Bottom"]))]
        case "Component":
            // A placed component: its location is the one editable block; Show name / Show comment toggle its texts.
            return [.init("Properties", .init("Designator", "Designator", "Show name", captions: ["", "Show"]), .init("Comment", "Comment", "Show comment", captions: ["", "Show"]),
                          .init("Layer", "Layer"), .init("Footprint", "Footprint"), .init("Description", "Description"), .init("Type", "Type")),
                    .init("Location", position, .init("Rotation", "Rotation"), .init("Lock", "Lock primitives", captions: ["Primitives"]))]
        case "Via":
            return [.init("Properties", .init("Net", "Net"), position, pcbOptions), .init("Span", .init("From", "Start layer"), .init("To", "End layer")),
                    .init("Size", .init("Diameter", "Diameter"), .init("Hole size", "Hole size")),
                    .init("Solder Mask", .init("Tented", "Tented top", "Tented bottom", captions: ["Top", "Bottom"]), .init("Expansion", "Solder mask", "Solder expansion"),
                          .init("Top", "Top expansion"), .init("Bottom", "Bottom expansion"), .init("", "Solder from hole edge", captions: ["From hole edge"]),
                          .init("Test point", "Fabrication test point top", "Fabrication test point bottom", captions: ["Top", "Bottom"]))]
        default:
            return [.init("Location", position, rotation)]
        }
    }

    /// The board's sections with the keys `properties` has (a row whose first key is missing left out), then the rest in More sections (one per
    /// schema group in turn, the schema's own pairs kept on one row). `summaryKeys` go to the identity line.
    public static func resolve(_ board: String, _ properties: [LibraryProperty]) -> [InspectorBlock] {
        let properties = properties.filter { !hidden($0) }, present = Set(properties.map(\.key))
        var placed = Set(properties.filter { !$0.editable && summaryKeys.contains($0.key) }.map(\.key))
        var result: [InspectorBlock] = []
        for block in blocks(board) {
            let rows = block.rows.compactMap { row -> InspectorRow? in
                let kept = row.keys.indices.filter { present.contains(row.keys[$0]) && !placed.contains(row.keys[$0]) }
                guard kept.first == 0 else { return nil }
                var r = row; r.keys = kept.map { row.keys[$0] }; r.captions = kept.map { row.caption($0) ?? "" }
                placed.formUnion(r.keys)
                return r
            }
            if !rows.isEmpty { result.append(.init(title: block.title, rows: rows)) }
        }
        let rest = properties.filter { !placed.contains($0.key) }
        let groups = rest.map(\.group).reduce(into: [String](), { if !$0.contains($1) { $0.append($1) } })
        let more = groups.flatMap { group in pairs(rest.filter { $0.group == group }).map { InspectorRow(label(for: $0), keys: $0.map(\.key)) } }
        if !more.isEmpty { result.append(.init(title: "More", rows: more)) }
        return result
    }

    /// Adjacent schema pairs (X and Y, X1 and Y1, Size X and Size Y, Width and Height) on one row, the rest one per row.
    public static func pairs(_ properties: [LibraryProperty]) -> [[LibraryProperty]] {
        var result: [[LibraryProperty]] = [], index = 0
        while index < properties.count {
            let p = properties[index]
            if index + 1 < properties.count, let other = pairedKey(p.key), properties[index + 1].key == other {
                result.append([p, properties[index + 1]]); index += 2
            } else { result.append([p]); index += 1 }
        }
        return result
    }
    private static func pairedKey(_ key: String) -> String? {
        switch key {
        case "X": "Y"
        case "X1": "Y1"
        case "X2": "Y2"
        case "Width": "Height"
        case "Corner X radius": "Corner Y radius"
        default: key.hasSuffix(" X") ? String(key.dropLast()) + "Y" : nil
        }
    }
    public static func label(for row: [LibraryProperty]) -> String {
        guard row.count == 2 else { return row[0].key }
        switch row[0].key {
        case "X": return "Location"
        case "X1": return "Start"
        case "X2": return "End"
        case "Width": return "Size"
        case "Corner X radius": return "Corner radius"
        default: return String(row[0].key.dropLast(2))
        }
    }
}

extension InspectorRow {
    public init(_ label: String, keys: [String]) { self.label = label; self.keys = keys }
}
