import Foundation

public enum LibraryObjectID: Hashable, Codable, Sendable {
    case node(SchematicNodeID), track(TrackID), arc(ArcID), pad(PadID), via(ViaID), fill(FillID), region(RegionID), text(TextID)
}
public enum LibraryEdit: Command {
    public typealias Document = EditableLibrary
    case footprint(EditableLibraryItemID, FootprintEdit)
    case component(EditableLibraryItemID, SchLibComponentEdit)
    case replace(EditableLibraryItemID, EditableLibraryItem)
    case add(EditableLibraryItem)
    case remove(EditableLibraryItemID)
    case rename(EditableLibraryItemID, String)
    case move(EditableLibraryItemID, [LibraryObjectID], dx: Int64, dy: Int64)
    case rotate(EditableLibraryItemID, [LibraryObjectID], quarterTurns: Int, pivot: SchematicPoint)
    /// Mirrored left-right across the vertical line `x = axis` (X during a move; Y is this and a half turn): every point's x
    /// reflected, an arc's sweep (start, end) to (180 - end, 180 - start), a pad's, fill's and text's rotation negated, a text's
    /// mirror flag toggled (as `BoardDelta.mirrored`, DF-1500), a region's rings exactly; a symbol record by `SchematicTransform.mirror`.
    case mirror(EditableLibraryItemID, [LibraryObjectID], axis: Int64)
    case delete(EditableLibraryItemID, [LibraryObjectID])
    case replaceImage(EditableLibraryItemID, SchematicNodeID, SheetImage)
    case insertImage(EditableLibraryItemID, SchematicNode, bytes: Data)
    /// `like`: the footprint track a track drag derives this new track from (`TrackDrag.Result.added`); it takes that track's
    /// copied template (`copiedPrimitives`, side-table entries included) when it has one.
    case insertObject(EditableLibraryItemID, LibraryPrimitive, fonts: [SchematicFont] = [], like: TrackID? = nil)
    /// A symbol node with the records it owns (a pin's parameters), inserted together: the owned ones take the new node as parent.
    case insertOwned(EditableLibraryItemID, SchematicNode, owned: [SchematicNode], fonts: [SchematicFont] = [])
    case convertObject(EditableLibraryItemID, SchematicNodeID, SchematicNode, fonts: [SchematicFont] = [])
    case replaceObject(EditableLibraryItemID, LibraryObjectID, LibraryPrimitive, fonts: [SchematicFont] = [])
    /// A pad's per-layer stack (`Board.padStacks`). Pads with equal stacks share one: a shared stack is copied for this pad first.
    case replacePadStack(EditableLibraryItemID, PadID, PadStack)

