import Foundation
import SwiftiumModel

/// Linked assets are confined to the opened document's directory, including symlink targets.
public enum SchematicLinkedImages {
    static func load(into sheet: inout Schematic, sourceURL: URL?) {
        let root = sourceURL?.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        // Images already loaded (a retry after access changed) count against the budget: retries never grow it.
        var cached: [URL: Data] = [:], remaining = max(0, 64 * 1024 * 1024 - sheet.imageAssets.values.reduce(0) { $0 + $1.count })
        for id in sheet.drawingOrder {
            guard let node = sheet.nodes[id], case .image = node.content else { continue }
            guard !["T","TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? "") else { continue }
            let name = node.properties["FILENAME"] ?? ""
            guard sheet.imageAssets[name] == nil, sheet.imageProblems[name] == nil else { continue }
            do {
                guard let root else { throw Failure("Linked image requires a document origin") }
                let candidate = try resolve(name, relativeTo: root)
                if let bytes = cached[candidate] { sheet.imageAssets[name] = bytes; continue }
                let values = try candidate.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey])
                guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= min(16*1024*1024,remaining) else { throw Failure("Linked image exceeds input byte budget or is not a regular file") }
                let handle = try FileHandle(forReadingFrom:candidate); defer { try? handle.close() }
                let bytes = try handle.read(upToCount:min(16*1024*1024,remaining)+1) ?? Data()
                guard bytes.count <= min(16*1024*1024,remaining) else { throw Failure("Linked image exceeds input byte budget") }
                remaining -= bytes.count; cached[candidate] = bytes; sheet.imageAssets[name] = bytes
            } catch { sheet.imageProblems[name] = "\(error)" }
        }
    }
    /// The same confined legacy-basename resolution is used by the preserving asset publisher.
    public static func resolve(_ name: String, relativeTo root: URL, resolvingSymlinks: Bool = true) throws -> URL {
        let path = name.replacingOccurrences(of: "\\", with: "/")
        guard !path.isEmpty, !path.contains("://"), !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { throw Failure("Forbidden linked image path") }
        let windows = path.count >= 3 && path.dropFirst().hasPrefix(":/")
        guard windows || !path.contains(":") else { throw Failure("Forbidden linked image path") }
        var candidate = root
        if !windows {
            for part in path.split(separator: "/").map(String.init) {
                guard FileManager.default.fileExists(atPath: candidate.path) else { candidate.appendPathComponent(part); continue }
                let matches = try FileManager.default.contentsOfDirectory(at: candidate, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.caseInsensitiveCompare(part) == .orderedSame }
                guard matches.count <= 1 else { throw Failure("Ambiguous linked image path") }
                candidate.appendPathComponent(matches.first?.lastPathComponent ?? part)
            }
        }
        if windows || !FileManager.default.fileExists(atPath: candidate.path) {
            let found = try uniqueBasename(path.split(separator: "/").last.map(String.init) ?? "", in: FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))
            candidate = root.appendingPathComponent(found.lastPathComponent)
        }
        if resolvingSymlinks { candidate = candidate.resolvingSymlinksInPath().standardizedFileURL }
        guard candidate.path.hasPrefix(root.path + "/") else { throw Failure("Linked image escapes document directory") }
        return candidate
    }
    static func uniqueBasename(_ name:String,in candidates:[URL]) throws -> URL {
        let matches = candidates.filter { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count == 1 else { throw Failure(matches.isEmpty ? "Linked image missing or inaccessible" : "Ambiguous linked image basename") }
        return matches[0]
    }
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }
}
