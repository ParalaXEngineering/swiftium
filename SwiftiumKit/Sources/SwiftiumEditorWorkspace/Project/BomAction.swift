/// A BOM row command (`BomActions.Action`): Show in Design… (the Design Probe), Go to Design and Show in Library (the first
/// line's part, `BoardViewModel.showInLibrary`); the row menus offer all three.
public enum BomAction: String, CaseIterable { case probe = "Show in Design…", go = "Go to Design", library = "Show in Library" }
