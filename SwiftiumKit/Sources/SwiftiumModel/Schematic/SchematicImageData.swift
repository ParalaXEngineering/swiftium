import Foundation
import CoreGraphics
import ImageIO

/// Bounded raster import. Altium's Storage contains BMP pixels, even for PNG/JPEG file names.
public struct SchematicImageData: Sendable {
    public let original, bitmap: Data
    public let width, height: Int
    public init(_ data: Data) throws(CommandError) {
        guard data.count <= 16 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              ["public.png", "public.jpeg", "com.microsoft.bmp"].contains(CGImageSourceGetType(source) as String? ?? ""),
              CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 8192, h <= 8192, w * h <= 16_777_216,
              (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1 else { throw .invalidArgument("Use a PNG, JPEG or BMP within 16 MiB, 8192 pixels and 16 megapixels, without EXIF rotation") }
        width = w; height = h; original = data
        if data.starts(with: [0x42, 0x4D]) { bitmap = data; return }
        let stride = (w * 3 + 3) / 4 * 4, size = stride * h
        guard size + 54 <= 16 * 1024 * 1024,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { throw .invalidArgument("Decoded BMP exceeds 16 MiB or cannot be decoded") }
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var bytes = Data()
        func word<T: FixedWidthInteger>(_ v: T) { var v = v.littleEndian; withUnsafeBytes(of: &v) { bytes.append(contentsOf: $0) } }
        bytes.append(contentsOf: [0x42, 0x4D]); word(UInt32(size + 54)); word(UInt32(0)); word(UInt32(54))
        word(UInt32(40)); word(Int32(w)); word(Int32(h)); word(UInt16(1)); word(UInt16(24))
        word(UInt32(0)); word(UInt32(size)); word(Int32(0)); word(Int32(0)); word(UInt32(0)); word(UInt32(0))
        // ImageIO/CGContext rows are top-down; a positive-height BMP stores its bottom row first.
        for y in 0..<h {
            for x in 0..<w { let i = ((h - 1 - y) * w + x) * 4; bytes.append(contentsOf: [pixels[i + 2], pixels[i + 1], pixels[i]]) }
            bytes.append(contentsOf: repeatElement(UInt8(0), count: stride - w * 3))
        }
        bitmap = bytes
    }
}
