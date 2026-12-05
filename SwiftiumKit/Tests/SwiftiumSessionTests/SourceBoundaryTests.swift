import Foundation
import Testing
import SwiftiumTestSupport

#if os(macOS)
private func importsFormats(_ source: String) throws -> Bool {
    let formatImport = try NSRegularExpression(pattern: #"(?m)(?:^|;)\s*(?:@[^;\n]+\s+)?(?:(?:public|internal|package|private|fileprivate)\s+)?import\s+(?:(?:struct|enum|class|protocol|func|var|let|typealias)\s+)?AltiumFormats\b"#)
    return formatImport.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) != nil
}
@Test(arguments: ["import AltiumFormats", "import Foundation; import AltiumFormats", "import Foundation; @preconcurrency import AltiumFormats", "import Foundation; import struct AltiumFormats.LibraryItem"])
func appSourceBoundaryRecognizesForbiddenImports(source: String) throws { #expect(try importsFormats(source)) }
@Test func appSourceDoesNotImportFormatsOrReexportModules() throws {
    let root = Corpus.repo.appending(path: "Swiftium")
    let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))

    for case let file as URL in files where file.pathExtension == "swift" {
        let source = try String(contentsOf: file, encoding: .utf8)
        #expect(!source.contains("@_exported"), "App source must not re-export modules: \(file.lastPathComponent)")
        #expect(try !importsFormats(source), "App source must read formats through Session APIs: \(file.lastPathComponent)")
    }
}

private let editorAllowed: Set<String> = ["Foundation", "Observation", "Synchronization", "CoreGraphics", "os", "SwiftiumModel", "SwiftiumDerived", "SwiftiumSession"]
private let editorModules = ["SwiftiumEditor", "SwiftiumEditorLibrary", "SwiftiumEditorSchematic", "SwiftiumEditorPCB", "SwiftiumEditorWorkspace"]

/// Stage 2 rule: the Editor targets import only the allow-list and one another (no SwiftUI, AppKit, UIKit, Metal, MetalKit,
/// QuartzCore, AltiumFormats, SwiftiumRender; which Editor target may use which is the import ratchet's); the CLI imports none.
@Test func editorImportsStayUIFreeAndCLIAvoidsEditor() throws {
    let sources = Corpus.package.appending(path: "Sources")
    let rules: [(dir: String, bad: (Set<String>) -> Set<String>)] = editorModules.map { dir in (dir, { $0.subtracting(editorAllowed).subtracting(editorModules) }) }
        + [("swiftium", { $0.intersection(editorModules) })]
    for rule in rules {
        let files = try swiftSources(sources.appending(path: rule.dir))
        #expect(!files.isEmpty, "\(rule.dir) has no Swift files; the path is wrong")
        for file in files {
            let bad = rule.bad(importedModules(try String(contentsOf: file, encoding: .utf8)))
            #expect(bad.isEmpty, "\(rule.dir)/\(file.lastPathComponent) imports \(bad.sorted().joined(separator: ", ")), which the Stage 2 rule forbids")
        }
    }
}

#endif
