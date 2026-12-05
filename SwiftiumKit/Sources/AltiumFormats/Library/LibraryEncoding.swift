import Foundation
import AltiumContainer
import SwiftiumModel
import SwiftiumZlib

func libraryLE<T: FixedWidthInteger>(_ value: T) -> Data {
    var value = value.littleEndian
    return withUnsafeBytes(of:&value) { Data($0) }
}
func libraryBlock(_ payload: Data, flag: UInt8 = 0) throws -> Data {
    guard payload.count <= 0xFFFFFF else { throw LibraryError.unsupported("Library record exceeds 24-bit length") }
    return libraryLE(UInt32(payload.count) | UInt32(flag)<<24) + payload
}
/// A PcbLib `pstring-block` name (`Library/Data`, `SectionKeys`, a footprint's `Data` head): its `pcbPlainText`.
func libraryName(_ name: String) throws -> Data {
    guard let bytes = pcbPlainText(name).data(using:.windowsCP1252), bytes.count <= 255 else { throw LibraryError.unsupported("Directory name requires at most 255 Windows-1252 bytes") }
    return libraryLE(UInt32(bytes.count+1)) + Data([UInt8(bytes.count)]) + bytes
}
/// PcbLib plain text (Character sets): NFC first; text Windows-1252 spells keeps its bytes, other text is written
/// in Windows-1252 with `?` for the rest, and Parameters carries its `UNICODE__` twin (`pcbUnicodeTwin`). Storage names derive
/// from it, as from the plain name a reader finds in `Library/Data`.
func pcbPlainText(_ text: String) -> String {
    let text = text.precomposedStringWithCanonicalMapping
    guard text.data(using:.windowsCP1252) == nil,let lossy = text.data(using:.windowsCP1252,allowLossyConversion:true) else { return text }
    return String(data:lossy,encoding:.windowsCP1252) ?? text
}
/// The `charlist` (UTF-16 code units of the NFC form) of text Windows-1252 cannot spell; nil for text it can.
func pcbUnicodeTwin(_ text: String) -> String? {
    let text = text.precomposedStringWithCanonicalMapping
    return text.data(using:.windowsCP1252) == nil ? text.utf16.map(String.init).joined(separator:",") : nil
}
/// Preserve all unedited tokens, including duplicate and unknown keys and their byte spelling.
func libraryPropertyEdits(_ payload: Data, _ edits: [String:String?]) throws -> Data {
    if edits.isEmpty { return payload }
    var body = payload
    var zeros = Data()
    while body.last == 0 { body.removeLast(); zeros.append(0) }
    var output = Data(), spelling: [String:String] = [:]
    for token in body.split(separator:124,omittingEmptySubsequences:false) {
        if let eq = token.firstIndex(of:61) {
            let key = String(decoding:token[..<eq],as:UTF8.self).uppercased()
            let plain = key.hasPrefix("%UTF8%") ? String(key.dropFirst(6)) : key
            if edits.keys.contains(plain) {
                let original = String(decoding:token[..<eq],as:UTF8.self)
                spelling[plain] = original.uppercased().hasPrefix("%UTF8%") ? String(original.dropFirst(6)) : original
                continue
            }
        }
        if !output.isEmpty { output.append(124) }
        output.append(contentsOf:token)
    }
    for key in edits.keys.sorted() {
        guard let value = edits[key]! else { continue }
        guard !value.contains("|"), !value.contains("\0"), !key.contains("|"), !key.contains("=") else { throw LibraryError.unsupported("Property contains a record delimiter") }
        if output.last != 124 { output.append(124) }
        let name = spelling[key] ?? key
        // The escaped pipe `¦` as Altium writes it: the UTF-8 twin, then 0x8E (cp1252 `Ž`) in the code-page value.
        // ponytail: a value with a literal `Ž` too keeps plain cp1252 (Altium doubles that byte, a Likely rule).
        if value.contains("¦"), !value.contains("Ž"), let bytes = value.replacingOccurrences(of:"¦",with:"Ž").data(using:.windowsCP1252) {
            output.append(Data(("%UTF8%"+name+"="+value+"|"+name+"=").utf8)); output.append(bytes)
        } else if let bytes = value.data(using:.windowsCP1252) {
            output.append(Data((name+"=").utf8)); output.append(bytes)
        } else {
            output.append(Data(("%UTF8%"+name+"="+value).utf8))
        }
    }
    if output.first != 124 { output.insert(124,at:0) }
    return output + (zeros.isEmpty ? Data([0]) : zeros)
}
func libraryEditedBlock(_ data: Data,_ edits: [String:String?]) throws -> Data {
    var c = LibraryCursor(data); let block = try c.propblock(); try c.end()
    guard block.flag == 0 else { throw LibraryError.unsupported("Expected a property record") }
    return try libraryBlock(libraryPropertyEdits(block.payload,edits))
}
func libraryPropertiesBlock(_ p: [String:String]) throws -> Data {
    try libraryBlock(libraryPropertyEdits(Data([0]),p.mapValues { Optional($0) }))
}
/// The properties the SchLib and SchDoc writers store for `node` (its typed fields over its kept properties).
public func symbolProperties(_ node: SchematicNode) throws -> [String:String] {
    var p = node.properties
    func coord(_ key: String,_ value: Int64) { p[key] = String(value/100000); p[key+"_FRAC"] = String(value%100000) }
    p["RECORD"] = String(node.recordKind); p["OWNERPARTID"] = String(node.part); p["OWNERPARTDISPLAYMODE"] = String(node.displayMode)
    coord("LOCATION.X",node.location.x); coord("LOCATION.Y",node.location.y)
    p["COLOR"] = String(node.color); p["AREACOLOR"] = String(node.areaColor)
    p["LINEWIDTH"] = String(node.lineWidth)
    // Write rules of 10 3.5: a rectangle keeps its style in LINESTYLEEXT only (LINESTYLE as stored, 0); dash-dot exists only in
    // LINESTYLEEXT (a nonzero LINESTYLE is dropped); a dashed or dotted line or polyline carries both keys. The decoder reads
    // LINESTYLEEXT, else LINESTYLE, so EXT is also written when kept or when LINESTYLE alone would not give the style.
    if [.bezier, .arc, .pie].contains(node.record) {
        guard node.lineStyle == 0 else { throw LibraryError.unsupported("This graphics record cannot store a line style") }
        p["LINESTYLE"] = nil; p["LINESTYLEEXT"] = nil
    } else {
        if node.lineStyle == 3 { if Int(p["LINESTYLE"] ?? "0") != 0 { p["LINESTYLE"] = nil } }
        else if node.recordKind != 14 { p["LINESTYLE"] = String(node.lineStyle) }
        let both = (node.recordKind == 13 || node.recordKind == 6) && node.lineStyle != 0
        if both || p["LINESTYLEEXT"] != nil || Int(p["LINESTYLE"] ?? "0") != node.lineStyle { p["LINESTYLEEXT"] = String(node.lineStyle) }
    }
    p["ORIENTATION"] = String(node.orientation); p["JUSTIFICATION"] = String(node.justification); p["FONTID"] = String(node.font)
    p["ISHIDDEN"] = node.hidden ? "T" : "F"; p["ISSOLID"] = node.solid ? "T" : "F"; p["TRANSPARENT"] = node.transparent ? "T" : "F"; p["ISMIRRORED"] = node.mirrored ? "T" : "F"
    if p["IGNOREONLOAD"] != nil { p["IGNOREONLOAD"] = node.hidden ? "T" : "F" }
    switch node.content {
    case let .component(part,mode,name): p["CURRENTPARTID"] = String(part); p["DISPLAYMODE"] = String(mode); p["LIBREFERENCE"] = name
    case let .pin(length,c,name,number):
        coord("PINLENGTH",length); p["PINCONGLOMERATE"] = String(c); p["NAME"] = name; p["DESIGNATOR"] = number
        for (key,value) in [("FORMALTYPE","1"),("ELECTRICAL","0"),("DESCRIPTION",""),("SYMBOL_INNEREDGE","0"),("SYMBOL_OUTEREDGE","0"),("SYMBOL_INSIDE","0"),("SYMBOL_OUTSIDE","0"),("SWAPIDGROUP",""),("SWAPIDPART",""),("DEFAULTVALUE","")] { if p[key] == nil { p[key] = value } }
    case let .path(points,_):
        if node.recordKind == 13 || node.recordKind == 37 {
            guard points.count == 2, points[0] == node.location else { throw LibraryError.unsupported("Line requires its location as first endpoint") }
            coord("CORNER.X",points[1].x); coord("CORNER.Y",points[1].y)
        } else {
            p["LOCATIONCOUNT"] = String(min(points.count,50)); p["EXTRALOCATIONCOUNT"] = String(max(0,points.count-50))
            for (i,v) in points.enumerated() { let n = i+1; coord(n <= 50 ? "X\(n)" : "EX\(n)",v.x); coord(n <= 50 ? "Y\(n)" : "EY\(n)",v.y) }
        }
    // A sheet symbol or harness connector stores its size from its top-left location.
    case let .rectangle(corner) where node.recordKind == 15 || node.recordKind == 215: coord("XSIZE",corner.x-node.location.x); coord("YSIZE",node.location.y-corner.y)
    case let .rectangle(corner): coord("CORNER.X",corner.x); coord("CORNER.Y",corner.y)
    case let .image(corner):
        coord("CORNER.X",corner.x); coord("CORNER.Y",corner.y)
        for key in ["KEEPASPECT", "EMBEDIMAGE", "SHOWBORDER"] { p[key] = ["T", "TRUE"].contains(p[key]?.uppercased() ?? "") ? "T" : "F" }
    case let .ellipse(x,y): coord("RADIUS",x); coord("SECONDARYRADIUS",y)
    case let .arc(x,y,start,end):
        guard start.isFinite,end.isFinite else { throw LibraryError.unsupported("Nonfinite symbol angle") }
        coord("RADIUS",x); if node.recordKind == 11 { coord("SECONDARYRADIUS",y) } else if x != y { throw LibraryError.unsupported("Circular arc has unequal radii") }
        p["STARTANGLE"] = String(start); p["ENDANGLE"] = String(end)
    case let .text(text): p["TEXT"] = text
    // These kinds decode their content only from their own record (another kind would reopen as something else).
    case let .junction(size) where node.recordKind == 29: p["SIZE"] = String(size)
    case let .power(name,style) where node.recordKind == 17: p["TEXT"] = name; p["STYLE"] = String(style)
    case let .port(name,width,height,style) where node.recordKind == 18: p["NAME"] = name; coord("WIDTH",width); coord("HEIGHT",height); p["STYLE"] = String(style)
    case let .sheet(width, height, fonts) where node.recordKind == 31:
        guard width > 0, height > 0 else { throw LibraryError.unsupported("Nonpositive sheet size") }
        // Keep a standard size's representation; explicit size edits set custom or standard keys before encoding.
        if let decoded = try? SchematicDocument.decode(kind: 31, p: p), case let .sheet(w,h,_) = decoded.content, w == width, h == height {} else {
            p["USECUSTOMSHEET"] = "T"; coord("CUSTOMX", width); coord("CUSTOMY", height)
        }
        p = try libraryFontProperties(fonts, keeping: p)
    case .container,.unsupported: break
    default: throw LibraryError.unsupported("Record content does not match its record kind")
    }
    return p
}
func libraryDiff(_ a: [String:String],_ b: [String:String]) -> [String:String?] {
    var result: [String:String?] = [:]
    for key in Set(a.keys).union(b.keys) where a[key] != b[key] { result[key] = .some(b[key]) }
    // A coordinate is one whole/_FRAC pair and the stored pair may be absent or noncanonical, so a change writes both (0 drops _FRAC).
    for key in result.keys {
        let whole = key.hasSuffix("_FRAC") ? String(key.dropLast(5)) : key, fraction = b[whole+"_FRAC"]
        guard [a,b].allSatisfy({ $0[whole] != nil && $0[whole+"_FRAC"] != nil }) else { continue }   // symbolProperties' coordinates
        result[whole] = .some(b[whole]); result[whole+"_FRAC"] = .some(fraction == "0" ? nil : fraction)
    }
    return result
}

