import Foundation
import PDFKit
import CoreGraphics
import CoreText
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumRender
import SwiftiumSession

func saveComparisonPNG(_ image:CGImage,to destination:URL) throws {
    try SafeWrite.write(NetProbeRenderer.png(image), to:destination, replacing:false)
}

// PDFKit extraction and rasterization stay in the native tool; Python only compares pixels.
func compareSchematicPDF(_ arguments: ArraySlice<String>) async throws {
    if Array(arguments) == ["--self-test"] { return try schematicPDFSelfTest() }
    let a = parse(arguments, options:["--pdf","--page","--output","--project","--variant"], flags:[])
    guard let path = a.options["--pdf"], let pageNumber = Int(a.options["--page"] ?? ""), pageNumber > 0,
          let out = a.options["--output"], let pdf = PDFDocument(url:URL(filePath:path)),
          let page = pdf.page(at:pageNumber-1), page.rotation == 0 else {
        throw CommandError.invalidArgument("compare-schematic-pdf sheet --pdf file --page N --output new-directory [--project file] [--variant name]")
    }
    let output = URL(filePath:out)
    guard !FileManager.default.fileExists(atPath:output.path) else { throw CommandError.refused(reason:"comparison output already exists") }
    let doc = try SchematicDocument(contentsOf:a.file), sheet = doc.schematic
    guard let rootID = sheet.drawingOrder.first(where: { if case .sheet = sheet.nodes[$0]?.content { true } else { false } }),
          let root = sheet.nodes[rootID], case let .sheet(sw,sh,_) = root.content else {
        throw CommandError.invalidArgument("schematic sheet extent missing")
    }
    let mm = 0.00000254, pixel = 0.05, tpp = pixel/mm
    let pw = ceil(Double(sw)/tpp), ph = ceil(Double(sh)/tpp)
    guard pw.isFinite,ph.isFinite,pw > 0,ph > 0,pw*ph <= 200_000_000 else { throw CommandError.invalidArgument("comparison sheet exceeds 200 million pixels") }
    let width = Int(pw), height = Int(ph)
    let project = try await schematicContext(a)
    let scene = SchematicSceneBuilder.build(sheet,text:project.text,sourceName:a.file.lastPathComponent,variant:project.variant)
    try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
    func context(_ w:Int,_ h:Int) throws -> CGContext {
        guard let c = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CommandError.invalidArgument("bitmap allocation failed") }
        c.setFillColor(CGColor(gray:1,alpha:1));c.fill(CGRect(x:0,y:0,width:w,height:h));return c
    }
    let box = page.bounds(for:.cropBox), media = page.bounds(for:.mediaBox)
    guard box.width > 0,box.height > 0 else { throw CommandError.invalidArgument("empty PDF crop box") }
    let sx = Double(sw)*mm/box.width, sy = Double(sh)*mm/box.height
    var style = PCBRenderStyle();style.background = .init(1,1,1,1);style.opacity = 1
    var tiles:[[String:Any]] = []
    for y in stride(from:0,to:height,by:4096) {
        for x in stride(from:0,to:width,by:4096) {
            let w = min(4096,width-x), h = min(4096,height-y), stem = "\(x)-\(y)"
            let view = PCBViewState(center:.init(x:(Double(x)+Double(w)/2)*tpp,y:(Double(y)+Double(h)/2)*tpp),ticksPerPixel:tpp)
            try saveComparisonPNG(CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:w,height:h,style:style),to:output.appendingPathComponent("ours-\(stem).png"))
            let c = try context(w,h)
            c.translateBy(x:-Double(x),y:-Double(y));c.scaleBy(x:sx/pixel,y:sy/pixel);c.translateBy(x:-box.minX,y:-box.minY)
            page.draw(with:.cropBox,to:c)
            try saveComparisonPNG(c.makeImage()!,to:output.appendingPathComponent("reference-\(stem).png"))
            tiles.append(["x":x,"y":y,"width":w,"height":h,"stem":stem])
        }
    }
    func rect(_ r:CGRect) -> [Double] { [r.minX,r.minY,r.width,r.height] }
    var chars:[[String:Any]] = [], outside = 0
    let extracted = (page.string ?? "") as NSString
    let visible = pdfVisibleTextLength(page)
    for i in 0..<visible.length {
        let value = extracted.substring(with:NSRange(location:i,length:1))
        guard !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              let selection = page.selection(for:NSRange(location:i,length:1)) else { continue }
        // characterBounds uses glyph indices; NSString/selection indices include inserted newlines.
        let r = selection.bounds(for:page)
        guard !r.isEmpty, r.minX.isFinite,r.minY.isFinite, box.insetBy(dx:-1,dy:-1).intersects(r) else { outside += 1; continue }
        chars.append(["text":value,"rectMM":[(r.minX-box.minX)*sx,(r.minY-box.minY)*sy,r.width*sx,r.height*sy]])
    }
    var texts:[[String:Any]] = [], footprints:[[String:Any]] = []
    for object in scene.objects {
        if case .text(let text) = object.geometry {
            for (value,r) in renderedTextCharacters(text) {
                texts.append(["text":value,"rectMM":[r.minX*mm,r.minY*mm,r.width*mm,r.height*mm],"id":object.identity.description])
            }
        }
    }
    let grouped = Dictionary(grouping:scene.objects.filter { $0.identity != .schematic(rootID) },by:{$0.identity})
    for id in grouped.keys.sorted(by:{$0.description < $1.description}) {
        let objects = grouped[id]!
        var bounds = SceneBounds.empty
        for object in objects {
            for p in object.geometry.boundsCorners { bounds.include(p) }

        }
        guard !bounds.isEmpty else { continue }
        // Conservative bounds include italic overhang and current font metric uncertainty.
        guard [bounds.minX,bounds.minY,bounds.maxX,bounds.maxY].allSatisfy(\.isFinite) else {
            footprints.append(["id":id.description,"status":"unproven","reason":"nonfinite footprint"]);continue
        }
        let x = Int(max(0,min(Double(width),floor(bounds.minX/tpp)-20))), y = Int(max(0,min(Double(height),floor(bounds.minY/tpp)-20)))
        let w = Int(max(0,min(Double(width),ceil(bounds.maxX/tpp)+20)))-x, h = Int(max(0,min(Double(height),ceil(bounds.maxY/tpp)+20)))-y
        guard w > 0,h > 0,w <= 8192,h <= 8192,w*h <= 20_000_000 else {
            footprints.append(["id":id.description,"status":"unproven","reason":"footprint exceeds crop budget"]);continue
        }
        let local = PCBScene(objects:objects,semanticLayers:[.schematic],bounds:bounds,document:sheet.document)
        let view = PCBViewState(center:.init(x:(Double(x)+Double(w)/2)*tpp,y:(Double(y)+Double(h)/2)*tpp),ticksPerPixel:tpp)
        let image = try CoreGraphicsPCBRenderer.image(scene:local,view:view,width:w,height:h,style:style)
        let data = image.dataProvider!.data! as Data, stride = image.bytesPerRow, bytesPerPixel = image.bitsPerPixel/8
        var runs:[[Int]] = []
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to:UInt8.self)
            for row in 0..<h {
                var start:Int?
                for col in 0...w {
                    let ink = col < w && (bytes[row*stride+col*bytesPerPixel] < 255 || bytes[row*stride+col*bytesPerPixel+1] < 255 || bytes[row*stride+col*bytesPerPixel+2] < 255)
                    if ink && start == nil { start = col }
                    if !ink,let begin = start { runs.append([y+h-1-row,x+begin,x+col]);start = nil }
                }
            }
        }
        footprints.append(["id":id.description,"runs":runs])
    }
    let report:[String:Any] = ["source":a.file.lastPathComponent,"page":pageNumber,"pdfPageCount":pdf.pageCount,
        "width":width,"height":height,"pixelMM":pixel,"sheetMM":[Double(sw)*mm,Double(sh)*mm],"mediaBox":rect(media),"cropBox":rect(box),
        "pageToSheet":[sx,0,0,sy,-box.minX*sx,-box.minY*sy],"translationMM":[0,0],"alignment":"fixed page box; border translation not yet applied",
        "background":"source sheet background retained", "tiles":tiles,
        "pdfText":chars,"pdfTextValidation":["characters":page.numberOfCharacters,"positionedNonWhitespace":chars.count,"invalidPositions":outside,"invisibleSuffixCharacters":visible.excluded,"visibilityValidated":visible.validated,"textModeSuffixValidated":visible.textModeSuffixValidated,"visibilityUnprovenReasons":visible.reasons,"plausible":!chars.isEmpty && outside == 0 && visible.validated],
        "sceneText":texts,"objects":footprints,"sceneIssues":scene.issues.map(\.message),"importProblems":doc.problems.map { String(describing:$0) },
        "gateStatus":"unproven: development comparison; both backends and complete semantic text/local checks required"]
    try SafeWrite.write(JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]), to:output.appendingPathComponent("native.json"))
    print("PDF comparison rendered page \(pageNumber), \(width)x\(height), \(footprints.count) object footprints")
}

