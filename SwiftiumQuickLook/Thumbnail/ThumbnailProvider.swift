import CoreGraphics
import Foundation
import QuickLookThumbnailing
import SwiftiumPreview

/// Finder icons of sheets, boards, libraries (first item) and projects (board, else first sheet), drawn by the CoreGraphics renderer.
final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(for request: QLFileThumbnailRequest, _ handler: @escaping (QLThumbnailReply?, (any Error)?) -> Void) {
        let url = request.fileURL, box = request.maximumSize, scale = request.scale
        // Quick Look calls the handler once from any thread.
        nonisolated(unsafe) let handler = handler
        Task {
            do {
                let image = try await QuickLookRendering.thumbnail(url, width: Int(box.width * scale), height: Int(box.height * scale))
                let size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
                handler(QLThumbnailReply(contextSize: size) { context in
                    context.draw(image, in: CGRect(origin: .zero, size: size)); return true
                }, nil)
            } catch { handler(nil, error) }
        }
    }
}
