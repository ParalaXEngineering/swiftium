import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
import SwiftiumSQL
@testable import SwiftiumSession

private func at(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * 100_000, y: y * 100_000) }
private func ids(_ sheet: Schematic, _ record: SchematicRecord) -> [SchematicNodeID] { sheet.drawingOrder.filter { sheet.nodes[$0]?.record == record } }
private func parameter(_ sheet: Schematic, _ owner: SchematicNodeID, _ name: String) -> SchematicNode? {
    sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.parent == owner && $0.record == .parameter && $0.properties["NAME"] == name }
}

/// A project with `L.SchLib` (the SchLib fixture's two-part `Symbol`) and `S.SchDoc`: part B of it placed as U7 at (100, 100) turned
/// a quarter, with a sheet-only `Note` parameter, local colours (`OVERIDECOLORS`, `AREACOLOR`) and an unknown key `MYKEY`; with
/// `stray`, R9 from `Missing.SchLib` too; with `both`, part A of U7 at (200, 100) after it. `second`: a second sheet `T.SchDoc` (after
/// the SchLib in the project) with R5 (`Other` of `L.SchLib`: another code) and part B of U8 (the same code as U7), part E with `bad`.
private func project(stray: Bool = false, both: Bool = false, second: Bool = false, bad: Bool = false) async throws -> (folder: URL, project: ProjectSession, sheet: String) {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let library = LibraryFixture.schematic(unknown: false)
    try library.write(to: folder.appending(path: "L.SchLib"))
    let s = try SchematicLibrary(data: library).symbol(named: "Symbol", preservingRoot: true)
    let item = EditableLibraryItem(name: s.name, storage: s.name, schematic: s.schematic, fonts: s.fonts, problems: s.problems.map(\.message))
    let first = try SchematicDocument(data: schematicFixture(["|RECORD=31"] + (stray ? ["|RECORD=1|UNIQUEID=RRRRRRRR|SOURCELIBRARYNAME=Missing.SchLib|LIBREFERENCE=R",
                                                                                       "|RECORD=34|OWNERINDEX=1|TEXT=R9"] : [])))
    var document = first
    func named(_ part: Int, at point: SchematicPoint, turns: Int, as name: String = "U7") throws -> SchematicNodeID {
        document = try SchematicEdit.place(item, part: part, at: point, library: "L.SchLib", quarterTurns: turns).apply(to: document)
        let id = ids(document.schematic, .component).last!
        let designator = document.schematic.drawingOrder.first { document.schematic.nodes[$0]?.parent == id && document.schematic.nodes[$0]?.record == .designator }!
        var text = document.schematic.nodes[designator]!; text.content = .text(name)
        document = try SchematicEdit.replace(designator, text).apply(to: document)
        return id
    }
    var documents = "[Design]\n[Document1]\nDocumentPath=S.SchDoc\n[Document2]\nDocumentPath=L.SchLib\n"
    if second {
        document = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=OOOOOOOO|SOURCELIBRARYNAME=L.SchLib|LIBREFERENCE=Other",
                                                                 "|RECORD=34|OWNERINDEX=1|TEXT=R5"]))
        let u8 = try named(2, at: at(300, 100), turns: 0, as: "U8")
        if bad {
            var node = document.schematic.nodes[u8]!; node.content = .component(currentPart: 5, displayMode: 0, reference: "Symbol")
            document = try SchematicEdit.replace(u8, node).apply(to: document)
        }
        try document.preservingData(document.schematic).write(to: folder.appending(path: "T.SchDoc"))
        documents += "[Document3]\nDocumentPath=T.SchDoc\n"
        document = first
    }
    let part = try named(2, at: at(100, 100), turns: 1)
    var record = document.schematic.nodes[part]!; record.areaColor = 255
    record.properties["OVERIDECOLORS"] = "T"; record.properties["AREACOLOR"] = "255"; record.properties["MYKEY"] = "keep"
    var note = SchematicNode.altiumDefault(.parameter); note.content = .text("keep"); note.properties["TEXT"] = "keep"; note.properties["NAME"] = "Note"; note.parent = part
    document = try SchematicEdit.add(note).apply(to: try SchematicEdit.replace(part, record).apply(to: document))
    if both { _ = try named(1, at: at(200, 100), turns: 0) }
    try document.preservingData(document.schematic).write(to: folder.appending(path: "S.SchDoc"))
    try Data(documents.utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let session = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    return (folder, session, folder.appending(path: "S.SchDoc").path)
}

