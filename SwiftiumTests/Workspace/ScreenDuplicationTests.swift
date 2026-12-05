import AltiumFormats
import Foundation
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditor
import Testing
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

// Editor-ux Rules: every fact once on screen.



/// Bar rows stay on one line and the column is as wide as its rows: names, then values lined up after the widest name.
@MainActor @Test func barRowsKeepOneLineAndTheColumnFitsThem() throws {
    func size(_ view: some View) throws -> CGSize {
        let renderer = ImageRenderer(content: view.font(.footnote)); renderer.scale = 1
        let image = try #require(renderer.cgImage)
        return CGSize(width: image.width, height: image.height)
    }
    let rows = [("Shape", "Rectangular"), ("Size X", "185.04 mil"), ("Solder Expansion", "4 mil")]
    let column = FittingRows(cells: 2) {
        ForEach(rows, id: \.0) { name, value in Text(name); Text(value).lineLimit(1) }
        Text("Show all")
    }
    let line = try size(Text("Shape")).height, total = try size(column)
    let names = try rows.map { try size(Text($0.0)).width }.max()!, values = try rows.map { try size(Text($0.1)).width }.max()!
    #expect(abs(total.height - (3 * line + 3 * 4)) <= 3)
    #expect(abs(total.width - (names + 6 + values)) <= 3)
}

/// A narrow bar's one column: rows wider than the column truncate their name and value inside it, instead of being cut at its edge.
@MainActor @Test func narrowBarRowsTruncateInsideTheColumn() throws {
    let rows = [("Manufacturer Part Number", "GRM21BR61A475KA73L"), ("Comment", "10k")]
    let column = FittingRows(cells: 3) {
        ForEach(rows, id: \.0) { name, value in Text("#"); Text(name).lineLimit(1); Text(value).lineLimit(1) }
        Text("Show all 2")
    }.font(.footnote)
    let renderer = ImageRenderer(content: column); renderer.scale = 1
    let natural = try #require(renderer.cgImage).width
    renderer.proposedSize = .init(width: 150, height: 120)
    #expect(natural > 150)
    #expect(try #require(renderer.cgImage).width <= 150)
}

@MainActor @Test func barRowsRemeasureChangedTextAndFont() throws {
    func content(_ value:String, size:CGFloat = 12) -> some View {
        FittingRows {
            Text(value)
            Text("Show all")
        }.font(.system(size:size))
    }
    let renderer = ImageRenderer(content:content("A"))
    let initial = try #require(renderer.cgImage).width
    renderer.content = content("A much wider row")
    let wider = try #require(renderer.cgImage).width
    #expect(wider > initial)
    renderer.content = content("A much wider row",size:24)
    #expect(try #require(renderer.cgImage).width > wider)
    renderer.content = content("A")
    #expect(try #require(renderer.cgImage).width == initial)
}

/// The frequently updated BOM columns have stable widths; Show all retains the full text of truncated cells.
@MainActor @Test func bomBarRowsKeepBoundedColumnsWhenValuesChange() throws {
    func content(_ value: String) -> some View {
        FittingRows(cells: 3, totalRows: 1, fixedWidths: [16, 130, 220]) {
            Text("#"); Text("Manufacturer").lineLimit(1); Text(value).lineLimit(1)
            Text("Show all 1")
        }.font(.footnote).frame(height: 120)
    }
    let renderer = ImageRenderer(content: content("Maker"))
    let initial = try #require(renderer.cgImage)
    #expect(abs(CGFloat(initial.width) - (16 + 130 + 220 + 12)) <= 1)
    renderer.content = content(String(repeating: "Long manufacturer name ", count: 50))
    let changed = try #require(renderer.cgImage)
    #expect(changed.width == initial.width)
    #expect(changed.height == initial.height)
    #expect(FittingRows.fit([16], truncated: [false], button: 16, in: 120, spacing: 4, more: true) == (1, true))
}

