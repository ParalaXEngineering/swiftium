import Foundation
import Synchronization
import AltiumContainer
import SwiftiumModel

/// Original bytes and immutable decoded snapshots remain format-owned; the editable model has no format dependency.
public struct EditableLibraryArchive: Sendable {
    /// `.names` (a library tab): the directory only, each item a stub (`EditableLibraryItem.isLoaded` false) parsed on demand
    /// (`loadedItem`). `.items` parses every item at open (the CLI, recovery, creation, copies).
    public enum Loading: Sendable { case items, names }
    public let original: EditableLibrary
    public let container: CompoundFile
    let schematicSource: SchematicLibrary?
    let pcbSource: PcbLibrary?
    let pcbSettings: Board?
    let fontTable: [SchematicFont]
    let generatedIdentities = LibraryGeneratedIdentities()
    let copySources = LibraryItemCopySources()
    /// Every parsed original item with its decoded snapshot: filled at open (`.items`) or as items load (`.names`).
    let parsed = LibraryParsedItems()
    public init(data input: Data, kind: EditableLibrary.Kind, sourceURL: URL? = nil, loading: Loading = .items, document: DocumentID = DocumentID()) async throws {
        // Data(data) may share an mmap: copy into an independent allocation before retaining source ranges.
        var data = Data(count:input.count)
        input.withUnsafeBytes { source in data.withUnsafeMutableBytes { $0.copyMemory(from:source) } }
        var model = EditableLibrary(kind:kind,document:document)
        let items: [LibraryItem]
        switch kind {
        case .schematic:
            let source = try SchematicLibrary(data:data, sourceURL: sourceURL)
            let fontHeader = try SchematicDocument.decode(kind:SchematicRecord.sheet.rawValue,p:source.properties)
            if case let .sheet(_,_,fonts) = fontHeader.content { fontTable = fonts } else { fontTable = [] }
            schematicSource = source; pcbSource = nil; container = source.container; model.snapGrid = source.snapGrid; items = source.items
        case .pcb:
            let source = try PcbLibrary(data:data)
            fontTable = []
            schematicSource = nil; pcbSource = source; container = source.container; model.currentLayer = source.currentLayer; model.snapGrid = source.snapGrid; items = source.items
        }
        var firstBoard: Board?
        for (index,entry) in items.enumerated() {
            var stub = EditableLibraryItem(name:entry.name,description:entry.description,storage:entry.storage ?? "unavailable-\(index)",issue:entry.issue,storageIsPresent:entry.storage != nil)
            stub.isLoaded = false
            let id = model.items.append(stub); model.order.append(id)
            guard loading == .items else { continue }
            let item = await Self.parse(entry,index:index,schematic:schematicSource,pcb:pcbSource,library:model.document)
            try model.items.update(id,to:item.item); parsed.state.withLock { $0[id] = item }
            if firstBoard == nil { firstBoard = item.item.board }
        }
        if let pcb = pcbSource {
            // An eager open keeps the first footprint's settings; a lazy one (and a library without footprints) imports the settings record.
            if let firstBoard { pcbSettings = firstBoard }
            else {
                let bytes = try libraryStream(pcb.container,"Library/Data")
                let settings = CutStream(path:"Library/Data",framing:.props,bytes:bytes,head:0..<0,records:[pcb.settingsRange],problems:[],headerCount:nil)
                let cut = PcbRecordCut(streams:[settings],of:pcb.container)
                pcbSettings = await PcbImport(cut,document:DocumentID(),aliases:["Board6/Data":0],textStrings:[:]).board
            }
        } else { pcbSettings = nil }
        original = model
        WorkCount.record(.parse, model.document)
    }
    /// One directory entry parsed as the eager open does: a failure leaves the item with its `issue`, no geometry. The item's
    /// document is tracked along `library` (`WorkCount.track(_:along:)`), so a perf test of the library counts its scenes.
    private static func parse(_ entry: LibraryItem,index: Int,schematic: SchematicLibrary?,pcb: PcbLibrary?,library: DocumentID) async -> LibraryParsedItem {
        let storage = entry.storage ?? "unavailable-\(index)"
        let document = DocumentID(); WorkCount.track(document,along:library)
        var issue = entry.issue
        if let source = schematic {
            let symbol: SchematicLibrarySymbol?
            do { symbol = try source.symbol(named:entry.name,document:document,preservingRoot:true) }
            catch { symbol = nil; issue = [issue,String(describing:error)].compactMap { $0 }.joined(separator:"; ") }
            let item = EditableLibraryItem(name:entry.name,description:entry.description,storage:storage,schematic:symbol?.schematic,fonts:symbol?.fonts ?? [],issue:issue,storageIsPresent:entry.storage != nil,problems:symbol?.problems.map { "\($0.stream):\($0.offset) \($0.message)" } ?? [])
            return .init(item:item,symbol:symbol,footprint:nil)
        }
        let source = pcb!
        let footprint: PcbLibraryFootprint?
        do { footprint = try await source.footprint(named:entry.name,document:document) }
        catch { footprint = nil; issue = [issue,String(describing:error)].compactMap { $0 }.joined(separator:"; ") }
        var item = EditableLibraryItem(name:entry.name,description:entry.description,storage:storage,board:footprint?.board,issue:issue,storageIsPresent:entry.storage != nil,problems:(footprint?.problems.map(\.description) ?? [])+(footprint?.board.maskIssues ?? [])+(footprint?.board.planeIssues ?? []))
        if let storage = entry.storage, let footprint {
            item.height = previewCoordinate((try? libraryProperties(libraryStream(source.container,storage+"/Parameters")))?["HEIGHT"]) ?? 0
            item.stepBodies = footprintSTEPBodies(footprint)
        }
        return .init(item:item,symbol:nil,footprint:footprint)
    }
    /// Original item `id` parsed (once per archive; later calls share its IDs), or the item itself when it is already loaded.
    public func loadedItem(_ id: EditableLibraryItemID) async throws -> EditableLibraryItem {
        guard let stub = original.items[id], let index = original.order.firstIndex(of:id) else { throw LibraryError.unsupported("Missing library item") }
        if stub.isLoaded { return stub }
        if let kept = parsed.state.withLock({ $0[id] }) { return kept.item }
        let items = schematicSource?.items ?? pcbSource!.items
        let item = await Self.parse(items[index],index:index,schematic:schematicSource,pcb:pcbSource,library:original.document)
        return parsed.state.withLock { kept in
            if let first = kept[id] { return first.item }
            kept[id] = item; return item.item
        }
    }
    /// `model` with its stubs among `ids` (all when nil) replaced by their parsed items: an edit's base, an export, a search.
    public func loaded(_ model: EditableLibrary,items ids: [EditableLibraryItemID]? = nil) async throws -> EditableLibrary {
        var model = model
        for id in ids ?? model.order where model.items[id]?.isLoaded == false {
            try Task.checkCancellation()
            try model.items.update(id,to:await loadedItem(id))
        }
        return model
    }
    /// `model` with each loaded item of a lazily opened original that equals its parsed original put back as the stub (an edit that
    /// changed nothing, or changed back, then equals its base).
    public func restubbed(_ model: EditableLibrary) -> EditableLibrary {
        var model = model
        for id in model.order where model.items[id]?.isLoaded == true {
            guard let stub = original.items[id], !stub.isLoaded, let kept = parsed.state.withLock({ $0[id] }), kept.item == model.items[id] else { continue }
            try? model.items.update(id,to:stub)
        }
        return model
    }
    /// `model`, with every stub loaded when a loaded SchLib item's embedded images differ from its original: a stub may share an
    /// image name the edit replaces, and its own streams do not show that (the eager rules then refuse or rename it).
    public func loadedForImages(_ model: EditableLibrary) async throws -> EditableLibrary {
        guard model.kind == .schematic, model.order.contains(where: { id in
            model.items[id].map { $0.isLoaded && $0.schematic?.embeddedImages != baseline(id,in:model)?.schematic?.embeddedImages } ?? false
        }) else { return model }
        return try await loaded(model)
    }
    /// Whether `destination` is in the folder the library was read from (its linked images are there).
    public func savesBesideSource(_ destination: URL) -> Bool {
        schematicSource?.sourceURL.map { $0.deletingLastPathComponent().standardizedFileURL == destination.deletingLastPathComponent().standardizedFileURL } ?? false
    }
    /// Original item `id` as last parsed: its loaded content once loaded, else its stub.
    func originalItem(_ id: EditableLibraryItemID) -> EditableLibraryItem? {
        guard let item = original.items[id] else { return nil }
        return item.isLoaded ? item : parsed.state.withLock { $0[id]?.item } ?? item
    }
    /// What `model`'s item `id` is compared with: a stub with its stub, a loaded item with its loaded original.
    func baseline(_ id: EditableLibraryItemID,in model: EditableLibrary) -> EditableLibraryItem? {
        model.items[id]?.isLoaded == false ? original.items[id] : originalItem(id)
    }
    public func preservingData(_ model: EditableLibrary) throws -> Data { try preservingFile(model).data }
    /// `preservingData(model)` as the file its container check reread: `verify` takes it without parsing the bytes again.
    public func preservingFile(_ model: EditableLibrary) throws -> CompoundFile {
        guard model.document == original.document, model.kind == original.kind, model.items.isVersion(of: original.items) else { throw LibraryError.unsupported("Library identity changed") }
        if model.hasSameContent(as:original) { return container }
        WorkCount.record(.encode, model.document)
        try model.validate(unchangedFrom:original)
        var changes: [String:Data?] = [:]
        let outputFonts = model.kind == .schematic ? libraryFontUnion(fontTable,model:model) : []
        for id in original.order where model.items[id] == nil {
            let item = originalItem(id)!
            guard item.issue == nil else { throw LibraryError.unsupported("Cannot delete an unresolved original item") }
            changes[item.storage] = .some(nil)
        }
        for id in model.order {
            let item = model.items[id]!, old = baseline(id,in:model)
            // A stub is unchanged by construction (edits load an item first): its streams stay byte for byte.
            if !item.isLoaded { guard old == item else { throw LibraryError.unsupported("An unloaded library item changed") }; continue }
            if let old {
                guard old.storage == item.storage,old.storageIsPresent == item.storageIsPresent,old.problems == item.problems else { throw LibraryError.unsupported("Existing storage identity cannot be changed") }
                if old == item { continue }
            } else {
                guard !container.entries.contains(where: { $0.path.split(separator:"/").first?.uppercased() == item.storage.uppercased() }) else { throw LibraryError.unsupported("New item storage collides with original/opaque data") }
            }
            let writingItem = model.kind == .schematic ? try libraryMappedFonts(item,to:outputFonts) : item
            if let copied = try copiedItemStreams(writingItem) {
                changes.merge(copied) { _,new in new }
            } else if item.schematic != nil {
                changes.merge(try symbolStreams(id:id,item:writingItem,sheet:writingItem.schematic!)) { _,new in new }
            } else if let board = item.board {
                changes.merge(try footprintStreams(id:id,item:item,board:board)) { _,new in new }
            }
        }
        let partCountsChanged = model.order.contains { id in
            func count(_ item: EditableLibraryItem?) -> String? { item?.schematic.flatMap { s in s.drawingOrder.first.flatMap { s.nodes[$0]?.properties["PARTCOUNT"] } } }
            return count(model.items[id]) != count(baseline(id,in:model))
        }
        if partCountsChanged || model.order != original.order || model.order.contains(where: { id in
            let item = model.items[id], old = baseline(id,in:model)
            return item?.name != old?.name || item?.description != old?.description || item?.board?.pads.count != old?.board?.pads.count || item?.height != old?.height
        }) {
            try updateDirectory(model,changes:&changes)
        }
        try appendSTEPModels(model,changes:&changes)
        if let fonts = try copiedPCBFonts(model) { changes["Library/EmbeddedFonts"] = fonts }
        // WEIGHT is the total record count plus one, independent of item-directory changes.
        if model.kind == .schematic, model.order != original.order || model.order.contains(where: { model.items[$0]?.schematic?.nodes.count != baseline($0,in:model)?.schematic?.nodes.count }) {
            guard original.order.allSatisfy({ originalItem($0)?.issue == nil }) else { throw LibraryError.unsupported("Cannot update record count with unresolved original items") }
            let source: Data
            if let change = changes["FileHeader"], let bytes = change { source = bytes } else { source = try libraryStream(container,"FileHeader") }
            let count: Int
            if model.order.allSatisfy({ model.items[$0]!.isLoaded }) { count = model.order.reduce(1) { $0 + (model.items[$1]?.schematic?.nodes.count ?? 0) } }
            else {
                // Stubs keep their records: the stored total changes by the loaded, added and removed items' differences.
                guard let stored = try libraryProperties(source)["WEIGHT"].flatMap({ Int($0) }) else { throw LibraryError.unsupported("Cannot update record count without a stored WEIGHT") }
                count = Set(original.order).union(model.order).reduce(stored) { total, id in
                    model.items[id]?.isLoaded == false ? total : total + (model.items[id]?.schematic?.nodes.count ?? 0) - (originalItem(id)?.schematic?.nodes.count ?? 0)
                }
            }
            changes["FileHeader"] = try libraryEditedBlock(source,["WEIGHT":String(count)])
        }
        if model.kind == .schematic, outputFonts != fontTable {
            let header = try changes["FileHeader"].flatMap { $0 } ?? libraryStream(container,"FileHeader")
            changes["FileHeader"] = try libraryEditedBlock(header,libraryFontHeader(outputFonts,keeping:header))
        }
        try appendCopiedImages(model,changes:&changes)
        let storages = try savedStorages(model)
        let moved = movedStreams(model.order.compactMap { id in storages[id] == model.items[id]!.storage ? nil : (model.items[id]!.storage,storages[id]!) },in:container,changes:&changes)
        let edited = try container.rebuiltFile(changing:changes)
        // A second pass, so a destination may reuse a storage deleted or moved away in the first (swaps, case changes).
        return moved.isEmpty ? edited : try edited.rebuiltFile(changing:moved)
    }
    /// A new or renamed footprint saves under the storage its name spells, allocated against the storages that remain after
    /// deletions and moves. A name over 31 units may take a suffixed storage (SectionKeys maps it); a short name whose storage another
    /// remaining entry holds is refused: Altium-saved files never alias a short name.
    func savedStorages(_ model: EditableLibrary) throws -> [EditableLibraryItemID:String] {
        var result = Dictionary(uniqueKeysWithValues:model.order.map { ($0,model.items[$0]!.storage) })
        guard model.kind == .pcb else { return result }
        let movers = model.order.filter { id in
            let item = model.items[id]!
            return item.storageIsPresent && original.items[id]?.name != item.name && libraryStorageName(pcbPlainText(item.name)).uppercased() != item.storage.uppercased()
        }
        let released = Set(original.order.filter { model.items[$0] == nil }.map { original.items[$0]!.storage.uppercased() } + movers.map { model.items[$0]!.storage.uppercased() })
        var used = Set(container.entries.compactMap { $0.path.split(separator:"/").first.map { String($0).uppercased() } }).union(result.values.map { $0.uppercased() }).subtracting(released)
        for id in movers {
            let name = model.items[id]!.name, base = libraryStorageName(pcbPlainText(name))
            var storage = base, suffix = 1
            while used.contains(storage.uppercased()) {
                guard pcbPlainText(name).utf16.count > 31 else { throw LibraryError.unsupported("Footprint \"\(name)\" needs storage \"\(base)\", which another library entry uses") }
                let tail = "_\(suffix)"; storage = String(decoding:Array(base.utf16.prefix(31-tail.utf16.count)),as:UTF16.self)+tail; suffix += 1
            }
            used.insert(storage.uppercased()); result[id] = storage
        }
        return result
    }
    /// Moved storages' streams (untouched ones byte for byte) under their destinations; `changes` drops the sources and deletes them.
    func movedStreams(_ moves: [(from: String,to: String)],in file: CompoundFile,changes: inout [String:Data?]) -> [String:Data?] {
        var moved: [String:Data?] = [:]
        for (from,to) in moves {
            let prefix = from+"/"
            for stream in file.streams where stream.path.hasPrefix(prefix) && !changes.keys.contains(stream.path) { moved[to+stream.path.dropFirst(from.count)] = Data(file.bytes(of:stream)) }
            for (key,value) in changes where key.hasPrefix(prefix) { if let bytes = value { moved[to+key.dropFirst(from.count)] = bytes } }
        }
        for (from,_) in moves {
            for key in Array(changes.keys) where key.hasPrefix(from+"/") { changes.removeValue(forKey:key) }
            if file.entries.contains(where: { $0.path == from }) { changes[from] = .some(nil) }
        }
        return moved
    }
    func updateDirectory(_ model: EditableLibrary,changes: inout [String:Data?]) throws {
        guard original.order.allSatisfy({ originalItem($0)?.issue == nil }) else { throw LibraryError.unsupported("Library directory has unresolved entries; metadata/structural item edits are unavailable") }
        if model.kind == .schematic {
            guard !container.streams.contains(where: { $0.path.lowercased().hasSuffix("/redirection") || $0.path.lowercased() == "libadditional" }),!schematicSource!.properties.contains(where: { $0.key.hasPrefix("ALIASCOUNT") && $0.value != "0" }) else { throw LibraryError.unsupported("Alias/Additional dependencies block item directory changes") }
            var header: [String:String?] = ["COMPCOUNT":String(model.order.count)]
            let props = schematicSource!.properties
            for key in props.keys where key.range(of:"^(LIBREF|COMPDESCR|PARTCOUNT)[0-9]+$",options:.regularExpression) != nil { header[key] = .some(nil) }
            for (i,id) in model.order.enumerated() {
                let item = model.items[id]!
                header["LIBREF\(i)"] = item.name; header["COMPDESCR\(i)"] = item.description
                // A stub keeps the part count its directory entry stores.
                if let sheet = item.schematic { header["PARTCOUNT\(i)"] = sheet.nodes[sheet.drawingOrder[0]]?.properties["PARTCOUNT"] ?? "2" }
                else { header["PARTCOUNT\(i)"] = original.order.firstIndex(of:id).flatMap { props["PARTCOUNT\($0)"] } ?? "2" }
            }
            changes["FileHeader"] = try libraryEditedBlock(libraryStream(container,"FileHeader"),header)
            var keys: [String:String] = ["KEYCOUNT":String(model.order.count)]
            for (i,id) in model.order.enumerated() { let item = model.items[id]!; keys["LIBREF\(i)"] = item.name; keys["SECTIONKEY\(i)"] = item.storage }
            if let stream = container.stream("SectionKeys") {
                let data = Data(container.bytes(of:stream)), old = try libraryProperties(data)
                var edits: [String:String?] = [:]
                for key in old.keys where key == "KEYCOUNT" || key.range(of:"^(LIBREF|SECTIONKEY)[0-9]+$",options:.regularExpression) != nil { edits[key] = .some(nil) }
                for (key,value) in keys { edits[key] = value }
                changes["SectionKeys"] = try libraryEditedBlock(data,edits)
            } else { changes["SectionKeys"] = try libraryPropertiesBlock(keys) }
        } else {
            // Readers resolve storages from the plain names: two names Windows-1252 spells alike ("RΩ1" and "RΣ1" are
            // both "R?1") would open as one footprint twice, so the save is refused.
            var plain: [String:String] = [:]
            for id in model.order {
                let name = model.items[id]!.name, spelled = pcbPlainText(name)
                if let other = plain.updateValue(name,forKey:spelled.folding(options:.caseInsensitive,locale:nil)), other.caseInsensitiveCompare(name) != .orderedSame {
                    throw LibraryError.unsupported("Footprints \"\(other)\" and \"\(name)\" both save as \"\(spelled)\" in Windows-1252; rename one")
                }
            }
            let source = try libraryStream(container,"Library/Data"), settings = pcbSource!.settingsRange
            var directory = Data(source[settings]) + libraryLE(UInt32(model.order.count))
            for id in model.order { directory += try libraryName(model.items[id]!.name) }
            changes["Library/Data"] = directory; changes["SectionKeys"] = try pcbSectionKeys(model,storages:savedStorages(model))
            if container.stream("Library/ComponentParamsTOC/Data") != nil {
                // Keep all summary fields and their spelling; only update names/descriptions/pad counts.
                let data = try libraryStream(container,"Library/ComponentParamsTOC/Data")
                var cursor = LibraryCursor(data); let block = try cursor.propblock(); try cursor.end()
                guard block.flag == 0, let text = String(data:block.payload,encoding:.windowsCP1252) else { throw LibraryError.unsupported("Unrecognised component summary table") }
                let lines = text.trimmingCharacters(in:CharacterSet(charactersIn:"\0")).components(separatedBy:"\r\n").filter { !$0.isEmpty }
                guard lines.count == original.order.count else { throw LibraryError.unsupported("Component summary count mismatch") }
                var output: [String] = []
                for id in model.order {
                    let item = model.items[id]!, oldIndex = original.order.firstIndex(of:id)
                    let line = try oldIndex.map { lines[$0] } ?? copiedItemSummaryLine(item) ?? "Name=|Pad Count=0|Height=0|Description="
                    var fields = line.components(separatedBy:"|")
                    // A stub keeps its stored pad count and height.
                    var updates = [("Name",pcbPlainText(item.name)),("Description",pcbPlainText(item.description))]
                    if let board = item.board { updates.insert(("Pad Count",String(board.pads.count)),at:1) }
                    if item.isLoaded, oldIndex == nil || originalItem(id)?.height != item.height { updates.append(("Height",footprintMils(item.height))) }
                    for (key,value) in updates {
                        guard !value.contains("|"),!value.contains("\r"),!value.contains("\n") else { throw LibraryError.unsupported("Summary value contains delimiter") }
                        if let i = fields.firstIndex(where: { $0.hasPrefix(key+"=") }) { fields[i] = key+"="+value } else { fields.append(key+"="+value) }
                    }
                    output.append(fields.joined(separator:"|"))
                }
                guard let bytes = (output.joined(separator:"\r\n")+"\r\n\0").data(using:.windowsCP1252) else { throw LibraryError.unsupported("Summary encoding") }
                changes["Library/ComponentParamsTOC/Data"] = try libraryBlock(bytes)
            }
        }
    }
}

