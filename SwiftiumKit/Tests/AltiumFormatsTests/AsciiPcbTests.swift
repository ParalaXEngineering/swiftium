import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

private let asciiHeader = "|RECORD=Board|KIND=Protel_Advanced_PCB|VERSION=5.00|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer\r\n"

@Test func asciiPcbGeometryAndOriginalBytes() throws {
    let text = asciiHeader + """
    |RECORD=Net|ID=0|NAME=GND
    |RECORD=Component|ID=0|LAYER=TOP|X=-1mil|Y=2mil|ROTATION=90|SOURCEDESIGNATOR=R1|UNIQUEID=ABCDEFGH
    |RECORD=Track|LAYER=TOP|NET=0|COMPONENT=0|LOCKED=TRUE|X1=-1.0001mil|Y1=2|X2=3mil|Y2=4mil|WIDTH=0.5mil
    |RECORD=Track|LAYER=BOTTOM|X1=1mil|Y1=2mil|X2=3mil|Y2=4mil|WIDTH=10mil
    |RECORD=Arc|LAYER=TOP|LOCATION.X=3mil|LOCATION.Y=4mil|RADIUS=2mil|STARTANGLE=3.6E+2|ENDANGLE=90|WIDTH=1mil
    |RECORD=Text|LAYER=TOPOVERLAY|X=0mil|Y=1mil|HEIGHT=10mil|WIDTH=1mil|TEXT=wrong|WIDESTRING=65,937
    |RECORD=Pad|LAYER=TOP|X=0|Y=0|XSIZE=10mil|YSIZE=8mil|SHAPE=ROUNDEDRECTANGLE|TOPLAYERCRPCT=25|BOTTOMLAYERCRPCT=25
    |RECORD=FutureFeature|MYSTERY=unchanged
    """
    let data = Data(text.utf8), documentID = DocumentID()
    let document = try AsciiPcbDocument(data: data, document: documentID)
    #expect(document.source == data)
    #expect(document.preservingData() == data)
    #expect(document.board.tracks.count == 2)
    let id = try #require(Array(document.board.tracks.ids).first)
    let row = try #require(document.board.tracks[id])
    #expect(row.startX == -10001 && row.startY == 20000 && row.width == 5000)
    #expect(row.header.flags & 4 == 0)
    #expect(row.header.net == Array(document.board.nets.ids).first)
    #expect(row.header.component == Array(document.board.components.ids).first)
    #expect(document.board.components.columns.uniqueID[0] == "ABCDEFGH")
    #expect(document.board.arcs.columns.startAngle[0] == 360)
    #expect(document.board.texts.columns.text[0] == "AΩ")
    #expect(document.board.pads.columns.top[0].shape == 1)
    #expect(document.board.padStacks[0].cornerRadius[0] == 25)
    #expect(document.recordCounts["FutureFeature"] == 1)
    let source = try #require(document.board.tracks.source(of: id))
    #expect(String(decoding: data[source.range], as: UTF8.self).hasPrefix("|RECORD=Track|"))
    #expect(id.slot == 0)
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try document.savePreserving(to: url)
    #expect(try Data(contentsOf: url) == data)
    let reloaded = try AsciiPcbDocument(contentsOf: url)
    #expect(throws: AsciiPcbError.sourceOverwrite) { try reloaded.savePreserving(to: url) }
    #expect(throws: AsciiPcbError.unsupportedEdit) { try document.saveEdited(document.board, to: url) }
}

@Test func asciiPcbRefusesWrongFormatAndBadGeometryKeepsSlots() throws {
    #expect(throws: AsciiPcbError.gitLFSPointer) { try AsciiPcbDocument(data: Data("version https://git-lfs.github.com/spec/v1\noid sha256:0\n".utf8)) }
    for text in ["hello", "|RECORD=Board|KIND=Other|", asciiHeader + "\0"] {
        #expect(throws: AsciiPcbError.notAsciiPcb) { try AsciiPcbDocument(data: Data(text.utf8)) }
    }
    let text = asciiHeader + """
    |RECORD=Track|LAYER=TOP|X1=1mm|Y1=0|X2=2|Y2=0|WIDTH=1
    |RECORD=Track|LAYER=TOP|X1=0.00001mil|Y1=0|X2=2|Y2=0|WIDTH=1
    |RECORD=Track|LAYER=TOP|X1=0|Y1=0|X2=2|Y2=0|WIDTH=1|NET=999
    |RECORD=Pad|LAYER=TOP|X=0|Y=0|XSIZE=1|YSIZE=1
    """
    let document = try AsciiPcbDocument(data: Data(text.utf8))
    #expect(document.board.tracks.count == 1 && document.board.tracks.slotCount == 3)
    #expect(Array(document.board.tracks.ids).first?.slot == 2)
    #expect(document.board.tracks.columns.header.net[2] == UInt32.max)
    #expect(document.board.pads.count == 0)
    #expect(document.problems.count == 4)
    #expect(document.preservingData() == Data(text.utf8))
}

