import CoreGraphics
import Foundation
import Synchronization
import SwiftiumDerived

/// One entry of the ambiguous-pick chooser (editor-ux B7): its label and what choosing it selects. PCB entries also carry
/// their kind icon, a thumbnail and a live board highlight.
public struct PickChoice: Sendable {
    public let title: String
    public let select: @MainActor () -> Void
    public var icon: String?
    /// The object cropped from the board's scene with a margin, rendered off the main actor when its row is shown.
    public var thumbnail: (@Sendable () async -> CGImage?)?
    /// Shows this object highlighted on the canvas (true) while its row is hovered or keyed to, or removes the highlight (false).
    public var highlight: (@MainActor (Bool) -> Void)?

    public init(title: String, select: @escaping @MainActor () -> Void, icon: String? = nil,
                thumbnail: (@Sendable () async -> CGImage?)? = nil, highlight: (@MainActor (Bool) -> Void)? = nil) {
        self.title = title; self.select = select; self.icon = icon; self.thumbnail = thumbnail; self.highlight = highlight
    }

    /// The title's first part ("Pad U6-1") and the rest ("GND · Top Layer").
    public var name: String { title.components(separatedBy: " · ").first ?? title }
    public var detail: String? { let parts = title.components(separatedBy: " · ").dropFirst(); return parts.isEmpty ? nil : parts.joined(separator: " · ") }
    /// Kind, name and layer, as VoiceOver reads the row.
    public var accessibilityLabel: String { title.replacingOccurrences(of: " · ", with: ", ") }
    /// Rows are 56 points tall; thumbnails render at 2x.
    public static let thumbnailPixels = 112

    /// Sheet and schematic library rows' thumbnails (editor-ux F5): the scene objects of `lit` drawn over the rest of the scene
    /// faded toward `paper`, framed on their bounds, `pixels` square; installed by the app at launch (`NetProbeRenderer`, as
    /// `PcbViewer.thumbnails`). Nil: rows have no thumbnail. Off the main actor.
    @MainActor public static var sheetThumbnails: (@Sendable (PCBScene, Set<SceneIdentity>, SceneColor, Int) -> CGImage?)?

    /// The row thumbnail of a sheet or schematic library object: the objects `lit` gives (worked out with the render, off the main
    /// actor) over `scene`, rendered when its row shows.
    @MainActor public static func sheetThumbnail(_ scene: PCBScene, paper: SceneColor, lit: @escaping @Sendable () -> Set<SceneIdentity>) -> (@Sendable () async -> CGImage?)? {
        guard let draw = sheetThumbnails else { return nil }
        return { await PickThumbnails.shared.render { let objects = lit(); return objects.isEmpty ? nil : draw(scene, objects, paper, thumbnailPixels) } }
    }
}

/// Chooser thumbnails render one at a time off the main actor; a row closed or scrolled away before its turn (its task
/// cancelled) renders nothing. ponytail: one serial queue for every canvas; a few workers if long lists feel slow.
public actor PickThumbnails {
    public static let shared = PickThumbnails()
    public func render(_ work: @Sendable () -> CGImage?) -> CGImage? { Task.isCancelled ? nil : work() }
}

/// Rendered chooser thumbnails of one scene, by what each depends on (objects, layer, palette, flip, pixels). The owner drops
/// the cache with its scene, so reopening the chooser on the same spot renders nothing new. `renders` counts cache misses.
/// ponytail: cleared wholesale past `limit` entries; an LRU if one scene's choosers outgrow it.
public final class ThumbnailCache<Key: Hashable & Sendable>: Sendable {
    private let state = Mutex<(images: [Key: CGImage], renders: Int)>(([:], 0))
    private let limit = 64
    public init() {}
    public var renders: Int { state.withLock { $0.renders } }
    public func image(for key: Key, render: () -> CGImage?) -> CGImage? {
        if let hit = state.withLock({ $0.images[key] }) { return hit }
        guard let image = render() else { return nil }
        state.withLock { s in
            s.renders += 1
            if s.images.count >= limit { s.images.removeAll() }
            s.images[key] = image
        }
        return image
    }
}
