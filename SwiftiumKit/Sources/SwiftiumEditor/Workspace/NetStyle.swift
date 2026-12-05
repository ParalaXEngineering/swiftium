import SwiftiumDerived
import SwiftiumModel

/// A project's net highlight as its viewers resolve it: the compiled project, the transient highlighted net and colour overrides.
public struct NetStyle {
    public var compiled: CompiledProject?
    /// False for a PCB tab other than the compiled (main) PCB: it matches nets by name when the compiled project has no mapping.
    public var compiledBoard = true
    public var highlighted: Set<String> = []
    public var colors: [String: SceneColor] = [:]
    /// Bus and harness colours by upper-cased group name; schematic viewers only.
    public var groupColors: [String: SceneColor] = [:]
    /// A saved board class/pair uses this PCB's net names, while colours and variant fitting retain compiled context.
    public var rawPCBHighlight = false

    public init(compiled: CompiledProject? = nil, compiledBoard: Bool = true, highlighted: Set<String> = [], colors: [String: SceneColor] = [:], groupColors: [String: SceneColor] = [:], rawPCBHighlight: Bool = false) {
        self.compiled = compiled; self.compiledBoard = compiledBoard; self.highlighted = highlighted; self.colors = colors; self.groupColors = groupColors; self.rawPCBHighlight = rawPCBHighlight
    }
}
