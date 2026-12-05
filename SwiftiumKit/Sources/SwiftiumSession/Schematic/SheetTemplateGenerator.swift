import Foundation
import AltiumContainer
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived

/// A schematic sheet template (`.SchDot`) drawn without Altium, after the owner's `A4ParalaX.SchDot`: a standard-size sheet
/// record (native border and reference zones, Altium's own title block off), a title block anchored bottom-right inside the
/// border made of lines (RECORD 13), labels and `=Name` special strings (RECORD 4), the company logo embedded (RECORD 30)
/// in the logo column at the block's right end, and hidden sheet parameters (RECORD 41) for the document fields the block shows.
/// `SheetFile.create(template:)` applies the written file like any Altium-made `.SchDot`.
public struct SheetTemplateGenerator {
    public enum Field: String, CaseIterable, Codable, Sendable { case title, project, revision, author, checked, date, status, variant, sheet }
    /// `system`: every text uses the sheet's system font (FontID 1), so Altium's Document Options restyle the block;
    /// `timesNewRoman`: the owner's table (Times New Roman 10, 10 bold labels, 15 bold title).
    public enum Font: String, Codable, Sendable { case system, timesNewRoman }
    public struct Options: Codable, Sendable, Equatable {
        public var company: String
        /// PNG, JPEG or BMP bytes, embedded in the file; refused over `logoByteLimit` or `logoPixelLimit`.
        public var logo: Data?
        public var size: SchematicSheetSize
        public var landscape: Bool
        /// `sheet` (N of M) is always drawn.
        public var fields: [Field]
        public var font: Font
        public init(company: String = "", logo: Data? = nil, size: SchematicSheetSize = .a4, landscape: Bool = true, fields: [Field] = Field.allCases, font: Font = .timesNewRoman) {
            self.company = company; self.logo = logo; self.size = size; self.landscape = landscape; self.fields = fields; self.font = font
        }
    }
    public static let logoByteLimit = 2 * 1024 * 1024, logoPixelLimit = 2000
    /// Block height, field area width and logo column width in 10 mil units: the same on every sheet size, as Altium's blocks.
    static let blockHeight: Int64 = 60, fieldsWidth: Int64 = 400, logoWidth: Int64 = 230
    static let specialString: [Field: String] = [.title: "=Title", .project: "=ProjectName", .revision: "=PRJ_Revision", .author: "=Author", .checked: "=CheckedBy",
                                                 .date: "=CurrentDate", .status: "=PRJ_Status", .variant: "=VariantName", .sheet: "=SheetNumber"]
    /// Document-level fields: a hidden sheet parameter each, as an Altium template carries them. Title is "" (filled per sheet);
    /// Author and CheckedBy are `*` (unset, so `=Author` falls through to the project parameter, as in the specimen).
    static let sheetParameter: [Field: (name: String, text: String)] = [.title: ("Title", ""), .author: ("Author", "*"), .checked: ("CheckedBy", "*")]

    /// The template as a sheet (the helper's live preview draws it through the sheet scene).
    public static func schematic(_ options: Options) throws -> Schematic { try build(options).sheet }

    /// Writes the template, staged and verified by a reopen; an existing destination is refused unless `replacing`.
    public static func write(_ options: Options, to url: URL, replacing: Bool = false) async throws {
        guard url.pathExtension.lowercased() == "schdot" else { throw CommandError.invalidArgument("Template filename must end in .SchDot") }
        do { try ProjectTemplate.checkName(url.lastPathComponent, "Template filename") } catch { throw CommandError.invalidArgument("\(error)") }
        let (document, sheet) = try build(options)
        let bytes = try document.preservingData(sheet)
        guard replacing || !FileManager.default.fileExists(atPath: url.path) else { throw CommandError.refused(reason: "Template destination already exists") }
        try await saveStaged(bytes, to: url, replacing: replacing) { staged in _ = try SchematicDocument(data: staged) }
    }

