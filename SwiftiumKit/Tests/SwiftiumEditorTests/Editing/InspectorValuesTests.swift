import Foundation
import Testing
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor

// Moved from the hosted `LibraryPropertiesTests` (pure value checks of the inspector's point table and dial).

@MainActor @Test func inspectorPointTablePreservesContoursAndPendingCoordinateText() throws {
    let source = "1.234567, -2; 3, 4 mm\n 5, 6; 7, 8 mil"
    var table = try #require(InspectorPointText(source))
    #expect(table.text == source)
    table.set("9.87654321", contour: 0, row: 0, axis: 0)
    #expect(table.text == "9.87654321, -2; 3, 4 mm\n 5, 6; 7, 8 mil")
    // 10 mil right of the last point, in the contour's mm: the shortest text of 3 mm's tick (1 181 102) plus 100 000.
    table.insert(contour: 0, step: 100_000, unit: .mil)
    #expect(table.text == "9.87654321, -2; 3, 4; 3.254, 4 mm\n 5, 6; 7, 8 mil")
    table.remove(contour: 0, row: 2)
    #expect(table.text == "9.87654321, -2; 3, 4 mm\n 5, 6; 7, 8 mil")
    table.set("-", contour: 0, row: 1, axis: 1)
    #expect(table.coordinate(0, 1, 1) == "-")
    #expect(table.text.hasSuffix("5, 6; 7, 8 mil"))
    #expect(InspectorPointText("1, 2, 3; malformed") == nil)
    var spaced = try #require(InspectorPointText("100, 300; 100, 500 mil"))
    spaced.remove(contour: 0, row: 1)
    #expect(spaced.text == "100, 300 mil")
}

/// QM-U1: a vertex cell typed with the French decimal comma is stored with a point (the schema's text stays POSIX, so the
/// table still splits it); + adds after the chosen row one grid step right of it; a Bezier adds and removes whole segments.
@MainActor @Test func inspectorVertexTableTakesTheDecimalCommaAndAddsAfterTheChosenRow() throws {
    let fr = Locale(identifier: "fr_FR")
    var polygon = SchematicNode.altiumDefault(.polygon)
    polygon.content = .path([.init(x: 0, y: 0), .init(x: 1_000_000, y: 0), .init(x: 1_000_000, y: 1_000_000)], closed: true)
    var context = LibraryPrimitiveDraft.context(.mil); context.locale = fr
    let draft = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .node(polygon), unit: .mil, context: context)
    let shown = try #require(draft.fields["Vertices"])
    #expect(shown == "0, 0; 100, 0; 100, 100 mil")
    var table = try #require(InspectorPointText(shown))
    table.set("2,54", contour: 0, row: 1, axis: 0, unit: .mil, locale: fr)
    #expect(table.text == "0, 0; 2.54, 0; 100, 100 mil" && table.coordinate(0, 1, 0) == "2.54")
    table.set("12,5", contour: 0, row: 2, axis: 1, unit: .mil, locale: fr)
    #expect(table.text == "0, 0; 2.54, 0; 100, 12.5 mil" && InspectorPointText(table.text)?.contours[0].count == 3)
    draft.fields["Vertices"] = table.text
    guard case let .node(edited) = try draft.value(), case let .path(points, _) = edited.content else { Issue.record("Expected polygon"); return }
    #expect(points == [.init(x: 0, y: 0), .init(x: 25_400, y: 0), .init(x: 1_000_000, y: 125_000)])
    // The chosen first row: the new point follows it, a 100 mil grid step right.
    table.insert(after: 0, contour: 0, step: 1_000_000, unit: .mil)
    #expect(table.text == "0, 0; 100, 0; 2.54, 0; 100, 12.5 mil")
    table.remove(contour: 0, row: 1)
    #expect(table.text == "0, 0; 2.54, 0; 100, 12.5 mil")
    var bezier = try #require(InspectorPointText("0, 0; 100, 0; 200, 0; 300, 0 mil"))
    bezier.insert(contour: 0, count: 3, step: 1_000_000, unit: .mil)
    #expect(bezier.text == "0, 0; 100, 0; 200, 0; 300, 0; 400, 0; 500, 0; 600, 0 mil")
    bezier.remove(contour: 0, row: 5, count: 3)
    #expect(bezier.text == "0, 0; 100, 0; 200, 0; 300, 0 mil")
}

/// QM-U1 review: a German grouped value ("1.234,5") loses its grouping; a point decimal stays as typed.
@MainActor @Test func inspectorVertexCellTakesGermanGroupedValues() throws {
    let de = Locale(identifier: "de_DE")
    var table = try #require(InspectorPointText("0, 0; 100, 0 mil"))
    table.set("1.234,5", contour: 0, row: 0, axis: 0, unit: .mil, locale: de)
    table.set("2.54", contour: 0, row: 1, axis: 0, unit: .mil, locale: de)
    #expect(table.text == "1234.5, 0; 2.54, 0 mil")
    let draft = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .node(.altiumDefault(.wire)), unit: .mil)
    draft.fields["Vertices"] = table.text
    guard case let .node(node) = try draft.value(), case let .path(points, _) = node.content else { Issue.record("Expected wire"); return }
    #expect(points.map(\.x) == [12_345_000, 25_400])
}

