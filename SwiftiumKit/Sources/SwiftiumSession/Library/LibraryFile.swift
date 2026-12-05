import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumModel

public enum LibraryFile {
    /// Creates a new file without replacing an existing destination.
    public static func create(at url: URL) async throws {
        let name = url.lastPathComponent
        let base = name.split(separator: ".", omittingEmptySubsequences: false)[0]
            .trimmingCharacters(in: CharacterSet(charactersIn: " ")).uppercased()
        let devices = ["CON", "PRN", "AUX", "NUL"]
            + ["COM", "LPT"].flatMap { prefix in (1...9).map { prefix + String($0) } + ["¹", "²", "³"].map { prefix + $0 } }
        guard !name.isEmpty, !name.hasSuffix(" "), !name.hasSuffix("."), !devices.contains(base),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || "<>:\"/\\|?*".unicodeScalars.contains($0) }) else {
            throw CommandError.invalidArgument("Choose a Windows-compatible library filename")
        }
        let kind: EditableLibrary.Kind
        switch url.pathExtension.lowercased() {
        case "schlib": kind = .schematic
        case "pcblib": kind = .pcb
        default: throw CommandError.invalidArgument("Library filename must end in .SchLib or .PcbLib")
        }
        let archive = try await EditableLibraryArchive.newLibrary(kind: kind)
        try Task.checkCancellation()
        try await saveStaged(archive.preservingData(archive.original), to: url, replacing: false) { staged in
            try await archive.verify(staged, against: archive.original)
        }
    }

    /// Duplicate (POC 2026-11-22): a copy of catalog `entry`, from its open library tab (unsaved edits included), else its file or
    /// IntLib stream; `LibraryEditingSession.copiedItemDraft` turns it into the target's new item.
    public static func copy(of entry: CatalogLibraryEntry, store: DocumentStore) async throws -> LibraryItemCopy {
        func only(_ model: EditableLibrary) throws -> EditableLibraryItemID {
            let ids = model.order.filter { model.items[$0]?.name.caseInsensitiveCompare(entry.name) == .orderedSame }
            guard ids.count == 1 else { throw CommandError.invalidArgument("\(entry.name) is \(ids.isEmpty ? "no longer" : "more than once") in \(entry.source.lastPathComponent)") }
            return ids[0]
        }
        if entry.embeddedPath == nil, let session = await store.existingLibrary(at: entry.source) {
            return try await session.copyItem(only(await session.current.document))
        }
        var bytes = try Data(contentsOf: entry.source)
        if let embedded = entry.embeddedPath { bytes = try IntegratedLibrary(data: bytes).embeddedData(at: embedded) }
        let archive = try await EditableLibraryArchive(data: bytes, kind: entry.kind == .symbol ? .schematic : .pcb, sourceURL: entry.embeddedPath == nil ? entry.source : nil)
        let id = try only(archive.original)
        return try await archive.copyItem(id, in: archive.loaded(archive.original, items: [id]))
    }

    /// Duplicate's new library file name (POC 2026-11-22): `name` trimmed with `.ext` added, nil when empty, `.`, `..` or holding a path separator.
    public static func newLibraryLeaf(_ name: String, ext: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != ".", name != "..", !name.contains(where: { "/\\".contains($0) }) else { return nil }
        return name.lowercased().hasSuffix("." + ext.lowercased()) ? name : name + "." + ext
    }

    /// Duplicate's target check: `target` is `access` (a granted library file) or lies under the granted folder `access`, case ignored like the file system.
    public static func checkInside(_ target: URL, _ access: URL) throws {
        let path = target.standardizedFileURL.path.lowercased(), root = access.standardizedFileURL.path.lowercased()
        guard path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
            throw CommandError.invalidArgument("Choose a library inside \(access.lastPathComponent).")
        }
    }

    /// Duplicate into a library no tab of this window shows: `copy` is added to `target`'s shared session as `name` (" Copy" added on a
    /// clash) and saved; returns the copy's final name. A session with unsaved edits (another window's) is refused and never saved.
    public static func duplicate(_ copy: LibraryItemCopy, named name: String, description: String, into target: URL,
                                 store: DocumentStore, owner: DocumentStore.Owner) async throws -> String {
        let session = try await store.library(at: target, for: owner)
        do {
            let state = await session.state()
            guard !state.dirty else { throw CommandError.refused(reason: "Save or close \(target.lastPathComponent) first.") }
            let item = try await session.copiedItemDraft(copy, named: name, description: description)
            _ = try await session.apply([.add(item)], base: state.version)
            try await session.save()
            await store.releaseLibraryOwner(owner)
            return item.name
        } catch { await store.releaseLibraryOwner(owner); throw error }
    }
}
