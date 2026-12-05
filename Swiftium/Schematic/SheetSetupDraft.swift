import Foundation
import SwiftiumEditorSchematic
import Observation
import SwiftiumModel
import SwiftiumSession

/// The Sheet Properties draft: Done commits `edits` as one transaction, Cancel drops the draft.
@MainActor @Observable final class SheetSetupDraft {
    var size: SchematicSheetSize
    var portrait: Bool
    /// The sheet options and those Done compares with (the sheet's, then the chosen template's, as the page).
    var options: SheetOptionValues
    private(set) var savedOptions: SheetOptionValues
    let unit: LengthUnit
    /// The sheet's own page and options, which a removed template leaves.
    private let original: (size: SchematicSheetSize, portrait: Bool, options: SheetOptionValues)
    /// The page Done compares with: the sheet's, then the chosen template's, so only a later explicit choice emits `.size`.
    private(set) var savedSize: SchematicSheetSize
    private(set) var savedPortrait: Bool
    var parameters: [String: String]
    let baseline: [String: String]
    let base: VersionToken
    var selected: String?
    /// The root-owned parameter records, by the name the table shows.
    private let records: [String: SchematicNodeID]
    private(set) var removed: [SchematicNodeID] = []
    /// The template Done applies: a chosen file (its edit, name and the access its reading needs) or none (removal).
    private(set) var pendingTemplate: (edit: SchematicEdit, name: String, access: TemplateAccess?)?
    /// The template being read; a later choice, a removal or the modal closing replaces it, so an older read never lands.
    private var loading: UUID?
    var isLoadingTemplate: Bool { loading != nil }

    init(sheet: Schematic, base: VersionToken, unit: LengthUnit = .mil) {
        let page = SheetSetupView.page(sheet) ?? (.a4, false)
        let options = SheetOptionValues(sheet: sheet, unit: unit); self.unit = unit; self.options = options; savedOptions = options
        original = (page.size, page.portrait, options)
        size = page.size; portrait = page.portrait; savedSize = page.size; savedPortrait = page.portrait
        let values = SheetSetupView.values(sheet)
        parameters = values; baseline = values; self.base = base
        let root = sheet.drawingOrder.first
        var records: [String: SchematicNodeID] = [:]
        for id in sheet.drawingOrder {
            guard let node = sheet.nodes[id], node.parent == root, node.record == .parameter, let name = node.properties["NAME"] else { continue }
            records[values.keys.first { $0.caseInsensitiveCompare(name) == .orderedSame } ?? name] = id
        }
        self.records = records
    }

