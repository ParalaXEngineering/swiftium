import SwiftUI
import ImageIO
import SwiftiumEditor
import SwiftiumEditorLibrary

/// One catalog cell as the Records table and the Place Part table draw it: text, link, picture, supplier with its icon.
/// `documentIcon`: a link leads with its document kind's icon (the Documents cell).
struct CatalogCellContent: View {
    let content: CatalogTableColumn.Content
    var documentIcon = false
    /// A tooltip that replaces the content's own (a folded cell shows every entry).
    var help: String? = nil
    var body: some View {
        switch content {
        case let .link(label, url):
            HStack(spacing: 4) {
                if documentIcon { DocumentIcon(kind: .of(label: label, url: url)) }
                Link(label, destination: url).lineLimit(1)
            }.help(help ?? url.absoluteString)
        case let .image(label, url):
            // The picture in the row's height; the link text while it loads or if it fails.
            Link(destination: url) { CachedImage(url: url, label: label).frame(height: 40) }.help(help ?? url.absoluteString)
        case let .supplier(name, part):
            // A known logo stands for the name; an unknown supplier keeps its name beside the generic icon.
            let known = SupplierIcon.asset(for: name) != nil, full = part.isEmpty ? name : name + " " + part
            let entry = HStack(spacing: 4) {
                Image(SupplierIcon.asset(for: name) ?? "sw.supplier").accessibilityHidden(true)
                Text(known ? (part.isEmpty ? name : part) : part.isEmpty ? name : name + " · " + part)
            }.lineLimit(1).accessibilityElement(children: .ignore).accessibilityLabel(full)
            // Owner 2026-11-15: the entry opens the supplier's page for the part when the supplier has a known search.
            if let url = SupplierIcon.productURL(supplier: name, part: part) {
                Link(destination: url) { entry }.help(help ?? url.absoluteString)
            } else {
                entry.help(help ?? full)
            }
        case let .text(shown): Text(shown).lineLimit(1).help(help ?? shown)
        }
    }
}

/// A Documents entry's icon: datasheet, environment, drawing, or a page with the file extension beside it.
private struct DocumentIcon: View {
    let kind: CatalogTableColumn.DocumentKind
    var body: some View {
        HStack(spacing: 1) {
            Image(systemName: kind.systemImage).frame(width: 14)
            if case let .file(ext?) = kind { Text(ext).font(.system(size: 8, weight: .semibold)) }
        }.foregroundStyle(.secondary).accessibilityHidden(true)
    }
}

/// A folded Suppliers / Documents table cell on one line (plan A3): its first entry and "+n", every entry in the tooltip; one
/// accessibility element ("Suppliers: DigiKey 296-..., Mouser 595-...").
struct CatalogFoldedLine: View {
    let title: String
    let cell: CatalogDisplayCell
    var body: some View {
        HStack(spacing: 4) {
            CatalogCellContent(content: cell.content, documentIcon: true, help: cell.more > 0 ? cell.help : nil)
            if cell.more > 0 { Text("+\(cell.more)").foregroundStyle(.secondary).fixedSize().help(cell.help) }
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore).accessibilityLabel(title + ": " + cell.help.replacingOccurrences(of: "\n", with: ", "))
    }
}

/// A folded Suppliers / Documents cell: its contents one below the other, one accessibility element ("Suppliers: DigiKey 296-..., Mouser 595-...").
struct CatalogFoldedCell: View {
    let title: String
    let contents: [CatalogTableColumn.Content]
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(contents.enumerated()), id: \.offset) { _, content in CatalogCellContent(content: content, documentIcon: true) }
        }.accessibilityElement(children: .ignore).accessibilityLabel(title + ": " + contents.map(\.spoken).joined(separator: ", "))
    }
}

/// A picture cell: loaded once per URL and kept in memory (`AsyncImage` loads again each time a scrolled row reappears).
private struct CachedImage: View {
    let url: URL, label: String
    @State private var image: CGImage?
    private static let cache = NSCache<NSURL, CGImage>()
    var body: some View {
        Group {
            if let image = image ?? Self.cache.object(forKey: url as NSURL) { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            else { Text(label).lineLimit(1) }
        }
        .task(id: url) {
            guard Self.cache.object(forKey: url as NSURL) == nil, let (data, _) = try? await URLSession.shared.data(from: url),
                  let source = CGImageSourceCreateWithData(data as CFData, nil), let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
            Self.cache.setObject(decoded, forKey: url as NSURL)
            image = decoded
        }
    }
}
