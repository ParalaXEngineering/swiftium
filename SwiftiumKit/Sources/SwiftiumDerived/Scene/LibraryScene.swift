import Foundation
import SwiftiumModel

/// A library's immutable Model snapshot is the render source for every host.
public enum LibraryScene {
    public static func build(_ item: EditableLibraryItem, part: Int = 1, displayMode: Int = 0, parameters: [String:String] = [:],
                             theme: SchematicTheme = .altium) throws -> PCBScene {
        if var sheet = item.schematic {
            guard let rootID = sheet.drawingOrder.first,var root = sheet.nodes[rootID],case let .component(_,_,name) = root.content else { throw CommandError.invalidArgument("Missing symbol root") }
            let count = max(1,(Int(root.properties["PARTCOUNT"] ?? "2") ?? 2)-1)
            let modes = max(1,Int(root.properties["DISPLAYMODECOUNT"] ?? "1") ?? 1)
            guard (1...count).contains(part),(0..<modes).contains(displayMode) else { throw CommandError.invalidArgument("Symbol part/display mode outside declared range") }
            root.content = .component(currentPart:part,displayMode:displayMode,reference:name)
            try sheet.nodes.update(rootID,to:root)
            var text = TextResolver(); text.parameterOverrides = parameters; text.keepsUnknownLiteral = true
            return SchematicSceneBuilder.build(sheet,fonts:item.fonts,text:text,theme:theme)
        }
        if let board = item.board { return PCBScene(board, text: .init(resolveSpecialStrings: false)) }
        throw CommandError.refused(reason:item.issue ?? "Item has no decoded geometry")
    }
    public static func object(_ identity: SceneIdentity,in item: EditableLibraryItem) -> LibraryObjectID? {
        if let id = identity.schematic { guard let node = item.schematic?.nodes[id],node.record != .component else { return nil }; return .node(id) }
        guard let ref = identity.pcb,let board = item.board else { return nil }
        switch ref.kind {
        case .tracks: return TrackID(board.document,ref.slot).map(LibraryObjectID.track)
        case .arcs: return ArcID(board.document,ref.slot).map(LibraryObjectID.arc)
        case .pads: return PadID(board.document,ref.slot).map(LibraryObjectID.pad)
        case .vias: return ViaID(board.document,ref.slot).map(LibraryObjectID.via)
        case .fills: return FillID(board.document,ref.slot).map(LibraryObjectID.fill)
        case .regions: return RegionID(board.document,ref.slot).map(LibraryObjectID.region)
        case .texts: return TextID(board.document,ref.slot).map(LibraryObjectID.text)
        default: return nil
        }
    }
    /// `ids`' objects as `build` draws them, hole-only pads too (`PCBScene.drillOnly`): an edit overlay. A footprint builds
    /// only them (slots kept) plus the inverted texts, whose knock-outs cut other objects on their layer, so an overlay's cost
    /// follows the edit, not the item (editor-ux G5). ponytail: a symbol builds whole, its texts resolve through other nodes.
    public static func objects(_ ids: Set<LibraryObjectID>, in item: EditableLibraryItem, part: Int = 1, displayMode: Int = 0,
                               theme: SchematicTheme = .altium) throws -> [PCBSceneObject] {
        var drawn = item
        if item.schematic == nil, var board = item.board {
            let document = board.document
            func only<S>(_ table: inout Table<S>, _ id: (ID<S.Row>) -> LibraryObjectID, keeping: ((S.Row) -> Bool)? = nil) {
                for slot in Array(table.ids) where !ids.contains(id(slot)) && keeping?(table[slot]!) != true { try? table.remove(slot) }
            }
            only(&board.tracks, LibraryObjectID.track); only(&board.arcs, LibraryObjectID.arc); only(&board.pads, LibraryObjectID.pad)
            only(&board.vias, LibraryObjectID.via); only(&board.fills, LibraryObjectID.fill); only(&board.regions, LibraryObjectID.region)
            // A shape-based region shares its region's slot; the region is drawn from it.
            only(&board.shapeBasedRegions) { .region(RegionID(document, $0.slot)!) }
            only(&board.texts, LibraryObjectID.text) { $0.inverted != nil }
            drawn.board = board
        }
        let scene = try build(drawn, part: part, displayMode: displayMode, theme: theme)
        return (scene.objects + scene.drillOnly).filter { object($0.identity, in: drawn).map(ids.contains) == true }
    }
    /// A fresh scratch allocator: canceled placement must never consume live document slots. `footprint`: its layer table and
    /// mask rules are copied, so a floating pad shows the copper and mask openings it gets once placed (editor-ux G2).
    public static func preview(_ primitive: LibraryPrimitive,kind: EditableLibrary.Kind,fonts: [SchematicFont] = [],part: Int = 1,displayMode: Int = 0,
                               theme: SchematicTheme = .altium,footprint: Board? = nil, images: [String: Data] = [:]) throws -> PCBScene {
        var item: EditableLibraryItem
        if kind == .schematic {
            var sheet = Schematic(); sheet.imageAssets = images
            var root = SchematicNode(recordKind:SchematicRecord.component.rawValue,content:.component(currentPart:part,displayMode:displayMode,reference:"Preview"))
            root.properties["PARTCOUNT"] = String(part+1); root.properties["DISPLAYMODECOUNT"] = String(displayMode+1)
            sheet.drawingOrder = [sheet.nodes.append(root)]
            item = .init(name:"Preview",storage:"Preview",schematic:sheet,fonts:fonts)
        } else {
            var board = Board(); board.maskRules = footprint?.maskRules ?? []
            if let footprint { for id in footprint.layers.ids { _ = board.layers.append(footprint.layers[id]!) } }
            item = .init(name:"Preview",storage:"Preview",board:board)
        }
        var library = EditableLibrary(kind:kind)
        let id = library.items.append(item); library.order = [id]
        var value = primitive
        if case var .node(node) = primitive { node.parent = nil; value = .node(node) }
        library = try LibraryEdit.insertObject(id,value).apply(to:library)
        return try build(library.items[id]!,part:part,displayMode:displayMode,theme:theme)
    }
}
