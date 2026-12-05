import Foundation
import CoreGraphics
import PDFKit
import ImageIO
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import Testing

@Suite struct SchematicPDFExportTests {
    private func page(_ name: String, width: Int64 = 100_000_000, height: Int64 = 50_000_000) -> SchematicOutputPage {
        let document = DocumentID(), id = SchematicNodeID(document, 0)!
        let text = SceneText(anchor: .init(x: 10_000_000, y: 10_000_000), height: 2_000_000, strokeWidth: 0,
                             rotation: 0, mirrored: false, kind: 1, font: "Arial", text: name)
        let objects: [PCBSceneObject] = [
            .init(identity: .schematic(id), layer: .schematic, geometry: .text(text), color: .init(red: 0, green: 0, blue: 0)),
            .init(identity: .schematic(id), layer: .schematic,
                  geometry: .track(start: .init(x: 10_000_000, y: 20_000_000), end: .init(x: 30_000_000, y: 20_000_000), width: 100_000),
                  color: .init(red: 1, green: 0, blue: 0))]
        return .init(name: name, width: width, height: height,
                     scene: .init(objects: objects, semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: Double(width), maxY: Double(height)), document: document))
    }

    @Test func physicalPagesContainSearchableTextAndVectorLines() throws {
        let data = try CoreGraphicsPCBRenderer.pdf(pages: [page("First sheet"), page("Second sheet", width: 50_000_000, height: 100_000_000)])
        let pdf = try #require(PDFDocument(data: data))
        #expect(pdf.pageCount == 2)
        for (index, name) in ["First sheet", "Second sheet"].enumerated() {
            let page = try #require(pdf.page(at: index)), ref = try #require(page.pageRef)
            #expect(page.string?.contains(name) == true)
            let selection = try #require(page.selection(for: NSRange(location: 0, length: 1)))
            #expect(abs(selection.bounds(for: page).minX - 72) < 0.1)
            #expect(page.bounds(for: .mediaBox).size == (index == 0 ? CGSize(width: 720, height: 360) : CGSize(width: 360, height: 720)))
            let state = PDFOperators(), table = try #require(CGPDFOperatorTableCreate())
            CGPDFOperatorTableSetCallback(table, "S") { _, info in
                guard let info else { return }; Unmanaged<PDFOperators>.fromOpaque(info).takeUnretainedValue().strokes += 1
            }
            CGPDFOperatorTableSetCallback(table, "Do") { _, info in
                guard let info else { return }; Unmanaged<PDFOperators>.fromOpaque(info).takeUnretainedValue().images += 1
            }
            let stream = CGPDFContentStreamCreateWithPage(ref)
            let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(state).toOpaque())
            #expect(CGPDFScannerScan(scanner))
            #expect(state.strokes > 0 && state.images == 0)
        }
    }

    @Test func monochromeRemovesChromaWithoutRasterizingText() throws {
        for mono in [false, true] {
            let pdf = try #require(PDFDocument(data: CoreGraphicsPCBRenderer.pdf(pages: [page("Vector text")], monochrome: mono)))
            let page = try #require(pdf.page(at: 0)), ref = try #require(page.pageRef)
            #expect(page.string?.contains("Vector text") == true)
            let bitmap = try #require(CGContext(data: nil, width: 720, height: 360, bitsPerComponent: 8, bytesPerRow: 720 * 4,
                                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            bitmap.drawPDFPage(ref)
            let bytes = try #require(bitmap.data).assumingMemoryBound(to: UInt8.self)
            let chroma = stride(from: 0, to: 720 * 360 * 4, by: 4).contains { abs(Int(bytes[$0]) - Int(bytes[$0 + 1])) > 2 || abs(Int(bytes[$0 + 1]) - Int(bytes[$0 + 2])) > 2 }
            #expect(chroma == !mono)
        }
    }

    /// B1832: Copy's clip for other apps: one vector page of the objects' bounds plus the 100 mil margin (a 1.9 x 0 inch
    /// track 100 mil wide: 2.2 x 0.3 inch), and a 300 dpi PNG of it (660 x 90), capped at `maxPixels` on its longest side.
    @Test func selectionClipIsOneCroppedVectorPageAndAPNG() throws {
        let document = DocumentID(), id = SchematicNodeID(document, 0)!
        let track = PCBSceneObject(identity: .schematic(id), layer: .schematic, geometry: .track(start: .init(x: 5_000_000, y: 7_000_000),
                                   end: .init(x: 24_000_000, y: 7_000_000), width: 1_000_000), color: .init(red: 1, green: 0, blue: 0))
        let scene = PCBScene(objects: [track], semanticLayers: [.schematic], bounds: .empty, document: document)
        let clip = try CoreGraphicsPCBRenderer.schematicClip(scene)
        let pdf = try #require(PDFDocument(data: clip.pdf)), box = try #require(pdf.page(at: 0)).bounds(for: .mediaBox)
        #expect(pdf.pageCount == 1 && abs(box.width - 158.4) < 0.01 && abs(box.height - 21.6) < 0.01)
        let ref = try #require(pdf.page(at: 0)?.pageRef), state = PDFOperators(), table = try #require(CGPDFOperatorTableCreate())
        CGPDFOperatorTableSetCallback(table, "S") { _, info in
            guard let info else { return }; Unmanaged<PDFOperators>.fromOpaque(info).takeUnretainedValue().strokes += 1
        }
        #expect(CGPDFScannerScan(CGPDFScannerCreate(CGPDFContentStreamCreateWithPage(ref), table, Unmanaged.passUnretained(state).toOpaque())) && state.strokes > 0)
        func size(_ png: Data) throws -> (Int, Int) {
            let image = try #require(CGImageSourceCreateWithData(png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            return (image.width, image.height)
        }
        #expect(try size(clip.png) == (660, 90))
        #expect(try size(CoreGraphicsPCBRenderer.schematicClip(scene, maxPixels: 100).png) == (100, 14))
        #expect(throws: (any Error).self) { try CoreGraphicsPCBRenderer.schematicClip(PCBScene(objects: [], semanticLayers: [.schematic], bounds: .empty, document: document)) }
    }

    @Test func refusesEmptyOrOutOfRangePages() {
        #expect(throws: (any Error).self) { try CoreGraphicsPCBRenderer.pdf(pages: []) }
        for width in [Int64(0), -1, Int64.max] {
            #expect(throws: (any Error).self) { try CoreGraphicsPCBRenderer.pdf(pages: [page("Invalid", width: width)]) }
        }
    }

    @Test func monochromeAlsoRemovesImageChroma() throws {
        let bitmap = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); bitmap.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let encoded = NSMutableData(), image = try #require(bitmap.makeImage())
        let destination = try #require(CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil); try #require(CGImageDestinationFinalize(destination))
        let document = DocumentID(), id = SchematicNodeID(document, 0)!
        let object = PCBSceneObject(identity: .schematic(id), layer: .schematic,
                                    geometry: .image(.init(pixels: try SceneImagePixels(encoded: encoded as Data),
                                                           center: .init(x: 5_000_000, y: 5_000_000), size: .init(x: 10_000_000, y: 10_000_000))))
        let scene = PCBScene(objects: [object], semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 10_000_000, maxY: 10_000_000), document: document)
        let sheet = SchematicOutputPage(name: "Image", width: 10_000_000, height: 10_000_000, scene: scene)
        for mono in [false, true] {
            let pdf = try #require(PDFDocument(data: CoreGraphicsPCBRenderer.pdf(pages: [sheet], monochrome: mono)))
            let ref = try #require(pdf.page(at: 0)?.pageRef)
            let output = try #require(CGContext(data: nil, width: 72, height: 72, bitsPerComponent: 8, bytesPerRow: 72 * 4,
                                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            output.drawPDFPage(ref)
            let pixel = try #require(output.data).assumingMemoryBound(to: UInt8.self) + (36 * 72 + 36) * 4
            #expect((abs(Int(pixel[0]) - Int(pixel[1])) < 3 && abs(Int(pixel[1]) - Int(pixel[2])) < 3) == mono)
        }
    }
}

private final class PDFOperators { var strokes = 0; var images = 0 }
