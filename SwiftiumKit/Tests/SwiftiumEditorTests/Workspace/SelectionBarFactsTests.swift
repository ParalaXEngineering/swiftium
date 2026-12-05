import CoreGraphics
import Foundation
import SwiftiumEditor
import SwiftiumSession
import Testing

// Editor-ux Rules: every fact once on screen.

/// The bar leaves out a viewer row that repeats its header (a track's "No net" title and Net row), the tab's file or a link
/// the Links column shows, and a note repeating the subtitle; grouped library rows are kept as they are.
@MainActor @Test func theSelectionBarShowsEachFactOnce() throws {
    let json = """
    {"kind":"Track","title":"No net","subtitle":"U1","notes":["U1","Footprint"],"links":[{"name":"Datasheet","target":"https://x.test/a.pdf","isPDF":true}],
     "properties":[{"name":"Net","value":"No net","hidden":false},{"name":"Layer","value":"Top Layer","hidden":false},
                   {"name":"Component","value":"U1","hidden":false},{"name":"Sheet","value":"A.SchDoc","hidden":false},{"name":"Name","value":"No net","hidden":false,"group":"General"}],
     "parameters":[{"name":"Datasheet","value":"https://x.test/a.pdf","hidden":false},{"name":"HelpURL","value":"https://x.test/b","hidden":false}]}
    """
    let shown = SelectionBarFacts.shown(try JSONDecoder().decode(ObjectInfo.self, from: Data(json.utf8)), onScreen: ["A.SchDoc"])
    #expect(shown.notes == ["Footprint"] && shown.properties.map(\.name) == ["Layer", "Name"])
    #expect(shown.parameters.map(\.name) == ["HelpURL"])
}

/// Rows are matched by meaning: a comment "GND" hides the Comment row, never the pins it happens to name.
@MainActor @Test func aCommentMatchingPinNetsKeepsThePins() throws {
    let json = """
    {"kind":"Part","title":"U1","subtitle":"GND","notes":[],"links":[],
     "properties":[{"name":"Pin 1 · VSS","value":"GND","hidden":false},{"name":"Pin 2","value":"GND","hidden":false}],
     "parameters":[{"name":"Comment","value":"GND","hidden":false},{"name":"Value","value":"GND","hidden":false}]}
    """
    let shown = SelectionBarFacts.shown(try JSONDecoder().decode(ObjectInfo.self, from: Data(json.utf8)))
    #expect(shown.properties.count == 2 && shown.parameters.isEmpty)
}

/// BOM display preparation is snapshot-only and can run off the UI actor, including filtering and icon lookup.
@MainActor @Test func bomDisplayPreparesEveryFieldBeforeSelection() async {
    var info = ObjectInfo(kind: "BOM line", title: "R1", subtitle: "Line 1 · ×1")
    info.notes = ["R1", "Resistor"]
    info.properties = [.init("Comment", "R1"), .init("Designators", "R1"), .init("Quantity", "1")]
    info.parameters = (0..<40).map { .init("Parameter \($0)", "Value \($0)") }
    info.parameters += [.init("Manufacturer", "Maker"), .init("Datasheet", "https://example.test/a.pdf")]
    info.links = info.parameters.compactMap { ObjectInfo.link(name: $0.name, value: $0.value) }
    let source = info
    let display = await Task.detached { SelectionBarFacts.Display(source) }.value
    #expect(display.info == SelectionBarFacts.shown(LibraryProperties.compact(info)))
    #expect(display.info.notes == ["Resistor"])
    #expect(display.properties.map(\.field.name) == ["Designators", "Quantity"])
    #expect(display.properties.map(\.symbol) == ["sw.designator", "number"])
    #expect(display.parameters.count == 41)
    #expect(display.parameters.first?.symbol == "sw.manufacturer")
    #expect(display.parameters.first { $0.field.name == "Parameter 0" }?.wrapsWords == true)
    #expect(display.info.links.first?.target == "https://example.test/a.pdf")
}

/// The real bar path (`Display`, which compacts first) pairs a component link with its description for parts and PCB components alike.
@MainActor @Test(arguments: ["Part", "Component"]) func barDisplayLabelsLinksByDescriptionAndUnpairedByHost(kind: String) {
    let url = "https://example.test/c.pdf"
    func display(_ parameters: [ObjectInfo.Field]) -> SelectionBarFacts.Display {
        .init(ObjectInfo(kind: kind, title: "U1", parameters: parameters, links: parameters.compactMap { ObjectInfo.link(name: $0.name, value: $0.value) }))
    }
    let paired = display([.init("ComponentLink1Description", "Safety data"), .init("ComponentLink1URL", url)])
    #expect(paired.info.links.map(\.name) == ["Safety data"])
    #expect(!paired.info.parameters.contains { $0.name.contains("ComponentLink") })
    let unpaired = display([.init("ComponentLink1URL", url)])
    #expect(unpaired.info.links.map(\.name) == ["example.test"])
    #expect(!unpaired.info.parameters.contains { $0.name.contains("ComponentLink") })
    let placeholder = display([.init("ComponentLink3Description", "Manual"), .init("ComponentLink3URL", "NULL")])
    #expect(placeholder.info.links.isEmpty)
    #expect(!placeholder.info.parameters.contains { $0.name.contains("URL") })
}

@MainActor @Test func selectionBarReplacesGenericLinkLabelAndKeepsRawSource() {
    let url = "https://example.test/component.pdf"
    let source = ObjectInfo(kind: "Part", title: "U1", parameters: [.init("ComponentLink1Description", "Safety data"), .init("ComponentLink1URL", url),
        .init("Supplier 1", "RS"), .init("Supplier Part Number 1", "123")], links: [url].compactMap { ObjectInfo.link(name: "ComponentLink1URL", value: $0) })
    let shown = SelectionBarFacts.shown(source)
    #expect(shown.links.map(\.name) == ["Safety data"] && shown.links.map(\.target) == [url])
    #expect(shown.parameters.map(\.value) == ["RS · 123"])
    #expect(source.parameters.count == 4 && source.links.first?.name == "ComponentLink1URL")
}
