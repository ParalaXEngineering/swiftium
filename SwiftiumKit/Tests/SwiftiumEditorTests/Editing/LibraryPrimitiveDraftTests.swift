import Foundation
import Testing
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor

// Moved from the hosted `LibraryPropertiesTests` (UI-free draft checks).

@MainActor @Test func propertyModalSpecialParameterNamesDependOnTheirOwner() throws {
    func parameter(_ name: String) -> SchematicNode {
        var p = SchematicNode.altiumDefault(.parameter)
        p.properties["NAME"] = name; p.content = .text("original")
        return p
    }
    let part = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .node(.init(recordKind: SchematicRecord.component.rawValue, content: .component(currentPart: 1, displayMode: 0, reference: "R"))), parameters: [parameter("Comment"), parameter("ClassName")], unit: .mil)
    #expect(part.parameterRows.map(\.name) == ["ClassName"] && part.fields["Comment"] == "original")
    part.parameterRows[0].value = "part class"
    #expect(try part.parameters().first { $0.properties["NAME"] == "ClassName" }?.content == .text("part class"))
    let directive = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .node(.altiumDefault(.parameterSet)), parameters: [parameter("Comment"), parameter("ClassName")], unit: .mil)
    #expect(directive.parameterRows.map(\.name) == ["Comment"] && directive.fields["Net class"] == "original")
    directive.parameterRows[0].value = "directive comment"
    directive.fields["Net class"] = "Power"
    #expect(try directive.parameters().first { $0.properties["NAME"] == "Comment" }?.content == .text("directive comment"))
    #expect(try directive.parameters().first { $0.properties["NAME"] == "ClassName" }?.content == .text("Power"))
}

@MainActor @Test func propertyModalParametersCoverEveryWritableOwner() throws {
    #expect(LibraryPrimitiveDraft.parameterOwners == Schematic.owners(of: .parameter))
    for record in LibraryPrimitiveDraft.parameterOwners {
        var parameter = SchematicNode.altiumDefault(.parameter)
        parameter.properties["NAME"] = "Custom"; parameter.hidden = true
        let draft = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .node(.altiumDefault(record)), parameters: [parameter], unit: .mil)
        #expect(draft.supportsParameters && draft.parameterRows.count == 1, "\(record)")
        #expect(draft.parameterRows.first?.visible == false)
        draft.parameterRows[0].value = "Changed"
        #expect(try draft.parameters().first?.content == .text("Changed"))
    }
}

@MainActor @Test func propertyModalMultipleFootprintModelsDoNotDuplicateDraftKeys() {
    var context = LibraryPrimitiveDraft.context(.mil)
    context.editingComponent = true
    context.componentDetails = [.init("Footprint", "0603"), .init("Footprint", "0805")]
    let draft = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .node(.init(recordKind: SchematicRecord.component.rawValue, content: .component(currentPart: 1, displayMode: 0, reference: "R"))), unit: .mil, context: context)
    #expect(draft.fields["Footprint"] == "0603, 0805" && draft.fields["Designator"] == "")
}

@MainActor @Test func inspectorParameterFieldFocusSelectsAnExistingRowForRemoval() throws {
    for field in ["name", "value"] {
        var parameter = SchematicNode.altiumDefault(.parameter)
        parameter.properties["NAME"] = "Existing"; parameter.content = .text("Retained until removed")
        let draft = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .node(.altiumDefault(.pin)), parameters: [parameter], unit: .mil)
        let row = try #require(draft.parameterRows.first)
        #expect(draft.selectedParameter == nil && row.originalIndex == 0)
        // LibraryEditBar forwards the focused field's key through this same selection path.
        draft.selectParameter(focused: "parameter-\(field)-\(row.id)")
        #expect(draft.selectedParameter == row.id)
        draft.selectParameter(focused: nil)
        #expect(draft.selectedParameter == row.id)
        draft.removeSelectedParameter()
        #expect(draft.parameterRows.isEmpty && draft.selectedParameter == nil)
        #expect(try draft.parameters().isEmpty)
    }
}

/// B1821: Tab's Properties modal focuses the object's name field, not its position: a net label's text, a pin's designator, a
/// port's, power port's or sheet entry's name; a kind without one takes its first typed field.
@MainActor @Test func propertiesFocusTheNameFieldOfTheObjectsKind() {
    for (record, key) in [(SchematicRecord.netLabel, "Text"), (.pin, "Designator"), (.port, "Name"), (.powerPort, "Name"), (.sheetEntry, "Name"), (.designator, "Text")] {
        let draft = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .node(.altiumDefault(record)), unit: .mil)
        let typed = LibraryPrimitiveDraft.typed(draft.properties)
        #expect(LibraryPrimitiveDraft.firstFocus(kind: LibraryProperties.kind(draft.working), typed) == key, "\(record)")
    }
    #expect(LibraryPrimitiveDraft.firstFocus(kind: "Part", ["X", "Designator"]) == "Designator")
    #expect(LibraryPrimitiveDraft.firstFocus(kind: "Line", ["X", "Y"]) == "X" && LibraryPrimitiveDraft.firstFocus(kind: "Port", ["X"]) == "X")
}
