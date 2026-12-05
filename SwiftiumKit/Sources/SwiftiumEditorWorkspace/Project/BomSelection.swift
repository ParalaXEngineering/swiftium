import Observation

/// Keep selection observations out of EditorShell's navigator and document content.
@MainActor @Observable public final class BomSelection {
    public var ids: Set<Int> = []
    public init() {}
}
