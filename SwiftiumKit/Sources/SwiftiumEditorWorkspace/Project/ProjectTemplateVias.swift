import Foundation
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession

// MARK: Vias page (S6, mockup ProjectTemplateVias)

extension ProjectTemplateViewModel {
    /// The Vias page's state: the template's via list as read with it, the selection (a via name, kept across reloads), the
    /// stackup the cut-away draws, the edit sheet's draft and the last page edit's refusal.
    public struct ViaPage {
        public var report: ViaReport?
        public var selection: String?
        /// The drawn stackup's manifest path, chosen on a compatibility row (else the default, else the first included).
        public var stackup: String?
        public var draft: ViaDraft?
        public var error: String?

        /// Publishes a load's read: the selection stays while its via exists, else the default via, else the first.
        mutating func read(_ report: ViaReport) {
            self.report = report
            let vias = report.vias.map(\.via)
            if !vias.contains(where: { $0.name == selection }) { selection = (vias.first(where: \.isDefault) ?? vias.first)?.name }
        }
    }

    /// The edit sheet's fields: the via with its lengths as typed (the template's unit, or naming mm or mil).
    public struct ViaDraft: Equatable, Sendable {
        /// The edited via's saved name; nil for a new via.
        public var original: String?
        public var via: ViaTemplate
        public var drill, pad: String
        /// TEMPLATEDESCRIPTION; the name is the Altium dynamic name (`ViaTemplate.generatedName`) unless the via has an own name.
        public var description: String
        /// Empty: the rule default.
        public var clearance: String
        /// The Session's refusal or a field that is not a length; the sheet stays open.
        public var error: String?
        /// The via and the length texts as the sheet opened: a save writes only what differs, so display rounding and
        /// concurrent edits of other fields leave the stored values alone.
        let opened: ViaTemplate
        let openedText: [String]

        public init(original: String?, via: ViaTemplate, unit: LengthUnit) {
            self.original = original; self.via = via; opened = via; description = via.description
            drill = ProjectTemplateViewModel.length(via.drill, unit); pad = ProjectTemplateViewModel.length(via.pad, unit)
            clearance = via.planeClearance.map { ProjectTemplateViewModel.length($0, unit) } ?? ""
            openedText = [drill, pad, clearance]
        }

        /// The via with the typed lengths in mm, or nil with `error` set.
        public mutating func resolved(_ unit: LengthUnit) -> ViaTemplate? {
            var via = via
            let fields: [(String, String, String, WritableKeyPath<ViaTemplate, Double>)] = [("Drill", drill, openedText[0], \.drill), ("Pad", pad, openedText[1], \.pad)]
            for (label, text, was, key) in fields where text != was {
                guard let mm = ProjectTemplateViewModel.millimetres(text, unit) else { error = "\(label) is not a length: \(text)"; return nil }
                via[keyPath: key] = mm
            }
            if clearance == openedText[2] {}
            else if clearance.trimmingCharacters(in: .whitespaces).isEmpty { via.planeClearance = nil }
            else if let mm = ProjectTemplateViewModel.millimetres(clearance, unit) { via.planeClearance = mm }
            else { error = "Plane anti-pad is not a length: \(clearance)"; return nil }
            via.description = description
            // A dynamic name follows the size (the Session writes the rule's name); an own name stays.
            if via.dynamicName { via.name = "" }
            return via
        }
        /// Copies onto `target` the fields `edited` changed from `opened` (a rename, a span, a typed length...).
        func apply(_ edited: ViaTemplate, to target: inout ViaTemplate) {
            func copy<T: Equatable>(_ key: WritableKeyPath<ViaTemplate, T>) { if edited[keyPath: key] != opened[keyPath: key] { target[keyPath: key] = edited[keyPath: key] } }
            copy(\.name); copy(\.description); copy(\.include); copy(\.isDefault); copy(\.drill); copy(\.pad); copy(\.middlePad); copy(\.bottomPad)
            copy(\.tenting); copy(\.removeUnusedPads); copy(\.planeClearance); copy(\.inPad); copy(\.ipc4761)
        }
        /// The live name: an own name as is, else the Altium dynamic name of the typed size, or "—" while a length does not parse.
        public func namePreview(_ unit: LengthUnit) -> String {
            guard via.dynamicName else { return via.name }
            guard let d = ProjectTemplateViewModel.millimetres(drill, unit), let p = ProjectTemplateViewModel.millimetres(pad, unit) else { return "—" }
            var sized = via; sized.drill = d; sized.pad = p
            return sized.generatedName
        }
        /// The live annular ring of the typed drill and pad, or "—".
        public func annularRing(_ unit: LengthUnit) -> String {
            guard let d = ProjectTemplateViewModel.millimetres(drill, unit), let p = ProjectTemplateViewModel.millimetres(pad, unit) else { return "—" }
            return ProjectTemplateViewModel.length((p - d) / 2, unit)
        }
    }

