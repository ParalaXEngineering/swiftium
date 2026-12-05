import Foundation
import Testing
import SwiftiumTestSupport

/// Source with comments and string literals blanked, so only real code is matched.
/// ponytail: a lexical approximation; regex literals (`#/.../#`, `/.../`) are not recognised, so `/*` inside one could hide a
/// later import. Today only `PcbImpedance.swift:302` uses one, without `/*`; teach the scanner regex literals if that changes.
func strippedCode(_ s: String) -> String {
    let c = Array(s), n = c.count
    var out = "", i = 0, depth = 0
    func at(_ k: Int, _ t: String) -> Bool { Array(t).enumerated().allSatisfy { k + $0.offset < n && c[k + $0.offset] == $0.element } }
    while i < n {
        if depth > 0 {
            if at(i, "/*") { depth += 1; i += 2 } else if at(i, "*/") { depth -= 1; i += 2; if depth == 0 { out += " " } } else { i += 1 }
        } else if at(i, "/*") { depth = 1; i += 2 }
        else if at(i, "//") { while i < n && c[i] != "\n" { i += 1 } }
        else if c[i] == "\"" || (c[i] == "#" && c[i...].prefix(while: { $0 == "#" }).count > 0 && c[(i + c[i...].prefix(while: { $0 == "#" }).count)...].first == "\"") {
            // string literal, plain or `#"..."#` raw with any number of #; newlines are always kept
            let h = String(repeating: "#", count: c[i...].prefix(while: { $0 == "#" }).count)
            i += h.count
            let multi = at(i, "\"\"\"")
            let close = (multi ? "\"\"\"" : "\"") + h
            i += multi ? 3 : 1
            while i < n && !at(i, close) {
                if c[i] == "\n" { if !multi { break }; out += "\n"; i += 1 }
                else if at(i, "\\" + h) { i += h.count + 1; if i < n, c[i] == "\n" { out += "\n" }; i += 1 }
                else { i += 1 }
            }
            if at(i, close) { i += close.count }
            out += "\"\""
        }
        else { out.append(c[i]); i += 1 }
    }
    return out
}

/// Module names imported by a Swift source (`#if canImport` and `@testable` count by module name only).
func importedModules(_ source: String) -> Set<String> {
    let pattern = try! NSRegularExpression(pattern: #"(?m)(?:^|;)\s*(?:@[^;\n\s]+\s+)*(?:(?:public|internal|package|private|fileprivate)\s+)?import\s+(?:(?:struct|enum|class|protocol|func|var|let|typealias)\s+)?([A-Za-z_][A-Za-z_0-9]*)"#)
    let code = strippedCode(source)
    let range = NSRange(code.startIndex..., in: code)
    return Set(pattern.matches(in: code, range: range).compactMap { Range($0.range(at: 1), in: code).map { String(code[$0]) } })
}

/// All .swift files under `root` (minus `excluding` subfolders); throws on enumeration errors. Empty when the root is absent.
func swiftSources(_ root: URL, excluding: [String] = []) throws -> [URL] {
    guard FileManager.default.fileExists(atPath: root.path) else { return [] }
    var failure: Error?
    let e = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, errorHandler: { _, err in failure = err; return false }))
    let skip = excluding.map { root.appending(path: $0).path + "/" }
    let files = e.compactMap { $0 as? URL }.filter { f in f.pathExtension == "swift" && !skip.contains { f.path.hasPrefix($0) } }
    if let failure { throw failure }
    return files
}

