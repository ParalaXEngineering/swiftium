import SwiftUI
import ParalaXSwiftUI
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession

/// How long a canvas refusal stays in the status bar before it clears itself (a test lowers `minimum`).
@MainActor enum CanvasStatusTiming {
    static var minimum = Duration.seconds(8)
    /// `minimum`, plus reading time of 0.3 s per word over the first 10, at most 20 s (or `minimum` if larger).
    static func delay(for text: String) -> Duration {
        let words = text.split(whereSeparator: \.isWhitespace).count
        return min(minimum + .milliseconds(300 * max(0, words - 10)), max(.seconds(20), minimum))
    }
}

/// The shown canvas refusal and how many times it was raised: the clear timer restarts on either.
private struct CanvasRefusal: Equatable {
    var text: String?
    var raises: Int
}

/// The bottom status bar of a 2D canvas tab (status-1119): cursor, grid and zoom (a tap opens Grid and Snap, K7), then the one
/// current message (a canvas refusal or window error in red, else the route head hint), and for a board the live rule check.
/// It is its own view so the model reads here invalidate only the bar, and the cursor is read only in `CursorText`.
struct CanvasStatusBar<Editor: CanvasEditor>: View {
    @Bindable var viewer: Editor
    var model: BoardViewModel
    /// The board tab's viewer: its live check shows in the progress slot and the trailing text.
    var pcb: PcbViewer? = nil
    @State private var showingFull = false

    var body: some View {
        let _ = Perf.body("body.statusBar")
        let refusal = model.canvasError ?? model.error
        let checking = pcb?.liveCheck == .checking
        let canvas = CanvasRefusal(text: model.canvasError, raises: model.canvasErrorRaises)
        // drc-view: a board's live check count is a capsule toggling the Rule Violations sidebar, beside the clue toggle.
        // In 3D the count stays plain text (the sidebar and clues are 2D).
        StatusBar(trailing: pcb?.showing3D == true && !checking ? pcb?.liveCheckText ?? "" : "", progress: checking ? "Checking rules..." : nil) {
            // A 3D view has no 2D cursor, grid or zoom: the button goes.
            if (viewer as? SheetViewer)?.isEditable != false, CommandContext(model: model).view3D != true {
                Button { viewer.editingGrid = true } label: {
                    HStack(spacing: 12) {
                        CursorText(viewer: viewer)
                        Text("Grid " + PropertyFormat.length(measured: viewer.grid, viewer.unit))
                        Text(viewer.controls.zoomPercent.map { "\($0) %" } ?? "— %")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Grid and Snap (⌘G)")
                .accessibilityIdentifier("canvas-status")
            }
            if let refusal {
                HStack(spacing: 4) {
                    Button { showingFull = true } label: { Text(refusal).foregroundStyle(.red).lineLimit(1) }
                        .buttonStyle(.plain).help(refusal)
                        .popover(isPresented: $showingFull) { Text(refusal).textSelection(.enabled).padding().frame(maxWidth: 420) }
                        .accessibilityIdentifier("editor-error")
                    Button { if model.canvasError != nil { model.canvasError = nil } else { model.error = nil } } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss error")
                    .accessibilityIdentifier("editor-error-dismiss")
                }
            } else {
                if let notice = model.notice {
                    let full = ([notice.text] + notice.warnings).joined(separator: "\n")
                    Label(notice.text, systemImage: notice.warnings.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(notice.warnings.isEmpty ? .green : .orange).lineLimit(1).help(full).accessibilityIdentifier("editor-notice")
                    Button { model.notice = nil } label: { Image(systemName: "xmark.circle.fill").frame(width: 28, height: 28).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss notice")
                }
                if let status = model.canvasStatus {
                    Text(status).foregroundStyle(.secondary).lineLimit(1).help(status).accessibilityIdentifier("route-status")
                }
                if let keys = ToolShortcutHints.hint(CommandContext(model: model)) {
                    Text(keys).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(keys).accessibilityIdentifier("tool-shortcuts")
                }
            }
            // The board's Repour control (Repour Selected, or All with no pour selected): only when the command gives one.
            if pcb != nil, case let context = CommandContext(model: model), let command = EditorCommand.canvasRepour(context) {
                Button { command.run(context) } label: { Label(command.title, systemImage: "arrow.clockwise") }
                    .buttonStyle(.plain).disabled(!command.isEnabled(context)).help(command.title).accessibilityIdentifier("canvas-repour")
            }
            if let pcb, !pcb.showing3D {
                Spacer(minLength: 0)
                if !checking, let text = pcb.liveCheckText {
                    Button { pcb.showsViolations.toggle() } label: {
                        Text(text).padding(.horizontal, 8).frame(height: 20)
                            .background(Capsule().fill(pcb.showsViolations ? ParalaXTheme.accentFill.opacity(0.25) : Color.primary.opacity(0.08)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain).help(pcb.showsViolations ? "Hide Rule Violations" : "Show Rule Violations").accessibilityIdentifier("drc-count-capsule")
                }
                let shown = pcb.controls.showsRuleClues
                Button { pcb.controls.showsRuleClues.toggle() } label: {
                    Image(systemName: shown ? "eye" : "eye.slash").frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help(shown ? "Hide Rule Clues" : "Show Rule Clues")
                .accessibilityLabel(shown ? "Hide Rule Clues" : "Show Rule Clues").accessibilityIdentifier("drc-clues-toggle")
            }
        }
        // A canvas refusal clears itself while it is still the same text, not raised again; a window error stays until dismissed.
        .task(id: canvas) {
            guard let text = canvas.text else { return }
            try? await Task.sleep(for: CanvasStatusTiming.delay(for: text))
            if !Task.isCancelled, CanvasRefusal(text: model.canvasError, raises: model.canvasErrorRaises) == canvas { model.canvasError = nil }
        }
    }
}

/// The pointer's position: the only view that reads `CanvasControls.cursor`, so a mouse move re-evaluates this leaf only.
struct CursorText<Editor: CanvasEditor>: View {
    var viewer: Editor
    // A min width (monospaced, so the digits do not jump) keeps a pointer move from resizing the bar and re-laying out the window.
    // ponytail: a readout wider than 32 characters (huge coordinates) still grows the text; raise the width if it shows.
    var body: some View { let _ = Perf.body("body.cursor"); Text(Self.cursor(viewer)).font(.system(size: 12, design: .monospaced)).lineLimit(1).frame(minWidth: 32 * 7.25, alignment: .leading) }
    /// Where the pointer is, on the snap grid when snapping (where a click places); dashes off the canvas.
    static func cursor(_ viewer: Editor) -> String {
        guard let p = viewer.controls.cursor,let point = viewer.snap ? viewer.snapped(p,grid:true) : SchematicPoint(x:Int64(p.x.rounded()),y:Int64(p.y.rounded())) else { return "X —   Y —" }
        return "X \(PropertyFormat.length(point.x,viewer.unit))   Y \(PropertyFormat.length(point.y,viewer.unit))"
    }
}
