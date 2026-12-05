import Foundation
import AltiumContainer
import SwiftiumModel

extension EditableLibraryArchive {
    func symbolStreams(id: EditableLibraryItemID,item: EditableLibraryItem,sheet: Schematic) throws -> [String:Data?] {
        let snapshot = parsed.symbol(id), baseline = snapshot?.schematic
        if let baseline {
            guard sheet.document == baseline.document, sheet.nodes.isVersion(of:baseline.nodes) else { throw LibraryError.unsupported("Symbol identity/font-table change") }
        }
        let supported = [1,2,4,5,6,7,8,9,10,11,12,13,14,28,30,34,41,44,45,46,47,48]
        let oldOrder = baseline?.drawingOrder ?? [], order = sheet.drawingOrder
        let positions = Dictionary(uniqueKeysWithValues:order.enumerated().map { ($0.element,$0.offset) })
        let structural = oldOrder != order
        if structural {
            let unrelated = container.streams.contains { stream in
                let lower = stream.path.lowercased(), prefix = item.storage.lowercased()+"/"
                if lower == "libadditional" || lower.hasSuffix("/redirection") { return true }
                guard lower.hasPrefix(prefix) else { return false }
                let leaf = String(lower.dropFirst(prefix.count))
                return leaf != "data" && !leaf.hasPrefix("pin")
            }
            guard !unrelated else { throw LibraryError.unsupported("Opaque Additional/alias/non-pin dependencies block structural symbol edits") }
        }
        if structural,snapshot?.problems.contains(where: { $0.message.contains("owner") || $0.message.contains("Owner") }) == true { throw LibraryError.unsupported("Unresolved original ownership blocks structural symbol edits") }
        guard let rootID = order.first, let root = sheet.nodes[rootID],let parts = Int(root.properties["PARTCOUNT"] ?? "2"),parts >= 1,let modes = Int(root.properties["DISPLAYMODECOUNT"] ?? "1"),modes >= 1 else { throw LibraryError.unsupported("Invalid symbol part/display-mode counts") }
        for nodeID in order {
            let node = sheet.nodes[nodeID]!
            guard node.part >= -1,node.part <= max(1,parts-1),node.displayMode >= 0,node.displayMode < modes else { throw LibraryError.unsupported("Symbol object part/display-mode outside declared range") }
        }
        if let baseline {
            for nodeID in oldOrder where sheet.nodes[nodeID] == nil {
                guard supported.contains(baseline.nodes[nodeID]!.recordKind) else { throw LibraryError.unsupported("Deleting an opaque symbol record is unsupported") }
            }
        }
        var output = Data(), binaryPins: [SchematicNodeID] = [], oldBinaryPins: [SchematicNodeID] = []
        if let baseline,let snapshot {
            for nodeID in oldOrder {
                let source = baseline.nodes.source(of:nodeID)!, stream = snapshot.streams[Int(source.stream)]
                if stream.data[source.range.lowerBound+3] == 1 { oldBinaryPins.append(nodeID) }
            }
        }
        var pinEdits: [SchematicNodeID:[String:String?]] = [:]
        for nodeID in order {
            var node = sheet.nodes[nodeID]!, old = baseline?.nodes[nodeID]
            if nodeID == order.first {
                guard node.recordKind == 1, case let .component(part,mode,_) = node.content else { throw LibraryError.unsupported("Symbol lacks component root") }
                if item.name != original.items[id]?.name { node.content = .component(currentPart:part,displayMode:mode,reference:item.name) }
                if item.description != original.items[id]?.description { node.properties["COMPONENTDESCRIPTION"] = item.description }
            }
            if old != node, let record = node.record,
               [.implementationList, .implementation, .mapDefinerList, .mapDefiner, .implementationParameters].contains(record) {
                guard node.content == .container,
                      let owner = node.parent.flatMap({ sheet.nodes[$0]?.record }),
                      Schematic.owners(of: record).contains(owner) else {
                    throw LibraryError.unsupported("Invalid symbol implementation ownership/content")
                }
                if record == .implementation {
                    var metadataOnly = false
                    if let old,old.properties["MODELTYPE"]?.uppercased() == "PCBLIB" {
                        var kept = node
                        for key in ["DESCRIPTION","ISCURRENT"] { kept.properties[key] = old.properties[key] }
                        metadataOnly = kept == old
                    }
                    guard node.properties["MODELTYPE"]?.uppercased() == "PCBLIB",
                          !(node.properties["MODELNAME"] ?? "").isEmpty,
                          metadataOnly || node.properties["DATAFILECOUNT"] == "1" && node.properties["MODELDATAFILEKIND0"]?.uppercased() == "PCBLIB" && !(node.properties["MODELDATAFILEENTITY0"] ?? "").isEmpty else {
                        throw LibraryError.unsupported("New or retargeted symbol implementations require one PCB footprint association")
                    }
                }
            }
            let source = baseline?.nodes.source(of:nodeID)
            var raw: Data?, flag: UInt8 = 0
            if let source,let snapshot {
                let stream = snapshot.streams[Int(source.stream)]
                raw = Data(stream.data[source.range]); flag = raw![3]
            }
            if raw == nil, let template = item.copiedPrimitives[.node(nodeID)], case let .node(before) = template.value {
                raw = template.bytes; flag = template.bytes[3]; old = before
            }
            if flag == 1 || (node.recordKind == 2 && raw == nil) { binaryPins.append(nodeID) }
            if !supported.contains(node.recordKind) || node.record == .image && old == node {
                guard let old,let raw else { throw LibraryError.unsupported("This symbol record is opaque") }
                var kept = node, edits: [String:String?] = [:]
                kept.font = old.font
                if node.record == .image {
                    kept.properties["FILENAME"] = old.properties["FILENAME"]
                    if node.properties["FILENAME"] != old.properties["FILENAME"] { edits["FILENAME"] = node.properties["FILENAME"] }
                }
                for key in Set(node.properties.keys).union(old.properties.keys) where key == "FONTID" || key.hasSuffix("_CUSTOMFONTID") {
                    kept.properties[key] = old.properties[key]
                    if node.properties[key] != old.properties[key] { edits[key] = node.properties[key] }
                }
                if node.font != old.font { edits["FONTID"] = String(node.font) }
                guard kept == old else { throw LibraryError.unsupported("This symbol record is opaque") }
                if !structural && edits.isEmpty || flag == 1 && edits.isEmpty { output += raw; continue }
                guard flag == 0 else { throw LibraryError.unsupported("Opaque binary symbol ownership cannot be remapped") }
                let owner = node.parent.flatMap { positions[$0] }.map(String.init) ?? "-1"
                if let stored = node.properties["OWNERINDEX"],stored != owner { edits["OWNERINDEX"] = owner }
                if let index = node.properties["INDEXINSHEET"],index != "-1",index != String(positions[nodeID]! - 1) { edits["INDEXINSHEET"] = .some(libraryIndexInSheet(positions[nodeID]!)) }
                output += edits.isEmpty ? raw : try libraryEditedBlock(raw,edits)
                continue
            }
            if let old,old == node,!structural,let raw { output += raw; continue }
            if old != node,node.record.map({ [SchematicRecord.pin,.label,.bezier,.polyline,.polygon,.ellipse,.pie,.roundRectangle,.ellipticalArc,.arc,.line,.rectangle,.textFrame,.designator,.parameter].contains($0) }) == true {
                guard (0...3).contains(node.orientation),node.font >= 1,node.lineWidth >= 0 else { throw LibraryError.unsupported("Invalid symbol orientation/font/stroke") }
                switch node.content {
                case let .pin(length,_,_,_): guard length >= 0 else { throw LibraryError.unsupported("Negative pin length") }
                case let .ellipse(x,y),let .arc(x,y,_,_): guard x > 0,y > 0 else { throw LibraryError.unsupported("Nonpositive symbol radius") }
                default: break
                }
            }
            if raw == nil, [44,45,46,47,48].contains(node.recordKind) {
                // Native SchLib containers have no drawing fields; 44 implicitly belongs to the root.
                let keys: [String]
                switch node.record {
                case .implementationList: keys = ["RECORD"]
                case .implementation:
                    keys = ["RECORD", "OwnerIndex", "IndexInSheet", "Description", "ModelName", "ModelType", "DatafileCount", "ModelDatafile0", "ModelDatafileEntity0", "ModelDatafileKind0", "IsCurrent", "UniqueID"]
                case .mapDefiner:
                    guard let count = Int(node.properties["DESIMPCOUNT"] ?? ""),count > 0,count <= 10000,!(node.properties["DESINTF"] ?? "").isEmpty else { throw LibraryError.unsupported("Invalid pin mapping") }
                    keys = ["RECORD", "OwnerIndex", "DesIntf", "DesImpCount"] + (0..<count).map { "DesImp\($0)" } + (node.properties["ISTRIVIAL"] == nil ? [] : ["IsTrivial"])
                default: keys = ["RECORD", "OwnerIndex"]
                }
                var values = node.properties
                values["RECORD"] = String(node.recordKind)
                values["OWNERINDEX"] = node.parent.flatMap { positions[$0] }.map(String.init)
                if node.record == .implementation { values["INDEXINSHEET"] = "-1" }
                let allowed = Set(keys.map { $0.uppercased() })
                guard Set(node.properties.keys).subtracting(["OWNERINDEX", "INDEXINSHEET"]).isSubset(of: allowed) else {
                    throw LibraryError.unsupported("New symbol implementation contains unsupported fields")
                }
                var payload = Data([0])
                for key in keys { if let value = values[key.uppercased()] { payload = try libraryPropertyEdits(payload,[key:value]) } }
                output += try libraryBlock(payload)
                continue
            }
            var props = try symbolProperties(node), previous = try old.map(symbolProperties) ?? [:]
            // Save indices count every record, including binary pins. Pins themselves implicitly belong to the root.
            if flag == 0 || node.recordKind != 2 {
                props["OWNERINDEX"] = node.parent.flatMap { positions[$0] }.map(String.init) ?? "-1"
                if structural || raw == nil {
                    if [.component,.designator,.implementation].contains(node.record) || node.properties["INDEXINSHEET"] == "-1" { props["INDEXINSHEET"] = "-1" }
                    else if [.implementationList,.mapDefinerList,.mapDefiner,.implementationParameters].contains(node.record) { props["INDEXINSHEET"] = nil }
                    else if node.record != nil || node.properties["INDEXINSHEET"] != nil { props["INDEXINSHEET"] = libraryIndexInSheet(positions[nodeID]!) }
                }
                if let old { previous["OWNERINDEX"] = old.parent.flatMap { oldOrder.firstIndex(of:$0) }.map(String.init) ?? "-1" }
            }
            let edits = libraryDiff(previous,props)
            if node.recordKind == 2, flag == 1 || raw == nil {
                guard node.parent == order.first else { throw LibraryError.unsupported("Binary pin must belong to the component root") }
                let sideKeys = Set(SchematicLibrary.pinSideFields.values.flatMap { $0 })
                output += try encodeLibraryPin(node,original:raw,edits:edits.filter { !sideKeys.contains($0.key) })
                pinEdits[nodeID] = edits
            } else if let raw {
                guard flag == 0 else { throw LibraryError.unsupported("Unsupported symbol record flag") }
                output += edits.isEmpty ? raw : try libraryEditedBlock(raw,edits)
            } else {
                guard supported.contains(node.recordKind) else { throw LibraryError.unsupported("New symbol record kind") }
                if node.record == .parameter, let parent = node.parent, sheet.nodes[parent]?.record == .pin {
                    output += try libraryPinParameterBlock(props)
                } else { output += try node.record == .image ? schematicImageRecord(props, keeping: node.properties) : (5...14).contains(node.recordKind) ? schematicGraphicsRecord(props, keeping: node.properties) : libraryPropertiesBlock(props) }
            }
        }
        var result: [String:Data?] = [item.storage+"/Data":output]
        let oldIndex = Dictionary(uniqueKeysWithValues:oldBinaryPins.enumerated().map { ($0.element,$0.offset) })
        let newIndex = Dictionary(uniqueKeysWithValues:binaryPins.enumerated().map { ($0.element,$0.offset) })
        let pinStructure = oldBinaryPins != binaryPins
        // Custom pin text keeps its stored position, so a pin is not rotated under a custom position nor moved under one
        // relative to the component. Checked on the resulting settings (the reader decodes PinTextData into the pin's keys;
        // a stored entry it could not decode leaves none, and its pin is not transformed).
        let stored: Set<Int>
        if let stream = container.stream(item.storage+"/PinTextData") {
            stored = Set(try libraryPinSideEntries(Data(container.bytes(of:stream))).1.map(\.index))
        } else { stored = [] }
        for (pinID,changed) in pinEdits {
            guard let before = baseline?.nodes[pinID],let after = sheet.nodes[pinID],case let .pin(_,a,_,_) = before.content,case let .pin(_,b,_,_) = after.content else { continue }
            let moved = before.location != after.location, rotated = a & 3 != b & 3
            let textEdited = SchematicLibrary.pinSideFields["pintextdata"]!.contains { changed.keys.contains($0) }
            guard moved || rotated || changed.keys.contains("PINLENGTH") || textEdited else { continue }
            if let index = oldIndex[pinID],stored.contains(index),before.properties["PINNAME_POSITIONCONGLOMERATE"] == nil { throw LibraryError.unsupported("Unknown custom pin text flags block this pin edit") }
            for field in ["NAME","DESIGNATOR"] {
                let flags = Int(after.properties["PIN\(field)_POSITIONCONGLOMERATE"] ?? "0") ?? 0
                guard flags & 1 == 0 || (!rotated && (!moved || flags & 2 == 0)) else { throw LibraryError.unsupported("Custom pin text needs a position/rotation-aware encoder") }
            }
        }
        let stringKeys = ["NAME","DESIGNATOR","DESCRIPTION","SWAPIDGROUP","SWAPIDPART","DEFAULTVALUE"]
        var wideKeys: [SchematicNodeID:Set<String>] = [:]
        if pinEdits.values.contains(where: { edits in stringKeys.contains { edits.keys.contains($0) } }),let stream = container.stream(item.storage+"/PinWideText") {
            let (_,entries) = try libraryPinSideEntries(Data(container.bytes(of:stream)))
            var remaining = 16*1024*1024
            for entry in entries {
                guard oldBinaryPins.indices.contains(entry.index) else { throw LibraryError.unsupported("Wide pin text has an unresolved pin index") }
                let pinID = oldBinaryPins[entry.index]
                guard stringKeys.contains(where: { pinEdits[pinID]?.keys.contains($0) == true }) else { continue }
                guard remaining > 0 else { throw LibraryError.inflatedSizeLimit }
                let inflated = try LibraryCompression.inflate(entry.compressed,maximumBytes:min(1024*1024,remaining)); remaining -= inflated.count
                var cursor = LibraryCursor(inflated); let bytes = try cursor.take(Int(cursor.u32())); try cursor.end()
                guard let text = String(data:bytes,encoding:.utf16LittleEndian) else { throw LibraryError.unsupported("Invalid pin wide-text properties") }
                wideKeys[pinID,default:[]].formUnion(text.split(separator:"|").compactMap { $0.split(separator:"=",maxSplits:1).first.map { $0.uppercased() } })
            }
        }
        var sideEdits: [String:[Int:Data]] = [:]
        for nodeID in binaryPins {
            let node = sheet.nodes[nodeID]!, edits = pinEdits[nodeID] ?? [:]
            let coordinateKeys = ["LOCATION.X","LOCATION.Y","PINLENGTH"]
            if oldIndex[nodeID] == nil || coordinateKeys.contains(where: { edits.keys.contains($0) || edits.keys.contains($0+"_FRAC") }) {
                guard case let .pin(length,_,_,_) = node.content else { throw LibraryError.unsupported("Pin content mismatch") }
                var fractions: [Int32] = []
                for (key,value) in zip(coordinateKeys,[node.location.x,node.location.y,length]) {
                    let edited = oldIndex[nodeID] == nil || edits.keys.contains(key) || edits.keys.contains(key+"_FRAC")
                    let remainder: Int64
                    if edited { remainder = value%100000 }
                    else {
                        guard let whole = baseline?.nodes[nodeID]?.properties[key].flatMap(Int64.init) else { throw LibraryError.unsupported("Missing binary pin coordinate representation") }
                        remainder = value-whole*100000
                    }
                    guard let stored = Int32(exactly:remainder) else { throw LibraryError.unsupported("Pin fraction exceeds its stored range") }
                    fractions.append(stored)
                }
                if fractions.contains(where: { $0 != 0 }) || container.stream(item.storage+"/PinFrac") != nil {
                    sideEdits["pinfrac",default:[:]][newIndex[nodeID]!] = fractions.reduce(Data()) { $0+libraryLE($1) }
                }
            }
            let p = try symbolProperties(node), existing = wideKeys[nodeID] ?? []
            var replacements: [String:String] = [:]
            for key in stringKeys where edits.keys.contains(key) || oldIndex[nodeID] == nil {
                let value = p[key] ?? "", encoded = value.data(using:.windowsCP1252)
                let needsWide = encoded == nil || encoded!.count > 255
                let alias = key == "DESIGNATOR" ? "DESIG" : key
                if key == "NAME" || key == "DESIGNATOR" {
                    if needsWide || existing.contains(alias) { replacements[alias] = value }
                } else {
                    let aliases: [String:Set<String>] = ["DESCRIPTION":["DESC","DESCRIPTION"],"SWAPIDGROUP":["SWAPID","SWAPIDGROUP"],"SWAPIDPART":["SWAPIDPART"],"DEFAULTVALUE":["DEFVALUE","DEFAULTVALUE"]]
                    guard !needsWide,existing.isDisjoint(with:aliases[key] ?? []) else { throw LibraryError.unsupported("Unsupported pin wide-text alias for \(key)") }
                }
            }
            if !replacements.isEmpty {
                let text = replacements.keys.sorted().map { "|\($0)=\(replacements[$0]!)" }.joined()
                guard !text.contains("\0"),replacements.values.allSatisfy({ !$0.contains("|") }) else { throw LibraryError.unsupported("Pin text contains a delimiter") }
                let bytes = text.data(using:.utf16LittleEndian)!
                sideEdits["pinwidetext",default:[:]][newIndex[nodeID]!] = libraryLE(UInt32(bytes.count))+bytes
            }
            // Editor-ux F6: symbol line width, package length, propagation delay and custom name/designator text, re-encoded
            // whole for a pin that changed them (or a new pin that has them).
            for (leaf,keys) in SchematicLibrary.pinSideFields where oldIndex[nodeID] == nil ? keys.contains(where: { p[$0] != nil }) : keys.contains(where: { edits.keys.contains($0) }) {
                sideEdits[leaf,default:[:]][newIndex[nodeID]!] = leaf == "pintextdata" ? try SchematicLibrary.pinTextPayload(p) : try SchematicLibrary.pinUnicodePayload(keys,p)
            }
        }
        let sourceStreams = container.streams.filter { $0.path.lowercased().hasPrefix(item.storage.lowercased()+"/pin") }
        let known = ["pinfrac","pinwidetext","pinsymbollinewidth","pinpackagelength","pintextdata","pinfunctiondata","pindesc","pinmiscdata","pinpropagationdelay"]
        for stream in sourceStreams {
            let leaf = stream.path.split(separator:"/").last!.lowercased(), edits = sideEdits.removeValue(forKey:leaf) ?? [:]
            if !pinStructure,edits.isEmpty { continue }
            guard known.contains(leaf) else { throw LibraryError.unsupported("Unknown pin side-stream dependency: \(stream.path)") }
            let source = try libraryStream(container,stream.path), (header,entries) = try libraryPinSideEntries(source)
            var body = Data(), retained: Set<Int> = [], count = 0
            for entry in entries {
                guard oldBinaryPins.indices.contains(entry.index) else { throw LibraryError.unsupported("Pin side-stream has an unresolved pin index") }
                guard let index = newIndex[oldBinaryPins[entry.index]] else { continue }
                guard retained.insert(index).inserted else { throw LibraryError.unsupported("Duplicate pin side-stream index") }
                let compressed: Data
                if let replacement = edits[index] {
                    if leaf != "pinfrac",leaf != "pintextdata" {
                        // Rewrite only the values that changed, in place and with the stored key spelling, so unknown UTF-16
                        // properties, the token order and untouched duplicate tokens are kept; a changed key the entry lacks is appended.
                        let changed = Set((pinEdits[binaryPins[index]] ?? [:]).keys.map { $0 == "DESIGNATOR" ? "DESIG" : $0 })
                        let original = try LibraryCompression.inflate(entry.compressed,maximumBytes:1024*1024)
                        var cursor = LibraryCursor(original); let bytes = try cursor.take(Int(cursor.u32())); try cursor.end()
                        guard let text = String(data:bytes,encoding:.utf16LittleEndian) else { throw LibraryError.unsupported("Invalid pin wide-text properties") }
                        var targetCursor = LibraryCursor(replacement); let targetBytes = try targetCursor.take(Int(targetCursor.u32()))
                        var values: [String:String] = [:], order: [String] = []
                        for token in String(data:targetBytes,encoding:.utf16LittleEndian)!.split(separator:"|") {
                            let pair = token.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false), key = pair[0].uppercased()
                            guard changed.contains(key) else { continue }
                            values[key] = pair.count == 2 ? String(pair[1]) : ""; order.append(key)
                        }
                        var seen: Set<String> = []
                        let tokens = text.split(separator:"|",omittingEmptySubsequences:false).map { token -> String in
                            let pair = token.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
                            guard pair.count == 2,let value = values[pair[0].uppercased()] else { return String(token) }
                            seen.insert(pair[0].uppercased()); return pair[1] == value ? String(token) : String(pair[0])+"="+value
                        }
                        let encoded = (tokens+order.filter { !seen.contains($0) }.map { $0+"="+values[$0]! }).joined(separator:"|").data(using:.utf16LittleEndian)!
                        compressed = try libraryDeflate(libraryLE(UInt32(encoded.count))+encoded)
                    } else { compressed = try libraryDeflate(replacement) }
                } else { compressed = entry.compressed }
                body += index == entry.index && edits[index] == nil ? entry.raw : try libraryPinSideBlock(index:index,compressed:compressed)
                count += 1
            }
            for index in edits.keys.sorted() where !retained.contains(index) { body += try libraryPinSideBlock(index:index,compressed:libraryDeflate(edits[index]!)); count += 1 }
            result[stream.path] = try libraryEditedBlock(header,["WEIGHT":String(count)]) + body
        }
        for (leaf,edits) in sideEdits where !edits.isEmpty {
            let name = SchematicLibrary.pinSideNames[leaf]!
            var data = try libraryPropertiesBlock(["HEADER":name,"WEIGHT":String(edits.count)])
            for index in edits.keys.sorted() { data += try libraryPinSideBlock(index:index,compressed:libraryDeflate(edits[index]!)) }
            result[item.storage+"/"+name] = data
        }
        return result
    }
}

