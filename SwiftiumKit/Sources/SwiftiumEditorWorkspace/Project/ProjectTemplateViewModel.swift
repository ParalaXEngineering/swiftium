import Foundation
import SwiftiumDerived
import SwiftiumEditorPCB
import Observation
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor

/// An open `.PrjTpl` tab (start-page S1b, plan D7): the template's pages in the main area, read and checked off the main
/// actor. Its security-scoped access is leased to `owner` (`BoardViewModel.openTemplate`) until the tab closes.
@MainActor @Observable public final class ProjectTemplateViewModel {
    public enum Page: String, CaseIterable, Hashable, Sendable {
        case home, sheetTemplate, sheets, library, boards, stackups, vias, rules, outputs
        public var title: String {
            switch self {
            case .home: "Home"
            case .sheetTemplate: "Sheet Template"
            case .sheets: "Default Sheets"
            case .library: "Library"
            case .boards: "Board Templates"
            case .stackups: "Stackups"
            case .vias: "Vias"
            case .rules: "Rules"
            case .outputs: "Outputs"
            }
        }
        public var icon: String {
            switch self {
            case .home: "house"
            case .sheetTemplate: "sw.schematic-sheet"
            case .sheets: "doc.on.doc"
            case .library: "sw.sql-database"
            case .boards: "sw.board-outline"
            case .stackups: "sw.stackup"
            case .vias: "sw.via"
            case .rules: "sw.design-rule"
            case .outputs: "sw.run-output-job"
            }
        }
        /// The template entries this page lists (nil: Home and Default Sheets, which are not files).
        public var category: ProjectTemplate.Category? {
            switch self {
            case .home, .sheets: nil
            case .sheetTemplate: .sheetTemplate
            case .library: .library
            case .boards: .boards
            case .stackups: .stackups
            case .vias: .vias
            case .rules: .rules
            case .outputs: .outputs
            }
        }
    }

    /// The resolved folder (the tab's path) and the URL it was opened with (bookmarked for the session and New Project).
    public let url: URL
    public let pickedURL: URL
    public let owner = DocumentStore.Owner.make()
    /// A bar request belongs to the page that issued it: a page change drops one left unhandled.
    public var page = Page.home { didSet { if page != oldValue { barRequest = nil } } }
    public var error: String?
    public private(set) var template: ProjectTemplate?
    /// The last check of the folder, nil before it finishes.
    public private(set) var issues: [ProjectTemplate.Issue]?
    /// template.json's modification date, read with the manifest (Home's "Modified" cell); nil before the load.
    public private(set) var modified: Date?
    public private(set) var busy = false
    public private(set) var isClosed = false
    @ObservationIgnored let scopes: SecurityScopes
    @ObservationIgnored private var generation = 0
    /// Reads and checks the folder off the main actor (tests substitute a gated one).
    @ObservationIgnored public var reader: @Sendable (URL) async throws -> (ProjectTemplate, [ProjectTemplate.Issue]) = { url in
        let template = try ProjectTemplate.load(from: url)
        return (template, await template.check(in: url))
    }

    public init(url: URL, pickedURL: URL, scopes: SecurityScopes) {
        self.url = url; self.pickedURL = pickedURL; self.scopes = scopes
        previewControls.fitAll = true  // every item shows whole (the canvas fits each document's scene when it installs it)
    }
    /// Backstop only: closing the tab (`close`) releases the grant.
    isolated deinit { scopes.release(owner) }

    public var name: String { template?.name ?? url.deletingPathExtension().lastPathComponent }

