import Foundation

/// A component's document link (Datasheet, ComponentLink, a supplier's suggestion) resolved for opening (DF-977 closed). A web link
/// (any scheme but `file:`) opens as is; a file link opens only as a file inside one of the catalog's granted folders (`CatalogViewModel.documentRoots`).
/// The owner's DbLibs come from Altium on Windows, so a link may be `file:///C:/Lib/x.pdf`, `file://server/share/x.pdf`, `C:\Lib\x.pdf`,
/// `\\server\share\x.pdf`, a relative `Datasheets\x.pdf` or a Mac path.
public enum CatalogDocumentLink {
    public enum Target: Equatable, Sendable {
        case web(URL)
        case file(URL)
        /// The link names a file no granted folder holds (the trimmed link text).
        case notFound(String)
    }

    /// Longest trailing path suffix tried against each root.
    static let maxComponents = 12

    /// An absolute Mac path that exists under a root is used as is; otherwise the path's trailing components (drive letter, UNC server and share,
    /// `.` and anything up to the last `..` dropped) are tried under each root, the longest suffix first (roots in order) down to the bare file name.
    /// ponytail: no recursive search; a file outside every granted folder is `.notFound` (the user grants the folder in Libraries).
    public static func target(_ value: String, roots: [URL], exists: (URL) -> Bool) -> Target {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: text), let scheme = url.scheme, scheme.count > 1, scheme.lowercased() != "file" { return .web(url) }
        var path = text
        if path.lowercased().hasPrefix("file:") {
            path = String(path.dropFirst(5))
            if path.lowercased().hasPrefix("//localhost/") { path = String(path.dropFirst(11)) }
        }
        path = path.removingPercentEncoding ?? path
        let unc = (path.hasPrefix("//") || path.hasPrefix("\\\\")) && !path.hasPrefix("///")
        var parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
        if unc { parts = Array(parts.dropFirst(2)) }
        let drive = parts.first.map { $0.count == 2 && $0.hasSuffix(":") && $0.first?.isLetter == true } ?? false
        if drive { parts.removeFirst() }
        if !unc, !drive, path.hasPrefix("/"), !parts.contains("..") {
            let file = URL(filePath: "/" + parts.joined(separator: "/")).standardizedFileURL
            if exists(file), roots.contains(where: { file.path.hasPrefix($0.standardizedFileURL.path + "/") }) { return .file(file) }
        }
        if let up = parts.lastIndex(of: "..") { parts.removeFirst(up + 1) }
        parts.removeAll { $0 == "." }
        for count in stride(from: min(parts.count, maxComponents), through: 1, by: -1) {
            let suffix = parts.suffix(count).joined(separator: "/")
            for root in roots {
                let candidate = root.appending(path: suffix)
                if exists(candidate) { return .file(candidate) }
            }
        }
        return .notFound(text)
    }
}
