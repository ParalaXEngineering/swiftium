import Foundation
import AltiumContainer
import SwiftiumModel

extension EditableLibraryArchive {
    /// Generated format profiles; no Altium document or artwork is embedded.
    public static func newLibrary(kind: EditableLibrary.Kind) async throws -> EditableLibraryArchive {
        var streams: [String: Data]
        switch kind {
        case .schematic:
            let name = "COMPONENT_1"
            let header: [(String,String)] = [("HEADER","Protel for Windows - Schematic Library Editor Binary File Version 5.0"),
                ("Weight","5"),("MinorVersion","3"),("UniqueID",SchematicNode.newUniqueID(avoiding:[])),
                ("FontIdCount","1"),("Size1","10"),("FontName1","Times New Roman"),("UseMBCS","T"),("IsBOC","T"),
                ("SheetStyle","9"),("BorderOn","T"),("SheetNumberSpaceSize","12"),("AreaColor","16317695"),
                ("SnapGridOn","T"),("SnapGridSize","10"),("VisibleGridOn","T"),("VisibleGridSize","10"),
                ("CustomX","18000"),("CustomY","18000"),("UseCustomSheet","T"),("ReferenceZonesOn","T"),
                ("Display_Unit","0"),("CompCount","1"),("LibRef0",name),("PartCount0","2")]
            let root: [(String,String)] = [("RECORD","1"),("LibReference",name),("PartCount","2"),("DisplayModeCount","1"),
                ("IndexInSheet","-1"),("OwnerPartId","-1"),("CurrentPartId","1"),("LibraryPath","*"),
                ("SourceLibraryName","*"),("SheetPartFileName","*"),("TargetFileName","*"),
                ("UniqueID",SchematicNode.newUniqueID(avoiding:[])),("AreaColor","11599871"),("Color","128"),("PartIDLocked","T")]
            func parameter(_ kind: String, _ name: String, _ y: String) throws -> Data {
                var pairs = [("RECORD",kind),("IndexInSheet","-1"),("OwnerPartId","-1"),("Location.X","-10"),
                    ("Location.Y",y),("Color","8388608"),("FontID","1"),("Text","*"),("Name",name)]
                if kind == "34" { pairs.append(("ReadOnlyState","1")) }
                pairs.append(("UniqueID",SchematicNode.newUniqueID(avoiding:[])))
                return try libraryCreationProperties(pairs)
            }
            streams = ["FileHeader":try libraryCreationProperties(header),
                name+"/Data":try libraryCreationProperties(root) + parameter("34","Designator","10")
                    + parameter("41","Comment","-20") + libraryCreationProperties([("RECORD","44")])]
        case .pcb:
            let uid = SchematicNode.newUniqueID(avoiding: [])
            let header = libraryLE(UInt32(27)) + Data([27]) + Data("PCB 6.0 Binary Library File".utf8)
                + libraryLE(Double(5.01).bitPattern) + libraryLE(UInt32(8)) + Data([8]) + Data(uid.utf8)
            streams = ["FileHeader": header, "Library/Header": libraryLE(UInt32(1)),
                "Library/Data": try libraryCreationPcbSettings() + libraryLE(UInt32(0)),
                "SectionKeys": libraryLE(UInt32(0))]
            streams["FileVersionInfo/Header"] = libraryLE(UInt32(1))
            var versions = [("COUNT","5")]
            let changes = [("Winter 09","Variable via diameters"),("Winter 09","Pad hole offsets"),
                ("Winter 09","Model textures"),("Summer 09","32 mechanical layers"),("Release 10","Custom grids and guides")]
            for (i,change) in changes.enumerated() {
                versions += [("VER\(i)",change.0.utf16.map(String.init).joined(separator:",")),("FWDMSG\(i)",""),
                    ("BKMSG\(i)",change.1.utf16.map(String.init).joined(separator:","))]
            }
            streams["FileVersionInfo/Data"] = try libraryCreationProperties(versions)
            streams["Library/ComponentParamsTOC/Header"] = libraryLE(UInt32(1))
            streams["Library/ComponentParamsTOC/Data"] = try libraryBlock(Data([0]))
            streams["Library/EmbeddedFonts"] = libraryLE(UInt32(0))
            streams["Library/PadViaLibrary/Header"] = libraryLE(UInt32(0))
            streams["Library/PadViaLibrary/Data"] = try libraryCreationProperties([
                ("PADVIALIBRARY.LIBRARYID","{\(UUID().uuidString)}"),("PADVIALIBRARY.LIBRARYNAME","<Local>"),("PADVIALIBRARY.DISPLAYUNITS","0")])
            streams["Library/LayerKindMapping/Header"] = libraryLE(UInt32(1))
            streams["Library/LayerKindMapping/Data"] = libraryLE(UInt32(8)) + Data("1.0\0".utf16.flatMap { [UInt8($0 & 255),UInt8($0 >> 8)] }) + libraryLE(UInt32(0)) + libraryLE(UInt32(0))
            for name in ["Models", "ModelsNoEmbed", "Textures"] {
                streams["Library/\(name)/Header"] = libraryLE(UInt32(0))
                streams["Library/\(name)/Data"] = Data()
            }
        }
        let archive = try await Self(data: CompoundFile.creating(streams: streams), kind: kind)
        if kind == .schematic { return archive }
        let model = try LibraryEdit.add(archive.newItem(named: "PCBComponent_1", in: archive.original)).apply(to: archive.original)
        return try await Self(data: archive.preservingData(model), kind: kind)
    }
}

func libraryCreationProperties(_ pairs: [(String,String)]) throws -> Data {
    guard pairs.allSatisfy({ !$0.0.contains(where: { "|=\0".contains($0) }) && !$0.1.contains(where: { "|\0".contains($0) }) }),
          let bytes = (pairs.map { "|\($0.0)=\($0.1)" }.joined()+"\0").data(using:.windowsCP1252) else {
        throw LibraryError.unsupported("Generated properties require delimiter-free Windows-1252 values")
    }
    return try libraryBlock(bytes)
}