    /// Reads and checks the folder (Check runs it again, so the result describes the files on disk now); a failure keeps the
    /// previous template and shows the error on Home. Only the latest load of an open tab publishes; returns whether this one did.
    @discardableResult public func load() async -> Bool {
        guard !isClosed else { return false }
        generation += 1
        let run = generation, url = url, reader = reader
        busy = true
        defer { if run == generation { busy = false } }
        // The read leases the folder itself: closing the tab meanwhile cannot end its access.
        let lease = DocumentStore.Owner.make()
        scopes.share(covering: url.path, for: lease)
        defer { scopes.release(lease) }
        do {
            let (template, issues, stackups, rules, vias, boards, outputs, sheetTemplate, links, modified) = try await Task.detached {
                let (template, issues) = try await reader(url)
                let date = (try? url.appending(path: ProjectTemplate.manifestName).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return (template, issues, ProjectTemplateViewModel.readStackups(template, issues: issues, in: url),
                        await ProjectTemplate.readRules(template, issues: issues, in: url), ProjectTemplate.readVias(template, issues: issues, in: url),
                        await ProjectTemplate.readBoards(template, issues: issues, in: url),
                        ProjectTemplate.readOutputs(template, issues: issues, in: url), ProjectTemplate.readSheetTemplates(template, issues: issues, in: url), template.libraryStatus(in: url), date)
            }.value
            guard run == generation else { return false }
            self.modified = modified
            self.template = template; self.issues = issues; stackupFiles = stackups; ruleReport = rules; sheetTemplateReports = sheetTemplate; libraryLinks = links; error = nil
            viaPage.read(vias)
            boardPage.read(boards, boards: template.boards)
            boardPage.form.unit = template.unit ?? .mm
            outputPage.read(outputs, outputs: template.outputs)
            if !rules.files.contains(where: { $0.path == ruleSelection }) { ruleSelection = rules.files.first?.path }
            revision += 1
            if !(stackupSelection.map { template.stackups.indices.contains($0) } ?? false) {
                stackupSelection = template.stackups.firstIndex { $0.isDefault == true } ?? template.stackups.indices.first
            }
        } catch {
            guard run == generation else { return false }
            self.error = "Cannot open template \(url.lastPathComponent): \(error.localizedDescription)"
        }
        return true
    }

    /// The tab closed: no load publishes any more and the grant is released.
    /// Work not on disk yet: a manifest edit in flight or an open via edit sheet. Every other template edit is written through.
    public var hasUnsavedWork: Bool { stackupBusy || viaPage.draft != nil }

    public func close() { isClosed = true; generation += 1; busy = false; closeOutputJobs(); scopes.release(owner) }

    // MARK: Display

    public func entries(_ category: ProjectTemplate.Category) -> [ProjectTemplate.Entry] { (template?.entries ?? []).filter { $0.category == category } }
    public func count(_ page: Page) -> Int {
        guard let template else { return 0 }
        if page == .sheets { return template.schematic.sheets.count }
        if page == .vias { return viaPage.report?.vias.count ?? 0 }
        return page.category.map { entries($0).count } ?? 0
    }
    /// The check's error for a referenced file, "Found", or nil before the check.
    public func status(_ path: String) -> (text: String, ok: Bool)? {
        guard let issues else { return nil }
        if let issue = issues.first(where: { $0.path == path && $0.severity == .error }) { return (issue.message, false) }
        return ("Found", true)
    }
    public var fileCheck: String {
        guard let issues else { return "Not checked" }
        let missing = issues.filter { $0.severity == .error && $0.path != nil }.count
        return missing == 0 ? "All found" : "\(missing) missing or unreadable"
    }
    public var databaseCheck: String {
        let links = (template?.library.links ?? []).filter { $0.path.lowercased().hasSuffix(".dblib") }
        guard !links.isEmpty else { return "No database link" }
        guard let issues else { return "Not checked" }
        return issues.contains { issue in issue.severity == .error && links.contains { $0.path == issue.path } } ? "DbLib missing or unreadable" : "Found; connection not checked"
    }
    public var structureErrors: [ProjectTemplate.Issue] { (issues ?? []).filter { $0.severity == .error && $0.path == nil } }

    // MARK: Unit

    /// The template-wide unit every template page shows lengths in (template.json `unit`; absent = mm).
    public var unit: LengthUnit { template?.unit ?? .mm }
    /// The last unit toggle's refusal (Home).
    public var unitError: String?
    /// Home's mm | mils toggle: writes template.json `unit` (refused on a built-in), then reloads.
    public func setUnit(_ unit: LengthUnit) async {
        guard unit != self.unit else { return }
        await editRules(error: \.unitError) { try ProjectTemplate.setUnit(unit, in: $0) }
    }

    /// The one formatter of the template pages: a stored mm length in `unit` ("0.3 mm", "11.81 mil"); `number` without the unit.
    public nonisolated static func length(_ mm: Double, _ unit: LengthUnit) -> String { number(mm, unit) + " " + unit.rawValue }
    public nonisolated static func number(_ mm: Double, _ unit: LengthUnit) -> String {
        PropertyFormat.number(mm * LengthUnit.mm.ticks / unit.ticks, digits: unit == .mm ? 4 : 2)
    }
    /// The reverse, for inputs: text typed in `unit` (or naming mm or mil) in mm, to 0.1 µm (so 0.3 stays 0.3), or nil.
    public nonisolated static func millimetres(_ text: String, _ unit: LengthUnit) -> Double? {
        PropertyFormat.parseLength(text, unit).map { (Double($0) / LengthUnit.mm.ticks * 10_000).rounded() / 10_000 }
    }

    /// Home's fixed summary bar: exactly 8 cells (the mockup's "Used by" is absent: projects keep no link, D6; its place is
    /// "Template structure"). `tone` colours a check that found everything (good) or a problem (warning).
    public var homeSummary: [(name: String, value: String, tone: Tone)] {
        guard let template else { return [] }
        let sheets = template.schematic.sheets.count, hasBoard = template.boards.contains { $0.include && $0.isDefault == true }
        let stackup = stackupRows.first { $0.include && $0.isDefault }
        let ruleFiles = ruleFiles.count(where: \.include)
        let vias = viaPage.report?.vias.map(\.via) ?? [], standard = vias.first(where: \.isDefault)
        let structure = structureErrors.count
        return [("A new project will contain", "\(sheets) sheet\(sheets == 1 ? "" : "s") · " + (hasBoard ? "1 board" : "no board"), .plain),
                ("Default stackup", stackup.map { $0.thickness.isEmpty ? $0.name : "\($0.name) · \($0.thickness)" } ?? "None", .plain),
                ("Rules", ruleIncomplete ?? "\(mergedRuleCount) from \(ruleFiles) file\(ruleFiles == 1 ? "" : "s")", ruleIncomplete == nil ? .plain : .warning),
                ("Vias", vias.isEmpty ? "None" : "\(vias.count) type\(vias.count == 1 ? "" : "s")" + (standard.map { " · \($0.name) by default" } ?? ""), .plain),
                ("Referenced files", fileCheck, fileCheck == "All found" ? .good : fileCheck == "Not checked" ? .plain : .warning),
                ("Component database", databaseCheck, databaseCheck.hasPrefix("Found") ? .good : databaseCheck.hasSuffix("unreadable") ? .warning : .plain),
                ("Modified", modified.map { RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: .now) } ?? "—", .plain),
                ("Template structure", issues == nil ? "Not checked" : structure == 0 ? "Valid" : "\(structure) problem\(structure == 1 ? "" : "s")",
                 issues == nil ? .plain : structure == 0 ? .good : .warning)]
    }

