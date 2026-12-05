import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived

/// Generic content of a project template's default pages (template-workflow round 2, item 2), modeled on the owner's
/// reference project: lines (RECORD 13), labels with `=Name` special strings (RECORD 4), rectangles, notes and sheet symbols
/// on a plain sheet; the sheet template (title block) is applied on top at project creation. Every page has a hidden `Title`
/// sheet parameter for the title block; every page but TOP a header (heading, `=ProjectName`, `=CurrentDate`, `=PRJ_Revision`).
public enum SheetContentGenerator {
    /// The kinds with content, in the reference project's page order.
    public static let kinds = ["top", "cover", "block", "harness", "mechanical", "revision", "classes"]
    static let headings = ["top": "Top", "cover": "Cover", "block": "Block Diagram", "harness": "Harnesses", "mechanical": "Mechanical",
                           "revision": "Revision History", "classes": "Net classes"]

    /// `pages`: the project's sheet file names without `.SchDoc`, in list order (`[0] TOP`, `[A] COVER`, `[1] MAIN`, see
    /// `ProjectTemplate.sheetFileNames`): the cover's table of contents lists them, TOP gets a sheet symbol for every other one.
    public static func data(kind: String, pages: [String], size: SchematicSheetSize = .a4) throws -> Data {
        let (document, sheet) = try build(kind: kind, pages: pages, size: size)
        return try document.preservingData(sheet)
    }

    public static func schematic(kind: String, pages: [String], size: SchematicSheetSize = .a4) throws -> Schematic { try build(kind: kind, pages: pages, size: size).sheet }

    static func build(kind: String, pages: [String], size: SchematicSheetSize) throws -> (document: SchematicDocument, sheet: Schematic) {
        guard let heading = headings[kind] else { throw CommandError.invalidArgument("No generated content for sheet kind \(kind)") }
        let document = try SchematicDocument.newSheet(size: size)
        var sheet = document.schematic
        guard let rootID = sheet.drawingOrder.first, var root = sheet.nodes[rootID], case let .sheet(width, height, fonts) = root.content else { throw CommandError.invalidArgument("Missing sheet") }
        root.content = .sheet(width: width, height: height, fonts: fonts + [SchematicFont(size: 20, bold: true), SchematicFont(size: 14, bold: true)])
        try sheet.nodes.update(rootID, to: root)
        // Font IDs: the system font, the heading, column titles. Colors are Altium's BGR.
        let plain = 1, big = fonts.count + 1, bold = fonts.count + 2
        let red: UInt32 = 0x6060E0, grey: UInt32 = 0x606060, navy: UInt32 = 0x800000
        let green: UInt32 = 0x7CC18E, silver: UInt32 = 0xC0C0C0, blue: UInt32 = 0xEB9E6D
        // 10 mil units. ponytail: one inset for every sheet style instead of the per-style border margin; the content stays
        // above the title block (at most 100 high), and wide pages simply get wider columns.
        let unit: Int64 = 100_000, w = width / unit, h = height / unit
        let left: Int64 = 60, right = w - 60, top = h - 60, bottom: Int64 = 130, body = top - 110
        func point(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * unit, y: y * unit) }
        func line(_ x0: Int64, _ y0: Int64, _ x1: Int64, _ y1: Int64) throws(CommandError) {
            var node = SchematicNode.altiumDefault(.line); node.color = 0
            node.location = point(x0, y0); node.content = .path([point(x0, y0), point(x1, y1)], closed: false)
            try sheet.add(node)
        }
        /// `justification`: 3 middle-left, 4 centre, 5 middle-right (Altium's label codes).
        func label(_ text: String, _ x: Int64, _ y: Int64, _ justification: Int = 3, font: Int = 1, color: UInt32 = 0) throws(CommandError) {
            var node = SchematicNode.altiumDefault(.label); node.color = color
            node.location = point(x, y); node.content = .text(text); node.justification = justification; node.font = font
            try sheet.add(node)
        }
        func box(_ x0: Int64, _ y0: Int64, _ x1: Int64, _ y1: Int64, fill: UInt32?, text: String? = nil) throws(CommandError) {
            var node = SchematicNode.altiumDefault(.rectangle); node.color = 0
            node.solid = fill != nil; node.areaColor = fill ?? 0
            node.location = point(x0, y0); node.content = .rectangle(point(x1, y1))
            try sheet.add(node)
            if let text { try label(text, (x0 + x1) / 2, (y0 + y1) / 2, 4) }
        }
        /// A table as the reference draws it: titles over a rule, a vertical line before every column but the first.
        func columns(_ titles: [String], at xs: [Int64]) throws(CommandError) {
            for (i, title) in titles.enumerated() {
                try label(title, xs[i] + 5, body + 12, font: bold, color: grey)
                if i > 0 { try line(xs[i], body + 25, xs[i], bottom) }
            }
            try line(left, body, right, body)
        }
        func split(_ page: String) -> (index: String, name: String, file: String) {
            guard page.hasPrefix("["), let close = page.firstIndex(of: "]") else { return ("", page, page + ".SchDoc") }
            return (String(page[page.index(after: page.startIndex)..<close]), page[page.index(after: close)...].trimmingCharacters(in: .whitespaces), page + ".SchDoc")
        }
        func symbol(_ page: (index: String, name: String, file: String), _ x0: Int64, _ y0: Int64, _ x1: Int64, _ y1: Int64) throws {
            try sheet.insert(try Schematic.placing(.sheetSymbol, through: [point(x0, y0), point(x1, y1)], text: page.name, file: page.file))
        }
        func evenly(_ count: Int) -> [Int64] { (0..<Int64(count)).map { left + $0 * (right - left) / Int64(count) } }

