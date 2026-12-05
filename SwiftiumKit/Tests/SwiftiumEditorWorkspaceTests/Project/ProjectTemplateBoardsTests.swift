import Foundation
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumSession
import Testing

/// The Board Templates page of a template tab: rows read from the PcbDocs, the standard a size matches, the summary and the
/// generate action.
@MainActor @Suite struct ProjectTemplateBoardsTests {
    @Test func generatedBoardsAreReadMatchedToStandardsSummarisedAndSelected() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "B.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        try await ProjectTemplate.addBoard(.init(standard: .rpiHat), named: "Hat", to: url)
        try await ProjectTemplate.addBoard(.init(width: 80, height: 60, cornerRadius: 2, holeDiameter: 3.2, holeInset: 4), named: "Rect", to: url)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        #expect(model.boardRows.map(\.name) == ["Hat", "Rect"] && model.boardPage.selection == 0)
        #expect(model.boardRows.map(\.standard) == [BoardGenerator.Standard.rpiHat, nil])
        // Lengths in the template's unit (mm when template.json has none), through the one formatter.
        let mm = { (v: Double) in ProjectTemplateViewModel.length(v, .mm) }
        #expect(model.boardRows.map(\.listTitle) == ["RPi HAT 65 × \(mm(56.5))", "80 × 60 mm"])
        func cell(_ name: String) -> String? { model.boardSummary.first { $0.name == name }?.value }
        #expect(cell("Outline") == "65 × \(mm(56.5)) · corners R3 mm")
        #expect(cell("Holes") == "4 × Ø \(mm(2.75))")
        #expect(cell("Source") == "RPi HAT" && cell("Stackup") == nil)
        // "New boards use": the default stackup while it reads, the starter once it is unreadable.
        #expect(cell("New boards use") == "Starter 4-layer")
        let path = try await ProjectTemplate.addStackup(.starter("6-layer"), named: "Mine", to: url)
        try ProjectTemplate.setDefaultStackup(path, in: url)
        #expect(await model.load() && cell("New boards use") == "Mine")
        try Data("not a stackup".utf8).write(to: url.appending(path: path))
        #expect(await model.load())
        #expect(model.stackupRows.first { $0.isDefault }?.error != nil && cell("New boards use") == "Starter 4-layer")
        #expect(cell("Layers") == "4 copper + 5 mech" && cell("Check") == "Outline closed" && cell("Templates") == "2 · 2 included")
        // Create template: the form's board is written, listed and selected; a refusal shows and keeps the page.
        model.boardPage.form.mode = .standard; model.boardPage.form.standard = .feather
        await model.addBoard()
        #expect(model.boardPage.error == nil && model.boardRows.map(\.name).last == "Feather" && model.boardPage.selection == 2)
        model.boardPage.form.mode = .size; model.boardPage.form.width = "x"
        await model.addBoard()
        #expect(model.boardPage.error?.contains("Width is not a length") == true && model.boardRows.count == 3)
    }
    @Test func fabFormPlansWritesAndTheProfilePickerMarksAdded() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "F.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        // Defaults: no fab, M3 holes at 4 mm, Templates layer on; presets fill the inset (diameter + 1) and None clears the holes.
        #expect(model.boardPage.form.fab == nil && model.boardPage.form.holePreset == "M3" && model.boardPage.form.templatesLayer)
        model.boardPage.form.setHolePreset("M4")
        #expect(model.boardPage.form.holeDiameter == ProjectTemplateViewModel.number(4.3, .mm) && model.boardPage.form.holeInset == ProjectTemplateViewModel.number(5.3, .mm))
        model.boardPage.form.setHolePreset("None")
        #expect(try model.boardPage.form.options().holeDiameter == nil)
        model.boardPage.form.setHolePreset("M3")
        // Form -> plan list: board file first, then each item new.
        model.boardPage.form.setFab(.eurocircuits)
        #expect(model.boardPage.form.classes == ["6C", "6D", "8D", "8E"] && model.boardPage.form.thicknesses == [1.55, 1.0, 2.4] && model.boardPage.form.buildUps.count == 1)
        await model.refreshFabPlan()
        #expect(model.willWrite.map(\.text) == ["Boards/80x60.PcbDoc", "Stackups/eurocircuits-4L-1.55.stackup", "Rules/eurocircuits-6C.RUL", "v60h25m0mx0"])
        #expect(model.willWrite.dropFirst().allSatisfy { $0.state == "new" })
        model.boardPage.form.setFab(nil)
        await model.refreshFabPlan()
        #expect(model.willWrite.count == 1)
        // JLCPCB: one class, no 8 mm... and 2 layers is its own profile.
        model.boardPage.form.setFab(.jlcpcb); model.boardPage.form.layers = 2
        #expect(model.boardPage.form.classes == ["Standard"] && model.boardPage.form.profile?.id == "standard-2L" && model.boardPage.form.thicknessWarning == nil)
        // JLCPCB 4 layers: 34 build-ups at 1.6 mm; a pick goes to the plan, one the layer count lacks falls back to the default.
        model.boardPage.form.layers = 4
        #expect(model.boardPage.form.thickness == 1.6 && model.boardPage.form.buildUps.count == 34 && model.boardPage.form.fabPlan?.buildUp == nil)
        model.boardPage.form.buildUp = "JLC04161H-3313"
        #expect(model.boardPage.form.fabPlan?.buildUp == "JLC04161H-3313")
        await model.refreshFabPlan()
        #expect(model.willWrite.map(\.text).contains("Stackups/jlcpcb-4L-1.6-1h-3313.stackup"))
        model.boardPage.form.layers = 2; model.boardPage.form.buildUp = "JLC06161H-1080A"
        #expect(model.boardPage.form.fabPlan?.buildUp == nil)
        model.boardPage.form.buildUp = nil
        // A layer count Eurocircuits lacks goes back to 4 layers.
        model.boardPage.form.layers = 12
        model.boardPage.form.setFab(.eurocircuits)
        #expect(model.boardPage.form.layers == 4)
        // Create with the fab writes the profile once, the board takes it; the plan then reports exists.
        model.boardPage.form.setFab(.eurocircuits); model.boardPage.form.layers = 4
        await model.addBoard()
        #expect(model.boardPage.error == nil && model.boardRows.map(\.name) == ["80x60"])
        #expect(model.willWrite.dropFirst().allSatisfy { $0.state == "exists" } && model.willWrite.count == 4)
        // Picker: marked added once, Add adds another profile and reloads.
        let c6 = try FabProfile.named("eurocircuits-6C", layers: 4), d8 = try FabProfile.named("eurocircuits-8D", layers: 4)
        #expect(model.isFabProfileAdded(c6, layers: 4, thickness: 1.55) && !model.isFabProfileAdded(d8, layers: 4, thickness: 1.55))
        await model.addFabProfile(d8, layers: 4, thickness: 1.55, onRules: true)
        #expect(model.ruleError == nil && model.isFabProfileAdded(d8, layers: 4, thickness: 1.55))
        // Amber warning: a build-up thicker than the class maximum.
        model.boardPage.form.setFab(.eurocircuits); model.boardPage.form.fabClass = "8E"; model.boardPage.form.thickness = 1.7
        #expect(model.boardPage.form.thicknessWarning?.contains(ProjectTemplateViewModel.length(1.6, .mm)) == true)
    }
}