    // MARK: Stackups page (S3)

    /// A stackup entry's file as read with the template: its stack and via span kinds, or why it cannot be shown.
    public struct StackupRead: Sendable {
        public var stack: PcbLayerStack?
        public var spanKinds: [String] = []
        public var error: String?
    }
    /// One row of the Stackups page: a manifest entry (`index` in `stackups`) and its file.
    public struct StackupRow: Identifiable {
        public let index: Int, path: String, include: Bool, isDefault: Bool
        public let read: StackupRead?
        /// The template's unit.
        public let unit: LengthUnit
        public var id: Int { index }
        public var name: String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
        public var stack: PcbLayerStack? { read?.stack }
        /// Not read yet (the load that lists it is publishing) or unreadable.
        public var error: String? { read == nil ? "Not read" : read?.error }
        /// Several substacks: rigid-flex (the keys `StackupFile.extract` refuses).
        public var isFlex: Bool {
            guard let stack else { return false }
            return [#"^V9_SUBSTACK\d+_ID$"#, #"^LAYERSUBSTACK_V8_\d+ID$"#].map { pattern in
                stack.raw.count { $0.key.range(of: pattern, options: .regularExpression) != nil }
            }.max()! > 1
        }
        /// "62.99 mil" or "1.6 mm": the template's unit.
        public var thickness: String { stack.map { PropertyFormat.length($0.totalThicknessTicks, unit) } ?? "" }
        /// "1.60 mm · 4 layers · 0 planes".
        public var subtitle: String {
            guard let stack else { return "" }
            let planes = stack.layers.count { $0.kind == .plane }, layers = stack.copperLayerCount
            return "\(thickness) · \(layers) layer\(layers == 1 ? "" : "s") · \(planes) plane\(planes == 1 ? "" : "s")"
        }
        /// "2 impedance profiles · S50 50 Ω, D90 90 Ω", or "None".
        public var profiles: String {
            guard let stack, !stack.impedanceProfiles.isEmpty else { return "None" }
            let facts = ImpedanceFacts(stack: stack, rules: []), n = stack.impedanceProfiles.count
            return "\(n) impedance profile\(n == 1 ? "" : "s") · " + stack.impedanceProfiles.map { p in
                p.targetOhms.map { "\(facts.name(p)) \($0.formatted()) Ω" } ?? facts.name(p)
            }.joined(separator: ", ")
        }
        /// "1 drill span · through", or "None".
        public var spans: String {
            let kinds = read?.spanKinds ?? []
            guard !kinds.isEmpty else { return "None" }
            var named: [String] = []
            for kind in kinds {
                let text = ["Thru": "through", "Back drill": "back-drilled"][kind] ?? kind.lowercased()
                if !named.contains(text) { named.append(text) }
            }
            return "\(kinds.count) drill span\(kinds.count == 1 ? "" : "s") · " + named.joined(separator: ", ")
        }
    }

    /// Each stackup entry's file by manifest path, read with the template.
    public private(set) var stackupFiles: [String: StackupRead] = [:]
    /// The Vias page's read, selection, edit sheet and refusal (S6, ProjectTemplateVias.swift).
    public var viaPage = ViaPage()
    /// The Board Templates page's reads, selection and form (ProjectTemplateBoards.swift).
    public var boardPage = BoardPage()
    /// The Outputs page's reads and selection (ProjectTemplateOutputs.swift).
    public var outputPage = OutputPage()
    /// The Outputs page's job editor models by manifest path (`openOutputJobs`), kept while the tab is open.
    public internal(set) var outputJobs: [String: Result<OutputsModel, Error>] = [:]
    /// The selected row (an index in `stackups`); kept across reloads while it exists, else the default or first entry.
    public var stackupSelection: Int? { didSet { if oldValue != stackupSelection { stackupLayer = nil; stackupProfile = nil } } }
    /// The Layer Stack view's layer and impedance profile (its page and cut-away are the window's, as a Layer Stack tab's).
    public var stackupLayer: PcbLayerStack.Layer.ID?
    public var stackupProfile: Int?
    /// The shown file's editor (`stackupEditor`), by manifest path.
    @ObservationIgnored var fileEditor: (path: String, editor: StackupFileEditor)?
    /// True while any template manifest edit (stackups or rules) runs.
    public internal(set) var stackupBusy = false
    /// The last Stackups page edit's refusal.
    public var stackupError: String?
    /// The last Default Sheets / Library page edit's refusal.
    public var sheetError: String?
    public var libraryError: String?
    /// The library links' found / missing state read with the template, and the selected link's manifest path.
    public internal(set) var libraryLinks: [ProjectTemplate.LibraryLinkStatus] = []
    public var librarySelection: String?
    /// The Default Sheets page's selected sheet (an index in `schematic.sheets`).
    public var sheetSelection = 0
    /// The real document canvas of Sheet Template, Default Sheets and Board Templates (`loadPreview`): every item's last build
    /// by item (`PreviewKey.item`), built ahead so picking an item shows its scene in the same frame; the canvas's controls (pan,
    /// zoom, fit, layers; the View menu's Zoom commands reach them through `CommandContext.controls`).
    public private(set) var previews: [String: Preview] = [:]
    public let previewControls = CanvasControls()
    @ObservationIgnored private var previewBuilds = 0
    /// The item of every build's revision, older builds included (the canvas may still draw one).
    @ObservationIgnored public private(set) var previewRevisionItems: [Int: String] = [:]
    /// A bar action the page presents (a sheet, a file picker, a rename field, a confirmation), cleared by the page.
    public var barRequest: BarRequest?

