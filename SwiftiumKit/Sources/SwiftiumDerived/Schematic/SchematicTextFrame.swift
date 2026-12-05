import CoreText
import Foundation
import SwiftiumModel

enum SchematicTextFrame {
    /// `text` is the frame's `TEXT`, special string resolved.
    static func layout(node:SchematicNode,text:String,corner:ScenePoint,font:SchematicFont,fold:Double = 0) -> (texts:[SceneText],issues:[String]) {
        let unit = 100000.0, height = max(1,font.size)*100000
        let margin = (Double(node.properties["TEXTMARGIN"] ?? "0") ?? .nan)*unit
            + (Double(node.properties["TEXTMARGIN_FRAC"] ?? "0") ?? .nan)
        guard margin.isFinite, margin >= 0 else { return ([],["Invalid text frame margin; text omitted"]) }
        let left = min(Double(node.location.x),corner.x)+margin
        let right = max(Double(node.location.x),corner.x)-margin
        let bottom = min(Double(node.location.y),corner.y)+margin
        let top = max(Double(node.location.y),corner.y)-margin
        guard right > left, top > bottom else { return ([],["Text frame margin leaves no text area"]) }
        let alignment = Int(node.properties["ALIGNMENT"] ?? "0") ?? 0
        let column = alignment == 1 ? 0 : (alignment == 2 ? 2 : 1)
        var style = SceneText(anchor:.init(x:left,y:top),height:height,strokeWidth:0,rotation:0,
                              mirrored:false,kind:1,font:font.name,text:"",justification:6+column,
                              bold:font.bold,italic:font.italic,underline:font.underline)
        let ctFont = style.coreTextFont(pixelHeight:height)
        let lineHeight = CTFontGetAscent(ctFont)+CTFontGetDescent(ctFont)
        let wrap = node.properties["WORDWRAP"]?.uppercased() == "T"
        let clip = node.properties["CLIPTORECT"]?.uppercased() == "T"
        var texts:[SceneText] = [], y = top
        let paragraphs = text.replacingOccurrences(of:"~1",with:"\n")
            .components(separatedBy:.newlines)
        for paragraph in paragraphs {
            let string = paragraph as NSString
            let typesetter = CTTypesetterCreateWithAttributedString(NSAttributedString(string:paragraph,
                attributes:[NSAttributedString.Key(kCTFontAttributeName as String):ctFont]))
            var start = 0
            repeat {
                // Keep the usual margin from the fold; lower lines regain the full paper width.
                let lineRight = y > max(Double(node.location.y),corner.y)-fold ? right-fold : right
                guard lineRight > left else { return (texts,["Note fold leaves no text area"]) }
                let x = column == 0 ? left : (column == 2 ? lineRight : (left+lineRight)/2)
                var count = wrap ? CTTypesetterSuggestLineBreak(typesetter,start,lineRight-left) : string.length-start
                if count == 0, start < string.length {
                    count = string.rangeOfComposedCharacterSequence(at:start).length
                }
                style.text = string.substring(with:NSRange(location:start,length:count))
                style.anchor = .init(x:x,y:y)
                if clip { style.clipBounds = .init(minX:left-x,minY:bottom-y,maxX:lineRight-x,maxY:top-y) }
                if !style.text.isEmpty, !clip || y > bottom { texts.append(style) }
                y -= lineHeight
                start += count
            } while start < string.length
        }
        var issues:[String] = []
        if clip, y < bottom-1 { issues.append("Text frame content exceeds source rectangle; source clipping applied") }
        if node.orientation != 0 || node.mirrored { issues.append("Rotated/mirrored text frame layout unsupported") }
        return (texts,issues)
    }
}
