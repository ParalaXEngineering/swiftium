import Foundation
import SwiftiumModel

extension PcbDocument {
    /// Every `Dimensions6` record (`Board.dimensionRecords`), the geometry of those Swiftium decodes and an issue for each other one.
    static func dimensions(_ cut: PcbRecordCut, board: Board) -> (records: [PCBDimensionRecord], geometry: [PCBDimension], issues: [String]) {
        var records: [PCBDimensionRecord] = [], dimensions: [PCBDimension] = [], issues: [String] = []
        for stream in cut.streams where stream.path.lowercased() == "dimensions6/data" {
            for (slot, range) in stream.records.enumerated() {
                let record = dimensionRecord(slot: UInt32(slot), bytes: stream.bytes.withUnsafeBytes { Array($0[range]) })
                records.append(record)
                do { dimensions.append(try dimensionGeometry(record, board: board, path: stream.path)) } catch { issues.append(String(describing: error)) }
            }
        }
        return (records, dimensions, issues)
    }

    /// One record as the reader cuts it: a `uint16` prefix and a `uint32` length, then the text properties.
    static func dimensionRecord(slot: UInt32, bytes: [UInt8]) -> PCBDimensionRecord {
        var properties: [PCBDimensionRecord.Property] = []
        bytes.withUnsafeBytes { raw in
            guard raw.count >= 6 else { return }
            let text = UnsafeRawBufferPointer(rebasing: raw[6...])
            forEachProperty(text) { key, value in
                properties.append(.init(key: text.string(key), value: Array(text[value]), keyRange: key.shifted(by: 6), valueRange: value.shifted(by: 6)))
            }
        }
        let prefix = bytes.count >= 2 ? UInt16(bytes[0]) | UInt16(bytes[1]) << 8 : 0
        return dimensionRecord(slot: slot, prefix: prefix, bytes: bytes, properties: properties)
    }

    /// A value an edit gives one `Dimensions6` key (`dimensionRecord(_:setting:)`).
    public enum DimensionValue: Equatable, Sendable {
        /// Ticks, spelled in the stored token's style (`mil` suffix or none, a sub-tick remainder kept).
        case coordinate(Int64)
        /// The stored coordinate plus this many ticks (a move), spelled as `coordinate`.
        case offset(Int64)
        /// A token written as given (`Mils`, `Outside`, `3`).
        case text(String)
        /// The layer token in the stored token's spelling (`PcbLayer.token(preferred:)`).
        case layer(PcbLayer)
        /// `TEXTPREFIX` / `TEXTSUFFIX`: Windows-1252 with a space stored as 0xFF (the reader maps it back); the record's
        /// `<KEY>UNIV` charlist, when it has one, says the same.
        case affix(String)
    }

