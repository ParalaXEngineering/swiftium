import Foundation
import CoreGraphics
import ImageIO
import Testing
@testable import AltiumFormats
import SwiftiumModel
@testable import SwiftiumDerived

private func imagePNG(width:Int = 2) throws -> Data {
    let bytes = Data([255,0,0,255, 0,255,0,255, 0,0,255,255, 0,0,0,0])
    let provider = CGDataProvider(data:bytes as CFData)!
    let image = CGImage(width:2,height:2,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:8,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
    let context = CGContext(data:nil,width:width,height:2,bitsPerComponent:8,bytesPerRow:width*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image,in:CGRect(x:0,y:0,width:width,height:2))
    let data = NSMutableData(), destination = CGImageDestinationCreateWithData(data,"public.png" as CFString,1,nil)!
    CGImageDestinationAddImage(destination,context.makeImage()!,nil)
    #expect(CGImageDestinationFinalize(destination)); return data as Data
}
private func imageDocument(_ name:String) -> Data {
    Data("|HEADER=Protel for Windows - Schematic Capture Binary File Version 5.0\n|RECORD=31\n|RECORD=30|LOCATION.X=10|LOCATION.Y=20|CORNER.X=30|CORNER.Y=40|FILENAME=\(name)\n".utf8)
}
@Test func linkedImageResolutionAndPreservation() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:root) }
    let png = try imagePNG(); try png.write(to:root.appendingPathComponent("Picture.png"))
    let source = imageDocument("C:\\old\\picture.PNG"), url = root.appendingPathComponent("test.SchDoc")
    try source.write(to:url)
    let document = try SchematicDocument(contentsOf:url)
    #expect(document.preservingData() == source)
    #expect(document.schematic.imageAssets.values.first == png)
    let scene = SchematicSceneBuilder.build(document.schematic)
    let images = scene.objects.compactMap { if case .image(let image) = $0.geometry { image } else { nil } }
    #expect(images.count == 1)
    #expect(images.first?.center == ScenePoint(x:2_000_000,y:3_000_000))
    #expect(Array(images[0].pixels.rgba.prefix(4)) == [255,0,0,255])
    #expect(try SchematicDocument(data:source).schematic.imageProblems.values.first?.contains("origin") == true)
    for bad in ["missing.png","../Picture.png","https://example.com/picture.png","/etc/hosts"] {
        let doc = try SchematicDocument(data:imageDocument(bad),sourceURL:url)
        #expect(doc.schematic.imageAssets.isEmpty); #expect(!doc.schematic.imageProblems.isEmpty)
    }
    let huge = root.appendingPathComponent("huge.png")
    FileManager.default.createFile(atPath:huge.path,contents:nil)
    let handle = try FileHandle(forWritingTo:huge); try handle.truncate(atOffset:16*1024*1024+1); try handle.close()
    #expect(try SchematicDocument(data:imageDocument("huge.png"),sourceURL:url).schematic.imageAssets.isEmpty)
    // A symlink with a matching basename may not escape the chosen source directory.
    let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".png")
    try png.write(to:outside); defer { try? FileManager.default.removeItem(at:outside) }
    try FileManager.default.createSymbolicLink(at:root.appendingPathComponent("escape.png"),withDestinationURL:outside)
    #expect(try SchematicDocument(data:imageDocument("escape.png"),sourceURL:url).schematic.imageAssets.isEmpty)
}
@Test func imageDecodeBoundsAndSharedPixels() throws {
    #expect(throws:(any Error).self) { try SceneImagePixels(encoded:Data([1,2,3])) }
    #expect(throws:(any Error).self) { try SceneImagePixels(encoded:imagePNG(width:8193)) }
    #expect(throws:(any Error).self) { try SceneImagePixels(encoded:imagePNG(),byteBudget:15) }
    let bounded = try SceneImagePixels(encoded:imagePNG(width:5000))
    #expect(bounded.width == 4096 && bounded.sourceWidth == 5000)
    var sheet = try SchematicDocument(data:imageDocument("picture.png")).schematic
    sheet.imageAssets["picture.png"] = try imagePNG()
    sheet.drawingOrder.append(sheet.drawingOrder[1])
    let images = SchematicSceneBuilder.build(sheet).objects.compactMap { if case .image(let i) = $0.geometry { i } else { nil } }
    #expect(images.count == 2); #expect(images[0].pixels === images[1].pixels)
}

@Test func imageAmbiguousLegacyNamesAreRefused() throws {
    let urls = [URL(filePath:"/source/PICTURE.png"),URL(filePath:"/source/picture.PNG")]
    #expect(throws:(any Error).self) { try SchematicLinkedImages.uniqueBasename("picture.png",in:urls) }
    #expect(try SchematicLinkedImages.uniqueBasename("picture.png",in:[urls[0]]) == urls[0])
}
