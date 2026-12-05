public struct VariantHistory {
    public var dirty = false
    public var undoCount = 0, redoCount = 0
    public init(dirty: Bool = false, undoCount: Int = 0, redoCount: Int = 0) { self.dirty = dirty; self.undoCount = undoCount; self.redoCount = redoCount }
}