    /// The existing item this edit changes (nil for `.add`).
    public var itemID: EditableLibraryItemID? {
        switch self {
        case let .footprint(id,_), let .component(id,_), let .replace(id,_), let .remove(id), let .rename(id,_), let .move(id,_,_,_),
             let .rotate(id,_,_,_), let .mirror(id,_,_), let .delete(id,_), let .replaceImage(id,_,_), let .insertImage(id,_,_), let .insertObject(id,_,_,_), let .insertOwned(id,_,_,_),
             let .convertObject(id,_,_,_), let .replaceObject(id,_,_,_), let .replacePadStack(id,_,_): return id
        case .add: return nil
        }
    }
    public func apply(to library: EditableLibrary) throws(CommandError) -> EditableLibrary {
        // A stub is replaced by its parsed item before an edit (`EditingSession.apply`); never edit the directory entry alone.
        if let id = itemID, library.items[id]?.isLoaded == false { throw .refused(reason:"The library item is not loaded") }
        if case let .add(item) = self, !item.isLoaded { throw .refused(reason:"The library item is not loaded") }
        if case let .replace(_,item) = self, !item.isLoaded { throw .refused(reason:"The library item is not loaded") }
        var result = library
        switch self {
        case let .footprint(id,action):
            guard let item = result.items[id] else { throw .invalidArgument("Missing library item") }
            try result.items.update(id,to:action.apply(to:item))
        case let .component(id,action):
            guard let item = result.items[id] else { throw .invalidArgument("Missing library item") }
            try result.items.update(id,to:action.apply(to:item))
        case let .add(item): result.order.append(result.items.append(item))
        case let .remove(id):
            try result.items.remove(id); result.order.removeAll { $0 == id }
        case let .replace(id,item): try result.items.update(id,to:item)
        case let .rename(id,name):
            guard var item = result.items[id] else { throw .invalidArgument("Missing library item") }
            item.name = name; try result.items.update(id,to:item)
        case let .move(id,objects,dx,dy):
            if dx != 0 || dy != 0 { try transform(&result, id: id, objects: objects, turns: nil, pivot: .init(x:dx,y:dy)) }
        case let .rotate(id,objects,turns,pivot):
            guard (-3...3).contains(turns) else { throw .invalidArgument("Quarter turns must be -3...3") }
            if turns != 0 { try transform(&result,id:id,objects:objects,turns:turns,pivot:pivot) }
        case let .mirror(id,objects,axis): try transform(&result,id:id,objects:objects,turns:nil,pivot:.init(x:axis,y:0),mirror:true)
        case let .replaceImage(id, node, image):
            guard var item = result.items[id], var sheet = item.schematic else { throw .invalidArgument("Not a symbol image") }
            try sheet.replaceImage(node, with: image); item.schematic = sheet
            try result.items.update(id, to: item)
        case .insertImage(let id, var node, let bytes):
            guard node.recordKind == 30, var item = result.items[id], var sheet = item.schematic else { throw .invalidArgument("Not a symbol image") }
            var fragment = Schematic(); fragment.drawingOrder = [fragment.nodes.append(node)]
            fragment.imageAssets[node.properties["FILENAME"] ?? ""] = bytes
            fragment = try sheet.separatingImageNames(in: fragment)
            node = fragment.nodes[fragment.drawingOrder[0]]!
            try sheet.importImages(from: fragment); try sheet.retainImageBytes(from: nil, for: &node); item.schematic = sheet
            try LibraryPrimitive.node(node).store(in: &item, replacing: nil)
            try result.items.update(id, to: item)
        case let .insertObject(id,value,fonts,like):
            guard var item = result.items[id] else { throw .invalidArgument("Missing library item") }
            var value = try mapped(value, fonts: fonts, item: &item)
            if case var .node(node) = value, var sheet = item.schematic {
                try sheet.retainImageBytes(from: nil, for: &node); item.schematic = sheet; value = .node(node)
            }
            try value.store(in:&item,replacing:nil)
            // The appended track holds the table's last slot.
            if let like, case .track = value, let template = item.copiedPrimitives[.track(like)], let board = item.board,
               let new = TrackID(board.document, UInt32(board.tracks.slotCount - 1)) { item.copiedPrimitives[.track(new)] = template }
            try result.items.update(id,to:item)
        case let .insertOwned(id,node,owned,fonts):
            guard var item = result.items[id], var sheet = item.schematic, node.record != .component else { throw .invalidArgument("Not a symbol primitive") }
            guard case var .node(value) = try mapped(.node(node), fonts: fonts, item: &item) else { throw .invalidArgument("Not a symbol primitive") }
            if value.parent == nil { value.parent = sheet.drawingOrder.first }
            let owner = sheet.appendSymbolNode(value)
            for var child in owned { child.parent = owner; sheet.appendSymbolNode(child) }
            item.schematic = sheet; try result.items.update(id,to:item)
        case .convertObject(let id, let object, var node, let fonts):
            guard var item = result.items[id], var sheet = item.schematic else { throw .invalidArgument("Not a symbol") }
            try node.remapFonts(from: fonts, into: &item.fonts)
            try sheet.convert(object, to: node)
            item.copiedPrimitives[.node(object)] = nil; item.schematic = sheet
            try result.items.update(id, to: item)
        case let .replaceObject(id,object,value,fonts):
            guard var item = result.items[id] else { throw .invalidArgument("Missing library item") }
            var value = try mapped(value, fonts: fonts, item: &item)
            let previous: SchematicNode? = if case let .node(nodeID) = object { item.schematic?.nodes[nodeID] } else { nil }
            if case var .node(node) = value, var sheet = item.schematic {
                try sheet.retainImageBytes(from: previous, for: &node); item.schematic = sheet; value = .node(node)
            }
            try value.store(in:&item,replacing:object)
            if case let .node(nodeID) = object,let sheet = item.schematic,nodeID == sheet.drawingOrder.first,let node = sheet.nodes[nodeID],case let .component(_,_,reference) = node.content {
                if case let .component(_,_,oldReference) = previous?.content,reference != oldReference { item.name = reference }
                if node.properties["COMPONENTDESCRIPTION"] != previous?.properties["COMPONENTDESCRIPTION"] { item.description = node.properties["COMPONENTDESCRIPTION"] ?? "" }
            }
            try result.items.update(id,to:item)
        case let .replacePadStack(id,pad,stack):
            guard var item = result.items[id],var board = item.board,var row = board.pads[pad],let index = row.stack.map(Int.init),index < board.padStacks.count else { throw .invalidArgument("The pad has no per-layer stack") }
            guard board.padStacks[index] != stack else { break }
            let old = board.padStacks[index]
            func sizes(_ values: [Int64], _ previous: [Int64]) throws(CommandError) {
                for (i, value) in values.enumerated() where i >= previous.count || value != previous[i] {
                    guard value >= 0 else { throw .invalidArgument("Pad stack sizes must be nonnegative") }
                }
            }
            func radii(_ values: [UInt8], _ previous: [UInt8]) throws(CommandError) {
                for (i, value) in values.enumerated() where i >= previous.count || value != previous[i] {
                    guard value <= 100 else { throw .invalidArgument("Pad stack corner radius must be 0 to 100 %") }
                }
            }
            func shapes(_ values: [UInt8], _ previous: [UInt8], allowed: Set<UInt8>) throws(CommandError) {
                for (i, value) in values.enumerated() where i >= previous.count || value != previous[i] {
                    guard allowed.contains(value) else { throw .invalidArgument("Unsupported pad stack shape code") }
                }
            }
            try shapes([stack.holeShape], [old.holeShape], allowed: [0, 1, 2])
            try shapes(stack.innerShape, old.innerShape, allowed: [1, 2, 3, 9])
            try shapes(stack.alternativeShape, old.alternativeShape, allowed: [0, 1, 2, 3, 9])
            try sizes(stack.innerSizeX, old.innerSizeX); try sizes(stack.innerSizeY, old.innerSizeY)
            try sizes([stack.slotLength], [old.slotLength]); try radii(stack.cornerRadius, old.cornerRadius)
            for (i, entry) in stack.entries.enumerated() {
                let previous = i < old.entries.count ? old.entries[i] : nil
                try shapes([entry.shape], previous.map { [$0.shape] } ?? [], allowed: [1, 2, 3, 9])
                try sizes([entry.sizeX, entry.sizeY], previous.map { [$0.sizeX, $0.sizeY] } ?? [])
                try radii([entry.cornerRadius], previous.map { [$0.cornerRadius] } ?? [])
            }
            if board.pads.ids.contains(where: { $0 != pad && board.pads[$0]?.stack == row.stack }) {
                row.stack = UInt32(board.padStacks.count); board.padStacks.append(stack); try board.pads.update(pad,to:row)
            } else { board.padStacks[index] = stack }
            item.board = board; try result.items.update(id,to:item)
        case let .delete(id,objects):
            guard var item = result.items[id] else { throw .invalidArgument("Missing library item") }
            var deleted: Set<LibraryObjectID> = []
            for object in objects where deleted.insert(object).inserted {
                switch object {
                case let .node(id):
                    guard var sheet = item.schematic, let node = sheet.nodes[id], node.record != .component else { throw .invalidArgument("Missing node or component root deletion") }
                    guard !sheet.nodes.ids.contains(where: { sheet.nodes[$0]?.parent == id }) else { throw .refused(reason:"Delete owned children explicitly before their parent") }
                    try sheet.nodes.remove(id); sheet.drawingOrder.removeAll { $0 == id }; item.schematic = sheet
                case let .track(id): guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.tracks.remove(id)
                case let .arc(id): guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.arcs.remove(id)
                case let .pad(id): guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.pads.remove(id)
                case let .via(id): guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.vias.remove(id)
                case let .fill(id): guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.fills.remove(id)
                case let .region(id): guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.regions.remove(id)
                case let .text(id): guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.texts.remove(id)
                }
                item.copiedPrimitives[object] = nil
            }
            try result.items.update(id,to:item)
        }
        try result.validate(unchangedFrom:library)
        return result
    }
    private func mapped(_ value: LibraryPrimitive, fonts: [SchematicFont], item: inout EditableLibraryItem) throws(CommandError) -> LibraryPrimitive {
        // Every saved text stores a stroke font id (@25); an unspecified one is Altium's Default (1), so the model matches its read-back (B92).
        if case var .text(text) = value, text.strokeFont == nil { text.strokeFont = 1; return .text(text) }
        guard case var .node(node) = value else { return value }
        try node.remapFonts(from: fonts, into: &item.fonts)
        return .node(node)
    }
    private func transform(_ library: inout EditableLibrary, id: EditableLibraryItemID, objects: [LibraryObjectID], turns: Int?, pivot: SchematicPoint, mirror: Bool = false) throws(CommandError) {
        guard var item = library.items[id] else { throw .invalidArgument("Missing library item") }
        func add(_ a: Int64,_ b: Int64) throws(CommandError) -> Int64 {
            let r = a.addingReportingOverflow(b); guard !r.overflow else { throw .invalidArgument("Coordinate overflow") }; return r.partialValue
        }
        func point(_ x: Int64,_ y: Int64) throws(CommandError) -> (Int64,Int64) {
            if mirror {
                let a = x.subtractingReportingOverflow(pivot.x); guard !a.overflow, a.partialValue != .min else { throw .invalidArgument("Mirror overflow") }
                return (try add(pivot.x,-a.partialValue),y)
            }
            guard let turns else { return (try add(x,pivot.x),try add(y,pivot.y)) }
            let a = x.subtractingReportingOverflow(pivot.x), b = y.subtractingReportingOverflow(pivot.y)
            guard !a.overflow, !b.overflow, a.partialValue != .min, b.partialValue != .min else { throw .invalidArgument("Rotation overflow") }
            let x = a.partialValue, y = b.partialValue
            switch (turns % 4 + 4) % 4 {
            case 1: return (try add(pivot.x,-y),try add(pivot.y,x))
            case 2: return (try add(pivot.x,-x),try add(pivot.y,-y))
            case 3: return (try add(pivot.x,y),try add(pivot.y,-x))
            default: return (try add(pivot.x,x),try add(pivot.y,y))
            }
        }
        func angle(_ value: Double) -> Double { mirror ? reflected(value) : value + Double(turns ?? 0) * 90 }
        /// -`value` in [0, 360).
        func reflected(_ value: Double) -> Double { let r = (-value).truncatingRemainder(dividingBy:360); return r < 0 ? r + 360 : r + 0 }
        // Its own frame (large in Debug), popped before the item is stored and compared: cooperative threads have small stacks.
        func each(_ object: LibraryObjectID) throws(CommandError) {
            switch object {
            case let .node(nodeID):
                guard var sheet = item.schematic, var node = sheet.nodes[nodeID] else { throw .invalidArgument("Missing symbol node") }
                guard let record = node.record,[.image,.pin,.label,.bezier,.polyline,.polygon,.ellipse,.pie,.roundRectangle,.ellipticalArc,.arc,.line,.rectangle,.textFrame,.designator,.parameter].contains(record) else { throw .refused(reason:"This symbol record cannot be transformed safely") }
                try node.transform(mirror ? .mirror(axis:pivot.x) : turns.map { .rotate(quarterTurns:$0,pivot:pivot) } ?? .move(dx:pivot.x,dy:pivot.y))
                try sheet.nodes.update(nodeID,to:node); item.schematic = sheet
            case let .track(id):
                guard var b = item.board, var row = b.tracks[id] else { throw .invalidArgument("Missing track") }
                (row.startX,row.startY) = try point(row.startX,row.startY); (row.endX,row.endY) = try point(row.endX,row.endY)
                try b.tracks.update(id,to:row); item.board = b
            case let .arc(id):
                guard var b = item.board, var row = b.arcs[id] else { throw .invalidArgument("Missing arc") }
                (row.centerX,row.centerY) = try point(row.centerX,row.centerY)
                if !mirror { row.startAngle = angle(row.startAngle); row.endAngle = angle(row.endAngle) }
                else if row.endAngle - row.startAngle < 360 {
                    // The counter-clockwise sweep reflected (a full circle keeps it); an end of 0 is written 360, as stored.
                    let end = reflected(row.startAngle - 180); (row.startAngle,row.endAngle) = (reflected(row.endAngle - 180),end == 0 ? 360 : end)
                }
                try b.arcs.update(id,to:row); item.board = b
            case let .pad(id):
                guard var b = item.board, var row = b.pads[id] else { throw .invalidArgument("Missing pad") }
                // ponytail: a per-layer stack can hold offsets and shapes in the pad's frame that a mirror would have to flip.
                if mirror, row.stack != nil { throw .refused(reason:"Pads with per-layer data cannot be mirrored on the canvas yet.") }
                (row.x,row.y) = try point(row.x,row.y); row.rotation = angle(row.rotation); try b.pads.update(id,to:row); item.board = b
            case let .via(id):
                // Round: a rotation only moves the centre.
                guard item.board != nil, var row = item.board!.vias[id] else { throw .invalidArgument("Missing via") }
                (row.x,row.y) = try point(row.x,row.y); try item.board!.vias.update(id,to:row)
            case let .fill(id):
                guard var b = item.board, var row = b.fills[id] else { throw .invalidArgument("Missing fill") }
                // The fill rectangle is unrotated source geometry; rotating both corners and its angle rotates twice.
                if let turns {
                    let cx = row.x1 / 2 + row.x2 / 2 + (row.x1 % 2 + row.x2 % 2) / 2, cy = row.y1 / 2 + row.y2 / 2 + (row.y1 % 2 + row.y2 % 2) / 2
                    guard (row.x1 % 2 + row.x2 % 2) % 2 == 0, (row.y1 % 2 + row.y2 % 2) % 2 == 0 else { throw .refused(reason:"Fill has a half-tick rotation centre") }
                    let p = try point(cx,cy), dx = p.0.subtractingReportingOverflow(cx), dy = p.1.subtractingReportingOverflow(cy)
                    guard !dx.overflow,!dy.overflow else { throw .invalidArgument("Fill rotation overflow") }
                    row.x1 = try add(row.x1,dx.partialValue); row.x2 = try add(row.x2,dx.partialValue); row.y1 = try add(row.y1,dy.partialValue); row.y2 = try add(row.y2,dy.partialValue); row.rotation += Double(turns)*90
                } else if mirror { (row.x1,row.x2) = (try point(row.x2,0).0,try point(row.x1,0).0); row.rotation = angle(row.rotation) }
                else { (row.x1,row.y1) = try point(row.x1,row.y1); (row.x2,row.y2) = try point(row.x2,row.y2) }
                try b.fills.update(id,to:row); item.board = b
            case let .text(id):
                guard var b = item.board, var row = b.texts[id] else { throw .invalidArgument("Missing text") }
                (row.x,row.y) = try point(row.x,row.y); row.rotation = angle(row.rotation); if mirror { row.mirrored.toggle() }
                try b.texts.update(id,to:row); item.board = b
            case let .region(id):
                guard var b = item.board, var row = b.regions[id], row.contours.upperBound <= UInt32(b.contours.count) else { throw .invalidArgument("Missing region or contour") }
                var outlines: [[ContourPoint]] = []
                for contour in row.contours {
                    var moved: [ContourPoint] = []
                    for p in b.contours[contour] {
                        func fixedAdd(_ x: Int128,_ y: Int128) throws(CommandError) -> Int128 {
                            let r = x.addingReportingOverflow(y); guard !r.overflow else { throw .invalidArgument("Fractional transform overflow") }; return r.partialValue
                        }
                        func negative(_ x: Int128) throws(CommandError) -> Int128 {
                            guard x != .min else { throw .invalidArgument("Fractional rotation overflow") }; return -x
                        }
                        var x = p.x, y = p.y
                        if mirror { let px = Int128(pivot.x)<<64; x.fixed = try fixedAdd(px,negative(fixedAdd(x.fixed,negative(px)))) }
                        else if let turns {
                            let px = Int128(pivot.x)<<64, py = Int128(pivot.y)<<64
                            let a = x.fixed.subtractingReportingOverflow(px),b = y.fixed.subtractingReportingOverflow(py)
                            guard !a.overflow,!b.overflow else { throw .invalidArgument("Fractional rotation overflow") }
                            switch (turns%4+4)%4 {
                            case 1: x.fixed = try fixedAdd(px,negative(b.partialValue)); y.fixed = try fixedAdd(py,a.partialValue)
                            case 2: x.fixed = try fixedAdd(px,negative(a.partialValue)); y.fixed = try fixedAdd(py,negative(b.partialValue))
                            case 3: x.fixed = try fixedAdd(px,b.partialValue); y.fixed = try fixedAdd(py,negative(a.partialValue))
                            default: break
                            }
                        } else { x.fixed = try fixedAdd(x.fixed,Int128(pivot.x)<<64); y.fixed = try fixedAdd(y.fixed,Int128(pivot.y)<<64) }
                        moved.append(ContourPoint(x:x,y:y))
                    }
                    outlines.append(moved)
                }
                let first = UInt32(b.contours.count)
                for outline in outlines { _ = b.contours.append(outline) }
                row.contours = first..<UInt32(b.contours.count); try b.regions.update(id,to:row); item.board = b
            }
        }
        for object in Set(objects) { try each(object) }
        try library.items.update(id,to:item)
    }
}

