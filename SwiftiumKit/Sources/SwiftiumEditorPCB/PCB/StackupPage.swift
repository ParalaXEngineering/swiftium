/// A Layer Stack tab's view: Layers, Impedances or Drills (`StackupEditor.Page`).
public enum StackupPage: String, CaseIterable, Sendable {
    case layers = "Layers", impedances = "Impedances", drills = "Drills"
    /// `-stackupPage` text: the raw value, or the former "Drill Pairs".
    public init?(launch text: String) { self.init(rawValue: text == "Drill Pairs" ? "Drills" : text) }
}
