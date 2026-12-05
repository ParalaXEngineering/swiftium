import Foundation
import SwiftiumModel

/// Sheet decoration in schematic units, independent of the rendering backend.
enum SchematicSheetFrame {
    static func build(node: SchematicNode, width: Int64, height: Int64,
                      fonts: [SchematicFont], field: (String) -> String?,
                      sourceName: String?) -> (geometry: [SceneGeometry], issues: [String]) {
        let unit = 100000.0, w = Double(width) / 100000, h = Double(height) / 100000
        var geometry: [SceneGeometry] = [], issues: [String] = []
        let styles = [(4,4,20.0),(5,4,20),(8,4,30),(8,6,30),(10,7,30),
                      (4,4,20),(6,4,20),(6,4,30),(8,4,30),(16,4,40),
                      (4,4,20),(5,4,20),(6,4,30),(4,4,20),(6,4,30),
                      (6,4,30),(8,4,30),(10,5,30)]
        let names = ["A4","A3","A2","A1","A0","A","B","C","D","E", "Letter","Legal","Tabloid","OrCAD A","OrCAD B","OrCAD C","OrCAD D","OrCAD E"]
        let style = Int(node.properties["SHEETSTYLE"] ?? "0") ?? 0
        let defaults = styles.indices.contains(style) ? styles[style] : styles[0]
        let custom = node.properties["USECUSTOMSHEET"]?.uppercased() == "T"
        func number(_ key: String, _ fallback: Double) -> Double {
            guard let value = node.properties[key] else { return fallback }
            guard let whole = Double(value), whole.isFinite,
                  let fraction = Double(node.properties[key + "_FRAC"] ?? "0"), fraction.isFinite else {
                issues.append("Invalid sheet setting \(key); default used"); return fallback
            }
            return whole + fraction / unit
        }
        let margin = custom ? number("CUSTOMMARGINWIDTH", defaults.2) : defaults.2
        guard w > 0, h > 0, margin >= 0, margin * 2 < min(w,h) else {
            return ([], ["Invalid sheet extent or margin; decorations omitted"])
        }
        let fontID = Int(node.properties["SYSTEMFONT"] ?? "1") ?? 1
        let font = fontID > 0 && fontID <= fonts.count ? fonts[fontID-1] : SchematicFont()
        func line(_ x: Double, _ y: Double, _ a: Double, _ b: Double) {
            geometry.append(.track(start: .init(x:x*unit,y:y*unit), end: .init(x:a*unit,y:b*unit), width:unit/2))
        }
        func rectangle(_ x: Double, _ y: Double, _ a: Double, _ b: Double) {
            line(x,y,a,y); line(a,y,a,b); line(a,b,x,b); line(x,b,x,y)
        }
        func text(_ value: String, _ x: Double, _ y: Double, centered: Bool = false) {
            guard !value.isEmpty else { return }
            geometry.append(.text(.init(anchor:.init(x:x*unit,y:y*unit),height:max(1,font.size)*unit,
                                       strokeWidth:0,rotation:0,mirrored:false,kind:1,font:font.name,
                                       text:value,justification:centered ? 4 : 0,bold:font.bold,italic:font.italic,underline:font.underline)))
        }
        // Sheet parameter, else project value or built-in (`TextResolver.field`), else the sheet record's own key.
        func value(_ key: String) -> String { field(key) ?? node.properties[key.uppercased()] ?? "" }
        if node.properties["BORDERON"]?.uppercased() == "T" {
            rectangle(0,0,w,h)
            if node.properties["REFERENCEZONESON"]?.uppercased() != "T", margin > 0 {
                let nx = custom ? number("CUSTOMXZONES", Double(defaults.0)) : Double(defaults.0)
                let ny = custom ? number("CUSTOMYZONES", Double(defaults.1)) : Double(defaults.1)
                if nx >= 1, nx <= 64, ny >= 1, ny <= 26, nx.rounded() == nx, ny.rounded() == ny {
                    rectangle(margin,margin,w-margin,h-margin)
                    for i in 0..<Int(nx) {
                        let x = w * (Double(i)+0.5) / nx
                        text(String(i+1),x,margin/2,centered:true); text(String(i+1),x,h-margin/2,centered:true)
                        if i > 0 { let x = w*Double(i)/nx; line(x,0,x,margin); line(x,h-margin,x,h) }
                    }
                    for i in 0..<Int(ny) {
                        let y = h * (Double(i)+0.5) / ny
                        let letter = String(UnicodeScalar(65+Int(ny)-i-1)!)
                        text(letter,margin/2,y,centered:true); text(letter,w-margin/2,y,centered:true)
                        if i > 0 { let y = h*Double(i)/ny; line(0,y,margin,y); line(w-margin,y,w,y) }
                    }
                    if node.properties["REFERENCEZONESTYLE"] == "1" {
                        issues.append("ASME reference-zone ordering uses the default layout; unverified")
                    }
                } else { issues.append("Invalid or excessive reference-zone count; zones omitted") }
            }
        }
        guard node.properties["TITLEBLOCKON"]?.uppercased() == "T" else { return (geometry,issues) }
        let blockStyle = Int(node.properties["DOCUMENTBORDERSTYLE"] ?? "0") ?? 0
        let right = w-margin, bottom = margin
        let size = custom ? "Custom" : (names.indices.contains(style) ? names[style] : "A4")
        if blockStyle == 0, w-2*margin >= 350, h-2*margin >= 80 {
            let left = right-350
            rectangle(left,bottom,right,bottom+80)
            for y in [10.0,20,50] { line(left,bottom+y,right,bottom+y) }
            line(left+50,bottom+20,left+50,bottom+50)
            line(left+250,bottom+20,left+250,bottom+50)
            line(left+200,bottom,left+200,bottom+20)
            text("Title",left+5,bottom+70); text(value("Title"),left+5,bottom+55)
            text("Size",left+5,bottom+40); text(size,left+10,bottom+25)
            text("Number",left+55,bottom+40); text(value("DocumentNumber"),left+55,bottom+25)
            text("Revision",left+255,bottom+40); text(value("Revision"),left+255,bottom+25)
            text("Date: " + value("Date"),left+5,bottom+10)
            text("Sheet \(value("SheetNumber")) of \(value("SheetTotal"))",left+205,bottom+10)
            text("File: " + (sourceName ?? value("FileName")),left+5,bottom)
            text("Drawn By: " + (value("DrawnBy").isEmpty ? value("Author") : value("DrawnBy")),left+205,bottom)
        } else if blockStyle == 1, w-2*margin >= 625, h-2*margin >= 175 {
            let left = right-625, main = right-425
            rectangle(left,bottom,right,bottom+175); line(main,bottom,main,bottom+175)
            for y in [25.0,63,125] { line(main,bottom+y,right,bottom+y) }
            for x in [38.0,149,389] { line(main+x,bottom+25,main+x,bottom+63) }
            for x in [100.0,250] { line(main+x,bottom,main+x,bottom+25) }
            text(value("CompanyName"),main+5,bottom+150); text(value("Title"),main+5,bottom+100)
            text("Size",main+5,bottom+53); text(size,main+5,bottom+40)
            text("FCSM No.",main+43,bottom+53); text(value("FCSM"),main+43,bottom+40)
            text("DWG No.",main+154,bottom+53); text(value("DocumentNumber"),main+154,bottom+40)
            text("Rev",main+394,bottom+53); text(value("Revision"),main+394,bottom+40)
            text("Scale " + value("Scale"),main+5,bottom+15)
            text("Sheet \(value("SheetNumber")) of \(value("SheetTotal"))",main+255,bottom+15)
        } else { issues.append("Unsupported title-block style or sheet too small; title block omitted") }
        // shortcut: frame dimensions are checked against a secondary oracle; require Altium PDF before claiming exact typography.
        issues.append("Built-in title-block layout uses substitute font metrics; PDF fidelity unverified")
        return (geometry,issues)
    }
}
