/// Supported negative-plane output parameters from Rules6; source caches are not authoritative.
public struct PCBPlaneRule: Hashable, Sendable {
    public var name, scope, secondScope: String
    public var priority: Int
    public var enabled: Bool
    public var clearance: Int64?
    public var isClearance: Bool
    public var style: String?
    public var expansion, airGap, conductorWidth: Int64?
    public var entries: Int?
    public var supported: Bool
    public init(name: String = "", scope: String = "All", secondScope: String = "All", priority: Int = 1,
                enabled: Bool = true, isClearance: Bool = false, clearance: Int64? = nil, style: String? = nil,
                expansion: Int64? = nil, airGap: Int64? = nil, conductorWidth: Int64? = nil, entries: Int? = nil, supported: Bool = true) {
        self.name = name; self.scope = scope; self.secondScope = secondScope; self.priority = priority
        self.enabled = enabled; self.isClearance = isClearance; self.clearance = clearance; self.style = style
        self.expansion = expansion; self.airGap = airGap; self.conductorWidth = conductorWidth; self.entries = entries
        self.supported = supported
    }
}