    /// `record` with each key of `changes` (upper-cased record keys) set: the stored bytes with only those values replaced (every
    /// occurrence of a repeated key), the `uint32` length updated, then read again as the reader does. Refuses a key the record
    /// does not store, a value it cannot spell, and any result whose keys or read-back values differ from the request.
    public static func dimensionRecord(_ record: PCBDimensionRecord, setting changes: [String: DimensionValue]) throws(PcbWriteError) -> PCBDimensionRecord {
        guard record.bytes.count >= 6, !record.properties.isEmpty else { throw .unsupported("dimension record not read from a file") }
        let (record, changes) = try dimensionLayerForm(record, changes)
        let present = Set(record.properties.map { $0.key.uppercased() })
        if let missing = changes.keys.sorted().first(where: { !present.contains($0) }) { throw .unsupported("The dimension record stores no \(missing)") }
        func refuse(_ key: String) -> PcbWriteError { .unsupported("Cannot spell the dimension's \(key) value") }
        func safe(_ bytes: [UInt8], _ key: String) throws(PcbWriteError) -> [UInt8] {
            guard !bytes.contains(where: { [0, 0x0A, 0x0D, UInt8(ascii: "|")].contains($0) }) else { throw refuse(key) }
            return bytes
        }
        func spell(_ change: DimensionValue, _ stored: [UInt8], _ key: String) throws(PcbWriteError) -> [UInt8] {
            let token = String(decoding: stored, as: UTF8.self)
            switch change {
            case .offset: throw refuse(key)  // resolved per occurrence by the caller
            case let .coordinate(ticks):
                guard Int32(exactly: ticks) != nil else { throw .outOfRange("dimension \(key)") }
                guard let original = previewCoordinate(token), let lexeme = PropertyLexeme(token, coordinate: true) else { throw refuse(key) }
                // The stored token's sign, padding, decimals and suffix; the decimals extended to four (the tick) when needed.
                var text: String?
                let digits = lexeme.magnitude.split(separator: ".", omittingEmptySubsequences: false)
                for n in (lexeme.fractionalDigits ?? 0)...max(lexeme.fractionalDigits ?? 0, 4) where text == nil {  // a stored token of more than four decimals keeps its own
                    let fraction = digits.count > 1 ? digits[1] : ""
                    let padded = n == (lexeme.fractionalDigits ?? 0) ? token : lexeme.prefix + lexeme.sign + digits[0] + "." + fraction + String(repeating: "0", count: n - fraction.count) + lexeme.suffix
                    text = PropertyLexeme(padded, coordinate: true)?.coordinate(ticks, originalTicks: original)
                }
                guard let text, previewCoordinate(text) == ticks else { throw refuse(key) }
                return Array(text.utf8)
            case let .text(text):
                guard let bytes = text.data(using: .windowsCP1252) else { throw refuse(key) }
                return try safe(Array(bytes), key)
            case let .layer(layer):
                guard let text = layer.token(preferred: token), PcbLayer(token: text) == layer else { throw refuse(key) }
                return Array(text.utf8)
            case let .affix(text):
                // The reader maps 0xFF to a space: a stored 0xFF cannot be told from a space.
                guard !text.contains("\u{FF}"), let bytes = text.replacingOccurrences(of: " ", with: "\u{FF}").data(using: .windowsCP1252) else { throw refuse(key) }
                return try safe(Array(bytes), key)
            }
        }
        var bytes = record.bytes
        var moved: [Int: Int64] = [:]  // property index to the coordinate a move must read back
        // From the last property, so the ranges of the earlier ones stay valid.
        for (index, property) in record.properties.enumerated().reversed() {
            let key = property.key.uppercased()
            let value: [UInt8]
            if case let .offset(delta)? = changes[key] {
                // Each occurrence of a repeated key moves by the delta from its own value.
                guard let sum = previewCoordinate(String(decoding: property.value, as: UTF8.self))?.addingReportingOverflow(delta), !sum.overflow else { throw refuse(key) }
                moved[index] = sum.partialValue
                value = try spell(.coordinate(sum.partialValue), property.value, key)
            } else if let change = changes[key] {
                value = try spell(change, property.value, key)
            } else if key.hasSuffix("UNIV"), case let .affix(text)? = changes[String(key.dropLast(4))] {
                value = text.utf16.map(String.init).joined(separator: ",").utf8.map { $0 }
            } else { continue }
            if value != property.value { bytes.replaceSubrange(property.valueRange, with: value) }
        }
        // The length is 24 bits; the fourth byte is a flag kept as stored.
        guard bytes.count - 6 <= 0xFFFFFF else { throw .outOfRange("dimension record length") }
        bytes.replaceSubrange(2..<5, with: (0..<3).map { UInt8(truncatingIfNeeded: (bytes.count - 6) >> (8 * $0)) })
        let result = dimensionRecord(slot: record.slot, bytes: bytes)
        // The same keys in the same order, each edited key reading back the requested value.
        guard result.properties.map(\.key) == record.properties.map(\.key) else { throw .unsupported("dimension record keys changed") }
        let p = dimensionProperties(result.properties)
        for (index, ticks) in moved where previewCoordinate(String(decoding: result.properties[index].value, as: UTF8.self)) != ticks { throw refuse(record.properties[index].key) }
        for (key, change) in changes {
            let ok: Bool
            switch change {
            case .offset: ok = true  // checked per occurrence above
            case let .coordinate(ticks): ok = previewCoordinate(p[key]) == ticks
            case let .text(text): ok = p[key] == text
            case let .layer(layer): ok = p[key].flatMap(PcbLayer.init(token:)) == layer
            case let .affix(text): ok = (try? dimensionAffix(key, p)) == text && p[key].map { $0.replacingOccurrences(of: "ÿ", with: " ") } == text
            }
            guard ok else { throw refuse(key) }
        }
        return result
    }

