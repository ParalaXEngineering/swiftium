import Foundation
import ImageIO
import SwiftiumModel
import Synchronization

/// Immutable shared, premultiplied sRGB RGBA pixels. Rows run from the top of the image.
public final class SceneImagePixels: Sendable {
    public let width, height, sourceWidth, sourceHeight: Int
    public let rgba: Data
    public init(encoded: Data, byteBudget: Int = 64*1024*1024) throws {
        guard encoded.count <= 16*1024*1024,
              let source = CGImageSourceCreateWithData(encoded as CFData, [kCGImageSourceShouldCache:false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 8192, h <= 8192, w*h <= 16_777_216 else { throw Failure("Image exceeds 8192 dimension / 16 megapixel bounds or cannot be decoded") }
        guard (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1 else { throw Failure("Image EXIF orientation unsupported") }
        let scale = min(1,4096.0/Double(max(w,h)))
        guard Int(ceil(Double(w)*scale))*Int(ceil(Double(h)*scale))*4 <= byteBudget else { throw Failure("Decoded images exceed scene byte budget") }
        let decoded = max(w,h) <= 4096 ? CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary) :
            CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:4096,kCGImageSourceShouldCacheImmediately:true] as CFDictionary)
        guard let image = decoded, image.width <= 4096, image.height <= 4096,
              let context = CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:image.width*4,
                                      space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = context.data else { throw Failure("Cannot allocate decoded image") }
        context.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
        sourceWidth = w; sourceHeight = h; width = image.width; height = image.height
        rgba = Data(bytes:bytes,count:width*height*4)
    }
    /// Decoded images shared by every scene, the most recently used 64 MB (pixels and the encoded bytes keying them): each
    /// sheet of a project usually draws the same title-block banner (OpenRex: one 4096x767 decode, 12 MB, instead of one
    /// per sheet scene). Concurrent requests for one image wait for a single decode.
    /// The cache and the decodes in flight under one lock: a lookup that misses registers its decode in the same step, and
    /// a finished decode is cached and unregistered in one step, so a request never misses both and decodes again.
    private static let shelf = Mutex<(decoded: ByteLRU<Data, SceneImagePixels>, decoding: [Data: Decode])>((ByteLRU(limit: 64 << 20), [:]))
    /// One decode in flight: the first request to take its lock decodes, the others wait on the lock and read the result.
    private final class Decode: Sendable { let result = Mutex<Result<SceneImagePixels, any Error>?>(nil) }

    /// The pixels of `encoded`, decoded once while recently used (`init(encoded:byteBudget:)` otherwise).
    public static func shared(encoded: Data, byteBudget: Int) throws -> SceneImagePixels {
        let (kept, running): (SceneImagePixels?, Decode?) = shelf.withLock { shelf in
            if let kept = shelf.decoded[encoded] { return (kept, nil) }
            if let running = shelf.decoding[encoded] { return (nil, running) }
            let new = Decode(); shelf.decoding[encoded] = new; return (nil, new)
        }
        if let kept { return try within(kept, byteBudget) }
        let decode = running!
        let result = decode.result.withLock { result in
            if result == nil { result = Result { try SceneImagePixels(encoded: encoded, byteBudget: byteBudget) } }
            return result!
        }
        shelf.withLock { shelf in
            if case let .success(pixels) = result, shelf.decoding[encoded] === decode {
                _ = shelf.decoded.insert(pixels, for: encoded, bytes: pixels.rgba.count + encoded.count)
            }
            if shelf.decoding[encoded] === decode { shelf.decoding[encoded] = nil }
        }
        // Another request's budget may have refused it: decode under this one's.
        guard case let .success(pixels) = result else { return try SceneImagePixels(encoded: encoded, byteBudget: byteBudget) }
        return try within(pixels, byteBudget)
    }

    /// Shared pixels under a scene's remaining budget, as the decode would refuse them.
    private static func within(_ pixels: SceneImagePixels, _ byteBudget: Int) throws -> SceneImagePixels {
        guard pixels.rgba.count <= byteBudget else { throw Failure("Decoded images exceed scene byte budget") }
        return pixels
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }
}
public struct SceneImage: Equatable, Sendable {
    /// Decoded pixels are shared per source image, so the same image is the same instance.
    public static func == (a: Self, b: Self) -> Bool { a.pixels === b.pixels && a.center == b.center && a.size == b.size && a.rotation == b.rotation && a.mirrored == b.mirrored }
    public let pixels: SceneImagePixels
    public let center, size: ScenePoint
    public let rotation: Double
    public let mirrored: Bool
    public init(pixels:SceneImagePixels,center:ScenePoint,size:ScenePoint,rotation:Double = 0,mirrored:Bool = false) {
        self.pixels = pixels; self.center = center; self.size = size; self.rotation = rotation; self.mirrored = mirrored
    }
    public var corners: [ScenePoint] {
        let a = rotation * .pi/180
        return [-1.0,1].flatMap { x in [-1.0,1].map { y in
            ScenePoint(x:center.x+x*size.x/2*cos(a)-y*size.y/2*sin(a),y:center.y+x*size.x/2*sin(a)+y*size.y/2*cos(a))
        } }
    }
}