    public var stackupRows: [StackupRow] {
        (template?.stackups ?? []).enumerated().map { index, entry in
            StackupRow(index: index, path: entry.path, include: entry.include, isDefault: entry.isDefault == true, read: stackupFiles[entry.path], unit: unit)
        }
    }

    /// The Stackups page's summary: count, included and default, the selection, symmetry (`asymmetry` text, nil when symmetric
    /// or unreadable), format and import source.
    public var stackupSummary: [(name: String, value: String)] {
        let rows = stackupRows, selected = rows.first { $0.index == stackupSelection }
        let included = rows.count(where: \.include), standard = rows.first(where: \.isDefault)
        return [("Stackups", "\(rows.count) in the template"),
                ("Included", "\(included) · " + (standard.map { "\($0.name) by default" } ?? "no default")),
                ("Selection", selected.map { row in row.stack.map { "\($0.copperLayerCount) layers · \(row.thickness)" } ?? "Unreadable" } ?? "None"),
                ("Symmetry", selected?.stack.map { StackupLayerFacts(stack: $0).asymmetry ?? "Symmetric" } ?? "—"),
                ("Format", ".stackup (layer stack file)"),
                ("Import", "PcbDoc")]
    }

    /// Reads every stackup entry (off the main actor, within the load's folder lease); a file the check reports missing,
    /// unreadable or outside the folder is not read. The stack carries the file's spans as its drill pairs (Drills page).
    public nonisolated static func readStackups(_ template: ProjectTemplate, issues: [ProjectTemplate.Issue], in folder: URL) -> [String: StackupRead] {
        var reads: [String: StackupRead] = [:]
        for entry in template.stackups {
            if let issue = issues.first(where: { $0.path == entry.path && $0.isFileAccess }) { reads[entry.path] = StackupRead(error: issue.message); continue }
            do {
                let file = try StackupFile.read(folder.appending(path: entry.path))
                var stack = file.stack
                stack.drillPairs = file.drillPairs
                reads[entry.path] = StackupRead(stack: stack, spanKinds: file.spanKinds)
            } catch { reads[entry.path] = StackupRead(error: String(describing: error)) }
        }
        return reads
    }

    /// `base`, or "<base> 2", "<base> 3"... when an entry already has that file name.
    public func uniqueStackupName(_ base: String) -> String { Self.unique(base, taken: stackupRows.map(\.name)) }

    static func unique(_ base: String, taken names: [String]) -> String {
        let taken = Set(names.map { $0.lowercased() })
        var name = base, n = 1
        while taken.contains(name.lowercased()) { n += 1; name = "\(base) \(n)" }
        return name
    }

    public func setStackupIncluded(_ index: Int, _ include: Bool) async {
        guard let path = stackupRows.first(where: { $0.index == index })?.path else { return }
        await editStackups { try ProjectTemplate.setStackupIncluded(path, include, in: $0); return nil }
    }

    /// The star: makes the entry the default, or clears the default when it already is.
    public func toggleDefaultStackup(_ index: Int) async {
        guard let row = stackupRows.first(where: { $0.index == index }) else { return }
        let path = row.isDefault ? nil : row.path
        await editStackups { try ProjectTemplate.setDefaultStackup(path, in: $0); return nil }
    }

    /// Adds a starter, a PcbDoc's stack (the picked file's access is started for the read) or a copy, then selects it.
    public func addStackup(_ source: ProjectTemplate.StackupSource, named name: String) async {
        await editStackups { folder in
            var picked: URL?
            if case .pcbDoc(let url) = source, SecurityScopedAccess.platform.start(url) { picked = url }
            defer { if let picked { SecurityScopedAccess.platform.stop(picked) } }
            return try await ProjectTemplate.addStackup(source, named: name, to: folder)
        }
    }

    /// Adds a fab profile's stackup, rules and via (`ProjectTemplate.addFabProfile`; the fab profile picker), then reloads. One edit at a
    /// time like the pages' others; a refusal shows on the page it was opened from (`onRules`: the Rules page).
    public func addFabProfile(_ profile: FabProfile, layers: Int, thickness: Double, buildUp: String? = nil, onRules: Bool = false) async {
        if onRules { await editRules { _ = try await ProjectTemplate.addFabProfile(profile, layers: layers, thickness: thickness, buildUp: buildUp, to: $0) } }
        else { await editStackups { _ = try await ProjectTemplate.addFabProfile(profile, layers: layers, thickness: thickness, buildUp: buildUp, to: $0); return nil } }
    }

    /// Whether the template lists the profile's rule file and its build-up, by their `fab` / `profile` tags.
    /// ponytail: the via is not checked (the plan list shows it); a user-removed via does not unmark the row.
    public func isFabProfileAdded(_ profile: FabProfile, layers: Int, thickness: Double, buildUp: String? = nil) -> Bool {
        guard let stack = try? profile.stackup(layers: layers, thickness: thickness, buildUp: buildUp) else { return false }
        let stackTag = profile.stackupTag(stack)
        return template.map { t in
            t.rules.contains { $0.fab == profile.fab.rawValue && $0.profile == profile.id }
                && t.stackups.contains { $0.fab == profile.fab.rawValue && $0.profile == stackTag }
        } ?? false
    }