/// Altium maps only names their storage cannot spell: longer than 31 units, or kept under another storage. No identity entries.
func pcbSectionKeys(_ model: EditableLibrary,storages: [EditableLibraryItemID:String]) throws -> Data {
    let mapped = model.order.filter { let name = pcbPlainText(model.items[$0]!.name); return name.utf16.count > 31 || libraryStorageName(name).uppercased() != storages[$0]!.uppercased() }
    var keys = libraryLE(UInt32(mapped.count))
    for id in mapped { keys += try libraryName(model.items[id]!.name)+libraryName(storages[id]!) }
    return keys
}

extension EditableLibraryArchive {
    public func newItem(named name: String,in model: EditableLibrary) throws -> EditableLibraryItem {
        guard !name.isEmpty,!name.contains("\0"),!name.contains("|") else { throw LibraryError.unsupported("Invalid item name") }
        let used = Set(container.entries.compactMap { $0.path.split(separator:"/").first.map { String($0).uppercased() } }).union(model.order.map { model.items[$0]!.storage.uppercased() })
        let base = libraryStorageName(model.kind == .pcb ? pcbPlainText(name) : name)
        var storage = base, suffix = 1
        while used.contains(storage.uppercased()) {
            let tail = "_\(suffix)"; storage = String(decoding:Array(base.utf16.prefix(31-tail.utf16.count)),as:UTF16.self)+tail; suffix += 1
        }
        if model.kind == .pcb {
            var board = Board()
            if let base = pcbSettings {
                for id in base.layers.ids { board.layers.append(base.layers[id]!) }
                board.planeRules = base.planeRules; board.planeIssues = base.planeIssues; board.maskRules = base.maskRules; board.maskIssues = base.maskIssues
                board.layerStack = base.layerStack; board.rules = base.rules
            }
            return .init(name:name,storage:storage,board:board)
        }
        var sheet = Schematic(), root = SchematicNode(recordKind:SchematicRecord.component.rawValue,content:.component(currentPart:1,displayMode:0,reference:name),properties:["PARTCOUNT":"2","DISPLAYMODECOUNT":"1"])
        root.part = -1
        // An empty implementation list, as in every component Altium writes; new records go before it (B213).
        var list = SchematicNode(recordKind:SchematicRecord.implementationList.rawValue,content:.container)
        list.part = -1
        list.parent = sheet.nodes.append(root)
        sheet.drawingOrder = [list.parent!,sheet.nodes.append(list)]
        let fonts = fontTable
        return .init(name:name,storage:storage,schematic:sheet,fonts:fonts)
    }
}

struct LibraryParsedItem: Sendable {
    let item: EditableLibraryItem
    let symbol: SchematicLibrarySymbol?
    let footprint: PcbLibraryFootprint?
}
final class LibraryParsedItems: Sendable {
    let state = Mutex<[EditableLibraryItemID:LibraryParsedItem]>([:])
    func symbol(_ id: EditableLibraryItemID) -> SchematicLibrarySymbol? { state.withLock { $0[id]?.symbol } }
    func footprint(_ id: EditableLibraryItemID) -> PcbLibraryFootprint? { state.withLock { $0[id]?.footprint } }
}