    static let dimensionV7LayerKeys: Set<String> = ["LAYER_V7", "DIMENSIONLAYER_V7"]

    /// B1802: Altium's layer keys: Mechanical 17+ stores `LAYER` / `DIMENSIONLAYER` = MECHANICAL16 and the layer in
    /// `LAYER_V7` / `DIMENSIONLAYER_V7`; a layer the legacy token names has no V7 key (Altium re-saves a legacy MECHANICAL29 on
    /// Mechanical 16). A layer change in `changes` therefore inserts the missing V7 keys (`LAYER_V7` after `LAYER`,
    /// `DIMENSIONLAYER_V7` before `DIMENSIONLAYER`, as Altium orders them) or cuts them, and sets every layer key of the result.
    static func dimensionLayerForm(_ record: PCBDimensionRecord, _ changes: [String: DimensionValue]) throws(PcbWriteError) -> (PCBDimensionRecord, [String: DimensionValue]) {
        let keys = dimensionV7LayerKeys.union(["LAYER", "DIMENSIONLAYER"])
        let layers = changes.compactMap { key, value -> PcbLayer? in if keys.contains(key), case let .layer(l) = value { l } else { nil } }
        guard let layer = layers.first else { return (record, changes) }
        guard layers.allSatisfy({ $0 == layer }), let byte = layer.legacyByte, let token = layer.token(preferred: "MECHANICAL") else {
            throw .unsupported("Cannot spell the dimension's layer")
        }
        let legacy = PcbLayer(legacy: byte)
        var reshaped = dimensionRecordWithoutV7Layer(record)
        if legacy != layer {
            let present = Set(record.properties.map { $0.key.uppercased() })
            var bytes = record.bytes
            // From the last property, so the ranges of the earlier ones stay valid.
            for property in record.properties.reversed() where ["LAYER", "DIMENSIONLAYER"].contains(property.key.uppercased()) && !present.contains(property.key.uppercased() + "_V7") {
                let key = property.key.uppercased()
                guard let bar = bytes[..<property.keyRange.lowerBound].lastIndex(of: UInt8(ascii: "|")) else { throw .unsupported("dimension \(key) has no separator") }
                bytes.insert(contentsOf: Array("|\(key)_V7=\(token)".utf8), at: key == "LAYER" ? property.valueRange.upperBound : bar)
            }
            reshaped = bytes == record.bytes ? record : dimensionRecord(slot: record.slot, bytes: bytes)
        }
        var next = changes.filter { !keys.contains($0.key) }
        for key in reshaped.properties.map({ $0.key.uppercased() }) where keys.contains(key) { next[key] = .layer(dimensionV7LayerKeys.contains(key) ? layer : legacy) }
        return (reshaped, next)
    }

