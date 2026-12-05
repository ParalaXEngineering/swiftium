import Synchronization
import SwiftiumDerived
import SwiftiumModel

/// A compiled project with its provenance (wiki Editor-roadmap 1): the exact inputs it was built from and an identity. What
/// a compile hands out (net keys, sheet instance and component indices, probe tiles) belongs to that compile: a holder keeps
/// the `id` it got them from and, once a newer compile is published (`isCurrent` false), resolves them again in it (net keys
/// by `CompiledProject.netName`, components by unique ID or designator). Indices never leave the compile they index.
public struct CompiledSnapshot: Sendable {
    /// One compile: the same value for a cached compile of unchanged inputs, a new one for every build. Process-unique.
    public struct ID: Hashable, Sendable, CustomStringConvertible {
        let rawValue: UInt64
        private static let next = Atomic<UInt64>(1)
        static func make() -> ID { ID(rawValue: next.add(1, ordering: .relaxed).oldValue) }
        public var description: String { "compile \(rawValue)" }
    }
    /// A document as compiled: its path, the identity its objects carry and its publication token, retained on eviction.
    public struct Input: Hashable, Sendable {
        public let path: String
        public let document: DocumentID
        public let version: VersionToken
        /// How cache keys name it.
        var key: String { "\(document.rawValue).\(version)" }
    }
    public let id: ID
    /// The sheets in project order, then the main binary PCB when there is one.
    public let sheets: [Input]
    public let pcb: Input?
    /// The project file, fixed for the session's lifetime: a fingerprint of its bytes (`count:hash`).
    public let project: String
    /// The harness definition files read, each `path:count:hash` (a changed file is another compile).
    public let harnesses: [String]
    /// The variant compiled for (nil is Base).
    public let variant: String?
    public internal(set) var compiled: CompiledProject

    /// Whether something recorded from compile `id` (nil: from none) belongs to this compile; cheap, an integer compare.
    public func isCurrent(_ id: ID?) -> Bool { id == self.id }
}
