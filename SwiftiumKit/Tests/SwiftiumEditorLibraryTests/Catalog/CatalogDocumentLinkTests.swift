import Foundation
import SwiftiumEditor
import SwiftiumSession
import Testing
@testable import SwiftiumEditorLibrary

/// DF-977: a document link opens a file inside the catalog's granted folders whatever shape Altium on Windows saved it in; web links stay web;
/// a missing file or a file outside every root is not found.
@Test func documentLinkResolvesWindowsAndMacFileLinksInsideTheRoots() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let lib = base.appending(path: "Lib"), libraryRoot = base.appending(path: "Root"), outside = base.appending(path: "Outside")
    for folder in [lib.appending(path: "Datasheets"), libraryRoot.appending(path: "Datasheets"), outside] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    try Data().write(to: lib.appending(path: "Parts.DbLib"))
    let sheet = lib.appending(path: "Datasheets/x y.pdf")
    try Data().write(to: sheet)
    try Data().write(to: libraryRoot.appending(path: "Datasheets/r.pdf"))
    try Data().write(to: outside.appending(path: "o.pdf"))
    let roots = [lib, libraryRoot]
    let exists: (URL) -> Bool = { url in
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) && !folder.boolValue
    }
    func resolved(_ value: String) -> String? {
        if case let .file(url) = CatalogDocumentLink.target(value, roots: roots, exists: exists) { return url.standardizedFileURL.path }
        return nil
    }
    let want = sheet.standardizedFileURL.path
    for link in ["file:///C:/Lib/Datasheets/x%20y.pdf", "file://server/share/Datasheets/x%20y.pdf", "C:\\Lib\\Datasheets\\x y.pdf",
                 "\\\\server\\share\\Datasheets\\x y.pdf", "Datasheets\\x y.pdf", "  Datasheets/x%20y.pdf ", "file://" + sheet.path.replacingOccurrences(of: " ", with: "%20"),
                 sheet.path, "file://localhost" + sheet.path, "D:\\Other\\..\\Datasheets\\.\\x y.pdf"] {
        #expect(resolved(link) == want, "\(link)")
    }
    // The library root is the second root; the suffix goes down to the bare name, but no subfolder the link does not name is searched.
    #expect(resolved("C:\\Lib\\Datasheets\\r.pdf") == libraryRoot.appending(path: "Datasheets/r.pdf").standardizedFileURL.path)
    try Data().write(to: libraryRoot.appending(path: "top.pdf"))
    #expect(resolved("Z:\\Far\\Away\\top.pdf") == libraryRoot.appending(path: "top.pdf").standardizedFileURL.path)
    #expect(resolved("x y.pdf") == nil)
    #expect(CatalogDocumentLink.target("https://example.com/x.pdf", roots: roots, exists: exists) == .web(URL(string: "https://example.com/x.pdf")!))
    #expect(CatalogDocumentLink.target("mailto:a@b.c", roots: roots, exists: exists) == .web(URL(string: "mailto:a@b.c")!))
    #expect(CatalogDocumentLink.target("C:\\Lib\\Datasheets\\missing.pdf", roots: roots, exists: exists) == .notFound("C:\\Lib\\Datasheets\\missing.pdf"))
    // An existing absolute file outside every root, and a `..` climb out of a root, are not found.
    let far = outside.appending(path: "o.pdf").path
    #expect(CatalogDocumentLink.target(far, roots: roots, exists: exists) == .notFound(far))
    #expect(CatalogDocumentLink.target("../Outside/o.pdf", roots: roots, exists: exists) == .notFound("../Outside/o.pdf"))
    #expect(CatalogDocumentLink.target("", roots: roots, exists: exists) == .notFound(""))
}

/// The roots: the DbLib's folder first, duplicates dropped.
@MainActor @Test func documentRootsStartAtTheCatalogFolder() {
    let dbLib = URL(filePath: "/tmp/df977/Lib/Parts.DbLib")
    let model = CatalogViewModel(url: dbLib, backingCatalog: URL(filePath: "/tmp/df977/Lib/catalog.sqlite"), store: DocumentStore(), scopes: SecurityScopes())
    #expect(model.documentRoots.map(\.path) == ["/tmp/df977/Lib"])
}
