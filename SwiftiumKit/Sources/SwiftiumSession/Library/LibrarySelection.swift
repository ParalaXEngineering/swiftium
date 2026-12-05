import Foundation
import SwiftiumModel

/// An owned clipboard snapshot; source sessions may close before it is pasted.
public struct LibrarySelection: Sendable {
    public let item: EditableLibraryItem
    public let objects: [LibraryObjectID]
    public let anchor: SchematicPoint
    public let kind: EditableLibrary.Kind

    public init(library: EditableLibrary, item id: EditableLibraryItemID, objects: [LibraryObjectID], source: EditableLibraryItem? = nil) throws(CommandError) {
        guard let item = library.items[id], item.issue == nil, !objects.isEmpty else { throw .invalidArgument("Select supported library primitives") }
        self.item = source ?? item; kind = library.kind
        var selected = Set(objects)
        if let sheet = item.schematic {
            for object in objects {
                guard case let .node(id) = object, let node = sheet.nodes[id], node.record != .component else { throw .invalidArgument("Select symbol primitives, excluding the component root") }
            }
            var changed = true
            while changed {
                changed = false
                for id in sheet.drawingOrder where sheet.nodes[id]?.parent.map({ selected.contains(.node($0)) }) == true {
                    if selected.insert(.node(id)).inserted { changed = true }
                }
            }
            self.objects = sheet.drawingOrder.map(LibraryObjectID.node).filter(selected.contains)
        } else if let board = item.board {
            let ordered = board.tracks.ids.map(LibraryObjectID.track) + board.arcs.ids.map(LibraryObjectID.arc)
                + board.pads.ids.map(LibraryObjectID.pad) + board.vias.ids.map(LibraryObjectID.via)
                + board.fills.ids.map(LibraryObjectID.fill) + board.texts.ids.map(LibraryObjectID.text)
                + board.regions.ids.map(LibraryObjectID.region)
            self.objects = ordered.filter(selected.contains)
            guard Set(self.objects) == selected else { throw .invalidArgument("Missing footprint primitive") }
        } else { throw .invalidArgument("Library item has no geometry") }
        for object in self.objects {
            let record: SourceRecord?
            switch object {
            case let .node(id): record = item.schematic?.nodes.source(of: id)
            case let .track(id): record = item.board?.tracks.source(of: id)
            case let .arc(id): record = item.board?.arcs.source(of: id)
            case let .pad(id): record = item.board?.pads.source(of: id)
            case let .via(id): record = item.board?.vias.source(of: id)
            case let .fill(id): record = item.board?.fills.source(of: id)
            case let .region(id): record = item.board?.regions.source(of: id)
            case let .text(id): record = item.board?.texts.source(of: id)
            }
            guard record?.isGenerated != false || self.item.copiedPrimitives[object] != nil else {
                throw .refused(reason: "Imported primitives need the library session's preserving clipboard snapshot")
            }
        }
        guard let first = self.objects.first else { throw .invalidArgument("Nothing selected") }
        switch first {
        case let .node(id):
            guard let node = item.schematic?.nodes[id] else { throw .invalidArgument("Missing symbol primitive") }
            if case let .path(points, _) = node.content { anchor = points.first ?? node.location } else { anchor = node.location }
        case let .track(id): guard let row = item.board?.tracks[id] else { throw .invalidArgument("Missing track") }; anchor = .init(x: row.startX, y: row.startY)
        case let .arc(id): guard let row = item.board?.arcs[id] else { throw .invalidArgument("Missing arc") }; anchor = .init(x: row.centerX, y: row.centerY)
        case let .pad(id): guard let row = item.board?.pads[id] else { throw .invalidArgument("Missing pad") }; anchor = .init(x: row.x, y: row.y)
        case let .via(id): guard let row = item.board?.vias[id] else { throw .invalidArgument("Missing via") }; anchor = .init(x: row.x, y: row.y)
        case let .fill(id): guard let row = item.board?.fills[id] else { throw .invalidArgument("Missing fill") }; anchor = .init(x: row.x1, y: row.y1)
        case let .text(id): guard let row = item.board?.texts[id] else { throw .invalidArgument("Missing text") }; anchor = .init(x: row.x, y: row.y)
        case let .region(id):
            guard let board = item.board, let row = board.regions[id], row.contours.upperBound <= board.contours.count, let contour = row.contours.first, let point = board.contours[contour].first else { throw .invalidArgument("Missing region contour") }
            anchor = .init(x: point.x.whole, y: point.y.whole)
        }
    }

