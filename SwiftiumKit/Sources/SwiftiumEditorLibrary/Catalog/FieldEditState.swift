/// The text of a commit-on-blur field and whether the user typed in it. `edited` is set only by `typed`; every programmatic text change
/// (follow the value, reset after a failed commit, appear) clears it, so a Multiple field is never cleared for all records by accident.
public struct FieldEditState: Equatable, Sendable {
    public private(set) var text = ""
    public private(set) var edited = false
    public init() {}
    public mutating func typed(_ new: String) { text = new; edited = true }
    public mutating func follow(_ value: String) { text = value; edited = false }
    public mutating func committed() { edited = false }
    /// A Multiple field shows empty text like a cleared one: only a user edit (even back to empty) is sent.
    public func shouldCommit(value: String, multiple: Bool) -> Bool { text != value || (multiple && edited) }
}
