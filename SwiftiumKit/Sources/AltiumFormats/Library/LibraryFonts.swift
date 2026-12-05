import Foundation
import SwiftiumModel

func libraryFontUnion(_ baseline: [SchematicFont],model: EditableLibrary) -> [SchematicFont] {
    var result = baseline
    for id in model.order { for font in model.items[id]!.fonts where !result.contains(font) { result.append(font) } }
    return result
}

func libraryMappedFonts(_ item: EditableLibraryItem,to fonts: [SchematicFont]) throws -> EditableLibraryItem {
    guard var sheet = item.schematic,!item.fonts.isEmpty else { return item }
    var result = item
    func mapped(_ index: Int) throws -> Int {
        guard index >= 1,index <= item.fonts.count,let destination = fonts.firstIndex(of:item.fonts[index-1]) else { throw LibraryError.unsupported("Symbol font reference is outside its font table") }
        if fonts.indices.contains(index - 1), fonts[index - 1] == item.fonts[index - 1] { return index }
        return destination+1
    }
    for id in sheet.nodes.ids {
        var node = sheet.nodes[id]!
        // All graphical font references share the library table, including binary pin custom text.
        if node.record != .pin, node.properties["FONTID"] != nil || node.record == .textFrame || { if case .text = node.content { return true }; return false }() {
            node.font = try mapped(node.font)
        }
        for key in node.properties.keys where key == "FONTID" || key.hasSuffix("_CUSTOMFONTID") {
            guard let index = Int(node.properties[key]!) else { throw LibraryError.unsupported("Invalid symbol font reference") }
            node.properties[key] = String(try mapped(index))
        }
        try sheet.nodes.update(id,to:node)
    }
    result.schematic = sheet; result.fonts = fonts; return result
}

/// Altium stores whole sizes as integers, fractional sizes with four decimals, and only enabled flags.
/// Retain an existing spelling (and explicit F/0 keys) when its value did not change.
func libraryFontProperties(_ fonts: [SchematicFont], keeping original: [String:String]) throws -> [String:String] {
    var p = original
    p["FONTIDCOUNT"] = String(fonts.count)
    for (offset,font) in fonts.enumerated() {
        let i = offset+1, size = "SIZE\(i)"
        p["FONTNAME\(i)"] = font.name
        if p[size].flatMap(Double.init) != font.size {
            let text = font.size == font.size.rounded() ? String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), font.size) : String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), font.size)
            guard Double(text) == font.size else { throw LibraryError.unsupported("Font sizes support at most four decimal places") }
            p[size] = text
        }
        for (key,on) in [("BOLD",font.bold),("ITALIC",font.italic),("UNDERLINE",font.underline),("STRIKEOUT",font.strikeout)] where on || p["\(key)\(i)"] != nil { p["\(key)\(i)"] = on ? "T" : "F" }
        if font.rotation != 0 || p["ROTATION\(i)"] != nil { p["ROTATION\(i)"] = String(font.rotation) }
    }
    return p
}
func libraryFontHeader(_ fonts: [SchematicFont], keeping data: Data) throws -> [String:String?] {
    let original = try libraryProperties(data)
    return try libraryDiff(original, libraryFontProperties(fonts, keeping: original))
}
