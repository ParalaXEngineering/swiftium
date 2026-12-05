import Foundation
import Testing

/// Access to the local sample corpus and Altium reference exports (dev plan 2.7).
/// Everything below the resources folder (`Corpus.resources`) is uncommitted data; tests must cope with missing files.
public enum Corpus {
    /// The repository root.
    public static let repo = ancestor(containing: "AGENTS.md")

    /// The Swift package root, which may be inside the repository.
    public static let package = ancestor(containing: "Package.swift")

    private static func ancestor(containing marker: String) -> URL {
        var folder = URL(filePath: #filePath).deletingLastPathComponent()
        while true {
            if FileManager.default.fileExists(atPath: folder.appending(path: marker).path) { return folder }
            let parent = folder.deletingLastPathComponent()
            precondition(parent != folder, "No ancestor contains \(marker) from \(#filePath)")
            folder = parent
        }
    }

    /// `SWIFTIUM_CORPUS`, default `<repo>/resources/boards`.
    public static var root: URL { root(environment: ProcessInfo.processInfo.environment) }

    public static func root(environment: [String: String]) -> URL {
        directory("SWIFTIUM_CORPUS", default: "resources/boards", environment: environment)
    }

    /// The private test boards the inventories count: one folder name per line of `<privateBoards>/test-boards.txt`
    /// (`#` starts a comment). No file, no private board.
    public static var privateTestBoards: [String] {
        guard let text = try? String(contentsOf: privateBoards.appending(path: "test-boards.txt"), encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).map { $0.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0].trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The corpus's top-level folders: the board ids of `tools/samples/manifest.json`, plus a real board that the inventories
    /// count (it lives in `privateBoards`, so it appears only when `SWIFTIUM_CORPUS` holds a copy). Anything else at the top
    /// (projects made while testing) is in no inventory and never enumerated.
    static let boards: Set<String> = {
        struct Manifest: Decodable { struct Board: Decodable { let id: String }; let boards: [Board] }
        let url = repo.appending(path: "tools/samples/manifest.json")
        return Set(((try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url)))?.boards ?? []).map(\.id) + privateTestBoards)
    }()