/// `Symbol` in the project's SchLib with part 2's pin moved 10 units down (unless not `move`), a second line, a `Value` parameter
/// and the description `New`; `alternate`: a copy of that pin in display mode 1, 30 units left; `footprint`: a current footprint `FP`;
/// `power`: that pin's electrical type set to power; `tolerance`: a `Tolerance` parameter `5%` too; saved unless not `save`.
private func editLibrary(_ project: ProjectSession, _ folder: URL, rename: String? = nil, move: Bool = true, alternate: Bool = false, footprint: Bool = false,
                         power: Bool = false, tolerance: Bool = false, save: Bool = true) async throws {
    let library = try await project.library(at: folder.appending(path: "L.SchLib").path), model = await library.current.document
    let id = model.order.first { model.items[$0]?.name == "Symbol" }!
    var item = try await library.loadedItem(id), symbol = item.schematic!
    let root = symbol.drawingOrder[0]
    var component = symbol.nodes[root]!; component.properties["COMPONENTDESCRIPTION"] = "New"; item.description = "New"; try symbol.nodes.update(root, to: component)
    let pin = symbol.drawingOrder.first { id in symbol.nodes[id].flatMap { SchematicPin(id, $0) }?.designator == "2" }!
    if alternate { var copy = symbol.nodes[pin]!; copy.displayMode = 1; copy.location.x -= 30 * 100_000; copy.properties["UNIQUEID"] = nil; symbol.drawingOrder.append(symbol.nodes.append(copy)) }
    if move { var moved = symbol.nodes[pin]!; moved.location.y -= 10 * 100_000; try symbol.nodes.update(pin, to: moved) }
    if power { var typed = symbol.nodes[pin]!; typed.properties["ELECTRICAL"] = "7"; try symbol.nodes.update(pin, to: typed) }
    let line = symbol.drawingOrder.first { symbol.nodes[$0]?.record == .line }!
    var copy = symbol.nodes[line]!; copy.properties["UNIQUEID"] = nil
    symbol.drawingOrder.append(symbol.nodes.append(copy))
    var value = SchematicNode.altiumDefault(.parameter); value.content = .text("10k"); value.properties["TEXT"] = "10k"; value.properties["NAME"] = "Value"; value.parent = root
    symbol.drawingOrder.append(symbol.nodes.append(value))
    if tolerance {
        var extra = value; extra.content = .text("5%"); extra.properties["TEXT"] = "5%"; extra.properties["NAME"] = "Tolerance"
        symbol.drawingOrder.append(symbol.nodes.append(extra))
    }
    if footprint {
        var list = SchematicNode(recordKind: SchematicRecord.implementationList.rawValue, content: .container); list.parent = root
        let listID = symbol.nodes.append(list); symbol.drawingOrder.append(listID)
        var model = SchematicNode(recordKind: SchematicRecord.implementation.rawValue, content: .container, properties: ["MODELTYPE": "PCBLIB", "MODELNAME": "FP", "ISCURRENT": "T",
                                                                                                                  "DATAFILECOUNT": "1", "MODELDATAFILEKIND0": "PCBLIB", "MODELDATAFILEENTITY0": "FP"])
        model.parent = listID
        symbol.drawingOrder.append(symbol.nodes.append(model))
    }
    item.schematic = symbol
    if let rename { item.name = rename }
    _ = try await library.apply([.replace(id, item)], base: await library.current.token)
    if save { try await library.save() }
}

/// PF5: a part whose library symbol changed (a line, a parameter, a pin moved) is rebuilt in one undoable transaction keeping its
/// record, unique ID, designator, place, orientation, part and sheet-only parameter; the moved pin is reported; Undo restores it.
@Test func updateFromLibraryRebuildsAPartAndUndoRestoresIt() async throws {
    let (folder, project, path) = try await project()
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), before = await editor.current.document.schematic
    let part = ids(before, .component)[0], old = before.nodes[part]!
    try await editLibrary(project, folder)
    let (_, notes) = try await project.updateFromLibrary(sheet: path, components: [part])
    #expect(notes == ["U7B: pin 2 moved"])
    let sheet = await editor.current.document.schematic, node = try #require(sheet.nodes[part])
    #expect(node.record == .component && node.properties["UNIQUEID"] == old.properties["UNIQUEID"] && node.location == old.location && node.orientation == 1)
    guard case .component(currentPart: 2, _, reference: "Symbol") = node.content else { Issue.record("part changed: \(node.content)"); return }
    // The sheet's own keys stay; the library's description arrives.
    #expect(node.properties["OVERIDECOLORS"] == "T" && node.properties["AREACOLOR"] == "255" && node.areaColor == 255 && node.properties["MYKEY"] == "keep")
    #expect(node.properties["COMPONENTDESCRIPTION"] == "New")
    let objects = SchematicObjects(sheet)
    #expect(objects.component(part)?.designator == "U7B")
    // The library's `Value` the sheet lacks is not added (T21 U3); the sheet-only `Note` stays.
    #expect(parameter(sheet, part, "Value") == nil && parameter(sheet, part, "Note").map(\.content) == .text("keep"))
    #expect(ids(sheet, .line).count == ids(before, .line).count + 1 && ids(sheet, .pin).count == ids(before, .pin).count)
    let unique = sheet.nodes.ids.compactMap { sheet.nodes[$0]?.properties["UNIQUEID"] }
    #expect(Set(unique).count == unique.count)
    // The part's records follow it, each subtree whole.
    var owned: Set<SchematicNodeID> = [part], grew = true
    while grew { let more = sheet.drawingOrder.filter { !owned.contains($0) && sheet.nodes[$0]?.parent.map(owned.contains) == true }; grew = !more.isEmpty; owned.formUnion(more) }
    let start = sheet.drawingOrder.firstIndex(of: part)!
    #expect(Set(sheet.drawingOrder[start..<(start + owned.count)]) == owned)
    #expect(await editor.state().dirty)
    _ = try await editor.undo()
    let undone = await editor.current.document.schematic, clean = await !editor.state().dirty
    #expect(clean && undone.nodes[part] == old && ids(undone, .line).count == ids(before, .line).count)
    // Redone and saved, the file reopens with the update.
    _ = try await editor.redo(); try await editor.save()
    let saved = try SchematicDocument(contentsOf: URL(filePath: path)).schematic, reopened = ids(saved, .component)[0]
    #expect(SchematicObjects(saved).component(reopened)?.designator == "U7B" && parameter(saved, reopened, "Value") == nil)
    let kept = saved.nodes[reopened]!.properties
    #expect(kept["OVERIDECOLORS"] == "T" && kept["AREACOLOR"] == "255" && kept["MYKEY"] == "keep" && kept["COMPONENTDESCRIPTION"] == "New")
    await project.close()
}

