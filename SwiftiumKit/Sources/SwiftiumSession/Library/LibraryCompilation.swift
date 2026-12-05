import AltiumContainer
import AltiumFormats
import Foundation
import Synchronization
import SwiftiumModel

/// Compile Integrated Library (Altium's Project > Compile Integrated Library on a LibPkg), shared by the CLI `compile-intlib`
/// and the app's LibPkg project.
public enum LibraryCompilation {
    public struct Output: Sendable {
        public let intLib: URL
        public let components: Int
        /// The embedded library streams, and the compile's problem lines (ignored members, skipped models, missing footprints).
        public let libraries, problems: [String]
    }

    /// Altium's default output: `Project Outputs for <name>/<name>.IntLib` beside the LibPkg.
    // ponytail: a LibPkg's own output path setting is not read (no sample sets one); read it when one does.
    public static func defaultOutput(of libPkg: URL) -> URL {
        let name = libPkg.deletingPathExtension().lastPathComponent
        return libPkg.deletingLastPathComponent().appending(path: "Project Outputs for \(name)", directoryHint: .isDirectory).appending(path: name + ".IntLib")
    }

    /// Compiles `libPkg`'s saved SchLib/PcbLib members off the caller's actor, reads the IntLib back and checks it, then publishes
    /// it at `output` (default `defaultOutput`) through a staged atomic save, its folder created. `replacing` false refuses an
    /// existing file; true replaces a previous build (an IntLib output is a build product). `progress` gets the compiler's steps
    /// (`IntegratedLibraryCompiler.Progress`, off the caller's actor), then fraction 1 once the IntLib is published.
    public static func compile(_ libPkg: URL, to output: URL? = nil, replacing: Bool, progress: IntegratedLibraryCompiler.ProgressHandler? = nil) async throws -> Output {
        let target = output ?? defaultOutput(of: libPkg)
        let result = try await Task.detached(priority: .userInitiated) { try IntegratedLibraryCompiler.compile(libPkg: libPkg, progress: progress) }.value
        let count = result.library.components.count
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await saveStaged(result.data, to: target, replacing: replacing) { try IntegratedLibraryCompiler.verify($0, components: count) }
        progress?(1, "Compiled \(count) components")
        return .init(intLib: target, components: count, libraries: result.library.embeddedPaths, problems: result.problems)
    }
}

/// Edit in place (intlib-impl U4, owner Q1 2026-11-26): an IntLib's embedded SchLib/PcbLib opens as an ordinary library document
/// (one session per IntLib and stream, the same editor, undo, dirty marker, close prompt and recovery as a file), materialized in
/// a private cache file whose path names the IntLib and the stream. That session's in-place save writes the IntLib instead of
/// the cache file: the IntLib recompiled from its current bytes with this stream replaced (`recompiled`), read back, then a
/// staged atomic replace. Save As writes a standalone library and leaves the IntLib alone.
public enum EmbeddedLibrary {
    public struct Container: Sendable, Equatable { public let intLib: URL; public let stream: String }
    /// A session's IntLib and the fingerprint of the IntLib bytes it last read or wrote.
    struct Target: Sendable { let container: Container; var fingerprint: String }
    static let root = URL.cachesDirectory.appending(path: "Swiftium/Embedded Libraries", directoryHint: .isDirectory)

    /// The cache file of `stream` in `intLib`: `<root>/<IntLib path>/<stream, / as #>/<IntLib name>[ n].SchLib|PcbLib`.
    public static func file(for intLib: URL, stream: String) -> URL {
        let ext = URL(filePath: stream).pathExtension.lowercased() == "pcblib" ? "PcbLib" : "SchLib"
        let number = URL(filePath: stream).deletingPathExtension().lastPathComponent
        return root.appending(path: String(DocumentStore.locator(intLib.path).dropFirst()), directoryHint: .isDirectory)
            .appending(path: stream.replacingOccurrences(of: "/", with: "#"), directoryHint: .isDirectory)
            .appending(path: intLib.deletingPathExtension().lastPathComponent + (number == "0" ? "" : " " + number) + "." + ext)
    }
    /// The IntLib and stream a cache file (`file(for:stream:)`) stands for; nil for any other file.
    public static func container(of url: URL) -> Container? {
        let base = DocumentStore.locator(root.path) + "/", path = DocumentStore.locator(url.path)
        guard path.hasPrefix(base) else { return nil }
        var parts = path.dropFirst(base.count).split(separator: "/").map(String.init)
        guard parts.count >= 3 else { return nil }
        parts.removeLast()
        let stream = parts.removeLast().replacingOccurrences(of: "#", with: "/"), intLib = URL(filePath: "/" + parts.joined(separator: "/"))
        guard intLib.pathExtension.lowercased() == "intlib" else { return nil }
        return .init(intLib: intLib, stream: stream)
    }
    /// The cache file of `stream`, written from `intLib`'s current bytes unless `store` already holds a session on it (its
    /// state, unsaved edits included, wins).
    public static func materialize(_ intLib: URL, stream: String, store: DocumentStore) async throws -> URL {
        let file = file(for: intLib, stream: stream)
        if await store.existingLibrary(at: file) != nil { return file }
        try await Task.detached(priority: .userInitiated) {
            let data = try IntegratedLibrary(data: Data(contentsOf: intLib)).embeddedData(at: stream)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }.value
        return file
    }

