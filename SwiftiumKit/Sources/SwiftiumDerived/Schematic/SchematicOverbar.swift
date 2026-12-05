import CoreText
import Foundation

enum SchematicOverbar {
    static func decode(_ source: String) -> (text: String, ranges: [Range<Int>]) {
        let characters = Array(source)
        var text = "", ranges: [Range<Int>] = [], index = 0, length = 0
        while index < characters.count {
            let character = characters[index], start = length
            text.append(character)
            length += String(character).utf16.count
            if character != "\\", index+1 < characters.count, characters[index+1] == "\\",
               index+2 == characters.count || characters[index+2] != "\\" {
                let end = length
                if ranges.last?.upperBound == start { ranges[ranges.count-1] = ranges.last!.lowerBound..<end }
                else { ranges.append(start..<end) }
                index += 1
            }
            index += 1
        }
        return (text, ranges)
    }

    static func geometry(_ text: SceneText, ranges: [Range<Int>]) -> [SceneGeometry] {
        guard !ranges.isEmpty else { return [] }
        let line = text.coreTextLine(pixelHeight:text.height), font = text.coreTextFont(pixelHeight:text.height)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line,&ascent,&descent,nil)
        let justification = max(0,min(8,text.justification ?? 0)), row = justification/3
        let x = -width*Double(justification%3)/2
        // shortcut: OpenRex pin bar clearance/width scale with cell height; validate other text sizes against PDFs.
        let y = (row == 0 ? descent : row == 1 ? (descent-ascent)/2 : -ascent)+CTFontGetCapHeight(font)+text.height/14
        let angle = text.rotation * .pi/180
        func point(_ offset: Double) -> ScenePoint {
            let localX = (x+offset)*(text.mirrored ? -1:1)
            return .init(x:text.anchor.x+localX*cos(angle)-y*sin(angle),y:text.anchor.y+localX*sin(angle)+y*cos(angle))
        }
        return ranges.map {
            .track(start:point(CTLineGetOffsetForStringIndex(line,$0.lowerBound,nil)),
                   end:point(CTLineGetOffsetForStringIndex(line,$0.upperBound,nil)),width:text.height/14)
        }
    }
}