/// PF5: selecting one part of a multi-part component updates its other parts too (one transaction); pins compare in the shown
/// display mode only (a library pin 2 added in mode 1 elsewhere is no move).
@Test func updateFromLibraryUpdatesEveryPartInTheShownMode() async throws {
    let (folder, project, path) = try await project(both: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), before = await editor.current.document.schematic
    let parts = ids(before, .component)
    try await editLibrary(project, folder, move: false, alternate: true)
    let (_, notes) = try await project.updateFromLibrary(sheet: path, components: [parts[0]])
    #expect(notes.isEmpty)
    let sheet = await editor.current.document.schematic
    #expect(ids(sheet, .line).count == ids(before, .line).count + 2 && ids(sheet, .pin).count == ids(before, .pin).count + 2)
    #expect(parts.allSatisfy { sheet.nodes[$0]?.properties["COMPONENTDESCRIPTION"] == "New" && parameter(sheet, $0, "Value") == nil })
    let unique = sheet.nodes.ids.compactMap { sheet.nodes[$0]?.properties["UNIQUEID"] }
    #expect(Set(unique).count == unique.count)
    _ = try await editor.undo()
    #expect(await !editor.state().dirty)
    await project.close()
}

/// PF5: a SchLib with unsaved edits refuses the whole update (its working copy must not reach the sheet).
@Test func updateFromLibraryRefusesAnUnsavedLibrary() async throws {
    let (folder, project, path) = try await project()
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), parts = ids(await editor.current.document.schematic, .component)
    try await editLibrary(project, folder, save: false)
    do {
        _ = try await project.updateFromLibrary(sheet: path, components: parts)
        Issue.record("expected a refusal")
    } catch let CommandError.refused(reason) {
        #expect(reason == "U7B: Save L.SchLib first.")
    }
    #expect(await !editor.state().dirty)
    await project.close()
}

/// PF5: every part's reason refuses the whole update (nothing changes): a library not in the project or Settings, an item gone.
@Test func updateFromLibraryRefusesUnresolvedParts() async throws {
    let (folder, project, path) = try await project(stray: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), sheet = await editor.current.document.schematic, parts = ids(sheet, .component)
    try await editLibrary(project, folder, rename: "Other")
    do {
        _ = try await project.updateFromLibrary(sheet: path, components: parts)
        Issue.record("expected a refusal")
    } catch let CommandError.refused(reason) {
        #expect(reason.contains("R9: Missing.SchLib is not in the project") && reason.contains("U7B: Symbol Symbol is not in L.SchLib"))
    }
    #expect(await !editor.state().dirty)
    await project.close()
}

/// Update All From Libraries: a part whose library is not found is skipped (listed with its sheet), every other part updates;
/// a library with unsaved edits still refuses the whole plan.
@Test func updateAllFromLibrariesSkipsUnresolvedPartsAndRefusesAnUnsavedLibrary() async throws {
    let (folder, session, _) = try await project(stray: true, second: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await editLibrary(session, folder)
    let plan = try await session.updateAllFromLibrariesPlan()
    #expect(plan.skipped.contains("S.SchDoc: R9: Missing.SchLib is not in the project or Settings > Libraries."))
    #expect(plan.parts.map(\.designator) == ["U7B", "U8B"] && plan.components.map(\.id) == ["l.schlib|symbol"])
    await session.close()
    let (other, unsaved, _) = try await project()
    defer { try? FileManager.default.removeItem(at: other) }
    try await editLibrary(unsaved, other, save: false)
    do {
        _ = try await unsaved.updateAllFromLibrariesPlan()
        Issue.record("expected a refusal")
    } catch let CommandError.refused(reason) { #expect(reason == "S.SchDoc: U7B: Save L.SchLib first.") }
    await unsaved.close()
}

/// PF5 preview: a part equal to its library is "no change" (its sheet-only parameter is listed, not a change); after library edits
/// the plan lists a changed parameter value, the description, the footprint, the graphics and the moved pin, and changes nothing.
@Test func updateFromLibraryPlanListsTheChanges() async throws {
    let (folder, project, path) = try await project()
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), part = ids(await editor.current.document.schematic, .component)[0]
    let same = try await project.updateFromLibraryPlan(sheet: path, components: [part])
    #expect(!same.changed && same.parts.map(\.changes) == [[]] && same.parts.map(\.sheetOnly) == [["parameter Note kept (sheet only)"]])
    var value = SchematicNode.altiumDefault(.parameter); value.content = .text("1k"); value.properties["TEXT"] = "1k"; value.properties["NAME"] = "Value"; value.parent = part
    _ = try await editor.apply([.add(value)], base: await editor.current.token)
    try await editLibrary(project, folder, footprint: true)
    let before = await editor.current
    let plan = try await project.updateFromLibraryPlan(sheet: path, components: [part])
    #expect(plan.changed && plan.notes == ["U7B: pin 2 moved"])
    #expect(plan.parts.map(\.changes) == [["description: none -> New", "parameter Value: 1k -> 10k", "footprint: none -> FP", "model PCBLIB FP added",
                                           "graphics changed (1 record)", "pin 2 moved"]])
    #expect(await editor.current.token == before.token)
    await project.close()
}

