import Foundation
import AltiumContainer
import SwiftiumModel

extension EditableLibraryArchive {
    func copyImageAssets(_ original: EditableLibraryItem, assets cached: [String:Data]) throws -> EditableLibraryItem {
        guard var sheet = original.schematic else { return original }
        if let storage = container.stream("Storage") { SchematicEmbeddedImages.load(Data(container.bytes(of:storage)),into:&sheet) }
        sheet.imageAssets.merge(cached) { _, owned in owned }
        var names: [String:String] = [:], assets: [String:Data] = [:]
        for id in sheet.drawingOrder {
            guard var node = sheet.nodes[id],node.record == .image else { continue }
            guard let name = node.properties["FILENAME"],let bytes = sheet.imageAssets[name] else { throw LibraryError.unsupported("Copied symbol's image payload is unavailable") }
            if !["T","TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? "") {
                assets[name] = bytes; sheet.imageProblems[name] = nil; continue
            }
            let destination = names[name] ?? "SwiftiumCopy_"+UUID().uuidString+".bmp"
            names[name] = destination; assets[destination] = bytes
            node.properties["FILENAME"] = destination; try sheet.nodes.update(id,to:node)
        }
        sheet.imageAssets = assets; sheet.copiedImageBlocks = [:]
        var item = original; item.schematic = sheet; return item
    }

    func appendCopiedImages(_ model: EditableLibrary,changes: inout [String:Data?]) throws {
        guard model.kind == .schematic else { return }
        var assets: [String:Data] = [:]
        for id in model.order {
            for (name,bytes) in model.items[id]!.schematic?.embeddedImages ?? [:] {
                guard assets[name] == nil || assets[name] == bytes else { throw LibraryError.unsupported("Conflicting copied image name") }
                assets[name] = bytes
            }
        }
        assets = assets.filter { name, bytes in !original.order.contains { originalItem($0)?.schematic?.embeddedImages[name] == bytes } }
        guard !assets.isEmpty else { return }
        var blocks: [Data] = [], header: Data?
        if let storage = container.stream("Storage") {
            let data = Data(container.bytes(of:storage)); var cursor = LibraryCursor(data)
            header = Data(data[try cursor.propblock().range])
            while cursor.offset < data.count {
                let block = try cursor.propblock(); var entry = LibraryCursor(block.payload)
                guard block.flag == 1,try entry.u8() == 0xD0 else { throw LibraryError.unsupported("Invalid destination image storage") }
                let name = try entry.pstring()
                if !assets.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { blocks.append(Data(data[block.range])) }
            }
        }
        for name in assets.keys.sorted() { blocks.append(try schematicImageBlock(name:name,bytes:assets[name]!)) }
        var output = try header.map { try libraryEditedBlock($0,["WEIGHT":String(blocks.count)]) } ?? libraryCreationProperties([("HEADER","Icon storage"),("Weight",String(blocks.count))])
        for block in blocks { output += block }
        changes["Storage"] = output
    }

    func copiedItemSummaryLine(_ item: EditableLibraryItem) throws -> String? {
        guard let copy = copySources.source(for:item),let index = copy.archive.original.order.firstIndex(of:copy.id),copy.archive.container.stream("Library/ComponentParamsTOC/Data") != nil else { return nil }
        let data = try libraryStream(copy.archive.container,"Library/ComponentParamsTOC/Data")
        var cursor = LibraryCursor(data); let block = try cursor.propblock(); try cursor.end()
        guard block.flag == 0,let text = String(data:block.payload,encoding:.windowsCP1252) else { throw LibraryError.unsupported("Copied component summary encoding") }
        let lines = text.trimmingCharacters(in:CharacterSet(charactersIn:"\0")).components(separatedBy:"\r\n").filter { !$0.isEmpty }
        guard lines.indices.contains(index) else { throw LibraryError.unsupported("Copied component summary count") }
        return lines[index]
    }
}
