import Foundation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

// MARK: Default Sheets page (S6): edits through `ProjectTemplate` sheet functions, one at a time like the Rules page.

extension ProjectTemplateViewModel {
    /// A sheet's content file as the page shows it: nil for an empty sheet, else its file name and whether the file is missing.
    public func sheetContent(_ sheet: ProjectTemplate.Sheet) -> (name: String, missing: Bool)? {
        sheet.content.map { (name: ($0 as NSString).lastPathComponent, missing: status($0)?.ok == false) }
    }

    /// Adds a sheet at the end; `content` is a picked `.SchDoc` (its access is started for the read).
    public func addSheet(name: String, kind: String?, size: SchematicSheetSize?, template: String?, content: URL?) async {
        await editSheets { folder in
            let scoped = content.map { SecurityScopedAccess.platform.start($0) } ?? false
            defer { if scoped, let content { SecurityScopedAccess.platform.stop(content) } }
            try await ProjectTemplate.addSheet(name: name, kind: kind, size: size, template: template, content: content, in: folder)
        }
    }
    public func removeSheet(_ name: String) async { await editSheets { try ProjectTemplate.removeSheet(name, in: $0) } }
    /// Indices count the root as 0 (neither may be 0).
    /// The selection follows the moved sheet, so repeated Move Up walks it upward.
    public func moveSheet(from: Int, to: Int) async {
        guard from != to else { return }
        sheetError = nil
        await editSheets { try ProjectTemplate.moveSheet(from: from, to: to, in: $0) }
        if sheetError == nil, sheetSelection == from { sheetSelection = to }
    }
    public func renameSheet(_ name: String, to new: String) async { await editSheets { try ProjectTemplate.renameSheet(name, to: new, in: $0) } }
    public func setSheetKind(_ name: String, _ kind: String?) async { await editSheets { try ProjectTemplate.setSheetKind(name, kind, in: $0) } }
    public func setSheetSize(_ name: String, _ size: SchematicSheetSize?) async { await editSheets { try ProjectTemplate.setSheetSize(name, size, in: $0) } }
    public func setSheetTemplate(_ name: String, _ template: String?) async { await editSheets { try ProjectTemplate.setSheetTemplate(name, template, in: $0) } }
    /// Copies a picked `.SchDoc` as the sheet's content, or clears it (nil).
    public func setSheetContent(_ name: String, _ file: URL?) async {
        await editSheets { folder in
            let scoped = file.map { SecurityScopedAccess.platform.start($0) } ?? false
            defer { if scoped, let file { SecurityScopedAccess.platform.stop(file) } }
            try ProjectTemplate.setSheetContent(name, file, in: folder)
        }
    }

    /// The sheet templates the template holds under `Templates/` (manifest paths), for the Template pickers.
    public var sheetTemplateChoices: [String] { entries(.sheetTemplate).map(\.path) }

    private func editSheets(_ edit: @escaping @Sendable (URL) async throws -> Void) async { await editRules(error: \.sheetError, edit) }
}
