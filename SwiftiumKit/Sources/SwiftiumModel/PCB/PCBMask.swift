/// Saved mask values; mode 2 is manual, 0/1 use a scoped rule.
public struct PCBMaskSettings: Hashable, Codable, Sendable {
    public var solder, paste: Int64
    public var solderMode, pasteMode: UInt8
    public var fromHole: Bool?
    public var bottomSolder: Int64?
    /// Vias6 @241 as saved. Set: the bottom uses `bottomSolder` (Altium 26.1.1, Einsy); clear: both values agree in the corpus.
    public var linked: Bool?
    public init(solder: Int64 = 0, paste: Int64 = 0, solderMode: UInt8 = 1, pasteMode: UInt8 = 1,
                fromHole: Bool? = nil, bottomSolder: Int64? = nil, linked: Bool? = nil) {
        self.solder = solder; self.paste = paste; self.solderMode = solderMode; self.pasteMode = pasteMode
        self.fromHole = fromHole; self.bottomSolder = bottomSolder; self.linked = linked
    }
}

/// Read-only ExtendedPrimitiveInformation/Mask record, keyed by kind and source slot on Board.
public struct PCBPrimitiveMask: Hashable, Sendable {
    public enum Mode: Hashable, Sendable { case none, rule, manual(Int64) }
    public var solder, paste: Mode
    public init(solder: Mode = .none, paste: Mode = .none) { self.solder = solder; self.paste = paste }
}

/// Read-only rule subset; source records retain unsupported parameters verbatim.
public struct PCBMaskRule: Hashable, Sendable {
    public var paste: Bool
    public var name, scope, secondScope: String
    public var priority: Int
    public var expansion: Int64?
    public var enabled, tentTop, tentBottom, fromHole: Bool
    public init(paste: Bool, name: String = "", scope: String = "All", secondScope: String = "All",
                priority: Int = 1, expansion: Int64?, enabled: Bool = true,
                tentTop: Bool = false, tentBottom: Bool = false, fromHole: Bool = false) {
        self.paste = paste; self.name = name; self.scope = scope; self.secondScope = secondScope
        self.priority = priority; self.expansion = expansion; self.enabled = enabled
        self.tentTop = tentTop; self.tentBottom = tentBottom; self.fromHole = fromHole
    }
}