/// QM-U1 review: an inserted vertex keeps the anchor's exact ticks (0.1234 mil plus a 1 mil step is 1.1234 mil), in mm too.
@MainActor @Test func inspectorVertexInsertKeepsExactTicks() throws {
    var table = try #require(InspectorPointText("0.1234, 0 mil"))
    table.insert(contour: 0, step: 10_000, unit: .mil)
    #expect(table.text == "0.1234, 0; 1.1234, 0 mil")
    var mm = try #require(InspectorPointText("0, 0 mm"))
    mm.insert(contour: 0, step: 12_345, unit: .mm)
    let x = try #require(PropertyFormat.parseLength(mm.coordinate(0, 1, 0), .mm, locale: Locale(identifier: "en_US_POSIX")))
    #expect(x == 12_345)
}

/// QM-U1: the dial's angle under a drag, counterclockwise from +X in whole degrees (15 with Shift).
@MainActor @Test func inspectorDialAngleFollowsThePointer() {
    let c = InspectorDialGeometry.size / 2
    #expect(InspectorDialGeometry.angle(at: .init(x: c * 2, y: c), step: 1) == 0)
    #expect(InspectorDialGeometry.angle(at: .init(x: c, y: 0), step: 1) == 90)
    #expect(InspectorDialGeometry.angle(at: .init(x: 0, y: c), step: 1) == 180)
    #expect(InspectorDialGeometry.angle(at: .init(x: c, y: c * 2), step: 1) == 270)
    let p = InspectorDialGeometry.point(37.4, .init(x: c, y: c), 20)
    #expect(InspectorDialGeometry.angle(at: p, step: 1) == 37 && InspectorDialGeometry.angle(at: p, step: 15) == 30)
    #expect(InspectorDialGeometry.angle(at: InspectorDialGeometry.point(359.7, .init(x: c, y: c), 20), step: 1) == 0)
}

@MainActor @Test func inspectorPointCellAllowsBackspacingAnExplicitUnit() throws {
    for (row, axis) in [(0, 0), (0, 1), (1, 0), (1, 1)] {
        var table = try #require(InspectorPointText("0, 0; 0, 0 mil"))
        table.set("5mm", contour: 0, row: row, axis: axis)
        #expect(table.coordinate(0, row, axis) == "5mm")
        for text in ["5m", "5", "", "5"] {
            table.set(text, contour: 0, row: row, axis: axis)
            #expect(table.coordinate(0, row, axis) == text)
        }
        let draft = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .node(.altiumDefault(.wire)), unit: .mil)
        draft.fields["Vertices"] = table.text
        guard case let .node(node) = try draft.value(), case let .path(points, _) = node.content else { Issue.record("Expected wire"); return }
        #expect((axis == 0 ? points[row].x : points[row].y) == 50_000)
    }
}

@MainActor @Test func inspectorPointTableEditsRoundTripThroughDraftContract() throws {
    var node = SchematicNode.altiumDefault(.wire)
    let points = [SchematicPoint(x: 0, y: 0), SchematicPoint(x: 1_000_000, y: 0)]
    node.content = .path(points, closed: false)
    let draft = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .node(node), unit: .mil)
    let vertices = try #require(draft.fields["Vertices"])
    var table = try #require(InspectorPointText(vertices))
    table.set("200", contour: 0, row: 0, axis: 0)
    table.insert(contour: 0, step: 1_000_000, unit: .mil)
    draft.fields["Vertices"] = table.text
    guard case let .node(edited) = try draft.value(), case let .path(editedPoints, _) = edited.content else { Issue.record("Expected wire"); return }
    #expect(editedPoints.first?.x == 2_000_000)
    #expect(editedPoints.count == points.count + 1)
    var mixed = try #require(InspectorPointText("100, 200; 300, 400 mil"))
    mixed.set("0.254 mm", contour: 0, row: 1, axis: 1)
    draft.fields["Vertices"] = mixed.text
    guard case let .node(withUnits) = try draft.value(), case let .path(unitPoints, _) = withUnits.content else { Issue.record("Expected wire"); return }
    #expect(unitPoints[0].x == 1_000_000)
    #expect(unitPoints[1].y == 100_000)
    mixed.set("0.254 mm", contour: 0, row: 0, axis: 0)
    #expect(mixed.coordinate(0, 0, 0) == "0.254 mm")
    draft.fields["Vertices"] = mixed.text
    guard case let .node(explicitX) = try draft.value(), case let .path(explicitPoints, _) = explicitX.content else { Issue.record("Expected wire"); return }
    #expect(explicitPoints[0].x == 100_000)
}
