import AltiumFormats
import Foundation
import SwiftiumModel

/// Generated inputs for the OutJob session and subprocess checks. No native files are distributed.
public enum OutputJobFixture {
    public static func create(at folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try SchematicDocument.newSheet().originalData.write(to: folder.appending(path: "A.SchDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.PcbDoc\n[Document3]\nDocumentPath=J.OutJob\n[ProjectVariant1]\nDescription=Lite\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
        try board().write(to: folder.appending(path: "B.PcbDoc"))
        try Data(text().utf8).write(to: folder.appending(path: "J.OutJob"))
    }

    public static func text(base: String = "=ProjectName + '-outputs'", source: String? = nil) -> String {
        var text = "[OutputJobFile]\nVersion=1.0\n[OutputGroup1]\nName=Job\nVariantName=[No Variations]\nOutputMedium1=Files\nOutputMedium1_Type=GeneratedFiles\n"
        for (offset, type) in ["Gerber X2", "Gerber", "NC Drill", "BOM_PartType", "Schematic Print", "WireListNetlist", "Pick Place", "ODB"].enumerated() {
            let n = offset + 1
            let pcb = [1, 2, 3, 7, 8].contains(n)
            let path = source ?? (pcb ? "[PCB Document 1]" : "[Project Physical Documents]")
            let record = pcb ? (n == 7 ? "Record=PickPlaceView|Units=Metric|Separator=.|GenerateCSVFormat=True|GenerateTextFormat=False" : "Record=GerberView|GerberUnit=Imperial|NumberOfDecimals=4|Units=Imperial") : "Record=SchPrintView"
            text += "OutputType\(n)=\(type)\nOutputName\(n)=Name\(n)\nOutputCategory\(n)=\(pcb ? "Fabrication" : "Report")\nOutputDocumentPath\(n)=\(path)\nOutputVariantName\(n)=\nOutputEnabled\(n)=1\nOutputEnabled\(n)_OutputMedium1=\(n)\nConfiguration\(n)_Name1=OutputConfigurationParameter1\nConfiguration\(n)_Item1=\(record)\n"
        }
        return text + "[PublishSettings]\n[GeneratedFilesSettings]\nOutputBasePath1=\(base)\nOutputPathMedia1=[Media Name]\nOutputPathOutputer1=[Output Type]\n"
    }

    public static func board() -> Data {
        func le(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
        func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
        var header: [UInt8] = [74, 0, 0] + Array(repeating: 255, count: 10)
        header += le(500_000) + le(500_000) + le(500_000) + le(250_000) + [1, 32]
        header += Array(repeating: 0, count: 75 - header.count)
        return Data(TestCFB([
            ("Board6/Data", props("|LAYER1NAME=Top|LAYER1NEXT=32|LAYER32NAME=Bottom|LAYER32NEXT=0|LAYER74NAME=Multi-Layer|VX0=0mil|VY0=0mil|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil")),
            ("Components6/Data", props("|LAYER=TOP|SOURCEDESIGNATOR=R1|PATTERN=R0603|X=50mil|Y=50mil|ROTATION=0")),
            ("Vias6/Data", [3] + le(header.count) + header)
        ]).bytes)
    }
}
