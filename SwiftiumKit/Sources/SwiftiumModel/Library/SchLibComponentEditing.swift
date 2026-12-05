import Foundation

public struct SchLibComponentProperties: Codable, Sendable, Equatable {
    public var libraryReference, designItemID, designator, comment, description: String
    public init(libraryReference: String, designItemID: String = "", designator: String = "U?", comment: String = "*", description: String = "") {
        self.libraryReference = libraryReference; self.designItemID = designItemID; self.designator = designator; self.comment = comment; self.description = description
    }
}
public struct SchLibFootprint: Codable, Sendable, Equatable {
    public var name, library, description: String
    public var current: Bool
    public init(name: String, library: String = "", description: String = "", current: Bool = true) {
        self.name = name; self.library = library; self.description = description; self.current = current
    }
}
public struct SchLibPinMapping: Codable, Sendable, Equatable {
    public var pin: String
    public var pads: [String]
    public init(pin: String, pads: [String]) { self.pin = pin; self.pads = pads }
}
/// Each action is applied inside one LibraryEdit transaction, including all owned implementation records.
public enum SchLibComponentEdit: Sendable {
    case properties(SchLibComponentProperties)
    case addUnit, removeUnit(Int), reorderUnits([Int])
    case parameter(slot: UInt32?, name: String, value: String)
    case removeParameter(UInt32)
    case footprint(slot: UInt32?, SchLibFootprint)
    case removeFootprint(UInt32)
    case pinMap(model: UInt32, [SchLibPinMapping])

