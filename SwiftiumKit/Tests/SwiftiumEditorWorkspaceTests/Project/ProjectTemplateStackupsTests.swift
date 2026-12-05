import Foundation
import SwiftiumEditorWorkspace
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import Testing
import SwiftiumEditor

/// The Stackups page of a template tab (start-page S3): rows read from the template's `.stackup` files, include and default
/// edits through `ProjectTemplate`, damaged files and added stackups.
@MainActor @Suite struct ProjectTemplateStackupsTests {
    /// A starter template listing the three generated starters (`Stackups/<name>.stackup`): 2-layer and 4-layer included,
    /// 4-layer the default, 6-layer not included; `extra` entries are listed after them.
    private func fixture(extra: [ProjectTemplate.Resource] = []) async throws -> (root: URL, model: ProjectTemplateViewModel) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: "Starter.PrjTpl")
        try ProjectTemplate.writeStarter(to: url)
        try FileManager.default.createDirectory(at: url.appending(path: "Stackups"), withIntermediateDirectories: true)
        for (name, file) in try StackupFile.starterProfiles() { try await StackupFile.write(file, to: url.appending(path: "Stackups/\(name).stackup")) }
        var manifest = try ProjectTemplate.load(from: url)
        manifest.stackups = [.init(path: "Stackups/2-layer.stackup"), .init(path: "Stackups/4-layer.stackup", isDefault: true),
                             .init(path: "Stackups/6-layer.stackup", include: false)] + extra
        try manifest.encoded().write(to: url.appending(path: ProjectTemplate.manifestName))
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        return (root, model)
    }

    private func value(_ model: ProjectTemplateViewModel, _ name: String) -> String? { model.stackupSummary.first { $0.name == name }?.value }

    @Test(.isolatedSettings) func theStartersShowTheirNamesThicknessLayersDefaultAndSymmetry() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let rows = model.stackupRows, starters = try StackupFile.starterProfiles()
        #expect(rows.map(\.name) == ["2-layer", "4-layer", "6-layer"] && rows.allSatisfy { $0.error == nil && !$0.isFlex })
        #expect(rows.map { $0.stack?.copperLayerCount } == [2, 4, 6])
        // Thickness follows the template's unit (mm when template.json has none), whatever the app unit setting.
        let prior = EditorSettings.store.object(forKey: EditorSettings.unitKey)
        defer { if let prior { EditorSettings.store.set(prior, forKey: EditorSettings.unitKey) } else { EditorSettings.store.removeObject(forKey: EditorSettings.unitKey) } }
        EditorSettings.store.set(LengthUnit.mil.rawValue, forKey: EditorSettings.unitKey)
        for (row, starter) in zip(model.stackupRows, starters) {
            #expect(row.thickness == PropertyFormat.length(starter.file.stack.totalThicknessTicks, .mm))
        }
        #expect(rows.map(\.include) == [true, true, false] && rows.map(\.isDefault) == [false, true, false])
        // The default entry is selected first; the starters mark no plane layers.
        #expect(model.stackupSelection == 1 && rows[1].subtitle == "\(rows[1].thickness) · 4 layers · 0 planes")
        #expect(rows[1].profiles == "2 impedance profiles · S50 50 Ω, D90 90 Ω" && rows[0].profiles == "None")
        #expect(rows[1].spans == "1 drill span · through")
        // The file's thru span is the Drills page's saved drill pair, L1 to L4.
        let stack = try #require(rows[1].stack)
        #expect(stack.drillPairs == ["TOP - BOTTOM"])
        #expect(DrillTable(stack: stack, groups: [], rules: [], unit: .mm).pairs.map(\.span) == ["L1 – L4"])
        #expect(value(model, "Stackups") == "3 in the template" && value(model, "Included") == "2 · 4-layer by default")
        #expect(value(model, "Selection") == "4 layers · \(rows[1].thickness)" && value(model, "Symmetry") == "Symmetric")
        #expect(model.count(.stackups) == 3)
    }

    @Test(.isolatedSettings) func includeAndDefaultEditsWriteTheManifestAndRefreshThePage() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.setStackupIncluded(2, true)
        #expect(model.stackupError == nil && model.stackupRows[2].include)
        #expect(try ProjectTemplate.load(from: model.url).stackups[2].include)
        await model.toggleDefaultStackup(0)
        #expect(model.stackupRows.map(\.isDefault) == [true, false, false] && value(model, "Included") == "3 · 2-layer by default")
        #expect(try ProjectTemplate.load(from: model.url).stackups.map { $0.isDefault == true } == [true, false, false])
        // The star of the default clears it.
        await model.toggleDefaultStackup(0)
        #expect(model.stackupRows.allSatisfy { !$0.isDefault } && value(model, "Included") == "3 · no default")
        // A refusal (a default must be included) shows on the page and changes nothing.
        await model.setStackupIncluded(2, false)
        await model.toggleDefaultStackup(2)
        #expect(model.stackupError?.contains("Include") == true && model.stackupRows.allSatisfy { !$0.isDefault })
        #expect(!model.stackupBusy)
    }

    @Test(.isolatedSettings) func aDamagedOrMissingFileShowsItsErrorOnItsRow() async throws {
        let (root, model) = try await fixture(extra: [.init(path: "Stackups/Bad.stackup"), .init(path: "Stackups/Gone.stackup")])
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not a stackup".utf8).write(to: model.url.appending(path: "Stackups/Bad.stackup"))
        #expect(await model.load())
        let rows = model.stackupRows
        #expect(rows.count == 5 && rows[0...2].allSatisfy { $0.error == nil && $0.stack != nil })
        #expect(rows[3].stack == nil && rows[3].error?.contains("STACKUPVERSION") == true)
        // A file the check reports missing is not read: its row shows the check's message.
        #expect(rows[4].stack == nil && rows[4].error == model.status("Stackups/Gone.stackup")?.text && model.status("Stackups/Gone.stackup")?.ok == false)
        model.stackupSelection = 3
        #expect(value(model, "Selection") == "Unreadable" && value(model, "Symmetry") == "—")
        // A check error that is not about the file (an excluded default) still reads the file.
        var manifest = try ProjectTemplate.load(from: model.url)
        manifest.stackups[1].isDefault = nil; manifest.stackups[2].isDefault = true
        try manifest.encoded().write(to: model.url.appending(path: ProjectTemplate.manifestName))
        #expect(await model.load())
        #expect(model.status("Stackups/6-layer.stackup")?.ok == false)
        #expect(model.stackupRows[2].error == nil && model.stackupRows[2].stack?.copperLayerCount == 6)
    }

    @Test(.isolatedSettings) func addingAStarterOrADuplicateAddsAndSelectsARow() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(model.uniqueStackupName("4-layer") == "4-layer 2" && model.uniqueStackupName("8-layer") == "8-layer")
        await model.addStackup(.starter("4-layer"), named: model.uniqueStackupName("4-layer"))
        #expect(model.stackupError == nil && model.stackupRows.map(\.name) == ["2-layer", "4-layer", "6-layer", "4-layer 2"])
        #expect(model.stackupSelection == 3 && model.stackupRows[3].stack?.copperLayerCount == 4 && model.stackupRows[3].include)
        #expect(model.count(.stackups) == 4)
        await model.addStackup(.copy("Stackups/2-layer.stackup"), named: "2-layer copy")
        #expect(model.stackupRows.last?.name == "2-layer copy" && model.stackupRows.last?.stack?.copperLayerCount == 2 && model.stackupSelection == 4)
        // A taken name is refused on the page.
        await model.addStackup(.starter("2-layer"), named: "2-layer")
        #expect(model.stackupError != nil && model.stackupRows.count == 5)
    }

    /// The Layer Stack editor on a row (owner 2026-11-16): a committed field writes the row's `.stackup` through its
    /// `StackupFileEditor` and the tab reloads; a refusal writes nothing and shows in the editor.
    @Test(.isolatedSettings) func aFieldEditWritesTheFileAndReloads() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let row = model.stackupRows[1], editor = model.stackupEditor(row), file = model.url.appending(path: row.path)
        #expect(editor.stackRefusal == nil && editor.viaGroups == [])
        let core = try #require(row.stack?.layers.first { $0.kind == .core }), ref = try #require(PcbConstraintEdit.LayerRef(core))
        #expect(await editor.apply([.layerThickness(ref, "40mil")], label: "Layer Thickness"), "\(editor.error ?? "")")
        #expect(editor.error == nil && model.stackupRows[1].stack?.layers.first { $0.guid == core.guid }?.thicknessTicks == 400_000)
        let bytes = try Data(contentsOf: file)
        #expect(await !editor.apply([.addLayer(of: ref, below: false, plane: false, name: nil)], label: "Add Layer"))
        #expect(try editor.error != nil && Data(contentsOf: file) == bytes)
    }

    /// Add Layer between a line and its reference succeeds (DF-205) and the editor's notice names the unsolved line.
    @Test(.isolatedSettings) func addLayerAcrossAnImpedanceLineSetsTheNotice() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        model.page = .stackups; model.stackupSelection = 1
        let row = model.stackupRows[1], editor = model.stackupEditor(row)
        let top = try #require(row.stack?.layers.first { $0.name == "Top Layer" })
        _ = try #require(await editor.addStackLayer(top, below: true, plane: false, name: "Inner"), "\(editor.error ?? "")")
        let notice = try #require(editor.notice)
        #expect(notice.contains("S50 on Top Layer: width kept, reference skips the new layer Inner; the line is unsolved."), "\(notice)")
        let gnd = try #require(model.stackupRows[1].stack?.layers.first { $0.name == "GND" })
        _ = try #require(await editor.addStackLayer(gnd, below: true, plane: false, name: "Inner 2"), "\(editor.error ?? "")")
        #expect(editor.notice == nil)
    }

    /// Add Layer and Delete Layer on a row (the bar's cluster, as a board's): each one write of its `.stackup`, the rows reload,
    /// the new layer is returned for the selection and a delete selects the surviving neighbour.
    @Test(.isolatedSettings) func addAndDeleteLayerWriteTheFileAndReload() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        model.page = .stackups; model.stackupSelection = 1
        let row = model.stackupRows[1], editor = model.stackupEditor(row)
        #expect(model.stackupEditor(row) === editor)
        let gnd = try #require(row.stack?.layers.first { $0.name == "GND" })
        model.stackupLayer = gnd.id
        #expect(model.barCommands.prefix(3).map(\.id) == ["stack.addAbove", "stack.addBelow", "stack.deleteLayer"])
        let added = try #require(await editor.addStackLayer(gnd, below: true, plane: false, name: "Inner"), "\(editor.error ?? "")")
        let stack = try #require(model.stackupRows[1].stack)
        #expect(stack.copperLayerCount == 5 && stack.layers.first { $0.id == added }?.name == "Inner")
        let inner = try #require(stack.layers.first { $0.id == added })
        #expect(await editor.confirmDelete(.init(layer: .init(inner), message: "")), "\(editor.error ?? "")")
        #expect(model.stackupRows[1].stack?.copperLayerCount == 4 && model.stackupLayer == model.stackupRows[1].stack?.layers.first { $0.name == "PWR" }?.id)
    }

    /// Move Layer Down on a row (the bar's cluster): one write of its `.stackup`, the rows reload, the selection follows the
    /// layer; Move Up gives the rows back (byte round trips: `StackupTextTests`).
    @Test(.isolatedSettings) func moveLayerWritesTheFileAndKeepsTheSelection() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        model.page = .stackups; model.stackupSelection = 1
        let row = model.stackupRows[1], editor = model.stackupEditor(row)
        let gnd = try #require(row.stack?.layers.first { $0.name == "GND" })
        model.stackupLayer = gnd.id
        #expect(model.barCommands.prefix(6).map(\.id) == ["stack.addAbove", "stack.addBelow", "stack.deleteLayer", "stack.moveUp", "stack.moveDown", "stack.symmetry"])
        #expect(await editor.moveLayer(gnd, up: false), "\(editor.error ?? "")")
        let stack = try #require(model.stackupRows[1].stack)
        #expect(stack.layers.filter(\.kind.isCopper).map(\.name) == ["Top Layer", "PWR", "GND", "Bottom Layer"])
        let moved = try #require(stack.layers.first { $0.name == "GND" })
        #expect(model.stackupLayer == moved.id)
        #expect(await editor.moveLayer(moved, up: true), "\(editor.error ?? "")")
        #expect(model.stackupRows[1].stack?.layers.map(\.name) == row.stack?.layers.map(\.name))
    }

    /// Two edits started without awaiting the first both land in the file; the other entries stay as they were.
    @Test(.isolatedSettings) func twoConcurrentEditsBothLand() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let row = model.stackupRows[1], editor = model.stackupEditor(row)
        let layers = try #require(row.stack?.layers)
        let core = try #require(layers.first { $0.kind == .core }), coreRef = try #require(PcbConstraintEdit.LayerRef(core))
        let plane = try #require(layers.first { $0.kind.isCopper && $0.name != "Top Layer" && $0.name != "Bottom Layer" })
        let planeRef = try #require(PcbConstraintEdit.LayerRef(plane))
        async let first = editor.apply([.layerThickness(coreRef, "40mil")], label: "Layer Thickness")
        async let second = editor.apply([.layerName(planeRef, "GND2")], label: "Layer Name")
        let (a, b) = await (first, second)
        #expect(a && b, "\(editor.error ?? "")")
        let after = try #require(model.stackupRows[1].stack?.layers)
        #expect(after.first { $0.guid == core.guid }?.thicknessTicks == 400_000 && after.first { $0.guid == plane.guid }?.name == "GND2")
        let others = { (l: [PcbLayerStack.Layer]) in l.filter { $0.guid != core.guid && $0.guid != plane.guid }.map { [$0.name, "\($0.thicknessTicks ?? 0)"] } }
        #expect(others(after) == others(layers))
        #expect(model.stackupRows[0].stack?.copperLayerCount == 2 && model.stackupRows[2].stack?.copperLayerCount == 6)
    }
}
