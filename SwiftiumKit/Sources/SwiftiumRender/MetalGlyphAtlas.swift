import CoreGraphics
import CoreText
import Foundation
import Metal
import SwiftiumDerived

/// One glyph's cell in a `GlyphAtlasBuilder`: its texture-array slice and texel rectangle, and the cell's lower-left corner
/// relative to the glyph origin (pixels at the pixel height its line was laid out at).
struct AtlasGlyph {
    let slice, x, y, width, height: Int
    let origin: CGPoint
}

/// Small text for one renderer: each distinct glyph (font, size, glyph) rasterized once at `pixelHeight` into a single-channel
/// texture array with mipmaps, drawn as one instanced quad per glyph. Cells start on a `block`-texel grid with a free block
/// after each, so mip levels below `levels` never mix neighbouring glyphs.
struct GlyphAtlasBuilder {
    /// The scene renderers' tier (`page` is every tier's: glyph uvs divide by it).
    static let pixelHeight = 64.0, page = 2048, levels = 5
    /// The overlay batches' tier (`SharedGlyphAtlas`): 4x the scene's height, two more levels, so its level 2 has the scene's
    /// cell size and its last level the scene's last.
    static let overlayPixelHeight = 256.0, overlayLevels = 7
    let levels: Int
    /// The cell grid: the last level keeps one free texel between cells.
    var block: Int { 1 << (levels - 1) }
    init(levels: Int = Self.levels) { self.levels = levels }
    private struct Key: Hashable { let font: CTFont; let glyph: CGGlyph }
    /// A placed glyph per key (nil: no ink, such as a space); whether it has an outline (vector text needs every inked one).
    private var cells: [Key: (glyph: AtlasGlyph?, outlined: Bool)] = [:]
    private var pending: [(font: CTFont, glyph: CGGlyph, cell: AtlasGlyph)] = []
    private var cursor = (x: 0, y: 0, shelf: 0, slice: 0)
    /// Glyphs placed so far.
    var glyphCount: Int { pending.count }

    /// The line's glyphs at `pixelHeight` with their positions from the line origin, and whether every inked glyph has an outline.
    mutating func layout(_ line: CTLine) -> (glyphs: [(cell: AtlasGlyph, position: CGPoint)], outlined: Bool) {
        var out: [(cell: AtlasGlyph, position: CGPoint)] = [], outlined = true
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0, let value = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] else { continue }
            let font = value as! CTFont
            var glyphs = [CGGlyph](repeating: 0, count: count), positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs); CTRunGetPositions(run, CFRange(), &positions)
            for i in 0..<count {
                let key = Key(font: font, glyph: glyphs[i])
                let entry = cells[key] ?? add(font, glyphs[i])
                cells[key] = entry
                outlined = outlined && entry.outlined
                if let cell = entry.glyph { out.append((cell, positions[i])) }
            }
        }
        return (out, outlined)
    }

    private mutating func add(_ font: CTFont, _ glyph: CGGlyph) -> (glyph: AtlasGlyph?, outlined: Bool) {
        var g = glyph, ink = CGRect.null
        CTFontGetBoundingRectsForGlyphs(font, .default, &g, &ink, 1)
        guard !ink.isNull, !ink.isEmpty, ink.width.isFinite, ink.height.isFinite else { return (nil, true) }
        let outlined = CTFontCreatePathForGlyph(font, glyph, nil) != nil
        // The ink margin scales with the tier (2 texels at the scene's 16-texel block, 8 at the overlay's 64) so it covers the same
        // share of a glyph on screen.
        let b = block, p = Self.page, m = Double(b / 8)
        let minX = floor(ink.minX) - m, minY = floor(ink.minY) - m
        let width = Int(ceil(ink.maxX) - minX + m), height = Int(ceil(ink.maxY) - minY + m)
        func up(_ n: Int) -> Int { (n + b - 1) / b * b }
        // ponytail: a glyph wider or taller than a page (none at 64 px) is left out.
        guard up(width) <= p, up(height) <= p else { return (nil, outlined) }
        if cursor.x + up(width) > p { cursor = (0, cursor.y + cursor.shelf + b, 0, cursor.slice) }
        if cursor.y + up(height) > p { cursor = (0, 0, 0, cursor.slice + 1) }
        let cell = AtlasGlyph(slice: cursor.slice, x: cursor.x, y: cursor.y, width: width, height: height, origin: CGPoint(x: minX, y: minY))
        cursor.x += up(width) + b; cursor.shelf = max(cursor.shelf, up(height))
        pending.append((font, glyph, cell))
        return (cell, outlined)
    }

    /// The slice the last placed glyph lies in (-1 without glyphs).
    var lastSlice: Int { pending.last?.cell.slice ?? -1 }
    /// Writes the glyphs placed from `start` on into `texture` (level 0, each cell rasterized alone, as `makeTexture` draws
    /// it): a shared atlas grows in place. The caller generates the mipmaps.
    func upload(from start: Int, into texture: MTLTexture) throws {
        for entry in pending.dropFirst(start) {
            let cell = entry.cell
            guard let context = CGContext(data: nil, width: cell.width, height: cell.height, bitsPerComponent: 8, bytesPerRow: cell.width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw PCBRenderError("Cannot rasterize the glyph atlas.") }
            context.setFillColor(gray: 1, alpha: 1)
            var glyph = entry.glyph, at = CGPoint(x: -cell.origin.x, y: -cell.origin.y)
            CTFontDrawGlyphs(entry.font, &glyph, &at, 1, context)
            guard let bytes = context.data else { throw PCBRenderError("Cannot read the glyph atlas.") }
            texture.replace(region: MTLRegionMake2D(cell.x, cell.y, cell.width, cell.height), mipmapLevel: 0, slice: cell.slice, withBytes: bytes, bytesPerRow: cell.width, bytesPerImage: cell.width * cell.height)
        }
    }

    /// The atlas texture (nil without glyphs): each slice rasterized on the CPU, then mip levels generated on `queue`.
    func makeTexture(device: MTLDevice, queue: MTLCommandQueue) throws -> MTLTexture? {
        guard let last = pending.last else { return nil }
        let p = Self.page, descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray; descriptor.pixelFormat = .r8Unorm
        descriptor.width = p; descriptor.height = p; descriptor.arrayLength = last.cell.slice + 1
        descriptor.mipmapLevelCount = levels; descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw PCBRenderError("Cannot allocate the glyph atlas.") }
        for slice in 0...last.cell.slice {
            try Task.checkCancellation()
            // White glyphs on black in a device-gray bitmap are their coverage; row 0 is the top, like the texture's.
            guard let context = CGContext(data: nil, width: p, height: p, bitsPerComponent: 8, bytesPerRow: p, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw PCBRenderError("Cannot rasterize the glyph atlas.") }
            context.setFillColor(gray: 1, alpha: 1)
            for entry in pending where entry.cell.slice == slice {
                var glyph = entry.glyph, at = CGPoint(x: Double(entry.cell.x) - entry.cell.origin.x, y: Double(p - entry.cell.y - entry.cell.height) - entry.cell.origin.y)
                CTFontDrawGlyphs(entry.font, &glyph, &at, 1, context)
            }
            guard let bytes = context.data else { throw PCBRenderError("Cannot read the glyph atlas.") }
            texture.replace(region: MTLRegionMake2D(0, 0, p, p), mipmapLevel: 0, slice: slice, withBytes: bytes, bytesPerRow: p, bytesPerImage: p * p)
        }
        guard let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else { throw PCBRenderError("Cannot build glyph atlas mipmaps.") }
        blit.generateMipmaps(for: texture); blit.endEncoding(); command.commit()
        return texture
    }
}

