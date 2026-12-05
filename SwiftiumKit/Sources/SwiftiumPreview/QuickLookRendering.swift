import AltiumContainer
import AltiumFormats
import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender

/// Finder thumbnails and Quick Look previews of every Swiftium document with the CoreGraphics renderer (the Quick Look
/// extensions link this, never Metal). Schematic: the sheet page; PCB: the board's scene, as `swiftium render --backend cg`;
/// libraries: their first items as the library viewer draws them; projects: their board (else first sheet). DbLib, OutJob and
/// BomDoc have a text page only (`QuickLookPages`).
public enum QuickLookRendering {
    /// Larger files are refused: Quick Look gives an extension a few seconds and little memory.
    public static let maximumBytes = 15_000_000
    /// A library preview draws at most this many items (all embedded libraries together).
    public static let maximumItems = 24

    /// The space-bar preview: one vector page (sheets, boards) or an HTML page whose `cid:<key>` images are `images` (PNG).
    public enum Preview: Sendable {
        case pdf(Data)
        case html(String, images: [String: Data])
    }

    /// A thumbnail at most `width` x `height` pixels, with the drawing's aspect.
    public static func thumbnail(_ url: URL, width: Int, height: Int) async throws -> CGImage {
        let drawing = try await drawing(url), fit = try fit(drawing, width: width, height: height, name: url.lastPathComponent)
        return try CoreGraphicsPCBRenderer.image(scene: drawing.scene, view: fit.view, width: fit.width, height: fit.height, style: drawing.style)
    }

    /// One vector PDF page: the schematic sheet at its size, or the PCB at 1:1.
    public static func pdf(_ url: URL) async throws -> Data {
        let drawing = try await drawing(url)
        if let sheet = drawing.sheet {
            return try CoreGraphicsPCBRenderer.pdf(pages: [.init(name: url.lastPathComponent, width: sheet.width, height: sheet.height, scene: drawing.scene)])
        }
        let page = try CoreGraphicsPCBRenderer.vectorPage(fitting: drawing.bounds, view: PCBViewState())
        return try CoreGraphicsPCBRenderer.vector(.pdf, scene: drawing.scene, view: page.view, width: page.width, height: page.height, style: drawing.style)
    }

    public static func preview(_ url: URL) async throws -> Preview {
        try checkSize(url)
        switch url.pathExtension.lowercased() {
        case "schdoc", "pcbdoc": return .pdf(try await pdf(url))
        case "schlib", "pcblib", "intlib":
            var images: [String: Data] = [:]
            let libraries = try await libraryItems(url, limit: maximumItems)
            // Cells grow with the panel: sharper pictures, large for a lone item.
            let side = libraries.count == 1 && libraries[0].items.count == 1 ? 1200 : 480
            for (l, library) in libraries.enumerated() {
                for (i, item) in library.items.enumerated() {
                    guard let drawing = item.drawing, let fit = try? fit(drawing, width: side, height: side, name: item.name) else { continue }
                    images["\(l)-\(i)"] = try? CoreGraphicsPCBRenderer.png(scene: drawing.scene, view: fit.view, width: fit.width, height: fit.height, style: drawing.style)
                }
            }
            return .html(QuickLookPages.library(url.lastPathComponent, libraries.map { ($0.path, $0.kind, $0.count, $0.items.map(\.name)) }, images: Set(images.keys)), images: images)
        case "prjpcb":
            let references = try ProjectDocument(contentsOf: url).resolveDocuments(relativeTo: url.deletingLastPathComponent())
            var images: [String: Data] = [:]
            if let shown = shownDocument(references), let drawing = try? await drawing(shown),
               let fit = try? fit(drawing, width: 1600, height: 1200, name: shown.lastPathComponent) {
                images["drawing"] = try? CoreGraphicsPCBRenderer.png(scene: drawing.scene, view: fit.view, width: fit.width, height: fit.height, style: drawing.style)
            }
            return .html(QuickLookPages.project(url.deletingPathExtension().lastPathComponent, references, drawing: images["drawing"] != nil), images: images)
        case "dblib": return .html(try QuickLookPages.dbLib(url), images: [:])
        case "outjob": return .html(try QuickLookPages.outJob(url), images: [:])
        case "bomdoc": return .html(try QuickLookPages.bomDoc(url), images: [:])
        default: throw PCBRenderError("No Quick Look preview for .\(url.pathExtension) files.")
        }
    }

    struct Drawing {
        var scene: PCBScene
        var bounds: SceneBounds
        var style: PCBRenderStyle
        var sheet: (width: Int64, height: Int64)?
    }

    static func checkSize(_ url: URL) throws {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= maximumBytes else { throw PCBRenderError("\(url.lastPathComponent) is over \(maximumBytes / 1_000_000) MB: no preview.") }
    }

    /// `drawing` fitted in `width` x `height` pixels with its aspect.
    static func fit(_ drawing: Drawing, width: Int, height: Int, name: String) throws -> (view: PCBViewState, width: Int, height: Int) {
        let scale = min(Double(width) / drawing.bounds.width, Double(height) / drawing.bounds.height)
        // A zero-size drawing (one point object) has no aspect: Finder keeps its default icon.
        guard scale.isFinite, scale > 0 else { throw PCBRenderError("\(name) has a zero-size drawing: no thumbnail.") }
        let w = max(1, Int(drawing.bounds.width * scale)), h = max(1, Int(drawing.bounds.height * scale))
        var view = PCBViewState(); view.fit(drawing.bounds, width: Double(w), height: Double(h))
        return (view, w, h)
    }