/// PF5 preview: a pin whose electrical type changed in the library (same place) is listed, and the update applies it.
@Test func updateFromLibraryPlanListsAPinElectricalTypeChange() async throws {
    let (folder, project, path) = try await project()
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), part = ids(await editor.current.document.schematic, .component)[0]
    try await editLibrary(project, folder, move: false, power: true)
    let plan = try await project.updateFromLibraryPlan(sheet: path, components: [part])
    let line = try #require(plan.parts.first?.changes.first { $0.hasPrefix("pin 2 part 2 electrical type: ") })
    #expect(line.hasSuffix(" -> power") && plan.changed && plan.notes.isEmpty)
    _ = try await project.updateFromLibrary(plan)
    let sheet = await editor.current.document.schematic
    #expect(sheet.drawingOrder.compactMap { id in sheet.nodes[id].flatMap { SchematicPin(id, $0) } }.first { $0.designator == "2" }?.electrical == .power)
    await project.close()
}

/// PF5 preview: a plan applies as one undo step with the one-call result; a plan made before an unrelated edit is refused.
@Test func updateFromLibraryPlanAppliesOnceAndRefusesAStalePlan() async throws {
    let (folder, project, path) = try await project()
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), part = ids(await editor.current.document.schematic, .component)[0]
    try await editLibrary(project, folder)
    let stale = try await project.updateFromLibraryPlan(sheet: path, components: [part])
    var label = SchematicNode.altiumDefault(.label); label.content = .text("x")
    _ = try await editor.apply([.add(label)], base: await editor.current.token)
    let edited = await editor.current.document.schematic
    do {
        _ = try await project.updateFromLibrary(stale)
        Issue.record("expected a refusal")
    } catch let CommandError.refused(reason) { #expect(reason == LibraryUpdatePlan.staleRefusal) }
    _ = try await project.updateFromLibrary(try await project.updateFromLibraryPlan(sheet: path, components: [part]))
    let planned = await editor.current.document.schematic
    _ = try await editor.undo()
    #expect(await editor.current.document.schematic.nodes[part] == edited.nodes[part])
    // The one-call update from the same state gives the same sheet.
    _ = try await project.updateFromLibrary(sheet: path, components: [part])
    let direct = await editor.current.document.schematic
    #expect(direct.nodes[part] == planned.nodes[part] && direct.drawingOrder.count == planned.drawingOrder.count && ids(direct, .line).count == ids(planned, .line).count)
    #expect(planned.nodes[part]?.properties["COMPONENTDESCRIPTION"] == "New" && parameter(planned, part, "Value") == nil)
    await project.close()
}

/// The part designated `name` on `sheet`.
private func part(_ sheet: Schematic, _ name: String) -> SchematicNodeID? { SchematicObjects(sheet).components.first { $0.designator == name }?.id }

/// PF5 project-wide: a part selected on one sheet updates the same-code part on the other sheet, one undo step per sheet; another
/// code (same library, other symbol) is untouched; both sheets save and reopen with the update.
@Test func updateFromLibraryUpdatesTheSameCodeOnEverySheet() async throws {
    let (folder, project, path) = try await project(second: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = folder.appending(path: "T.SchDoc").path
    let editor = try await project.sheetEditor(at: path), second = try await project.sheetEditor(at: other)
    let selected = ids(await editor.current.document.schematic, .component)[0], before = await second.current.document.schematic
    let u8 = try #require(part(before, "U8B")), r5 = try #require(part(before, "R5"))
    try await editLibrary(project, folder)
    let plan = try await project.updateFromLibraryPlan(sheet: path, components: [selected])
    #expect(plan.sheets.map { URL(filePath: $0.path).lastPathComponent } == ["S.SchDoc", "T.SchDoc"])
    #expect(plan.notes == ["S.SchDoc: U7B: pin 2 moved", "T.SchDoc: U8B: pin 2 moved"])
    #expect(plan.parts.map(\.designator) == ["U7B", "U8B"] && plan.parts[0].changes.first == "description: none -> New"
            && plan.parts[1].changes.first == "description: none -> New")
    #expect(try await project.updateFromLibrary(plan).count == 2)
    let updated = await second.current.document.schematic
    #expect(updated.nodes[u8]?.properties["COMPONENTDESCRIPTION"] == "New" && parameter(updated, u8, "Value") == nil && updated.nodes[r5] == before.nodes[r5])
    let (steps, otherSteps) = (await editor.state().undoCount, await second.state().undoCount)
    #expect(steps == 1 && otherSteps == 1)
    _ = try await second.undo()
    let undone = await second.current.document.schematic, dirty = await editor.state().dirty
    #expect(undone.nodes[u8] == before.nodes[u8] && dirty)
    _ = try await second.redo(); try await editor.save(); try await second.save()
    for (file, name) in [(path, "U7B"), (other, "U8B")] {
        let saved = try SchematicDocument(contentsOf: URL(filePath: file)).schematic
        #expect(saved.nodes[try #require(part(saved, name))]?.properties["COMPONENTDESCRIPTION"] == "New")
    }
    await project.close()
}

