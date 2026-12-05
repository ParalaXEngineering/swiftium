import AltiumFormats
import Foundation
import SwiftiumFileIO
import SwiftiumModel

/// Extract Sources (Altium's Library > Extract Sources on an IntLib), shared by the CLI `extract` and the app's catalog tab.
public enum LibraryExtraction {
    /// One written file: its name in the folder, its IntLib stream, its size, and its item count (SchLib/PcbLib only).
    public struct File: Sendable, Encodable { public let path, stream: String; public let bytes: Int; public let items: Int? }
    public struct Output: Sendable {
        public let directory, libPkg: URL
        public let files: [File]
        public let components: Int
        /// What the app opens after extracting: the LibPkg project, nil when no library was extracted (a models-only IntLib:
        /// the LibPkg lists nothing). The one place that choice lives.
        public var opens: URL? { files.contains { $0.items != nil } ? libPkg : nil }
    }

    /// Writes `intLib`'s embedded libraries and models and a LibPkg listing the libraries into a staged sibling of `directory`,
    /// reopens every SchLib/PcbLib there, then publishes the folder as `directory` exclusively. Refused when `directory` exists;
    /// the stage folder is removed on every path, so a failure leaves nothing behind.
    public static func extract(_ intLib: URL, to directory: URL) async throws -> Output {
        guard !FileManager.default.fileExists(atPath: directory.path) else {
            throw CommandError.invalidArgument("\(directory.lastPathComponent) already exists in \(directory.deletingLastPathComponent().path); choose another folder")
        }
        let library = try IntegratedLibrary(contentsOf: intLib)
        let plan = try library.extraction(baseName: intLib.deletingPathExtension().lastPathComponent)
        let stage = directory.deletingLastPathComponent().appending(path: ".swiftium-extract-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stage) }
        var files: [File] = []
        for file in plan.files {
            try Task.checkCancellation()
            let url = stage.appending(path: file.name)
            try SafeWrite.write(file.data, to: url, replacing: false)
            let kind = file.stream.split(separator: "/").first?.lowercased()
            let items = kind == "schlib" ? try SchematicLibrary(contentsOf: url).items.count : kind == "pcblib" ? try PcbLibrary(contentsOf: url).items.count : nil
            files.append(.init(path: file.name, stream: file.stream, bytes: file.data.count, items: items))
        }
        let libPkg = Data(plan.libPkg.utf8)
        try SafeWrite.write(plan.libPkg.allSatisfy(\.isASCII) ? libPkg : Data([0xEF, 0xBB, 0xBF]) + libPkg, to: stage.appending(path: plan.libPkgName), replacing: false)
        try SafeWrite.publishDirectory(stage, to: directory)
        return .init(directory: directory, libPkg: directory.appending(path: plan.libPkgName), files: files, components: library.components.count)
    }
}