private final class PDFHiddenTextScan {
    let table: CGPDFOperatorTableRef
    var mode = 0, stack:[Int] = [], hidden = "", visibleAfterHidden = false
    var activeForms: Set<CGPDFStreamRef> = [], formVisits = 0
    var visibilityIssues: Set<String> = []
    init(table: CGPDFOperatorTableRef) { self.table = table }

    func graphicsState(_ dictionary: CGPDFDictionaryRef) {
        CGPDFDictionaryApplyFunction(dictionary, { key, value, info in
            guard let info else { return }
            let state = Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue()
            var name: UnsafePointer<CChar>?, number: CGPDFReal = 0
            let key = String(cString:key)
            switch key {
            case "Type", "BM", "SMask":
                let allowed = key == "Type" ? ["ExtGState"] : key == "BM" ? ["Normal","Darken"] : ["None"]
                guard CGPDFObjectGetValue(value,.name,&name), let name, allowed.contains(String(cString:name)) else {
                    state.visibilityIssues.insert("unsupported ExtGState \(key)");return
                }
            case "ca", "CA":
                if !CGPDFObjectGetValue(value,.real,&number) || number != 1 {
                    state.visibilityIssues.insert("nonopaque ExtGState \(key)")
                }
            default: state.visibilityIssues.insert("unsupported ExtGState \(key)")
            }
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    func scan(_ stream: CGPDFContentStreamRef) {
        let scanner = CGPDFScannerCreate(stream,table,Unmanaged.passUnretained(self).toOpaque())
        if !CGPDFScannerScan(scanner) || !stack.isEmpty { visibleAfterHidden = true }
    }

    func form(_ stream: CGPDFStreamRef, resources: CGPDFDictionaryRef, parent: CGPDFContentStreamRef) {
        // shortcut: bound form expansion; larger valid PDFs remain unproven until needed.
        guard !visibleAfterHidden, activeForms.count < 16, formVisits < 1024,
              activeForms.insert(stream).inserted else { visibleAfterHidden = true;return }
        formVisits += 1
        let savedMode = mode, savedStack = stack
        stack = []
        defer { mode = savedMode;stack = savedStack;activeForms.remove(stream) }
        scan(CGPDFContentStreamCreateWithStream(stream,resources,parent))
    }
    func text(_ string: CGPDFStringRef) {
        guard let value = CGPDFStringCopyTextString(string) as String? else { visibleAfterHidden = true;return }
        if mode == 3 { hidden += value } else if !hidden.isEmpty { visibleAfterHidden = true }
    }
}

private func pdfHiddenTextScan(_ ref: CGPDFPage) -> PDFHiddenTextScan? {
    guard let table = CGPDFOperatorTableCreate() else { return nil }
    let state = PDFHiddenTextScan(table:table)
    CGPDFOperatorTableSetCallback(table,"Tr") { scanner,info in
        var mode:CGPDFInteger = 0
        guard let info else { return }
        let state = Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue()
        if CGPDFScannerPopInteger(scanner,&mode), (0...3).contains(mode) { state.mode = mode }
        else { state.visibleAfterHidden = true }
    }
    CGPDFOperatorTableSetCallback(table,"q") { _,info in
        if let info { let s=Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue();s.stack.append(s.mode) }
    }
    CGPDFOperatorTableSetCallback(table,"Q") { _,info in
        if let info { let s=Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue();if let mode = s.stack.popLast() { s.mode = mode } else { s.visibleAfterHidden = true } }
    }
    CGPDFOperatorTableSetCallback(table,"Tj") { scanner,info in
        var string:CGPDFStringRef?
        guard let info else { return }
        let state = Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue()
        if CGPDFScannerPopString(scanner,&string),let string { state.text(string) }
        else { state.visibleAfterHidden = true }
    }
    CGPDFOperatorTableSetCallback(table,"TJ") { scanner,info in
        var array:CGPDFArrayRef?
        guard let info else { return }
        let s=Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue()
        guard CGPDFScannerPopArray(scanner,&array),let array else { s.visibleAfterHidden = true;return }
        for i in 0..<CGPDFArrayGetCount(array) {
            var string:CGPDFStringRef?, number:CGPDFReal = 0
            if CGPDFArrayGetString(array,i,&string),let string { s.text(string) }
            else if !CGPDFArrayGetNumber(array,i,&number) { s.visibleAfterHidden = true }
        }
    }
    for op in ["'","\""] {
        CGPDFOperatorTableSetCallback(table,op) { _,info in
            if let info {Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue().visibleAfterHidden = true}
        }
    }
    CGPDFOperatorTableSetCallback(table,"gs") { scanner,info in
        guard let info else { return }
        let state = Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue()
        var name: UnsafePointer<CChar>?, dictionary: CGPDFDictionaryRef?
        guard CGPDFScannerPopName(scanner,&name), let name,
              let object = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner),"ExtGState",name),
              CGPDFObjectGetValue(object,.dictionary,&dictionary), let dictionary else {
            state.visibilityIssues.insert("unresolved ExtGState");return
        }
        state.graphicsState(dictionary)
    }
    for op in ["W","W*"] {
        CGPDFOperatorTableSetCallback(table,op) { _,info in
            if let info { Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue().visibilityIssues.insert("unresolved clipping path") }
        }
    }
    CGPDFOperatorTableSetCallback(table,"BDC") { _,info in
        if let info { Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue().visibilityIssues.insert("unresolved marked-content properties") }
    }
    CGPDFOperatorTableSetCallback(table,"Do") { scanner,info in
        guard let info else { return }
        let state = Unmanaged<PDFHiddenTextScan>.fromOpaque(info).takeUnretainedValue()
        var name: UnsafePointer<CChar>?, objectStream: CGPDFStreamRef?, subtype: UnsafePointer<CChar>?
        let parent = CGPDFScannerGetContentStream(scanner)
        guard CGPDFScannerPopName(scanner,&name), let name,
              let object = CGPDFContentStreamGetResource(parent,"XObject",name),
              CGPDFObjectGetValue(object,.stream,&objectStream), let objectStream,
              let dictionary = CGPDFStreamGetDictionary(objectStream),
              CGPDFDictionaryGetName(dictionary,"Subtype",&subtype), let subtype else {
            state.visibleAfterHidden = true;return
        }
        switch String(cString:subtype) {
        case "Image": break
        case "Form":
            state.visibilityIssues.insert("unresolved Form bounding-box clipping")
            for key in ["OC","Group","Ref"] {
                var object: CGPDFObjectRef?
                if CGPDFDictionaryGetObject(dictionary,key,&object) { state.visibilityIssues.insert("unsupported Form \(key)") }
            }
            var resources: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(dictionary,"Resources",&resources), let resources else {
                state.visibleAfterHidden = true;return
            }
            state.form(objectStream,resources:resources,parent:parent)
        default: state.visibleAfterHidden = true
        }
    }
    state.scan(CGPDFContentStreamCreateWithPage(ref))
    return state
}

/// SmartPDF appends searchable identifiers in invisible text mode. Only remove a verified suffix.
private func pdfVisibleTextLength(_ page:PDFPage) -> (length:Int, excluded:Int, validated:Bool, textModeSuffixValidated:Bool, reasons:[String]) {
    let text = (page.string ?? "") as NSString
    guard let ref = page.pageRef, let state = pdfHiddenTextScan(ref) else {
        return (text.length,0,false,false,["PDF content scan unavailable"])
    }
    // Suffix order can be proven even when clipping or compositing leaves visibility unproven.
    let reasons = state.visibilityIssues.sorted()
    guard !state.visibleAfterHidden else { return (text.length,0,false,false,reasons + ["unsupported text mode/content order"]) }
    let hidden = state.hidden.filter { !$0.isWhitespace }
    guard !hidden.isEmpty else { return (text.length,0,reasons.isEmpty,true,reasons) }
    var start = text.length, suffix = ""
    while start > 0, suffix.count < hidden.count {
        let range=text.rangeOfComposedCharacterSequence(at:start-1), value=text.substring(with:range)
        suffix=value.filter { !$0.isWhitespace }+suffix;start=range.location
    }
    guard suffix == hidden else { return (text.length,0,false,false,reasons + ["invisible text does not match extracted suffix"]) }
    return (start,hidden.count,reasons.isEmpty,true,reasons)
}

private func schematicPDFSelfTest() throws {
    let data=NSMutableData(), consumer=CGDataConsumer(data:data)!
    var box=CGRect(x:0,y:0,width:200,height:100)
    let c=CGContext(consumer:consumer,mediaBox:&box,nil)!
    c.beginPDFPage(nil)
    let font=CTFontCreateWithName("Helvetica" as CFString,10,nil)
    func line(_ value:String,_ x:Double) {
        let line=CTLineCreateWithAttributedString(NSAttributedString(string:value,attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font]))
        c.textPosition=CGPoint(x:x,y:50);CTLineDraw(line,c)
    }
    line("A A",20);c.setTextDrawingMode(.invisible);line("SECRET",100)
    c.endPDFPage()
    c.beginPDFPage(nil);c.setTextDrawingMode(.fill);c.setAlpha(0);line("INVISIBLE",20)
    c.endPDFPage();c.closePDF()
    let pdf=PDFDocument(data:data as Data)
    guard let page=pdf?.page(at:0) else {throw CommandError.invalidArgument("synthetic PDF failed")}
    guard let transparent = pdf?.page(at:1), transparent.string?.contains("INVISIBLE") == true,
          !pdfVisibleTextLength(transparent).validated,
          pdfVisibleTextLength(transparent).reasons.contains(where: { $0.hasPrefix("nonopaque ExtGState") }) else {
        throw CommandError.invalidArgument("PDF zero-alpha visibility refusal self-test failed")
    }
    let limit=pdfVisibleTextLength(page), text=(page.string ?? "") as NSString
    guard limit.validated,limit.excluded == 6,text.substring(to:limit.length).filter({!$0.isWhitespace}) == "AA" else {
        throw CommandError.invalidArgument("PDF invisible-suffix self-test failed")
    }
    func fixture(_ content:String, forms:[String], resources:String? = nil, subtype:String = "Form", pageResources:String = "", formEntries:String = "", formBox:String = "0 0 200 200") throws -> PDFPage {
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << /Font << /F1 4 0 R >> /XObject << /Form 6 0 R >> \(pageResources) >> /Contents 5 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
        ]
        for (i,form) in forms.enumerated() {
            let resources = resources ?? "/Resources << /Font << /F1 4 0 R >> /XObject << /Nested \(i+7) 0 R >> >>"
            let image = subtype == "Image" ? "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8" : ""
            objects.append("<< /Type /XObject /Subtype /\(subtype) /BBox [\(formBox)] \(resources) \(image) \(formEntries) /Length \(form.utf8.count) >>\nstream\n\(form)\nendstream")
        }
        var data = "%PDF-1.4\n", offsets = [0]
        for (i,object) in objects.enumerated() {
            offsets.append(data.utf8.count)
            data += "\(i+1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = data.utf8.count
        data += "xref\n0 \(objects.count+1)\n0000000000 65535 f \n"
        for offset in offsets.dropFirst() { data += String(format:"%010d 00000 n \n",offset) }
        data += "trailer\n<< /Size \(objects.count+1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        guard let page = PDFDocument(data:Data(data.utf8))?.page(at:0) else {
            throw CommandError.invalidArgument("synthetic Form PDF failed")
        }
        return page
    }
    let visible = "BT /F1 12 Tf 20 100 Td (VISIBLE) Tj ET\n"
    let hidden = "BT /F1 12 Tf 3 Tr 20 70 Td (SECRET) Tj ET\n"
    for formPage in [
        try fixture(visible + "/Form Do",forms:[hidden]),
        try fixture("/Form Do " + hidden,forms:[visible]),
        try fixture(visible + "/Form Do",forms:["/Nested Do",hidden]),
        try fixture(visible + "3 Tr /Form Do",forms:["BT /F1 12 Tf 20 70 Td (SECRET) Tj ET"]),
        try fixture("/Form Do " + visible + hidden,forms:["3 Tr"])
    ] {
        let result = pdfVisibleTextLength(formPage)
        guard result.textModeSuffixValidated, !result.validated, result.excluded == 6,
              result.reasons.contains("unresolved Form bounding-box clipping"),
              ((formPage.string ?? "") as NSString).substring(to:result.length).filter({!$0.isWhitespace}) == "VISIBLE" else {
            throw CommandError.invalidArgument("PDF Form visibility/inheritance/isolation self-test failed")
        }
    }
    let imagePage = try fixture(visible + "/Form Do " + hidden,forms:["x"],subtype:"Image")
    guard pdfVisibleTextLength(imagePage).validated, pdfVisibleTextLength(imagePage).excluded == 6 else {
        throw CommandError.invalidArgument("PDF image visibility self-test failed")
    }
    let clipped = try fixture("/Form Do",forms:[visible],formBox:"0 0 1 1")
    let clippedResult = pdfVisibleTextLength(clipped)
    let bitmap = CGContext(data:nil,width:200,height:200,bitsPerComponent:8,bytesPerRow:200,
        space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)!
    let pixels = bitmap.data!.assumingMemoryBound(to:UInt8.self)
    bitmap.setFillColor(gray:1,alpha:1);bitmap.fill(CGRect(x:0,y:0,width:200,height:200))
    bitmap.drawPDFPage(try fixture("/Form Do",forms:[visible]).pageRef!)
    guard (0..<40_000).contains(where: { pixels[$0] != 255 }) else {
        throw CommandError.invalidArgument("PDF Form clipping control raster self-test failed")
    }
    bitmap.setFillColor(gray:1,alpha:1);bitmap.fill(CGRect(x:0,y:0,width:200,height:200))
    bitmap.drawPDFPage(clipped.pageRef!)
    guard clipped.string?.contains("VISIBLE") == true, (0..<40_000).allSatisfy({ pixels[$0] == 255 }),
          clippedResult.textModeSuffixValidated, !clippedResult.validated,
          clippedResult.reasons.contains("unresolved Form bounding-box clipping") else {
        throw CommandError.invalidArgument("PDF implicit Form clipping refusal self-test failed")
    }
    for mode in ["Normal","Darken"] {
        let page = try fixture("/Safe gs " + visible + hidden,forms:[],
            pageResources:"/ExtGState << /Safe << /Type /ExtGState /BM /\(mode) /ca 1 /CA 1 /SMask /None >> >>")
        guard pdfVisibleTextLength(page).validated else {
            throw CommandError.invalidArgument("PDF opaque graphics state self-test failed")
        }
    }
    for prefix in ["/Missing gs ", "0 0 1 1 re W n ", "0 0 1 1 re W* n ", "/OC <<>> BDC "] {
        let page = try fixture(prefix + visible + hidden,forms:[])
        let result = pdfVisibleTextLength(page)
        guard !result.validated, result.textModeSuffixValidated, result.excluded == 6, !result.reasons.isEmpty else {
            throw CommandError.invalidArgument("PDF clipping/optional-content refusal self-test failed")
        }
    }
    for entry in ["/ca 0", "/CA 0", "/SMask << /S /Alpha >>", "/BM /Multiply", "/Unknown true"] {
        let page = try fixture("/Unsafe gs " + visible + hidden,forms:[],pageResources:"/ExtGState << /Unsafe << \(entry) >> >>")
        let result = pdfVisibleTextLength(page)
        guard !result.validated, result.textModeSuffixValidated, result.excluded == 6, !result.reasons.isEmpty else {
            throw CommandError.invalidArgument("PDF unsupported graphics state refusal self-test failed")
        }
    }
    for entry in ["/OC <<>>", "/Group <<>>", "/Ref <<>>"] {
        let page = try fixture(visible + "/Form Do",forms:[hidden],formEntries:entry)
        let result = pdfVisibleTextLength(page)
        guard !result.validated, result.reasons.contains(where: { $0.hasPrefix("unsupported Form") }) else {
            throw CommandError.invalidArgument("PDF conditional Form refusal self-test failed")
        }
    }
    let interleaved = try fixture(hidden + "/Form Do",forms:[visible])
    guard !pdfVisibleTextLength(interleaved).validated else {
        throw CommandError.invalidArgument("PDF interleaved Form refusal self-test failed")
    }
    // Inspect malformed/cyclic content without asking PDFKit to extract its text.
    for refused in [
        try fixture("/Missing Do",forms:[]),
        try fixture("/Form Do",forms:[visible],resources:""),
        try fixture("/Form Do",forms:["/Nested Do","/Nested Do"],resources:"/Resources << /XObject << /Nested 7 0 R >> >>"),
        try fixture("/Form Do",forms:Array(repeating:"/Nested Do",count:17)),
        try fixture(String(repeating:"/Form Do ",count:1025),forms:[""]),
        try fixture("/Form Do",forms:["Q"])
    ] {
        guard let ref = refused.pageRef, let state = pdfHiddenTextScan(ref), state.visibleAfterHidden else {
            throw CommandError.invalidArgument("PDF Form bounds/resource refusal self-test failed")
        }
    }
    print("PDFKit visible occurrences / invisible SmartPDF suffix / bounded Forms / visibility refusal self-test passed")
}

/// `--project` parameters and `--variant` appearance through the project session; none without `--project`.
func schematicContext(_ a:Arguments) async throws -> SchematicProjectContext {
    guard let path = a.options["--project"] else {
        if a.options["--variant"] != nil { throw CommandError.invalidArgument("--variant requires --project") }
        return SchematicProjectContext(documentPath: a.file.path)
    }
    return try await ProjectSession.open(URL(filePath:path)).schematicContext(variant:a.options["--variant"],sheet:a.file.path)
}
