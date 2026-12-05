import CoreGraphics
import Testing
@testable import SwiftiumEditor

/// DF-189: reopening the chooser on the same spot renders nothing new; another key or a new cache (new scene) renders.
@Test func thumbnailCacheRendersOncePerKey() {
    func image() -> CGImage? { CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage() }
    let cache = ThumbnailCache<Int>()
    var calls = 0
    for _ in 0..<3 { #expect(cache.image(for: 1, render: { calls += 1; return image() }) != nil) }
    #expect(calls == 1 && cache.renders == 1)
    _ = cache.image(for: 2) { calls += 1; return image() }
    #expect(calls == 2)
    let fresh = ThumbnailCache<Int>()
    _ = fresh.image(for: 1) { calls += 1; return image() }
    #expect(calls == 3)
}