/// A rigid change of one symbol or sheet record (library and sheet commands): moved, turned counterclockwise about a pivot, or
/// mirrored across the vertical line `x = axis` (Altium X; Y is that mirror and a half turn).
public enum SchematicTransform: Sendable {
    case move(dx: Int64, dy: Int64)
    case rotate(quarterTurns: Int, pivot: SchematicPoint)
    case mirror(axis: Int64)
}

extension SchematicNode {
    /// This record transformed; its owned records (a part's pins, graphics and texts) are transformed apart. A sheet or harness
    /// entry follows its box's edge and a polyline's location is unused: both stay. Text stays readable (`SchematicScene`):
    /// mirrored, its justification mirrors along its line when horizontal, across it when vertical. A part's `ORIENTATION` and
    /// `ISMIRRORED` describe its pins' and graphics' transform from the library, turn first, then mirror (B1813: corpus parts at
    /// orientation 1 and 3: 177 of 180 mirrored ones read so, none the other way), so a mirror keeps `ORIENTATION` and a turn of a mirrored part counts back.
    public mutating func transform(_ t: SchematicTransform) throws(CommandError) {
        guard let record else { throw .refused(reason:"An unknown record cannot be transformed safely") }
        func add(_ a: Int64,_ b: Int64) throws(CommandError) -> Int64 {
            let r = a.addingReportingOverflow(b); guard !r.overflow else { throw .invalidArgument("Coordinate overflow") }; return r.partialValue
        }
        func point(_ p: SchematicPoint) throws(CommandError) -> SchematicPoint {
            switch t {
            case let .move(dx,dy): return .init(x:try add(p.x,dx),y:try add(p.y,dy))
            case let .mirror(axis):
                let a = p.x.subtractingReportingOverflow(axis); guard !a.overflow,a.partialValue != .min else { throw .invalidArgument("Mirror overflow") }
                return .init(x:try add(axis,-a.partialValue),y:p.y)
            case let .rotate(turns,pivot):
                let a = p.x.subtractingReportingOverflow(pivot.x), b = p.y.subtractingReportingOverflow(pivot.y)
                guard !a.overflow, !b.overflow, a.partialValue != .min, b.partialValue != .min else { throw .invalidArgument("Rotation overflow") }
                let x = a.partialValue, y = b.partialValue
                switch (turns % 4 + 4) % 4 {
                case 1: return .init(x:try add(pivot.x,-y),y:try add(pivot.y,x))
                case 2: return .init(x:try add(pivot.x,-x),y:try add(pivot.y,-y))
                case 3: return .init(x:try add(pivot.x,y),y:try add(pivot.y,-x))
                default: return .init(x:try add(pivot.x,x),y:try add(pivot.y,y))
                }
            }
        }
        var raw = 0, mirror = false, moving = false
        switch t { case .move: moving = true; case let .rotate(turns,_): raw = turns; case .mirror: mirror = true }
        let turns = (raw % 4 + 4) % 4
        /// A direction (0 right, 1 up, 2 left, 3 down) transformed.
        func turned(_ o: Int) -> Int { mirror ? (o % 2 == 0 ? (6 - o) % 4 : o) : (o + turns) % 4 }
        let geometryFree: Set<SchematicRecord> = [.sheet,.template,.implementationList,.implementation,.mapDefinerList,.mapDefiner,.implementationParameters,.objectDefinition]
        guard !geometryFree.contains(record) else { throw .refused(reason:"This record has no geometry of its own") }
        if [.sheetEntry,.harnessEntry].contains(record) {
            guard moving else { throw .refused(reason:"Entries follow their box") }; return
        }
        let source = location
        if ![.bezier,.polyline,.polygon,.wire,.bus,.signalHarness,.blanket].contains(record) { location = try point(location) }
        switch content {
        case let .path(points,closed):
            var moved: [SchematicPoint] = []
            for source in points { moved.append(try point(source)) }
            content = .path(moved,closed:closed)
            if record == .blanket { fitBlanketBounds() }
        case let .rectangle(corner):
            guard moving || ![.sheetSymbol,.harnessConnector].contains(record) else { throw .refused(reason:"Sheet symbols and harness connectors cannot be rotated or mirrored") }
            let p = try point(corner)
            content = .rectangle(p)
            // A text frame or note wraps at its right edge and a round rectangle's radii follow its sides: kept bottom-left to
            // top-right, the radii swapped by a quarter turn.
            if [.textFrame,.note,.roundRectangle].contains(record),!moving {
                let (a,b) = (location,p)
                location = .init(x:min(a.x,b.x),y:min(a.y,b.y)); content = .rectangle(.init(x:max(a.x,b.x),y:max(a.y,b.y)))
                if record == .roundRectangle,turns % 2 != 0 { (self[coordinate:"CORNERXRADIUS"],self[coordinate:"CORNERYRADIUS"]) = (self[coordinate:"CORNERYRADIUS"],self[coordinate:"CORNERXRADIUS"]) }
            }
        case let .image(corner):
            // The picture turns and mirrors (mirror first, as `SchematicScene` draws it) in its unturned box, whose centre follows.
            // ponytail: a box with sides of unlike parity rounds its turned centre by half a tick.
            let p = try point(corner)
            guard !moving else { content = .image(corner:p); break }
            let (w,h) = (abs(corner.x &- source.x),abs(corner.y &- source.y)), shift = turns % 2 == 0 ? 0 : (h &- w) / 2
            location = .init(x:try add(min(location.x,p.x),shift),y:try add(min(location.y,p.y),-shift))
            content = .image(corner:.init(x:try add(location.x,w),y:try add(location.y,h)))
            if mirror { orientation = (4 - orientation % 4) % 4; mirrored.toggle() } else { orientation = (orientation + turns) % 4 }
        case let .arc(x,y,start,end):
            // Mirrored, the sweep runs back from 180 degrees minus the end (a full circle stays whole); an elliptical arc turned
            // a quarter swaps its radii (each point's angle, polar or parametric, gains 90 degrees).
            if mirror { let s = (180 - end).truncatingRemainder(dividingBy:360); let from = s < 0 ? s + 360 : s + 0; content = .arc(radiusX:x,radiusY:y,start:from,end:from + (end - start)) }
            else { content = .arc(radiusX:turns % 2 == 0 ? x : y,radiusY:turns % 2 == 0 ? y : x,start:start + Double(raw) * 90,end:end + Double(raw) * 90) }
        case let .ellipse(x,y): if turns % 2 != 0 { content = .ellipse(radiusX:y,radiusY:x) }
        case let .pin(length,conglomerate,name,designator):
            content = .pin(length:length,conglomerate:(conglomerate & ~3) | turned(conglomerate & 3),name:name,designator:designator)
        case .text:
            if mirror, (0...8).contains(justification) { let (row,column) = (justification / 3,justification % 3); justification = orientation % 2 == 0 ? row * 3 + 2 - column : (2 - row) * 3 + column }
            else { orientation = (orientation + turns) % 4 }
        case .power: orientation = turned(orientation)
        case let .port(name,width,height,style):
            guard (0...7).contains(style) else { throw .refused(reason:"Unknown port style") }
            // Horizontal ports run +X from their left end, vertical ones -Y from their top end; each turn swaps the axis.
            let vertical = style >= 4, near = source, far = vertical ? SchematicPoint(x:near.x,y:near.y &- width) : SchematicPoint(x:near.x &+ width,y:near.y)
            var s = style, end = near
            if mirror { if !vertical { end = far; s = [0,2,1,3][s] } }
            else if turns != 0 {
                end = (vertical ? [near,near,far,far] : [near,far,far,near])[turns]
                for _ in 0..<turns { s = s < 4 ? [4,6,5,7][s] : s - 4 }
            }
            location = try point(end); content = .port(name:name,width:width,height:height,style:s)
        case .component:
            if mirror { mirrored.toggle() } else { orientation = ((mirrored ? orientation - turns : orientation + turns) % 4 + 4) % 4 }
        case .junction: break
        case .container,.unsupported:
            guard [.parameterSet,.noERC,.ieeeSymbol].contains(record) else { throw .refused(reason:"This record cannot be transformed safely") }
            // An IEEE glyph mirrors like a part (`ISMIRRORED`, mirror first).
            if mirror, record == .ieeeSymbol { orientation = (4 - orientation % 4) % 4; mirrored.toggle() } else { orientation = turned(orientation) }
        case .sheet: throw .refused(reason:"The sheet does not move")
        }
    }
}