/// PF5 project-wide: a part on the other sheet that refuses (its symbol has no part E) refuses the whole update, naming its sheet;
/// nothing changes on either sheet.
@Test func updateFromLibraryRefusalOnAnotherSheetChangesNothing() async throws {
    let (folder, project, path) = try await project(second: true, bad: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), second = try await project.sheetEditor(at: folder.appending(path: "T.SchDoc").path)
    try await editLibrary(project, folder)
    do {
        _ = try await project.updateFromLibrary(sheet: path, components: ids(await editor.current.document.schematic, .component))
        Issue.record("expected a refusal")
    } catch let CommandError.refused(reason) { #expect(reason.hasPrefix("T.SchDoc: U8")) }
    let (dirty, otherDirty) = (await editor.state().dirty, await second.state().dirty)
    #expect(!dirty && !otherDirty)
    await project.close()
}

/// PF5 project-wide: a plan made before an edit on the other sheet is refused; the selection's sheet stays unchanged.
@Test func updateFromLibraryRefusesAPlanStaleOnAnotherSheet() async throws {
    let (folder, project, path) = try await project(second: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), second = try await project.sheetEditor(at: folder.appending(path: "T.SchDoc").path)
    try await editLibrary(project, folder)
    let plan = try await project.updateFromLibraryPlan(sheet: path, components: ids(await editor.current.document.schematic, .component))
    var label = SchematicNode.altiumDefault(.label); label.content = .text("x")
    _ = try await second.apply([.add(label)], base: await second.current.token)
    let token = await editor.current.token
    do {
        _ = try await project.updateFromLibrary(plan)
        Issue.record("expected a refusal")
    } catch let CommandError.refused(reason) { #expect(reason == LibraryUpdatePlan.staleRefusal) }
    let (now, dirty, otherSteps) = (await editor.current.token, await editor.state().dirty, await second.state().undoCount)
    #expect(now == token && !dirty && otherSteps == 1)
    await project.close()
}

/// Review model: a symbol placed on two sheets is one component with both instances (designator without the part letter), its
/// drawing lines and kept parameters; its before/after previews build scenes; the plan still applies as one undo step per sheet.
@Test func updateFromLibraryPlanGroupsPartsByComponent() async throws {
    let (folder, project, path) = try await project(second: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), second = try await project.sheetEditor(at: folder.appending(path: "T.SchDoc").path)
    let selected = ids(await editor.current.document.schematic, .component)[0]
    try await editLibrary(project, folder)
    let plan = try await project.updateFromLibraryPlan(sheet: path, components: [selected])
    #expect(plan.components.map(\.id) == ["l.schlib|symbol"] && plan.components.map(\.name) == ["Symbol"] && plan.components.map(\.library) == ["L.SchLib"])
    let component = try #require(plan.components.first)
    #expect(component.instances.map { "\(URL(filePath: $0.sheet).lastPathComponent) \($0.designator)" } == ["S.SchDoc U7", "T.SchDoc U8"])
    #expect(component.changes.map(\.id) == ["description"] && component.kept == ["Note"])
    #expect(component.drawing.contains("graphics changed (1 record)") && component.drawing.contains("pin 2 moved"))
    for preview in [component.before, component.after] {
        #expect(SchematicObjects(preview.fragment).components.count == 1)
        #expect(!SchematicSceneBuilder.build(preview.fragment, fonts: preview.fonts).objects.isEmpty)
    }
    #expect(ids(component.after.fragment, .line).count == ids(component.before.fragment, .line).count + 1)
    #expect(component.footprintBefore == nil && component.footprintAfter == nil)
    #expect(try await project.updateFromLibrary(plan).count == 2)
    let (steps, otherSteps) = (await editor.state().undoCount, await second.state().undoCount)
    #expect(steps == 1 && otherSteps == 1)
    await project.close()
}

/// Review model: changes carry stable ids, kinds, titles and old/new values; skipped, the description and the `Value` parameter
/// keep the sheet's values while `Tolerance` takes the library's; graphics still come from the library (one undo step).
@Test func updateFromLibrarySkipsTheUncheckedChanges() async throws {
    let (folder, project, path) = try await project()
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), before = await editor.current.document.schematic, part = ids(before, .component)[0]
    func field(_ name: String, _ text: String) -> SchematicNode {
        var node = SchematicNode.altiumDefault(.parameter); node.content = .text(text); node.properties["TEXT"] = text; node.properties["NAME"] = name; node.parent = part
        return node
    }
    _ = try await editor.apply([.add(field("Value", "1k")), .add(field("Tolerance", "1%"))], base: await editor.current.token)
    try await editLibrary(project, folder, tolerance: true)
    let plan = try await project.updateFromLibraryPlan(sheet: path, components: [part])
    let component = try #require(plan.components.first)
    #expect(component.changes.map(\.id) == ["description", "parameter:VALUE", "parameter:TOLERANCE"])
    #expect(component.changes.map(\.kind) == [.identity, .parameter, .parameter] && component.changes.map(\.title) == ["Description", "Value", "Tolerance"])
    #expect(component.changes.map(\.old) == [[""], ["1k"], ["1%"]] && component.changes.map(\.new) == ["New", "10k", "5%"])
    #expect(component.changes.map(\.lines) == [["description: none -> New"], ["parameter Value: 1k -> 10k"], ["parameter Tolerance: 1% -> 5%"]])
    _ = try await project.updateFromLibrary(plan, skipping: [component.id: ["description", "parameter:VALUE"]])
    let sheet = await editor.current.document.schematic, node = try #require(sheet.nodes[part])
    #expect((node.properties["COMPONENTDESCRIPTION"] ?? "") == "")
    #expect(parameter(sheet, part, "Value").map(\.content) == .text("1k") && parameter(sheet, part, "Tolerance").map(\.content) == .text("5%"))
    #expect(ids(sheet, .line).count == ids(before, .line).count + 1)
    #expect(await editor.state().undoCount == 2)
    await project.close()
}

/// Review model ("Update Drawings Only"): every change skipped, the part keeps its description (no parameter is ever added), yet its
/// graphics and pins come from the library (the moved pin moves).
@Test func updateFromLibrarySkippingEveryChangeStillRebuildsTheDrawing() async throws {
    let (folder, project, path) = try await project()
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), before = await editor.current.document.schematic, part = ids(before, .component)[0]
    try await editLibrary(project, folder)
    let plan = try await project.updateFromLibraryPlan(sheet: path, components: [part])
    let component = try #require(plan.components.first)
    #expect(component.changes.map(\.id) == ["description"])
    _ = try await project.updateFromLibrary(plan, skipping: [component.id: Set(component.changes.map(\.id))])
    let sheet = await editor.current.document.schematic
    #expect((sheet.nodes[part]?.properties["COMPONENTDESCRIPTION"] ?? "") == "" && parameter(sheet, part, "Value") == nil && parameter(sheet, part, "Note") != nil)
    #expect(ids(sheet, .line).count == ids(before, .line).count + 1 && ids(sheet, .pin).count == ids(before, .pin).count)
    func hotspot(_ s: Schematic) -> SchematicPoint? { s.drawingOrder.compactMap { id in s.nodes[id].flatMap { SchematicPin(id, $0) } }.first { $0.designator == "2" }?.hotspot }
    #expect(hotspot(sheet) != hotspot(before))
    await project.close()
}

