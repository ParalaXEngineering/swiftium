import Foundation
import PDFKit
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumEditorSchematic
import UniformTypeIdentifiers
import SwiftiumModel
import SwiftiumSession
import SwiftiumRender
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension SchematicOutputRequest {
    func data(currentSheet: Bool, monochrome: Bool) async throws -> Data {
        let pages = try await project.schematicOutput(sheet: currentSheet ? sheet : nil, variant: variant, copy: copy)
        return try await Task.detached { try CoreGraphicsPCBRenderer.pdf(pages: pages, monochrome: monochrome) }.value
    }
}

struct SchematicOutputDialog: View {
    let request: SchematicOutputRequest
    @Environment(\.dismiss) private var dismiss
    @State private var currentSheet = true
    @State private var monochrome = false
    @State private var busy = false
    @State private var error: String?
    @State private var document: Data?
    @State private var exporting = false
    #if os(iOS)
    @State private var shared: SharedPDF?
    #endif

    var body: some View {
        ModalShell(icon: "sw.export", subtitle: "Schematic PDF") { Text(request.printing ? "Print Schematics" : "Export PDF") } trailing: {} content: {
            Form {
                Picker("Sheets", selection: $currentSheet) {
                    Text("Current sheet").tag(true)
                    Text("All project sheets").tag(false)
                }.accessibilityIdentifier("schematic-output-scope")
                Toggle("Monochrome", isOn: $monochrome).accessibilityIdentifier("schematic-output-mono")
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }.disabled(busy)
        } footer: {
            #if os(iOS)
            if !request.printing { Button("Share…") { Task { await output(sharing: true) } }.buttonStyle(ModalButtonStyle(prominent: false)).disabled(busy) }
            #endif
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(busy)
            Button(request.printing ? "Print…" : "Export…") { Task { await output() } }.buttonStyle(ModalButtonStyle(prominent: true))
                .disabled(busy).accessibilityIdentifier("schematic-output-confirm")
        }
        .modalSizing(.form)
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $exporting) {
            if let document {
                DurableExportDialog(name: outputName + ".pdf",
                    write: { url in try await Task.detached { try SafeWrite.write(document, to: url, replacing: false) }.value }, completed: { dismiss() })
            }
        }
        #if os(iOS)
        .sheet(item: $shared, onDismiss: { if error == nil { dismiss() } }) { value in
            if request.printing {
                SchematicPDFPrint(data: value.data, name: outputName, monochrome: monochrome) { failure in
                    error = failure; shared = nil
                }
            }
            else { SchematicPDFShare(data: value.data, name: outputName) }
        }
        #endif
    }

    private var outputName: String {
        URL(filePath: currentSheet ? request.sheet : request.project.url.path).deletingPathExtension().lastPathComponent
    }

    @MainActor private func output(sharing: Bool = false) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let data = try await request.data(currentSheet: currentSheet, monochrome: monochrome)
            #if os(macOS)
            if request.printing {
                guard let pdf = PDFDocument(data: data), let page = pdf.page(at: 0) else { throw CommandError.invalidArgument("Cannot open exported PDF") }
                let info = NSPrintInfo.shared.copy() as! NSPrintInfo
                info.paperSize = page.bounds(for: .mediaBox).size
                info.topMargin = 0; info.bottomMargin = 0; info.leftMargin = 0; info.rightMargin = 0
                guard let operation = pdf.printOperation(for: info, scalingMode: .pageScaleToFit, autoRotate: true) else {
                    throw CommandError.invalidArgument("Cannot create print operation")
                }
                operation.showsPrintPanel = true
                if operation.run() { dismiss() }
            } else { document = data; exporting = true }
            #else
            if request.printing || sharing { shared = .init(data: data) }
            else { document = data; exporting = true }
            #endif
        } catch { self.error = String(describing: error) }
    }
}

#if os(iOS)
private struct SharedPDF: Identifiable { let id = UUID(); let data: Data }
private struct SchematicPDFPrint: UIViewControllerRepresentable {
    let data: Data
    let name: String
    let monochrome: Bool
    let finish: (String?) -> Void
    func makeUIViewController(context: Context) -> PrintController { PrintController(data: data, name: name, monochrome: monochrome, finish: finish) }
    func updateUIViewController(_ controller: PrintController, context: Context) {}

    final class PrintController: UIViewController {
        let data: Data, name: String, monochrome: Bool
        let finish: (String?) -> Void
        private var presented = false
        init(data: Data, name: String, monochrome: Bool, finish: @escaping (String?) -> Void) {
            self.data = data; self.name = name; self.monochrome = monochrome
            self.finish = finish
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !presented else { return }; presented = true
            let controller = UIPrintInteractionController.shared
            controller.printingItem = data
            let info = UIPrintInfo(dictionary: nil); info.jobName = name
            info.outputType = monochrome ? .grayscale : .general; controller.printInfo = info
            let shown = controller.present(from: CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1), in: view, animated: true) { [weak self] _, _, error in
                self?.finish(error.map { String(describing: $0) })
            }
            if !shown { finish("Printing is unavailable") }
        }
    }
}
private struct SchematicPDFShare: UIViewControllerRepresentable {
    let data: Data
    let name: String
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: [SchematicOutputRequest.shareProvider(data: data, name: name)]))
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

extension SchematicOutputRequest {
    static func shareProvider(data: Data, name: String) -> NSItemProvider {
        let provider = NSItemProvider(item: data as NSData, typeIdentifier: UTType.pdf.identifier)
        provider.suggestedName = name + ".pdf"
        return provider
    }
}
#endif
