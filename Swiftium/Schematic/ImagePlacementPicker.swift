import ParalaXSwiftUI
import SwiftUI
import UniformTypeIdentifiers
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorLibrary

@MainActor struct ImagePlacementRequest: Identifiable {
    let id = UUID()
    let editor: any CanvasEditor
}

/// File access is held only while reading; the session receives owned raster bytes.
struct ImagePlacementPicker: View {
    /// The image files placement and the Image board's Choose accept.
    static let types: [UTType] = [.png, .jpeg, .bmp]
    let request: ImagePlacementRequest
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var embedded = true
    @State private var keepAspect = true
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        // The properties modal's look (InspectorKit): the Image board's Storage segments and a Keep aspect checkbox.
        ModalShell(icon: "sw.image", subtitle: "PNG, JPEG or BMP") { Text("Place Image") } trailing: {} content: {
          VStack(alignment: .leading, spacing: 0) {
            InspectorSection(title: "Place Image") {
                InspectorLabeled(label: "Storage") {
                    InspectorSegmented(title: "Storage", options: ["Embedded", "Linked"], selection: Binding(get: { embedded ? "Embedded" : "Linked" }, set: { embedded = $0 == "Embedded" }))
                }
                InspectorLabeled(label: "Size") { Toggle("Keep aspect", isOn: $keepAspect).toggleStyle(InspectorCheckboxStyle()) }
                if let error { Text(error).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled) }
            }
          }.frame(maxHeight: .infinity, alignment: .top)
        } footer: {
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Spacer(minLength: 8)
            Button("Choose PNG, JPEG or BMP…") { choosing = true }.buttonStyle(ModalButtonStyle(prominent: true)).disabled(busy)
        }.font(.system(size: 12)).background(Inspector.panel).frame(minWidth: 460)
        .presentationSizing(.fitted)
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $choosing, allowedContentTypes: Self.types) { result in
            do {
                let url = try result.get(); busy = true
                Task { @MainActor in
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() }; busy = false }
                    do {
                        let source = try await Task.detached { try SheetImage(contentsOf: url) }.value
                        request.editor.prepareImage(source, embedded: embedded, keepAspect: keepAspect)
                        dismiss()
                    } catch { self.error = String(describing: error) }
                }
            } catch { self.error = String(describing: error) }
        }
    }
}