/// Review model: the `models` change lists the footprint and models; skipped, the part keeps its implementation records (same
/// record, its footprint); checked, the library's model replaces it. The footprints are named (unresolved: no project PcbLib).
@Test func updateFromLibrarySkippingModelsKeepsTheSheetFootprint() async throws {
    let (folder, project, path) = try await project()
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = try await project.sheetEditor(at: path), part = ids(await editor.current.document.schematic, .component)[0]
    try await editLibrary(project, folder, footprint: true)
    _ = try await project.updateFromLibrary(sheet: path, components: [part])
    var sheet = await editor.current.document.schematic
    let model = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .implementation })
    var renamed = sheet.nodes[model]!; renamed.properties["MODELNAME"] = "OLD"
    _ = try await editor.apply([.replace(model, renamed)], base: await editor.current.token)
    let plan = try await project.updateFromLibraryPlan(sheet: path, components: [part])
    let component = try #require(plan.components.first), models = try #require(component.changes.first { $0.id == "models" })
    #expect(models.kind == .identity && models.old == ["OLD"] && models.new == "FP" && models.lines == ["footprint: OLD -> FP", "model PCBLIB OLD removed", "model PCBLIB FP added"])
    #expect(component.footprintBefore?.name == "OLD" && component.footprintBefore?.resolved == nil && component.footprintAfter?.name == "FP" && component.footprintAfter?.issue != nil)
    _ = try await project.updateFromLibrary(plan, skipping: [component.id: ["models"]])
    sheet = await editor.current.document.schematic
    #expect(SchematicObjects(sheet).component(part)?.implementations.map(\.modelName) == ["OLD"] && sheet.nodes[model]?.properties["MODELNAME"] == "OLD")
    _ = try await project.updateFromLibrary(sheet: path, components: [part])
    #expect(SchematicObjects(await editor.current.document.schematic).component(part)?.implementations.map(\.modelName) == ["FP"])
    await project.close()
}