    /// All insertions and the translation form one session transaction.
    public func placing(in library: EditableLibrary, item id: EditableLibraryItemID, at point: SchematicPoint, grid: Double = 1_000_000, part: Int = 1, displayMode: Int = 0) throws(CommandError) -> [LibraryEdit] {
        guard kind == library.kind, var target = library.items[id], target.issue == nil else { throw .invalidArgument("Paste needs a library of the same kind") }
        guard grid.isFinite, grid >= 1, grid <= 100_000_000 else { throw .invalidArgument("Invalid snap grid") }
        func snapped(_ n: Int64) throws(CommandError) -> Int64 {
            let result = (Double(n) / grid).rounded() * grid
            guard result.isFinite, abs(result) < 1e15 else { throw .invalidArgument("Drawing extent overflow") }
            return Int64(result.rounded())
        }
        let x = try snapped(point.x).subtractingReportingOverflow(anchor.x), y = try snapped(point.y).subtractingReportingOverflow(anchor.y)
        guard !x.overflow, !y.overflow else { throw .invalidArgument("Drawing extent overflow") }
        if x.partialValue != 0 || y.partialValue != 0 {
            for object in objects {
                if item.copiedPrimitives[object]?.auxiliary.keys.contains(where: {
                    let family = $0.lowercased().replacingOccurrences(of: "/data", with: "")
                    return ["customshapes", "custommaskshapes", "cornerradiuschamfer", "sharedunion"].contains(family)
                }) == true { throw .refused(reason: "A copied primitive owns custom shape or union geometry that cannot be translated safely") }
            }
        }
        var added: [LibraryObjectID] = []
        if let source = item.schematic, var sheet = target.schematic {
            var images = source
            images.drawingOrder = objects.compactMap { if case let .node(id) = $0 { id } else { nil } }
            images = try sheet.separatingImageNames(in: images)
            try sheet.importImages(from: images)
            var map: [SchematicNodeID:SchematicNodeID] = [:]
            var used = Set(sheet.nodes.ids.compactMap { sheet.nodes[$0]?.properties["UNIQUEID"] })
            used.formUnion(source.nodes.ids.compactMap { source.nodes[$0]?.properties["UNIQUEID"] })
            for object in objects {
                guard case let .node(old) = object, var node = images.nodes[old], let record = node.record,
                      [.image,.pin,.label,.bezier,.polyline,.polygon,.ellipse,.pie,.roundRectangle,.ellipticalArc,.arc,.line,.rectangle,.textFrame,.designator,.parameter].contains(record) else { throw .refused(reason: "This symbol record cannot be copied safely") }
                // Binary pins have no native UNIQUEID field.
                if record != .image, record != .pin || item.copiedPrimitives[object]?.bytes.dropFirst(3).first == 0 {
                    node.properties["UNIQUEID"] = SchematicNode.newUniqueID(avoiding: used); used.insert(node.properties["UNIQUEID"]!)
                }
                node.properties["INDEXINSHEET"] = nil
                node.part = part; node.displayMode = displayMode
                node.properties["OWNERPARTID"] = String(part); node.properties["OWNERPARTDISPLAYMODE"] = String(displayMode)
                guard (node.properties["OBJECTDEFINITIONID"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw .refused(reason: "A custom symbol object definition cannot be copied safely") }
                func mappedFont(_ old: Int) throws(CommandError) -> Int {
                    guard old > 0, old <= item.fonts.count else { throw .refused(reason: "A copied symbol refers to a missing font") }
                    let font = item.fonts[old - 1]
                    if let index = target.fonts.firstIndex(of: font) { return index + 1 }
                    target.fonts.append(font); return target.fonts.count
                }
                // Binary pins keep a synthetic font; their actual fonts live in PinTextData.
                let binaryPin = record == .pin && item.copiedPrimitives[object]?.bytes.dropFirst(3).first != 0
                if !binaryPin, !item.fonts.isEmpty { node.font = try mappedFont(node.font) }
                for key in ["NAME_CUSTOMFONTID", "DESIGNATOR_CUSTOMFONTID"] {
                    if let raw = node.properties[key], let font = Int(raw), font > 0 { node.properties[key] = String(try mappedFont(font)) }
                }
                let new = sheet.appendSymbolNode(node); map[old] = new; added.append(.node(new))
            }
            for (old, new) in map {
                var node = sheet.nodes[new]!
                node.parent = source.nodes[old]?.parent.flatMap { map[$0] } ?? sheet.drawingOrder.first
                try sheet.nodes.update(new, to: node)
            }
            target.schematic = sheet
        } else if let source = item.board, var board = target.board {
            for object in objects {
                switch object {
                case let .track(id): guard let row = source.tracks[id] else { throw .invalidArgument("Missing track") }; added.append(.track(board.tracks.append(row)))
                case let .arc(id): guard let row = source.arcs[id] else { throw .invalidArgument("Missing arc") }; added.append(.arc(board.arcs.append(row)))
                case let .pad(id):
                    guard var row = source.pads[id] else { throw .invalidArgument("Missing pad") }
                    if let stack = row.stack { guard Int(stack) < source.padStacks.count else { throw .invalidArgument("Missing pad stack") }; row.stack = UInt32(board.padStacks.count); board.padStacks.append(source.padStacks[Int(stack)]) }
                    added.append(.pad(board.pads.append(row)))
                case let .via(id): guard let row = source.vias[id] else { throw .invalidArgument("Missing via") }; added.append(.via(board.vias.append(row)))
                case let .fill(id): guard let row = source.fills[id] else { throw .invalidArgument("Missing fill") }; added.append(.fill(board.fills.append(row)))
                case let .text(id): guard let row = source.texts[id] else { throw .invalidArgument("Missing text") }; added.append(.text(board.texts.append(row)))
                case let .region(id):
                    guard var row = source.regions[id], row.contours.upperBound <= source.contours.count else { throw .invalidArgument("Missing region") }
                    let start = UInt32(board.contours.count)
                    for index in row.contours { _ = board.contours.append(Array(source.contours[index])) }
                    row.contours = start..<UInt32(board.contours.count); added.append(.region(board.regions.append(row)))
                default: throw .invalidArgument("Primitive kind does not match footprint")
                }
            }
            target.board = board
        } else { throw .invalidArgument("Primitive kind does not match destination") }
        for (old, new) in zip(objects, added) {
            if let template = item.copiedPrimitives[old] { target.copiedPrimitives[new] = template }
            if let fonts = item.copiedPCBFonts[old] { target.copiedPCBFonts[new] = fonts }
        }
        return [.replace(id, target), .move(id, added, dx: x.partialValue, dy: y.partialValue)]
    }
}

extension EditingState where Document == EditableLibrary {
    public func copySelection(item: EditableLibraryItemID, objects: [LibraryObjectID]) throws(CommandError) -> LibrarySelection {
        try LibrarySelection(library: document, item: item, objects: objects)
    }
}