@Test func asciiPcbCorpusCensusAndIndependentSpotChecks() throws {
    let files = Corpus.files().filter { $0.pathExtension.lowercased() == "pcbdoc" }
    guard !files.isEmpty else { try Test.cancel("corpus unavailable") }
    var found = 0
    for url in files {
        let original = try Data(contentsOf: url)
        guard AsciiPcbDocument.recognizes(original) else { continue }
        found += 1
        let document = try AsciiPcbDocument(contentsOf: url)
        #expect(document.preservingData() == original)
        if url.lastPathComponent == "ASCII_LimeSDR-USB_1v4.PcbDoc" {
            #expect(document.recordCounts["Track"] == 31762)
            #expect(document.recordCounts["Pad"] == 4063)
            #expect(document.recordCounts["Region"] == 1662)
            #expect(document.board.pads.count == 4063)
            #expect(document.board.texts.count == 2924)
            #expect(document.board.shapeBasedRegions.count == 1444)
            #expect(document.board.regions.count == 217)
            #expect(document.board.nets.count == 627)
            #expect(document.board.components.count == 858)
        } else {
            #expect(document.recordCounts["Track"] == 703)
            #expect(document.board.vias.count == 84)
            #expect(document.board.shapeBasedRegions.count == 31)
            #expect(document.board.tracks.columns.startX[0] == 15946060)
        }
        print("ASCII \(url.lastPathComponent): source \(document.recordCounts), decoded \(document.counts), problems \(document.problems.count)")
    }
    #expect(found == 2) // LimeSDR ASCII export and SimpleFOCShield.
}

@Test func asciiPcbContoursHaveTickFractionsAndHoles() throws {
    let data = Data((asciiHeader + """
    RECORD=Region|LAYER=TOP|KIND=0|MAINCONTOURVERTEXCOUNT=3|MVX0=0.25|MVY0=0|MVX1=10000|MVY1=0|MVX2=0|MVY2=10000|HOLECOUNT=1|HOLE0VERTEXCOUNT=3|H0VX0=1.125|H0VY0=1|H0VX1=2|H0VY1=1|H0VX2=1|H0VY2=2
    RECORD=Region|LAYER=TOP|KIND=0|ISSHAPEBASED=TRUE|MAINCONTOURVERTEXCOUNT=3|VX0=0|VY0=0|VX1=1|VY1=0|VX2=0|VY2=1|HOLECOUNT=0
    RECORD=Region|LAYER=TOP|KIND=0|ISSHAPEBASED=TRUE|MAINCONTOURVERTEXCOUNT=3|VX0=0|VY0=0|VX1=1|VY1=0|VX2=0|VY2=1|VX3=0|VY3=0|HOLECOUNT=0
    RECORD=Region|LAYER=TOP|ISSHAPEBASED=TRUE|VX9223372036854775807=0
    RECORD=Polygon|LAYER=TOP|VX-2=0
    """).utf8)
    let doc = try AsciiPcbDocument(data: data)
    #expect(doc.board.regions.count == 1)
    #expect(doc.board.shapeBasedRegions.count == 2)
    #expect(doc.board.shapeBasedRegions.isLive(1))
    let region = doc.board.regions.columns.row(at: 0, document: doc.board.document)
    #expect(region.contours == 0..<2)
    #expect(doc.board.contours[0].first?.x == FractionalCoord(exactly: 0.25))
    #expect(doc.board.contours[1].first?.x == FractionalCoord(exactly: 1.125))
    #expect(!doc.problems.isEmpty)
    #expect(doc.preservingData() == data)
}

@Test func asciiPcbRegionWorkIsBoundedBeforeAllocatingMissingContours() throws {
    let holes = (0..<1000).map { "|HOLE\($0)VERTEXCOUNT=100000" }.joined()
    for main in ["|MAINCONTOURVERTEXCOUNT=100000", "|MAINCONTOURVERTEXCOUNT=3|MVX0=0|MVY0=0|MVX1=1|MVY1=0|MVX2=0|MVY2=1"] {
        let data = Data((asciiHeader + "RECORD=Region|LAYER=TOP|HOLECOUNT=1000" + main + holes).utf8)
        let document = try AsciiPcbDocument(data: data)
        #expect(document.board.regions.count == 0)
        #expect(document.board.contours.count <= 1)
        #expect((1...2).contains(document.problems.count))
        #expect(document.preservingData() == data)
    }
}