/// B1787: a DbLib whose server is off at load (`DocumentStore(connectLive:)` throws) is listed ONCE with its part count, not once per part.
@Test func updateAllFromLibrariesListsADownServerOnce() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalog = try CatalogFixture.make(directory: folder)
    let dblib = try CatalogFixture.makeDbLib(for: catalog)
    let parts = (1...3).flatMap { ["|RECORD=1|UNIQUEID=AAAAAAA\($0)|SOURCELIBRARYNAME=SQL.DbLib|LIBREFERENCE=R\($0)", "|RECORD=34|OWNERINDEX=\($0)|TEXT=R\($0)"] }
    try schematicFixture(["|RECORD=31"] + parts).write(to: folder.appending(path: "S.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=S.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let store = DocumentStore(connectLive: { _, _ in throw SQLServerError.transport })
    let location = ResolvedLibraryLocations(library: RegisteredLibrary(id: UUID(), kind: .dblib, enabled: true, locations: [.source: dblib.path]),
                                            urls: [.source: dblib], unavailable: [])
    await store.setInstalledCatalogs([location])
    let session = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: store)
    do {
        _ = try await session.updateAllFromLibrariesPlan()
        Issue.record("expected a refusal")
    } catch let CommandError.refused(reason) {
        #expect(reason.split(separator: "\n").filter { $0.contains("SQL.DbLib") } == ["SQL.DbLib: server unreachable (3 parts)"])
    }
    await session.close()
}