    /// Runs a Stackups page edit off the main actor while it leases the folder (closing the tab meanwhile cannot end the
    /// write), then reloads so the page and the navigator counts refresh; a refusal shows on the page. `edit` returns the
    /// manifest path to select, if any.
    private func editStackups(_ edit: @escaping @Sendable (URL) async throws -> String?) async {
        guard !isClosed, !stackupBusy else { return }
        let url = url, lease = DocumentStore.Owner.make()
        scopes.share(covering: url.path, for: lease)
        defer { scopes.release(lease) }
        stackupBusy = true
        defer { stackupBusy = false }
        var selected: String?
        do { selected = try await Task.detached { try await edit(url) }.value; stackupError = nil }
        catch { stackupError = String(describing: error) }
        await load()
        if let selected, let index = template?.stackups.firstIndex(where: { $0.path == selected }) { stackupSelection = index }
    }

    // MARK: Sheet Template page (S4)

    /// The sheet template files read with the template (`ProjectTemplate.readSheetTemplates`): the default first.
    public private(set) var sheetTemplateReports: [ProjectTemplate.SheetTemplateReport] = []
    /// The page's selected sheet template (manifest path); nil or gone selects the first.
    public var sheetTemplateSelection: String?
    /// The selected sheet template's report; nil when the template has none.
    public var sheetTemplateReport: ProjectTemplate.SheetTemplateReport? {
        sheetTemplateReports.first { $0.path == sheetTemplateSelection } ?? sheetTemplateReports.first
    }
    /// The last Sheet Template page edit's refusal.
    public var sheetTemplateError: String?

    /// Generates `Templates/<fileName>.SchDot` from the helper's options as the default (re-generating the generated file replaces it).
    public func generateSheetTemplate(_ options: SheetTemplateGenerator.Options, fileName: String) async {
        await editSheetTemplate { try await ProjectTemplate.setSheetTemplate(.generate(options), fileName: fileName, in: $0) }
    }
    /// Copies a picked `.SchDot` into the template (the picked file's access is started for the read): the default when the
    /// template has none or `replacing`, else a further sheet template (`ProjectTemplate.addSheetTemplate`), which is selected.
    public func importSheetTemplate(_ picked: URL, replacing: Bool = false) async {
        let further = !replacing && template?.schematic.sheetTemplate != nil
        await editSheetTemplate { folder in
            let scoped = SecurityScopedAccess.platform.start(picked)
            defer { if scoped { SecurityScopedAccess.platform.stop(picked) } }
            return further ? try ProjectTemplate.addSheetTemplate(importing: picked, in: folder)
                : try await ProjectTemplate.setSheetTemplate(.importFile(picked), fileName: nil, in: folder)
        }
    }
    /// Copies the selected sheet template as a further one and selects the copy.
    public func duplicateSheetTemplate() async {
        guard let path = sheetTemplateReport?.path else { return }
        await editSheetTemplate { try ProjectTemplate.duplicateSheetTemplate(path, in: $0) }
    }
    /// The selected further sheet template's kinds and include (nil keeps).
    public func setSheetTemplateUse(usedBy: [String]?, include: Bool?) async {
        guard let path = sheetTemplateReport?.path else { return }
        await editSheetTemplate { try ProjectTemplate.setSheetTemplateUse(path, usedBy: usedBy, include: include, in: $0); return path }
    }
    /// Copies a picked image beside the selected sheet template under its missing linked image's name (`locateLinkedImage`).
    public func locateLinkedImage(_ name: String, picked: URL) async {
        guard let path = sheetTemplateReport?.path else { return }
        await editSheetTemplate { folder in
            let scoped = SecurityScopedAccess.platform.start(picked)
            defer { if scoped { SecurityScopedAccess.platform.stop(picked) } }
            try ProjectTemplate.locateLinkedImage(name, for: path, from: picked, in: folder)
            return path
        }
    }
    /// Removes the selected sheet template: the default clears the sheet template and title block, a further one leaves the list;
    /// the files stay on disk.
    public func removeSheetTemplate() async {
        guard let report = sheetTemplateReport else { return }
        await editSheetTemplate { folder in
            if report.isDefault { try await ProjectTemplate.setSheetTemplate(nil, fileName: nil, in: folder) } else { try ProjectTemplate.removeSheetTemplate(report.path, in: folder) }
            return nil
        }
    }

    /// One manifest edit at a time (`stackupBusy`), off the main actor while the folder is leased, then a reload.
    private func editSheetTemplate(_ edit: @escaping @Sendable (URL) async throws -> String?) async {
        guard !isClosed, !stackupBusy else { return }
        let url = url, lease = DocumentStore.Owner.make()
        scopes.share(covering: url.path, for: lease)
        defer { scopes.release(lease) }
        stackupBusy = true
        defer { stackupBusy = false }
        do {
            let path = try await Task.detached { try await edit(url) }.value
            sheetTemplateError = nil; sheetTemplateSelection = path
        } catch { sheetTemplateError = String(describing: error) }
        await load()
    }

    // MARK: Preview canvas (Sheet Template, Default Sheets, Board Templates)