@Test func asciiPcbMultilineTextAndComponentBody() throws {
    let text = asciiHeader + "|RECORD=Component|ID=0|LAYER=TOP|X=0|Y=0\r\n"
        + "|RECORD=Text|LAYER=TOPOVERLAY|X=0mil|Y=1mil|HEIGHT=10mil|TEXT=one\r\n two\r\n\r\n three|WIDTH=2mil|FONTNAME=Arial\r\n"
        + "RECORD=ComponentBody|COMPONENT=0|LAYER=MECHANICAL13|ISSHAPEBASED=TRUE|MAINCONTOURVERTEXCOUNT=3|KIND0=0|VX0=0mil|VY0=0mil|KIND1=0|VX1=10mil|VY1=0mil|KIND2=0|VX2=0mil|VY2=10mil|STANDOFFHEIGHT=1mil|OVERALLHEIGHT=39.3701mil\r\n"
    let document = try AsciiPcbDocument(data: Data(text.utf8))
    #expect(document.board.texts.count == 1)
    #expect(document.board.texts.columns.text[0] == "one\r\n two\r\n\r\n three")
    #expect(document.board.texts.columns.strokeWidth[0] == 20000 && document.board.texts.columns.font[0] == "Arial")
    #expect(document.board.bodies.count == 1)
    let body = document.board.bodies.columns.row(at: 0, document: document.board.document)
    #expect(body.overallHeight == 393701 && body.standoffHeight == 10000 && body.header.component != nil)
    #expect(document.board.contours[body.contours.lowerBound].count == 3)
    #expect(document.problems.isEmpty)
}

@Test func asciiPcbBodyArcsAreFlaggedAndMalformedBodiesStayBounded() throws {
    let arc = "RECORD=ComponentBody|LAYER=MECHANICAL13|MAINCONTOURVERTEXCOUNT=3|KIND0=1|VX0=0|VY0=0|KIND1=0|VX1=10mil|VY1=0|KIND2=0|VX2=0|VY2=10mil\r\n"
    let bad = String(repeating: "RECORD=ComponentBody|LAYER=MECHANICAL13|MAINCONTOURVERTEXCOUNT=100000|VX99999=0\r\n", count: 50)
    let document = try AsciiPcbDocument(data: Data((asciiHeader + arc + bad).utf8))
    #expect(document.board.bodies.count == 1)
    #expect(document.problems.filter { if case .approximation = $0.reason { true } else { false } }.count == 1)
    #expect(document.problems.count == 101) // one arc note plus two problems (first VX/VY) per malformed body, not per vertex
}

/// Known ambiguity: a TEXT line that itself starts with `RECORD=` or `|RECORD=` ends the record there.
@Test func asciiPcbTextLineStartingWithRecordKeyEndsTheRecord() throws {
    let document = try AsciiPcbDocument(data: Data((asciiHeader + "|RECORD=Text|LAYER=TOP|X=0|Y=0|HEIGHT=1mil|TEXT=a\r\nRECORD=Net|NAME=b|WIDTH=1mil\r\n").utf8))
    #expect(document.board.nets.count == 1 && document.board.texts.columns.text[0] == "a")
}

@Test(arguments: ["\r", "\n", "\r\n"])
func asciiPcbHeaderEndsAtAnyLineBreakBeforeABareRecord(_ eol: String) throws {
    let text = "|RECORD=Board|KIND=Protel_Advanced_PCB|VERSION=5.00" + eol + "RECORD=Region|LAYER=TOP|KIND=0|MAINCONTOURVERTEXCOUNT=3|MVX0=0|MVY0=0|MVX1=1|MVY1=0|MVX2=0|MVY2=1" + eol
    let document = try AsciiPcbDocument(data: Data(text.utf8))
    #expect(document.recordCounts["Region"] == 1 && document.board.regions.count == 1)
}

@Test func asciiPcbRoundedRectangleSpellingAndLayerSpecificShapes() throws {
    let text = asciiHeader + """
    |RECORD=Pad|LAYER=MULTILAYER|NAME=1|X=0|Y=0|XSIZE=10mil|YSIZE=8mil|SHAPE=roundedrectangle|TOPLAYERCRPCT=30
    |RECORD=Pad|LAYER=MULTILAYER|NAME=2|X=0|Y=0|XSIZE=10mil|YSIZE=8mil|SHAPE=RECTANGLE|TOPSHAPE=ROUNDEDRECTANGLE|BOTSHAPE=RECTANGLE|TOPLAYERCRPCT=40
    """
    let document = try AsciiPcbDocument(data: Data(text.utf8))
    #expect(document.board.pads.count == 2 && document.board.padStacks.count == 2)
    #expect(document.board.padStacks[0].alternativeShape.allSatisfy { $0 == 9 } && document.board.padStacks[0].cornerRadius[0] == 30)
    #expect(document.board.padStacks[1].alternativeShape[0] == 9 && document.board.padStacks[1].alternativeShape[31] == 0)
    #expect(document.board.pads.columns.top[1].shape == 1)
}