    /// Fingerprints of the IntLib bytes this process's embedded saves wrote last, per IntLib locator: a sibling session (another
    /// stream of the same IntLib) accepts them as its own, so two edited libraries saved in turn keep both changes.
    private static let written = Mutex<[String: String]>([:])
    static func wrote(_ bytes: Data, to intLib: URL) -> String {
        let fingerprint = CatalogReferenceResolver.fingerprint(bytes)
        written.withLock { $0[DocumentStore.locator(intLib.path)] = fingerprint }
        return fingerprint
    }
    /// `disk` (the IntLib's bytes now) when `target` may write over it: the bytes it last read or wrote, or a sibling's save of
    /// them, with its own stream still `library` (the bytes the session's version came from). Anything else changed on disk.
    static func accepted(_ disk: Data, _ target: Target, library: Data) throws -> Data {
        let fingerprint = CatalogReferenceResolver.fingerprint(disk)
        let known = fingerprint == target.fingerprint || written.withLock { $0[DocumentStore.locator(target.container.intLib.path)] } == fingerprint
        guard known, (try? IntegratedLibrary(data: disk).embeddedData(at: target.container.stream)) == library else {
            throw CommandError.refused(reason: "\(target.container.intLib.lastPathComponent) changed on disk; save a copy or reopen")
        }
        return disk
    }

    /// `intLib` with `stream` holding `library`: recompiled (`IntegratedLibraryCompiler.compile`, carrying the original's
    /// LibCrossRef source paths, simulation and 3D streams, unknown streams and records), then read back: the same streams,
    /// `stream` equal to `library`, every other embedded library and carried stream byte-exact. Refused unless the unedited
    /// sources rebuild the original's LibCrossRef and parameter records exactly (the compile regenerates them for every
    /// component), and when the edit adds compile problems (a footprint in no PcbLib drops its model link). Throws before
    /// anything is written.
    // ponytail: the baseline compile runs on every in-place save (twice the compile time); cache its verdict per IntLib
    // fingerprint if large IntLibs save slowly.
    static func recompiled(_ intLib: Data, stream: String, library: Data) throws -> Data {
        let original = try IntegratedLibrary(data: intLib)
        var (schematic, pcb) = try IntegratedLibraryCompiler.sources(of: original)
        let baseline = try IntegratedLibraryCompiler.compile(schematicLibraries: schematic, pcbLibraries: pcb, carrying: original)
        for name in ["LibCrossRef.Txt", "Parameters   .bin"] {
            func records(_ built: IntegratedLibrary) -> Data? { built.container.stream(name).flatMap { try? LibraryCompression.envelope(built.container.bytes(of: $0)) } }
            guard let mine = records(original), records(baseline.library) == mine else {
                throw CommandError.refused(reason: "This integrated library cannot be recompiled exactly (its \(name) would change); use Save As or Extract Sources")
            }
        }
        if let i = schematic.firstIndex(where: { $0.stream == stream }) { schematic[i].data = library }
        else if let i = pcb.firstIndex(where: { $0.stream == stream }) { pcb[i].data = library }
        else { throw LibraryError.missingItem("\(stream) is no longer in the integrated library") }
        let output = try IntegratedLibraryCompiler.compile(schematicLibraries: schematic, pcbLibraries: pcb, carrying: original)
        let added = output.problems.filter { !baseline.problems.contains($0) }
        guard added.isEmpty else { throw CommandError.refused(reason: "Saving into the integrated library would lose data: " + added.joined(separator: "; ")) }
        let built = output.library
        guard Set(built.container.streams.map(\.path)) == Set(original.container.streams.map(\.path)) else {
            throw LibraryError.unsupported("The recompiled IntLib would rename its streams; save a copy of the library instead")
        }
        for item in original.container.streams {
            let top = item.path.split(separator: "/").first.map { $0.lowercased() } ?? ""
            let same: Bool
            switch top {
            case "version.txt", "libcrossref.txt", "parameters   .bin": continue
            case "schlib", "pcblib": same = try built.embeddedData(at: item.path) == (item.path == stream ? library : original.embeddedData(at: item.path))
            default: same = built.container.stream(item.path).map { built.container.bytes(of: $0) } == original.container.bytes(of: item)
            }
            guard same else { throw LibraryError.malformed("The recompiled IntLib read back a different \(item.path)") }
        }
        return output.data
    }
}

extension ProjectSession {
    /// Compile Integrated Library of this LibPkg project: refused for another project kind, and while an open member library
    /// has unsaved edits (the compiler reads the saved files: save them first); then `LibraryCompilation.compile` into the
    /// default output, replacing a previous build. `progress`: `LibraryCompilation.compile`'s.
    public func compileIntegratedLibrary(progress: IntegratedLibraryCompiler.ProgressHandler? = nil) async throws -> LibraryCompilation.Output {
        guard url.pathExtension.lowercased() == "libpkg" else { throw CommandError.refused(reason: "Compile Integrated Library needs a .LibPkg project") }
        for reference in references where ["schlib", "pcblib"].contains(reference.kind) {
            guard let path = reference.candidates.first, await store.isOpen(path) else { continue }
            if try await library(at: path).state().dirty {
                throw CommandError.refused(reason: "Save \(URL(filePath: path).lastPathComponent) before compiling the integrated library")
            }
        }
        return try await LibraryCompilation.compile(url, replacing: true, progress: progress)
    }
}
