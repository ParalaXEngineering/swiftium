import Foundation
import Observation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// What the shared editor shell drives (menu bar, letter popup, capsule, status area, edit bar, grid editor): a library tab
/// (`LibraryViewer`) or a sheet tab (`SheetViewer`, editor-ux H6), each through its own commands.
@MainActor public protocol CanvasEditor: AnyObject, Observable {
    var selectionKinds: [String] { get }
    var selectionFilter: SelectionFilter { get set }
    var controls: CanvasControls { get }
    func prepareImage(_ source: SheetImage, embedded: Bool, keepAspect: Bool)
    var tools: [PlacementTool] { get }
    var tool: PlacementTool { get set }
    var isSchematic: Bool { get }
    var placing: PlacementSequence { get }
    var draft: LibraryPrimitiveDraft? { get }
    /// The properties modal's preview well: `presented`'s drawing; nil shows the dimension diagram instead.
    func draftPreview(for presented: LibraryPrimitiveDraft) -> [PCBSceneObject]?
    var unit: LengthUnit { get set }
    var grid: Double { get set }
    var snap: Bool { get set }
    var snapStore: UserDefaults { get }
    var showGrid: Bool { get set }
    var editingGrid: Bool { get set }
    var extendSelection: Bool { get set }
    var isMutating: Bool { get }
    var canEdit: Bool { get }
    var canUndo: Bool { get }
    var canRedo: Bool { get }
    var canSave: Bool { get }
    var canSaveCopy: Bool { get }
    var tab: DocumentTab { get }
    var error: String? { get set }
    /// File > Save a Copy As… (a name, then `exporting` a folder) and Grant Save Folder… (the folder only).
    var exportNaming: Bool { get set }
    var exportName: String { get set }
    var exporting: Bool { get set }
    var choosingFolder: Bool { get set }
    var canChangeSelection: Bool { get }
    /// Delete's and Rotate Selection's availability (Edit > Delete, ⌫, ⌦; Space at rest); `canChangeSelection` unless an editor
    /// answers apart (a board deletes and rotates but does not arrange).
    var canDelete: Bool { get }
    var canRotate: Bool { get }
    var canToggleEditing: Bool { get }
    var canTurnPlacement: Bool { get }
    func undo() async
    func redo() async
    func save(to destination: URL?) async -> Bool
    func deleteSelection() async
    func arrangeSelection(_ mode: SelectionArrangement) async
    func rotateSelection() async
    func toggleEditing()
    func applyDraft() async
    func cancelEditing()
    func beginProperties()
    func replaceImage(nodeID: SchematicNodeID, from url: URL) async -> Bool
    func finishObject(doubleClick: Bool)
    func turnPlacement(quarterTurns: Int, flip: Bool)
}
extension CanvasEditor {
    public var canDelete: Bool { canChangeSelection }
    public var canRotate: Bool { canChangeSelection }
    public func beginSaveCopy() { exportName = URL(filePath: tab.path).deletingPathExtension().lastPathComponent + "-copy"; exportNaming = true }
    public func beginGrantSaveFolder() { exporting = false; choosingFolder = true }
    /// Save a Copy As: never the file itself (its own name and folder, or a link to it), which `save(to:)` replaces in place.
    public func saveCopy(to destination: URL) async -> Bool {
        guard DocumentStore.locator(destination.path) != DocumentStore.locator(tab.path) else { error = "A copy needs another name or folder; Save saves this file."; return false }
        return await save(to: destination)
    }
    /// `p` on the snap grid (`on`, with Snap on), else on whole ticks; nil out of the drawing range.
    public func snapped(_ p: ScenePoint, grid on: Bool = true) -> SchematicPoint? {
        PlacementSnap.grid(p, step: grid, enabled: snap && on)
    }
    /// Tab while placing: the clicked points and `pointer` as the next one, completed to the tool's object: nothing clicked
    /// yet, a default one at the pointer (or the origin).
    public func draftPoints(_ pointer: SchematicPoint?) throws -> [SchematicPoint] {
        try placing.draftPoints(tool: tool, pointer: pointer, grid: grid)
    }
    public func defaultPoints(at point: SchematicPoint) -> [SchematicPoint] {
        PlacementSequence.defaultPoints(tool: tool, at: point, grid: grid)
    }
}
extension CanvasEditor {
    /// QM-U3: the board's kinds a pick can reach: a selected object's conversions that succeed; while placing (Tab), the
    /// kinds with a tool here.
    public func shapeKinds(_ draft: LibraryPrimitiveDraft) -> [String] {
        let grid = Int64(max(1, self.grid.rounded()))
        return InspectorLayout.family(InspectorLayout.board(draft.working), draft.working).filter { draft.object == nil ? placingTool($0) != nil : draft.canPick($0, grid: grid) }
    }
    /// The tool placing `kind` (a schematic Full Circle is the Arc tool's, preset to 0 to 360 degrees).
    private func placingTool(_ kind: String) -> PlacementTool? {
        let tool: PlacementTool? = switch kind {
        case "Rectangle": .rectangle
        case "Round Rectangle": .roundRectangle
        case "Arc": self.tool == .arcEdge ? .arcEdge : .arc
        case "Full Circle": tools.contains(.circle) ? .circle : .arc
        case "Elliptical Arc": .ellipticalArc
        case "Ellipse": .ellipse
        case "Pie": .pie
        case "Polyline": .line
        case "Polygon": .polygon
        case "Bezier": .bezier
        default: nil
        }
        return tool.flatMap { tools.contains($0) ? $0 : nil }
    }
    /// A kind toggle pick: a selected object's draft converts in place (Done commits one `convert`, Cancel keeps nothing); while
    /// placing, another kind switches the tool and opens its draft with the values entered so far.
    public func pickKind(_ kind: String, draft: LibraryPrimitiveDraft) {
        let grid = Int64(max(1, self.grid.rounded()))
        if draft.object == nil, let tool = placingTool(kind), tool != self.tool {
            let values = draft.carriedValues(to: kind, grid: grid)
            self.tool = tool; toggleEditing()
            self.draft?.carry(values)
        }
        self.draft?.pick(kind, grid: grid)
    }
}