/// The overlay batches' glyph atlas, one per device (`MetalOverlayBatch`): grown in place as their texts bring new glyphs. Each
/// new cell is rasterized alone into free texels (no frame in flight samples them); a new slice copies the texture with one more
/// slice; the mipmaps are generated again on `queue` after the frames already committed, before the next one. Texts rasterize
/// at `overlayPixelHeight` (sharp up to about 192 px on screen; small ones minify through the extra levels) while the atlas
/// has fewer than `largeSlices` slices, then at the scene's 64 px.
/// ponytail: the 256 px tier stops at 4 slices (about 22 MB with mipmaps; a text started below it may finish past it), texts
/// laid out after that are soft above about 48 px again; per-text tiers or vector glyphs if a large dragged selection needs them.
@MainActor final class SharedGlyphAtlas {
    static let largeSlices = 4
    private(set) var builder = GlyphAtlasBuilder(levels: GlyphAtlasBuilder.overlayLevels)
    private(set) var texture: MTLTexture?
    private var uploaded = 0

    /// The pixel height the next text rasterizes at (`textLine`, `glyphInstances`).
    var pixelHeight: Double { builder.lastSlice + 1 < Self.largeSlices ? GlyphAtlasBuilder.overlayPixelHeight : GlyphAtlasBuilder.pixelHeight }
    func layout(_ line: CTLine) -> (glyphs: [(cell: AtlasGlyph, position: CGPoint)], outlined: Bool) { builder.layout(line) }

    /// Uploads the glyphs laid out since the last call; nothing to do when there are none.
    func flush(device: MTLDevice, queue: MTLCommandQueue) throws {
        guard builder.glyphCount > uploaded else { return }
        let slices = builder.lastSlice + 1, p = GlyphAtlasBuilder.page
        if texture.map({ $0.arrayLength < slices }) != false {
            let descriptor = MTLTextureDescriptor()
            descriptor.textureType = .type2DArray; descriptor.pixelFormat = .r8Unorm
            descriptor.width = p; descriptor.height = p; descriptor.arrayLength = slices
            descriptor.mipmapLevelCount = builder.levels; descriptor.usage = .shaderRead
            guard let grown = device.makeTexture(descriptor: descriptor) else { throw PCBRenderError("Cannot allocate the glyph atlas.") }
            if let old = texture {
                guard let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else { throw PCBRenderError("Cannot grow the glyph atlas.") }
                for slice in 0..<old.arrayLength {
                    blit.copy(from: old, sourceSlice: slice, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: p, height: p, depth: 1),
                              to: grown, destinationSlice: slice, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                }
                blit.endEncoding(); command.commit(); command.waitUntilCompleted()
            }
            texture = grown
        }
        guard let texture else { return }
        try builder.upload(from: uploaded, into: texture)
        uploaded = builder.glyphCount
        guard let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else { throw PCBRenderError("Cannot build glyph atlas mipmaps.") }
        blit.generateMipmaps(for: texture); blit.endEncoding(); command.commit()
    }
}
