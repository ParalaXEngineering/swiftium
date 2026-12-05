import AltiumFormats
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorLibrary
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic

/// Q13: the selection bar's bottom-right cluster per view and selection (the hosted `CommandClusterTests` keeps the window and view parts).
@MainActor @Suite(.serialized) struct CommandClusterTests {
    private func until(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done(), sourceLocation: sourceLocation)
    }
    private func ids(_ context: CommandContext) -> [String] { EditorCommand.cluster(context).map(\.id) }
    private func command(_ id: String, _ context: CommandContext) throws -> EditorCommand { try #require(EditorCommand.cluster(context).first { $0.id == id }) }

    /// A project sheet with a one-pin part and a wire, in a project with two variants.
    private func partProject() async throws -> (model: BoardViewModel, viewer: SheetViewer, folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=RES|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=100|LOCATION.Y=100",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1|LOCATION.X=100|LOCATION.Y=210", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k|LOCATION.X=100|LOCATION.Y=90",
            "|RECORD=14|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200",
            "|RECORD=2|OWNERINDEX=1|LOCATION.X=200|LOCATION.Y=150|PINLENGTH=30|NAME=A|DESIGNATOR=1|ELECTRICAL=4",
            "|RECORD=27|LOCATIONCOUNT=2|X1=230|Y1=150|X2=400|Y2=150"]).write(to: folder.appending(path: "S.SchDoc"))
        let file = folder.appending(path: "P.PrjPcb")
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Low-cost").creatingVariant("Full").originalData.write(to: file)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(file)
        let tab = try #require(model.sheetTab(named: "S.SchDoc", in: file)); model.open(tab)
        let viewer = try #require(model.viewers[tab])
        try await until { viewer.schematic != nil && viewer.scene != nil && viewer.canEdit && model.projects.first?.variantMatrix != nil }
        return (model, viewer, folder)
    }

    private func libraries() async throws -> (model: BoardViewModel, folder: URL, pcb: LibraryViewer, sch: LibraryViewer, schTab: DocumentTab) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pcbURL = folder.appending(path: "Generated.PcbLib"), schURL = folder.appending(path: "Generated.SchLib")
        try LibraryFixture.pcb(stackPads: true).write(to: pcbURL); try LibraryFixture.schematic().write(to: schURL)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openFile(pcbURL)
        let pcb = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
        await model.openFile(schURL)
        let schTab = try #require(model.selectedTab), sch = try #require(model.libraryViewers[schTab])
        for viewer in [pcb, sch] { await viewer.waitUntilLoaded() }
        try await until { pcb.scene != nil && sch.scene != nil && !pcb.isSceneLoading && !sch.isSceneLoading }
        return (model, folder, pcb, sch, schTab)
    }

    /// One part: Similar, Info, Pins, Parameters, Variants in order (Show in Design waits for Q6); Info opens Properties on General,
    /// Pins on Pins. Nothing selected: the sheet's own actions; several objects: Align. The capsule keeps none of them.
    @Test(.isolatedSettings) func sheetClusterFollowsTheSelection() async throws {
        let (model, viewer, folder) = try await partProject(); defer { try? FileManager.default.removeItem(at: folder) }
        let context = CommandContext(model: model)
        #expect(ids(context) == ["sheetProperties", "annotate"])
        let objects = SchematicObjects(try #require(viewer.schematic))
        let part = try #require(objects.components.first?.id)
        viewer.select(part)
        try await until { model.partVariants() != nil }
        #expect(ids(context) == ["find-similar", "info", "partParameters", "partVariants", "show-in-design"])
        #expect(EditorCommand.cluster(context).map(\.label) == ["Similar", "Info", "Parameters", "Variants", "Show in Design"])
        try command("show-in-design", context).run(context)
        try await until { model.probe != nil }
        #expect(model.probe?.probe.components == ["R1"])
        model.probe = nil
        try command("info", context).run(context)
        #expect(viewer.draft != nil && viewer.propertiesTab == "General")
        viewer.cancelEditing()
        try #require(EditorCommand.all.first { $0.id == "partPins" }).run(context)
        #expect(viewer.draft != nil && viewer.propertiesTab == "Pins")
        viewer.cancelEditing()
        #expect(viewer.draft == nil && viewer.propertiesTab == "General")
        // A part and a wire: Similar, Align (the table's arrangements), Rotate, Properties, Delete.
        let sheet = try #require(viewer.schematic)
        let wire = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.record == .wire })
        viewer.select(wire, extending: true)
        #expect(viewer.selection.count == 2)
        #expect(ids(context) == ["find-similar", "alignMenu", "rotate", "properties", "delete"])
        let align = try #require(try command("alignMenu", context).items)
        #expect(align.count == SelectionArrangement.allCases.count && align.allSatisfy { $0.section == .align && $0.isEnabled(context) })
        // Q13: the capsule keeps creation, history and modes.
        #expect(Set(EditorCommand.capsule(context).map(\.id)).isDisjoint(with: ["alignMenu", "rotate", "delete", "properties"]))
        // Units (the toolbar's mil/mm and Q) toggle the sheet's unit.
        let unit = viewer.unit
        try #require(EditorCommand.all.first { $0.id == "units" }).run(context)
        #expect(viewer.unit != unit)
        #expect(await model.closeAll())
    }


    /// A pad's Shape and a pin's Type menus set the property through the shared API as one undoable edit.
    @Test(.isolatedSettings) func libraryClusterMenusSetPadShapeAndPinType() async throws {
        let (model, folder, pcb, sch, schTab) = try await libraries(); defer { try? FileManager.default.removeItem(at: folder) }
        let context = CommandContext(model: model)
        model.selectedTab = pcb.tab
        #expect(ids(context) == ["footprintProperties"])
        let pad = try #require(pcb.item?.board?.pads.ids.first(where: { _ in true }))
        pcb.select(.pad(pad))
        #expect(ids(context) == ["choice.Shape", "find-similar", "properties", "delete"])
        let before = try #require(pcb.sharedProperty("Shape")?.value)
        let shapes = try #require(try command("choice.Shape", context).items)
        #expect(shapes.filter { $0.isOn?(context) == true }.map(\.title) == [before])
        let other = try #require(shapes.first { $0.title != before && $0.title != "Rounded Rectangle" })
        other.run(context)
        try await until { pcb.editState?.undoCount == 1 && !pcb.isMutating }
        #expect(pcb.sharedProperty("Shape")?.value == other.title)
        await pcb.undo()
        #expect(pcb.sharedProperty("Shape")?.value == before)

        model.selectedTab = schTab
        #expect(ids(context) == ["componentProperties"])
        let symbol = try #require(sch.item?.schematic)
        let pin = try #require(symbol.nodes.ids.first { symbol.nodes[$0]?.record == .pin })
        sch.select(.node(pin))
        #expect(ids(context) == ["choice.Electrical type", "place.Pin", "find-similar", "properties", "delete"])
        let types = try #require(try command("choice.Electrical type", context).items)
        #expect(types.map(\.title) == ["Input", "Output", "I/O", "Passive", "Power"])
        let type = try #require(sch.sharedProperty("Electrical type")?.value)
        let next = try #require(types.first { $0.title != type })
        next.run(context)
        try await until { sch.editState?.undoCount == 1 && !sch.isMutating }
        #expect(sch.sharedProperty("Electrical type")?.value == next.title)
        await sch.undo()
        #expect(sch.sharedProperty("Electrical type")?.value == type)
        #expect(await model.closeAll())
    }


    /// A BOM line: Show in Design, Go to Design, Variants; a PCB component: Properties, Show in Design and Show in Schematic.
    @Test(.isolatedSettings) func bomAndPcbClustersCrossProbe() async throws {
        let folder = try writeCrossSelectProject(bom: true); defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(folder.appending(path: "P.PrjPcb"))
        let project = try #require(model.projects.first)
        let tabs = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
        let bom = try #require(tabs.first { $0.kind == .bom })
        model.open(bom)
        try await until { (model.boms[bom].flatMap { try? $0?.get() })?.totalQuantity == 2 && model.projects[0].variantMatrix != nil }
        let table = try #require(model.boms[bom].flatMap { try? $0?.get() })
        let u1 = try #require(table.lines.first { $0.designators == ["U1"] })
        #expect(ids(CommandContext(model: model)).isEmpty)
        model.bomSelection.ids = [u1.id]
        let context = CommandContext(model: model)
        #expect(ids(context) == ["show-in-design", "bom.go", "bom.variants"])
        #expect(EditorCommand.cluster(context).allSatisfy { $0.isEnabled(context) })
        try command("bom.variants", context).run(context)
        #expect(model.selectedTab?.kind == .variants && model.variantViewStates[project.url]?.selection == model.projects[0].variantMatrix?.components.first { $0.reference == "U1" }?.id)
        model.open(bom)
        // Show in Design opens the Design Probe on the line's parts; Go to Design its first unit on its sheet.
        try command("show-in-design", context).run(context)
        try await until { model.probe != nil }
        #expect(model.probe?.probe.components == ["U1"])
        model.probe = nil
        try command("bom.go", context).run(context)
        #expect(model.selectedTab?.kind == .schematic)

        let pcbTab = try #require(tabs.first { $0.kind == .pcb })
        model.open(pcbTab)
        let pcb = try #require(model.pcbViewers[pcbTab])
        try await until { pcb.model != nil && model.projects[0].compiled != nil }
        pcb.mirror((uniqueID: "PCBU1", designator: "U1"))
        let board = CommandContext(model: model)
        try await until { board.pcbComponent != nil }
        #expect(ids(board) == ["properties", "show-in-design", "showInSchematic"])
        try command("show-in-design", board).run(board)
        try await until { model.probe != nil }
        #expect(model.probe?.probe.components == ["U1"])
        model.probe = nil
        try command("showInSchematic", board).run(board)
        let sheet = try #require(model.selectedTab)
        #expect(sheet.kind == .schematic)
        try await until { model.viewers[sheet]?.selection.isEmpty == false }
        #expect(await model.closeAll())
    }


    /// Placing on a sheet: Rotate (the floating object) and Properties (its template), the keys touch lacks.
    @Test(.isolatedSettings) func placingClusterTurnsAndEditsTheFloatingObject() async throws {
        let (model, viewer, folder) = try await partProject(); defer { try? FileManager.default.removeItem(at: folder) }
        let context = CommandContext(model: model)
        viewer.tool = .netLabel
        #expect(ids(context) == ["rotate", "properties"])
        #expect(EditorCommand.cluster(context).allSatisfy { $0.isEnabled(context) })
        viewer.tool = .select
        #expect(await model.closeAll())
    }

}
