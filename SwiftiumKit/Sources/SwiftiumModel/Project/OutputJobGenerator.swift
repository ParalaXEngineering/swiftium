import Foundation

/// Shared native generator catalogue for authoring, planning and host menus.
public enum OutputJobGenerator: String, CaseIterable, Codable, Sendable {
    case gerberX2 = "Gerber X2", gerber = "Gerber", drill = "NC Drill", bom = "BOM_PartType"
    case schematicPDF = "Schematic Print", wirelist = "WireListNetlist", pickPlace = "Pick Place"
    /// Altium's Assembly Drawings and Drill Drawing prints (PcbPrintView), written as Swiftium's assembly and fabrication drawing PDFs.
    case assembly = "Assembly", drillDrawing = "Drill"
    /// Altium's ExportSTEP (ExportSTEPView): the whole-board STEP file.
    case exportSTEP = "ExportSTEP"
    public enum Kind: String, Codable, Sendable { case gerber, drill, bom, schematicPDF, wirelist, pickPlace, assemblyDrawing, fabricationDrawing, step }
    public var kind: Kind {
        switch self {
        case .gerberX2, .gerber: .gerber; case .drill: .drill; case .bom: .bom; case .schematicPDF: .schematicPDF; case .wirelist: .wirelist; case .pickPlace: .pickPlace
        case .assembly: .assemblyDrawing; case .drillDrawing: .fabricationDrawing; case .exportSTEP: .step
        }
    }
    public var category: String {
        switch kind {
        case .gerber, .drill, .fabricationDrawing: "Fabrication"; case .bom: "Report"; case .schematicPDF: "Documentation"; case .wirelist: "Netlist"
        case .pickPlace, .assemblyDrawing: "Assembly"; case .step: "Export"
        }
    }
    public var displayName: String {
        switch self { case .bom: "Bill of Materials"; case .assembly: "Assembly Drawings"; case .drillDrawing: "Fabrication Drawing"; case .exportSTEP: "Export STEP"; default: rawValue }
    }
    public var usesPCB: Bool { [.gerber, .drill, .pickPlace, .assemblyDrawing, .fabricationDrawing, .step].contains(kind) }
    /// The BOM takes the whole project only; the wire list also takes one member sheet or one PcbDoc.
    public var usesWholeProject: Bool { kind == .bom }
    /// A template's sources: `[PCB Document 1]` is Altium's template placeholder (project creation binds it to the board,
    /// `bindingTemplateSources`); a Bill of Materials is on `[Project]`, Altium's "Project".
    public var defaultSource: String { usesPCB ? "[PCB Document 1]" : self == .bom ? "[Project]" : "[Project Physical Documents]" }
    public var recordName: String? {
        switch self { case .gerberX2: "GerberX2View"; case .gerber: "GerberView"; case .drill: "DrillView"; case .schematicPDF: "SchPrintView"; case .pickPlace: "PickPlaceView"; case .exportSTEP: "ExportSTEPView"
        case .bom, .wirelist, .assembly, .drillDrawing: nil }
    }
    /// Configuration items of an added drawing output, copied from the corpus (limesdr ExportAssemblyDrawings TOP + BOT, ExportDrills
    /// first printout) with only the printout Index / PrintOutIndex adapted. Without them Altium generated nothing (40 section 11).
    public var printTemplate: [String]? {
        let view = "DesignatorDisplayMode=Physical|PrintArea=DesignExtent|PrintAreaLowerLeftCornerY=0|PrintAreaLowerLeftCornerX=0|PrintAreaUpperRightCornerY=0|PrintAreaUpperRightCornerX=0|Record=PcbPrintView"
        func out(_ index: Int, top: Bool, bottom: Bool, multi: Bool = true, mirror: Bool, name: String, holes: Bool) -> String {
            "IncludeBottomLayerComponents=\(bottom ? "True" : "False")|IncludeMultiLayerComponents=\(multi ? "True" : "False")|IncludeTopLayerComponents=\(top ? "True" : "False")|IncludeViewports=True|Index=\(index)|Mirror=\(mirror ? "True" : "False")|Name=\(name)|PadNumberFontSize=14|Record=PcbPrintOut|ShowHoles=\(holes ? "True" : "False")|ShowPadNets=False|ShowPadNumbers=False|SubstituteFonts=False"
        }
        func layer(_ index: Int, _ name: String, size: Int, _ d1: String, _ d2: String) -> String {
            "CArc=Full|CFill=Full|Comment=Full|Coordinate=Full|CPad=Full|CRegion=Full|CText=Full|CTrack=Full|CVia=Full|DDSymbolKind=0|DDSymbolSize=\(size)|DDSymbolSortKind=0|Designator=Full|Dimension=Full|DLayer1=\(d1)|DLayer2=\(d2)|FArc=Full|FFill=Full|FPad=Full|FRegion=Full|FText=Full|FTrack=Full|FVia=Full|Layer=\(name)|Polygon=Full|PrintOutIndex=\(index)|Record=PcbPrintLayer"
        }
        switch self {
        case .assembly:
            return [view, out(0, top: true, bottom: false, mirror: false, name: "TopAssembly Drawing", holes: true), layer(0, "Mechanical15", size: 500000, "TopLayer", "BottomLayer"),
                    out(1, top: false, bottom: true, multi: false, mirror: true, name: "BottomAssembly Drawing", holes: true), layer(1, "Mechanical14", size: 200000, "TopLayer", "BottomLayer")]
        case .drillDrawing:
            return [view, out(0, top: true, bottom: true, mirror: false, name: "Drill Drawing For (Bottom,Top)", holes: false), layer(0, "DrillDrawing", size: 500000, "BottomLayer", "TopLayer")]
                + ["Mechanical1", "Mechanical13", "Mechanical14", "Mechanical15"].map { layer(0, $0, size: 500000, "TopLayer", "BottomLayer") }
        default: return nil
        }
    }
    public var notice: String? { self == .gerber ? "Written as Gerber X2 (Swiftium does not write RS-274X)" : nil }
    /// Native print-type outputs: corpus jobs attach them only to Publish (or Printer) media, and Altium disables one linked
    /// to a GeneratedFiles medium on save (B63).
    public static let printOutputTypes: Set<String> = ["Schematic Print", "PCB Print", "PCB 3D Print", "Assembly", "Final", "Drill"]
    /// The medium type Swiftium links an output type to.
    public static func mediumType(for outputType: String) -> String { printOutputTypes.contains(outputType) ? "Publish" : "GeneratedFiles" }
}

public struct OutputJobGroupSettings: Sendable {
    public var name, description: String
    public var variant: String?
    public var targetMedium: Int?
    public init(name: String, description: String = "", variant: String? = nil, targetMedium: Int? = nil) {
        self.name = name; self.description = description; self.variant = variant; self.targetMedium = targetMedium
    }
}
