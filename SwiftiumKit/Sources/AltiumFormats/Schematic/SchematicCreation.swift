import Foundation
import AltiumContainer
import SwiftiumModel


extension SchematicDocument {
    /// A generated binary SchDoc, with no private seed or artwork.
    public static func newSheet(size: SchematicSheetSize = .a4) throws -> SchematicDocument {
        let header = "Protel for Windows - Schematic Capture Binary File Version 5.0"
        var fields: [(String,String)] = [("RECORD","31"),("FontIdCount","1"),("Size1","10"),("FontName1","Times New Roman"),
            ("UseMBCS","T"),("IsBOC","T"),("HotSpotGridOn","T"),("HotSpotGridSize","4"),("SheetStyle",String(size.style)),("SystemFont","1"),("BorderOn","T"),("TitleBlockOn","T"),("SheetNumberSpaceSize","12"),("AreaColor","16317695"),
            ("SnapGridOn","T"),("SnapGridSize","10"),("VisibleGridOn","T"),("VisibleGridSize","10"),
            ("CustomX","1500"),("CustomY","950"),("CustomXZones","6"),("CustomYZones","4"),("CustomMarginWidth","20"),("Display_Unit","0")]
        if size.style == 0 { fields.removeAll { $0.0 == "SheetStyle" } }
        return try SchematicDocument(data: CompoundFile.creating(streams: [
            "FileHeader": libraryCreationProperties([("HEADER",header),("Weight","1"),("MinorVersion","2"),("UniqueID",SchematicNode.newUniqueID(avoiding: []))]) + libraryCreationProperties(fields),
            "Storage": libraryCreationProperties([("HEADER","Icon storage")]),
            "Additional": libraryCreationProperties([("HEADER",header)])]))
    }
}


extension SchematicDocument {
    public var templateSchematic: Schematic {
        var sheet = schematic
        for id in sheet.drawingOrder {
            guard let source = original.nodes.source(of: id) else { continue }
            sheet.copiedRecords[id] = Data(streams[Int(source.stream)].data[source.range])
        }
        return sheet
    }
}

extension SchematicDocument {
    public static func templateAnchorBlock(filename: String) throws -> Data {
        try libraryEditedBlock(libraryCreationProperties([("RECORD","39"),("IsNotAccesible","T"),("OwnerPartId","-1"),("FileName","")]), ["FILENAME":filename])
    }
}
