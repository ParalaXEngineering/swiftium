import Foundation
import AltiumFormats
import SwiftiumModel

/// `schematic-colors <directory>`: every `*COLOR` property per record kind over the SchDoc and SchLib files under a folder,
/// with the files and objects per value; the most frequent value is Altium's default (`SchematicTheme.altiumDefaults`).
/// A missing COLOR, AREACOLOR or TEXTCOLOR (records with a text colour) counts as 0 (Altium omits zero values); a missing sheet
/// AREACOLOR is white. `--kind schdoc|schlib` limits the files.
func schematicColors(_ arguments: ArraySlice<String>) throws {
    let a = parse(arguments, options: ["--kind"])
    // Records with a separate text colour: sheet entry, port, text frame, note, harness entry.
    let textColored: Set<Int> = [16, 18, 28, 209, 216]
    struct Row: Codable { var record: Int; var property: String; var value: UInt32; var objects: Int; var files: Int }
    var objects: [String: Int] = [:], files: [String: Set<String>] = [:], failed = 0, read = 0
    func count(_ sheet: Schematic, _ file: String) {
        for id in sheet.nodes.ids {
            guard let node = sheet.nodes[id] else { continue }
            var values = ["COLOR": node.color, "AREACOLOR": node.properties["AREACOLOR"] == nil && node.recordKind == 31 ? 0xFFFFFF : node.areaColor]
            if textColored.contains(node.recordKind) { values["TEXTCOLOR"] = UInt32(node.properties["TEXTCOLOR"] ?? "0") ?? 0 }
            for (key, value) in node.properties where key.hasSuffix("COLOR") && values[key] == nil { if let v = UInt32(value) { values[key] = v } }
            for (key, value) in values { let k = "\(node.recordKind)|\(key)|\(value)"; objects[k, default: 0] += 1; files[k, default: []].insert(file) }
        }
    }
    let walker = FileManager.default.enumerator(at: a.file, includingPropertiesForKeys: nil)
    while let url = walker?.nextObject() as? URL {
        let kind = url.pathExtension.lowercased()
        guard kind == "schdoc" || kind == "schlib", a.options["--kind"].map({ $0 == kind }) ?? true else { continue }
        do {
            if kind == "schdoc" { count(try SchematicDocument(contentsOf: url).schematic, url.path) }
            else {
                let library = try SchematicLibrary(contentsOf: url)
                for item in library.items { if let symbol = try? library.symbol(named: item.name) { count(symbol.schematic, url.path) } }
            }
            read += 1
        } catch { failed += 1 }
    }
    let rows = objects.map { key, n in
        let p = key.split(separator: "|")
        return Row(record: Int(p[0])!, property: String(p[1]), value: UInt32(p[2])!, objects: n, files: files[key]!.count)
    }.sorted { ($0.record, $0.property, -$0.objects) < ($1.record, $1.property, -$1.objects) }
    if a.json { return print(try jsonLine(rows)) }
    print("\(read) files read, \(failed) unreadable")
    for r in rows { print("\(r.record)\t\(r.property)\t\(r.value)\t#\(String(format: "%06X", (r.value & 0xFF) << 16 | (r.value & 0xFF00) | (r.value >> 16 & 0xFF)))\t\(r.objects)\t\(r.files)") }
}
