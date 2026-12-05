import Foundation
import SwiftiumModel

/// Excel output with Altium-style Field= / Column= declarations. Templates are never modified on disk.
public enum BOMWorkbook {
    public static func preview(_ data: Data, limit: Int = 12) throws -> [[String]] {
        let archive = try WorkbookArchive(data)
        let strings = try archive.parts["xl/sharedStrings.xml"].map { try XML.read($0).nodes("si").map { $0.all("t").map(\.text).joined() } } ?? []
        guard let path = archive.parts.keys.sorted().first(where: { $0.hasPrefix("xl/worksheets/") && $0.hasSuffix(".xml") && !$0.contains("/_rels/") }) else { return [] }
        return try XML.read(archive.parts[path]!).nodes("sheetData").first?.nodes("row").prefix(max(0, min(limit, 1000))).map { row in
            var values: [Int: String] = [:]
            for cell in row.nodes("c") {
                guard let column = columnNumber((cell.attributes["r"] ?? "").prefix(while: { $0.isLetter }).uppercased()), values[column] == nil else { throw CommandError.invalidArgument("Invalid or duplicate Excel cell") }
                if cell.attributes["t"] == "s" {
                    guard let index = cell.nodes("v").first.flatMap({ Int($0.text) }), strings.indices.contains(index) else { throw CommandError.invalidArgument("Invalid shared string in Excel output") }
                    values[column] = strings[index]
                } else { values[column] = cell.nodes("v").first?.text ?? cell.all("t").map(\.text).joined() }
            }
            guard let last = values.keys.max() else { return [] }
            return (1...last).map { values[$0] ?? "" }
        } ?? []
    }

    public static func write(columns: [String], rows: [[String]], fields: [String: String], template: Data? = nil) throws -> Data {
        var warnings: [String] = []
        return try write(columns: columns, rows: rows, fields: fields, template: template, warnings: &warnings)
    }
    /// As `write`; template Field= and Column= names that match no value (they fill empty) are appended to `warnings`.
    public static func write(columns: [String], rows: [[String]], fields: [String: String], template: Data?, warnings: inout [String]) throws -> Data {
        guard !columns.isEmpty, columns.count <= 16_384, rows.count < 1_048_576,
              rows.allSatisfy({ $0.count == columns.count }) else { throw CommandError.invalidArgument("Invalid Excel BOM dimensions") }
        guard (columns + rows.flatMap { $0 } + Array(fields.values)).allSatisfy({ value in
            value.utf16.count <= 32_767 && value.unicodeScalars.allSatisfy { ($0.value >= 32 && $0.value != 0xFFFE && $0.value != 0xFFFF) || [9, 10, 13].contains($0.value) }
        }), rows.reduce(0, { $0 + $1.reduce(0, { $0 + $1.utf8.count }) }) <= WorkbookArchive.limit / 2 else { throw CommandError.invalidArgument("Excel BOM contains an oversized or invalid cell") }
        if let template { return try fill(template, columns: columns, rows: rows, fields: fields, warnings: &warnings) }
        let ns = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><worksheet xmlns=\"\(ns)\"><sheetData>"
        for (r, values) in ([columns] + rows).enumerated() {
            xml += "<row r=\"\(r+1)\">"
            for (c, value) in values.enumerated() { xml += cell(value, at: letter(c+1)+String(r+1), style: r == 0 ? "1" : nil, numeric: r > 0 && columns[c].caseInsensitiveCompare("Quantity") == .orderedSame).xml }
            xml += "</row>"
        }
        xml += "</sheetData></worksheet>"
        let parts = [
            "[Content_Types].xml": "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/><Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/><Override PartName=\"/xl/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml\"/></Types>",
            "_rels/.rels": "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>",
            "xl/workbook.xml": "<workbook xmlns=\"\(ns)\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><sheets><sheet name=\"BOM\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>",
            "xl/_rels/workbook.xml.rels": "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet1.xml\"/><Relationship Id=\"rId2\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/></Relationships>",
            "xl/styles.xml": "<styleSheet xmlns=\"\(ns)\"><fonts count=\"2\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font><font><b/><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts><fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills><borders count=\"1\"><border/></borders><cellStyleXfs count=\"1\"><xf/></cellStyleXfs><cellXfs count=\"2\"><xf fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/><xf fontId=\"1\" fillId=\"0\" borderId=\"0\" xfId=\"0\" applyFont=\"1\"/></cellXfs></styleSheet>",
            "xl/worksheets/sheet1.xml": xml
        ].mapValues { Data($0.utf8) }
        return try WorkbookArchive(parts: parts).data()
    }

