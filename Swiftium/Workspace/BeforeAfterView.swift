import SwiftUI
import SwiftiumDerived
import SwiftiumEditor

/// Two renderable documents side by side under a title, each on the app's canvas framed like a catalog preview
/// (`LibraryItemPreview`, no Edit), each with its own controls: a plain before/after comparison, no delta drawing, no overlay.
/// Generic: the caller supplies both sides (a symbol, a footprint; later a sheet or a board).
struct BeforeAfterView: View {
    struct Side {
        var label: String
        var scene: PCBScene?
        var revision: Int
        var controls: CanvasControls
        var error: String?
        var progress: String?
        var placeholder = "No preview"
        /// Under the pane (the item's name).
        var caption: String?
    }
    let title: String
    let before: Side, after: Side
    var height: CGFloat = 170
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased()).font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 8) { pane(before); pane(after) }
        }
    }
    private func pane(_ side: Side) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(side.label).font(.caption).foregroundStyle(.secondary)
            LibraryItemPreview(scene: side.scene, revision: side.revision, controls: side.controls, error: side.error, progress: side.progress,
                               placeholder: side.placeholder, edits: false)
                .frame(height: height).frame(maxWidth: .infinity).accessibilityLabel("\(title) \(side.label)")
            if let caption = side.caption { Text(caption).font(.caption).lineLimit(1).truncationMode(.middle).help(caption) }
        }.frame(maxWidth: .infinity)
    }
}
