import Foundation
import AltiumContainer
import SwiftiumModel

extension EditableLibraryArchive {
    /// Reopen staged bytes and compare all editable fields and opaque decoded properties before replacing a file.
    public func verify(_ data: Data,against expected: EditableLibrary,only touched: Set<EditableLibraryItemID>? = nil) async throws {
        try await verify(CompoundFile(data:data),against:expected,only:touched)
    }
    /// `verify` of the file `preservingFile` returned (its bytes already parsed).
    public func verify(_ file: CompoundFile,against expected: EditableLibrary,only touched: Set<EditableLibraryItemID>? = nil) async throws {
        WorkCount.record(.verify, expected.document)
        let storages = try savedStorages(expected)
        let moves = expected.order.compactMap { id in storages[id] == expected.items[id]!.storage ? nil : (id:id,from:storages[id]!,to:expected.items[id]!.storage) }
        guard !moves.isEmpty else { return try await verifyContent(file,against:expected,only:touched) }
        // Moved storages resolve by name under the expected SectionKeys, and every stream the writer does not rewrite moved byte for byte;
        // the rest is checked on the file moved back to the original storages.
        let saved = try PcbLibrary(container:file)
        guard saved.items.count == expected.order.count,zip(expected.order,saved.items).allSatisfy({ $1.storage == storages[$0] || !expected.items[$0]!.storageIsPresent }) else { throw LibraryError.malformed("Saved footprint storage differs") }
        guard try libraryStream(file,"SectionKeys") == pcbSectionKeys(expected,storages:storages) else { throw LibraryError.malformed("Saved SectionKeys differ") }
        for move in moves where original.items[move.id] != nil {
            func kept(_ file: CompoundFile,_ storage: String) -> [String:Data] {
                var result: [String:Data] = [:]
                for stream in file.streams where stream.path.hasPrefix(storage+"/") {
                    let relative = String(stream.path.dropFirst(storage.count+1)), lower = relative.lowercased()
                    guard !["data","header","parameters","widestrings"].contains(lower),!pcbAuxiliaryFamilies.contains(String(lower.split(separator:"/")[0])) else { continue }
                    result[relative] = Data(file.bytes(of:stream))
                }
                return result
            }
            guard kept(container,move.to) == kept(file,move.from) else { throw LibraryError.malformed("Moved footprint streams differ: \(move.from)") }
            // A rename always rewrites Parameters: only PATTERN/DESCRIPTION/HEIGHT may change, every other key keeps its bytes and order.
            let before = originalItem(move.id)!, after = expected.items[move.id]!
            let parameters = try libraryPcbParameters(libraryStream(container,move.to+"/Parameters"),name:after.name,description:after.description,oldName:before.name,oldDescription:before.description,height:after.height,oldHeight:before.height)
            guard try libraryStream(file,move.from+"/Parameters") == parameters else { throw LibraryError.malformed("Moved footprint Parameters differ: \(move.from)") }
        }
        var changes: [String:Data?] = ["SectionKeys":try pcbSectionKeys(expected,storages:Dictionary(uniqueKeysWithValues:expected.order.map { ($0,expected.items[$0]!.storage) }))]
        let moved = movedStreams(moves.map { ($0.from,$0.to) },in:file,changes:&changes)
        try await verifyContent(file.rebuiltFile(changing:changes).rebuiltFile(changing:moved),against:expected,only:touched)
    }
    private func verifyContent(_ file: CompoundFile,against expected: EditableLibrary,only touched: Set<EditableLibraryItemID>?) async throws {
        if file.data == container.data,expected.hasSameContent(as:original) { return }
        let schematic = expected.kind == .schematic ? try SchematicLibrary(container:file) : nil
        let pcb = expected.kind == .pcb ? try PcbLibrary(container:file) : nil
        if let pcb, let fonts = try copiedPCBFonts(expected) {
            guard try libraryStream(pcb.container,"Library/EmbeddedFonts") == fonts else { throw LibraryError.malformed("Copied embedded font bytes differ") }
        }
        let directory = schematic?.items ?? pcb!.items
        guard expected.order.count == directory.count else { throw LibraryError.malformed("Saved library item count differs") }
        for (id,entry) in zip(expected.order,directory) {
            var a = expected.items[id]!
            guard a.name == entry.name,a.description == entry.description,a.storageIsPresent == (entry.storage != nil),!a.storageIsPresent || a.storage == entry.storage else { throw LibraryError.malformed("Saved library directory differs") }
            if let touched,!touched.contains(id) { continue }
            // A stub is never written: its streams must be the original's, byte for byte.
            if !a.isLoaded {
                guard original.items[id] == a else { throw LibraryError.malformed("Unloaded library item changed") }
                if a.storageIsPresent { try verifyUntouchedSubtree(a.storage,file:schematic?.container ?? pcb!.container) }
                continue
            }
            if let before = originalItem(id),before == a,before.storage == a.storage {
                if a.storageIsPresent { try verifyUntouchedSubtree(a.storage,file:schematic?.container ?? pcb!.container) }
                continue
            }
            let b: EditableLibraryItem
            let savedSymbol: SchematicLibrarySymbol?, savedFootprint: PcbLibraryFootprint?
            if let schematic {
                let symbol = try schematic.symbol(named:a.name,preservingRoot:true); savedSymbol = symbol; savedFootprint = nil
                b = .init(name:entry.name,description:entry.description,storage:entry.storage!,schematic:symbol.schematic,fonts:symbol.fonts)
            } else {
                let footprint = try await pcb!.footprint(named:a.name); savedSymbol = nil; savedFootprint = footprint
                b = .init(name:entry.name,description:entry.description,storage:entry.storage!,board:footprint.board)
            }
            if a.schematic != nil { a = try libraryMappedFonts(a,to:b.fonts) }
            if let aSheet = a.schematic,let bSheet = b.schematic {
                guard aSheet.embeddedImages == bSheet.embeddedImages else { throw LibraryError.malformed("Saved image bytes differ") }
                guard aSheet.drawingOrder.count == bSheet.drawingOrder.count else { throw LibraryError.malformed("Saved symbol count/fonts differ") }
                for (nodeID,savedNodeID) in zip(aSheet.drawingOrder,bSheet.drawingOrder) {
                    var left = aSheet.nodes[nodeID]!
                    let right = bSheet.nodes[savedNodeID]!
                    if let snapshot = parsed.symbol(id),let old = snapshot.schematic.nodes[nodeID],left == old {
                        let rootMetadataChanged = nodeID == aSheet.drawingOrder.first && (a.name != originalItem(id)?.name || a.description != originalItem(id)?.description)
                        let unchangedOrder = aSheet.drawingOrder == snapshot.schematic.drawingOrder
                        let source = snapshot.schematic.nodes.source(of:nodeID)!,oldRaw = Data(snapshot.streams[Int(source.stream)].data[source.range])
                        let savedSource = bSheet.nodes.source(of:savedNodeID)!,newRaw = Data(savedSymbol!.streams[Int(savedSource.stream)].data[savedSource.range])
                        if !rootMetadataChanged && (unchangedOrder || oldRaw[3] == 1) {
                            guard oldRaw == newRaw else { throw LibraryError.malformed("Untouched symbol record bytes differ at \(nodeID.slot)") }
                            continue
                        }
                        if old.content == .unsupported || old.content == .container || old.record == .image || old.record == .junction {
                            var edits: [String:String?] = [:]
                            if let stored = old.properties["OWNERINDEX"] {
                                let owner = left.parent.flatMap { aSheet.drawingOrder.firstIndex(of:$0) }.map(String.init) ?? "-1"
                                if stored != owner { edits["OWNERINDEX"] = owner }
                            }
                            if let index = old.properties["INDEXINSHEET"],index != "-1" {
                                let position = aSheet.drawingOrder.firstIndex(of:nodeID)!
                                if index != String(position-1) { edits["INDEXINSHEET"] = .some(libraryIndexInSheet(position)) }
                            }
                            let raw = edits.isEmpty ? oldRaw : try libraryEditedBlock(oldRaw,edits)
                            guard raw == newRaw else { throw LibraryError.malformed("Opaque symbol record changed beyond checked ownership indices at \(nodeID.slot)") }
                            continue
                        }
                    }
                    if nodeID == aSheet.drawingOrder.first {
                        if a.name != originalItem(id)?.name,case let .component(part,mode,_) = left.content { left.content = .component(currentPart:part,displayMode:mode,reference:a.name) }
                        if a.description != originalItem(id)?.description {
                            left.properties["COMPONENTDESCRIPTION"] = a.description
                            guard right.properties["COMPONENTDESCRIPTION"] == a.description else { throw LibraryError.malformed("Saved component root description differs") }
                        }
                    }
                    guard left.parent.flatMap({ aSheet.drawingOrder.firstIndex(of:$0) }) == right.parent.flatMap({ bSheet.drawingOrder.firstIndex(of:$0) }) else { throw LibraryError.malformed("Saved symbol owner differs") }
                    var p = try symbolProperties(left), q = try symbolProperties(right)
                    for key in ["OWNERINDEX","INDEXINSHEET"] { p[key] = nil; q[key] = nil }
                    if left.record == .pin { p = canonicalPinText(p); q = canonicalPinText(q) }
                    guard p == q else { throw LibraryError.malformed("Saved symbol record fields differ at \(nodeID.slot)") }
                }
                if copySources.source(for:a) != nil { try verifyCopiedItem(a,file:schematic!.container) } else { try verifySchematicAuxiliary(id:id,item:a,file:schematic!.container) }
            } else if let left = a.board,let right = b.board {
                try verifyFootprint(left,right)
                let props = try libraryProperties(libraryStream(pcb!.container,a.storage+"/Parameters"))
                guard previewCoordinate(props["HEIGHT"]) == a.height else { throw LibraryError.malformed("Saved footprint height differs") }
                let actualBodies = footprintSTEPBodies(savedFootprint!)
                let models = try EmbeddedPCBModels(container:pcb!.container,storage:"Library/Models")
                for (slot,body) in a.stepBodies.sorted(by:{$0.key < $1.key}) {
                    let ordinal = Array(left.bodies.ids).firstIndex { $0.slot == slot }
                    guard let ordinal,let saved = actualBodies[UInt32(ordinal)],saved.modelID == body.modelID,saved.placement == body.placement else { throw LibraryError.malformed("Saved STEP body placement differs") }
                    if let step = body.step { guard try models.stepPayload(modelID:body.modelID) == step else { throw LibraryError.malformed("Saved STEP payload differs") } }
                }
                if copySources.source(for:a) != nil { try verifyCopiedItem(a,file:pcb!.container) } else { try verifyPcbAuxiliary(id:id,item:a,file:pcb!.container) }
            } else if a.schematic == nil,a.board == nil,b.schematic == nil,b.board == nil,originalItem(id) == a {
                continue
            } else { throw LibraryError.malformed("Saved library geometry kind differs") }
        }
    }
    /// Untouched tolerated records need a byte proof, not a stronger decoder than the one that opened them.
    private func verifyUntouchedSubtree(_ storage: String,file: CompoundFile) throws {
        let prefix = Array((storage+"/").utf16)
        let original = container.streams.filter { Array($0.path.utf16).starts(with:prefix) }
        let saved = file.streams.filter { Array($0.path.utf16).starts(with:prefix) }
        var savedByName: [[UInt16]:CompoundFile.Stream] = [:]
        for stream in saved {
            guard savedByName.updateValue(stream,forKey:Array(stream.path.utf16)) == nil else { throw LibraryError.malformed("Untouched library item has duplicate stream names") }
        }
        guard Set(original.map { Array($0.path.utf16) }) == Set(savedByName.keys) else { throw LibraryError.malformed("Untouched library item stream names differ") }
        for stream in original {
            let actual = savedByName[Array(stream.path.utf16)]!
            guard stream.size == actual.size,container.bytes(of:stream) == file.bytes(of:actual) else { throw LibraryError.malformed("Untouched library item stream bytes differ: \(stream.path)") }
        }
    }

}
/// Custom pin text as PinTextData stores it: a margin, font or colour kept while its flag is off is not saved.
private func canonicalPinText(_ p: [String:String]) -> [String:String] {
    let keys = SchematicLibrary.pinSideFields["pintextdata"]!
    guard keys.contains(where: { p[$0] != nil }),let decoded = try? SchematicLibrary.pinText(SchematicLibrary.pinTextPayload(p)) else { return p }
    var p = p; for key in keys { p[key] = nil }
    return p.merging(decoded) { $1 }
}
private func verifyFootprint(_ a: Board,_ b: Board) throws {
    func equal<S: RowStorage>(_ a: Table<S>,_ b: Table<S>) -> Bool where S.Row: Equatable {
        a.count == b.count && zip(a.ids,b.ids).allSatisfy { a[$0] == b[$1] }
    }
    func primitives<S: RowStorage>(_ a: Table<S>,_ b: Table<S>) -> Bool where S.Row: Equatable & PrimitiveRow {
        guard a.count == b.count else { return false }
        return zip(a.ids,b.ids).allSatisfy { x,y in
            let left = a[x]!; var right = b[y]!
            right.header.net = right.header.net.flatMap { NetID(a.document,$0.slot) }
            right.header.component = right.header.component.flatMap { ComponentID(a.document,$0.slot) }
            right.header.polygon = right.header.polygon.flatMap { PolygonID(a.document,$0.slot) }
            return left == right
        }
    }
    for (name,matches) in [("tracks",primitives(a.tracks,b.tracks)),("arcs",primitives(a.arcs,b.arcs)),("vias",primitives(a.vias,b.vias)),("fills",primitives(a.fills,b.fills)),("texts",primitives(a.texts,b.texts)),("layers",equal(a.layers,b.layers)),("plane rules",a.planeRules == b.planeRules),("mask rules",a.maskRules == b.maskRules)] {
        guard matches else { throw LibraryError.malformed("Saved footprint \(name) differ") }
    }
    guard a.pads.count == b.pads.count else { throw LibraryError.malformed("Saved pad count differs") }
    for (x,y) in zip(a.pads.ids,b.pads.ids) {
        let left = a.pads[x]!; var right = b.pads[y]!
        if let i = left.stack,let j = right.stack { guard a.padStacks[Int(i)] == b.padStacks[Int(j)] else { throw LibraryError.malformed("Saved pad stack differs") }; right.stack = i }
        right.header.net = right.header.net.flatMap { NetID(a.document,$0.slot) }; right.header.component = right.header.component.flatMap { ComponentID(a.document,$0.slot) }; right.header.polygon = right.header.polygon.flatMap { PolygonID(a.document,$0.slot) }
        guard left == right else { throw LibraryError.malformed("Saved pad fields differ") }
    }
    guard a.regions.count == b.regions.count,a.bodies.count == b.bodies.count else { throw LibraryError.malformed("Saved outline count differs") }
    for (x,y) in zip(a.regions.ids,b.regions.ids) {
        let left = a.regions[x]!; var right = b.regions[y]!
        guard left.contours.map({ Array(a.contours[$0]) }) == right.contours.map({ Array(b.contours[$0]) }) else { throw LibraryError.malformed("Saved region contours differ") }
        right.contours = left.contours
        // A new or re-layered row has no byte (the writer derives it from the layer, which is still compared).
        if left.layerByte == nil { right.layerByte = nil }
        right.header.net = right.header.net.flatMap { NetID(a.document,$0.slot) }; right.header.component = right.header.component.flatMap { ComponentID(a.document,$0.slot) }; right.header.polygon = right.header.polygon.flatMap { PolygonID(a.document,$0.slot) }
        guard left == right else { throw LibraryError.malformed("Saved region fields differ") }
    }
    for (x,y) in zip(a.bodies.ids,b.bodies.ids) {
        let left = a.bodies[x]!; var right = b.bodies[y]!
        guard left.contours.map({ Array(a.contours[$0]) }) == right.contours.map({ Array(b.contours[$0]) }) else { throw LibraryError.malformed("Saved body contours differ") }
        right.contours = left.contours
        if a.bodies.source(of:x)?.isGenerated == true,left.layerByte == nil { right.layerByte = nil }
        guard left == right else { throw LibraryError.malformed("Saved body fields differ") }
    }
}