    func apply(to item: EditableLibraryItem) throws(CommandError) -> EditableLibraryItem {
        guard var sheet = item.schematic, let rootID = sheet.drawingOrder.first, var root = sheet.nodes[rootID],
              case let .component(currentPart, mode, _) = root.content else { throw .invalidArgument("A SchLib component is required") }
        var result = item
        func valid(_ text: String, nonempty: Bool = false) throws(CommandError) {
            guard (!nonempty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty), !text.contains("\0"), !text.contains("|") else { throw .invalidArgument("Enter a nonempty, delimiter-free name or value") }
        }
        func id(_ slot: UInt32, record: SchematicRecord) throws(CommandError) -> SchematicNodeID {
            guard let id = SchematicNodeID(sheet.document,slot), let node = sheet.nodes[id], node.record == record else { throw .invalidArgument("Missing component record") }
            return id
        }
        func append(_ record: SchematicRecord, parent: SchematicNodeID, properties: [String:String] = [:], text: String? = nil) -> SchematicNodeID {
            var node = SchematicNode(recordKind:record.rawValue,content:text.map(SchematicContent.text) ?? .container,properties:properties)
            node.parent = parent; node.part = -1
            if record == .parameter || record == .designator || record == .implementation {
                node.properties["UNIQUEID"] = SchematicNode.newUniqueID(avoiding:Set(sheet.nodes.ids.compactMap { sheet.nodes[$0]?.uniqueID }))
            }
            let new = sheet.nodes.append(node); sheet.drawingOrder.append(new); return new
        }
        func remove(_ ids: Set<SchematicNodeID>) throws(CommandError) {
            var all = ids, changed = true
            while changed {
                changed = false
                for id in sheet.drawingOrder where sheet.nodes[id]?.parent.map(all.contains) == true { if all.insert(id).inserted { changed = true } }
            }
            for id in all { try sheet.nodes.remove(id) }
            sheet.drawingOrder.removeAll { all.contains($0) }
        }
        func child(_ record: SchematicRecord, parent: SchematicNodeID) throws(CommandError) -> SchematicNodeID? {
            let found = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == record && sheet.nodes[$0]?.parent == parent }
            guard found.count <= 1 else { throw .refused(reason:"Ambiguous component-owned records") }
            return found.first
        }
        func text(_ record: SchematicRecord, name: String, value: String) throws(CommandError) {
            let matches = sheet.drawingOrder.filter { sheet.nodes[$0]?.parent == rootID && sheet.nodes[$0]?.record == record && (record == .designator || sheet.nodes[$0]?.properties["NAME"]?.caseInsensitiveCompare(name) == .orderedSame) }
            guard matches.count <= 1 else { throw .refused(reason:"Ambiguous component text") }
            if let id = matches.first { var node = sheet.nodes[id]!; node.content = .text(value); try sheet.nodes.update(id,to:node) }
            else {
                let id = append(record,parent:rootID,properties:["NAME":name,"INDEXINSHEET":"-1"],text:value)
                var node = sheet.nodes[id]!; node.location = .init(x:-1_000_000,y:record == .designator ? 1_000_000 : -2_000_000); node.color = 8388608
                if record == .designator { node.properties["READONLYSTATE"] = "1" }
                try sheet.nodes.update(id,to:node)
            }
        }
        let count = max(1,(Int(root.properties["PARTCOUNT"] ?? "2") ?? 2)-1)
        switch self {
        case let .properties(values):
            for value in [values.libraryReference,values.designItemID,values.designator,values.comment,values.description] { try valid(value) }
            try valid(values.libraryReference,nonempty:true)
            root.content = .component(currentPart:currentPart,displayMode:mode,reference:values.libraryReference)
            root.properties["DESIGNITEMID"] = values.designItemID; root.properties["COMPONENTDESCRIPTION"] = values.description
            result.name = values.libraryReference; result.description = values.description
            let designator = !values.designator.isEmpty && values.designator.allSatisfy(\.isLetter) ? values.designator+"?" : values.designator
            try text(.designator,name:"Designator",value:designator)
            try text(.parameter,name:"Comment",value:values.comment)
        case .addUnit:
            guard count < Int(Int16.max) else { throw .refused(reason:"The binary pin part index is limited to 32767") }
            root.properties["PARTCOUNT"] = String(count+2)
        case let .removeUnit(part):
            guard count > 1,(1...count).contains(part) else { throw .invalidArgument("Keep at least one component unit") }
            let removed = Set(sheet.drawingOrder.filter { $0 != rootID && sheet.nodes[$0]?.part == part })
            try remove(removed)
            for id in sheet.drawingOrder where id != rootID {
                var node = sheet.nodes[id]!
                if node.part > part { node.part -= 1; try sheet.nodes.update(id,to:node) }
            }
            let next = currentPart == part ? min(part,count-1) : currentPart > part ? currentPart-1 : currentPart
            root.content = .component(currentPart:next,displayMode:mode,reference:result.name)
            root.properties["PARTCOUNT"] = String(count)
        case let .reorderUnits(order):
            guard order.count == count,Set(order) == Set(1...count) else { throw .invalidArgument("Unit order must contain every unit once") }
            let mapping = Dictionary(uniqueKeysWithValues:order.enumerated().map { ($0.element,$0.offset+1) })
            for id in sheet.drawingOrder where id != rootID {
                var node = sheet.nodes[id]!
                if let part = mapping[node.part] { node.part = part; try sheet.nodes.update(id,to:node) }
            }
            root.content = .component(currentPart:mapping[currentPart] ?? 1,displayMode:mode,reference:result.name)
        case let .parameter(slot,name,value):
            try valid(name,nonempty:true); try valid(value)
            guard name.caseInsensitiveCompare("Comment") != .orderedSame else { throw .invalidArgument("Edit Comment through component properties") }
            let target: SchematicNodeID?
            if let slot { target = try id(slot,record:.parameter) } else { target = nil }
            if let target { guard sheet.nodes[target]?.parent == rootID, sheet.nodes[target]?.properties["NAME"]?.caseInsensitiveCompare("Comment") != .orderedSame else { throw .invalidArgument("Not a user component parameter") } }
            guard !sheet.drawingOrder.contains(where: { $0 != target && sheet.nodes[$0]?.parent == rootID && sheet.nodes[$0]?.record == .parameter && sheet.nodes[$0]?.properties["NAME"]?.caseInsensitiveCompare(name) == .orderedSame }) else { throw .invalidArgument("Duplicate component parameter") }
            let targetID = target ?? append(.parameter,parent:rootID,properties:["NAME":name],text:value)
            var node = sheet.nodes[targetID]!; node.properties["NAME"] = name; node.content = .text(value)
            if target == nil { node.hidden = true }
            try sheet.nodes.update(targetID,to:node)
        case let .removeParameter(slot):
            let target = try id(slot,record:.parameter)
            guard sheet.nodes[target]?.parent == rootID,sheet.nodes[target]?.properties["NAME"]?.caseInsensitiveCompare("Comment") != .orderedSame else { throw .invalidArgument("Not a user component parameter") }
            try remove([target])
        case let .footprint(slot,values):
            try valid(values.name,nonempty:true); try valid(values.library); try valid(values.description)
            let list = try child(.implementationList,parent:rootID) ?? append(.implementationList,parent:rootID)
            let target: SchematicNodeID?
            if let slot { target = try id(slot,record:.implementation) } else { target = nil }
            if let target { guard sheet.nodes[target]?.parent == list,sheet.nodes[target]?.properties["MODELTYPE"]?.uppercased() == "PCBLIB" else { throw .invalidArgument("Not a component footprint link") }
                let p = sheet.nodes[target]!.properties
                // ponytail: edit only unmanaged links with at most one file; managed/multi-file associations stay read-only.
                guard (Int(p["DATAFILECOUNT"] ?? "0") ?? 0) <= 1,!p.keys.contains(where: { ["MODELVAULTGUID","MODELITEMGUID","MODELREVISIONGUID"].contains($0) && !(p[$0] ?? "").isEmpty }) else { throw .refused(reason:"Managed or multiple-file footprint links cannot be edited") }
            }
            let targetID = target ?? append(.implementation,parent:list)
            var node = sheet.nodes[targetID]!
            let associationChanged = target == nil || node.properties["MODELNAME"] != values.name || (node.properties["MODELDATAFILE0"] ?? "") != values.library
            node.properties["DESCRIPTION"] = values.description.isEmpty ? nil : values.description
            node.properties["ISCURRENT"] = values.current ? "T" : "F"
            if associationChanged {
                node.properties.merge(["MODELNAME":values.name,"MODELTYPE":"PCBLIB","DATAFILECOUNT":"1","MODELDATAFILEENTITY0":values.name,"MODELDATAFILEKIND0":"PCBLib"]) { _,new in new }
                node.properties["MODELDATAFILE0"] = values.library.isEmpty ? nil : values.library
                for key in ["USECOMPONENTLIBRARY","DATALINKSLOCKED","DATABASEDATALINKSLOCKED","INTEGRATEDMODEL","DATABASEMODEL"] where node.properties[key] != nil { node.properties[key] = "F" }
            }
            try sheet.nodes.update(targetID,to:node)
            if values.current {
                for id in sheet.drawingOrder where id != targetID && sheet.nodes[id]?.parent == list && sheet.nodes[id]?.properties["MODELTYPE"]?.uppercased() == "PCBLIB" {
                    var other = sheet.nodes[id]!; other.properties["ISCURRENT"] = "F"; try sheet.nodes.update(id,to:other)
                }
            }
            if target == nil { _ = append(.mapDefinerList,parent:targetID); _ = append(.implementationParameters,parent:targetID) }
        case let .removeFootprint(slot):
            let target = try id(slot,record:.implementation)
            guard sheet.nodes[target]?.properties["MODELTYPE"]?.uppercased() == "PCBLIB",sheet.nodes[target]?.parent.flatMap({sheet.nodes[$0]?.parent}) == rootID else { throw .invalidArgument("Not a component footprint link") }
            try remove([target])
        case let .pinMap(slot,mappings):
            let model = try id(slot,record:.implementation)
            guard sheet.nodes[model]?.properties["MODELTYPE"]?.uppercased() == "PCBLIB",sheet.nodes[model]?.parent.flatMap({sheet.nodes[$0]?.parent}) == rootID else { throw .invalidArgument("Not a component footprint link") }
            let pins = Set(sheet.nodes.ids.compactMap { id -> String? in if case let .pin(_,_,_,designator) = sheet.nodes[id]?.content { designator } else { nil } })
            guard Set(mappings.map(\.pin)).count == mappings.count else { throw .invalidArgument("Duplicate pin mapping") }
            for row in mappings {
                try valid(row.pin,nonempty:true)
                guard pins.contains(row.pin),!row.pads.isEmpty,Set(row.pads).count == row.pads.count else { throw .invalidArgument("Map an existing pin to one or more distinct pads") }
                for pad in row.pads { try valid(pad,nonempty:true) }
            }
            let list = try child(.mapDefinerList,parent:model) ?? append(.mapDefinerList,parent:model)
            let old = Set(sheet.drawingOrder.filter { sheet.nodes[$0]?.parent == list })
            guard old.allSatisfy({ sheet.nodes[$0]?.record == .mapDefiner }) else { throw .refused(reason:"Unknown pin mapping records must be preserved") }
            // The known keys (record 47) incl. the %UTF8% twins of DESINTF/DESIMP<i> are rebuilt from the new rows (the twins vanish with the old record);
            // ponytail: any other key or a child still refuses until its preservation semantics are known.
            for id in old {
                let p = sheet.nodes[id]!.properties
                guard let count = Int(p["DESIMPCOUNT"] ?? "0"),(0...10000).contains(count) else { throw .refused(reason:"Unsupported pin mapping count") }
                let keys = Set(["RECORD","OWNERINDEX","INDEXINSHEET","DESINTF","%UTF8%DESINTF","DESIMPCOUNT","ISTRIVIAL"] + (0..<count).flatMap { ["DESIMP\($0)","%UTF8%DESIMP\($0)"] })
                guard Set(p.keys).isSubset(of:keys),!sheet.nodes.ids.contains(where:{sheet.nodes[$0]?.parent == id}) else { throw .refused(reason:"Opaque pin mapping data must be preserved") }
            }
            try remove(old)
            for row in mappings {
                var p = ["DESINTF":row.pin,"DESIMPCOUNT":String(row.pads.count)]
                for (i,pad) in row.pads.enumerated() { p["DESIMP\(i)"] = pad }
                _ = append(.mapDefiner,parent:list,properties:p)
            }
        }
        try sheet.nodes.update(rootID,to:root); result.schematic = sheet
        return result
    }
}