/// IndexInSheet counts content records from 0 after the component root and is omitted at 0.
func libraryIndexInSheet(_ position: Int) -> String? { position == 1 ? nil : String(position - 1) }

/// Native pin parameters omit default drawing fields and keep identity, text and name in record order.
private func libraryPinParameterBlock(_ properties: [String:String]) throws -> Data {
    var values = properties
    let defaults = ["OWNERPARTDISPLAYMODE":"0", "LOCATION.X":"0", "LOCATION.X_FRAC":"0", "LOCATION.Y":"0", "LOCATION.Y_FRAC":"0",
                    "AREACOLOR":"0", "LINEWIDTH":"1", "LINESTYLE":"0", "ORIENTATION":"0", "JUSTIFICATION":"0",
                    "ISHIDDEN":"F", "ISSOLID":"F", "TRANSPARENT":"F", "ISMIRRORED":"F"]
    for (key, value) in defaults where values[key] == value { values[key] = nil }
    values["INDEXINSHEET"] = nil
    let nativeOrder = ["RECORD", "OWNERINDEX", "OWNERPARTID", "OWNERPARTDISPLAYMODE", "LOCATION.X", "LOCATION.X_FRAC", "LOCATION.Y", "LOCATION.Y_FRAC",
                       "COLOR", "AREACOLOR", "LINEWIDTH", "LINESTYLE", "ORIENTATION", "JUSTIFICATION", "FONTID", "ISHIDDEN", "ISSOLID", "TRANSPARENT", "ISMIRRORED", "TEXT", "NAME", "UNIQUEID"]
    let order = nativeOrder + values.keys.filter { !nativeOrder.contains($0) }.sorted()
    var payload = Data()
    for key in order {
        guard let value = values[key] else { continue }
        payload += try libraryPropertyEdits(Data([0]), [key: value]).dropLast()
    }
    payload.append(0)
    return try libraryBlock(payload)
}
private func encodeLibraryPin(_ node: SchematicNode,original: Data?,edits: [String:String?]) throws -> Data {
    let side = Set(SchematicLibrary.pinSideFields.values.joined())
    let edits = edits.filter { !side.contains($0.key) }
    if edits.isEmpty, let original { return original }
    let p = try symbolProperties(node)
    let keys = Set(["RECORD","OWNERPARTID","OWNERPARTDISPLAYMODE","SYMBOL_INNEREDGE","SYMBOL_OUTEREDGE","SYMBOL_INSIDE","SYMBOL_OUTSIDE","DESCRIPTION","FORMALTYPE","ELECTRICAL","PINCONGLOMERATE","PINLENGTH","PINLENGTH_FRAC","LOCATION.X","LOCATION.X_FRAC","LOCATION.Y","LOCATION.Y_FRAC","COLOR","NAME","DESIGNATOR","SWAPIDGROUP","SWAPIDPART","DEFAULTVALUE"])
    guard original == nil || edits.keys.allSatisfy({ keys.contains($0) }) else { throw LibraryError.unsupported("Binary pin field lacks an encoder") }
    var fields: [String:Data] = [:], reserved: UInt8 = 0, trailing = Data()
    let stringKeys = ["NAME","DESIGNATOR","SWAPIDGROUP","SWAPIDPART","DEFAULTVALUE"]
    if let original {
        var c = LibraryCursor(Data(original.dropFirst(4)))
        guard try c.u32() == 2 else { throw LibraryError.unsupported("Binary pin kind") }; reserved = try c.u8()
        for (key,size) in [("OWNERPARTID",2),("OWNERPARTDISPLAYMODE",1),("SYMBOL_INNEREDGE",1),("SYMBOL_OUTEREDGE",1),("SYMBOL_INSIDE",1),("SYMBOL_OUTSIDE",1)] { fields[key] = try c.take(size) }
        let descriptionStart = c.offset; _ = try c.pstring(); fields["DESCRIPTION"] = Data(c.data[descriptionStart..<c.offset])
        for (key,size) in [("FORMALTYPE",1),("ELECTRICAL",1),("PINCONGLOMERATE",1),("PINLENGTH",2),("LOCATION.X",2),("LOCATION.Y",2),("COLOR",4)] { fields[key] = try c.take(size) }
        for key in stringKeys where c.offset < c.data.count { let start = c.offset; _ = try c.pstring(); fields[key] = Data(c.data[start..<c.offset]) }
        trailing = try c.take(c.data.count-c.offset)
    }
    func integer<T: FixedWidthInteger>(_ key: String,_ type: T.Type,default fallback: Int = 0) throws -> Data {
        // A whole word and its PinFrac value are one representation of the exact coordinate.
        if !edits.keys.contains(key),!edits.keys.contains(key+"_FRAC"),let raw = fields[key] { return raw }
        guard let value = Int(p[key] ?? String(fallback)),let typed = T(exactly:value) else { throw LibraryError.unsupported("Pin \(key) exceeds its stored range") }; return libraryLE(typed)
    }
    func text(_ key: String) throws -> Data {
        if !edits.keys.contains(key),let raw = fields[key] { return raw }
        let text = p[key] ?? ""
        // `SWAPIDPART` is `{part}|&|{sequence}` with real pipes; a length-prefixed string needs no escape.
        guard key == "SWAPIDPART" || !text.contains("|"),!text.contains("\0") else { throw LibraryError.unsupported("Pin text contains a delimiter") }
        let bytes: Data
        if let encoded = text.data(using:.windowsCP1252),encoded.count <= 255 { bytes = encoded }
        else if key == "NAME" || key == "DESIGNATOR" { bytes = Data(text.prefix(255).map { $0.asciiValue ?? 63 }) }
        else { throw LibraryError.unsupported("Pin string needs an unsupported wide-text alias") }
        return Data([UInt8(bytes.count)])+bytes
    }
    var body = libraryLE(UInt32(2))+Data([reserved])
    body += try integer("OWNERPARTID",Int16.self); body += try integer("OWNERPARTDISPLAYMODE",UInt8.self)
    for key in ["SYMBOL_INNEREDGE","SYMBOL_OUTEREDGE","SYMBOL_INSIDE","SYMBOL_OUTSIDE"] { body += try integer(key,UInt8.self) }
    body += try text("DESCRIPTION")
    for key in ["FORMALTYPE","ELECTRICAL","PINCONGLOMERATE"] { body += try integer(key,UInt8.self,default:key == "FORMALTYPE" ? 1 : 0) }
    for key in ["PINLENGTH","LOCATION.X","LOCATION.Y"] { body += try integer(key,Int16.self) }
    body += try integer("COLOR",UInt32.self)
    let lastString = original == nil ? stringKeys.count : (stringKeys.lastIndex { fields[$0] != nil || edits.keys.contains($0) }.map { $0+1 } ?? 0)
    for key in stringKeys.prefix(lastString) { body += try text(key) }
    return try libraryBlock(body+trailing,flag:1)
}
