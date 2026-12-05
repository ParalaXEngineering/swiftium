import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import Synchronization
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorSchematic
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@Suite(.serialized) @MainActor struct SheetSetupAppTests {
    @Test func sheetPropertyFieldsIncludeUnboundReferencesWithoutPersistingUntouchedDefaults() throws {
        var sheet = try SchematicDocument.newSheet().schematic
        for text in ["=PRJ_Revision","=PRJ_Status","=CurrentDate","=ProjectName+'text'","=title"] {
            var node = SchematicNode(recordKind: 4, content: .text(text)); node.parent = sheet.drawingOrder[0]
            sheet.drawingOrder.append(sheet.nodes.append(node))
        }
        let values = SheetSetupView.values(sheet)
        #expect(values["PRJ_Revision"] == "" && values["PRJ_Status"] == "")
        #expect(values["CurrentDate"] == nil && values["ProjectName+'text'"] == nil && values["title"] == nil)
        #expect(SheetSetupView.changed(values, from: values).isEmpty)
        var edited = values; edited["PRJ_Status"] = "Approved"
        #expect(SheetSetupView.changed(edited, from: values) == ["PRJ_Status":"Approved"])
    }
    /// QM-U5: Sheet Properties in the Inspector look (screenshots with SWIFTIUM_SHOTS=1) shows the sheet's size, orientation,
    /// template and parameters without editing anything.
    @Test(.isolatedSettings, .hostedWindow) func sheetPropertiesRendersInTheInspectorLook() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "S.SchDoc")
        var sheet = try SchematicDocument.newSheet(size: .a3)
        sheet = try SchematicEdit.parameters(["Title": "Power stage", "Revision": "B"]).apply(to: sheet)
        try sheet.preservingData(sheet.schematic).write(to: file)
        let model = BoardViewModel(); await model.openDocument(file)
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        for _ in 0..<400 where !(viewer.document != nil && viewer.isEditable) { try await Task.sleep(for: .milliseconds(25)) }
        try #require(viewer.document != nil && viewer.isEditable)
        let version = viewer.setupVersion
        #if os(macOS)
        let window = try await modalWindow(SheetSetupView(viewer: viewer), size: CGSize(width: 1200, height: 860))
        try modalShot(window, name: "QM-U5-mac-sheet")
        closeModalWindow(window)
        #else
        let window = try await modalWindow(SheetSetupView(viewer: viewer))
        try modalShot(window, name: "QM-U5-ipad-sheet")
        await closeModalWindow(window)
        #endif
        #expect(viewer.setupVersion == version && viewer.error == nil)
        #expect(SheetSetupView.values(try #require(viewer.document))["Title"] == "Power stage")
        _ = await model.closeAll()
    }

    /// QM-U5b: Sheet Properties reads a custom sheet's options (screenshots with SWIFTIUM_SHOTS=1): custom size, margin, zones,
    /// border and title block, colours and unit, without editing anything.
    @Test(.isolatedSettings, .hostedWindow) func sheetOptionsRenderFromTheSheet() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Custom.SchDoc")
        var sheet = try SchematicDocument.newSheet(size: .a3)
        sheet = try SchematicEdit.sheetOptions(.init(useCustomSheet: true, customWidth: 120_000_000, customHeight: 80_000_000, xZones: 8, yZones: 5,
                                                     marginWidth: 3_000_000, titleBlockStyle: 1, referenceZoneStyle: 1, sheetColor: 16_777_215, displayUnit: 1)).apply(to: sheet)
        try sheet.preservingData(sheet.schematic).write(to: file)
        let model = BoardViewModel(); await model.openDocument(file)
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        for _ in 0..<400 where !(viewer.document != nil && viewer.isEditable) { try await Task.sleep(for: .milliseconds(25)) }
        try #require(viewer.document != nil && viewer.isEditable)
        let draft = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion, unit: .mil)
        #expect(draft.options.useCustom && draft.options.width == PropertyFormat.length(120_000_000, .mil) && draft.options.margin == PropertyFormat.length(3_000_000, .mil))
        #expect(draft.options.xZones == "8" && draft.options.yZones == "5" && draft.options.borderOn && draft.options.titleBlockOn && draft.options.titleBlockStyle == 1)
        #expect(draft.options.referenceZonesOn && draft.options.referenceZoneStyle == 1 && draft.options.sheetColor == "#FFFFFF" && draft.options.displayUnit == 1)
        #expect(draft.edits.isEmpty)
        let version = viewer.setupVersion
        #if os(macOS)
        let window = try await modalWindow(SheetSetupView(viewer: viewer), size: CGSize(width: 1200, height: 1000))
        try modalShot(window, name: "QM-U5b-mac")
        closeModalWindow(window)
        #else
        let window = try await modalWindow(SheetSetupView(viewer: viewer))
        try modalShot(window, name: "QM-U5b-ipad")
        await closeModalWindow(window)
        #endif
        #expect(viewer.setupVersion == version && viewer.error == nil)
        _ = await model.closeAll()
    }

    /// QM-U5b: every sheet option commits on Done in one edit with the other sheet changes, saves and reopens; one undo restores
    /// them all; a typed value out of range blocks Done; turning the custom size off again restores the standard size.
    @Test(.isolatedSettings) func sheetOptionsCommitOnDoneSaveAndUndoInOneStep() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, file) = try await editableSheet(in: folder)
        func properties(_ sheet: Schematic) -> [String: String] { sheet.nodes[sheet.drawingOrder[0]]?.properties ?? [:] }
        let original = try #require(viewer.document), originalOptions = SheetOptionValues(sheet: original, unit: .mil)
        let draft = SheetSetupDraft(sheet: original, base: viewer.setupVersion, unit: .mil)
        #expect(draft.edits.isEmpty && !draft.options.useCustom && draft.options.borderOn && draft.options.referenceZonesOn)
        draft.parameters["Title"] = "Inverter"
        draft.options.useCustom = true
        draft.options.width = "12000 mil"; draft.options.height = "8000 mil"; draft.options.margin = "300 mil"
        draft.options.xZones = "99"
        #expect(draft.optionEdit.problem != nil)
        draft.options.xZones = "8"; draft.options.yZones = "5"
        draft.options.borderOn = false; draft.options.titleBlockOn = false; draft.options.titleBlockStyle = 1
        draft.options.referenceZonesOn = false; draft.options.referenceZoneStyle = 1; draft.options.showTemplateGraphics = true
        draft.options.sheetColor = "#FFFFFF"; draft.options.borderColor = "#FF0000"; draft.options.displayUnit = 1
        #expect(draft.optionEdit.problem == nil && draft.edits.count == 2)
        let expected = ["USECUSTOMSHEET": "T", "CUSTOMX": "1200", "CUSTOMY": "800", "CUSTOMMARGINWIDTH": "30", "CUSTOMXZONES": "8", "CUSTOMYZONES": "5",
                        "BORDERON": "F", "TITLEBLOCKON": "F", "DOCUMENTBORDERSTYLE": "1", "REFERENCEZONESON": "T", "REFERENCEZONESTYLE": "1",
                        "SHOWTEMPLATEGRAPHICS": "T", "AREACOLOR": "16777215", "COLOR": "255", "DISPLAY_UNIT": "1"]
        func stored(_ sheet: Schematic) -> Bool { let p = properties(sheet); return expected.allSatisfy { p[$0.key] == $0.value } }
        #expect(await within("Done") { await viewer.perform(draft.edits, base: draft.base, label: "Sheet properties") })
        #expect(await shows(viewer) { stored($0) && SheetSetupView.values($0)["Title"] == "Inverter" })
        #expect(await within("save") { await viewer.save() })
        let reopened = try SchematicDocument(contentsOf: file).schematic
        #expect(stored(reopened) && SheetOptionValues(sheet: reopened, unit: .mil) == draft.options)
        guard case let .sheet(width, height, _)? = reopened.nodes[reopened.drawingOrder[0]]?.content else { Issue.record("Missing sheet"); return }
        #expect(width == 120_000_000 && height == 80_000_000)
        // One undo: the options and the parameter together.
        #expect(await within("undo") { await viewer.undo(); return true })
        #expect(await shows(viewer) { SheetOptionValues(sheet: $0, unit: .mil) == originalOptions && SheetSetupView.values($0)["Title"] == "Power stage" })
        #expect(await within("redo") { await viewer.redo(); return true })
        #expect(await shows(viewer) { stored($0) })
        // Custom off: the standard size (A4 landscape) comes back; the custom values stay stored.
        let off = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion, unit: .mil)
        off.options.useCustom = false
        #expect(off.edits.count == 1)
        #expect(await within("Done") { await viewer.perform(off.edits, base: off.base, label: "Sheet properties") })
        #expect(await shows(viewer) { sheet in
            let p = properties(sheet), a4 = SchematicSheetSize.a4.dimensions
            guard case let .sheet(w, h, _)? = sheet.nodes[sheet.drawingOrder[0]]?.content else { return false }
            return p["USECUSTOMSHEET"] == "F" && p["SHEETSTYLE"] == properties(original)["SHEETSTYLE"] && p["CUSTOMX"] == "1200" && w == a4.width && h == a4.height
        })
        #expect(await within("save") { await viewer.save() })
        #expect(await within("close") { await model.closeAll() })
    }

    /// QM-U5b review: a page edit keeps the custom size the modal shows; a removed pending template gives back the sheet's own
    /// options; a cleared dimension blocks Done; an absent colour shows "—" and black can then be chosen.
    @Test(.isolatedSettings) func sheetOptionsKeepWhatTheModalShows() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, _) = try await editableSheet(in: folder)
        func properties(_ sheet: Schematic) -> [String: String] { sheet.nodes[sheet.drawingOrder[0]]?.properties ?? [:] }
        func extent(_ sheet: Schematic) -> (Int64, Int64)? {
            guard case let .sheet(w, h, _)? = sheet.nodes[sheet.drawingOrder[0]]?.content else { return nil }; return (w, h)
        }
        #expect(await within("custom") { await viewer.perform([.sheetOptions(.init(useCustomSheet: true, customWidth: 120_000_000, customHeight: 80_000_000))], label: "Custom") })
        #expect(await shows(viewer) { properties($0)["USECUSTOMSHEET"] == "T" })
        // Custom off, another standard size, custom on again: the sheet stays custom.
        let page = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion, unit: .mil)
        page.options.useCustom = false; page.size = .a3; page.options.useCustom = true
        guard case let .sheetOptions(options)? = page.edits.last else { Issue.record("\(page.edits)"); return }
        #expect(options.useCustomSheet == true)
        #expect(await within("Done") { await viewer.perform(page.edits, base: page.base, label: "Sheet properties") })
        #expect(await shows(viewer) { properties($0)["USECUSTOMSHEET"] == "T" && extent($0).map { $0 == (120_000_000, 80_000_000) } == true })
        // A cleared width or zone count is refused; putting it back allows Done again.
        let cleared = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion, unit: .mil)
        let width = cleared.options.width
        cleared.options.width = ""
        #expect(cleared.optionEdit.problem != nil)
        cleared.options.width = width; cleared.options.xZones = ""
        #expect(cleared.optionEdit.problem != nil)
        cleared.options.xZones = SheetOptionValues(sheet: try #require(viewer.document), unit: .mil).xZones
        #expect(cleared.optionEdit.problem == nil && cleared.edits.isEmpty)
        // A template with its own size and colours, chosen then removed: Done commits only the removal, and the modal shows the
        // sheet's own options.
        let url = folder.appending(path: "Red.SchDot")
        var red = try SchematicDocument.newSheet(size: .a2)
        red = try SchematicEdit.sheetOptions(.init(useCustomSheet: false, sheetColor: 255, displayUnit: 1)).apply(to: red)
        try red.preservingData(red.schematic).write(to: url)
        let chosen = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion, unit: .mil)
        var own = chosen.options; own.showTemplateGraphics = false
        let ownSize = chosen.size
        try await chosen.chooseTemplate(named: "Red", access: nil) { try SchematicEdit.template(contentsOf: url) }
        #expect(chosen.options.sheetColor == "#FF0000" && !chosen.options.useCustom && chosen.size == .a2)
        chosen.removeTemplate()
        #expect(chosen.options == own && chosen.size == ownSize && ownSize == .a3 && chosen.edits.count == 1)
        #expect(await within("Done") { await viewer.perform(chosen.edits, base: chosen.base, label: "Sheet properties") })
        #expect(await shows(viewer) { SheetOptionValues(sheet: $0, unit: .mil) == own })
        // No colour keys: "—", untouched stays unwritten, black is a change.
        let bare = try SchematicDocument(data: schematicFixture(["|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial"])).schematic
        let colors = SheetSetupDraft(sheet: bare, base: viewer.setupVersion, unit: .mil)
        #expect(colors.options.sheetColor.isEmpty && colors.options.borderColor.isEmpty && colors.options.margin.isEmpty && colors.edits.isEmpty)
        colors.options.sheetColor = "#000000"
        #expect(colors.optionEdit.options == SchematicSheetOptions(sheetColor: 0))
        #expect(await within("save") { await viewer.save() })
        #expect(await within("close") { await model.closeAll() })
    }

    @MainActor private final class Box { var done: Bool? }
    /// `operation` within `seconds`, else an issue: a hung await fails the test rather than holding the test host.
    private func within(_ what: String, _ seconds: Int = 20, _ operation: @escaping @MainActor () async -> Bool) async -> Bool {
        let box = Box(); Task { box.done = await operation() }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while box.done == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        if box.done == nil { Issue.record("\(what) did not finish within \(seconds) s") }
        return box.done ?? false
    }
    /// The tab's sheet arrives with its scene after an edit: wait (10 s at most) for `condition` on it.
    private func shows(_ viewer: SheetViewer, _ condition: (Schematic) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(viewer.document.map(condition) ?? false), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        return viewer.document.map(condition) ?? false
    }
    private func page(_ sheet: Schematic) -> (String?, String?) {
        let root = sheet.nodes[sheet.drawingOrder[0]]; return (root?.properties["SHEETSTYLE"], root?.properties["WORKSPACEORIENTATION"])
    }

    /// An A4 landscape sheet with a stored "Custom" parameter, open and editable.
    private func editableSheet(in folder: URL) async throws -> (BoardViewModel, SheetViewer, URL) {
        let file = folder.appending(path: "S.SchDoc")
        var sheet = try SchematicDocument.newSheet(size: .a4)
        sheet = try SchematicEdit.parameters(["Title": "Power stage", "Custom": "kept"]).apply(to: sheet)
        try sheet.preservingData(sheet.schematic).write(to: file)
        let model = BoardViewModel(); await model.openDocument(file)
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        for _ in 0..<400 where !(viewer.document != nil && viewer.isEditable) { try await Task.sleep(for: .milliseconds(25)) }
        try #require(viewer.document != nil && viewer.isEditable)
        return (model, viewer, file)
    }
    private func template(_ size: SchematicSheetSize, portrait: Bool, in folder: URL) throws -> URL {
        let url = folder.appending(path: "\(size.rawValue)-\(portrait).SchDot")
        var document = try SchematicDocument.newSheet(size: size)
        document = try SchematicEdit.size(size, portrait: portrait).apply(to: document)
        try document.preservingData(document.schematic).write(to: url)
        return url
    }

    /// A slow template read keeps Done waiting; a later choice wins over an earlier read finishing after it, and closing the
    /// modal drops a read still running.
    @Test(.isolatedSettings) func templateReadsLandInChoiceOrderAndCloseDropsThem() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, _) = try await editableSheet(in: folder)
        let a3 = try template(.a3, portrait: true, in: folder), letter = try template(.letter, portrait: false, in: folder)
        let draft = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion)
        let slow = Task { try await draft.chooseTemplate(named: "A3", access: nil) { Thread.sleep(forTimeInterval: 0.4); return try SchematicEdit.template(contentsOf: a3) } }
        for _ in 0..<100 where !draft.isLoadingTemplate { try await Task.sleep(for: .milliseconds(5)) }
        #expect(draft.isLoadingTemplate && draft.pendingTemplate == nil)
        try await draft.chooseTemplate(named: "Letter", access: nil) { try SchematicEdit.template(contentsOf: letter) }
        try await slow.value
        #expect(!draft.isLoadingTemplate && draft.pendingTemplate?.name == "Letter" && draft.size == .letter)
        let closed = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion)
        let late = Task { try await closed.chooseTemplate(named: "A3", access: nil) { Thread.sleep(forTimeInterval: 0.3); return try SchematicEdit.template(contentsOf: a3) } }
        for _ in 0..<100 where !closed.isLoadingTemplate { try await Task.sleep(for: .milliseconds(5)) }
        closed.cancelLoads()
        try await late.value
        #expect(closed.pendingTemplate == nil && closed.edits.isEmpty && closed.size == .a4)
        #expect(await within("close") { await model.closeAll() })
    }

    /// An A3 portrait template on an A4 landscape sheet: Page shows A3 portrait and Done adds no `.size`; a later explicit
    /// choice (A2 landscape) wins over the template's.
    @Test(.isolatedSettings) func templatePageFollowsTheTemplateAndALaterChoiceWins() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, _) = try await editableSheet(in: folder)
        let a3 = try template(.a3, portrait: true, in: folder)
        let draft = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion)
        #expect(draft.size == .a4 && !draft.portrait)
        try await draft.chooseTemplate(named: "A3", access: nil) { try SchematicEdit.template(contentsOf: a3) }
        #expect(draft.size == .a3 && draft.portrait && draft.edits.count == 1)
        #expect(await within("Done") { await viewer.perform(draft.edits, base: draft.base, label: "Sheet properties") })
        #expect(await shows(viewer) { page($0) == (String(SchematicSheetSize.a3.style), "1") })
        let later = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion)
        try await later.chooseTemplate(named: "A3", access: nil) { try SchematicEdit.template(contentsOf: a3) }
        later.size = .a2; later.portrait = false
        guard case .size(.a2, portrait: false)? = later.edits.last else { Issue.record("\(later.edits)"); return }
        #expect(await within("Done") { await viewer.perform(later.edits, base: later.base, label: "Sheet properties") })
        #expect(await shows(viewer) { page($0) == (String(SchematicSheetSize.a2.style), "0") })
        #expect(await within("save") { await viewer.save() })
        #expect(await within("close") { await model.closeAll() })
    }

    /// A stored sheet parameter's row removes its record on Done (one undoable edit, saved and reopened without it); Cancel keeps
    /// it; names without a record (title-block defaults) cannot be removed.
    @Test(.isolatedSettings) func sheetParameterRemovalCommitsOnDoneAndUndoes() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, viewer, file) = try await editableSheet(in: folder)
        func stored(_ sheet: Schematic) -> Set<String> {
            Set(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.filter { $0.parent == sheet.drawingOrder.first && $0.record == .parameter }.compactMap { $0.properties["NAME"] })
        }
        let cancelled = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion)
        #expect(cancelled.canRemove("Custom") && !cancelled.canRemove("Revision"))
        cancelled.removeParameter("Custom")
        #expect(cancelled.parameters["Custom"] == nil && !cancelled.edits.isEmpty)
        // Cancel: the draft goes, the sheet keeps the record.
        #expect(stored(try #require(viewer.document)).contains("Custom"))
        let draft = SheetSetupDraft(sheet: try #require(viewer.document), base: viewer.setupVersion)
        draft.removeParameter("Custom")
        #expect(await within("Done") { await viewer.perform(draft.edits, base: draft.base, label: "Sheet properties") })
        #expect(await shows(viewer) { !stored($0).contains("Custom") && stored($0).contains("Title") })
        #expect(await within("undo") { await viewer.undo(); return true })
        #expect(await shows(viewer) { stored($0).contains("Custom") })
        #expect(await within("redo") { await viewer.redo(); return true })
        #expect(await shows(viewer) { !stored($0).contains("Custom") })
        #expect(await within("save") { await viewer.save() })
        let reopened = try SchematicDocument(contentsOf: file).schematic
        #expect(!stored(reopened).contains("Custom") && SheetSetupView.values(reopened)["Custom"] == nil)
        #expect(await within("close") { await model.closeAll() })
    }

}
