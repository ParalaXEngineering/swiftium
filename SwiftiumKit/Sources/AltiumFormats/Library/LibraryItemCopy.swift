import Foundation
import Synchronization
import AltiumContainer
import SwiftiumModel

/// An immutable snapshot: subsequent source edits and closure cannot alter a copied item.
public struct LibraryItemCopy: Sendable {
    let archive: EditableLibraryArchive
    let id: EditableLibraryItemID
    let imageAssets: [String:Data]
    public var kind: EditableLibrary.Kind { archive.original.kind }
    public var name: String { archive.original.items[id]!.name }
    public func freshCopy() async throws -> LibraryItemCopy {
        let fresh = try await archive.copyItem(id,in:archive.original)
        return LibraryItemCopy(archive:fresh.archive,id:fresh.id,imageAssets:imageAssets)
    }
}

// ponytail: copy baselines stay until the destination closes; reclaim when large-library copy workloads require a bounded cache.
final class LibraryItemCopySources: Sendable {
    private let sources = Mutex<[DocumentID:LibraryItemCopy]>([:])
    func register(_ copy: LibraryItemCopy) {
        let item = copy.archive.original.items[copy.id]!
        sources.withLock { $0[item.schematic?.document ?? item.board!.document] = copy }
    }
    func source(for item: EditableLibraryItem) -> LibraryItemCopy? {
        guard let document = item.schematic?.document ?? item.board?.document else { return nil }
        return sources.withLock { $0[document] }
    }
}

extension EditableLibraryArchive {
    public func copyItem(_ id: EditableLibraryItemID,in model: EditableLibrary) async throws -> LibraryItemCopy {
        guard let item = model.items[id],item.issue == nil else { throw LibraryError.unsupported("Cannot copy an unresolved item") }
        let index = model.order.firstIndex(of:id)!
        let bytes = try preservingData(model), file = try CompoundFile(data:bytes)
        var changes: [String:Data?] = [:]
        var usedUIDs = Set(model.order.flatMap { id in model.items[id]!.schematic.map { sheet in sheet.nodes.ids.map { sheet.nodes[$0]!.uniqueID } } ?? [] })
        func newUID() -> String {
            let value = SchematicNode.newUniqueID(avoiding:usedUIDs); usedUIDs.insert(value); return value
        }
        let storage = try savedStorages(model)[id]!
        for stream in file.streams where stream.path.hasPrefix(storage+"/") {
            let leaf = String(stream.path.dropFirst(storage.count+1)).lowercased()
            let data = Data(file.bytes(of:stream))
            if model.kind == .schematic && leaf == "data" {
                var cursor = LibraryCursor(data), out = Data()
                while cursor.offset < data.count {
                    let block = try cursor.propblock(), raw = Data(data[block.range])
                    if block.flag == 0 {
                        let properties = SchematicDocument.properties(block.payload)
                        out += properties["UNIQUEID"] == nil ? raw : try libraryEditedBlock(raw,["UNIQUEID":newUID()])
                    } else { out += raw }
                }
                changes[stream.path] = out
            } else if model.kind == .pcb && leaf == "primitiveguids/data" {
                guard data.count%24 == 0 else { throw LibraryError.unsupported("Primitive GUID framing") }
                var out = data
                for at in stride(from:0,to:data.count,by:24) {
                    var uuid = UUID().uuid
                    let network = withUnsafeBytes(of:&uuid) { Array($0) }
                    out.replaceSubrange(at+8..<at+24,with:[3,2,1,0,5,4,7,6,8,9,10,11,12,13,14,15].map { network[$0] })
                }
                changes[stream.path] = out
            } else if model.kind == .pcb && (leaf == "uniqueidprimitiveinformation" || leaf == "uniqueidprimitiveinformation/data") {
                let table = try LibraryPcbAuxiliary(file,path:stream.path)
                var out = table.headerPath == nil ? libraryLE(UInt32(table.records.count)) : Data()
                for (range,properties) in zip(table.records,table.properties) {
                    let raw = Data(data[range])
                    out += properties["UNIQUEID"] == nil ? raw : try libraryEditedBlock(raw,["UNIQUEID":newUID()])
                }
                changes[stream.path] = out
            }
        }
        // The copy is retained as the destination's baseline: drop the other items' streams so it holds one item, not the library.
        let storages = try savedStorages(model)
        // Names can share one storage: never drop the selected item's own.
        var others = storages.values.filter { $0 != storages[id]! }.map { $0+"/" }
        // Models stay when a body decodes or any own stream still contains a source model ID (a body footprintSTEPBodies cannot decode keeps its raw record).
        let own = storages[id]!+"/"
        // Unparseable model metadata is never read as "no models": keep the storage so nothing is lost.
        let models = try? EmbeddedPCBModels(container:file,storage:"Library/Models")
        let modelIDs = (models?.models ?? []).map(\.id)
        let bodyIDs = footprintModelIDs(parsed.footprint(id))
        // The parsed footprints describe only the archive's original items: an item pasted since load has no entry, so keep the models.
        let refsModel = models == nil || (model.kind == .pcb && parsed.footprint(id) == nil) || !item.stepBodies.isEmpty || modelIDs.contains(where:bodyIDs.contains) || file.streams.contains {
            $0.path.hasPrefix(own) && !libraryModelIDs(modelIDs,mentionedIn:Data(file.bytes(of:$0))).isEmpty
        }
        if !refsModel { others.append("Library/Models/") }
        for stream in file.streams where others.contains(where: stream.path.hasPrefix) { changes[stream.path] = .some(nil) }
        let fresh = try await EditableLibraryArchive(data:file.rebuilt(changing:changes),kind:model.kind)
        return LibraryItemCopy(archive:fresh,id:fresh.original.order[index],imageAssets:item.schematic?.imageAssets ?? [:])
    }