    static func drawing(_ url: URL) async throws -> Drawing {
        try checkSize(url)
        switch url.pathExtension.lowercased() {
        case "schdoc":
            let schematic = try SchematicDocument(contentsOf: url).schematic
            let scene = SchematicSceneBuilder.build(schematic, sourceName: url.lastPathComponent)
            guard let node = schematic.drawingOrder.compactMap({ schematic.nodes[$0] }).first(where: { $0.record == .sheet }),
                  case let .sheet(width, height, _) = node.content, width > 0, height > 0 else { throw PCBRenderError("Invalid schematic page size.") }
            var style = PCBRenderStyle(); style.background = .init(1, 1, 1, 1)
            return Drawing(scene: scene, bounds: .init(minX: 0, minY: 0, maxX: Double(width), maxY: Double(height)), style: style, sheet: (width, height))
        case "pcbdoc":
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            let board = ContainerKind(identifying: data.prefix(8)) == .cfb ? try await PcbDocument(data: data).board : try AsciiPcbDocument(data: data).board
            // ponytail: stored pour regions are drawn as saved; no repour, no 3D. Skip pours if large boards time out.
            let scene = PCBScene(board, triangulates: false, text: .init(boardName: url.lastPathComponent))
            guard !scene.bounds.isEmpty else { throw PCBRenderError("Empty board.") }
            return Drawing(scene: scene, bounds: scene.bounds, style: PCBRenderStyle(), sheet: nil)
        case "schlib", "pcblib", "intlib":
            // ponytail: the first drawable of the first 4 items; a library starting with more empty items keeps the default icon.
            guard let drawing = try await libraryItems(url, limit: 4).lazy.flatMap(\.items).compactMap(\.drawing).first else {
                throw PCBRenderError("\(url.lastPathComponent) has no drawable item.")
            }
            return drawing
        case "prjpcb":
            let references = try ProjectDocument(contentsOf: url).resolveDocuments(relativeTo: url.deletingLastPathComponent())
            guard let shown = shownDocument(references) else { throw PCBRenderError("\(url.lastPathComponent) has no board or sheet next to it.") }
            return try await drawing(shown)
        default: throw PCBRenderError("No Quick Look rendering for .\(url.pathExtension) files.")
        }
    }

    /// A project's first found PcbDoc, else its first found SchDoc.
    static func shownDocument(_ references: [ProjectReference]) -> URL? {
        for kind in ["pcbdoc", "schdoc"] {
            if let path = references.first(where: { $0.kind == kind && $0.status == .found })?.candidates.first { return URL(filePath: path) }
        }
        return nil
    }

    struct LibraryItems {
        var path: String
        var kind: EditableLibrary.Kind
        var count: Int
        var items: [(name: String, drawing: Drawing?)]
    }

    /// Each SchLib/PcbLib of `url` (itself, or an IntLib's embedded ones, symbols first) with its item count and its first
    /// items (`limit` in all), each drawn as the library viewer draws it (nil: the item does not draw).
    static func libraryItems(_ url: URL, limit: Int) async throws -> [LibraryItems] {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        var sources: [(path: String, kind: EditableLibrary.Kind, data: Data, source: URL?)] = []
        switch url.pathExtension.lowercased() {
        case "schlib": sources = [(url.lastPathComponent, .schematic, data, url)]
        case "pcblib": sources = [(url.lastPathComponent, .pcb, data, url)]
        default:
            let library = try IntegratedLibrary(data: data)
            var remaining = maximumBytes
            for kind in ["schlib", "pcblib"] {
                for path in library.embeddedPaths where URL(filePath: path).pathExtension.lowercased() == kind && remaining > 0 {
                    // An embedded library over the remaining budget is left out, as a file over `maximumBytes` is.
                    guard let bytes = try? library.embeddedData(at: path, maximumBytes: remaining) else { continue }
                    remaining -= bytes.count
                    sources.append((path, kind == "schlib" ? .schematic : .pcb, bytes, nil))
                }
            }
        }
        var result: [LibraryItems] = [], remaining = limit
        for source in sources {
            let archive = try await EditableLibraryArchive(data: source.data, kind: source.kind, sourceURL: source.source, loading: .names)
            var entry = LibraryItems(path: source.path, kind: source.kind, count: archive.original.order.count, items: [])
            for id in archive.original.order.prefix(max(0, remaining)) {
                try Task.checkCancellation()
                let item = try await archive.loadedItem(id)
                entry.items.append((item.name, drawing(item)))
            }
            remaining -= entry.items.count
            result.append(entry)
        }
        return result
    }

    static func drawing(_ item: EditableLibraryItem) -> Drawing? {
        guard let scene = try? LibraryScene.build(item), !scene.bounds.isEmpty else { return nil }
        var style = PCBRenderStyle()
        if item.schematic != nil { style.background = .init(1, 1, 1, 1) }
        return Drawing(scene: scene, bounds: scene.bounds, style: style, sheet: nil)
    }
}
