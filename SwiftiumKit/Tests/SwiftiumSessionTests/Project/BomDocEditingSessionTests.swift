import AltiumFormats
import Foundation
import SwiftiumModel
@testable import SwiftiumSession
import Testing

@Test func bomDocSessionAppliesSavesUndoesToCleanAndRefusesWithoutWriting() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "bomdoc-session-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "P.BomDoc")
    let original = Data("|RECORD=BOM|VERSION=2|CURRENCY=USD|PRODUCTIONQUANTITY=1\n|RECORD=CatalogItem|UNIQUEID=L\\R|NOTE=|NOTE=dup|LINENUMBER=\n".utf8)
    try original.write(to: file)
    let editor = try await BomDocEditingSession.open(at: file)
    _ = try await editor.apply([BomDocCommand(.setCurrency("CHF")), BomDocCommand(.setProductionQuantity(2))], base: await editor.current.token)
    _ = try await editor.undo()
    let undone = await editor.state()
    #expect(!undone.dirty && undone.document.originalData == original)
    _ = try await editor.redo()
    await #expect(throws: (any Error).self) { _ = try await editor.apply([BomDocCommand(.setCurrency("euro"))], base: await editor.current.token) }
    try await editor.save()
    let saved = try Data(contentsOf: file), read = ActiveBom(data: saved)
    #expect(saved == Data("|RECORD=BOM|VERSION=2|CURRENCY=CHF|PRODUCTIONQUANTITY=2\n|RECORD=CatalogItem|UNIQUEID=L\\R|NOTE=|NOTE=dup|LINENUMBER=\n".utf8))
    #expect(read.header.first { $0.key == "CURRENCY" }?.value == "CHF" && read.header.first { $0.key == "PRODUCTIONQUANTITY" }?.value == "2")
}

@Test func pooledBomDocEditorSharesHistoryAndRecoversUnsavedEdits() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "bomdoc-pool-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "P.BomDoc"), directory = folder.appending(path: "Recovery")
    let original = Data("|RECORD=BOM|VERSION=2|CURRENCY=USD|PRODUCTIONQUANTITY=1\n".utf8)
    try original.write(to: file)
    let recovery = RecoveryStore(directory: directory, delay: .seconds(3600)), store = DocumentStore(recovery: recovery)
    let editor = try await store.bomDocEditor(at: file)
    #expect(try await store.bomDocEditor(at: file) === editor)
    _ = try await editor.apply([BomDocCommand(.setCurrency("CHF"))], base: await editor.current.token)
    try await store.snapshotUnsavedWork()
    #expect(try await recovery.candidates().count == 1)
    let relaunched = RecoveryStore(directory: directory, delay: .seconds(3600)), fresh = DocumentStore(recovery: relaunched)
    try await fresh.recover(at: file)
    let restored = try await fresh.bomDocEditor(at: file)
    let recovered = await restored.current.document.originalData
    #expect(await restored.state().dirty && ActiveBom(data: recovered).header.first { $0.key == "CURRENCY" }?.value == "CHF")
    #expect(try Data(contentsOf: file) == original)
    await store.releaseBomDocEditor(at: file)
    #expect(try await store.bomDocEditor(at: file) !== editor)
}

@Test func bomDocSessionAddsPinsAndRemovesManualSolutionsInOneUndoableStep() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "bomdoc-solutions-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "P.BomDoc")
    let original = Data("|RECORD=BOM|VERSION=6|CURRENCY=USD|PRODUCTIONQUANTITY=1\r\n|RECORD=CatalogItem|UNIQUEID=L\\R|CUSTOMPARAMETERS=\r\n|RECORD=PartChoice|PARTCHOICETYPE=AUTO_SCHLINKS|MANUFACTURER=M|LASTUPDATEDAT=1|PRICECOUNT=0\r\n|RECORD=PartChoiceGroups|GROUPBYFIELDCOUNT=0\r\n".utf8)
    try original.write(to: file)
    let editor = try await BomDocEditingSession.open(at: file)
    let manual = ManualSolution(manufacturer: "Acme", partNumber: "X-1", priceBreaks: [.init(quantity: 1, price: 2)])
    _ = try await editor.apply([BomDocCommand(.addManualSolution(item: 0, manual)), BomDocCommand(.setDefaultSolution(item: 0, choice: 1))], base: await editor.current.token)
    var table = BomTable(bom: ActiveBom(data: await editor.current.document.originalData), parts: nil)
    #expect(table.solutions(item: 0).map { "\($0.manufacturer) \($0.manual) \($0.isDefault) \($0.unitPrice) \($0.currency)" } == ["M false false  ", "Acme true true 2 USD"])
    #expect(table.lines.first?.manufacturer == "Acme" && table.solutions(item: 7).isEmpty && table.customParameters(item: 0).isEmpty)
    _ = try await editor.undo()
    let undone = await editor.state()
    #expect(!undone.dirty && undone.document.originalData == original)
    _ = try await editor.redo()
    await #expect(throws: (any Error).self) { _ = try await editor.apply([BomDocCommand(.removeManualSolution(item: 0, choice: 0))], base: await editor.current.token) }
    _ = try await editor.apply([BomDocCommand(.removeManualSolution(item: 0, choice: 1))], base: await editor.current.token)
    try await editor.save()
    table = BomTable(bom: try ActiveBom(contentsOf: file), parts: nil)
    #expect(try Data(contentsOf: file) == original && table.solutions(item: 0).map(\.isDefault) == [false])
}