    /// `record` without its V7 layer keys (`dimensionLayerForm` adds or cuts them): the preserving writer compares the rest.
    static func dimensionRecordWithoutV7Layer(_ record: PCBDimensionRecord) -> PCBDimensionRecord {
        var bytes = record.bytes
        for property in record.properties.reversed() where dimensionV7LayerKeys.contains(property.key.uppercased()) {
            guard let bar = bytes[..<property.keyRange.lowerBound].lastIndex(of: UInt8(ascii: "|")) else { return record }
            bytes.removeSubrange(bar..<property.valueRange.upperBound)
        }
        return bytes == record.bytes ? record : dimensionRecord(slot: record.slot, bytes: bytes)
    }

    /// The properties by upper-cased key, the first of a repeated key, values as Windows-1252 text.
    static func dimensionProperties(_ properties: [PCBDimensionRecord.Property]) -> [String: String] {
        var p: [String: String] = [:]
        for property in properties where p[property.key.uppercased()] == nil { p[property.key.uppercased()] = property.value.withUnsafeBytes { ansi($0) } }
        return p
    }

    /// A dimension record with the typed values of its properties; also after an edit of `properties`.
    public static func dimensionRecord(slot: UInt32, prefix: UInt16, bytes: [UInt8] = [], properties: [PCBDimensionRecord.Property]) -> PCBDimensionRecord {
        let p = dimensionProperties(properties)
        func coord(_ key: String) -> Int64? { previewCoordinate(p[key]) }
        func number(_ key: String) -> Double? { p[key].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0.isFinite ? $0 : nil } }
        func flag(_ key: String) -> Bool? { p[key].flatMap { ["TRUE": true, "T": true, "FALSE": false, "F": false][$0.uppercased()] } }
        func point(_ x: String, _ y: String) -> PCBDimensionRecord.Point? { coord(x).flatMap { x in coord(y).map { .init(x: x, y: $0) } } }
        var v = PCBDimensionRecord.Values()
        v.kind = p["DIMENSIONKIND"].flatMap(Int.init)
        v.layer = dimensionLayer(p)
        let references = min(max(p["REFERENCES_COUNT"].flatMap(Int.init) ?? 0, 0), 64)
        v.references = (0..<references).map { point("REFERENCE\($0)POINTX", "REFERENCE\($0)POINTY") }
        v.objectID = p["OBJECTID"].flatMap(Int.init); v.angleStep = number("ANGLESTEP"); v.fontName = p["FONTNAME"]
        v.referencesCount = p["REFERENCES_COUNT"].flatMap(Int.init)
        // The present indices come from the keys (gaps kept, no cap beyond what the record holds).
        let textIndices = Set(p.keys.compactMap { key -> Int? in
            guard key.hasPrefix("TEXT") else { return nil }
            let rest = key.dropFirst(4), digits = rest.prefix(while: \.isNumber)
            guard !digits.isEmpty, ["X", "Y", "ANGLE", "MIRROR"].contains(String(rest.dropFirst(digits.count))) else { return nil }
            return Int(digits)
        })
        for i in textIndices.sorted() {
            v.texts.append(.init(index: i, position: point("TEXT\(i)X", "TEXT\(i)Y"), angle: number("TEXT\(i)ANGLE"), mirrored: flag("TEXT\(i)MIRROR")))
        }
        v.height = coord("HEIGHT"); v.angle = number("ANGLE")
        v.lineWidth = coord("LINEWIDTH"); v.arrowSize = coord("ARROWSIZE"); v.arrowLineWidth = coord("ARROWLINEWIDTH"); v.arrowLength = coord("ARROWLENGTH")
        v.extensionOffset = coord("EXTENSIONOFFSET"); v.extensionLineWidth = coord("EXTENSIONLINEWIDTH"); v.extensionPickGap = coord("EXTENSIONPICKGAP")
        v.textHeight = coord("TEXTHEIGHT"); v.textWidth = coord("TEXTWIDTH"); v.textLineWidth = coord("TEXTLINEWIDTH"); v.textGap = coord("TEXTGAP")
        v.arrowPosition = p["ARROWPOSITION"]; v.textPosition = p["TEXTPOSITION"]; v.unit = p["TEXTDIMENSIONUNIT"]
        v.precision = p["TEXTPRECISION"].flatMap(Int.init)
        v.prefix = try? dimensionAffix("TEXTPREFIX", p); v.suffix = try? dimensionAffix("TEXTSUFFIX", p)
        v.font = p["FONT"]; v.trueType = flag("USETTFONTS"); v.bold = flag("BOLD"); v.italic = flag("ITALIC")
        v.locked = flag("DIMENSIONLOCKED"); v.textFormat = p["TEXTFORMAT"]; v.style = p["STYLE"]
        return .init(slot: slot, prefix: prefix, bytes: bytes, properties: properties, values: v)
    }

    static func dimensionLayer(_ p: [String: String]) -> PcbLayer? {
        PcbLayer(token: p["DIMENSIONLAYER_V7"] ?? p["DIMENSIONLAYER"] ?? p["LAYER_V7"] ?? p["LAYER"] ?? "")
    }

    /// `<KEY>UNIV` spells the prefix/suffix as a UTF-16 charlist (TI: TEXTSUFFIX=MM, TEXTSUFFIXUNIV=77,77); it wins when present.
    /// Throws for an unreadable charlist.
    static func dimensionAffix(_ key: String, _ p: [String: String]) throws(CommandError) -> String {
        guard let list = p[key + "UNIV"], !list.isEmpty else { return (p[key] ?? "").replacingOccurrences(of:"ÿ",with:" ") }
        let units = list.split(separator:",",omittingEmptySubsequences:false).map { UInt16($0) }
        guard units.allSatisfy({ $0 != nil }), let text = String(validating:units.compactMap { $0 },as:UTF16.self) else {
            throw .invalidArgument("Unreadable \(key)UNIV")
        }
        return text
    }

    /// The geometry of one record of the supported kinds (linear 1, leader 4, radial diameter 10); throws for any other record.
    /// `board`: the arcs a radial diameter dimension references.
    public static func dimensionGeometry(_ record: PCBDimensionRecord, board: Board, path: String = "Dimensions6/Data") throws -> PCBDimension {
        let slot = record.slot
        let p = dimensionProperties(record.properties)
        func invalid() -> CommandError { .invalidArgument("Unsupported or invalid PCB dimension \(slot) (\(path))") }
        func number(_ key: String) throws -> Double {
            guard let v = p[key].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }), v.isFinite, abs(v) <= 360_000 else { throw invalid() }
            return v
        }
        func coord(_ key: String) throws -> Double {
            guard let v = previewCoordinate(p[key]), abs(Double(v)) <= 0x1p50 else { throw invalid() }
            return Double(v)
        }
        func point(_ x: String, _ y: String) throws -> PCBDimension.Point { try .init(x: coord(x), y: coord(y)) }
        let kind = p["DIMENSIONKIND"].flatMap(Int.init) ?? -1
        guard Int(record.prefix) == kind, [1, 4, 10].contains(kind), p["OBJECTID"] == "13",
              p["REFERENCES_COUNT"] == (kind == 4 ? "3" : "2"), (kind == 4 || p["TEXTFORMAT"] == "10"),
              let layer = dimensionLayer(p),
              let precision = p["TEXTPRECISION"].flatMap(Int.init), (0...8).contains(precision),
              ["Inside", "Outside"].contains(p["ARROWPOSITION"] ?? "") else { throw invalid() }
        guard ["None", ""].contains(p["STYLE"] ?? "None"),
              ["BOLD", "ITALIC", "USETTFONTS"].allSatisfy({ ["FALSE", "F"].contains(p[$0]?.uppercased() ?? "FALSE") }),
              ["TRUE", "FALSE", "T", "F"].contains(p["TEXT1MIRROR"]?.uppercased() ?? "FALSE") else { throw invalid() }
        func affix(_ key: String) throws -> String { do { return try dimensionAffix(key, p) } catch { throw invalid() } }
        let angle = try (kind == 1 ? number("ANGLE") : 0) * .pi/180, u = PCBDimension.Point(x: cos(angle), y: sin(angle))
        let base = try point("X1", "Y1"), r0 = try point("REFERENCE0POINTX", "REFERENCE0POINTY"), r1 = try point("REFERENCE1POINTX", "REFERENCE1POINTY")
        func project(_ r: PCBDimension.Point) -> PCBDimension.Point {
            let d = (r.x-base.x)*u.x + (r.y-base.y)*u.y
            return .init(x: base.x+d*u.x, y: base.y+d*u.y)
        }
        var a = kind == 1 ? project(r0) : r0
        let b = kind == 1 ? project(r1) : (kind == 10 ? base : r1)
        var distance = hypot(b.x-a.x,b.y-a.y)
        if kind == 10 {
            guard p["REFERENCE0OBJECTID"] == "1", let slot = p["REFERENCE0PRIM"].flatMap(UInt32.init),
                  let id = ArcID(board.document, slot), let arc = board.arcs[id], arc.radius > 0,
                  hypot(Double(arc.centerX)-r0.x, Double(arc.centerY)-r0.y) <= 2 else { throw invalid() }
            let reach = hypot(b.x-r0.x,b.y-r0.y)
            guard reach > Double(arc.radius) else { throw invalid() }
            a = .init(x:r0.x+(b.x-r0.x)*Double(arc.radius)/reach,y:r0.y+(b.y-r0.y)*Double(arc.radius)/reach)
            distance = 2*Double(arc.radius)
        }
        let width = try coord("LINEWIDTH"), extensionWidth = try coord("EXTENSIONLINEWIDTH"), gap = try coord("EXTENSIONPICKGAP"), offset = try coord("EXTENSIONOFFSET")
        let arrowLength = try coord("ARROWLENGTH"), arrowSize = try coord("ARROWSIZE"), arrowWidth = try coord("ARROWLINEWIDTH")
        let textHeight = try coord("TEXTHEIGHT"), textWidth = try coord("TEXTLINEWIDTH")
        guard distance > 0, width > 0, extensionWidth >= 0, gap >= 0, offset >= 0, arrowLength > 0, arrowSize > 0, arrowWidth >= 0, textHeight > 0, textWidth > 0 else { throw invalid() }
        // Altium plots the line between the arrows with ARROWLINEWIDTH, not LINEWIDTH: TI GM2 (Altium 26.1.1, ARROWLINEWIDTH=0mil,
        // LINEWIDTH=10mil) on the zero-size D25, OpenRex GM6 radial diameters (7.874 vs 10 mil) on C0.2000 (B347). Leaders keep LINEWIDTH.
        let lineWidth = kind == 4 ? width : arrowWidth
        var lines = [PCBDimension.Line(start: a, end: b, width: lineWidth)]
        if kind == 4 {
            guard p["SHAPE"] == "NONE", p["DOT"] == "FALSE" else { throw invalid() }
            let end = try point("REFERENCE2POINTX","REFERENCE2POINTY")
            lines.append(.init(start:b,end:end,width:width))
        }
        for (r, end) in (kind == 1 ? [(r0,a),(r1,b)] : []) {
            let d = hypot(end.x-r.x,end.y-r.y)
            if d > 0 {
                let dx = (end.x-r.x)/d, dy = (end.y-r.y)/d
                lines.append(.init(start: .init(x:r.x+dx*gap,y:r.y+dy*gap), end: .init(x:end.x+dx*offset,y:end.y+dy*offset), width:extensionWidth))
            }
        }
        let lineLength = hypot(b.x-a.x,b.y-a.y)
        guard lineLength > 0 else { throw invalid() }
        let direction = PCBDimension.Point(x:(b.x-a.x)/lineLength,y:(b.y-a.y)/lineLength)
        for (tip, sign) in (kind == 1 ? [(a,1.0),(b,-1.0)] : [(a,1.0)]) {
            let sign = sign * (p["ARROWPOSITION"] == "Outside" ? -1 : 1) * (kind == 10 ? -1 : 1)
            let length = kind == 4 ? arrowLength : arrowSize, halfWidth = kind == 4 ? arrowSize/2 : arrowSize/3
            for side in [-1.0,1.0] {
                lines.append(.init(start:tip,end:.init(x:tip.x+sign*direction.x*length-side*direction.y*halfWidth,y:tip.y+sign*direction.y*length+side*direction.x*halfWidth),width:arrowWidth))
            }
        }
        let divisor: Double
        switch p["TEXTDIMENSIONUNIT"] {
        case "Millimeters": divisor = 10_000/0.0254
        case "Mils": divisor = 10_000
        case "Inches": divisor = 10_000_000
        case "Centimeters": divisor = 100_000/0.0254
        default: throw invalid()
        }
        let text = try affix("TEXTPREFIX") + (kind == 4 ? "" : String(format:"%.*f",locale:Locale(identifier:"en_US_POSIX"),precision,distance/divisor)) + affix("TEXTSUFFIX")
        let textPosition = try point("TEXT1X", "TEXT1Y"), textAngle = try number("TEXT1ANGLE"), mirrored = ["TRUE", "T"].contains(p["TEXT1MIRROR"]?.uppercased() ?? "FALSE")
        let along = cos(textAngle * .pi/180)*direction.x + sin(textAngle * .pi/180)*direction.y
        let rise = (a.x-textPosition.x)*(-sin(textAngle * .pi/180)) + (a.y-textPosition.y)*cos(textAngle * .pi/180)
        if kind == 1, !mirrored, abs(abs(along)-1) < 1e-9, (0...textHeight).contains(rise) {
            // Altium breaks the line TEXTGAP + TEXTLINEWIDTH beyond the glyphs (OpenRex GM6: 16 mil at 10 + 6; B56).
            // ponytail: stroke-font extent n*H - H/3 (digit/letter last glyph); narrow '1'/'.' glyphs make it up to H/6 long each.
            let start = (textPosition.x-a.x)*direction.x + (textPosition.y-a.y)*direction.y
            let end = start + along*(Double(text.count)*textHeight - textHeight/3), margin = try coord("TEXTGAP") + textWidth
            let cut = (min(start, end) - margin, max(start, end) + margin)
            func at(_ t: Double) -> PCBDimension.Point { .init(x:a.x+direction.x*t,y:a.y+direction.y*t) }
            lines.remove(at:0)
            if cut.1 < lineLength { lines.insert(.init(start:at(max(cut.1, 0)),end:b,width:lineWidth),at:0) }
            if cut.0 > 0 { lines.insert(.init(start:a,end:at(min(cut.0, lineLength)),width:lineWidth),at:0) }
        }
        if kind == 10 {
            let textGap = try coord("TEXTGAP")
            guard textAngle == 0, textGap >= 0, !mirrored else { throw invalid() }
            // ponytail: default stroke-font advance; refine with cleared native font metrics when available.
            let endX = textPosition.x > b.x ? textPosition.x-textGap : textPosition.x+Double(text.count)*textHeight
            lines.insert(.init(start:b,end:.init(x:endX,y:b.y),width:lineWidth),at:1)
        }
        // A zero-width line (TI Mechanical 2) has no Gerber image; it is left out.
        lines.removeAll { $0.width == 0 }
        return .init(layer:layer,lines:lines,text:text,textPosition:textPosition,textHeight:textHeight,textWidth:textWidth,textAngle:textAngle,mirrored:mirrored,textGap:previewCoordinate(p["TEXTGAP"]).map(Double.init) ?? 0,slot:slot)
    }
}

private extension Range<Int> {
    func shifted(by n: Int) -> Range<Int> { lowerBound + n ..< upperBound + n }
}
