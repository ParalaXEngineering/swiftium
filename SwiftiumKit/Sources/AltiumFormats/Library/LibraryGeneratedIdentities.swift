import Foundation
import Synchronization
import SwiftiumModel

/// Reservations belong to the open archive, so capability checks and undo branches never regenerate or reuse them.
final class LibraryGeneratedIdentities: Sendable {
    private struct Key: Hashable, Sendable { let document: DocumentID; let kind: UInt8; let slot: UInt32 }
    private struct State: Sendable {
        var guids: [Key:Data] = [:], uids: [Key:String] = [:]
        var usedGUIDs: Set<Data> = []
        var usedUIDs: [DocumentID:Set<String>] = [:]
    }
    private let state = Mutex(State())
    func reservedGUID(document: DocumentID,kind: UInt8,slot: UInt32) -> Data? {
        state.withLock { $0.guids[Key(document:document,kind:kind,slot:slot)] }
    }
    func reservedUID(document: DocumentID,kind: UInt8,slot: UInt32) -> String? {
        state.withLock { $0.uids[Key(document:document,kind:kind,slot:slot)] }
    }
    func guid(document: DocumentID,kind: UInt8,slot: UInt32,existing: Set<Data>) -> Data {
        state.withLock { state in
            let key = Key(document:document,kind:kind,slot:slot)
            if let identity = state.guids[key] { return identity }
            var bytes: Data
            repeat {
                var uuid = UUID().uuid
                let network = withUnsafeBytes(of:&uuid) { Array($0) }
                bytes = Data([3,2,1,0,5,4,7,6,8,9,10,11,12,13,14,15].map { network[$0] })
            } while existing.contains(bytes) || state.usedGUIDs.contains(bytes)
            state.usedGUIDs.insert(bytes); state.guids[key] = bytes; return bytes
        }
    }
    func uid(document: DocumentID,kind: UInt8,slot: UInt32,existing: Set<String>) -> String {
        state.withLock { state in
            let key = Key(document:document,kind:kind,slot:slot)
            if let identity = state.uids[key] { return identity }
            let value = SchematicNode.newUniqueID(avoiding:existing.union(state.usedUIDs[document,default:[]]))
            state.usedUIDs[document,default:[]].insert(value); state.uids[key] = value; return value
        }
    }
}
