import Foundation
import SwiftiumEditorSchematic
import SwiftUI
import SwiftiumSession
import UniformTypeIdentifiers

/// Both template entry points use the same second picker for linked assets. Cancel retains the prior default/document.
private struct TemplatePicker: ViewModifier {
    @Binding var choosing: Bool
    var picked: (TemplateAccess) -> Void
    var failed: (any Error) -> Void
    @State private var access: TemplateAccess?
    @State private var choosingFolder = false
    func body(content: Content) -> some View {
        content.fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            do {
                let candidate = try TemplateAccess(result.get())
                if candidate.needsFolder { access = candidate; choosingFolder = true }
                else { picked(candidate) }
            } catch { failed(error) }
        }
        .background {
            Color.clear.fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                defer { access = nil }
                do {
                    guard let access else { return }
                    try access.grant(result.get()); picked(access)
                } catch { if (error as? CocoaError)?.code != .userCancelled { failed(error) } }
            }
        }
    }
}

extension View {
    func templatePicker(isPresented: Binding<Bool>, picked: @escaping (TemplateAccess) -> Void, failed: @escaping (any Error) -> Void) -> some View {
        modifier(TemplatePicker(choosing: isPresented, picked: picked, failed: failed))
    }
}