    var edits: [SchematicEdit] {
        (removed.isEmpty ? [] : [.remove(removed)]) + (pendingTemplate.map { [$0.edit] } ?? [])
            + (changes.isEmpty ? [] : [.parameters(changes)])
            + (size != savedSize || portrait != savedPortrait ? [.size(size, portrait: portrait)] : [])
            + (optionEdit.options.map { [.sheetOptions($0)] } ?? [])
    }
    /// The `sheetOptions` edit Done sends after `.size` (nil: nothing changed), or why a typed value cannot be sent. Width, height,
    /// margin and zones go only with a custom size.
    var optionEdit: (options: SchematicSheetOptions?, problem: String?) {
        let o = options, s = savedOptions, unit = unit
        var problem: String?
        func changed<T: Equatable>(_ path: KeyPath<SheetOptionValues, T>) -> T? { o[keyPath: path] == s[keyPath: path] ? nil : o[keyPath: path] }
        func length(_ path: KeyPath<SheetOptionValues, String>, _ what: String, always: Bool = false, zero: Bool = false) -> Int64? {
            let text = o[keyPath: path]
            // A cleared value is refused (the record keeps no "unset" length); an untouched absent one stays unwritten.
            guard o.useCustom, always || text != s[keyPath: path] else { return nil }
            if let value = PropertyFormat.parseLength(text, unit), zero ? value >= 0 : value > 0 { return value }
            problem = problem ?? "Enter a \(what) in mil or mm."; return nil
        }
        func count(_ path: KeyPath<SheetOptionValues, String>, _ what: String, _ range: ClosedRange<Int>) -> Int? {
            let text = o[keyPath: path].trimmingCharacters(in: .whitespaces)
            guard o.useCustom, text != s[keyPath: path] else { return nil }
            if let value = Int(text), range.contains(value) { return value }
            problem = problem ?? "\(what) must be \(range.lowerBound) to \(range.upperBound)."; return nil
        }
        func color(_ path: KeyPath<SheetOptionValues, String>, _ what: String) -> UInt32? {
            guard let text = changed(path) else { return nil }
            if let value = SheetOptionValues.native(text) { return value }
            problem = problem ?? "Enter the \(what) as #RRGGBB."; return nil
        }
        // Turning a custom size on sends both dimensions when the sheet stores none, so it keeps the page it shows.
        let start = o.useCustom && !s.useCustom && !s.storesCustomSize
        // `.size` turns the custom size off, so after a page edit a custom sheet turns it on again.
        let page = size != savedSize || portrait != savedPortrait
        let edit = SchematicSheetOptions(useCustomSheet: page && o.useCustom ? true : changed(\.useCustom), customWidth: length(\.width, "width", always: start),
            customHeight: length(\.height, "height", always: start), xZones: count(\.xZones, "X zones", 1...64), yZones: count(\.yZones, "Y zones", 1...26),
            marginWidth: length(\.margin, "margin", zero: true), borderOn: changed(\.borderOn), titleBlockOn: changed(\.titleBlockOn),
            titleBlockStyle: changed(\.titleBlockStyle), referenceZonesOn: changed(\.referenceZonesOn), referenceZoneStyle: changed(\.referenceZoneStyle),
            showTemplateGraphics: changed(\.showTemplateGraphics), sheetColor: color(\.sheetColor, "sheet color"), borderColor: color(\.borderColor, "border color"),
            displayUnit: changed(\.displayUnit))
        return (edit == SchematicSheetOptions() ? nil : edit, problem)
    }
    var changes: [String: String] { SheetSetupView.changed(parameters, from: baseline) }

    /// Reads a template off the main actor; the latest choice wins. The page then shows the template's size and orientation.
    func chooseTemplate(named name: String, access: TemplateAccess?, load: @escaping @Sendable () throws -> SchematicEdit) async throws {
        let token = UUID(); loading = token
        do {
            let edit = try await Task.detached(operation: load).value
            guard loading == token else { return }
            loading = nil
            pendingTemplate = (edit, name, access)
            if case let .template(template?, _) = edit, let page = SheetSetupView.page(template) {
                size = page.size; portrait = page.portrait; savedSize = page.size; savedPortrait = page.portrait
                // The template's sheet options replace the sheet's; its graphics show.
                options = SheetOptionValues(sheet: template, unit: unit); options.showTemplateGraphics = true; savedOptions = options
            }
        } catch {
            guard loading == token else { return }
            loading = nil; throw error
        }
    }
    /// Removal keeps the sheet's own page and options (`.template(nil)`), so a chosen template's ones go back to the sheet's.
    func removeTemplate() {
        if case .template(_?, _)? = pendingTemplate?.edit {
            size = original.size; portrait = original.portrait; savedSize = original.size; savedPortrait = original.portrait
            options = original.options; savedOptions = original.options
        }
        loading = nil; pendingTemplate = (.template(nil), "None", nil)
        options.showTemplateGraphics = false; savedOptions.showTemplateGraphics = false
    }
    func cancelLoads() { loading = nil }

    /// Only a stored parameter can go; the title-block names without a record and `=Name` references stay listed.
    func canRemove(_ name: String) -> Bool { records[name] != nil }
    func removeParameter(_ name: String) {
        guard let id = records[name], !removed.contains(id) else { return }
        removed.append(id); parameters[name] = nil
        if selected == name { selected = nil }
    }
}
