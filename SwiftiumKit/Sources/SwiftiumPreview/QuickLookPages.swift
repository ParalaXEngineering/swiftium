import AltiumFormats
import Foundation
import SwiftiumModel

/// The HTML pages of Quick Look previews that are not one drawing: a library's item grid, a project's document list, and the
/// text summaries of DbLib, OutJob and BomDoc files read from the file alone (a DbLib never connects to its database).
enum QuickLookPages {
    /// Rows of a long table shown (BOM items, outputs); the rest is counted.
    static let maximumRows = 100

    /// `libraries`: each embedded library's path, kind, item count and the names of its first items; `images` has `"<l>-<i>"`
    /// for each drawn one.
    static func library(_ title: String, _ libraries: [(path: String, kind: EditableLibrary.Kind, count: Int, names: [String])], images: Set<String>) -> String {
        var body = ""
        // One item in one library fills the view; otherwise the cells share the width.
        let single = libraries.count == 1 && libraries[0].names.count == 1
        for (l, library) in libraries.enumerated() {
            let noun = library.kind == .schematic ? "symbol" : "footprint"
            if libraries.count > 1 { body += "<h2>\(escape(library.path))</h2>" }
            body += "<p class=muted>\(counted(library.count, noun))\(library.names.count < library.count ? ", first \(library.names.count) shown" : "")</p><div class=\"grid\(single ? " single" : "")\">"
            for (i, name) in library.names.enumerated() {
                let picture = images.contains("\(l)-\(i)") ? "<img src=\"cid:\(l)-\(i)\">" : "<div class=empty>no drawing</div>"
                body += "<div class=cell>\(picture)<br>\(escape(name))</div>"
            }
            body += "</div>"
        }
        if libraries.isEmpty { body = "<p class=muted>No symbol or footprint library inside.</p>" }
        return page(title, body)
    }

    static func project(_ name: String, _ references: [ProjectReference], drawing: Bool) -> String {
        let groups: [(String, (String) -> Bool)] = [
            ("Sheets", { $0 == "schdoc" }), ("Boards", { $0 == "pcbdoc" }),
            ("Libraries", { ["schlib", "pcblib", "intlib", "dblib", "svndblib", "dblink"].contains($0) }),
        ]
        var body = drawing ? "<img class=drawing src=\"cid:drawing\">" : ""
        var rest = references
        for (title, matches) in groups + [("Other documents", { _ in true })] {
            let rows = rest.filter { matches($0.kind) }
            rest.removeAll { matches($0.kind) }
            guard !rows.isEmpty else { continue }
            body += "<h2>\(title) (\(rows.count))</h2>" + table(["Document", ""], rows.map { [$0.path, $0.status == .found ? "" : $0.status.rawValue] })
        }
        if references.isEmpty { body += "<p class=muted>No documents.</p>" }
        return page(name, body)
    }

    static func dbLib(_ url: URL) throws -> String {
        let sections = try ProjectDocument.sections(of: Data(contentsOf: url), utf8First: true).sections
        let connection = sections.lazy.compactMap { $0.value("ConnectionString") }.first
        let tables = sections.filter { $0.name.lowercased().hasPrefix("table") }
        var body = "<p>Connection: \(escape(connection.flatMap(provider) ?? "unknown")) <span class=muted>(not connected)</span></p>"
        body += "<h2>\(counted(tables.count, "table"))</h2>"
        body += table(["Table", ""], tables.map { [$0.value("TableName") ?? $0.name, $0.value("Enabled")?.lowercased() == "false" ? "disabled" : ""] })
        return page(url.lastPathComponent, body)
    }

    /// The `Provider=` (or `Driver=`) value of a connection string: never the rest, which may name a server, user or password.
    static func provider(_ connection: String) -> String? {
        connection.split(separator: ";").lazy.map { $0.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) } }
            .first { $0.count == 2 && ["provider", "driver"].contains($0[0].lowercased()) }?[1]
    }

    static func outJob(_ url: URL) throws -> String {
        let job = try OutputJob(contentsOf: url)
        var body = job.groups.isEmpty ? "<p class=muted>No output group.</p>" : ""
        for group in job.groups {
            if job.groups.count > 1 { body += "<h2>\(escape(group.name.isEmpty ? "Group \(group.index)" : group.name))</h2>" }
            let media = group.media.map { $0.type.isEmpty ? $0.name : "\($0.name) (\($0.type))" }
            body += "<p>Output media: \(escape(media.isEmpty ? "none" : media.joined(separator: ", ")))</p>"
            body += table(["Output", "Type", "Category", "Document", "Enabled"], group.outputs.map {
                [$0.name, $0.type, $0.category, $0.documentPath, $0.enabled ? "yes" : "no"]
            })
        }
        return page(url.lastPathComponent, body)
    }

    static func bomDoc(_ url: URL) throws -> String {
        let bom = try ActiveBom(contentsOf: url)
        var body = "<p class=muted>\(counted(bom.items.count, "item"))\(bom.variants.isEmpty ? "" : ", \(counted(bom.variants.count, "variant"))")</p>"
        body += table(["Design item", "Description", "Comment", "Type", "Status"], bom.items.map {
            [$0.designItemID, $0.description, $0.comment, $0.itemType, $0.status]
        })
        return page(url.lastPathComponent, body)
    }

    static func counted(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }

    /// At most `maximumRows` rows, then a count of the others.
    static func table(_ header: [String], _ rows: [[String]]) -> String {
        guard !rows.isEmpty else { return "" }
        var html = "<table><tr>" + header.map { "<th>\(escape($0))</th>" }.joined() + "</tr>"
        for row in rows.prefix(maximumRows) { html += "<tr>" + row.map { "<td>\(escape($0))</td>" }.joined() + "</tr>" }
        html += "</table>"
        if rows.count > maximumRows { html += "<p class=muted>\(rows.count - maximumRows) more</p>" }
        return html
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func page(_ title: String, _ body: String) -> String {
        """
        <!DOCTYPE html><html><head><meta charset="utf-8"><style>
        body{font:13px -apple-system,sans-serif;margin:20px;color:#222;background:#fff}
        h1{font-size:18px;margin:0 0 4px}h2{font-size:14px;margin:18px 0 6px}.muted{color:#888}
        .grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(200px,1fr));gap:12px}.cell{text-align:center;font-size:11px;word-break:break-all}
        .cell img,.empty{width:100%;aspect-ratio:1;object-fit:contain;background:#f2f2f2;border-radius:4px}
        .single{grid-template-columns:1fr}.single .cell img,.single .empty{aspect-ratio:auto;height:calc(100vh - 130px)}
        .empty{display:flex;align-items:center;justify-content:center;color:#aaa}.drawing{max-width:100%;max-height:60vh}
        table{border-collapse:collapse}th,td{border-bottom:1px solid #ddd;padding:3px 8px;text-align:left;vertical-align:top}
        </style></head><body><h1>\(escape(title))</h1>\(body)</body></html>
        """
    }
}