    /// One row of the compatibility list: an included stackup (`index` in `stackups`) and the selected via on it.
    public struct ViaFit: Identifiable {
        public let index: Int, path: String
        public let compatibility: ViaCompatibility?
        /// The stackup's read error.
        public let error: String?
        public var id: Int { index }
        public var name: String { ProjectTemplateViewModel.baseName(path) }
        public var status: ViaCompatibility.Status? { compatibility?.status }
        /// "4-layer · 1.6 mm · ratio 5.33:1".
        public func text(_ unit: LengthUnit) -> String {
            [name, compatibility?.depth.map { ProjectTemplateViewModel.length($0, unit) }, compatibility?.ratio.map { "ratio \(ProjectTemplateViewModel.ratio($0)):1" }]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    // MARK: Display

    /// The via rows in file order with their index (`template-via-row-<index>`).
    public var viaRows: [(index: Int, row: ViaReport.Row)] { Array((viaPage.report?.vias ?? []).enumerated()).map { ($0.offset, $0.element) } }

    /// Through, In pad (a PvLib holds through vias only); empty groups omitted.
    public var viaGroups: [(title: String, rows: [(index: Int, row: ViaReport.Row)])] {
        let rows = viaRows, groups: [(String, ViaTemplate.Group)] = [("Through", .through), ("In pad", .inPad)]
        var result: [(title: String, rows: [(index: Int, row: ViaReport.Row)])] = []
        for (title, group) in groups {
            let members = rows.filter { $0.row.group == group }
            if !members.isEmpty { result.append((title, members)) }
        }
        return result
    }

    public var selectedVia: (index: Int, row: ViaReport.Row)? { viaRows.first { $0.row.via.name == viaPage.selection } }

    /// The worst status of a row on the included stackups (nil: no readable stackup).
    public func viaStatus(_ row: ViaReport.Row) -> ViaCompatibility.Status? {
        let all = row.stackups.values.map(\.status)
        return all.contains(.incompatible) ? .incompatible : all.contains(.warning) ? .warning : all.isEmpty ? nil : .ok
    }

    /// The selected via on each included stackup, in manifest order.
    public var viaFits: [ViaFit] {
        guard let report = viaPage.report else { return [] }
        let row = selectedVia?.row
        return (template?.stackups ?? []).enumerated().filter { $0.element.include }.map { index, entry in
            ViaFit(index: index, path: entry.path, compatibility: row?.stackups[entry.path], error: report.stackupErrors[entry.path])
        }
    }

    /// The stackup the cut-away draws: the chosen one while included, else the default, else the first included.
    public var viaDrawnStackup: String? {
        let included = (template?.stackups ?? []).filter(\.include)
        if let chosen = viaPage.stackup, included.contains(where: { $0.path == chosen }) { return chosen }
        return (included.first { $0.isDefault == true } ?? included.first)?.path
    }

    /// The selected via in the drawn stackup (the Layer Stack Drills page's cut-away draws the stack and the via's overlay), or
    /// why it cannot be drawn.
    public var viaDrawing: (drawn:(stack: PcbLayerStack, via: StackupCutawayGeometry.ViaOverlay)?, message: String?) {
        guard let via = selectedVia?.row.via else { return (nil, "Select a via.") }
        guard let path = viaDrawnStackup else { return (nil, "No stackup to draw the via in.") }
        guard let stack = stackupFiles[path]?.stack else { return (nil, viaPage.report?.stackupErrors[path] ?? stackupFiles[path]?.error ?? "Not read") }
        guard let overlay = Self.viaOverlay(via, in: stack, unit: unit) else {
            return (nil, selectedVia?.row.stackups[path]?.message ?? "The via does not fit \(Self.baseName(path)).")
        }
        return ((stack, overlay), nil)
    }

    /// The via as the cut-away's overlay: the first to the last copper row, hole and pad in mm, the pills in `unit` as the Drills
    /// page writes them; nil when the stack has fewer than two copper layers.
    public nonisolated static func viaOverlay(_ via: ViaTemplate, in stack: PcbLayerStack, unit: LengthUnit) -> StackupCutawayGeometry.ViaOverlay? {
        let copper = stack.layers.filter(\.kind.isCopper)
        guard copper.count >= 2 else { return nil }
        return .init(start: copper[0].id, end: copper[copper.count - 1].id, hole: via.drill, pad: via.pad,
                     holeText: "⌀ " + length(via.drill, unit), padText: length(via.pad, unit))
    }

    /// The properties list (P1) of the selection.
    public var viaProperties: [(name: String, value: String)] {
        guard let via = selectedVia?.row.via else { return [] }
        var list: [(String, String)] = [
            ("Drill", "\(Self.length(via.drill, unit)) · plated"),
            via.middlePad == nil ? ("Pad (all layers)", Self.length(via.pad, unit))
                : ("Pad top / middle / bottom", [via.pad, via.middlePad!, via.bottomPad ?? via.pad].map { Self.length($0, unit) }.joined(separator: " / ")),
            ("Annular ring", Self.length(via.annularRing, unit)),
            ("Span", "L1 → last layer"),
            ("Mask", ["none": "Not tented", "top": "Tented top", "bottom": "Tented bottom", "both": "Tented top and bottom"][via.tenting.rawValue]!),
            ("Plane anti-pad", via.planeClearance.map { Self.length($0, unit) } ?? "Rule default"),
            ("Unused pads", via.removeUnusedPads ? "Removed on inner layers" : "Kept"),
            ("IPC-4761", via.ipc4761 == "none" ? "None" : "Type \(via.ipc4761)"),
        ]
        if via.inPad { list.append(("Via in pad", "Yes")) }
        if !via.description.isEmpty { list.append(("Description", via.description)) }
        return list
    }

    /// The summary grid (S2).
    public var viaSummary: [(name: String, value: String)] {
        let vias = (viaPage.report?.vias ?? []).map(\.via), included = vias.filter(\.include)
        let file = viaPage.report?.path.map { ($0 as NSString).lastPathComponent } ?? "Vias.PvLib"
        let selected = selectedVia?.row
        let worst = viaFits.compactMap { fit in fit.compatibility?.ratio.map { ($0, fit.name) } }.max { $0.0 < $1.0 }
        return [("Vias", "\(vias.count) in the file"),
                ("In this template", "\(included.count) · " + (included.first(where: \.isDefault).map { "\($0.name) default" } ?? "no default")),
                ("Selection", selected.map { "\($0.via.name) \(Self.viaSizes($0.via, unit))" } ?? "None"),
                ("Max aspect ratio", worst.map { "\(Self.ratio($0.0)) : 1 (\($0.1))" } ?? "—"),
                ("Limit", viaPage.report?.maxAspectRatio.map { "\(Self.ratio($0)) : 1" } ?? "—"),
                ("Format", viaPage.report?.conversionDrops.map { "\(file) · converted to .PvLib at the first edit" + ($0.isEmpty ? "" : "; drops \($0.joined(separator: ", "))") }
                    ?? "\(file) · pad via library, read and write"),
                ("Pads", viaPage.report.map { "\($0.pads.count) · read only" } ?? "—")]
    }

    // MARK: Edits

    /// The row actions take the via's name (a reload between the click and the edit cannot move them to another via).
    private func viaNamed(_ name: String) -> ViaTemplate? {
        let via = viaRows.first { $0.row.via.name == name }?.row.via
        if via == nil { viaPage.error = "No via named \(name)" }
        return via
    }

    public func setViaIncluded(named name: String, _ include: Bool) async {
        guard viaNamed(name) != nil else { return }
        viaPage.error = await editVias(select: nil) { try ProjectTemplate.setViaIncluded(named: name, include, in: $0) }
    }

    /// The star: makes the via the default, or clears the default when it already is.
    public func toggleDefaultVia(named name: String) async {
        guard let via = viaNamed(name) else { return }
        let target = via.isDefault ? nil : via.name
        viaPage.error = await editVias(select: nil) { try ProjectTemplate.setDefaultVia(named: target, in: $0) }
    }

    /// A copy of the via's record named "<name>_2" (the first free number), not the default, added and selected.
    public func duplicateVia(named name: String) async {
        guard let via = viaNamed(name) else { return }
        let copy = uniqueViaName(via).name
        viaPage.error = await editVias(select: copy) { try ProjectTemplate.duplicateVia(named: name, as: copy, in: $0) }
    }

    /// Removes the via; the sheet editing it closes.
    public func deleteVia(named name: String) async {
        let error = await editVias(select: nil) { try ProjectTemplate.removeVia(named: name, in: $0) }
        if viaPage.draft != nil { if let error { viaPage.draft?.error = error } else { viaPage.draft = nil } } else { viaPage.error = error }
    }

    /// Opens the edit sheet on the via at `index`, or on a new through via (drill 0.30 mm, pad 0.60 mm, the dynamic name, or
    /// "<name>_2" when a via has it).
    public func beginViaDraft(_ index: Int?) {
        if let index, let via = viaRows.first(where: { $0.index == index })?.row.via { viaPage.draft = ViaDraft(original: via.name, via: via, unit: unit) }
        else if index == nil { viaPage.draft = ViaDraft(original: nil, via: uniqueViaName(ViaTemplate(drill: 0.3, pad: 0.6)), unit: unit) }
    }

    /// Adds or updates the draft's via (a template without a via library gets `Vias/Vias.PvLib`), then selects it and closes
    /// the sheet; a refusal stays in the sheet and writes nothing.
    public func saveViaDraft() async {
        guard var draft = viaPage.draft else { return }
        guard let via = draft.resolved(unit) else { viaPage.draft = draft; return }
        let original = draft.original, snapshot = draft, select = via.name.isEmpty ? draft.namePreview(unit) : via.name
        if let error = await editVias(select: select, { folder in
            if let original { try ProjectTemplate.updateVia(named: original, in: folder) { snapshot.apply(via, to: &$0) } } else { try ProjectTemplate.addVia(via, to: folder) }
        }) { draft.error = error; viaPage.draft = draft } else { viaPage.draft = nil }
    }

    /// `via` with its name (or its dynamic name) free: as is, else an own name with "_2", "_3"... added.
    public func uniqueViaName(_ via: ViaTemplate) -> ViaTemplate {
        let taken = Set((viaRows.map(\.row.via.name) + (viaPage.report?.pads.map(\.name) ?? [])).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let base = via.name.isEmpty ? via.generatedName : via.name
        guard taken.contains(base.lowercased()) else { return via }
        var via = via, n = 2
        while taken.contains("\(base)_\(n)".lowercased()) { n += 1 }
        via.name = "\(base)_\(n)"; via.dynamicName = false
        return via
    }

    /// Runs a Vias page edit off the main actor while it leases the folder, then reloads and selects `select` if it exists;
    /// returns the refusal (nil only when it succeeded; a skipped edit says why, so a sheet stays open).
    private func editVias(select: String?, _ edit: @escaping @Sendable (URL) throws -> Void) async -> String? {
        guard !isClosed else { return "The template tab is closed" }
        guard !stackupBusy else { return "Another edit is running" }
        let url = url, lease = DocumentStore.Owner.make()
        scopes.share(covering: url.path, for: lease)
        defer { scopes.release(lease) }
        stackupBusy = true
        defer { stackupBusy = false }
        var refusal: String?
        let started = viaPage.selection
        do { try await Task.detached { try edit(url) }.value } catch { refusal = String(describing: error) }
        // The new selection applies only to the reload this edit caused, and not over a choice made meanwhile (a load moves the
        // selection itself only when the started one is gone).
        let published = await load()
        if refusal == nil, published, let select, viaPage.selection == started || !viaRows.contains(where: { $0.row.via.name == started }),
           viaRows.contains(where: { $0.row.via.name == select }) { viaPage.selection = select }
        return refusal
    }

    // MARK: Values

    /// "0.3 / 0.6 mm": drill / pad in `unit` (the template's).
    public nonisolated static func viaSizes(_ via: ViaTemplate, _ unit: LengthUnit) -> String { "\(number(via.drill, unit)) / \(number(via.pad, unit)) \(unit.rawValue)" }
    nonisolated static func ratio(_ value: Double) -> String { PropertyFormat.number(value, digits: 2, locale: Locale(identifier: "en_US_POSIX")) }
    nonisolated static func baseName(_ path: String) -> String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
}