    /// Every file and folder under the manifest's board folders of `root` (first path component below `root`), and a real board.
    public static func files(under root: URL = Corpus.root, keys: [URLResourceKey]? = nil) -> [URL] {
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [] }
        var files: [URL] = []
        for case let url as URL in walk {
            if walk.level == 1, !boards.contains(url.lastPathComponent) {
                // skipDescendants() on a file (.DS_Store) skips the next folder instead.
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { walk.skipDescendants() }
                continue
            }
            files.append(url)
        }
        // The private test boards live in `privateBoards`; the default corpus inventory still counts them.
        if root.resolvingSymlinksInPath() == Corpus.root.resolvingSymlinksInPath() {
            for name in privateTestBoards where !files.contains(where: { $0.lastPathComponent == name }) {
                let folder = privateBoards.appending(path: name, directoryHint: .isDirectory).resolvingSymlinksInPath()
                guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { continue }
                files.append(folder)
                files += walk.compactMap { $0 as? URL }
            }
        }
        return files
    }

    /// The one resources root: the parent of `root` when that folder is named `boards` (a worktree run with
    /// `SWIFTIUM_CORPUS=<main>/resources/boards` reaches the main checkout's data), else `<repo>/resources`.
    public static var resources: URL {
        let corpus = root
        if corpus.lastPathComponent == "boards" { return corpus.deletingLastPathComponent() }
        return repo.appending(path: "resources", directoryHint: .isDirectory)
    }

    /// The owner's private boards: `<resources>/boards-private`.
    public static var privateBoards: URL { resources.appending(path: "boards-private", directoryHint: .isDirectory) }

    /// Project templates, Pad/Via libraries and other owner specimens: `<resources>/templates`.
    public static var templates: URL { resources.appending(path: "templates", directoryHint: .isDirectory) }

    /// The private component libraries: `<resources>/libraries`.
    public static var libraries: URL { resources.appending(path: "libraries", directoryHint: .isDirectory) }

    /// Altium's own saves of generated files, read by comparison tests: `<resources>/evidence`.
    public static var evidence: URL { resources.appending(path: "evidence", directoryHint: .isDirectory) }

    /// Perf and bench history (`history.jsonl`, `g1-manifest.json`, `perf.md`): `<resources>/bench`.
    public static var bench: URL { resources.appending(path: "bench", directoryHint: .isDirectory) }

    /// `SWIFTIUM_REFS`, default `<resources>/evidence/altium-refs`.
    public static var refs: URL { refs(environment: ProcessInfo.processInfo.environment) }

    public static func refs(environment: [String: String]) -> URL {
        if let path = environment["SWIFTIUM_REFS"], !path.isEmpty { return URL(filePath: path, directoryHint: .isDirectory) }
        let corpus = root(environment: environment)
        let base = corpus.lastPathComponent == "boards" ? corpus.deletingLastPathComponent() : repo.appending(path: "resources", directoryHint: .isDirectory)
        return base.appending(path: "evidence/altium-refs", directoryHint: .isDirectory)
    }

    /// `SWIFTIUM_QUALIFY_GATES=1` requires private inputs in gate-labelled checks.
    public static var qualifyingGates: Bool {
        ProcessInfo.processInfo.environment["SWIFTIUM_QUALIFY_GATES"] == "1"
    }

    private static func directory(_ variable: String, default name: String, environment: [String: String]) -> URL {
        if let path = environment[variable], !path.isEmpty {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        return repo.appending(path: name, directoryHint: .isDirectory)
    }

    /// Returns the file for an ordinary test, or skips the test with a reason.
    public static func file(_ reference: Reference) throws -> URL {
        if reference.isPresent { return reference.url }
        try Test.cancel("\(reference.id) missing: \(reference.url.path)")
    }

    /// Returns the file for a gate case; a missing file is a failure, never a skip.
    public static func gateFile(_ reference: Reference) throws -> URL {
        guard reference.isPresent else { throw MissingFile(reference: reference) }
        return reference.url
    }

    /// Cancels a test whose input left the reduced corpus, naming the old file; never a pass.
    public static func removed(_ oldPath: String) throws -> URL {
        try Test.cancel("Removed from the reduced corpus (2026-10-28); covered later by the owner's edge-case board: \(oldPath)")
    }

    public struct MissingFile: Error, CustomStringConvertible {
        public let reference: Reference
        public var description: String {
            "gate input \(reference.id) missing: \(reference.url.path)"
        }
    }
}

/// The reference set R1-R10 of dev plan section 6, as source files in the corpus.
public struct Reference: Sendable, Hashable, CustomStringConvertible {
    public let id: String
    public let path: String

    public var url: URL { Corpus.root.appending(path: path) }
    public var isPresent: Bool { FileManager.default.fileExists(atPath: url.path) }
    public var description: String { "\(id) \(path)" }

    public static let r1 = Reference(id: "R1", path: "limesdr-usb-1v4/design/PCB/LimeSDR-USB_1v4.PcbDoc")
    public static let r2 = Reference(id: "R2", path: "urukul/design/PCB/Urukul.PcbDoc")
    public static let r3 = Reference(id: "R3", path: "oak-dm3370-rae/design/PCB/DM3370.PcbDoc")
    public static let r4 = Reference(id: "R4", path: "bunny-brain/design/bunny_brain_D.PCBdoc")
    public static let r5 = Reference(id: "R5", path: "goomba-sb0041b/design/SB0041B.PCBDOC")
    public static let r6 = Reference(id: "R6", path: "einsy-rambo/design/Einsy_Rambo.PcbDoc")
    public static let r7 = Reference(id: "R7", path: "fixtures/design/thesourcerer8_altium2kicad/padshapes.PcbDoc")
    public static let r8 = Reference(id: "R8", path: "fixtures/design/thesourcerer8_altium2kicad/textfonts.PcbDoc")
    public static let r9 = Reference(id: "R9", path: "fixtures/design/kicad_kicad/pcbnew/plugins/altium/issue13750/altium2kicad_region_soldermask_expansion.PcbDoc")
    public static let r10 = Reference(id: "R10", path: "urukul/design/Panel_9910/Panel_Urukul_9910.PcbDoc")

    public static let all: [Reference] = [r1, r2, r3, r4, r5, r6, r7, r8, r9, r10]
}
