import Foundation
import SwiftiumModel

/// Plain component values shared by the component panel and library-script inspection.
public struct SchLibComponent: Sendable, Codable {
    public struct Parameter: Sendable, Codable {
        public let slot: UInt32
        public let name, value: String
    }
    public struct Footprint: Sendable, Codable {
        public let slot: UInt32
        public let value: SchLibFootprint
        public let mappings: [SchLibPinMapping]
    }
    public let properties: SchLibComponentProperties
    public let unitCount: Int
    public let parameters: [Parameter]
    public let footprints: [Footprint]
    public let pins: [String]
    public init(_ item: EditableLibraryItem) throws(CommandError) {
        guard let sheet = item.schematic,let rootID = sheet.drawingOrder.first,let root = sheet.nodes[rootID],
              case .component = root.content else { throw .invalidArgument("A SchLib component is required") }
        let objects = SchematicObjects(sheet)
        guard let component = objects.component(rootID) else { throw .invalidArgument("Missing component root") }
        properties = .init(libraryReference:item.name,designItemID:component.designItemID,designator:component.reference,comment:component.parameters.first { $0.name.caseInsensitiveCompare("Comment") == .orderedSame }?.value ?? "",description:root.properties["COMPONENTDESCRIPTION"] ?? item.description)
        unitCount = max(1,component.partCount)
        parameters = component.parameters.filter { $0.name.caseInsensitiveCompare("Comment") != .orderedSame }.map { .init(slot:$0.id.slot,name:$0.name,value:$0.value) }
        footprints = component.implementations.filter { $0.modelType.uppercased() == "PCBLIB" }.map { model in
            .init(slot:model.id.slot,value:.init(name:model.modelName,library:sheet.nodes[model.id]?.properties["MODELDATAFILE0"] ?? "",description:model.description,current:model.isCurrent),mappings:model.pinMap.keys.sorted().map { .init(pin:$0,pads:model.pinMap[$0]!) })
        }
        pins = Array(Set(sheet.nodes.ids.compactMap { id -> String? in if case let .pin(_,_,_,designator) = sheet.nodes[id]?.content { designator } else { nil } })).sorted()
    }
}