    /// One canvas item's build: its scene or why it cannot be drawn, a board's own layer names (its layer rail), the `modified`
    /// stamp it was built at, and its canvas revision (unique per build: the canvas finds a renderer built ahead by it).
    public struct Preview {
        public let scene: SemanticScene?, error: String?, layerNames: [PcbLayer: String], stamp: String, revision: Int
    }

    /// A canvas item (the page and its selection) and the `modified` stamp its build must have.
    public struct PreviewKey: Hashable, Sendable { public let item: String, stamp: String }

    /// What the page's canvas draws; nil when the page has no canvas or nothing drawable is selected (no sheet template or an
    /// unreadable one, an unreadable board).
    public var previewKey: PreviewKey? {
        let item: String? = switch page {
        case .sheetTemplate: sheetTemplateReport.flatMap { Self.previewItem($0) }
        case .sheets: template.flatMap { $0.schematic.sheets.indices.contains(sheetSelection) ? Self.previewItem(sheetSelection, $0.schematic.sheets[sheetSelection]) : nil }
        case .boards: boardRows.first { $0.index == boardPage.selection && $0.isReadable }.map { "boards:" + $0.path }
        default: nil
        }
        return item.map { PreviewKey(item: $0, stamp: previewStamp) }
    }
    private var previewStamp: String { modified.map { "\($0.timeIntervalSinceReferenceDate)" } ?? "" }
    // Locate changes the report, not the file: the missing images are part of the item.
    private static func previewItem(_ report: ProjectTemplate.SheetTemplateReport) -> String? {
        report.sheet == nil ? nil : "sheetTemplate:" + report.path + ":" + report.missingImages.joined(separator: ",")
    }
    private static func previewItem(_ index: Int, _ sheet: ProjectTemplate.Sheet) -> String { "sheets:\(index):" + sheet.name }

    /// The selected item's build. Another item not built yet has none (the canvas never shows the previous item); the same item
    /// shows its previous build while an edit's rebuild runs.
    private var selectedPreview: Preview? { previewKey.flatMap { previews[$0.item] } }
    public var previewScene: SemanticScene? { selectedPreview?.scene }
    public var previewRevision: Int { selectedPreview?.revision ?? 0 }
    public var previewError: String? { selectedPreview?.error }
    public var previewLayerNames: [PcbLayer: String] { selectedPreview?.layerNames ?? [:] }
    /// The selected item's build is missing or older than the template (the window bar says Loading...).
    public var previewLoading: Bool { previewKey.map { previews[$0.item]?.stamp != $0.stamp } ?? false }

    /// The canvas does not draw the selected item yet (`installed`: its `CanvasControls.installedRevision`): nothing is built
    /// for it, or the drawn build is another item's. The same item's previous build (an edit's rebuild running) counts as drawn.
    public func previewDrawsAnotherItem(installed: Int?) -> Bool {
        guard previewScene != nil else { return true }
        return installed != previewRevision && installed.flatMap { previewRevisionItems[$0] } != previewKey?.item
    }

    /// The canvas's controls while the page shows its canvas: the View menu's Zoom In, Zoom Out and Fit act on them.
    public var shownCanvasControls: CanvasControls? { previewKey != nil && previewScene != nil ? previewControls : nil }

    private typealias PreviewBuild = @Sendable () async throws -> (SemanticScene, [PcbLayer: String])
    /// Every page's canvas items with their scene builds: the sheet templates, the default sheets as creation writes them
    /// (`ProjectTemplate.previewSheet`), the readable boards.
    private func previewItems() -> [(item: String, build: PreviewBuild)] {
        guard let template else { return [] }
        let folder = url, theme = DisplaySettings.theme, names = sheetFileNames
        var items: [(item: String, build: PreviewBuild)] = []
        for report in sheetTemplateReports {
            guard let item = Self.previewItem(report), let sheet = report.sheet else { continue }
            let name = (report.path as NSString).lastPathComponent
            items.append((item, { (SchematicSceneBuilder.build(sheet, sourceName: name, theme: theme), [:]) }))
        }
        for (index, sheet) in template.schematic.sheets.enumerated() {
            let name = names[index] + ".SchDoc"
            items.append((Self.previewItem(index, sheet), { (SchematicSceneBuilder.build(try ProjectTemplate.previewSheet(sheet, in: template, folder: folder), sourceName: name, theme: theme), [:]) }))
        }
        for row in boardRows where row.isReadable {
            let path = row.path
            items.append(("boards:" + path, {
                let board = try await ProjectTemplate.board(at: path, in: folder)
                let names = board.layers.ids.compactMap { board.layers[$0] }.map { ($0.layer, $0.name) }
                return (PCBScene(board), Dictionary(names, uniquingKeysWith: { first, _ in first }))
            }))
        }
        return items
    }

