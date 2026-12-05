import CoreGraphics
import Foundation
import QuickLookUI
import SwiftiumPreview
import UniformTypeIdentifiers

/// Quick Look (space bar) of every Swiftium document: a vector PDF page of a sheet or board, or an HTML page (library items,
/// project documents, DbLib/OutJob/BomDoc summaries) whose drawings are PNG attachments.
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        switch try await QuickLookRendering.preview(request.fileURL) {
        case let .pdf(pdf):
            return QLPreviewReply(dataOfContentType: .pdf, contentSize: CGSize(width: 1200, height: 900)) { _ in pdf }
        case let .html(html, images):
            return QLPreviewReply(dataOfContentType: .html, contentSize: CGSize(width: 1200, height: 900)) { reply in
                reply.stringEncoding = .utf8
                reply.attachments = images.mapValues { QLPreviewReplyAttachment(data: $0, contentType: .png) }
                return Data(html.utf8)
            }
        }
    }
}
