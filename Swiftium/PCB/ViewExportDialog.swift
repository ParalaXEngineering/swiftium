import Foundation
import ParalaXSwiftUI
import SwiftUI
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumSTEP

extension ViewExportRequest {
    /// One line saying what is exported.
    var summary: String {
        switch content {
        case let .flat(_, view, palette, _, _): "2D view, \(view.flipped ? "bottom" : "top") side, \(palette.title) palette, 1:1 page"
        case .solid: refusal != nil ? "3D view" : "3D Orthographic \(bottom ? "Bottom" : "Top") View, \(solidPage.width) x \(solidPage.height) points"
        }
    }
    /// The vector page of the captured view, rendered off the main actor (2D: the CLI's page around the board; 3D: the captured input built
    /// again with its STEP models; its board is painted in 2D).
    func data(_ format: PCBVectorFormat) async throws -> Data {
        switch content {
        case let .flat(scene, view, palette, opacity, rings):
            return try await Task.detached {
                var bounds = SceneBounds.empty
                for p in rings?.first ?? [] { bounds.include(p) }
                let page = try CoreGraphicsPCBRenderer.vectorPage(fitting: bounds.isEmpty ? scene.bounds : bounds, view: view)
                var style = PCBRenderStyle(palette: palette); style.opacity = opacity; style.board = rings
                return try CoreGraphicsPCBRenderer.vector(format, scene: scene, view: page.view, width: page.width, height: page.height, style: style)
            }.value
        case let .solid(input, view, hiddenLayers, hiddenBodies):
            if let refusal { throw CommandError.invalidArgument(refusal) }
            guard let input else { throw CommandError.invalidArgument("3D view not loaded") }
            let page = solidPage
            // The page paints the board in 2D: the stack meshes are dropped once built.
            let scene = try await PCB3DLoader.build(input, prepare: { scene, _ in
                for i in scene.stack.indices { scene.stack[i].mesh = PCB3DLayerMesh() }
                scene.barrels = PCB3DLayerMesh()
            })
            return try await Task.detached {
                try CoreGraphicsPCB3DRenderer.vector(format, scene: scene, board: input.board, parameters: input.parameters, view: view, width: page.width, height: page.height,
                                                     hiddenLayers: hiddenLayers, hiddenBodies: hiddenBodies)
            }.value
        }
    }
}

struct ViewExportDialog: View {
    let request: ViewExportRequest
    @Environment(\.dismiss) private var dismiss
    @State private var format = PCBVectorFormat.pdf
    @State private var document: Data?
    @State private var error: String?
    @State private var busy = false
    @State private var exporting = false

    var body: some View {
        ModalShell(icon: "sw.export", subtitle: request.boardName) { Text("Export View") } trailing: {} content: {
            Form {
                Text(request.summary)
                Picker("Format", selection: $format) { ForEach(PCBVectorFormat.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) } }
                    .pickerStyle(.segmented).accessibilityIdentifier("view-export-format")
                if let refusal = request.refusal { Text(refusal) }
                if busy { ProgressView("Rendering…") }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }.disabled(busy)
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(busy)
            Button("Export…") { Task { await output() } }.buttonStyle(ModalButtonStyle(prominent: true))
                .disabled(busy || request.refusal != nil).accessibilityIdentifier("view-export-confirm")
        }
        .modalSizing(.form)
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $exporting) {
            if let document {
                DurableExportDialog(name: request.fileName + "." + format.rawValue,
                    write: { url in try await Task.detached { try SafeWrite.write(document, to: url, replacing: false) }.value }, completed: { dismiss() })
            }
        }
    }

    @MainActor private func output() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do { document = try await request.data(format); exporting = true }
        catch { self.error = String(describing: error) }
    }
}