    /// Fills an Altium-style template. The row below the Column= header is the data template; following rows that repeat it
    /// are further samples (first/middle/last styles; see `expand`). Samples are replaced by one row per BOM line, later rows
    /// move down, and this sheet's formulas (same-sheet qualified and whole-row/column references included), defined names,
    /// page breaks, merges and drawing anchors follow. A sample integer column counting up by one numbers the lines. With no
    /// BOM line, one blank styled data row remains so footer references stay valid. Built-in fields unless supplied:
    /// ReportDate (yyyy-MM-dd), ReportTime (HH:mm), TotalQuantity. Unknown Field= and Column= names fill empty and are
    /// reported. Formula caches are dropped and the workbook recalculates on load. Other worksheets are not re-pointed.
    private static func fill(_ template: Data, columns: [String], rows: [[String]], fields: [String: String], warnings: inout [String]) throws -> Data {
        var archive = try WorkbookArchive(template)
        if let types = archive.parts["[Content_Types].xml"], let text = String(data: types, encoding: .utf8) {
            archive.parts["[Content_Types].xml"] = Data(text.replacingOccurrences(of: "application/vnd.openxmlformats-officedocument.spreadsheetml.template.main+xml", with: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml").utf8)
        }
        guard !archive.parts.keys.contains(where: { $0.hasPrefix("_xmlsignatures/") || $0.lowercased().contains("vbaproject") }) else { throw CommandError.invalidArgument("Signed or macro-enabled Excel templates are unsupported") }
        let strings = try archive.parts["xl/sharedStrings.xml"].map { try XML.read($0).nodes("si").map { $0.all("t").map(\.text).joined() } } ?? []
        let aliases = ["designator": "designators", "libref": "library reference", "part type": "library reference"]
        func column(_ name: String) -> Int? {
            let normalized = aliases[name.lowercased()] ?? name.lowercased()
            return columns.firstIndex { $0.lowercased() == normalized }
        }
        func value(_ c: XML) throws -> String {
            if c.attributes["t"] == "s" {
                guard let i = c.nodes("v").first.flatMap({ Int($0.text) }), strings.indices.contains(i) else { throw CommandError.invalidArgument("Invalid shared string in Excel template") }
                return strings[i]
            }
            let inline = c.all("t").map(\.text).joined()
            return inline.isEmpty ? c.nodes("v").first?.text ?? "" : inline
        }
        let clock = DateFormatter(); clock.locale = Locale(identifier: "en_US_POSIX")
        func now(_ format: String) -> String { clock.dateFormat = format; return clock.string(from: Date()) }
        let builtins = ["ReportDate": now("yyyy-MM-dd"), "ReportTime": now("HH:mm"),
                        "TotalQuantity": column("Quantity").map { q in String(rows.reduce(0) { $0 &+ (Int($1[q]) ?? 0) }) } ?? ""]
        var unknown: [String] = []
        func field(_ name: String) -> String {
            guard let value = (fields.first { $0.key.caseInsensitiveCompare(name) == .orderedSame } ?? builtins.first { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value else {
                unknown.append("Excel template field \(name) has no value; it stays empty"); return ""
            }
            return value
        }
        // Sheet names by worksheet part, so same-sheet qualified references (BOM!K10, 'My BOM'!K10) and defined names follow.
        var names: [String: String] = [:]
        if let book = archive.parts["xl/workbook.xml"], let rels = archive.parts["xl/_rels/workbook.xml.rels"] {
            let targets = Dictionary(try XML.read(rels).nodes("Relationship").compactMap { r in r.attributes["Id"].map { ($0, resolve(r.attributes["Target"] ?? "", from: "xl/workbook.xml")) } },
                                     uniquingKeysWith: { a, _ in a })
            for sheet in try XML.read(book).all("sheet") {
                if let id = sheet.attributes.first(where: { $0.key.hasSuffix(":id") })?.value, let target = targets[id], let name = sheet.attributes["name"] { names[target] = name }
            }
        }
        var reports = 0
        for path in archive.parts.keys.sorted() where path.hasPrefix("xl/worksheets/") && path.hasSuffix(".xml") && !path.contains("/_rels/") {
            let root = try XML.read(archive.parts[path]!)
            guard let data = root.nodes("sheetData").first else { continue }
            var declarations: [(row: XML, cell: XML, name: String, index: Int?)] = []
            var changed = false
            for row in data.nodes("row") {
                for c in row.nodes("c") where c.nodes("f").isEmpty {
                    let text = try value(c)
                    if text.hasPrefix("Field=") {
                        let name = String(text.dropFirst(6))
                        c.replaceContent(with: cell(field(name), at: c.attributes["r"] ?? "", style: c.attributes["s"], numeric: name.caseInsensitiveCompare("TotalQuantity") == .orderedSame)); changed = true
                    } else if text.hasPrefix("Column=") {
                        let name = String(text.dropFirst(7))
                        guard let ref = c.attributes["r"], let r = Int(row.attributes["r"] ?? ""), ref == String(ref.prefix(while: { $0.isLetter })) + String(r) else {
                            throw CommandError.invalidArgument("Invalid Excel BOM column declaration: \(name)")
                        }
                        declarations.append((row, c, name, column(name)))
                        if column(name) == nil { unknown.append("Excel template column \(name) is not a BOM column; it stays empty") }
                    }
                }
            }
            if let first = declarations.first {
                guard declarations.allSatisfy({ $0.row === first.row }) else { throw CommandError.invalidArgument("Use one BOM column declaration row per worksheet") }
                for d in declarations { d.cell.replaceContent(with: cell(d.name, at: d.cell.attributes["r"]!, style: d.cell.attributes["s"])) }
                try expand(root, data: data, header: Int(first.row.attributes["r"]!)!, declarations: declarations.map { ($0.cell, $0.index) },
                           path: path, sheet: names[path], archive: &archive, columns: columns, rows: rows, literal: value)
                reports += 1; changed = true
            }
            if changed { archive.parts[path] = Data(root.xml.utf8) }
        }
        guard reports > 0 else { throw CommandError.invalidArgument("Excel template contains no Column= declarations") }
        for warning in unknown where !warnings.contains(warning) { warnings.append(warning) }
        recalculateOnLoad(&archive)
        return try archive.data()
    }

    private static func expand(_ root: XML, data: XML, header: Int, declarations: [(cell: XML, index: Int?)], path: String, sheet: String?, archive: inout WorkbookArchive,
                               columns: [String], rows: [[String]], literal: (XML) throws -> String) throws {
        func refuse(_ message: String) -> CommandError { .invalidArgument(message) }
        let first = header + 1
        guard ["tableParts", "legacyDrawing", "autoFilter", "extLst", "oleObjects", "controls"].allSatisfy({ root.all($0).isEmpty }) else {
            throw refuse("BOM worksheet tables, filters, comments, controls and extensions are unsupported; keep them on an unrelated worksheet")
        }
        let areas = (root.all("conditionalFormatting") + root.all("dataValidation")).compactMap { $0.attributes["sqref"] } + root.all("hyperlink").compactMap { $0.attributes["ref"] }
        guard areas.allSatisfy({ $0.split(whereSeparator: { $0 == " " || $0 == ":" }).allSatisfy { (Int($0.drop(while: { !$0.isNumber })) ?? .max) < first } }) else {
            throw refuse("Conditional formatting, data validation or hyperlinks below the Excel BOM header are unsupported")
        }
        root.children.removeAll { ["dimension", "ignoredErrors"].contains($0.name) }
        var byNumber: [Int: XML] = [:]
        for row in data.nodes("row") {
            guard let r = Int(row.attributes["r"] ?? ""), (1...1_048_576).contains(r), byNumber.updateValue(row, forKey: r) == nil,
                  row.nodes("c").allSatisfy({ position($0.attributes["r"] ?? "")?.row == r }) else { throw refuse("Excel BOM worksheet rows and cells need explicit, unique references") }
        }
        // Shared formulas become ordinary formulas so each cell can move on its own.
        let cells = data.nodes("row").flatMap { $0.nodes("c") }
        var masters: [String: (text: String, row: Int, column: Int)] = [:]
        for c in cells {
            if let f = c.nodes("f").first, f.attributes["t"] == "shared", let si = f.attributes["si"], !f.text.isEmpty, let p = position(c.attributes["r"]!) { masters[si] = (f.text, p.row, p.column) }
        }
        for c in cells {
            guard let f = c.nodes("f").first else { continue }
            let p = position(c.attributes["r"]!)!
            switch f.attributes["t"] {
            case "shared":
                guard let m = f.attributes["si"].flatMap({ masters[$0] }) else { throw refuse("Invalid shared formula in Excel template") }
                f.text = try shift(m.text, sheet: sheet, columns: p.column - m.column) { r, absolute, _ in absolute ? r : r + p.row - m.row }
                for key in ["t", "ref", "si"] { f.attributes.removeValue(forKey: key) }
            case nil, "normal": break
            default: guard p.row < first else { throw refuse("Array and data-table formulas below the Excel BOM header are unsupported") }
            }
            c.children.removeAll { $0.name == "v" }; c.attributes.removeValue(forKey: "t")
        }
        // A following row is another sample (first/middle/last styles) only when it repeats the first one: the same filled
        // columns, its formulas moved down and its literals, an integer column counting up by one excepted. Anything else,
        // such as a Total footer in the same columns, ends the samples and moves below the BOM lines.
        func filled(_ row: XML) throws -> [Int: (formula: String?, literal: String)] {
            Dictionary(try row.nodes("c").filter { !$0.children.isEmpty }.map { c in
                (position(c.attributes["r"]!)!.column, (formula: c.nodes("f").first?.text, literal: c.nodes("f").isEmpty ? try literal(c) : ""))
            }, uniquingKeysWith: { a, _ in a })
        }
        var samples = [byNumber[first] ?? XML("row", attributes: ["r": String(first)])], numbering: [Int: Int] = [:]
        let shape = try filled(samples[0])
        scan: while !shape.isEmpty, let next = byNumber[first + samples.count] {
            let k = samples.count, cells = try filled(next)
            guard Set(cells.keys) == Set(shape.keys) else { break }
            var counting = numbering
            for (column, sample) in shape {
                let cell = cells[column]!
                if let formula = sample.formula {
                    guard cell.formula == (try? shift(formula, sheet: sheet) { r, absolute, _ in absolute ? r : r + k }) else { break scan }
                    continue
                }
                guard cell.formula == nil else { break scan }
                if k == 1, let n = Int(sample.literal), Int(cell.literal) == n + 1 { counting[column] = n }
                guard counting[column].map({ Int(cell.literal) == $0 + k }) ?? (cell.literal == sample.literal) else { break scan }
            }
            numbering = counting; samples.append(next)
        }
        let last = first + samples.count - 1, lines = max(rows.count, 1), delta = lines - samples.count
        guard (byNumber.keys.max() ?? 0) + max(delta, 0) <= 1_048_576, first + lines - 1 <= 1_048_576 else { throw refuse("Excel BOM exceeds the worksheet row limit") }
        // Row map of the expansion; a range ending in the sample rows stretches to the last BOM line.
        func move(_ r: Int, _ end: Bool) -> Int { r < first ? r : r > last ? r + delta : end ? first + lines - 1 : first + min(r - first, lines - 1) }
        /// Cells outside the samples (offset nil) follow the row map; sample copies move relative references with their row.
        func rewrite(_ c: XML, offset: Int?) throws {
            guard let f = c.nodes("f").first else { return }
            f.text = try shift(f.text, sheet: sheet) { r, absolute, end in
                guard let offset, !absolute else { return move(r, end) }
                return move(r, false) + offset
            }
        }
        // Page breaks are stored as the row above the break; one between sample rows has no place in the expansion.
        for brk in root.all("rowBreaks").flatMap({ $0.nodes("brk") }) {
            guard let id = Int(brk.attributes["id"] ?? ""), id < first || id >= last else { throw refuse("Page breaks between the Excel BOM sample rows are unsupported") }
            brk.attributes["id"] = String(id < first ? id : id + delta)
        }
        // Defined names (print area, print titles, named ranges) on this sheet follow the same row map.
        if let sheet, let book = archive.parts["xl/workbook.xml"].flatMap({ String(data: $0, encoding: .utf8) }) {
            archive.parts["xl/workbook.xml"] = Data(try substitute(definedName, in: book) { group in
                let text = group(2)!.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&quot;", with: "\"")
                    .replacingOccurrences(of: "&apos;", with: "'").replacingOccurrences(of: "&amp;", with: "&")
                let moved = try shift(text, sheet: sheet, bare: false) { r, _, end in move(r, end) }
                return moved == text ? nil : group(1)! + XML.escaped(moved) + group(3)!
            }.utf8)
        }
        for merged in root.all("mergeCell") {
            let ends = (merged.attributes["ref"] ?? "").split(separator: ":").map { position(String($0)) }
            guard ends.count == 2, let a = ends[0], let b = ends[1], a.row > last || b.row < first else { throw refuse("Merged cells intersect the Excel BOM data rows") }
            merged.attributes["ref"] = letter(a.column) + String(move(a.row, false)) + ":" + letter(b.column) + String(move(b.row, true))
        }
        var above: [XML] = [], below: [XML] = []
        for (r, row) in byNumber.sorted(by: { $0.key < $1.key }) where r < first || r > last {
            row.attributes["r"] = String(move(r, false))
            for c in row.nodes("c") { try rewrite(c, offset: nil); c.attributes["r"] = letter(position(c.attributes["r"]!)!.column) + row.attributes["r"]! }
            if r < first { above.append(row) } else { below.append(row) }
        }
        let declared = Dictionary(declarations.compactMap { d in position(d.cell.attributes["r"]!).map { ($0.column, d) } }, uniquingKeysWith: { a, _ in a })
        var generated: [XML] = []
        for i in 0..<lines {
            let j = i == 0 ? 0 : i == lines - 1 ? samples.count - 1 : min(i, max(samples.count - 2, 0)), r = first + i
            let row = XML("row", attributes: samples[j].attributes); row.attributes["r"] = String(r)
            var cells: [Int: XML] = [:]
            for original in samples[j].nodes("c") {
                let c = original.clone(), column = position(c.attributes["r"]!)!.column
                c.attributes["r"] = letter(column) + String(r)
                if rows.isEmpty { c.children = []; c.attributes.removeValue(forKey: "t") }
                else if let base = numbering[column] { c.replaceContent(with: cell(String(base + i), at: c.attributes["r"]!, style: c.attributes["s"], numeric: true)) }
                else { try rewrite(c, offset: r - move(first + j, false)) }
                cells[column] = c
            }
            for (column, d) in declared {
                let value = rows.isEmpty ? "" : d.index.map { rows[i][$0] } ?? ""
                let numeric = d.index.map { columns[$0].caseInsensitiveCompare("Quantity") == .orderedSame } ?? false
                cells[column] = cell(value, at: letter(column) + String(r), style: cells[column]?.attributes["s"] ?? d.cell.attributes["s"], numeric: numeric)
            }
            row.children = cells.keys.sorted().map { cells[$0]! }
            generated.append(row)
        }
        data.children = above + generated + below
        // Drawing anchors are zero-based rows; anchors below the header follow the same row map.
        guard let rels = archive.parts[relationships(path)] else { return }
        for rel in try XML.read(rels).nodes("Relationship") where rel.attributes["Type"]?.hasSuffix("/drawing") == true && rel.attributes["TargetMode"] != "External" {
            let target = resolve(rel.attributes["Target"] ?? "", from: path)
            guard let drawing = archive.parts[target].flatMap({ String(data: $0, encoding: .utf8) }) else { throw refuse("Missing or invalid Excel BOM drawing") }
            guard !(archive.parts[relationships(target)].map { String(decoding: $0, as: UTF8.self).contains("/chart") } ?? false) else { throw refuse("Charts on the Excel BOM worksheet are unsupported") }
            archive.parts[target] = Data(try substitute(anchor, in: drawing) { group in
                guard let row = Int(group(4)!), row < 1_048_576 else { throw refuse("Invalid Excel BOM drawing anchor") }
                let p = group(1)!
                return "<\(p)\(group(2)!)>\(group(3)!)<\(p)row>\(move(row + 1, group(2) == "to") - 1)</\(p)row>"
            }.utf8)
        }
    }

    private static let definedName = try! NSRegularExpression(pattern: "(<(?:[A-Za-z0-9_]+:)?definedName\\b[^>]*>)([^<]*)(</(?:[A-Za-z0-9_]+:)?definedName>)")
    private static let anchor = try! NSRegularExpression(pattern: "<((?:[A-Za-z0-9_]+:)?)(from|to)>(.*?)<\\1row>([0-9]{1,7})</\\1row>", options: .dotMatchesLineSeparators)
    /// String literals and lone quoted names are matched and kept. Group 1 is an optional sheet qualifier (2 quoted, 3 plain);
    /// then an A1 cell or range (groups 4-7, 8-11), a whole-row range (12-15) or a whole-column range (16-19).
    private static let reference = try! NSRegularExpression(pattern: #""(?:[^"]|"")*"|(?<![\p{L}\p{N}_.!:$'\]])((?:'((?:[^']|'')+)'|([\p{L}_][\p{L}\p{N}_.]*))!)?(?:(\$?)([A-Z]{1,3})(\$?)([0-9]{1,7})(?![\p{L}\p{N}_(!])(?::(\$?)([A-Z]{1,3})(\$?)([0-9]{1,7})(?![\p{L}\p{N}_(]))?|(\$?)([0-9]{1,7}):(\$?)([0-9]{1,7})(?![\p{L}\p{N}_(.:])|(\$?)([A-Z]{1,3}):(\$?)([A-Z]{1,3})(?![\p{L}\p{N}_(:]))|'(?:[^']|'')*'"#)
    private static let calcChain = try! NSRegularExpression(pattern: "<(?:Relationship|Override)\\b[^>]*calcChain\\.xml[^>]*/>")

    /// Rewrites references to `sheet`: unqualified ones when `bare` (a formula on that sheet) and those qualified with its
    /// name; other sheets' stay. rows(row, absolute, rangeEnd) moves rows; relative columns move by `columns`.
    private static func shift(_ formula: String, sheet: String?, bare: Bool = true, columns offset: Int = 0, rows: (Int, Bool, Bool) throws -> Int) throws -> String {
        try substitute(reference, in: formula) { group in
            guard group(5) != nil || group(13) != nil || group(17) != nil else { return nil }
            let qualifier = group(2).map { $0.replacingOccurrences(of: "''", with: "'") } ?? group(3)
            guard qualifier.map({ name in sheet.map { name.caseInsensitiveCompare($0) == .orderedSame } ?? false }) ?? bare else { return nil }
            let outside = CommandError.invalidArgument("Excel BOM expansion moves a formula reference outside the worksheet")
            func row(_ base: Int, end: Bool) throws -> String {
                let moved = try rows(Int(group(base + 1)!)!, !group(base)!.isEmpty, end)
                guard (1...1_048_576).contains(moved) else { throw outside }
                return group(base)! + String(moved)
            }
            func column(_ base: Int) throws -> String? {
                guard let number = columnNumber(group(base + 1)!) else { return nil }
                let moved = number + (group(base)!.isEmpty ? offset : 0)
                guard (1...16_384).contains(moved) else { throw outside }
                return group(base)! + letter(moved)
            }
            let body: String
            if group(5) != nil {
                var ends: [String] = []
                for (base, end) in [(4, false), (8, true)] where group(base + 1) != nil {
                    guard let letters = try column(base) else { return nil }
                    ends.append(letters + (try row(base + 2, end: end)))
                }
                body = ends.joined(separator: ":")
            } else if group(13) != nil {
                body = try row(12, end: false) + ":" + row(14, end: true)
            } else {
                guard let from = try column(16), let to = try column(18) else { return nil }
                body = from + ":" + to
            }
            return (group(1) ?? "") + body
        }
    }
    private static func substitute(_ pattern: NSRegularExpression, in source: String, _ replace: ((Int) -> String?) throws -> String?) throws -> String {
        let text = source as NSString
        var out = "", cursor = 0
        for match in pattern.matches(in: source, range: NSRange(location: 0, length: text.length)) {
            guard let replacement = try replace({ match.range(at: $0).location == NSNotFound ? nil : text.substring(with: match.range(at: $0)) }) else { continue }
            out += text.substring(with: NSRange(location: cursor, length: match.range.location - cursor)) + replacement
            cursor = NSMaxRange(match.range)
        }
        return out + text.substring(from: cursor)
    }
    private static func recalculateOnLoad(_ archive: inout WorkbookArchive) {
        func edit(_ part: String, _ change: (String) -> String) {
            if let data = archive.parts[part], let text = String(data: data, encoding: .utf8) { archive.parts[part] = Data(change(text).utf8) }
        }
        if archive.parts.removeValue(forKey: "xl/calcChain.xml") != nil {
            for part in ["xl/_rels/workbook.xml.rels", "[Content_Types].xml"] { edit(part) { calcChain.stringByReplacingMatches(in: $0, range: NSRange($0.startIndex..., in: $0), withTemplate: "") } }
        }
        edit("xl/workbook.xml") { text in
            if text.contains("<calcPr") {
                return text.replacingOccurrences(of: #"\s+fullCalcOnLoad="[^"]*""#, with: "", options: .regularExpression).replacingOccurrences(of: "<calcPr", with: "<calcPr fullCalcOnLoad=\"1\"")
            }
            // calcPr precedes every element listed here in CT_Workbook.
            let next = ["<oleSize", "<customWorkbookViews", "<pivotCaches", "<smartTagPr", "<smartTagTypes", "<webPublishing", "<fileRecoveryPr", "<webPublishObjects", "<extLst", "</workbook>"]
            guard !text.contains("calcPr"), let at = next.compactMap({ text.range(of: $0)?.lowerBound }).min() else { return text }
            return text.replacingCharacters(in: at..<at, with: "<calcPr fullCalcOnLoad=\"1\"/>")
        }
    }
    private static func relationships(_ part: String) -> String {
        let slash = part.lastIndex(of: "/").map { part.index(after: $0) } ?? part.startIndex
        return part[..<slash] + "_rels/" + part[slash...] + ".rels"
    }
    private static func resolve(_ target: String, from part: String) -> String {
        var parts = target.hasPrefix("/") ? [] : part.split(separator: "/").dropLast().map(String.init)
        for piece in target.split(separator: "/") where piece != "." { if piece == ".." { _ = parts.popLast() } else { parts.append(String(piece)) } }
        return parts.joined(separator: "/")
    }
    private static func columnNumber(_ letters: some StringProtocol) -> Int? {
        var column = 0
        for character in letters.utf8 {
            guard (65...90).contains(character), column <= 16_384 else { return nil }
            column = column * 26 + Int(character) - 64
        }
        return (1...16_384).contains(column) ? column : nil
    }
    private static func position(_ ref: String) -> (column: Int, row: Int)? {
        let letters = ref.prefix(while: { $0.isASCII && $0.isLetter })
        guard let column = columnNumber(letters.uppercased()), let row = Int(ref.dropFirst(letters.count)), (1...1_048_576).contains(row) else { return nil }
        return (column, row)
    }
    private static func letter(_ value: Int) -> String {
        var n = value, result = ""
        while n > 0 { n -= 1; result = String(UnicodeScalar(65+n%26)!) + result; n /= 26 }
        return result
    }
    private static func cell(_ value: String, at ref: String, style: String?, numeric: Bool = false) -> XML {
        let node = XML("c", attributes: ["r": ref, "t": "inlineStr"])
        if let style { node.attributes["s"] = style }
        if numeric, let number = Int(value), number >= 0 {
            node.attributes.removeValue(forKey: "t")
            let number = XML("v"); number.text = value; node.children = [number]; return node
        }
        let inline = XML("is"), text = XML("t", attributes: ["xml:space": "preserve"]); text.text = value
        inline.children = [text]; node.children = [inline]; return node
    }
}

private final class XML: NSObject, XMLParserDelegate {
    let name: String
    var attributes: [String: String]
    var children: [XML] = []
    var text = ""
    init(_ name: String, attributes: [String: String] = [:]) { self.name = name; self.attributes = attributes }
    func nodes(_ name: String) -> [XML] { children.filter { $0.name == name } }
    func all(_ name: String) -> [XML] { nodes(name) + children.flatMap { $0.all(name) } }
    func replaceContent(with node: XML) { attributes = node.attributes; children = node.children; text = node.text }
    func clone() -> XML { let node = XML(name, attributes: attributes); node.text = text; node.children = children.map { $0.clone() }; return node }
    static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
    }
    var xml: String { "<" + name + attributes.keys.sorted().map { " \($0)=\"\(Self.escaped(attributes[$0]!))\"" }.joined() + ">" + Self.escaped(text) + children.map(\.xml).joined() + "</" + name + ">" }
    private var stack: [XML] = []
    private var failed = false
    static func read(_ data: Data) throws -> XML {
        guard data.count < 16*1024*1024, let source = String(data: data, encoding: .utf8), !source.contains("<!DOCTYPE"), !source.contains("<!ENTITY") else { throw CommandError.invalidArgument("Unsupported Excel XML encoding or declarations") }
        let delegate = XML("root"), parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false; parser.delegate = delegate
        guard parser.parse(), !delegate.failed, delegate.children.count == 1 else { throw CommandError.invalidArgument("Invalid Excel template XML") }
        return delegate.children[0]
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        guard stack.count < 64 else { failed = true; parser.abortParsing(); return }
        let node = XML(name, attributes: attributes); (stack.last ?? self).children.append(node); stack.append(node)
    }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let value = String(data: CDATABlock, encoding: .utf8) else { failed = true; parser.abortParsing(); return }
        stack.last?.text += value
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, didEndElement: String, namespaceURI: String?, qualifiedName: String?) { _ = stack.popLast() }
}