    /// Builds every canvas item not built at the template's `modified` stamp, the selected one first (picked again after each
    /// build, so a new selection goes next), off the main actor within a lease of the folder, as the document tabs build theirs:
    /// a board through `PCBScene` on its PcbDoc, a sheet through `SchematicSceneBuilder` in the window's schematic theme with no
    /// project (`=Name` strings resolve as on a lone sheet). The browser runs it after each load; a newer load stops it (that
    /// load's run builds again). A build in flight when the run is cancelled still publishes.
    public func loadPreview() async {
        let stamp = previewStamp, items = previewItems(), listed = Set(items.map(\.item))
        if previews.keys.contains(where: { !listed.contains($0) }) { previews = previews.filter { listed.contains($0.key) } }
        let folder = url, lease = DocumentStore.Owner.make()
        scopes.share(covering: folder.path, for: lease)
        defer { scopes.release(lease) }
        while !Task.isCancelled {
            let selected = previewKey?.item
            let due = items.filter { previews[$0.item]?.stamp != stamp }
            guard let next = due.first(where: { $0.item == selected }) ?? due.first else { return }
            let build = next.build
            let result = await Task.detached { () -> Result<(SemanticScene, [PcbLayer: String]), Error> in
                do { return .success(try await build()) } catch { return .failure(error) }
            }.value
            guard stamp == previewStamp else { return }
            previewBuilds += 1
            previewRevisionItems[previewBuilds] = next.item
            switch result {
            case .success(let (scene, names)): previews[next.item] = Preview(scene: scene, error: nil, layerNames: names, stamp: stamp, revision: previewBuilds)
            case .failure(let error): previews[next.item] = Preview(scene: nil, error: String(describing: error), layerNames: [:], stamp: stamp, revision: previewBuilds)
            }
        }
    }

    // MARK: Rules page (S5)

    /// One rule entry of the manifest (`index` in `rules` = its priority order, 0 first) and its read.
    public struct RuleFileRow: Identifiable {
        public let index: Int, path: String, include: Bool, ruleCount: Int?, error: String?
        public var id: Int { index }
        public var name: String { (path as NSString).lastPathComponent }
        public var baseName: String { (name as NSString).deletingPathExtension }
        /// "2 rules", "1 rule", or the read error.
        public var subtitle: String { error ?? ruleCount.map { "\($0) rule\($0 == 1 ? "" : "s")" } ?? "Not read" }
    }

    public enum Tone: Sendable { case plain, good, warning }

    /// The rule files read and merged with the template (`ProjectTemplate.readRules`).
    public private(set) var ruleReport: ProjectTemplate.RuleReport?
    /// The selected rule file (a manifest path; kept across reloads while listed, else the first) and the window toolbar's
    /// By Object / By Rule state of its Design Rules view.
    public var ruleSelection: String?
    public var ruleConstraints = { var state = ConstraintsState(); state.page = .byRule; return state }()
    /// Every rule file's Design Rules content (`readRules`) by manifest path, with the load `revision` it was read at.
    public private(set) var ruleContents: [String: (revision: Int, state: Result<ConstraintsContent, Error>)] = [:]
    /// The selected file's content, by its path; nil before its first read. After an edit its previous read shows until it is read again.
    public var ruleContent: (path: String, state: Result<ConstraintsContent, Error>)? {
        selectedRuleFile.flatMap { file in ruleContents[file.path].map { (file.path, $0.state) } }
    }
    /// The selected file is readable and not read at this load yet (the window bar says Loading...).
    public var ruleLoading: Bool { selectedRuleFile.map { $0.error == nil && ruleContents[$0.path]?.revision != revision } ?? false }
    /// Counts published loads: the Rules page reads its file again after each (`readSelectedRule`).
    public private(set) var revision = 0
    /// One edit-busy state for every template manifest edit (stackups, rules and vias), so two edits never overlap.
    public var ruleBusy: Bool { stackupBusy }
    /// The last Rules page edit's or export's refusal.
    public var ruleError: String?

    public var ruleFiles: [RuleFileRow] {
        (ruleReport?.files ?? []).enumerated().map { RuleFileRow(index: $0, path: $1.path, include: $1.include, ruleCount: $1.ruleCount, error: $1.error) }
    }

    public var selectedRuleFile: RuleFileRow? { ruleFiles.first { $0.path == ruleSelection } }

    /// Reads every `.RUL` not read at this load, the selected one first (picked again after each read), off the main actor
    /// (within a lease of the folder) for the real Design Rules view, read-only: its rules with no classes or nets, against the
    /// default stackup's stack (else an empty one), so picking a file shows it at once. A file the load could not read is not
    /// read again (the page shows its error). The browser runs it after each load.
    public func readRules() async {
        let run = revision, folder = url, lease = DocumentStore.Owner.make()
        let stack = stackupRows.first(where: \.isDefault)?.stack ?? PcbLayerStack(source: nil, layers: [], drillPairs: [], raw: [], issues: [])
        let listed = Set(ruleFiles.map(\.path))
        if ruleContents.keys.contains(where: { !listed.contains($0) }) { ruleContents = ruleContents.filter { listed.contains($0.key) } }
        scopes.share(covering: folder.path, for: lease)
        defer { scopes.release(lease) }
        while !Task.isCancelled, run == revision {
            let due = ruleFiles.filter { $0.error == nil && ruleContents[$0.path]?.revision != run }
            guard let file = due.first(where: { $0.path == ruleSelection }) ?? due.first else { return }
            let path = file.path
            let state = await Task.detached { () -> Result<ConstraintsContent, Error> in
                Result { try ConstraintsContent(view: PcbConstraintView(rules: RuleFile.read(folder.appending(path: path)).rules, classes: PcbClasses(), stack: stack, nets: []),
                                                profiles: [], classCount: 0, pairCount: 0) }
            }.value
            guard run == revision else { return }
            ruleContents[path] = (run, state)
        }
    }

