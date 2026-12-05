import SwiftiumDerived

/// One channel copy of a sheet placed several times: its compiled instance's unique-ID path and its channel letter.
public struct SheetCopy: Hashable, Sendable, Codable {
    public let path: String
    public let letter: String
    /// Nil for an instance that is no channel copy.
    public init?(_ instance: CompiledProject.SheetInstance) {
        guard let channel = instance.channel else { return nil }
        path = instance.path; letter = CompiledProject.alpha(channel)
    }
}
