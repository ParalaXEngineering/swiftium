import Foundation
import SwiftiumFileIO

public enum StreamPatchError: Error, Equatable, Sendable {
    case missingStream(String)
    case damagedStream(String)
    /// A path names the root, a storage where a stream is expected (or the reverse), or a
    /// new name that is empty, longer than 31 UTF-16 units or holds `\ : !`.
    case invalidPath(String)
    /// The rebuilt container did not reread with the expected entries and bytes, or staged
    /// bytes did not read back as written.
    case verificationFailed
    /// A stream (named) or the whole container (`"container"`) reaches the 2 GiB version 3 limit.
    case tooLarge(String)
}

/// Verify staged bytes before the shared durable publisher replaces the destination.
public func saveStaged(_ bytes: Data, to url: URL, posixMode: UInt16? = nil, replacing: Bool = true, verify: (Data) async throws -> Void = { _ in }) async throws {
    try await saveStaged(bytes, to: url, posixMode: posixMode, replacing: replacing, publication: { try $0() }, verify: verify)
}

public func saveStaged(_ bytes: Data, to url: URL, posixMode: UInt16? = nil, replacing: Bool = true, publication: @escaping SafeWrite.Publication, verify: (Data) async throws -> Void) async throws {
    let stage = try SafeWrite.Stage(bytes, to: url, posixMode: posixMode, replacing: replacing)
    defer { stage.remove() }
    try await verify(stage.bytes)
    try await stage.commitAsync(publication: publication)
}

extension CompoundFile {
    /// Same-size replacement leaves directory entries, allocations and unknown streams intact.
    /// A size change falls back to `rebuilt(changing:)`, which also keeps every other stream.
    public func patching(streams replacements: [String: Data]) throws -> Data { try patched(streams: replacements).data }

    /// The same; `reread` is the rebuilt container as its check reread it (`rebuiltFile(changing:)`), nil for an in-place patch.
    public func patched(streams replacements: [String: Data]) throws -> (data: Data, reread: CompoundFile?) {
        if !replacements.isEmpty, let damaged = streams.first(where: { $0.problem != nil }) {
            throw StreamPatchError.damagedStream(damaged.path)
        }
        var targets: [(stream: Stream, bytes: Data)] = []
        for (path, bytes) in replacements {
            guard let stream = stream(path) else { throw StreamPatchError.missingStream(path) }
            guard stream.problem == nil, stream.ranges.reduce(0, { $0 + $1.count }) == stream.size else {
                throw StreamPatchError.damagedStream(path)
            }
            targets.append((stream, bytes))
        }
        if targets.contains(where: { $0.bytes.count != $0.stream.size }) {
            let file = try rebuiltFile(changing: replacements)
            return (file.data, file)
        }
        var result = data
        for (stream, bytes) in targets {
            var offset = bytes.startIndex
            for range in stream.ranges {
                result.replaceSubrange(range, with: bytes[offset..<offset + range.count])
                offset += range.count
            }
        }
        return (result, nil)
    }

    /// Whether `patched(streams:)` over `paths` can refuse only from the rebuilt container's reread check: a version 3 file, no
    /// damaged stream, each path an existing intact stream, no two entries with one CFB name (`rebuiltFile`). The PCB commit check
    /// (`PcbDocument.checkWritable`) runs the full writer when false.
    /// ponytail: the 2 GiB version 3 limit is checked as a file under 1 GiB (no edit grows a board by 1 GiB); compute the grown size if one does.
    public func canPatch(_ paths: some Sequence<String>) -> Bool {
        guard data[26] == 3, data.count < 1 << 30, !streams.contains(where: { $0.problem != nil }),
              paths.allSatisfy({ stream($0).map { $0.ranges.reduce(0) { $0 + $1.count } == $0.size } ?? false }) else { return false }
        return Set(entries.map { identity($0.path) }).count == entries.count
    }
}
