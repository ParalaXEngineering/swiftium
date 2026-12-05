import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
@testable import SwiftiumSession

@Suite struct SheetContentGeneratorTests {
    static let pages = ["[0] TOP", "[1] MAIN", "[A] COVER", "[B] BLOC", "[C] HARNESS", "[D] MECHANICAL", "[E] REVISION", "[F] CLASSES"]

    @Test func everyKindReopensWithContentAndUnknownKindsAreRefused() throws {
        for kind in SheetContentGenerator.kinds {
            let sheet = try SchematicDocument(data: SheetContentGenerator.data(kind: kind, pages: Self.pages)).schematic
            let records = sheet.drawingOrder.compactMap { sheet.nodes[$0]?.record }.filter { $0 != .sheet && $0 != .parameter }
            #expect(records.count > 5, "\(kind): \(records)")
            let title = sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .parameter && $0.properties["NAME"] == "Title" }
            #expect(title?.properties["TEXT"] == SheetContentGenerator.headings[kind])
        }
        #expect(throws: (any Error).self) { try SheetContentGenerator.data(kind: "power", pages: Self.pages) }
    }

    @Test func topNamesEveryOtherPageAndCoverListsThem() throws {
        let top = try SheetContentGenerator.schematic(kind: "top", pages: Self.pages)
        let files = top.drawingOrder.compactMap { top.nodes[$0] }.filter { $0.record == .sheetFileName }.compactMap { if case let .text(value) = $0.content { value } else { nil } }
        #expect(files.sorted() == Self.pages.dropFirst().map { $0 + ".SchDoc" }.sorted())
        let cover = try SheetContentGenerator.schematic(kind: "cover", pages: Self.pages)
        let texts = Set(cover.drawingOrder.compactMap { cover.nodes[$0] }.compactMap { if case let .text(value) = $0.content { value } else { nil } })
        #expect(["0", "TOP", "1", "MAIN", "A", "COVER", "F", "CLASSES", "=ProjectName", "=PRJ_Revision"].allSatisfy(texts.contains))
        #expect(cover.drawingOrder.compactMap { cover.nodes[$0] }.filter { $0.record == .note }.count == 4)
    }
}