/// B1810-B1813: a DbLib part on the sheet exactly as Altium places it lists nothing: the row's empty `Unmapped` column added no
/// parameter, the symbol's Comment `*` reads as the library reference, rectangle corners min/max, a full circle 0..360, a mirrored
/// part's label `ISMIRRORED`, R1 at orientation 2 and R2 at orientation 3 mirrored (turned first, then mirrored). R2 lacks the
/// row's `Stock`: never added by an update. A changed row value then lists that one line, and the apply moves no pin.
@Test func updateAllFromLibrariesListsNothingForAnAltiumPlacedPart() async throws {
    let catalog = try CatalogFixture.make(), folder = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET MPN='OTHER' WHERE __swiftium_id=11; UPDATE Parts SET Value='10k', Symbol='S' WHERE __swiftium_id=7;")
    let dblib = try CatalogFixture.makeDbLib(for: catalog)
    let symbol = ["|RECORD=1|LIBREFERENCE=S|PARTCOUNT=2|DISPLAYMODECOUNT=1|CURRENTPARTID=1|OWNERPARTID=-1",
                  "|RECORD=41|OWNERINDEX=0|OWNERPARTID=-1|NAME=Comment|TEXT=*",
                  "|RECORD=14|OWNERINDEX=0|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=20|CORNER.Y=30",
                  "|RECORD=12|OWNERINDEX=0|OWNERPARTID=1|LOCATION.X=10|LOCATION.Y=10|RADIUS=5|STARTANGLE=0|ENDANGLE=360",
                  "|RECORD=4|OWNERINDEX=0|OWNERPARTID=1|LOCATION.X=5|LOCATION.Y=20|TEXT=X",
                  "|RECORD=2|OWNERINDEX=0|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=10|PINLENGTH=10|PINCONGLOMERATE=2|DESIGNATOR=1|NAME=A",
                  "|RECORD=2|OWNERINDEX=0|OWNERPARTID=1|LOCATION.X=20|LOCATION.Y=10|PINLENGTH=10|PINCONGLOMERATE=0|DESIGNATOR=2|NAME=B",
                  "|RECORD=2|OWNERINDEX=0|OWNERPARTID=1|LOCATION.X=10|LOCATION.Y=30|PINLENGTH=10|PINCONGLOMERATE=1|DESIGNATOR=3|NAME=C"]
    try Data(TestCFB([("FileHeader", schBlock("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=S|PARTCOUNT0=2")),
                      ("S/Data", symbol.flatMap(schBlock))]).bytes).write(to: folder.appending(path: "part.SchLib"))
    /// One placed part at `index` (its record's index): Altium's records, `pins` as (x, y, direction) of pins 1-3.
    func part(_ index: Int, _ name: String, at x: Int, orientation: Int, mirrored: Bool, rect: (Int, Int, Int, Int), arc: (Int, Int),
              label: String, pins: [(Int, Int, Int)], stock: Bool) -> [String] {
        let o = "|OWNERINDEX=\(index)", p = o + "|OWNERPARTID=1"
        return ["|RECORD=1|UNIQUEID=\(name)AAAAAA|LOCATION.X=\(x)|LOCATION.Y=100|ORIENTATION=\(orientation)\(mirrored ? "|ISMIRRORED=T" : "")|LIBREFERENCE=S"
                + "|SOURCELIBRARYNAME=SQL.DbLib|DATABASETABLENAME=Parts|DESIGNITEMID=DUP|PARTCOUNT=2|DISPLAYMODECOUNT=1|CURRENTPARTID=1",
                "|RECORD=34\(o)|TEXT=\(name)|LOCATION.X=\(x)|LOCATION.Y=120"]
            + [("Comment", "S"), ("MPN", "DUP"), ("Value", "10k")].map { "|RECORD=41\(o)|NAME=\($0.0)|TEXT=\($0.1)|ISHIDDEN=T" }
            + (stock ? ["|RECORD=41\(o)|NAME=Stock|TEXT=4|ISHIDDEN=T"] : [])
            + ["|RECORD=14\(p)|LOCATION.X=\(rect.0)|LOCATION.Y=\(rect.1)|CORNER.X=\(rect.2)|CORNER.Y=\(rect.3)",
               "|RECORD=12\(p)|LOCATION.X=\(arc.0)|LOCATION.Y=\(arc.1)|RADIUS=5|STARTANGLE=0|ENDANGLE=360", "|RECORD=4\(p)" + label]
            + pins.enumerated().map { "|RECORD=2\(p)|LOCATION.X=\($1.0)|LOCATION.Y=\($1.1)|PINLENGTH=10|PINCONGLOMERATE=\($1.2)|DESIGNATOR=\($0 + 1)|NAME=\(["A", "B", "C"][$0])" }
            + ["|RECORD=44\(o)", "|RECORD=45|OWNERINDEX=\(index + (stock ? 12 : 11))|MODELNAME=FP|MODELTYPE=PCBLIB|ISCURRENT=T",
               "|RECORD=45|OWNERINDEX=\(index + (stock ? 12 : 11))|MODELNAME=ALT|MODELTYPE=PCBLIB"]
    }
    // R1: (x, y) -> (-x, -y) + (100, 100). R2: turned 3, then mirrored: (x, y) -> (-y, -x) + (300, 100).
    let r1 = part(1, "R1", at: 100, orientation: 2, mirrored: false, rect: (80, 70, 100, 100), arc: (90, 90), label: "|LOCATION.X=95|LOCATION.Y=80|ORIENTATION=2|TEXT=X",
                  pins: [(100, 90, 0), (80, 90, 2), (90, 70, 3)], stock: true)
    let r2 = part(1 + r1.count, "R2", at: 300, orientation: 3, mirrored: true, rect: (270, 80, 300, 100), arc: (290, 90),
                  label: "|LOCATION.X=280|LOCATION.Y=95|ORIENTATION=3|JUSTIFICATION=6|ISMIRRORED=T|TEXT=X", pins: [(290, 100, 1), (290, 80, 3), (270, 90, 2)], stock: false)
    try schematicFixture(["|RECORD=31"] + r1 + r2).write(to: folder.appending(path: "S.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=S.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    func plan() async throws -> (ProjectSession, LibraryUpdatePlan) {
        let store = DocumentStore()
        let library = RegisteredLibrary(id: UUID(), kind: .dblib, enabled: true, locations: [.source: dblib.path, .catalog: catalog.path, .libraryRoot: folder.path])
        await store.setInstalledCatalogs([ResolvedLibraryLocations(library: library, urls: [.source: dblib, .catalog: catalog, .libraryRoot: folder], unavailable: [])])
        let session = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: store)
        return (session, try await session.updateAllFromLibrariesPlan())
    }
    let (first, same) = try await plan()
    #expect(same.skipped.isEmpty && same.parts.map(\.designator) == ["R1", "R2"])
    #expect(same.parts.map(\.changes) == [[], []] && same.components.map(\.drawing) == [[]] && same.components.map(\.changes.count) == [0])
    await first.close()
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET Value='22k' WHERE __swiftium_id=7;")
    let (session, changed) = try await plan()
    #expect(changed.parts.map(\.changes) == [["parameter Value: 10k -> 22k"], ["parameter Value: 10k -> 22k"]])
    let path = folder.appending(path: "S.SchDoc").path, editor = try await session.sheetEditor(at: path)
    func hotspots(_ s: Schematic) -> [String] { s.drawingOrder.compactMap { id in s.nodes[id].flatMap { SchematicPin(id, $0) } }.map { "\($0.designator) \($0.hotspot) \($0.orientation)" } }
    let before = await editor.current.document.schematic
    _ = try await session.updateFromLibrary(changed)
    let after = await editor.current.document.schematic, parts = SchematicObjects(after).components
    #expect(hotspots(after) == hotspots(before))
    #expect(parts.map { $0.parameters.first { $0.name == "Value" }?.value } == ["22k", "22k"] && parts.map { $0.parameters.contains { $0.name == "Stock" } } == [true, false])
    #expect(after.drawingOrder.compactMap { after.nodes[$0] }.filter { $0.record == .component }.map { "\($0.orientation) \($0.mirrored)" } == ["2 false", "3 true"])
    await session.close()
    // B1850: the row's Value emptied: both parts list "10k -> none" and the apply clears the parameter (an update never adds one).
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET Value='' WHERE __swiftium_id=7;")
    let (last, cleared) = try await plan()
    #expect(cleared.parts.map(\.changes) == [["parameter Value: 10k -> none"], ["parameter Value: 10k -> none"]])
    _ = try await last.updateFromLibrary(cleared)
    let end = await (try await last.sheetEditor(at: path)).current.document.schematic
    #expect(SchematicObjects(end).components.map { $0.parameters.first { $0.name == "Value" }?.value } == ["", ""])
    await last.close()
    // NULL (what the app's own clear writes) clears like "".
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET Value=NULL WHERE __swiftium_id=7;")
    let (nulled, plan2) = try await plan()
    #expect(plan2.parts.map(\.changes) == [["parameter Value: 10k -> none"], ["parameter Value: 10k -> none"]])
    await nulled.close()
}