        if kind != "top" {
            try label("=ProjectName", left + 40, top - 30, font: bold, color: red)
            try label(heading, w / 2, top - 30, 4, font: big, color: red)
            try label("=CurrentDate", right - 40, top - 20, 5, font: bold, color: red)
            try label("=PRJ_Revision", right - 40, top - 45, 5, font: bold, color: red)
        }
        try sheet.setSheetParameters(["Title": heading])
        switch kind {
        case "top":
            // Design pages as large symbols in a grid, the fixed pages as a row of small ones above the title block.
            let others = pages.dropFirst().map(split)
            for (i, page) in others.filter({ $0.index.allSatisfy(\.isNumber) }).enumerated() {
                let x = left + 40 + Int64(i % 4) * 260, y = top - 60 - Int64(i / 4) * 200
                try symbol(page, x, y, x + 180, y - 120)
            }
            for (i, page) in others.filter({ !$0.index.allSatisfy(\.isNumber) }).enumerated() {
                let x = left + 40 + Int64(i) * 120
                try symbol(page, x, bottom + 20, x + 90, bottom)
            }
        case "cover":
            // Table of contents: lettered pages, then numbered ones, padded with blank rows to write in.
            let all = pages.map(split), groups = [all.filter { !$0.index.allSatisfy(\.isNumber) }, all.filter { $0.index.allSatisfy(\.isNumber) }]
            let rows = max(8, groups.map(\.count).max() ?? 0), rowHeight: Int64 = 18, tableTop = body + 20, groupWidth: Int64 = 260
            try box(left + 80, tableTop - Int64(rows) * rowHeight - 10, left + 80 + 2 * groupWidth, tableTop, fill: nil)
            try line(left + 80 + groupWidth, tableTop, left + 80 + groupWidth, tableTop - Int64(rows) * rowHeight - 10)
            for (g, group) in groups.enumerated() {
                let x = left + 80 + Int64(g) * groupWidth
                for row in 0..<rows {
                    let y = tableTop - 12 - Int64(row) * rowHeight
                    try label(row < group.count ? group[row].index : "", x + 15, y)
                    try label(row < group.count ? group[row].name : "....................................", x + 50, y)
                }
            }
            let notes: [(String, UInt32)] = [("DESIGN NOTE:~1Example text for informational~1design notes.", silver), ("DESIGN NOTE:~1Example text for cautionary~1design notes.", 0x66D9FF),
                                             ("DESIGN NOTE:~1Example text for critical~1design notes.", 0x6666E0), ("LAYOUT NOTE:~1Example text for critical~1layout guidelines.", blue)]
            let notesTop = tableTop - Int64(rows) * rowHeight - 60
            for (i, note) in notes.enumerated() {
                let x = left + 80 + Int64(i % 2) * 220, y = notesTop - Int64(i / 2) * 60
                var node = try Schematic.placing(.note, through: [point(x, y), point(x + 190, y - 40)], text: note.0)
                if let id = node.drawingOrder.first, var n = node.nodes[id] { n.areaColor = note.1; try node.nodes.update(id, to: n) }
                try sheet.insert(node)
            }
            for (i, text) in ["Revision status:", "- Draft", "- Feature freeze", "- In production"].enumerated() {
                try label(text, left + 650, notesTop - 5 - Int64(i) * 15, font: i == 0 ? bold : plain)
            }
        case "block":
            // Placeholder blocks: the board's own (green), an extension board (grey), the outside world (blue), and the legend.
            let row1 = body - 60, row2 = body - 220
            let blocks: [(String, Int64, Int64, UInt32)] = [("EXTERNAL POWER", left + 40, row1, blue), ("POWER", left + 240, row1, green), ("PROCESSOR", left + 440, row1, green),
                                                           ("INTERFACES", left + 640, row1, green), ("EXTERNAL I/O", left + 840, row1, blue), ("MODULE", left + 440, row2, silver)]
            for (name, x, y, color) in blocks { try box(x, y - 60, x + 140, y, fill: color, text: name) }
            for (i, signal) in ["VIN", "3V3", "BUS", "I/O"].enumerated() {
                let x = left + 180 + Int64(i) * 200
                try line(x, row1 - 30, x + 60, row1 - 30); try label(signal, x + 30, row1 - 20, 4)
            }
            try line(left + 510, row1 - 60, left + 510, row2); try label("LINK", left + 520, (row1 - 60 + row2) / 2)
            for (i, legend) in [("Board domain", green), ("Extension boards", silver), ("External", blue)].enumerated() {
                let x = left + 40 + Int64(i) * 200
                try box(x, bottom + 10, x + 20, bottom + 30, fill: legend.1); try label(legend.0, x + 30, bottom + 20, color: navy)
            }
        case "harness": try columns(["High speed", "Standard", "Custom"], at: evenly(3))
        case "mechanical": try columns(["PCB holes", "Fixation hardware", "Other BOM"], at: evenly(3))
        case "classes": try columns(["Power", "Analog", "High speed", "Project"], at: evenly(4))
        case "revision":
            try columns(["Date", "Revision", "Description"], at: [left, left + 120, left + 240])
            for (x, text) in [(left, "YYYY-MM-DD"), (left + 120, "0.1"), (left + 240, "First draft")] { try label(text, x + 5, body - 15, color: navy) }
        default: break
        }
        return (document, sheet)
    }
}
