import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

private func visibilityLittle(_ n: Int, _ size: Int = 4) -> [UInt8] {
    (0..<size).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) }
}
private func visibilityProperty(_ text: String) -> [UInt8] {
    visibilityLittle(text.utf8.count + 1) + Array(text.utf8) + [0]
}
private func visibilityText(comment: UInt8, designator: UInt8) -> [UInt8] {
    var p = [UInt8](repeating: 0, count: 44)
    p[0] = 33
    p.replaceSubrange(3..<7, with: [255,255,255,255])
    p.replaceSubrange(9..<13, with: [255,255,255,255])
    p.replaceSubrange(21..<25, with: visibilityLittle(10_000))
    p[40] = comment; p[41] = designator
    return [5] + visibilityLittle(p.count) + p + [3,0,0,0,2,82,49]
}

@Test func componentVisibilityAndTextRolesDecodePreserveAndMutateIndependentBytes() async throws {
    let component = "|SOURCEDESIGNATOR=R1|NAMEON=t|COMMENTON=F"
    let text = visibilityText(comment: 0, designator: 2)
    let data = Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Components6/Data",visibilityProperty(component)),("Texts6/Data",text)]).bytes)
    let original = try await PcbDocument(data: data)
    let id = try #require(original.board.components.ids.first(where: { _ in true }))
    let tid = try #require(original.board.texts.ids.first(where: { _ in true }))
    #expect(original.board.components[id]?.nameVisible == true)
    #expect(original.board.components[id]?.commentVisible == false)
    #expect(original.board.texts[tid]?.isDesignator == true)
    #expect(original.board.texts[tid]?.isComment == false)
    #expect(try original.preservingData() == data)
    #expect(try original.preservingEncodingExclusions().isEmpty)
    for field in 0..<4 {
        var changed = original
        var c = try #require(changed.board.components[id]), t = try #require(changed.board.texts[tid])
        switch field {
        case 0: c.nameVisible = false
        case 1: c.commentVisible = true
        case 2: t.isDesignator = false
        default: t.isComment = true
        }
        try changed.board.components.update(id,to:c); try changed.board.texts.update(tid,to:t)
        let saved = try CompoundFile(data: changed.preservingData())
        var expectedText = text
        if field == 2 { expectedText[5+41] = 0 }
        if field == 3 { expectedText[5+40] = 1 }
        let expectedComponent = component.replacingOccurrences(of:field == 0 ? "NAMEON=t" : "COMMENTON=F",with:field == 0 ? "NAMEON=f" : field == 1 ? "COMMENTON=T" : "COMMENTON=F")
        #expect(saved.bytes(of:try #require(saved.stream("Texts6/Data"))) == Data(expectedText))
        #expect(saved.bytes(of:try #require(saved.stream("Components6/Data"))) == Data(visibilityProperty(expectedComponent)))
        let reopened = try await PcbDocument(data:saved.data)
        #expect(reopened.board.components.columns.nameVisible[0] == c.nameVisible)
        #expect(reopened.board.components.columns.commentVisible[0] == c.commentVisible)
        #expect(reopened.board.texts.columns.isDesignator[0] == t.isDesignator)
        #expect(reopened.board.texts.columns.isComment[0] == t.isComment)
    }
}

@Test func componentVisibilityDefaultsPreserveAbsenceAndRefuseUnsupportedEdits() async throws {
    for properties in ["|SOURCEDESIGNATOR=R1", "|NAMEON=TRUE|COMMENTON=FALSE"] {
        let data = Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Components6/Data",visibilityProperty(properties))]).bytes)
        let original = try await PcbDocument(data:data)
        let id = try #require(original.board.components.ids.first(where: { _ in true }))
        #expect(original.board.components[id]?.nameVisible == true)
        #expect(original.board.components[id]?.commentVisible == false)
        #expect(try original.preservingData() == data)
        #expect(try original.preservingEncodingExclusions().isEmpty)
        for name in [true,false] {
            var changed = original, c = try #require(original.board.components[id])
            if name { c.nameVisible = false } else { c.commentVisible = true }
            try changed.board.components.update(id,to:c)
            // Stored keys resize (TRUE <-> FALSE); an absent key is never inserted.
            if properties.contains("NAMEON") { _ = try changed.preservingData() } else { #expect(throws:PcbWriteError.self) { try changed.preservingData() } }
        }
    }
}

@Test func asciiAndLibraryTextRolesRetainComponentVisibilitySemantics() async throws {
    let data = Data("""
    |RECORD=Board|KIND=Protel_Advanced_PCB|
    |RECORD=Component|ID=0|LAYER=TOP|X=0mil|Y=0mil|NAMEON=FALSE|COMMENTON=TRUE|
    |RECORD=Text|LAYER=TOPOVERLAY|COMPONENT=0|X=0mil|Y=0mil|HEIGHT=10mil|TEXT=R1|DESIGNATOR=TRUE|
    |RECORD=Text|LAYER=TOPOVERLAY|COMPONENT=0|X=0mil|Y=0mil|HEIGHT=10mil|TEXT=Value|COMMENT=TRUE|
    """.utf8)
    let ascii = try AsciiPcbDocument(data:data)
    #expect(ascii.board.components.columns.nameVisible[0] == false)
    #expect(ascii.board.components.columns.commentVisible[0] == true)
    #expect(ascii.board.texts.columns.isDesignator[0] && !ascii.board.texts.columns.isComment[0])
    #expect(ascii.board.texts.columns.isComment[1] && !ascii.board.texts.columns.isDesignator[1])
    #expect(ascii.preservingData() == data)
    var text = visibilityText(comment:1,designator:0)
    text[5+7] = 255; text[5+8] = 255
    let libraryData = Data(TestCFB([
        ("FileHeader",visibilityLittle(27)+[27]+Array("PCB 6.0 Binary Library File".utf8)),
        ("Library/Data",visibilityProperty("|KIND=Protel_Advanced_PCB_Library")+visibilityLittle(1)+[2,0,0,0,1,65]),
        ("A/Data",[2,0,0,0,1,65] + text), ("A/Header",visibilityLittle(1)), ("A/Parameters",visibilityProperty("|PATTERN=A"))
    ]).bytes)
    let library = try PcbLibrary(data:libraryData)
    let board = try await library.footprint(named:"A").board
    #expect(board.texts.columns.isComment[0] && !board.texts.columns.isDesignator[0])
    #expect(board.texts.columns.row(at:0,document:board.document).header.component == nil)
    #expect(library.preservingData() == libraryData)
}