    public var mergedRuleCount: Int { ruleReport?.merge?.merged.rules.rules.count ?? 0 }
    /// Why the merged count is not the whole truth: an included file that could not be read, or the merge itself failed. nil = complete.
    public var ruleIncomplete: String? {
        if let file = ruleFiles.first(where: { $0.include && $0.error != nil }) { return "incomplete: \(file.name) unreadable" }
        return ruleReport?.mergeError.map { "merge failed: \($0)" }
    }
    public var duplicateCount: Int { ruleReport?.merge?.rows.count { if case .overridden = $0.status { true } else { false } } ?? 0 }
    /// "2 active files of 3".
    public var ruleActiveFiles: String {
        let files = ruleFiles, active = files.count(where: \.include)
        return "\(active) active file\(active == 1 ? "" : "s") of \(files.count)"
    }

    /// The Rules page's summary cells; `tone` colours Duplicates and Missing classes.
    public var ruleSummary: [(name: String, value: String, tone: Tone)] {
        let files = ruleFiles, report = ruleReport, duplicates = duplicateCount
        func named(_ classes: [RuleMerge.ClassName]) -> String {
            classes.map { $0.kind == .differentialPair ? "\($0.name) (differential pair)" : $0.kind == .component ? "\($0.name) (component)" : $0.name }
                .joined(separator: ", ")
        }
        let required = report?.merge?.requiredClasses ?? [], disabled = files.filter { !$0.include }.map(\.name)
        let missing: (String, Tone) = if let missing = report?.missingClasses { missing.isEmpty ? ("None", .good) : (named(missing), .warning) }
            else if let error = report?.boardError { ("Not checked: \(error)", .warning) }
            else { (report?.board == nil ? "Not checked: no default board" : "Not checked: the rules are not merged", .plain) }
        return [("Merged rules", "\(mergedRuleCount)", .plain),
                ("Duplicates", duplicates == 0 ? "None" : "\(duplicates) · resolved by order", duplicates == 0 ? .plain : .warning),
                ("Priority file", files.first(where: \.include)?.name ?? "None", .plain),
                ("Disabled", disabled.isEmpty ? "None" : disabled.joined(separator: ", "), .plain),
                ("Format", ".RUL rules file · read and write", .plain),
                ("Required classes", required.isEmpty ? "None" : named(required), .plain),
                ("Missing classes", missing.0, missing.1),
                ("Modified", report?.modified.map { RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: .now) } ?? "—", .plain)]
    }

    /// `base`, or "<base> 2", "<base> 3"... when an entry already has that file name.
    public func uniqueRuleName(_ base: String) -> String { Self.unique(base, taken: ruleFiles.map(\.baseName)) }

    public func setRuleIncluded(_ index: Int, _ include: Bool) async {
        guard let path = ruleFiles.first(where: { $0.index == index })?.path else { return }
        await editRules { try ProjectTemplate.setRuleFileIncluded(path, include, in: $0) }
    }

    /// Moves the entry to `target` (0 = highest priority).
    public func moveRule(_ index: Int, to target: Int) async {
        guard index != target, let path = ruleFiles.first(where: { $0.index == index })?.path else { return }
        await editRules { try ProjectTemplate.moveRuleFile(path, to: target, in: $0) }
    }

    /// Adds a picked `.RUL` or a PcbDoc's rules (the picked file's access is started for the read) as the last entry.
    public func addRule(_ source: ProjectTemplate.RuleSource, named name: String) async {
        await editRules { folder in
            let picked = switch source { case .file(let url), .pcbDoc(let url): url }
            let started = SecurityScopedAccess.platform.start(picked)
            defer { if started { SecurityScopedAccess.platform.stop(picked) } }
            _ = try await ProjectTemplate.addRuleFile(source, named: name, to: folder)
        }
    }

    /// Why Export is refused: an included file that could not be read would be silently left out of the merge.
    public var ruleExportBlocker: String? {
        ruleFiles.first { $0.include && $0.error != nil }.map { "Cannot export: \($0.name) could not be read" }
    }

    /// Writes the merged rules to "<template name> Rules.RUL" in the picked `folder`, never replacing a file; the folder's
    /// grant is leased for the write, as Duplicate does.
    public func exportRules(into folder: URL) async {
        guard let merged = ruleReport?.merge?.merged else { return }
        if let blocker = ruleExportBlocker { ruleError = blocker; return }
        let file = folder.appending(path: name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-") + " Rules.RUL")
        let lease = DocumentStore.Owner.make()
        if SecurityScopedAccess.platform.start(folder) { scopes.hold(folder, for: lease, writable: true) }
        defer { scopes.release(lease) }
        await editRules(reload: false) { _ in try await RuleFile.write(merged, to: file) }
    }

    /// Runs a Rules page edit off the main actor while it leases the template folder, then reloads (unless it only exported);
    /// a refusal shows on the page.
    func editRules(reload: Bool = true, error target: ReferenceWritableKeyPath<ProjectTemplateViewModel, String?> = \.ruleError,
                   _ edit: @escaping @Sendable (URL) async throws -> Void) async {
        guard !isClosed else { return }
        guard !stackupBusy else { self[keyPath: target] = "Another edit is running"; return }
        let url = url, lease = DocumentStore.Owner.make()
        scopes.share(covering: url.path, for: lease)
        defer { scopes.release(lease) }
        stackupBusy = true
        defer { stackupBusy = false }
        do { try await Task.detached { try await edit(url) }.value; self[keyPath: target] = nil }
        catch {
            self[keyPath: target] = switch error as? CommandError {
            case .refused(let reason)?: reason
            case .invalidArgument(let text)?: text
            default: String(describing: error)
            }
        }
        if reload { await load() }
    }
}
