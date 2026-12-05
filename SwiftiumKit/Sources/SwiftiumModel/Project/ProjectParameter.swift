import Foundation

public struct ProjectParameter: Codable, Equatable, Sendable {
    public var name, value: String
    /// Original section identity keeps unknown per-parameter metadata through a rename.
    public var section: String?
    public init(name: String, value: String = "", section: String? = nil) {
        self.name = name; self.value = value; self.section = section
    }
    /// Project-level special strings observed in the owner's A4ParalaX template; no template artwork or values.
    public static let defaults = ["PRJ_Revision", "ProjectName", "Author", "CheckedBy", "PRJ_Status"].map { Self(name: $0) }
}
