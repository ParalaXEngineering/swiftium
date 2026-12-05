import CoreGraphics
import CoreText
import Foundation
import PDFKit
import Testing

@Test func pdfKitSyntheticTextPositionsAndFixedPageScale() throws {
    let data = NSMutableData()
    let consumer = try #require(CGDataConsumer(data:data))
    var box = CGRect(x:0,y:0,width:200,height:100)
    let context = try #require(CGContext(consumer:consumer,mediaBox:&box,nil))
    context.beginPDFPage(nil)
    context.setFillColor(CGColor(gray:0,alpha:1))
    context.fill(CGRect(x:40,y:30,width:20,height:10))
    let font = CTFontCreateWithName("Helvetica" as CFString,10,nil)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string:"AB",attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font]))
    for x in [20.0,100] { context.textPosition = CGPoint(x:x,y:70);CTLineDraw(line,context) }
    context.endPDFPage();context.closePDF()
    let pdf = try #require(PDFDocument(data:data as Data)), page = try #require(pdf.page(at:0))
    let text = (try #require(page.string)) as NSString
    var positions:[CGFloat] = []
    for i in 0..<text.length where text.substring(with:NSRange(location:i,length:1)) == "A" {
        let selection = try #require(page.selection(for:NSRange(location:i,length:1)))
        positions.append(selection.bounds(for:page).minX)
    }
    #expect(positions.count == 2)
    #expect(abs(positions[0]-20)<0.01 && abs(positions[1]-100)<0.01)
    // A 100 x 50 mm sheet fixes 0.5 mm per point and 10 pixels per point.
    let bitmap = try #require(CGContext(data:nil,width:2000,height:1000,bitsPerComponent:8,bytesPerRow:2000,
                                       space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue))
    bitmap.setFillColor(CGColor(gray:1,alpha:1));bitmap.fill(CGRect(x:0,y:0,width:2000,height:1000))
    bitmap.scaleBy(x:10,y:10);page.draw(with:.mediaBox,to:bitmap)
    let bytes = try #require(bitmap.data).assumingMemoryBound(to:UInt8.self)
    #expect(bytes[650*2000+500] == 0)
    #expect(bytes[650*2000+700] == 255)
}
