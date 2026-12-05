import Foundation

/// Small generated libraries: no corpus data, fonts, pixels or third-party templates.
public enum LibraryFixture {
    private static func le(_ value: Int,_ size: Int = 4) -> [UInt8] { (0..<size).map { UInt8(truncatingIfNeeded:value >> ($0*8)) } }
    private static func prop(_ text: String) -> [UInt8] { let bytes = Array(text.utf8)+[0]; return le(bytes.count)+bytes }
    private static func name(_ text: String) -> [UInt8] { let bytes = Array(text.utf8); return le(bytes.count+1)+[UInt8(bytes.count)]+bytes }
    private static func storedZlib(_ bytes: [UInt8]) -> [UInt8] {
        var a = 1, b = 0
        for byte in bytes { a = (a+Int(byte))%65521; b = (b+a)%65521 }
        let adler = b*65536+a
        return [0x78,0x01,0x01]+le(bytes.count,2)+le(bytes.count ^ 65535,2)+bytes+[UInt8(truncatingIfNeeded:adler>>24),UInt8(truncatingIfNeeded:adler>>16),UInt8(truncatingIfNeeded:adler>>8),UInt8(truncatingIfNeeded:adler)]
    }
    private static func side(_ kind: String,_ entries: [(Int,[UInt8])]) -> [UInt8] {
        var result = prop("|HEADER=\(kind)|WEIGHT=\(entries.count)|UNKNOWN_HEADER=keep")
        for (index,payload) in entries {
            let compressed = storedZlib(payload), key = Array(String(index).utf8)
            let entry = [UInt8(0xD0),UInt8(key.count)]+key+le(compressed.count)+compressed
            result += le(entry.count | 0x01000000)+entry
        }
        return result
    }
    private static func unicode(_ value: String) -> [UInt8] { let bytes = value.utf16.flatMap { le(Int($0),2) }; return le(bytes.count)+bytes }
    /// `header`: extra FileHeader properties (`|SNAPGRIDSIZE=5`); `unknown`: the symbol keeps its unknown record 999.
    public static func schematic(header: String = "", unknown: Bool = true) -> Data {
        func pin(_ x: Int,_ part: Int,_ name: String,_ number: String) -> [UInt8] {
            let payload = le(2)+[0xA5]+le(part,2)+[0,0,0,0,0,0,1,4,0x18]+le(10,2)+le(x,2)+le(2,2)+le(0)+[UInt8(name.utf8.count)]+Array(name.utf8)+[UInt8(number.utf8.count)]+Array(number.utf8)+[0,0,0]
            return le(payload.count | 0x01000000)+payload
        }
        let bytes = prop("|RECORD=1|LIBREFERENCE=Symbol|PARTCOUNT=3|DISPLAYMODECOUNT=2|CURRENTPARTID=2|DISPLAYMODE=1|OWNERPARTID=-1|ROOT_UNKNOWN=keep")
            + pin(-5,1,"A","1")+pin(5,2,"B","2")
            + prop("|RECORD=13|OWNERINDEX=0|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=10|CORNER.Y=0|UNKNOWN_LINE=keep")
            + prop("|RECORD=41|OWNERINDEX=1|OWNERPARTID=1|NAME=PinParameter|TEXT=retained")
            + (unknown ? prop("|RECORD=999|OWNERINDEX=0|MYSTERY=retained") : [])
        return Data(TestCFB([
            ("FileHeader",prop("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=Symbol|PARTCOUNT0=3|WEIGHT=7|FONTIDCOUNT=1|SIZE1=12|FONTNAME1=Arial|HEADER_UNKNOWN=keep"+header)),
            ("Symbol/Data",bytes), ("Symbol/PinFrac",side("PinFrac",[(0,le(125)+le(-250)+le(300))])),
            ("Symbol/PinWideText",side("PinWideText",[(0,unicode("|NAME=α|DESIG=1|EXTRA=keep"))])),
            ("Symbol/PinTextData",side("PinTextData",[(1,[1,0,0,0,0,0])])),
            ("Symbol/PinPackageLength",side("PinPackageLength",[(1,unicode("|PACKAGE_LENGTH=0|EXTRA=keep"))])),
            ("FutureRoot",[9,8,7,6])
        ]).bytes)
    }
    /// Alternate with a parameter-based comment and its second footprint selected.
    public static func schematicAlternate() -> Data {
        let records = ["|RECORD=1|LIBREFERENCE=Alternate|PARTCOUNT=2|DISPLAYMODECOUNT=1|CURRENTPARTID=1",
            "|RECORD=14|OWNERINDEX=0|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100",
            "|RECORD=41|OWNERINDEX=0|OWNERPARTID=-1|NAME=Comment|TEXT==Capacitance",
            "|RECORD=41|OWNERINDEX=0|OWNERPARTID=-1|NAME=Capacitance|TEXT=120uF",
            "|RECORD=44|OWNERINDEX=0|OWNERPARTID=-1",
            "|RECORD=45|OWNERINDEX=4|MODELTYPE=PCBLIB|MODELNAME=A|ISCURRENT=F",
            "|RECORD=45|OWNERINDEX=4|MODELTYPE=PCBLIB|MODELNAME=B|ISCURRENT=T"]
        return Data(TestCFB([
            ("FileHeader", prop("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=Alternate|PARTCOUNT0=2")),
            ("Alternate/Data", records.flatMap { prop($0) })
        ]).bytes)
    }
    /// `currentLayer`: the library's view configuration `CFG2D.CURRENTLAYER` token; `snapGrid`: its `SNAPGRIDSIZE`.
    /// `stackPads`: two Multi-Layer pads with one shared per-layer block (sub-block 6, 651 bytes): rounded rectangle 25 %, 60 mil,
    /// 30 mil slot hole, a manual 4 mil solder mask.
    /// `via`: a through via in Altium's current 321-byte layout: 50 mil land, 28 mil hole at (100, -50) mil, rule
    /// mask, template GUIDs and cache bytes set (opaque bytes a save must keep), listed in PrimitiveGuids. `viaStack`: that via as
    /// 330 bytes, with one stack-table entry at its land (5.4, the tail moved by 9) and Mid-Layer 1's land at 40 mil.
    /// `textLength`: the text record's length: 226 a Winter 09 text, with no V7 layer field; under 226, older ones.
    /// `body`: a 40 mil square 3D body on Mechanical 1 using the library's embedded STEP model `{F13}` (`Library/Models`).
    /// `fractionalRegions`: two plain regions with holes, differing below property display precision.
    /// `maskedTrack`: the track owns a manual 4 mil solder mask entry in ExtendedPrimitiveInformation (before the text's).
    public static func pcb(opaqueDependency: Bool = false, currentLayer: String? = nil, stackPads: Bool = false, via: Bool = false, viaStack: Bool = false, body: Bool = false, textLength: Int = 230, snapGrid: String? = nil, fractionalRegions: Bool = false, maskedTrack: Bool = false) -> Data {
        let via = via || viaStack
        func header() -> [UInt8] { [1]+le(12,2)+le(65535,2)+le(65535,2)+le(65535,2)+le(-1) }
        func stackPad(_ designator: String,x: Int) -> [UInt8] {
            var main = [UInt8](repeating:0,count:120)
            main.replaceSubrange(0..<13,with:[74]+le(12,2)+le(65535,2)+le(65535,2)+le(65535,2)+le(-1))
            for (at,v) in [(13,x),(17,0),(21,600_000),(25,600_000),(29,600_000),(33,600_000),(37,600_000),(41,600_000),(45,300_000),(90,40_000)] { main.replaceSubrange(at..<at+4,with:le(v)) }
            main[49] = 1; main[50] = 1; main[51] = 1; main[60] = 1; main[101] = 1; main[102] = 2
            main.replaceSubrange(114..<118,with:le(0x0103_000F))
            var six = [UInt8](repeating:0,count:651)
            for i in 0..<29 { six.replaceSubrange(4*i..<4*i+4,with:le(600_000)); six.replaceSubrange(116+4*i..<120+4*i,with:le(600_000)); six[232+i] = 1 }
            six[262] = 2; six.replaceSubrange(263..<267,with:le(600_000)); six.replaceSubrange(267..<275,with:le(Int(Double(90).bitPattern),8))
            six[531] = 1; for i in 0..<32 { six[532+i] = 9; six[564+i] = 25 }
            six.replaceSubrange(628..<636,with:le(1)+le(15)); six.replaceSubrange(636..<650,with:le(0x0180_0004)+[9]+le(600_000)+le(600_000)+[25])
            return [2]+name(designator)+le(1)+[0]+le(5)+[4,124,38,124,48]+le(1)+[0]+le(main.count)+main+le(six.count)+six
        }
        let pads = stackPads ? stackPad("1",x:0)+stackPad("2",x:1_000_000) : []
        var v = [UInt8](repeating:0,count:321)
        v.replaceSubrange(0..<13,with:[74]+le(12,2)+le(65535,2)+le(65535,2)+le(65535,2)+le(-1))
        for (at,value) in [(13,1_000_000),(17,-500_000),(21,500_000),(25,280_000),(32,100_000),(38,100_000),(42,200_000),(46,200_000),(54,40_000),(203,0x0103_000F),(242,40_000),(254,42),(291,0x7FFF_FFFF),(295,0x7FFF_FFFF),(304,30),(308,9)] { v.replaceSubrange(at..<at+4,with:le(value)) }
        for i in 0..<32 { v.replaceSubrange(75+4*i..<79+4*i,with:le(500_000)) }
        v[29] = 1; v[30] = 32; v[36] = 4; v[66] = 1; v[320] = 1; for i in 61...64 { v[i] = 1 }; for i in 259..<291 { v[i] = 0xAB }
        if viaStack { v.replaceSubrange(246..<254,with:le(1)+le(9)); v.insert(contentsOf:le(0x0180_0004)+le(500_000)+[0],at:254); v.replaceSubrange(79..<83,with:le(400_000)) }
        let viaRecord = via ? [UInt8(3)]+le(v.count)+v : []
        let viaGuid = via ? le(3)+le(stackPads ? 4 : 2)+[UInt8](repeating:0xDD,count:16) : []
        let track = [UInt8(4)]+le(33)+header()+[10,20,30,40,50].flatMap { le($0) }
        let regions: [UInt8] = fractionalRegions ? [0.25, 0.5].flatMap { offset -> [UInt8] in
            func contour(_ size: Double, origin: Double = 0) -> [UInt8] {
                let start = origin + offset, end = origin + size
                return le(4) + [(start, start), (end, start), (end, end), (start, end)].flatMap {
                    le(Int($0.0.bitPattern), 8) + le(Int($0.1.bitPattern), 8)
                }
            }
            let payload = header() + [0] + le(1, 2) + le(0, 2) + prop("V7_LAYER=TOP|KIND=0|ISSHAPEBASED=FALSE") + contour(1_000_000) + contour(100_000, origin: 200_000)
            return [11] + le(payload.count) + payload
        } : []
        let bodyProps = Array("|V7_LAYER=MECHANICAL1|STANDOFFHEIGHT=0mil|OVERALLHEIGHT=40mil|BODYPROJECTION=0|MODEL.MODELTYPE=1|MODELID={F13}|MODEL.2D.X=0mil|MODEL.2D.Y=0mil|MODEL.3D.DZ=0mil|BODYCOLOR3D=8421504|BODYOPACITY3D=1.000".utf8)+[0]
        let square = [(0,0),(400_000,0),(400_000,400_000),(0,400_000)].flatMap { le(Int(Double($0.0).bitPattern),8)+le(Int(Double($0.1).bitPattern),8) }
        let bodyData = header()+[0]+le(0,2)+le(0,2)+le(bodyProps.count)+bodyProps+le(4)+square
        let bodyRecord = body ? [UInt8(12)]+le(bodyData.count)+bodyData : []
        let step = Array("ISO-10303-21;\nHEADER;\nENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;\n".utf8)
        var text = [UInt8](repeating:0,count:textLength)
        text.replaceSubrange(0..<13,with:header()); text.replaceSubrange(21..<25,with:le(1000)); text.replaceSubrange(36..<40,with:le(100)); text.replaceSubrange(115..<119,with:le(7))
        if textLength >= 230 { text.replaceSubrange(226..<230,with:le(0x01000001)) }
        let textRecord = [UInt8(5)]+le(text.count)+text+le(2)+[1,65]
        let guid = le(85)+le(0)+[UInt8](repeating:0xAA,count:16)+le(4)+le(0)+[UInt8](repeating:0xBB,count:16)+le(5)+le(1)+[UInt8](repeating:0xCC,count:16)
        var streams: [(String,[UInt8])] = [
            ("FileHeader",le(27)+[27]+Array("PCB 6.0 Binary Library File".utf8)),
            ("Library/Header",le(1)),("Library/Data",prop("|KIND=Protel_Advanced_PCB_Library|LAYER1NAME=Top|LAYER1ID=1|LAYER1NEXT=32|LAYER32NAME=Bottom|LAYER32PREV=1|LAYER32NEXT=0|UNKNOWN_LIBRARY=keep"+(currentLayer.map { "|CFG2D.CURRENTLAYER=\($0)" } ?? "")+(snapGrid.map { "|SNAPGRIDSIZE=\($0)" } ?? ""))+le(1)+name("Footprint")),
            ("Library/ComponentParamsTOC/Header",le(1)),("Library/ComponentParamsTOC/Data",prop("Name=Footprint|Pad Count=0|Height=0|Description=fixture|Vendor=keep\r\n")),
            ("Footprint/Header",le(2+(stackPads ? 2 : 0)+(via ? 1 : 0)+(body ? 1 : 0)+(fractionalRegions ? 2 : 0))),("Footprint/Data",name("Footprint")+track+textRecord+pads+viaRecord+bodyRecord+regions),
            ("Footprint/Parameters",prop("|PATTERN=Footprint|DESCRIPTION=fixture|HEIGHT=0mil|UNKNOWN_PARAMETER=keep")),
            ("Footprint/WideStrings",prop("|ENCODEDTEXT7=65|EXTRA=keep")),
            ("Footprint/PrimitiveGuids/Header",le(via ? 4 : 3)),("Footprint/PrimitiveGuids/Data",guid+viaGuid),
            ("Footprint/ExtendedPrimitiveInformation/Header",le(maskedTrack ? 2 : 1)),("Footprint/ExtendedPrimitiveInformation/Data",(maskedTrack ? prop("|PRIMITIVEINDEX=0|PRIMITIVEOBJECTID=Track|TYPE=Mask|SOLDERMASKEXPANSIONMODE=Manual|SOLDERMASKEXPANSION_MANUAL=4mil") : [])+prop("|PRIMITIVEINDEX=1|PRIMITIVEOBJECTID=Text|TYPE=Mask|OPAQUE=keep")),
            ("Footprint/UniqueIDPrimitiveInformation/Header",le(1)),("Footprint/UniqueIDPrimitiveInformation/Data",prop("|PRIMITIVEINDEX=1|PRIMITIVEOBJECTID=Text|UNIQUEID=ABCDEFGH|EXTRA=keep")),
            ("FutureRoot",[9,8,7,6])
        ]
        if opaqueDependency { streams.append(("Footprint/UnrecognisedGeometry",[1,2,3])) }
        if body { streams += [("Library/Models/Header",le(1)),("Library/Models/Data",prop("|ID={F13}|CHECKSUM=0|EMBED=TRUE|NAME=box.step")),("Library/Models/0",storedZlib(step))] }
        return Data(TestCFB(streams).bytes)
    }
}
