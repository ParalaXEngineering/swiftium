import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import Testing

/// Moved from the hosted `InspectorLayoutRuleTests` (UI-free part); the all-kinds check that opens a `LibraryViewer` stays hosted.
@MainActor @Suite struct InspectorLayoutTests {
    @Test func partAndDisplayModeBelongOnlyToSchLibObjects() throws {
        var context = LibraryProperties.context(.mil, fonts: [.init()]); context.partCount = 2; context.modeCount = 2
        for record in [SchematicRecord.pin, .label, .line, .polyline, .polygon, .bezier, .arc, .ellipticalArc, .ellipse, .pie, .rectangle, .roundRectangle, .textFrame, .designator, .parameter, .image] {
            var node = SchematicNode.altiumDefault(record); node.part = 1
            let object = LibraryObject(.node(node)), board = InspectorLayout.board(object)
            context.editingSymbol = false
            #expect(!LibraryProperties.fields(object, context).contains { ["Part", "Display mode"].contains($0.key) })
            context.editingSymbol = true
            let fields = LibraryProperties.fields(object, context)
            #expect(fields.filter { ["Part", "Display mode"].contains($0.key) }.count == 2)
            let more = InspectorLayout.resolve(board, fields).filter { $0.title == "More" }.flatMap(\.rows).flatMap(\.keys)
            #expect(!fields.contains { $0.editable && more.contains($0.key) }, "\(board)")
        }
    }

    /// A component's Lock primitives row sits in the Location block with the caption "Primitives" (so it is not left to More).
    @Test func componentLockPrimitivesIsALocationRow() {
        let row = InspectorLayout.blocks("Component").first { $0.title == "Location" }?.rows.first { $0.keys == ["Lock primitives"] }
        #expect(row?.label == "Lock" && row?.captions == ["Primitives"])
    }

    /// The PCB Polygon modal: Properties, Fill, Same-net objects, Removals; each removal flag beside its value.
    @Test func pcbPolygonSections() {
        let blocks = InspectorLayout.blocks("PCB Polygon")
        #expect(blocks.map(\.title) == ["Properties", "Fill", "Same-net objects", "Removals"])
        #expect(blocks[1].rows.map(\.keys) == [["Fill"], ["Track width"], ["Grid size"]] && blocks[2].rows.map(\.keys) == [["Pour over"]])
        #expect(blocks[3].rows.map(\.keys) == [["Remove dead copper"], ["Remove islands", "Island area"], ["Remove necks", "Neck width"]] && blocks[3].rows[1].captions == ["Smaller than"])
    }
}