/// Today's imports per package source target. Ratchet: removing an import is fine; adding one fails.
/// Add to a list only with an owner-approved boundary change (see architecture.md).
private let allowedImports: [String: [String]] = [
    // Stage 2 Editor targets: the plan's UI-free list plus the Editor targets each depends on (never the CLI's).
    "SwiftiumEditor": ["CoreGraphics", "Foundation", "Observation", "os", "SwiftiumDerived", "SwiftiumModel", "SwiftiumSession", "Synchronization"],
    "SwiftiumEditorLibrary": ["CoreGraphics", "Foundation", "Observation", "os", "SwiftiumDerived", "SwiftiumEditor", "SwiftiumModel", "SwiftiumSession", "Synchronization"],
    "SwiftiumEditorPCB": ["CoreGraphics", "Foundation", "Observation", "SwiftiumDerived", "SwiftiumEditor", "SwiftiumModel", "SwiftiumSession", "Synchronization"],
    "SwiftiumEditorSchematic": ["CoreGraphics", "Foundation", "Observation", "SwiftiumDerived", "SwiftiumEditor", "SwiftiumModel", "SwiftiumSession", "Synchronization"],
    "SwiftiumEditorWorkspace": ["CoreGraphics", "Foundation", "Observation", "SwiftiumDerived", "SwiftiumEditor", "SwiftiumEditorLibrary", "SwiftiumEditorPCB", "SwiftiumEditorSchematic",
                                "SwiftiumModel", "SwiftiumSession", "Synchronization"],
    "SwiftiumFileIO": ["CryptoKit", "Darwin", "Dispatch", "Foundation", "Synchronization"],
    "AltiumContainer": ["Foundation", "SwiftiumFileIO"],
    "AltiumFormats": ["AltiumContainer", "Compression", "CryptoKit", "Foundation", "SwiftiumFileIO", "SwiftiumModel", "SwiftiumSQLite", "SwiftiumZlib", "Synchronization"],
    "swiftium": ["AltiumContainer", "AltiumFormats", "CoreGraphics", "CoreText", "Darwin", "Foundation", "Metal", "PDFKit", "SwiftiumBench", "SwiftiumDerived", "SwiftiumModel", "SwiftiumRender", "SwiftiumSession", "SwiftiumSTEP", "Synchronization"],
    "SwiftiumBench": ["CryptoKit", "Darwin", "Foundation"],
    "SwiftiumClipper": [],
    "SwiftiumDerived": ["CoreGraphics", "CoreText", "CryptoKit", "Foundation", "ImageIO", "SwiftiumClipper", "SwiftiumEarcut", "SwiftiumGeometry", "SwiftiumModel", "Synchronization", "simd"],
    "SwiftiumEarcut": [],
    "SwiftiumGeometry": [],
    "SwiftiumModel": ["CoreGraphics", "Foundation", "ImageIO", "Synchronization"],
    // Quick Look rendering: no Metal, no Session (the extensions stay small).
    "SwiftiumPreview": ["AltiumContainer", "AltiumFormats", "CoreGraphics", "Foundation", "SwiftiumDerived", "SwiftiumModel", "SwiftiumRender"],
    "SwiftiumRender": ["CoreGraphics", "CoreText", "Foundation", "ImageIO", "Metal", "QuartzCore", "SwiftiumDerived", "SwiftiumModel", "Synchronization", "UniformTypeIdentifiers", "simd"],
    "SwiftiumSession": ["AltiumContainer", "AltiumFormats", "CoreText", "CryptoKit", "Darwin", "Dispatch", "Foundation", "SwiftiumDerived", "SwiftiumFileIO", "SwiftiumModel", "SwiftiumSQL", "Synchronization"],
    // L7 supplier credentials use the Keychain; Security stays scoped to this folder.
    "SwiftiumSession/Suppliers": ["Foundation", "Security", "Synchronization"],
    "SwiftiumSQL": ["Foundation", "Network", "Security"],
    "SwiftiumSQLite": [],
    "SwiftiumSTEP": ["CryptoKit", "Foundation", "SwiftiumDerived", "SwiftiumModel", "SwiftiumOCCT", "Synchronization", "simd"],
    "SwiftiumTestSupport": ["AltiumFormats", "Darwin", "Dispatch", "Foundation", "Network", "SwiftiumModel", "SwiftiumSQLite", "Synchronization", "Testing"],
    "SwiftiumZlib": [],
]

@Test func importRecognizerHandlesDecorations() {
    #expect(importedModules("@testable import Foo\n#if canImport(Bar)\nimport Bar\n#endif\nimport Foundation; @preconcurrency public import Baz\nimport struct Qux.Thing") == ["Foo", "Bar", "Foundation", "Baz", "Qux"])
}

@Test func importRecognizerIgnoresCommentsAndStrings() {
    #expect(importedModules("let s = #\"say \"hello\"#\nimport SwiftUI") == ["SwiftUI"])
    #expect(importedModules("let s = ##\"\"\"\nimport UIKit \"\"# \n\"\"\"##\nimport AppKit") == ["AppKit"])
    #expect(importedModules("import /* x */ SwiftUI") == ["SwiftUI"])
    #expect(importedModules("/* import SwiftUI */\n// import AppKit\nlet s = \"\"\"\nimport UIKit\n\"\"\"\nimport Foundation") == ["Foundation"])
}

private let cTargets: Set<String> = ["SwiftiumClipper", "SwiftiumEarcut", "SwiftiumSQLite", "SwiftiumZlib"]

@Test func packageSourcesGainNoNewImports() throws {
    let sources = Corpus.package.appending(path: "Sources")
    for (target, allowed) in allowedImports.sorted(by: { $0.key < $1.key }) {
        let excluding = allowedImports.keys.filter { $0.hasPrefix(target + "/") }.map { String($0.dropFirst(target.count + 1)) }
        let files = try swiftSources(sources.appending(path: target), excluding: excluding)
        if cTargets.contains(target) {
            #expect(files.isEmpty, "\(target) is a C target but has Swift files; list its imports")
        } else {
            #expect(!files.isEmpty, "\(target) has no Swift files; the allow-list entry is stale or the path is wrong")
        }
        for file in files {
            let extra = importedModules(try String(contentsOf: file, encoding: .utf8)).subtracting(allowed)
            #expect(extra.isEmpty, "\(target)/\(file.lastPathComponent) gained import \(extra.sorted().joined(separator: ", ")); not in the allow-list in ImportRatchetTests.swift")
        }
    }
    // Targets with a custom path in Package.swift are listed by hand; add an entry when Package.swift gains one.
    // A source directory with Swift files and no entry escapes the ratchet.
    for dir in try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil) where dir.hasDirectoryPath {
        let hasSwift = try !swiftSources(dir).isEmpty
        #expect(allowedImports[dir.lastPathComponent] != nil || !hasSwift, "Sources/\(dir.lastPathComponent) has Swift files but no entry in the import allow-list")
    }
}
