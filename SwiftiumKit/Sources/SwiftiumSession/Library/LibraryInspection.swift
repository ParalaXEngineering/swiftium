import Foundation
import AltiumFormats
import SwiftiumModel

public struct LibraryInspection: Codable, Sendable {
    public let document: DocumentID
    public let version: VersionToken
    public let kind: EditableLibrary.Kind
    public let dirty, saving: Bool
    public let undoCount, redoCount, historyBytes, trimmedHistory: Int
    public let items: [LibraryItemInspection]
}
public struct LibraryItemInspection: Codable, Sendable {
    public let id: EditableLibraryItemID
    public let name, description: String
    public let storage: String?
    public let problems: [String]
    public let issue: String?
    public let objects: [LibraryObjectInspection]
    public let component: SchLibComponent?
    public let footprint: FootprintProperties?
    public let bodies: [FootprintBodyInspection]
}
public struct FootprintBodyInspection: Codable, Sendable {
    public let slot: UInt32
    public let modelID, name: String
    public let placement: FootprintBodyPlacement
}
public struct LibraryObjectInspection: Codable, Sendable {
    public let id: LibraryObjectID
    public let value: LibraryPrimitive?
    public let issue: String?
}
extension LibraryEditingSession {
    public func inspect() async -> LibraryInspection {
        let state = await state(), model = state.library
        let items = model.order.map { id -> LibraryItemInspection in
            let item = model.items[id]!
            var objects: [LibraryObjectInspection] = []
            if let sheet = item.schematic { for nodeID in sheet.drawingOrder { objects.append(.init(id:.node(nodeID),value:.node(sheet.nodes[nodeID]!),issue:nil)) } }
            if let board = item.board {
                for id in board.tracks.ids { objects.append(.init(id:.track(id),value:.track(board.tracks[id]!),issue:nil)) }
                for id in board.arcs.ids { objects.append(.init(id:.arc(id),value:.arc(board.arcs[id]!),issue:nil)) }
                for id in board.pads.ids { objects.append(.init(id:.pad(id),value:.pad(board.pads[id]!),issue:nil)) }
                for id in board.vias.ids { objects.append(.init(id:.via(id),value:.via(board.vias[id]!),issue:nil)) }
                for id in board.fills.ids { objects.append(.init(id:.fill(id),value:.fill(board.fills[id]!),issue:nil)) }
                for id in board.texts.ids { objects.append(.init(id:.text(id),value:.text(board.texts[id]!),issue:nil)) }
                for id in board.regions.ids {
                    let region = board.regions[id]!
                    let contours = region.contours.map { Array(board.contours[$0]) }
                    let exact = contours.flatMap { $0 }.allSatisfy { $0.x.fraction == 0 && $0.y.fraction == 0 }
                    let points = contours.map { $0.map { SchematicPoint(x:$0.x.whole,y:$0.y.whole) } }
                    let value: LibraryPrimitive? = exact ? .region(header:region.header,kind:region.kind,outline:points.first ?? [],holes:Array(points.dropFirst())) : nil
                    objects.append(.init(id:.region(id),value:value,issue:exact ? nil : "Fractional contour retained; use typed Board.contours for exact field edits"))
                }
            }
            return .init(id:id,name:item.name,description:item.description,storage:item.storageIsPresent ? item.storage : nil,problems:item.problems,issue:item.issue,objects:objects,component:try? SchLibComponent(item),footprint:item.board.map { _ in .init(name:item.name,description:item.description,height:item.height) },bodies:item.stepBodies.keys.sorted().map { slot in let body = item.stepBodies[slot]!; return .init(slot:slot,modelID:body.modelID,name:body.name,placement:body.placement) })
        }
        return .init(document:model.document,version:state.version,kind:model.kind,dirty:state.dirty,saving:state.saving,undoCount:state.undoCount,redoCount:state.redoCount,historyBytes:state.historyBytes,trimmedHistory:state.trimmedHistory,items:items)
    }
    public func newItemDraft(named name: String) async throws -> EditableLibraryItem {
        let model = await current.document
        return try archiveNewItem(named:name,in:model)
    }
}
