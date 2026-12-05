import Foundation
import AltiumContainer
import SwiftiumModel

extension EditableLibraryArchive {
    /// Capture preserving templates while the source archive is still open.
    public func selectionSource(item id: EditableLibraryItemID, in model: EditableLibrary, objects: [LibraryObjectID]? = nil) throws -> EditableLibraryItem {
        guard var item = model.items[id] else { throw LibraryError.unsupported("Missing library item") }
        if let copy = copySources.source(for: item) {
            let baseline = copy.archive.original.items[copy.id]!
            var sourceModel = copy.archive.original, sourceItem = item
            sourceItem.storage = baseline.storage
            try sourceModel.items.update(copy.id, to: sourceItem)
            let captured = try copy.archive.selectionSource(item: copy.id, in: sourceModel, objects: objects)
            item.copiedPrimitives = captured.copiedPrimitives; item.copiedPCBFonts = captured.copiedPCBFonts
            return item
        }
        if let sheet = item.schematic, let source = parsed.symbol(id) {
            let copyingPins = objects?.contains { object in
                if case let .node(id) = object { return sheet.nodes[id]?.record == .pin }
                return false
            } ?? true
            for stream in container.streams where copyingPins && stream.path.lowercased().hasPrefix(item.storage.lowercased() + "/pin") {
                let family = stream.path.split(separator: "/").last!.lowercased()
                guard family != "pinfrac", family != "pintextdata" else { continue }
                let fields = family == "pinwidetext" ? ["NAME", "DESIG"] : SchematicLibrary.pinSideFields[family]
                guard let fields else { throw LibraryError.unsupported("Opaque pin side data cannot be copied: \(family)") }
                let (_, entries) = try libraryPinSideEntries(libraryStream(container, stream.path))
                for entry in entries {
                    var cursor = LibraryCursor(try LibraryCompression.inflate(entry.compressed, maximumBytes: 1024 * 1024))
                    let data = try cursor.take(Int(cursor.u32())); try cursor.end()
                    guard let text = String(data: data, encoding: .utf16LittleEndian) else { throw LibraryError.unsupported("Invalid pin side text") }
                    for token in text.split(separator: "|") {
                        let pair = token.split(separator: "=", maxSplits: 1)
                        guard pair.count == 2 else { continue }
                        guard fields.contains(pair[0].uppercased()) else { throw LibraryError.unsupported("Opaque pin side field cannot be copied: \(pair[0])") }
                    }
                }
            }
            for nodeID in sheet.drawingOrder where item.copiedPrimitives[.node(nodeID)] == nil {
                guard let record = source.schematic.nodes.source(of: nodeID), !record.isGenerated else { continue }
                let bytes = source.streams[Int(record.stream)].data
                guard let node = source.schematic.nodes[nodeID] else { continue }
                item.copiedPrimitives[.node(nodeID)] = .init(value: .node(node), bytes: Data(bytes[record.range]))
            }
        } else if let board = item.board, let source = parsed.footprint(id) {
            var auxiliary: [Int:[String:Data]] = [:]
            let path = item.storage + "/Data", bytes = try libraryStream(container, path)
            var cursor = LibraryCursor(bytes); _ = try cursor.nameBlock()
            let walked = Data(bytes.dropFirst(cursor.offset)).withUnsafeBytes { CutStream.walk($0, framing: .binary, expected: nil) }
            let ranges = walked.records.map { $0.lowerBound + cursor.offset..<$0.upperBound + cursor.offset }
            for stream in container.streams where stream.path.lowercased().hasPrefix(item.storage.lowercased() + "/") {
                let relative = String(stream.path.dropFirst(item.storage.count + 1)), family = relative.lowercased().replacingOccurrences(of: "/data", with: "")
                let known = ["data", "header", "parameters", "widestrings", "primitiveguids", "uniqueidprimitiveinformation", "extendedprimitiveinformation", "custommaskshapes", "cornerradiuschamfer", "customshapes", "sharedunion"]
                guard known.contains(family) || relative.lowercased().hasSuffix("/header") else { throw LibraryError.unsupported("Unknown source dependency prevents primitive copying: \(relative)") }
                guard ["extendedprimitiveinformation", "custommaskshapes", "cornerradiuschamfer", "customshapes", "sharedunion"].contains(family) else { continue }
                let table = try LibraryPcbAuxiliary(container, path: stream.path)
                for (range, properties) in zip(table.records, table.properties) {
                    guard let index = Int(properties["PRIMITIVEINDEX"] ?? ""), ranges.indices.contains(index) else { throw LibraryError.unsupported("Copied primitive has an unresolved auxiliary owner") }
                    auxiliary[ranges[index].lowerBound, default: [:]][relative, default: Data()] += table.data[range]
                }
            }
            func raw(_ record: SourceRecord) -> Data { Data(source.source.streams[Int(record.stream)].bytes[record.range]) }
            func store(_ object: LibraryObjectID, _ record: SourceRecord?, _ value: LibraryPrimitive) {
                guard item.copiedPrimitives[object] == nil, let record, !record.isGenerated else { return }
                item.copiedPrimitives[object] = .init(value: value, bytes: raw(record), auxiliary: auxiliary[Int(record.start)] ?? [:])
            }
            for id in board.tracks.ids { if let old = source.board.tracks[id] { store(.track(id), source.board.tracks.source(of: id), .track(old)) } }
            for id in board.arcs.ids { if let old = source.board.arcs[id] { store(.arc(id), source.board.arcs.source(of: id), .arc(old)) } }
            for id in board.pads.ids { if let old = source.board.pads[id] { store(.pad(id), source.board.pads.source(of: id), .pad(old)) } }
            for id in board.vias.ids { if let old = source.board.vias[id] { store(.via(id), source.board.vias.source(of: id), .via(old)) } }
            for id in board.fills.ids { if let old = source.board.fills[id] { store(.fill(id), source.board.fills.source(of: id), .fill(old)) } }
            let fontData = try container.stream("Library/EmbeddedFonts").map { _ in try libraryStream(container, "Library/EmbeddedFonts") }
            for id in board.texts.ids {
                if let old = source.board.texts[id] { store(.text(id), source.board.texts.source(of: id), .text(old)) }
                if objects?.contains(.text(id)) ?? true, let text = board.texts[id], text.kind == 1, item.copiedPCBFonts[.text(id)] == nil, let fontData {
                    item.copiedPCBFonts[.text(id)] = try libraryCopiedFonts(fontData, names: [text.font.uppercased()])
                }
            }
            // Exact fractional region contours live in the snapshot item; a raw template carries its nongeometry fields (DF-72: its
            // text outline, which the writer carries to the pasted outline, `PcbRecordCodec.textOutlineCarried`).
            for id in board.regions.ids {
                guard let old = source.board.regions[id] else { continue }
                let contours = old.contours.map { source.board.contours[$0].map { SchematicPoint(x: $0.x.whole, y: $0.y.whole) } }
                store(.region(id), source.board.regions.source(of: id), .region(header: old.header, kind: old.kind, outline: contours.first ?? [], holes: Array(contours.dropFirst())))
            }
        }
        return item
    }
}