    public func copiedItem(_ copy: LibraryItemCopy,in model: EditableLibrary,named requestedName: String? = nil,description: String? = nil) throws -> EditableLibraryItem {
        guard copy.kind == model.kind else { throw LibraryError.unsupported("Copy requires libraries of the same kind") }
        let names = Set(model.order.map { model.items[$0]!.name.uppercased() })
        let base = requestedName ?? copy.name
        var name = base, suffix = 1
        while names.contains(name.uppercased()) { name = base+" Copy"+(suffix == 1 ? "" : " \(suffix)"); suffix += 1 }
        let shell = try newItem(named:name,in:model)
        var item = try copy.archive.copyImageAssets(copy.archive.copySTEPAssets(copy.archive.original.items[copy.id]!),assets:copy.imageAssets)
        item.name = name; item.storage = shell.storage
        if let description { item.description = description }
        if let settings = shell.board,var board = item.board {
            libraryCopyBoardSettings(from:settings,to:&board); item.board = board
        }
        if var sheet = item.schematic,let rootID = sheet.drawingOrder.first,var root = sheet.nodes[rootID] {
            root.properties["COMPONENTDESCRIPTION"] = item.description
            try sheet.nodes.update(rootID,to:root); item.schematic = sheet
        }
        copySources.register(copy)
        return item
    }

    func copiedItemStreams(_ item: EditableLibraryItem) throws -> [String:Data?]? {
        guard let copy = copySources.source(for:item) else { return nil }
        let source = copy.archive, baseline = source.original.items[copy.id]!
        var sourceItem = item; sourceItem.storage = baseline.storage
        var output: [String:Data?] = [:]
        for stream in source.container.streams where stream.path.hasPrefix(baseline.storage+"/") {
            output[item.storage+String(stream.path.dropFirst(baseline.storage.count))] = Data(source.container.bytes(of:stream))
        }
        let edited: [String:Data?]
        if let sheet = item.schematic { edited = try source.symbolStreams(id:copy.id,item:sourceItem,sheet:sheet) }
        else {
            var board = item.board!
            libraryCopyBoardSettings(from:baseline.board!,to:&board)
            sourceItem.board = board
            edited = try source.footprintStreams(id:copy.id,item:sourceItem,board:board)
        }
        for (path,bytes) in edited {
            let destination = path.hasPrefix(baseline.storage+"/") ? item.storage+String(path.dropFirst(baseline.storage.count)) : path
            output[destination] = bytes
        }
        return output
    }
}

extension EditableLibraryArchive {
    /// Compare every copied opaque stream against the exact source-derived write, including deletions.
    func verifyCopiedItem(_ item: EditableLibraryItem,file: CompoundFile) throws {
        let writing: EditableLibraryItem
        if item.schematic != nil {
            let source = try SchematicLibrary(data:file.data)
            let header = try SchematicDocument.decode(kind:SchematicRecord.sheet.rawValue,p:source.properties)
            guard case let .sheet(_,_,fonts) = header.content else { throw LibraryError.malformed("Missing library font table") }
            writing = try libraryMappedFonts(item,to:fonts)
        } else { writing = item }
        guard let expected = try copiedItemStreams(writing) else { throw LibraryError.malformed("Missing copied item source") }
        if var sheet = item.schematic,!sheet.embeddedImages.isEmpty {
            let expectedAssets = sheet.embeddedImages
            sheet.imageAssets = [:]; sheet.copiedImageBlocks = [:]
            guard let storage = file.stream("Storage") else { throw LibraryError.malformed("Copied image storage is missing") }
            SchematicEmbeddedImages.load(Data(file.bytes(of:storage)),into:&sheet)
            guard sheet.embeddedImages == expectedAssets else { throw LibraryError.malformed("Copied image bytes differ") }
        }
        let prefix = item.storage+"/"
        let streams = file.streams.filter { $0.path.hasPrefix(prefix) }
        let live = expected.filter { $0.key.hasPrefix(prefix) && $0.value != nil }
        guard Set(streams.map(\.path)) == Set(live.keys) else { throw LibraryError.malformed("Copied item stream names differ") }
        for stream in streams {
            guard let boxed = live[stream.path],let bytes = boxed,Data(file.bytes(of:stream)) == bytes else { throw LibraryError.malformed("Copied item stream bytes differ: \(stream.path)") }
        }
    }
}

private func libraryCopyBoardSettings(from source: Board,to board: inout Board) {
    board.layers = Table(document:board.document)
    for id in source.layers.ids { board.layers.append(source.layers[id]!) }
    board.layerStack = source.layerStack; board.rules = source.rules
    board.planeRules = source.planeRules; board.planeIssues = source.planeIssues
    board.maskRules = source.maskRules; board.maskIssues = source.maskIssues
}