/// Information wins over actions: a narrow bar (iPad portrait with the navigator, ~500 pt) folds its columns into one of
/// 140 pt or more beside a two-column cluster (three buttons and More); a 420 pt bar keeps one cluster column; iPad landscape
/// and a 1200 pt Mac window keep three columns and 200 pt of columns.
@MainActor @Test func narrowBarsKeepThePropertyColumns() {
    for (width, columns) in [(420.0, 1), (500, 2), (640, 3), (860, 3), (1000, 3)] {
        #expect(SelectionBar.clusterColumns(width) == columns, "\(width)")
        let used = SelectionBar.identityWidth(width) + 24 + CommandCluster.width(columns: columns, narrow: SelectionBar.isNarrow(width)) + 2 * SelectionBar.clusterPadding(width)
        #expect(width - used >= SelectionBar.infoWidth(width), "\(width)")
    }
}

@MainActor @Test func importantComponentValuesLeadTheNarrowBarAndFullValuesStayAvailable() {
    let source = ObjectInfo(kind: "Part", title: "U1", parameters: [.init("Batch", "Archive"), .init("Manufacturer", "Maker"),
        .init("Supplier 1", "Distributor · ORDER-123"), .init("Manufacturer Part Number", String(repeating: "LONG-", count: 20)), .init("Value", "22k")])
    let display = SelectionBar.Display(source)
    #expect(display.parameters.prefix(3).map(\.field.name) == ["Value", "Manufacturer Part Number", "Supplier 1"])
    #expect(SelectionBar.prefersParameters(display.info))
    #expect(display.info.parameters.first { $0.name == "Manufacturer Part Number" }?.value == String(repeating: "LONG-", count: 20))
    #expect(SelectionBar.compactParameterName(.init("Manufacturer Part Number", "ABC")) == "MPN")
    let repeatedValue = SelectionBar.shown(.init(kind: "Part", title: "U1", subtitle: "22k", parameters: [.init("Value", "22k"), .init("MPN", "EXACT")]))
    #expect(repeatedValue.parameters.map(\.name) == ["MPN"])
    let identity = SelectionBar.identityWidth(560, title: "MICROCONTROLLER_INTERFACE_BANK_A_DIFFERENTIAL_CLOCK_P", actions: 0)
    #expect(identity > SelectionBar.identityWidth(560) && identity <= 280)
    #expect(SelectionBar.clusterColumns(800, identity: 280) <= SelectionBar.clusterColumns(800))
    #expect(source.parameters.first?.name == "Batch")
    #expect(FittingRows.fit([16], truncated: [true], button: 16, in: 60, spacing: 4).more)
}

@MainActor @Test(.hostedWindow, .enabled(if: shotsEnabled)) func selectionBarNarrowLightDarkRefinementScreenshots() async throws {
    let source = ObjectInfo(kind: "Part", title: "U1", subtitle: "22k", properties: [.init("Footprint", "QFN-64")],
        parameters: [.init("Batch", "Archive"), .init("Value", "22k"), .init("Manufacturer Part Number", "ABC-1234567890-EXACT-PART-NUMBER"),
                     .init("Supplier1", "Distributor"), .init("Supplier1 Part Number", "ORDER-9876543210"), .init("Manufacturer", "Maker")])
    for (scheme, name) in [(ColorScheme.light, "light"), (.dark, "dark")] {
        for width in [CGFloat(560), 1040] {
            let view = VStack { Spacer(); SelectionBar(info: source) }.background(Inspector.panel)
            try await shot(view, size: .init(width: width, height: 250), name: "bar-\(name)-\(Int(width))", scheme: scheme)
        }
    }
}

@MainActor @Test(.hostedWindow, .enabled(if: shotsEnabled)) func longNetNameNarrowHeaderScreenshot() async throws {
    let source = ObjectInfo(kind: "Net", title: "MICROCONTROLLER_INTERFACE_BANK_A_DIFFERENTIAL_CLOCK_P",
        properties: [.init("Layers", "Top / Bottom"), .init("Connections", "16")])
    try await shot(VStack { Spacer(); SelectionBar(info: source) }.background(Inspector.panel),
        size: .init(width: 560, height: 250), name: "bar-long-net-narrow")
}
