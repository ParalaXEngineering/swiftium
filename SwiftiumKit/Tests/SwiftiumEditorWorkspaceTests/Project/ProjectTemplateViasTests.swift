import AltiumFormats
import Foundation
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import Testing
import SwiftiumEditor

/// The Vias page of a template tab (start-page S6): rows, groups and statuses from `ProjectTemplate.readVias`, edits through
/// the Session's via API, the edit sheet's draft and the cut-away's via overlay.
@MainActor @Suite struct ProjectTemplateViasTests {
    /// A starter template with the 2-, 4- and 6-layer starter stackups (4-layer the default) and, when `vias`, own-named through
    /// vias "Through" (default, tented both, unused pads removed), "Small", "Thin" (above 10:1 on 4 layers) and a III-b via in pad.
    private func fixture(vias: Bool = true) async throws -> (root: URL, model: ProjectTemplateViewModel) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let url = root.appending(path: "T.PrjTpl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        for starter in ["2-layer", "4-layer", "6-layer"] { try await ProjectTemplate.addStackup(.starter(starter), named: starter, to: url) }
        try ProjectTemplate.setDefaultStackup("Stackups/4-layer.stackup", in: url)
        if vias {
            var through = ViaTemplate(name: "Through", drill: 0.3, pad: 0.6)
            through.tenting = .both; through.removeUnusedPads = true
            let blind = ViaTemplate(name: "Blind", drill: 0.2, pad: 0.45), buried = ViaTemplate(name: "Buried", drill: 0.15, pad: 0.45)
            var inPad = ViaTemplate(name: "In pad", drill: 0.25, pad: 0.5); inPad.inPad = true; inPad.ipc4761 = "III-b"
            for via in [through, blind, buried, inPad] { try ProjectTemplate.addVia(via, to: url) }
            try ProjectTemplate.setDefaultVia(named: "Through", in: url)
        }
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        return (root, model)
    }

    private func value(_ cells: [(name: String, value: String)], _ name: String) -> String? { cells.first { $0.name == name }?.value }
    private func viaFile(_ model: ProjectTemplateViewModel) throws -> Data { try Data(contentsOf: model.url.appending(path: "Vias/Vias.PvLib")) }
    private func saved(_ model: ProjectTemplateViewModel) throws -> [ViaTemplate] { try #require(try ProjectTemplate.viaFile(in: model.url)).vias }

    @Test(.isolatedSettings) func loadShowsGroupsRowsStatusesAndSummary() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(model.viaPage.report?.error == nil && model.count(.vias) == 4)
        #expect(model.viaGroups.map(\.title) == ["Through", "In pad"])
        #expect(model.viaGroups.map { $0.rows.map(\.index) } == [[0, 1, 2], [3]])
        // The default via is selected first; the default stackup is drawn.
        #expect(model.viaPage.selection == "Through" && model.viaDrawnStackup == "Stackups/4-layer.stackup")
        let rows = model.viaRows.map(\.row)
        #expect(rows.map { model.viaStatus($0) } == [.ok, .ok, .incompatible, .ok])
        model.viaPage.selection = "Buried"
        #expect(model.viaFits.map(\.name) == ["2-layer", "4-layer", "6-layer"] && model.viaFits.map(\.status) == [.incompatible, .incompatible, .incompatible])
        #expect(model.viaFits[1].compatibility?.message == "aspect ratio 10.7:1 above 10:1")
        #expect(model.viaFits[1].text(.mm).hasPrefix("4-layer · ") && model.viaFits[1].text(.mm).contains("ratio "))
        model.viaPage.selection = "Through"
        let properties = model.viaProperties
        let mm = { (v: Double) in ProjectTemplateViewModel.length(v, .mm) }
        #expect(mm(0.3) == "0.3 mm" || Locale.current.decimalSeparator != ".")
        #expect(value(properties, "Drill") == "\(mm(0.3)) · plated" && value(properties, "Pad (all layers)") == mm(0.6))
        #expect(value(properties, "Annular ring") == mm(0.15) && value(properties, "Span") == "L1 → last layer")
        #expect(value(properties, "Mask") == "Tented top and bottom" && value(properties, "Plane anti-pad") == "Rule default")
        #expect(value(properties, "Unused pads") == "Removed on inner layers" && value(properties, "Via in pad") == nil)
        let summary = model.viaSummary
        #expect(value(summary, "Vias") == "4 in the file" && value(summary, "In this template") == "4 · Through default")
        #expect(value(summary, "Selection") == "Through \(ProjectTemplateViewModel.viaSizes(rows[0].via, .mm))" && value(summary, "Limit") == "10 : 1")
        let worst = try #require(model.viaFits.max { ($0.compatibility?.ratio ?? 0) < ($1.compatibility?.ratio ?? 0) })
        #expect(value(summary, "Max aspect ratio") == "\(worst.compatibility!.ratio!.formatted(.number.precision(.fractionLength(0...2)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))) : 1 (\(worst.name))")
        #expect(value(summary, "Format") == "Vias.PvLib · pad via library, read and write" && value(summary, "Pads") == "0 · read only")
        model.viaPage.selection = "In pad"
        #expect(value(model.viaProperties, "Via in pad") == "Yes" && value(model.viaProperties, "IPC-4761") == "Type III-b")
        // A click on a compatibility row draws that stackup.
        model.viaPage.stackup = "Stackups/2-layer.stackup"
        #expect(model.viaDrawnStackup == "Stackups/2-layer.stackup")
    }