    static func build(_ options: Options) throws -> (document: SchematicDocument, sheet: Schematic) {
        let document = try SchematicDocument.newSheet(size: options.size)
        var sheet = document.schematic
        try sheet.setSheetOptions(.init(size: options.size, portrait: !options.landscape, useCustomSheet: false, borderOn: true, titleBlockOn: false))
        guard let rootID = sheet.drawingOrder.first, var root = sheet.nodes[rootID], case let .sheet(width, height, fonts) = root.content else { throw CommandError.invalidArgument("Missing sheet") }
        // Font IDs: plain values, bold labels, the title. The system font is the sheet's first table entry.
        let plain = 1, bold: Int, title: Int
        switch options.font {
        case .system: bold = 1; title = 1
        case .timesNewRoman:
            root.content = .sheet(width: width, height: height, fonts: fonts + [SchematicFont(bold: true), SchematicFont(size: 15, bold: true)])
            try sheet.nodes.update(rootID, to: root)
            bold = fonts.count + 1; title = fonts.count + 2
        }
        // ponytail: the standard styles' border margins as SchematicSheetFrame draws them (20, 30 or 40); shared when a third reader needs them.
        let margin: Int64 = [2, 3, 4, 7, 8, 12, 14, 15, 16, 17].contains(options.size.style) ? 30 : options.size.style == 9 ? 40 : 20
        let unit: Int64 = 100_000, w = width / unit, h = height / unit
        let right = w - margin, bottom = margin, top = bottom + blockHeight, fieldsRight = right - logoWidth, left = fieldsRight - fieldsWidth
        guard left > margin, top < h - margin else { throw CommandError.refused(reason: "The sheet is too small for the title block") }
        func point(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * unit, y: y * unit) }
        func line(_ x0: Int64, _ y0: Int64, _ x1: Int64, _ y1: Int64) throws(CommandError) {
            var node = SchematicNode.altiumDefault(.line); node.color = 0
            node.location = point(x0, y0); node.content = .path([point(x0, y0), point(x1, y1)], closed: false)
            try sheet.add(node)
        }
        /// `justification`: 3 middle-left, 4 centre, 5 middle-right (Altium's label codes).
        func label(_ text: String, _ x: Int64, _ y: Int64, _ justification: Int, font: Int) throws(CommandError) {
            var node = SchematicNode.altiumDefault(.label); node.color = 0
            node.location = point(x, y); node.content = .text(text); node.justification = justification; node.font = font
            try sheet.add(node)
        }
        try line(left, top, right, top); try line(left, bottom, left, top)
        for y in [bottom + 20, bottom + 40] { try line(left, y, fieldsRight, y) }
        // Three field columns (title / project / author, date / revision / status, variant / checked / sheet N of M), then the logo.
        let columns = [left, left + 210, left + 300, fieldsRight]
        for x in columns.dropFirst() { try line(x, bottom, x, top) }
        let rows = [top - 10, top - 30, top - 50]
        let cells: [(column: Int, row: Int, label: String, field: Field)] = [(0, 1, "Project:", .project), (0, 2, "Author:", .author), (1, 0, "Date:", .date), (1, 1, "Revision:", .revision),
                                                                             (1, 2, "Status:", .status), (2, 0, "Variant:", .variant), (2, 1, "Checked:", .checked)]
        let on = Set(options.fields)
        if on.contains(.title) { try label(specialString[.title]!, columns[0] + 5, rows[0], 3, font: title) }
        for cell in cells where on.contains(cell.field) {
            try label(cell.label, columns[cell.column] + 5, rows[cell.row], 3, font: bold)
            try label(specialString[cell.field]!, columns[cell.column + 1] - 2, rows[cell.row], 5, font: plain)
        }
        try label("Sheet", columns[2] + 5, rows[2], 3, font: bold); try label("=SheetNumber", columns[2] + 66, rows[2], 5, font: plain)
        try label("of", columns[2] + 79, rows[2], 5, font: plain); try label("=SheetTotal", columns[3] - 3, rows[2], 5, font: plain)
        // Logo column: the logo, or the company name when there is no logo (the logo carries the name), centred.
        let centre = (fieldsRight + right) / 2
        if let logo = options.logo {
            guard logo.count <= logoByteLimit else { throw CommandError.refused(reason: "Logo exceeds 2 MB") }
            let image = try SheetImage(data: logo, filename: logo.starts(with: [0xFF, 0xD8]) ? "TitleBlockLogo.jpg" : logo.starts(with: [0x42, 0x4D]) ? "TitleBlockLogo.bmp" : "TitleBlockLogo.png")
            guard image.data.width <= logoPixelLimit, image.data.height <= logoPixelLimit else { throw CommandError.refused(reason: "Logo exceeds 2000 pixels") }
            let logoTop = top - 3
            // Centred in its box: the aspect-fitted size first, then the placement.
            let boxWidth = Double(logoWidth - 6), boxHeight = Double(logoTop - bottom - 3)
            let scale = min(boxWidth / Double(image.data.width), boxHeight / Double(image.data.height))
            let drawn = (width: Double(image.data.width) * scale, height: Double(image.data.height) * scale)
            let x0 = Double(centre) - drawn.width / 2, y0 = Double(bottom + 3) + (boxHeight - drawn.height) / 2
            let corners = [SchematicPoint(x: Int64(x0 * Double(unit)), y: Int64(y0 * Double(unit))), SchematicPoint(x: Int64((x0 + drawn.width) * Double(unit)), y: Int64((y0 + drawn.height) * Double(unit)))]
            try sheet.insert(image.fragment(try image.placed(image.template(embedded: true), through: corners)))
        } else if !options.company.isEmpty { try label(options.company, centre, (top + bottom) / 2, 4, font: title) }
        let parameters = on.compactMap { sheetParameter[$0] }
        if !parameters.isEmpty { try sheet.setSheetParameters(Dictionary(uniqueKeysWithValues: parameters.map { ($0.name, $0.text) })) }
        return (document, sheet)
    }
}
