import AltiumFormats
import Foundation
@testable import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import Testing

@MainActor @Test func bomDocEditModelSavesChangedValuesRereadsAndReportsRefusals() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "bomdoc-model-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "P.BomDoc")
    try Data("|RECORD=BOM|VERSION=2|CURRENCY=USD|PRODUCTIONQUANTITY=1\n|RECORD=CatalogItem|UNIQUEID=L\\R|NOTE=|LINENUMBER=\n".utf8).write(to: file)
    var reloads = 0
    let model = BomDocEditModel(url: file, store: DocumentStore()) { reloads += 1 }
    let bom = try BomTable(bom: ActiveBom(contentsOf: file), parts: nil)
    // Unchanged drafts make no edit.
    #expect(BomDocEditModel.edits(for: bom, currency: "USD", productionQuantity: "1").isEmpty)
    #expect(BomDocEditModel.edits(for: bom, currency: "EUR", productionQuantity: "1").count == 1)
    let edits = BomDocEditModel.edits(for: bom, currency: "EUR", productionQuantity: "5")
    #expect(edits.count == 2)
    #expect(await model.commit(edits) && reloads == 1 && model.error == nil)
    let saved = ActiveBom(data: try Data(contentsOf: file))
    #expect(saved.header.first { $0.key == "CURRENCY" }?.value == "EUR" && saved.header.first { $0.key == "PRODUCTIONQUANTITY" }?.value == "5")
    // A refused edit leaves the file and the tab alone and shows the reason.
    let before = try Data(contentsOf: file)
    #expect(await model.commit([.setCurrency("euro")]) == false && reloads == 1 && model.error != nil)
    #expect(try Data(contentsOf: file) == before)
}

@MainActor @Test func bomDocEditModelUndoesAndRedoesAcrossAppliesAndReleases() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "bomdoc-undo-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "P.BomDoc")
    try Data("|RECORD=BOM|VERSION=2|CURRENCY=USD|PRODUCTIONQUANTITY=1\n|RECORD=CatalogItem|UNIQUEID=L\\R|NOTE=|LINENUMBER=\n".utf8).write(to: file)
    func header(_ key: String) -> String { ActiveBom(data: (try? Data(contentsOf: file)) ?? Data()).header.first { $0.key == key }?.value ?? "" }
    let store = DocumentStore()
    var reloads = 0
    let model = BomDocEditModel(url: file, store: store) { reloads += 1 }
    #expect(await model.undo() == false)
    #expect(await model.commit([.setCurrency("EUR")]) && model.error == nil)
    #expect(await model.commit([.setCurrency("GBP")]) && reloads == 2)
    #expect(header("CURRENCY") == "GBP")
    #expect(await model.undo() && (header("CURRENCY")) == "EUR" && reloads == 3)
    #expect(await model.undo() && (header("CURRENCY")) == "USD")
    #expect(await model.undo() == false)
    #expect(await model.redo() && (header("CURRENCY")) == "EUR")
    // A refused edit keeps the history.
    #expect(await model.commit([.setCurrency("euro")]) == false && model.error != nil)
    #expect(await model.redo() && (header("CURRENCY")) == "GBP")
    // Released: the next edit starts a fresh history from the file; an external change to a clean file is picked up.
    await store.releaseBomDocEditor(at: file)
    #expect(await model.undo() == false)
    try Data("|RECORD=BOM|VERSION=2|CURRENCY=JPY|PRODUCTIONQUANTITY=1\n".utf8).write(to: file)
    #expect(await model.commit([.setProductionQuantity(3)]))
    #expect(header("CURRENCY") == "JPY" && header("PRODUCTIONQUANTITY") == "3")
}

@MainActor @Test func bomDocEditModelSolutionsEnableFormRefusalOneCommitPerActionAndUndo() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "bomdoc-solutions-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "P.BomDoc")
    let auto = "|RECORD=PartChoice|PARTCHOICETYPE=AUTO_SCHLINKS|MANUFACTURER=Yageo|MANUFACTURERALIASES=|LIFECYCLESTATUS=Volume Production|LASTUPDATEDAT=46352.6|LASTUPDATED=Updated today|PRICECOUNT=0"
    let text = ["|RECORD=BOM|VERSION=6|CURRENCY=EUR|PRODUCTIONQUANTITY=1", "|RECORD=Catalog|DBLINKFILEPATH=",
                "|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R1|DESCRIPTION=first", auto, "|RECORD=PartChoiceGroups|GROUPBYFIELDCOUNT=0"].joined(separator: "\n") + "\n"
    try Data(text.utf8).write(to: file)
    func table() throws -> BomTable { try BomTable(bom: ActiveBom(contentsOf: file), parts: nil) }
    var reloads = 0
    let model = BomDocEditModel(url: file, store: DocumentStore()) { reloads += 1 }
    // Enable rule: one stored line only.
    let line = try #require(try table().lines.first)
    #expect(BomDocEditModel.solutionsItem(in: try table(), selection: [line.id]) == line.id)
    #expect(BomDocEditModel.solutionsItem(in: try table(), selection: []) == nil)
    #expect(BomDocEditModel.solutionsItem(in: try table(), selection: [line.id, 99]) == nil)
    #expect(BomDocEditModel.solutionsItem(in: try table(), selection: [99]) == nil)
    // Form conversion and refusal: nothing is written.
    var form = BomDocEditModel.SolutionForm()
    #expect(form.solution() == .failure(.init(text: "Manufacturer and Manufacturer Part Number are required")))
    form.manufacturer = "Acme"; form.partNumber = "X-1"; form.unitPrice = "1.5x"
    #expect(await model.addSolution(item: line.id, form: form) == false && model.error == "Unit price is a plain number" && reloads == 0)
    form.unitPrice = "0.25"
    #expect(await model.addSolution(item: line.id, form: form) && reloads == 1 && model.error == nil)
    var solutions = try table().solutions(item: line.id)
    #expect(solutions.count == 2 && solutions[1].manual && solutions[1].unitPrice == "0.25" && !solutions[1].isDefault)
    // Offered actions.
    #expect(BomDocEditModel.actions(for: solutions[0]) == [.setDefault])
    #expect(BomDocEditModel.actions(for: solutions[1]) == [.setDefault, .remove])
    // One commit per action, each stepped by undo.
    #expect(await model.perform(.setDefault, item: line.id, solution: solutions[1]) && reloads == 2)
    solutions = try table().solutions(item: line.id)
    #expect(solutions[1].isDefault && BomDocEditModel.actions(for: solutions[1]) == [.clearDefault, .remove])
    func current() throws -> [BomSolution] { try table().solutions(item: line.id) }
    #expect(await model.perform(.clearDefault, item: line.id, solution: solutions[1]))
    #expect(try current()[1].isDefault == false)
    #expect(await model.perform(.remove, item: line.id, solution: solutions[1]))
    #expect(try current().count == 1)
    #expect(await model.undo())
    #expect(try current().count == 2)
    #expect(await model.undo())
    #expect(try current()[1].isDefault)
    #expect(await model.undo())
    #expect(try current().allSatisfy { !$0.isDefault })
    #expect(await model.undo())
    #expect(try current().count == 1)
    #expect(try Data(contentsOf: file) == Data(text.utf8))
}