    @Test(.isolatedSettings) func includeStarAndDeleteWriteTheFileAndReload() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        func saved() throws -> [ViaTemplate] { try self.saved(model) }
        await model.setViaIncluded(named: "Blind", false)
        #expect(try model.viaPage.error == nil && !model.viaRows[1].row.via.include && !(saved()[1].include))
        #expect(value(model.viaSummary, "In this template") == "3 · Through default")
        await model.toggleDefaultVia(named: "In pad")
        #expect(try saved().map(\.isDefault) == [false, false, false, true] && model.viaRows[3].row.via.isDefault)
        // The star of the default clears it.
        await model.toggleDefaultVia(named: "In pad")
        #expect(try saved().allSatisfy { !$0.isDefault } && value(model.viaSummary, "In this template") == "3 · no default")
        // A refusal (an excluded via cannot be the default) shows on the page and changes nothing.
        let before = try viaFile(model)
        await model.toggleDefaultVia(named: "Blind")
        #expect(try model.viaPage.error?.contains("not included") == true && viaFile(model) == before)
        await model.deleteVia(named: "Through")
        #expect(try model.viaPage.error == nil && model.viaRows.map(\.row.via.name) == ["Blind", "Buried", "In pad"] && saved().count == 3)
        // The deleted selection falls back to the first via.
        #expect(model.viaPage.selection == "Blind" && model.count(.vias) == 3 && !model.ruleBusy)
    }

    @Test(.isolatedSettings) func aNewViaOnATemplateWithoutViasCreatesTheFileAndIsSelected() async throws {
        let (root, model) = try await fixture(vias: false)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(model.viaPage.report?.path == nil && model.viaRows.isEmpty && model.count(.vias) == 0)
        model.beginViaDraft(nil)
        let draft = try #require(model.viaPage.draft)
        #expect(draft.original == nil && draft.via.name == "" && draft.description.isEmpty && draft.namePreview(.mm) == "v60h30" && draft.drill == ProjectTemplateViewModel.length(0.3, .mm) && draft.pad == ProjectTemplateViewModel.length(0.6, .mm) && draft.clearance.isEmpty)
        #expect(draft.via.group == .through && draft.annularRing(.mm) == ProjectTemplateViewModel.length(0.15, .mm))
        model.viaPage.draft?.pad = "0.7"
        await model.saveViaDraft()
        #expect(model.viaPage.draft == nil && model.viaPage.error == nil)
        #expect(try ProjectTemplate.load(from: model.url).vias == "Vias/Vias.PvLib")
        #expect(model.viaRows.map(\.row.via.name) == ["v70h30"] && model.viaRows[0].row.via.pad == 0.7 && model.viaPage.selection == "v70h30")
        #expect(model.uniqueViaName(ViaTemplate(drill: 0.3, pad: 0.7)).name == "v70h30_2")
        // Editing: a size change renames (the dynamic name), keeps the row and selects the new name; a typed mil value is stored in mm.
        model.beginViaDraft(0)
        model.viaPage.draft?.description = "Signal"; model.viaPage.draft?.drill = "10mil"
        await model.saveViaDraft()
        #expect(model.viaPage.draft == nil && model.viaRows.map(\.row.via.name) == ["v70h25"] && model.viaRows[0].row.via.drill == 0.254)
        #expect(model.viaPage.selection == "v70h25" && model.viaRows[0].row.via.description == "Signal")
    }

    @Test(.isolatedSettings) func anInvalidSaveKeepsTheSheetsErrorAndWritesNothing() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try viaFile(model)
        model.beginViaDraft(0)
        model.viaPage.draft?.pad = "0.2mm"
        await model.saveViaDraft()
        #expect(try model.viaPage.draft?.error?.contains("must be larger than drill") == true && viaFile(model) == before)
        model.viaPage.draft?.pad = "wide"
        await model.saveViaDraft()
        #expect(model.viaPage.draft?.error == "Pad is not a length: wide" && model.viaPage.draft?.annularRing(.mm) == "—")
        // A new via whose dynamic name is taken is refused in the sheet too (the begin suggests "_2"; a dynamic name collides).
        model.viaPage.draft = nil
        model.beginViaDraft(nil)
        await model.saveViaDraft()
        #expect(model.viaRows.last?.row.via.name == "v60h30")
        let saved = try viaFile(model)
        model.beginViaDraft(nil)
        #expect(model.viaPage.draft?.via.name == "v60h30_2")
        model.viaPage.draft?.via.name = ""; model.viaPage.draft?.via.dynamicName = true
        await model.saveViaDraft()
        #expect(try model.viaPage.draft?.error?.contains("Duplicate template name") == true && viaFile(model) == saved && model.viaPage.error == nil)
    }

    @Test(.isolatedSettings) func aSaveWritesOnlyTheChangedFieldsKeepingStoredLengthsAndMeanwhileEdits() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        // The template shows mils: the sheet opens with mil texts.
        try ProjectTemplate.setUnit(.mil, in: model.url)
        #expect(await model.load())
        model.beginViaDraft(0)
        #expect(model.viaPage.draft?.drill == ProjectTemplateViewModel.length(0.3, .mil) && model.viaSummary.first { $0.name == "Selection" }?.value.hasSuffix(" mil") == true)
        // Another writer changes the tenting after the sheet opened; the sheet only renames.
        try ProjectTemplate.updateVia(named: "Through", in: model.url) { $0.tenting = .top }
        model.viaPage.draft?.description = "Signal"
        await model.saveViaDraft()
        let via = try #require(model.viaRows.first?.row.via)
        #expect(model.viaPage.draft == nil && via.name == "Through" && via.description == "Signal" && via.tenting == .top)
        // The mil text of 0.3 mm / 0.6 mm was not written back: the stored lengths are untouched.
        #expect(via.drill == 0.3 && via.pad == 0.6)
    }

    @Test(.isolatedSettings) func openingATemplateShowsTheConversionAndTheFirstEditConverts() async throws {
        let (root, model) = try await fixture(vias: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = #"{"format":"swiftium-via-templates","version":1,"vias":[{"name":"0.3/0.6 mm (BGA)","drill":0.3,"pad":0.6,"from":1},{"name":"B","drill":0.1,"pad":0.3,"from":1,"to":2}]}"#
        try FileManager.default.createDirectory(at: model.url.appending(path: "Vias"), withIntermediateDirectories: true)
        try Data(legacy.utf8).write(to: model.url.appending(path: "Vias/vias.json"))
        let manifest = model.url.appending(path: ProjectTemplate.manifestName)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        object["vias"] = "Vias/vias.json"
        try JSONSerialization.data(withJSONObject: object).write(to: manifest)
        #expect(await model.load())
        // Opening writes nothing: the page names the vias the conversion drops.
        #expect(model.template?.vias == "Vias/vias.json" && model.viaRows.map(\.row.via.name) == ["v60h30"] && model.viaRows[0].row.via.description == "BGA")
        #expect(model.viaSummary.first { $0.name == "Format" }?.value == "vias.json · converted to .PvLib at the first edit; drops B (blind or buried)")
        #expect(!FileManager.default.fileExists(atPath: model.url.appending(path: "Vias/vias.PvLib").path))
        await model.setViaIncluded(named: "v60h30", false)
        #expect(model.viaPage.error == nil && model.template?.vias == "Vias/vias.PvLib" && model.viaRows.map(\.row.via.include) == [false])
    }

    @Test(.isolatedSettings) func rowActionsResolveTheViaByNameAndRefuseAGoneOne() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let page = model.viaRows.map(\.row.via.name)
        #expect(page.contains("Blind"))
        try ProjectTemplate.removeVia(named: "Blind", in: model.url)
        await model.load()
        await model.setViaIncluded(named: "Blind", false)
        #expect(model.viaPage.error == "No via named Blind")
        await model.toggleDefaultVia(named: "Blind")
        await model.duplicateVia(named: "Blind")
        #expect(model.viaPage.error == "No via named Blind" && model.viaRows.count == 3)
    }

    @Test(.isolatedSettings) func aSkippedSaveStaysInTheSheetWithItsReason() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        model.beginViaDraft(0)
        model.viaPage.draft?.description = "Signal"
        model.close()
        await model.saveViaDraft()
        #expect(model.viaPage.draft?.error == "The template tab is closed")
        await model.deleteVia(named: "Through")
        #expect(model.viaPage.draft?.error == "The template tab is closed")
    }

    @Test(.isolatedSettings) func aSelectionMadeDuringAnEditIsNotOverwrittenByIt() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let started = model.viaPage.selection
        // A newer reload supersedes the edit's own: it does not publish, so the copy is not selected.
        let task = Task { await model.duplicateVia(named: "Through") }
        await Task.yield()
        model.viaPage.selection = "Buried"
        await task.value
        #expect(started != "Buried" && model.viaPage.selection == "Buried" && model.viaRows.count == 5)
    }

    @Test(.isolatedSettings) func aViaEditAndAStackupEditRefuseEachOther() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try ProjectTemplate.load(from: model.url).stackups.map(\.include)
        let via = Task { await model.duplicateVia(named: "Through") }
        await Task.yield()
        #expect(model.ruleBusy)
        await model.setStackupIncluded(2, !before[2])
        await via.value
        #expect(try ProjectTemplate.load(from: model.url).stackups.map(\.include) == before && model.viaRows.count == 5)
        let stackup = Task { await model.setStackupIncluded(2, !before[2]) }
        await Task.yield()
        await model.deleteVia(named: "Through")
        #expect(model.viaPage.error == "Another edit is running")
        await stackup.value
        #expect(model.viaRows.count == 5 && !model.ruleBusy)
    }

    @Test(.isolatedSettings) func duplicateNamesTheCopyAndSelectsIt() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.duplicateVia(named: "Through")
        await model.duplicateVia(named: "Through")
        #expect(model.viaPage.error == nil && model.viaRows.map(\.row.via.name).suffix(2) == ["Through_2", "Through_3"])
        // The copy is not the default (one default per file) and keeps the original's other fields.
        let copy = model.viaRows[4].row.via
        #expect(!copy.isDefault && copy.tenting == .both && copy.removeUnusedPads && model.viaPage.selection == "Through_3")
        // The copy is the source's record: every key kept but its id, HASH and own name.
        let path = try #require(model.template?.vias), records = try PadViaLibrary(data: Data(contentsOf: model.url.appending(path: path))).templates
        let source = try #require(records.first { $0["TEMPLATE.TEMPLATENAME"] == "Through" }), last = try #require(records.last)
        let changing: Set = ["TEMPLATE.TEMPLATEID", "TEMPLATE.HASH", "TEMPLATE.TEMPLATENAME", "TEMPLATE.DYNAMICNAME"]
        #expect(last.properties.filter { !changing.contains($0.key) } == source.properties.filter { !changing.contains($0.key) })
        #expect(last["TEMPLATE.HASH"] == "" && last["TEMPLATE.TEMPLATEID"] != source["TEMPLATE.TEMPLATEID"] && last["TEMPLATE.DYNAMICNAME"] == "FALSE")
    }

    @Test(.isolatedSettings) func theViaOverlayOnTheFourLayerStarter() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let stack = try #require(model.stackupFiles["Stackups/4-layer.stackup"]?.stack)
        let copper = stack.layers.filter(\.kind.isCopper).map(\.id)
        // The through via (to: the last layer) spans L1 to L4, hole and pad in mm, the pills in the template's unit (current locale).
        let mm = { ProjectTemplateViewModel.length($0, .mm) }, through = try #require(model.viaDrawing.drawn)
        #expect(through.stack == stack && through.via == .init(start: copper[0], end: copper[3], hole: 0.3, pad: 0.6, holeText: "⌀ " + mm(0.3), padText: mm(0.6)))
        model.viaPage.selection = "Blind"
        #expect(model.viaDrawing.drawn.map { [$0.via.start, $0.via.end] } == [copper[0], copper[3]])
        #expect(ProjectTemplateViewModel.viaOverlay(ViaTemplate(name: "T", drill: 0.3, pad: 0.6), in: stack, unit: .mil)?.holeText == "⌀ " + ProjectTemplateViewModel.length(0.3, .mil))
    }
}