/// `maximumBytes`: 16 MiB for library-internal streams; the IntLib compiler passes the 256 MiB `LibraryCompression.envelope`
/// inflate cap, so whatever it embeds reads back.
func libraryDeflate(_ data: Data, maximumBytes: Int = 16*1024*1024) throws -> Data {
    guard data.count <= maximumBytes else { throw LibraryError.inflatedSizeLimit }
    var output = Data(count:data.count + data.count/100 + 1024), count = output.count
    let code = data.withUnsafeBytes { input in output.withUnsafeMutableBytes { dest in
        swiftium_deflate(input.bindMemory(to:UInt8.self).baseAddress,input.count,dest.bindMemory(to:UInt8.self).baseAddress,&count)
    } }
    guard code == 0 else { throw LibraryError.malformed("zlib encoder failed") }
    output.count = count; return output
}
struct LibraryPinSideEntry {
    var index: Int
    var compressed: Data
    var raw: Data
}
func libraryPinSideEntries(_ data: Data) throws -> (Data,[LibraryPinSideEntry]) {
    var c = LibraryCursor(data); let header = try c.propblock()
    guard header.flag == 0 else { throw LibraryError.unsupported("Pin side-stream header") }
    var entries: [LibraryPinSideEntry] = []
    while c.offset < data.count {
        let block = try c.propblock(); var item = LibraryCursor(block.payload)
        guard block.flag == 1, try item.u8() == 0xD0, let index = Int(try item.pstring()), index >= 0 else { throw LibraryError.unsupported("Unknown pin side-stream framing") }
        let compressed = try item.take(Int(item.u32())); try item.end()
        entries.append(.init(index:index,compressed:compressed,raw:Data(data[block.range])))
    }
    return (Data(data[header.range]),entries)
}
func libraryPinSideBlock(index: Int,compressed: Data) throws -> Data {
    let name = Data(String(index).utf8)
    guard name.count <= 255 else { throw LibraryError.unsupported("Pin side-stream index") }
    return try libraryBlock(Data([0xD0,UInt8(name.count)])+name+libraryLE(UInt32(compressed.count))+compressed,flag:1)
}
